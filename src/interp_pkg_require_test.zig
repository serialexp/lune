//! Doc 92 §5.1–§5.4 tests: chunk owners, resolution rules 1–4, `pkg:` cache
//! keys, shown names, `load`/`loadfile`/`dofile` inheritance, builtin/coroutine/
//! metamethod/host-callback call-stack traversal, and 3-tier JIT equivalence.

const std = @import("std");
const testing = std.testing;
const interp = @import("interp.zig");
const pkg_map = @import("pkg_map.zig");
const pkg_resolve = @import("pkg_resolve.zig");
const pkg_manifest = @import("pkg/manifest.zig");
const pkg_lockfile = @import("pkg/lockfile.zig");
const io = @import("io.zig");
const value = @import("value.zig");
const compiler = @import("compiler.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");
const system = @import("system.zig");
const effectser = @import("effectser.zig");
const util = @import("interp_testutil.zig");

const Vm = interp.Vm;
const Value = value.Value;
const FakeFs = util.FakeFs;

const MemPkgEntry = struct {
    owner: pkg_map.OwnerId,
    rel: []const u8,
    content: []const u8,
};

const MemPkgReader = struct {
    entries: []const MemPkgEntry,
    reads: usize = 0,
    exists: usize = 0,
    last_shown: []const u8 = "",

    fn reader(self: *MemPkgReader) pkg_map.PackageReader {
        return .{ .ctx = self, .read = &readFn, .exists = &existsFn };
    }

    fn readFn(ctx: *anyopaque, owner: pkg_map.OwnerId, shown_name: []const u8, rel_path: []const u8) pkg_map.ReadResult {
        const self: *MemPkgReader = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        self.last_shown = shown_name;
        for (self.entries) |e| {
            if (e.owner == owner and std.mem.eql(u8, e.rel, rel_path)) return .{ .found = e.content };
        }
        return .not_found;
    }

    fn existsFn(ctx: *anyopaque, owner: pkg_map.OwnerId, shown_name: []const u8, rel_path: []const u8) bool {
        const self: *MemPkgReader = @ptrCast(@alignCast(ctx));
        self.exists += 1;
        self.last_shown = shown_name;
        for (self.entries) |e| {
            if (e.owner == owner and std.mem.eql(u8, e.rel, rel_path)) return true;
        }
        return false;
    }
};

fn runWithTier(
    gpa: std.mem.Allocator,
    map: pkg_map.PackageMap,
    pkg_reader: ?pkg_map.PackageReader,
    ffs: ?*FakeFs,
    source: [:0]const u8,
    trace_enabled: bool,
    jit_native: bool,
) ![]u8 {
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [4096]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;
    vm.trace.config.enabled = trace_enabled;
    vm.trace.config.native_codegen = jit_native;
    if (ffs) |f| vm.system = f.system();
    if (!map.isEmpty() or pkg_reader != null) {
        try vm.setPackageMap(map, pkg_reader);
    }
    try util.compileRun(gpa, &vm, source);
    return gpa.dupe(u8, sink.buffered());
}

// ---------------------------------------------------------------------------
// Rule 1: `.mah` / `.lua` extension rule (project, no manifest, package, errors)
// ---------------------------------------------------------------------------

test "pkg_require: Rule 1 without mahina.toml reads relative to cwd and does not map dots" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "a.mah", .content = "return 'root-a'" },
        .{ .path = "v1.2/sub.lua", .content = "return 'dotted-dir'" },
        .{ .path = "./a/mah.mah", .content = "return 'wrong-mapped'" },
    } };
    const out = try runWithTier(gpa, .{}, null, &ffs,
        \\local a, da = require("a.mah")
        \\local b, db = require("v1.2/sub.lua")
        \\local a2, da2 = require("a.mah")
        \\print(a, da, b, db, a2, da2, package.loaded["a.mah"])
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings("root-a\ta.mah\tdotted-dir\tv1.2/sub.lua\troot-a\tnil\troot-a\n", out);
}

test "pkg_require: Rule 1 with project root reads via PackageReader and rejects bad paths" {
    const gpa = testing.allocator;
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "local.mah", .content = "return 'from-cwd-wrong'" },
    } };
    var pr = MemPkgReader{ .entries = &.{
        .{ .owner = 0, .rel = "local.mah", .content = "return 'from-project-root'" },
        .{ .owner = 0, .rel = "sub/m.lua", .content = "return 'sub-lua'" },
    } };
    const out = try runWithTier(gpa, .{ .has_project_root = true }, pr.reader(), &ffs,
        \\local v, d = require("local.mah")
        \\local s, ds = require("./sub//m.lua")
        \\local ok1, e1 = pcall(require, "/abs.mah")
        \\local ok2, e2 = pcall(require, "../escape.mah")
        \\local ok3, e3 = pcall(require, "sub/../escape.mah")
        \\local ok4, e4 = pcall(require, "pkg:a.mah")
        \\local ok5, e5 = pcall(require, "a\\b.mah")
        \\print(v, d, s, ds)
        \\print(ok1, string.find(e1, "relative", 1, true) ~= nil)
        \\print(ok2, string.find(e2, "..", 1, true) ~= nil)
        \\print(ok3, string.find(e3, "..", 1, true) ~= nil)
        \\print(ok4, string.find(e4, ":", 1, true) ~= nil)
        \\print(ok5, string.find(e5, "\\", 1, true) ~= nil)
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        "from-project-root\tlocal.mah\tsub-lua\t./sub//m.lua\n" ++
            "false\ttrue\n" ++
            "false\ttrue\n" ++
            "false\ttrue\n" ++
            "false\ttrue\n" ++
            "false\ttrue\n",
        out,
    );
}

test "pkg_require: Rule 1 inside package normalizes key and shares instance with Rule 4" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "csv", .owner = 1 }} },
        .{ .kind = .registry, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv@2.1.0" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local w1, d1 = require("./sub//write.mah")
            \\local w2 = require("sub/write.mah")
            \\local w3 = require("sub.write")
            \\return { same12 = (w1 == w2), same13 = (w1 == w3), data = d1, count = w1.count }
            ,
        },
        .{
            .owner = 1,
            .rel = "sub/write.mah",
            .content = "loads = (loads or 0) + 1; return { count = loads }",
        },
    } };
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), null,
        \\local c = require("csv")
        \\local w4 = require("csv.sub.write")
        \\print(c.same12, c.same13, c.data, c.count, w4.count, package.loaded["pkg:serialexp/csv/sub/write.mah"] == w4)
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings("true\ttrue\tserialexp/csv@2.1.0/sub/write.mah\t1\t1\ttrue\n", out);
}

// ---------------------------------------------------------------------------
// Rule 2: built-ins and package.preload for every owner (beats Rule 3)
// ---------------------------------------------------------------------------

test "pkg_require: Rule 2 built-ins and package.preload work for every owner and beat deps" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "a", .owner = 1 }, .{ .key = "hostmod", .owner = 2 }} },
        .{ .kind = .registry, .key_prefix = "acme/a", .shown_prefix = "acme/a@1.0.0", .deps = &.{.{ .key = "hostmod", .owner = 2 }} },
        .{ .kind = .registry, .key_prefix = "acme/hostmod", .shown_prefix = "acme/hostmod@1.0.0" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local j = require("json")
            \\local h, dh = require("hostmod")
            \\return { has_json = (j == json), h = h, dh = dh }
            ,
        },
        .{ .owner = 2, .rel = "init.mah", .content = "return 'wrong-dep-not-preload'" },
    } };
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), null,
        \\local preload_calls = 0
        \\package.preload["hostmod"] = function(name)
        \\  preload_calls = preload_calls + 1
        \\  return { tag = "preloaded:" .. name }
        \\end
        \\local a = require("a")
        \\local h2, d2 = require("hostmod")
        \\print(a.has_json, a.h.tag, a.dh, a.h == h2, d2, preload_calls)
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings("true\tpreloaded:hostmod\t:preload:\ttrue\tnil\t1\n", out);
}

// ---------------------------------------------------------------------------
// Rule 3: deps isolation, deduplication across aliases, path deps, no fall-through
// ---------------------------------------------------------------------------

test "pkg_require: Rule 3 short-name isolation, alias deduplication, and path dep keys" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{
                .{ .key = "a", .owner = 1 },
                .{ .key = "b", .owner = 2 },
                .{ .key = "csv", .owner = 3 },
                .{ .key = "u", .owner = 4 },
            },
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/a",
            .shown_prefix = "acme/a@1.0.0",
            .deps = &.{
                .{ .key = "util", .owner = 5 },
                .{ .key = "tables", .owner = 3 },
            },
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/b",
            .shown_prefix = "acme/b@1.0.0",
            .deps = &.{
                .{ .key = "util", .owner = 6 },
            },
        },
        .{ .kind = .registry, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv@2.1.0" },
        .{ .kind = .path, .key_prefix = "../util", .shown_prefix = "../util" },
        .{ .kind = .registry, .key_prefix = "acme/util-a", .shown_prefix = "acme/util-a@0.1.0" },
        .{ .kind = .registry, .key_prefix = "acme/util-b", .shown_prefix = "acme/util-b@0.2.0" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{ .owner = 1, .rel = "init.mah", .content = "return { u = require('util'), cw = require('tables.write') }" },
        .{ .owner = 2, .rel = "init.mah", .content = "return { u = require('util') }" },
        .{ .owner = 3, .rel = "write/init.mah", .content = "csv_loads = (csv_loads or 0) + 1; return { n = csv_loads }" },
        .{ .owner = 4, .rel = "init.mah", .content = "return { from = 'path-util' }" },
        .{ .owner = 5, .rel = "init.mah", .content = "return 'util-from-a'" },
        .{ .owner = 6, .rel = "init.mah", .content = "return 'util-from-b'" },
    } };
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), null,
        \\local a = require("a")
        \\local b = require("b")
        \\local cw = require("csv.write")
        \\local u, du = require("u")
        \\print(a.u, b.u, a.cw == cw, cw.n, u.from, du)
        \\print(package.loaded["pkg:serialexp/csv/write/init.mah"] == cw, package.loaded["path:../util:init.mah"] == u)
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        "util-from-a\tutil-from-b\ttrue\t1\tpath-util\t../util/init.mah\n" ++
            "true\ttrue\n",
        out,
    );
    // Repeated require of directory module `csv.write` (`write/init.mah`) must not re-probe disk.
    const reads_before = pr.reads;
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [4096]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;
    try vm.setPackageMap(.{ .has_project_root = true, .owners = &owners }, pr.reader());
    pr.reads = 0;
    try util.compileRun(gpa, &vm,
        \\local w1 = require("csv.write")
        \\local w2 = require("csv.write")
        \\local w3 = require("csv.write")
        \\print(w1 == w2 and w2 == w3)
    );
    try testing.expectEqualStrings("true\n", sink.buffered());
    // Exactly 2 probes on first load (write.mah miss + write/init.mah hit), 0 on cached hits.
    try testing.expectEqual(@as(usize, 2), pr.reads);
    _ = reads_before;
}

test "pkg_require: Rule 3 never falls through to project files, and Rule 1 reaches shadowed file" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "csv", .owner = 1 }} },
        .{ .kind = .registry, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv@2.1.0" },
    };
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./csv.mah", .content = "return 'project-csv-searcher'" },
        .{ .path = "./csv/missing.mah", .content = "return 'project-fallthrough-bug'" },
    } };
    var pr = MemPkgReader{ .entries = &.{
        .{ .owner = 0, .rel = "csv.mah", .content = "return 'project-csv-rule1'" },
        .{ .owner = 1, .rel = "init.mah", .content = "return 'pkg-csv'" },
    } };
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), &ffs,
        \\local pkg_csv, d1 = require("csv")
        \\local file_csv, d2 = require("csv.mah")
        \\local ok, err = pcall(require, "csv.missing")
        \\print(pkg_csv, d1, file_csv, d2, ok)
        \\print(string.find(err, "serialexp/csv@2.1.0", 1, true) ~= nil,
        \\      string.find(err, "no file 'serialexp/csv@2.1.0/missing.mah'", 1, true) ~= nil,
        \\      string.find(err, "no file 'serialexp/csv@2.1.0/missing/init.mah'", 1, true) ~= nil)
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        "pkg-csv\tserialexp/csv@2.1.0/init.mah\tproject-csv-rule1\tcsv.mah\tfalse\n" ++
            "true\ttrue\ttrue\n",
        out,
    );
}

// ---------------------------------------------------------------------------
// Rule 4: package cannot be hijacked by project's searchers, path, or loaded
// ---------------------------------------------------------------------------

test "pkg_require: Rule 4 isolates package from project package.searchers, package.path, and bare package.loaded" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "p", .owner = 1 }} },
        .{ .kind = .registry, .key_prefix = "acme/p", .shown_prefix = "acme/p@1.0.0" },
    };
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./helper.mah", .content = "return 'project-helper'" },
    } };
    var pr = MemPkgReader{ .entries = &.{
        .{ .owner = 1, .rel = "init.mah", .content = "return { h = require('helper'), miss = { pcall(require, 'only_in_project') } }" },
        .{ .owner = 1, .rel = "helper.mah", .content = "return 'pkg-helper'" },
        // `.lua` is not searched by Rule 4 for a package (only `?.mah` and `?/init.mah`).
        .{ .owner = 1, .rel = "only_in_project.lua", .content = "return 'wrong-lua'" },
    } };
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), &ffs,
        \\package.loaded["helper"] = "hijack-loaded"
        \\package.searchers[1] = function(name)
        \\  return function() return "hijack-searcher:" .. name end
        \\end
        \\local p = require("p")
        \\local proj_only = require("only_in_project")
        \\print(p.h, p.miss[1], string.find(p.miss[2], "acme/p@1.0.0", 1, true) ~= nil, proj_only)
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings("pkg-helper\tfalse\ttrue\thijack-searcher:only_in_project\n", out);
}

// ---------------------------------------------------------------------------
// §5.4: shown names in chunk name, syntax errors, tracebacks, and require's 2nd result
// ---------------------------------------------------------------------------

test "pkg_require: §5.4 shown names in syntax errors and runtime tracebacks" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "csv", .owner = 1 }} },
        .{ .kind = .registry, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv@2.1.0" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{ .owner = 1, .rel = "bad.mah", .content = "local x = (" },
        .{
            .owner = 1,
            .rel = "boom.mah",
            .content =
            \\local M = {}
            \\function M.fail()
            \\  error("kaboom")
            \\end
            \\return M
            ,
        },
    } };
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), null,
        \\local ok_syn, err_syn = pcall(require, "csv.bad")
        \\local boom, d_boom = require("csv.boom")
        \\local ok_rt, tb = xpcall(boom.fail, function(e) return debug.traceback(e) end)
        \\print(ok_syn, string.find(err_syn, "serialexp/csv@2.1.0/bad.mah", 1, true) ~= nil)
        \\print(d_boom)
        \\print(ok_rt, string.find(tb, "serialexp/csv@2.1.0/boom.mah:3:", 1, true) ~= nil)
    , false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        "false\ttrue\n" ++
            "serialexp/csv@2.1.0/boom.mah\n" ++
            "false\ttrue\n",
        out,
    );
}

// ---------------------------------------------------------------------------
// §5.1: owner inheritance in load/loadfile/dofile, and traversal through
// pcall, xpcall, coroutine.wrap(require), metamethods, and host callbacks
// ---------------------------------------------------------------------------

fn hostCallbackRequire(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm: *Vm = @ptrCast(@alignCast(ctx));
    const req = vm.globals.get(try vm.heap.internValue("require"));
    var res: [1]Value = .{Value.nil()};
    _ = try vm.callValue(req, args[0..1], res[0..1]);
    return res[0];
}

test "pkg_require: §5.1 load/loadfile/dofile inherit owner; pcall/xpcall/coroutine.wrap/metamethod/host callback find nearest mahina frame" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "a", .owner = 1 }, .{ .key = "util", .owner = 2 }} },
        .{ .kind = .registry, .key_prefix = "acme/a", .shown_prefix = "acme/a@1.0.0", .deps = &.{.{ .key = "util", .owner = 3 }} },
        .{ .kind = .registry, .key_prefix = "acme/proj-util", .shown_prefix = "acme/proj-util@1.0.0" },
        .{ .kind = .registry, .key_prefix = "acme/a-util", .shown_prefix = "acme/a-util@1.0.0" },
    };
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "dyn_loadfile.mah", .content = "return require('util')" },
        .{ .path = "dyn_dofile.mah", .content = "return require('util')" },
    } };
    var pr = MemPkgReader{ .entries = &.{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local M = {}
            \\-- load with spoofed chunk name still owns package A, even when called from project.
            \\M.from_load = load("return require('util')", "main")
            \\M.from_loadfile = loadfile("dyn_loadfile.mah")
            \\M.from_dofile = dofile("dyn_dofile.mah")
            \\local ok_p, v_p = pcall(require, "util")
            \\local ok_x, v_x = xpcall(function() return require("util") end, function(e) return e end)
            \\local v_wrap = coroutine.wrap(require)("util")
            \\local mt_obj = setmetatable({}, { __index = function(_, k) return require(k) end })
            \\M.mt_obj = mt_obj
            \\M.from_pcall = ok_p and v_p
            \\M.from_xpcall = ok_x and v_x
            \\M.from_wrap = v_wrap
            \\M.from_host_cb = host_cb("util")
            \\return M
            ,
        },
        .{ .owner = 2, .rel = "init.mah", .content = "return 'PROJ-UTIL'" },
        .{ .owner = 3, .rel = "init.mah", .content = "return 'A-UTIL'" },
    } };

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [4096]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;
    vm.system = ffs.system();
    try vm.setPackageMap(.{ .has_project_root = true, .owners = &owners }, pr.reader());
    const nat = try vm.heap.newNative(&hostCallbackRequire, "host_cb");
    try vm.globals.set(gpa, try vm.heap.internValue("host_cb"), Value.heap(&nat.header));

    try util.compileRun(gpa, &vm,
        \\local a = require("a")
        \\local p_util = require("util")
        \\print(p_util, a.from_load(), a.from_loadfile(), a.from_dofile)
        \\print(a.from_pcall, a.from_xpcall, a.from_wrap, a.mt_obj.util, a.from_host_cb)
    );
    try testing.expectEqualStrings(
        "PROJ-UTIL\tA-UTIL\tA-UTIL\tA-UTIL\n" ++
            "A-UTIL\tA-UTIL\tA-UTIL\tA-UTIL\tA-UTIL\n",
        sink.buffered(),
    );

    // Direct host call to `require` with empty mahina stack resolves as project (owner 0).
    const req = vm.globals.get(try vm.heap.internValue("require"));
    const arg = try vm.heap.internValue("util");
    var res: [1]Value = .{Value.nil()};
    _ = try vm.callValue(req, &.{arg}, res[0..1]);
    try testing.expectEqualStrings("PROJ-UTIL", interp.strBytes(res[0]).?);
}

// ---------------------------------------------------------------------------
// Tier equivalence: tier 0, --trace, --trace --jit-native (host_barrier abort)
// ---------------------------------------------------------------------------

test "pkg_require: traced project loop calling a package function that aborts into require and load matches tier 0 across tiers" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "a", .owner = 1 }, .{ .key = "util", .owner = 2 }} },
        .{ .kind = .registry, .key_prefix = "acme/a", .shown_prefix = "acme/a@1.0.0", .deps = &.{.{ .key = "util", .owner = 3 }} },
        .{ .kind = .registry, .key_prefix = "acme/proj-util", .shown_prefix = "acme/proj-util@1.0.0" },
        .{ .kind = .registry, .key_prefix = "acme/a-util", .shown_prefix = "acme/a-util@1.0.0" },
    };
    const entries = [_]MemPkgEntry{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local M = {}
            \\function M.step(i)
            \\  if i == 80 then
            \\    local u1 = require("util")
            \\    local u2 = load("return require('util')", "not_a_pkg")()
            \\    return u1 .. "+" .. u2
            \\  end
            \\  return i + 1
            \\end
            \\return M
            ,
        },
        .{ .owner = 2, .rel = "init.mah", .content = "return 'PROJ'" },
        .{ .owner = 3, .rel = "init.mah", .content = "return 'PKG_A'" },
    };
    const src: [:0]const u8 =
        \\local a = require("a")
        \\local sum = 0
        \\local hit = nil
        \\for i = 1, 100 do
        \\  local r = a.step(i)
        \\  if type(r) == "number" then sum = sum + r else hit = r end
        \\end
        \\print(sum, hit, require("util"))
    ;

    var pr0 = MemPkgReader{ .entries = &entries };
    const out_t0 = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr0.reader(), null, src, false, false);
    defer gpa.free(out_t0);

    var pr1 = MemPkgReader{ .entries = &entries };
    const out_tr = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr1.reader(), null, src, true, false);
    defer gpa.free(out_tr);

    var pr2 = MemPkgReader{ .entries = &entries };
    const out_nj = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr2.reader(), null, src, true, true);
    defer gpa.free(out_nj);

    try testing.expectEqualStrings("5069\tPKG_A+PKG_A\tPROJ\tacme/proj-util@1.0.0/init.mah\n", out_t0);
    try testing.expectEqualStrings(out_t0, out_tr);
    try testing.expectEqualStrings(out_t0, out_nj);
}

test "pkg_require: ambiguous project require fails in both orders on all tiers, without mahina.toml too" {
    const gpa = testing.allocator;
    const files = [_]FakeFs.Entry{
        .{ .path = "./write.mah", .content = "return 'FILE'" },
        .{ .path = "./write/init.mah", .content = "return 'INIT'" },
        .{ .path = "write/init.mah", .content = "return 'INIT'" },
        .{ .path = "./write.lua", .content = "return 'LUA'" },
        .{ .path = "./string.mah", .content = "return 'SHADOW_STR'" },
        .{ .path = "./string/init.mah", .content = "return 'SHADOW_STR_INIT'" },
        .{ .path = "./pre.mah", .content = "return 'PRE_FILE'" },
        .{ .path = "./pre/init.mah", .content = "return 'PRE_INIT'" },
    };

    // Order A: explicit Rule 1 first, then bare name -> still fails with ambiguity listing all 3 files.
    const src_a: [:0]const u8 =
        \\local a = require("write/init.mah")
        \\local ok1, e1 = pcall(require, "write")
        \\local ok2, e2 = pcall(require, "write")
        \\-- Built-in and preload win outright over ambiguous files beside them.
        \\local s = require("string")
        \\package.preload["pre"] = function() return "PRELOADED" end
        \\local p = require("pre")
        \\-- package.searchpath keeps first-match semantics.
        \\local sp = package.searchpath("write", package.path)
        \\print(a, ok1, ok2,
        \\      string.find(e1, "./write.mah", 1, true) ~= nil,
        \\      string.find(e1, "./write/init.mah", 1, true) ~= nil,
        \\      string.find(e1, "./write.lua", 1, true) ~= nil,
        \\      string.find(e1, 'require("write.mah")', 1, true) ~= nil,
        \\      s == string, p, sp)
    ;
    // Order B: bare name first (fails, not remembered), then Rule 1, then bare name again (still fails).
    const src_b: [:0]const u8 =
        \\local ok1, e1 = pcall(require, "write")
        \\local b = require("write/init.mah")
        \\local ok2, e2 = pcall(require, "write")
        \\print(ok1, b, ok2, e1 == e2)
    ;

    for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ true, true } }) |tier| {
        var ffs_a = FakeFs{ .entries = &files };
        const out_a = try runWithTier(gpa, .{}, null, &ffs_a, src_a, tier[0], tier[1]);
        defer gpa.free(out_a);
        try testing.expectEqualStrings("INIT\tfalse\tfalse\ttrue\ttrue\ttrue\ttrue\ttrue\tPRELOADED\t./write.mah\n", out_a);

        var ffs_b = FakeFs{ .entries = &files };
        const out_b = try runWithTier(gpa, .{}, null, &ffs_b, src_b, tier[0], tier[1]);
        defer gpa.free(out_b);
        try testing.expectEqualStrings("false\tINIT\tfalse\ttrue\n", out_b);
    }
}

test "pkg_require: custom package.path deduplicates overlapping templates and detects distinct-dir ambiguity" {
    const gpa = testing.allocator;
    // Overlapping templates normalizing to the same file: ONE file, probed ONCE, no error!
    {
        var ffs = FakeFs{ .entries = &.{
            .{ .path = "./m.mah", .content = "return 'ONE'" },
        } };
        const src: [:0]const u8 =
            \\package.path = "./?.mah;?.mah;a/../?.mah;./sub/../?.mah"
            \\local v, p = require("m")
            \\print(v, p)
        ;
        const out = try runWithTier(gpa, .{}, null, &ffs, src, false, false);
        defer gpa.free(out);
        try testing.expectEqualStrings("ONE\t./m.mah\n", out);
        try testing.expectEqual(@as(usize, 1), ffs.read_calls);
        try testing.expectEqual(@as(usize, 0), ffs.exists_calls);
    }

    // Two distinct directories in custom package.path both match -> ambiguity error, second checked via exists only.
    {
        const ffs = FakeFs{ .entries = &.{
            .{ .path = "lib/m.mah", .content = "return 'LIB'" },
            .{ .path = "extra/m.mah", .content = "return 'EXTRA'" },
        } };
        const src: [:0]const u8 =
            \\package.path = "lib/?.mah;./lib/?.mah;extra/?.mah"
            \\local ok, err = pcall(require, "m")
            \\print(ok,
            \\      string.find(err, "lib/m.mah", 1, true) ~= nil,
            \\      string.find(err, "extra/m.mah", 1, true) ~= nil,
            \\      string.find(err, 'require("lib/m.mah")', 1, true) ~= nil)
        ;
        for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ true, true } }) |tier| {
            var f = ffs;
            const out = try runWithTier(gpa, .{}, null, &f, src, tier[0], tier[1]);
            defer gpa.free(out);
            try testing.expectEqualStrings("false\ttrue\ttrue\ttrue\n", out);
            try testing.expectEqual(@as(usize, 1), f.read_calls);
            try testing.expectEqual(@as(usize, 1), f.exists_calls);
        }
    }
}

test "pkg_require: dependency wins over ambiguous project files; package & dep submodule ambiguity fails on all tiers" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{.{ .key = "csv", .owner = 1 }},
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/csv",
            .shown_prefix = "acme/csv@2.1.0",
            .deps = &.{},
        },
    };
    const entries = [_]MemPkgEntry{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local M = {}
            \\function M.order_init_then_bare()
            \\  local a = require("write/init.mah")
            \\  local ok, err = pcall(require, "write")
            \\  return a, ok, err
            \\end
            \\function M.order_bare_then_init()
            \\  local ok1, e1 = pcall(require, "write")
            \\  local a = require("write/init.mah")
            \\  local ok2, e2 = pcall(require, "write")
            \\  return ok1, a, ok2, e1 == e2
            \\end
            \\function M.unambig_both()
            \\  local a = require("only/init.mah")
            \\  local b = require("only")
            \\  local c = require("only")
            \\  return a == b, b == c
            \\end
            \\return M
            ,
        },
        .{ .owner = 1, .rel = "write.mah", .content = "return 'PKG_WRITE_FILE'" },
        .{ .owner = 1, .rel = "write/init.mah", .content = "return 'PKG_WRITE_INIT'" },
        .{ .owner = 1, .rel = "only/init.mah", .content = "only_n = (only_n or 0) + 1; return { n = only_n }" },
    };
    // Project ALSO has both ./csv.mah and ./csv/init.mah -> dependency `csv` still wins outright!
    const proj_files = [_]FakeFs.Entry{
        .{ .path = "./csv.mah", .content = "return 'PROJ_CSV_FILE'" },
        .{ .path = "./csv/init.mah", .content = "return 'PROJ_CSV_INIT'" },
    };

    // Order 1: inside package load write/init.mah first, then require("write") -> fails (not fooled by package.loaded!);
    // then project calls require("csv.write") -> fails naming package acme/csv@2.1.0 without suggesting Rule 1.
    const src1: [:0]const u8 =
        \\local csv = require("csv")
        \\local a, ok_own, err_own = csv.order_init_then_bare()
        \\local ok_dep, err_dep = pcall(require, "csv.write")
        \\local eq1, eq2 = csv.unambig_both()
        \\print(a, ok_own,
        \\      string.find(err_own, "acme/csv@2.1.0/write.mah", 1, true) ~= nil,
        \\      string.find(err_own, 'require("write.mah")', 1, true) ~= nil,
        \\      ok_dep,
        \\      string.find(err_dep, "acme/csv@2.1.0", 1, true) ~= nil,
        \\      string.find(err_dep, 'require("write.mah")', 1, true) == nil,
        \\      eq1, eq2, only_n)
    ;
    // Order 2: bare first, then init, then bare again.
    const src2: [:0]const u8 =
        \\local csv = require("csv")
        \\local ok1, a, ok2, same = csv.order_bare_then_init()
        \\print(ok1, a, ok2, same)
    ;

    for ([_][2]bool{ .{ false, false }, .{ true, false }, .{ true, true } }) |tier| {
        var pr1 = MemPkgReader{ .entries = &entries };
        var ffs1 = FakeFs{ .entries = &proj_files };
        const out1 = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr1.reader(), &ffs1, src1, tier[0], tier[1]);
        defer gpa.free(out1);
        try testing.expectEqualStrings("PKG_WRITE_INIT\tfalse\ttrue\ttrue\tfalse\ttrue\ttrue\ttrue\ttrue\t1\n", out1);
        // Project files ./csv.mah and ./csv/init.mah were never even probed!
        try testing.expectEqual(@as(usize, 0), ffs1.read_calls);
        try testing.expectEqual(@as(usize, 0), ffs1.exists_calls);
        // Package ambiguity checks used `exists` for `write/init.mah` (2 times: own + dep), not `read`.
        try testing.expectEqual(@as(usize, 2), pr1.exists);

        var pr2 = MemPkgReader{ .entries = &entries };
        var ffs2 = FakeFs{ .entries = &proj_files };
        const out2 = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr2.reader(), &ffs2, src2, tier[0], tier[1]);
        defer gpa.free(out2);
        try testing.expectEqualStrings("false\tPKG_WRITE_INIT\tfalse\ttrue\n", out2);
    }
}

test "pkg_require: repeated cached require allocates zero bytes and interns zero strings (B3)" {
    const mem = @import("mem.zig");
    var tracker = mem.TrackingAllocator.init(testing.allocator);
    const gpa = tracker.allocator();

    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{.{ .key = "dep", .owner = 1 }},
        },
        .{
            .kind = .registry,
            .key_prefix = "acme/dep",
            .shown_prefix = "acme/dep@1.0.0",
            .deps = &.{},
        },
    };
    const entries = [_]MemPkgEntry{
        .{ .owner = 0, .rel = "proj_file.mah", .content = "return { k = 'pf' }" },
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local M = {}
            \\function M.own_bare() return require("helper") end
            \\function M.own_rule1() return require("helper.mah") end
            \\return M
            ,
        },
        .{ .owner = 1, .rel = "helper.mah", .content = "return { k = 'own' }" },
        .{ .owner = 1, .rel = "sub/init.mah", .content = "return { k = 'sub' }" },
    };
    var pr = MemPkgReader{ .entries = &entries };
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./proj_mod.mah", .content = "return { k = 'pm' }" },
    } };

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.system = ffs.system();
    try vm.setPackageMap(.{ .has_project_root = true, .owners = &owners }, pr.reader());

    // Compile warmup + hot loop chunks up front so compilation allocations
    // happen before we take the baseline counters.
    const warmup_src: [:0]const u8 =
        \\local pm = require("proj_mod")
        \\local pf = require("proj_file.mah")
        \\local dep = require("dep")
        \\local sub = require("dep.sub")
        \\local h1 = dep.own_bare()
        \\local h2 = dep.own_rule1()
        \\assert(pm.k == "pm" and pf.k == "pf" and sub.k == "sub" and h1 == h2)
        \\G_dep = dep
        \\function hot_require_loop()
        \\  local ok = true
        \\  for i = 1, 200 do
        \\    local a = require("proj_mod")
        \\    local b = require("proj_file.mah")
        \\    local c = require("dep")
        \\    local d = require("dep.sub")
        \\    local e = G_dep.own_bare()
        \\    local f = G_dep.own_rule1()
        \\    if a == nil or b == nil or c == nil or d == nil or e ~= f then ok = false end
        \\  end
        \\  return ok
        \\end
    ;
    var diags = diag.Diagnostics.init(testing.allocator);
    defer diags.deinit();
    var tree1 = try parser.parse(testing.allocator, warmup_src, &diags);
    defer tree1.deinit();
    var chunk1 = try compiler.compileWithOptions(testing.allocator, vm.heap, warmup_src, tree1.root, &diags, .{
        .known_globals = &interp.builtin_global_names,
        .chunk_name = "main.mah",
    });
    defer chunk1.deinit();
    _ = try vm.run(chunk1.proto);

    const hot_fn = vm.globals.get(try vm.heap.internValue("hot_require_loop"));
    try testing.expect(hot_fn.isHeap() and hot_fn.heapType() == .function);

    // Snapshot every counter after first-call warmup, then run 200 iterations × 6 cached requires = 1,200 calls.
    const allocs_before = tracker.stats.alloc_count;
    const obj_id_before = vm.heap.next_obj_id;
    const strtab_before = vm.heap.strtab_count;
    const pr_reads_before = pr.reads;
    const pr_exists_before = pr.exists;
    const fs_reads_before = ffs.read_calls;
    const fs_exists_before = ffs.exists_calls;

    var res_buf: [1]Value = .{Value.nil()};
    const n_res = try vm.callValue(hot_fn, &.{}, res_buf[0..1]);
    try testing.expectEqual(@as(usize, 1), n_res);
    try testing.expect(res_buf[0].tag == .boolean and res_buf[0].asBool());

    try testing.expectEqual(allocs_before, tracker.stats.alloc_count);
    try testing.expectEqual(obj_id_before, vm.heap.next_obj_id);
    try testing.expectEqual(strtab_before, vm.heap.strtab_count);
    try testing.expectEqual(pr_reads_before, pr.reads);
    try testing.expectEqual(pr_exists_before, pr.exists);
    try testing.expectEqual(fs_reads_before, ffs.read_calls);
    try testing.expectEqual(fs_exists_before, ffs.exists_calls);
}

test "pkg_require: T1/M2 path dep and registry package with same folder, and overlapping path deps, get distinct modules" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{
                .{ .key = "reg", .owner = 1 },
                .{ .key = "vend", .owner = 2 },
                .{ .key = "outer", .owner = 3 },
                .{ .key = "inner", .owner = 4 },
            },
        },
        .{ .kind = .registry, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv@2.1.0" },
        .{ .kind = .path, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv" },
        .{ .kind = .path, .key_prefix = "../util", .shown_prefix = "../util" },
        .{ .kind = .path, .key_prefix = "../util/sub", .shown_prefix = "../util/sub" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{ .owner = 1, .rel = "init.mah", .content = "return { src = 'REGISTRY' }" },
        .{ .owner = 2, .rel = "init.mah", .content = "return { src = 'VENDORED' }" },
        .{ .owner = 3, .rel = "sub/init.mah", .content = "return { src = 'OUTER_SUB' }" },
        .{ .owner = 4, .rel = "init.mah", .content = "return { src = 'INNER' }" },
    } };
    const src: [:0]const u8 =
        \\local a = require("reg")
        \\local b = require("vend")
        \\local o = require("outer.sub")
        \\local i = require("inner")
        \\print(a.src, b.src, a ~= b,
        \\      package.loaded["pkg:serialexp/csv/init.mah"] == a,
        \\      package.loaded["path:serialexp/csv:init.mah"] == b,
        \\      o.src, i.src, o ~= i,
        \\      package.loaded["path:../util:sub/init.mah"] == o,
        \\      package.loaded["path:../util/sub:init.mah"] == i)
    ;
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), null, src, false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings("REGISTRY\tVENDORED\ttrue\ttrue\ttrue\tOUTER_SUB\tINNER\ttrue\ttrue\ttrue\n", out);
}

test "pkg_require: M1 package module receives its module key as first arg so package.loaded[...] = M and cycles work" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{
                .{ .key = "cyc", .owner = 1 },
                .{ .key = "pcyc", .owner = 2 },
            },
        },
        .{ .kind = .registry, .key_prefix = "acme/cyc", .shown_prefix = "acme/cyc@1.0.0" },
        .{ .kind = .path, .key_prefix = "../pcyc", .shown_prefix = "../pcyc" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local mod, data = ...
            \\local M = { tag = "A", arg1 = mod, arg2 = data }
            \\package.loaded[mod] = M
            \\M.b = require("b")
            \\-- intentionally return nothing: package.loaded[mod] must supply M
            ,
        },
        .{
            .owner = 1,
            .rel = "b.mah",
            .content =
            \\local mod = ...
            \\local a = require("init.mah")
            \\return { from_a = a.tag, self_key = mod }
            ,
        },
        .{
            .owner = 2,
            .rel = "init.mah",
            .content =
            \\local mod = ...
            \\local M = { tag = "PA", arg1 = mod }
            \\package.loaded[mod] = M
            \\M.other = require("other")
            \\return M
            ,
        },
        .{
            .owner = 2,
            .rel = "other.mah",
            .content =
            \\local a = require("init.mah")
            \\return { seen = a.tag }
            ,
        },
    } };
    var ffs = FakeFs{ .entries = &.{
        .{ .path = "./localmod.mah", .content = "local mod = ...; return { got = mod }" },
    } };
    const src: [:0]const u8 =
        \\local a = require("cyc")
        \\local pa = require("pcyc")
        \\local lm = require("localmod")
        \\print(a.arg1, a.arg2, a.b.from_a, a.b.self_key, pa.arg1, pa.other.seen, lm.got)
    ;
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), &ffs, src, false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        "pkg:acme/cyc/init.mah\tacme/cyc@1.0.0/init.mah\tA\tpkg:acme/cyc/b.mah\tpath:../pcyc:init.mah\tPA\tlocalmod\n",
        out,
    );
}

test "pkg_require: M5 project preload goes through package.searchers unless a dependency matches; package checks preload directly" {
    const gpa = testing.allocator;
    // (1) Without dependencies: replacing package.searchers[1] intercepts a name present in package.preload.
    {
        const src: [:0]const u8 =
            \\package.preload["foo"] = function() return "FROM_PRELOAD" end
            \\package.searchers[1] = function(name)
            \\  if name == "foo" then return function() return "FROM_CUSTOM_SEARCHER" end end
            \\end
            \\local got = require("foo")
            \\print(got)
        ;
        const out = try runWithTier(gpa, .{}, null, null, src, false, false);
        defer gpa.free(out);
        try testing.expectEqualStrings("FROM_CUSTOM_SEARCHER\n", out);
    }
    // (2) With a dependency of the same name: Rule 2 preload wins before Rule 3 dep even if searchers[1] is replaced;
    //     for a non-dependency name, searchers[1] still runs; inside a package, preload wins directly.
    {
        const owners = [_]pkg_map.Owner{
            .{
                .kind = .project,
                .key_prefix = "",
                .shown_prefix = "",
                .deps = &.{.{ .key = "csv", .owner = 1 }},
            },
            .{ .kind = .registry, .key_prefix = "acme/csv", .shown_prefix = "acme/csv@1.0.0" },
        };
        var pr = MemPkgReader{ .entries = &.{
            .{ .owner = 1, .rel = "init.mah", .content = "return { p = require('in_pkg') }" },
        } };
        const src: [:0]const u8 =
            \\package.preload["csv"] = function() return "PRELOAD_CSV" end
            \\package.preload["other"] = function() return "PRELOAD_OTHER" end
            \\package.preload["in_pkg"] = function() return "PRELOAD_IN_PKG" end
            \\package.searchers[1] = function(name)
            \\  if name == "other" then return function() return "CUSTOM_OTHER" end end
            \\end
            \\local c1 = require("csv")
            \\local o1 = require("other")
            \\package.preload["csv"] = nil
            \\local pkg_csv = require("csv")
            \\print(c1, o1, pkg_csv.p)
        ;
        const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), null, src, false, false);
        defer gpa.free(out);
        try testing.expectEqualStrings("PRELOAD_CSV\tCUSTOM_OTHER\tPRELOAD_IN_PKG\n", out);
    }
}

test "pkg_require: L7 slash paths inside packages and dependency submodules normalize identically to dotted names" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{.{ .key = "csv", .owner = 1 }},
        },
        .{ .kind = .registry, .key_prefix = "acme/csv", .shown_prefix = "acme/csv@1.0.0" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local s1 = require("sub/x")
            \\local s2 = require("sub.x")
            \\local s3 = require("./sub//x")
            \\local ok_abs, e_abs = pcall(require, "/sub/x")
            \\local ok_up, e_up = pcall(require, "../x")
            \\local ok_bs, e_bs = pcall(require, "sub\\x")
            \\local ok_col, e_col = pcall(require, "sub:x")
            \\local ok_tr, e_tr = pcall(require, "sub/")
            \\local ok_amb, e_amb = pcall(require, "dup/x")
            \\return {
            \\  same12 = (s1 == s2),
            \\  same13 = (s1 == s3),
            \\  s1 = s1,
            \\  all_bad = (not ok_abs and not ok_up and not ok_bs and not ok_col and not ok_tr),
            \\  amb = (not ok_amb and string.find(e_amb, "ambiguous module 'dup/x'", 1, true) ~= nil),
            \\}
            ,
        },
        .{ .owner = 1, .rel = "sub/x.mah", .content = "return { v = 77 }" },
        .{ .owner = 1, .rel = "dup/x.mah", .content = "return 1" },
        .{ .owner = 1, .rel = "dup/x/init.mah", .content = "return 2" },
    } };
    const src: [:0]const u8 =
        \\local c = require("csv")
        \\local ext1 = require("csv.sub/x")
        \\local ext2 = require("csv.sub.x")
        \\print(c.same12, c.same13, c.all_bad, c.amb, ext1 == c.s1, ext1 == ext2,
        \\      package.loaded["pkg:acme/csv/sub/x.mah"] == ext1)
    ;
    const out = try runWithTier(gpa, .{ .has_project_root = true, .owners = &owners }, pr.reader(), null, src, false, false);
    defer gpa.free(out);
    try testing.expectEqualStrings("true\ttrue\ttrue\ttrue\ttrue\ttrue\ttrue\n", out);
}

test "pkg_require: T2/T3/M3/M4/L3 package map is once-only and cannot be replaced, cleared, or set after code/recording starts" {
    const gpa = testing.allocator;
    const o1 = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "a", .owner = 1 }} },
        .{ .kind = .registry, .key_prefix = "x/a", .shown_prefix = "x/a@1.0.0" },
    };
    const m1: pkg_map.PackageMap = .{ .has_project_root = true, .owners = &o1 };

    // T2: reader attempting to replace the package map mid-require gets PackageMapAlreadySet (no UAF).
    {
        const EvilReader = struct {
            vm: *Vm,
            remap: pkg_map.PackageMap,
            remap_err: ?Vm.SetPackageMapError = null,
            fn read(ctx: *anyopaque, owner: pkg_map.OwnerId, _: []const u8, rel: []const u8) pkg_map.ReadResult {
                const s: *@This() = @ptrCast(@alignCast(ctx));
                if (s.vm.setPackageMap(s.remap, .{ .ctx = s, .read = &read })) {
                    s.remap_err = null;
                } else |e| {
                    s.remap_err = e;
                }
                if (owner == 1 and std.mem.eql(u8, rel, "init.mah")) return .{ .found = "return 'A'" };
                return .not_found;
            }
        };
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var er = EvilReader{ .vm = &vm, .remap = m1 };
        try vm.setPackageMap(m1, .{ .ctx = &er, .read = &EvilReader.read });
        var diags = diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try parser.parse(gpa, "return require('a')", &diags);
        defer tree.deinit();
        var chunk = try compiler.compileWithOptions(gpa, vm.heap, "return require('a')", tree.root, &diags, .{
            .known_globals = &interp.builtin_global_names,
            .chunk_name = "main.mah",
        });
        defer chunk.deinit();
        const res = try vm.run(chunk.proto);
        try testing.expectEqualStrings("A", interp.strBytes(res).?);
        try testing.expectEqual(@as(?Vm.SetPackageMapError, error.PackageMapAlreadySet), er.remap_err);

        // T3/T4: replacing or clearing after run is refused.
        try testing.expectError(error.PackageMapAlreadySet, vm.setPackageMap(m1, null));
        try testing.expectError(error.PackageMapAlreadySet, vm.setPackageMap(.{}, null));
    }

    // Setting a package map AFTER guest code has run (on a VM that started without one) -> PackageMapLocked.
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try util.compileRun(gpa, &vm, "local x = 1 + 2");
        try testing.expectError(error.PackageMapLocked, vm.setPackageMap(m1, null));
    }

    // Setting a package map AFTER debug history recording starts -> PackageMapLocked.
    {
        const debug_session = @import("debug/session.zig");
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        var sess: debug_session.Session = undefined;
        sess.attach(gpa, &vm, .{ .ctx = undefined, .stopped = struct {
            fn f(_: *anyopaque, _: *debug_session.Session, _: debug_session.Stop) debug_session.Resume {
                return .@"continue";
            }
        }.f }, .{});
        defer sess.detach();
        sess.startRecording(.{
            .program = .{ .source = .{ .text = "return 1", .options = .{ .known_globals = &interp.builtin_global_names, .chunk_name = "m.mah" } } },
        });
        try testing.expectError(error.PackageMapLocked, vm.setPackageMap(m1, null));
    }
}

test "pkg_require: callerOwner skips native activations (string.gsub), fp.system (task_lib), >1 resumer levels, __close, and tail calls" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{ .{ .key = "a", .owner = 1 }, .{ .key = "util", .owner = 2 } } },
        .{ .kind = .registry, .key_prefix = "acme/a", .shown_prefix = "acme/a@1.0.0", .deps = &.{.{ .key = "util", .owner = 3 }} },
        .{ .kind = .registry, .key_prefix = "acme/proj-util", .shown_prefix = "acme/proj-util@1.0.0" },
        .{ .kind = .registry, .key_prefix = "acme/a-util", .shown_prefix = "acme/a-util@1.0.0" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local M = {}
            \\-- Native activation on stack: string.gsub invokes `require` directly from a native activation.
            \\function M.via_gsub()
            \\  local out = string.gsub("util", "%a+", require)
            \\  return out
            \\end
            \\-- Multi-level coroutine resumer walk: co2(require) <- co1(pcall) <- main(M.via_deep_coro).
            \\function M.via_deep_coro()
            \\  local inner = coroutine.create(require)
            \\  local mid = coroutine.create(pcall)
            \\  local ok1, ok2, ok3, val = coroutine.resume(mid, coroutine.resume, inner, "util")
            \\  assert(ok1 and ok2 and ok3)
            \\  return val
            \\end
            \\-- fp.system frame directly below require: task_lib's `spawn` / `step` (proto.system=true)
            \\-- resumes coroutine.create(require) on behalf of package A.
            \\function M.via_system_spawn()
            \\  local t = test_task_spawn(require, "util")
            \\  local done, val = test_task_result(t)
            \\  assert(done)
            \\  return val
            \\end
            \\-- Real async/await task created inside package A.
            \\function M.via_async()
            \\  local f = async function()
            \\    return require("util")
            \\  end
            \\  return await f()
            \\end
            \\-- `__close` metamethod defined in package A, triggered when closed in project scope.
            \\function M.make_closer(log)
            \\  return setmetatable({}, {
            \\    __close = function()
            \\      log.val = require("util")
            \\    end,
            \\  })
            \\end
            \\-- Tail-call form `return require(...)` from package A called by project.
            \\function M.via_tail()
            \\  return require("util")
            \\end
            \\return M
            ,
        },
        .{ .owner = 2, .rel = "init.mah", .content = "return 'PROJ-UTIL'" },
        .{ .owner = 3, .rel = "init.mah", .content = "return 'A-UTIL'" },
    } };

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [4096]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;
    try vm.setPackageMap(.{ .has_project_root = true, .owners = &owners }, pr.reader());

    // Expose task_lib's `spawn` (index 1) and `result` (index 7) so a package
    // function can place real `fp.system = true` frames (`spawn` -> `step`)
    // directly between itself and `coroutine.create(require)`.
    const tlib = try vm.taskLib();
    try vm.globals.set(gpa, try vm.heap.internValue("test_task_spawn"), tlib.getInt(1));
    try vm.globals.set(gpa, try vm.heap.internValue("test_task_result"), tlib.getInt(7));

    try util.compileRun(gpa, &vm,
        \\local a = require("a")
        \\local close_log = {}
        \\do
        \\  local _ <close> = a.make_closer(close_log)
        \\end
        \\print(
        \\  a.via_gsub(),
        \\  a.via_deep_coro(),
        \\  a.via_system_spawn(),
        \\  a.via_async(),
        \\  close_log.val,
        \\  a.via_tail(),
        \\  (require("util"))
        \\)
    );
    try testing.expectEqualStrings(
        "A-UTIL\tA-UTIL\tA-UTIL\tA-UTIL\tA-UTIL\tA-UTIL\tPROJ-UTIL\n",
        sink.buffered(),
    );
}

test "pkg_require: forced GC stress during package, submodule, own-module, and Rule 1 loads" {
    const gpa = testing.allocator;
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "a", .owner = 1 }} },
        .{ .kind = .registry, .key_prefix = "acme/a", .shown_prefix = "acme/a@1.0.0", .deps = &.{.{ .key = "b", .owner = 2 }} },
        .{ .kind = .path, .key_prefix = "deps/b", .shown_prefix = "deps/b" },
    };
    var pr = MemPkgReader{ .entries = &.{
        .{ .owner = 0, .rel = "root_mod.mah", .content = "return 'R1'" },
        .{
            .owner = 1,
            .rel = "init.mah",
            .content =
            \\local own = require("sub/helper")
            \\local bsub = require("b.leaf")
            \\return own .. ":" .. bsub
            ,
        },
        .{ .owner = 1, .rel = "sub/helper.mah", .content = "return 'OWN'" },
        .{ .owner = 2, .rel = "leaf.mah", .content = "return 'BLEAF'" },
    } };

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.heap.setGcStress(true);
    var sink_buf: [4096]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;
    try vm.setPackageMap(.{ .has_project_root = true, .owners = &owners }, pr.reader());

    try util.compileRun(gpa, &vm,
        \\local a1 = require("a")
        \\local a2 = require("a")
        \\local r1 = require("root_mod.mah")
        \\local r2 = require("root_mod.mah")
        \\print(a1, a2, r1, r2)
    );
    try testing.expectEqualStrings("OWN:BLEAF\tOWN:BLEAF\tR1\tR1\n", sink.buffered());
}

test "pkg_require: builtin_modules matches every module table in _G on a full CLI VM and package.loaded holds all of them" {
    const gpa = testing.allocator;

    // A full CLI VM enables every system group and installs `aio`.
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    try vm.enableSystem(.all);
    try vm.enableAio(null);

    // Every global table in `_G` is either a built-in module in
    // `pkg_resolve.builtin_modules` or explicitly listed here as a non-module
    // global table. Adding a new built-in module without updating
    // `pkg_resolve.builtin_modules` fails this test.
    const non_module_global_tables = [_][]const u8{
        "arg", // CLI argument array (not a module, not in `package.loaded`).
    };

    // 1. Every table in `_G` (excluding `arg`) must be in `builtin_modules`.
    var found_in_globals = std.StringHashMap(void).init(gpa);
    defer found_in_globals.deinit();
    var it = vm.globals.hash.iterator();
    while (it.next()) |kv| {
        const val = kv.value_ptr.*;
        if (!(val.isHeap() and val.heapType() == .table)) continue;
        const name = interp.strBytes(kv.key) orelse continue;
        var is_non_module = false;
        for (non_module_global_tables) |nm| {
            if (std.mem.eql(u8, name, nm)) {
                is_non_module = true;
                break;
            }
        }
        if (is_non_module) continue;
        if (!pkg_resolve.isBuiltinModule(name)) {
            std.debug.print("global module table '{s}' is missing from pkg_resolve.builtin_modules\n", .{name});
            return error.TestUnexpectedResult;
        }
        try found_in_globals.put(name, {});
    }

    // 2. Every entry in `builtin_modules` must actually exist as a table in `_G`
    //    AND be seeded in `package.loaded` pointing to that exact table.
    const pkg_v = vm.globals.get(try vm.heap.internValue("package"));
    const pkg_tbl = @import("table.zig").Table.fromHeader(pkg_v.asHeap());
    const loaded_v = pkg_tbl.get(try vm.heap.internValue("loaded"));
    const loaded_tbl = @import("table.zig").Table.fromHeader(loaded_v.asHeap());

    var eager_count: usize = 0;
    for (pkg_resolve.builtin_modules) |modname| {
        if (pkg_resolve.isLazyBuiltinModule(modname)) {
            try testing.expect(!found_in_globals.contains(modname));
            continue;
        }
        eager_count += 1;
        try testing.expect(found_in_globals.contains(modname));
        const key = try vm.heap.internValue(modname);
        const g_val = vm.globals.get(key);
        const l_val = loaded_tbl.get(key);
        try testing.expect(g_val.isHeap() and g_val.heapType() == .table);
        try testing.expectEqual(g_val.payload.bits, l_val.payload.bits);
    }
    try testing.expectEqual(eager_count, found_in_globals.count());

    // 3. `require(name)` returns `_G[name]` even when local `<name>.mah` files exist.
    const trap_files = [_]@typeInfo(@FieldType(FakeFs, "entries")).pointer.child{
        .{ .path = "./proc.mah", .content = "return 'HIJACK_PROC'" },
        .{ .path = "./aio.mah", .content = "return 'HIJACK_AIO'" },
        .{ .path = "./fs.mah", .content = "return 'HIJACK_FS'" },
        .{ .path = "./debug.mah", .content = "return 'HIJACK_DEBUG'" },
        .{ .path = "./json.mah", .content = "return 'HIJACK_JSON'" },
    };
    var ffs = FakeFs{ .entries = &trap_files };
    vm.system = ffs.system();
    var sink_buf: [512]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;

    try util.compileRun(gpa, &vm,
        \\print(
        \\  require("proc") == proc,
        \\  require("aio") == aio,
        \\  require("fs") == fs,
        \\  require("debug") == debug,
        \\  require("json") == json,
        \\  require("_G") == _G
        \\)
    );
    try testing.expectEqualStrings("true\ttrue\ttrue\ttrue\ttrue\ttrue\n", sink.buffered());
}

test "pkg_require: disabled proc/aio system groups never allow local files to hijack require, and manifest/lockfile refuse proc/aio/debug" {
    const gpa = testing.allocator;

    // Without `enableSystem(.{ .proc = true })` or `enableAio`, `_G.proc` and
    // `_G.aio` are nil, `package.loaded.proc`/`.aio` are nil, and `require`
    // refuses to fall through to local `proc.mah` / `aio.mah`.
    const trap_files = [_]@typeInfo(@FieldType(FakeFs, "entries")).pointer.child{
        .{ .path = "./proc.mah", .content = "return 'HIJACK_PROC'" },
        .{ .path = "./aio.mah", .content = "return 'HIJACK_AIO'" },
        .{ .path = "./fs.mah", .content = "return 'HIJACK_FS'" },
    };
    var ffs = FakeFs{ .entries = &trap_files };
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.system = ffs.system();
    var sink_buf: [1024]u8 = undefined;
    var sink = io.Writer.fixed(&sink_buf);
    vm.out = &sink;

    try util.compileRun(gpa, &vm,
        \\local ok_p, err_p = pcall(require, "proc")
        \\local ok_a, err_a = pcall(require, "aio")
        \\local ok_f, err_f = pcall(require, "fs")
        \\print(proc == nil, aio == nil, fs == nil, package.loaded.proc == nil, package.loaded.aio == nil, package.loaded.fs == nil)
        \\print(ok_p, string.find(err_p, "not enabled", 1, true) ~= nil)
        \\print(ok_a, string.find(err_a, "not enabled", 1, true) ~= nil)
        \\print(ok_f, string.find(err_f, "not enabled", 1, true) ~= nil)
        \\print(require("debug") == debug, require("io") == io, require("os") == os)
    );
    try testing.expectEqualStrings(
        "true\ttrue\ttrue\ttrue\ttrue\ttrue\nfalse\ttrue\nfalse\ttrue\nfalse\ttrue\ntrue\ttrue\ttrue\n",
        sink.buffered(),
    );

    // Manifest and lockfile refuse `proc`, `aio`, `fs`, `debug` as dependency keys
    // (same as `io`/`os`, regardless of `[runtime].system`).
    for ([_][]const u8{ "proc", "aio", "fs", "debug" }) |mod| {
        const m_src = try std.fmt.allocPrint(gpa, "version = 1\n[runtime]\nsystem = []\n[dependencies]\n{s} = \"acme/x@1.0\"\n", .{mod});
        defer gpa.free(m_src);
        var mp = try pkg_manifest.parseOwned(gpa, m_src, .project);
        defer mp.deinit();
        try testing.expect(mp.result == .failed);
        try testing.expect(std.mem.indexOf(u8, mp.result.failed.message, "built-in module") != null);

        const l_src = try std.fmt.allocPrint(
            gpa,
            "version = 1\ninputs = \"0000000000000000000000000000000000000000000000000000000000000000\"\n\n[[package]]\npath = \"a\"\n[package.deps]\n{s} = \"path:b\"\n\n[[package]]\npath = \"b\"\n",
            .{mod},
        );
        defer gpa.free(l_src);
        var lp = try pkg_lockfile.parseOwned(gpa, l_src);
        defer lp.deinit();
        try testing.expect(lp.result == .failed);
        try testing.expect(std.mem.indexOf(u8, lp.result.failed.message, "built-in module") != null);
    }
}

/// Virtual HostSystem with a mutable working directory (`os.chdir`/`os.getcwd`)
/// whose `readFile`/`fileExists` resolve relative paths against `self.cwd` via
/// the same lexical rule as `RealSystem` on a symlink-free tree.
const CwdVirtualFs = struct {
    gpa: std.mem.Allocator,
    cwd: []const u8,
    files: []const [2][]const u8,
    getcwd_calls: usize = 0,
    last_buf: ?[]u8 = null,

    fn deinit(self: *CwdVirtualFs) void {
        if (self.last_buf) |b| self.gpa.free(b);
        self.last_buf = null;
    }

    fn resolvePath(self: *CwdVirtualFs, path: []const u8) ?[]const u8 {
        if (self.last_buf) |b| {
            self.gpa.free(b);
            self.last_buf = null;
        }
        const full = pkg_resolve.canonicalProjectPath(self.gpa, self.cwd, path) catch return null;
        self.last_buf = full;
        return full;
    }

    fn lookup(self: *CwdVirtualFs, path: []const u8) ?[]const u8 {
        const full = self.resolvePath(path) orelse return null;
        for (self.files) |e| {
            if (std.mem.eql(u8, e[0], full)) return e[1];
        }
        return null;
    }

    fn readFn(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const self: *CwdVirtualFs = @ptrCast(@alignCast(ctx));
        return self.lookup(path);
    }

    fn existsFn(ctx: *anyopaque, path: []const u8) bool {
        const self: *CwdVirtualFs = @ptrCast(@alignCast(ctx));
        return self.lookup(path) != null;
    }

    fn chdirFn(ctx: *anyopaque, path: []const u8) ?system.ErrorClass {
        const self: *CwdVirtualFs = @ptrCast(@alignCast(ctx));
        self.cwd = path;
        return null;
    }

    fn getcwdFn(ctx: *anyopaque) system.Result([]const u8) {
        const self: *CwdVirtualFs = @ptrCast(@alignCast(ctx));
        self.getcwd_calls += 1;
        return .{ .ok = self.cwd };
    }

    const vtable: system.HostSystem.VTable = .{
        .readFile = &readFn,
        .fileExists = &existsFn,
        .chdir = &chdirFn,
        .getcwd = &getcwdFn,
    };

    fn hostSystem(self: *CwdVirtualFs) system.HostSystem {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "pkg_require: mixed abs/rel package.path deduplicates against cwd, tracks os.chdir, replays without disk, and keeps ambiguity without getcwd" {
    const gpa = testing.allocator;

    const files = [_][2][]const u8{
        .{ "/repo/a.mah", "return 'REPO_A'" },
        .{ "/repo/only.mah", "return 'REPO_ONLY'" },
        .{ "/other/a.mah", "return 'OTHER_A'" },
        .{ "/repo/dup.mah", "return 'DUP_FILE'" },
        .{ "/repo/dup/init.mah", "return 'DUP_INIT'" },
    };

    // 1. Mixed abs+rel pointing to the SAME file succeeds on all 3 tiers and
    //    only invokes getcwd when 2+ mixed candidates matched (0 calls for single hit).
    const same_src =
        \\package.path = "/repo/?.mah;/repo/?/init.mah;./?.mah;./?/init.mah"
        \\local o, op = require("only")
        \\local a, ap = require("a")
        \\print(o, op, a, ap)
    ;
    var recorded_effects: ?[]u8 = null;
    defer if (recorded_effects) |b| gpa.free(b);

    for ([_]struct { trace: bool, native: bool }{
        .{ .trace = false, .native = false },
        .{ .trace = true, .native = false },
        .{ .trace = true, .native = true },
    }) |tier| {
        var vfs = CwdVirtualFs{ .gpa = gpa, .cwd = "/repo", .files = &files };
        defer vfs.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        vm.system = vfs.hostSystem();
        vm.trace.config.enabled = tier.trace;
        vm.trace.config.native_codegen = tier.native;
        if (!tier.trace and !tier.native) vm.effect_mode = .record;

        var sink_buf: [512]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm, same_src);
        try testing.expectEqualStrings("REPO_ONLY\t/repo/only.mah\tREPO_A\t/repo/a.mah\n", sink.buffered());
        // `only` hit only 1 file? Wait: `/repo/only.mah` and `./only.mah` both exist,
        // so both `only` and `a` triggered lazy getcwd dedup (2 calls total).
        try testing.expectEqual(@as(usize, 2), vfs.getcwd_calls);

        if (!tier.trace and !tier.native) {
            recorded_effects = try effectser.encodeFile(gpa, vm.effect_log);
        }
    }

    // Verify unambiguous single-match requires make ZERO getcwd calls.
    {
        var vfs = CwdVirtualFs{ .gpa = gpa, .cwd = "/repo", .files = &files };
        defer vfs.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        vm.system = vfs.hostSystem();
        var sink_buf: [256]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm, "package.path = './?.mah;./?/init.mah'\nprint(require('a'))\n");
        try testing.expectEqualStrings("REPO_A\t./a.mah\n", sink.buffered());
        try testing.expectEqual(@as(usize, 0), vfs.getcwd_calls);
    }

    // Replay the recorded run with NO filesystem at all (`vm.system == null`).
    {
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        vm.system = null;
        try effectser.decodeInto(vm.effect_log, gpa, recorded_effects.?);
        vm.effect_mode = .replay;
        var sink_buf: [512]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm, same_src);
        try testing.expectEqualStrings("REPO_ONLY\t/repo/only.mah\tREPO_A\t/repo/a.mah\n", sink.buffered());
    }

    // 2. os.chdir updates the resolution base, and clearing package.loaded after
    //    os.chdir re-evaluates against the new cwd with no stale pkg_resolved entry.
    {
        var vfs = CwdVirtualFs{ .gpa = gpa, .cwd = "/other", .files = &files };
        defer vfs.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        vm.system = vfs.hostSystem();
        var sink_buf: [1024]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm,
            \\package.path = "/repo/?.mah;./?.mah"
            \\-- In /other, /repo/a.mah and ./a.mah (/other/a.mah) are distinct -> ambiguous.
            \\local ok1, err1 = pcall(require, "a")
            \\-- Change to /repo -> now both mean /repo/a.mah -> unambiguous.
            \\assert(os.chdir("/repo"))
            \\local ok2, v2 = pcall(require, "a")
            \\-- Clear package.loaded and chdir back to /other -> ambiguous again (no stale cache).
            \\package.loaded["a"] = nil
            \\assert(os.chdir("/other"))
            \\local ok3, err3 = pcall(require, "a")
            \\-- Change to /repo/sub with ../?.mah -> matches /repo/a.mah unambiguously.
            \\assert(os.chdir("/repo/sub"))
            \\package.path = "/repo/?.mah;../?.mah"
            \\local ok4, v4 = pcall(require, "a")
            \\print(ok1, string.find(err1, "ambiguous module", 1, true) ~= nil)
            \\print(ok2, v2)
            \\print(ok3, string.find(err3, "ambiguous module", 1, true) ~= nil)
            \\print(ok4, v4)
        );
        try testing.expectEqualStrings(
            "false\ttrue\ntrue\tREPO_A\nfalse\ttrue\ntrue\tREPO_A\n",
            sink.buffered(),
        );
        try testing.expectEqual(@as(usize, 0), vm.pkg_resolved.entries.items.len);
    }

    // 3. 3-way match (/repo/dup.mah + ./dup.mah + ./dup/init.mah in /repo):
    //    collapses the duplicate /repo/dup.mah & ./dup.mah, still errors against ./dup/init.mah
    //    and omits the redundant ./dup.mah spelling from the error message.
    {
        var vfs = CwdVirtualFs{ .gpa = gpa, .cwd = "/repo", .files = &files };
        defer vfs.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        vm.system = vfs.hostSystem();
        var sink_buf: [512]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm,
            \\package.path = "/repo/?.mah;./?.mah;./?/init.mah"
            \\local ok, err = pcall(require, "dup")
            \\print(ok,
            \\    string.find(err, "/repo/dup.mah", 1, true) ~= nil,
            \\    string.find(err, "./dup/init.mah", 1, true) ~= nil,
            \\    string.find(err, "\t./dup.mah", 1, true) == nil)
        );
        try testing.expectEqualStrings("false\ttrue\ttrue\ttrue\n", sink.buffered());
    }

    // 4. Host without getcwd (env group off, files group off, or vtable.getcwd == null):
    //    no crash, no guess, ambiguity error stands.
    for ([_]system.Groups{
        .{ .files = true }, // env off
        .{ .env = true }, // files off
        .none, // both off (embedding / wasm)
    }) |groups| {
        var vfs = CwdVirtualFs{ .gpa = gpa, .cwd = "/repo", .files = &files };
        defer vfs.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(groups);
        vm.system = vfs.hostSystem();
        var sink_buf: [512]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm,
            \\package.path = "/repo/?.mah;./?.mah"
            \\local ok, err = pcall(require, "a")
            \\print(ok, string.find(err, "ambiguous module", 1, true) ~= nil)
        );
        try testing.expectEqualStrings("false\ttrue\n", sink.buffered());
        try testing.expectEqual(@as(usize, 0), vfs.getcwd_calls);
    }

    // Host with vtable.getcwd == null even when all system groups are enabled (FakeFs).
    {
        const fake_entries = [_]@typeInfo(@FieldType(FakeFs, "entries")).pointer.child{
            .{ .path = "/repo/a.mah", .content = "return 'A'" },
            .{ .path = "./a.mah", .content = "return 'A'" },
        };
        var ffs = FakeFs{ .entries = &fake_entries };
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        vm.system = ffs.system();
        var sink_buf: [512]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;
        try util.compileRun(gpa, &vm,
            \\package.path = "/repo/?.mah;./?.mah"
            \\local ok, err = pcall(require, "a")
            \\print(ok, string.find(err, "ambiguous module", 1, true) ~= nil)
        );
        try testing.expectEqualStrings("false\ttrue\n", sink.buffered());
    }
}

test "pkg_require: clearing an enabled built-in from package.loaded reports cleared (not disabled), even if global is nil, and preload can replace it" {
    const gpa = testing.allocator;

    const trap_files = [_]@typeInfo(@FieldType(FakeFs, "entries")).pointer.child{
        .{ .path = "./json.mah", .content = "return 'SHADOW_JSON'" },
        .{ .path = "./fs.mah", .content = "return 'SHADOW_FS'" },
        .{ .path = "./proc.mah", .content = "return 'SHADOW_PROC'" },
        .{ .path = "./aio.mah", .content = "return 'SHADOW_AIO'" },
    };

    // 1. Enabled built-ins cleared from package.loaded (and _G) -> "cleared from package.loaded"
    //    (never "not enabled", never falls through to ./json.mah / ./fs.mah / ./proc.mah / ./aio.mah),
    //    and package.preload[name] can still supply a replacement.
    {
        var ffs = FakeFs{ .entries = &trap_files };
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.all);
        try vm.enableAio(null);
        vm.system = ffs.system();
        var sink_buf: [1024]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;

        try util.compileRun(gpa, &vm,
            \\package.loaded.json = nil; json = nil
            \\package.loaded.fs = nil; fs = nil
            \\package.loaded.proc = nil; proc = nil
            \\package.loaded.aio = nil; aio = nil
            \\local ok_j, err_j = pcall(require, "json")
            \\local ok_f, err_f = pcall(require, "fs")
            \\local ok_p, err_p = pcall(require, "proc")
            \\local ok_a, err_a = pcall(require, "aio")
            \\print(ok_j, string.find(err_j, "cleared from package.loaded", 1, true) ~= nil, string.find(err_j, "package.preload", 1, true) ~= nil, string.find(err_j, "not enabled", 1, true) == nil)
            \\print(ok_f, string.find(err_f, "cleared from package.loaded", 1, true) ~= nil, string.find(err_f, "not enabled", 1, true) == nil)
            \\print(ok_p, string.find(err_p, "cleared from package.loaded", 1, true) ~= nil, string.find(err_p, "not enabled", 1, true) == nil)
            \\print(ok_a, string.find(err_a, "cleared from package.loaded", 1, true) ~= nil, string.find(err_a, "not enabled", 1, true) == nil)
            \\package.preload.json = function() return "PRELOAD_JSON" end
            \\print(require("json"))
        );
        try testing.expectEqualStrings(
            "false\ttrue\ttrue\ttrue\nfalse\ttrue\ttrue\nfalse\ttrue\ttrue\nfalse\ttrue\ttrue\nPRELOAD_JSON\t:preload:\n",
            sink.buffered(),
        );
        try testing.expectEqual(@as(usize, 0), ffs.read_calls);
    }

    // 2. Disabled groups (files off, proc off, aio off or enableAio never called) -> "not enabled"
    //    (never "cleared from package.loaded").
    {
        var ffs = FakeFs{ .entries = &trap_files };
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        // Enable clock (not files, not proc) and do NOT call enableAio.
        try vm.enableSystem(.{ .clock = true });
        vm.system = ffs.system();
        var sink_buf: [512]u8 = undefined;
        var sink = io.Writer.fixed(&sink_buf);
        vm.out = &sink;

        try util.compileRun(gpa, &vm,
            \\local ok_f, err_f = pcall(require, "fs")
            \\local ok_p, err_p = pcall(require, "proc")
            \\local ok_a, err_a = pcall(require, "aio")
            \\print(ok_f, string.find(err_f, "not enabled", 1, true) ~= nil, string.find(err_f, "cleared", 1, true) == nil)
            \\print(ok_p, string.find(err_p, "not enabled", 1, true) ~= nil, string.find(err_p, "cleared", 1, true) == nil)
            \\print(ok_a, string.find(err_a, "not enabled", 1, true) ~= nil, string.find(err_a, "cleared", 1, true) == nil)
        );
        try testing.expectEqualStrings(
            "false\ttrue\ttrue\nfalse\ttrue\ttrue\nfalse\ttrue\ttrue\n",
            sink.buffered(),
        );
        try testing.expectEqual(@as(usize, 0), ffs.read_calls);
    }
}
