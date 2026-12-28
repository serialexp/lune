//! Integration and record/replay tests for the built-in `fs` module (doc 93).
//!
//! Covers all 10 `fs.*` functions (`exists`, `is_dir`, `stat`, `list`, `walk`,
//! `glob`, `mkdir`, `mkdtemp`, `chmod`, `remove_all`), octal string & integer
//! mode round-trips, argument/option validation, `--lua-io-errors` +
//! `IoErrorModeMismatch`, `EffectLogLimit`, system-group gating (`files = false`),
//! and delete-before-replay parity against `RealSystem`.

const std = @import("std");
const builtin = @import("builtin");
const interp = @import("interp.zig");
const value = @import("value.zig");
const Value = value.Value;
const mio = @import("io.zig");
const system = @import("system.zig");
const host_system = @import("host_system.zig");
const effectser = @import("effectser.zig");
const util = @import("interp_testutil.zig");
const testing = std.testing;

const Vm = interp.Vm;
const RealSystem = host_system.RealSystem;

const RunResult = struct {
    out: []u8,
    log: []u8,

    fn deinit(self: RunResult, gpa: std.mem.Allocator) void {
        gpa.free(self.out);
        gpa.free(self.log);
    }
};

fn runWithReal(
    gpa: std.mem.Allocator,
    src: [:0]const u8,
    opts: struct {
        mode: interp.EffectMode = .off,
        log: []const u8 = "",
        io_errors: system.IoErrors = .raise,
        groups: system.Groups = .{ .files = true, .env = true },
        effect_log_limit: usize = 1024 * 1024,
        root_global: ?[]const u8 = null,
    },
) !RunResult {
    var sys = RealSystem.init(gpa, mio.hostIo(), null);
    defer sys.deinit();

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var out_buf = std.Io.Writer.Allocating.init(gpa);
    defer out_buf.deinit();
    vm.out = &out_buf.writer;
    try vm.enableSystem(opts.groups);
    if (opts.mode != .replay) vm.system = sys.system();
    vm.io_errors = opts.io_errors;
    vm.effect_log_limit = opts.effect_log_limit;
    if (opts.root_global) |rg| {
        try vm.globals.set(gpa, try vm.heap.internValue("ROOT"), try vm.heap.internValue(rg));
    }
    if (opts.mode == .replay) try effectser.decodeInto(vm.effect_log, gpa, opts.log);
    vm.effect_mode = opts.mode;

    try util.compileRun(gpa, &vm, src);
    if (opts.mode == .replay) try testing.expectEqual(vm.effect_log.entries.items.len, vm.effect_cursor);
    return .{
        .out = try gpa.dupe(u8, out_buf.writer.buffered()),
        .log = if (opts.mode == .record) try effectser.encodeFile(gpa, vm.effect_log) else try gpa.dupe(u8, ""),
    };
}

fn makeTempRoot(gpa: std.mem.Allocator) ![]u8 {
    var sys = RealSystem.init(gpa, mio.hostIo(), null);
    defer sys.deinit();
    const s = sys.system();
    const r = s.vtable.mkdtemp.?(s.ctx, "mahina_fs_test_", null);
    return switch (r) {
        .ok => |p| gpa.dupe(u8, p),
        .fail => error.TempDirFailed,
    };
}

fn removeTempRoot(gpa: std.mem.Allocator, root: []const u8) void {
    var sys = RealSystem.init(gpa, mio.hostIo(), null);
    defer sys.deinit();
    const s = sys.system();
    _ = s.vtable.removeAll.?(s.ctx, root, null);
}

test "doc 93: fs.exists, is_dir, stat, mkdir, mkdtemp, chmod, list, walk, glob, remove_all end-to-end" {
    const gpa = testing.allocator;
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    const src: [:0]const u8 =
        \\assert(fs.exists(ROOT) == true)
        \\assert(fs.is_dir(ROOT) == true)
        \\assert(fs.exists(ROOT .. "/missing") == false)
        \\assert(fs.is_dir(ROOT .. "/missing") == false)
        \\
        \\-- mkdir parents = true (default) and idempotent
        \\assert(fs.mkdir(ROOT .. "/a/b/c") == true)
        \\assert(fs.mkdir(ROOT .. "/a/b/c") == true)
        \\assert(fs.is_dir(ROOT .. "/a/b/c") == true)
        \\
        \\-- mkdir parents = false fails if already exists or parent missing
        \\local ok1, e1 = pcall(fs.mkdir, ROOT .. "/a/b/c", { parents = false })
        \\assert(not ok1 and e1:find("already exists", 1, true) ~= nil)
        \\local ok2, e2 = pcall(fs.mkdir, ROOT .. "/no_parent/leaf", { parents = false })
        \\assert(not ok2 and e2:find("not found", 1, true) ~= nil)
        \\assert(fs.mkdir(ROOT .. "/single", { parents = false, mode = "700" }) == true)
        \\
        \\-- write files including hidden
        \\local function write(rel, data)
        \\    local f = io.open(ROOT .. "/" .. rel, "wb")
        \\    f:write(data)
        \\    f:close()
        \\end
        \\write("top.mah", "hello")
        \\write("a/one.mah", "1")
        \\write("a/two.lua", "22")
        \\write("a/b/deep.txt", "333")
        \\write(".hidden.mah", "h")
        \\fs.mkdir(ROOT .. "/.hdir")
        \\write(".hdir/in.mah", "hi")
        \\
        \\-- stat + chmod octal string and integer round-trip
        \\assert(fs.exists(ROOT .. "/top.mah") == true)
        \\assert(fs.is_dir(ROOT .. "/top.mah") == false)
        \\local st = fs.stat(ROOT .. "/top.mah")
        \\assert(st.kind == "file" and st.size == 5 and type(st.mtime_ns) == "number" and type(st.readonly) == "boolean")
        \\assert(fs.chmod(ROOT .. "/top.mah", "755") == true)
        \\local st755 = fs.stat(ROOT .. "/top.mah")
        \\if st755.mode == "755" then
        \\    assert(st755.readonly == false)
        \\    assert(fs.chmod(ROOT .. "/a/one.mah", st755.mode) == true)
        \\    assert(fs.stat(ROOT .. "/a/one.mah").mode == "755")
        \\    assert(fs.chmod(ROOT .. "/top.mah", tonumber("444", 8)) == true)
        \\    local st444 = fs.stat(ROOT .. "/top.mah")
        \\    assert(st444.mode == "444" and st444.readonly == true)
        \\    assert(fs.chmod(ROOT .. "/top.mah", "644") == true)
        \\end
        \\
        \\-- list returns sorted bare names (no trailing '/')
        \\local names = fs.list(ROOT)
        \\print("list:" .. table.concat(names, ","))
        \\
        \\-- walk default DFS pre-order with sorted siblings
        \\local w1 = fs.walk(ROOT, { max_depth = 1 })
        \\local w1s = {}
        \\for i = 1, #w1 do
        \\    w1s[i] = w1[i].path .. ":" .. w1[i].name .. ":" .. w1[i].kind .. ":" .. w1[i].depth
        \\end
        \\print("walk1:" .. table.concat(w1s, "|"))
        \\
        \\-- walk skip_hidden + kinds filter
        \\local w2 = fs.walk(ROOT, { skip_hidden = true, kinds = { "file" } })
        \\local w2s = {}
        \\for i = 1, #w2 do w2s[i] = w2[i].path .. "@" .. w2[i].depth end
        \\print("walk_files:" .. table.concat(w2s, ","))
        \\
        \\-- glob: includes hidden by default, files only by default
        \\local g1 = fs.glob("**/*.mah", ROOT)
        \\print("glob_all_mah:" .. table.concat(g1, ","))
        \\local g2 = fs.glob("**/*.{mah,lua}", ROOT, { skip_hidden = true })
        \\print("glob_nohid:" .. table.concat(g2, ","))
        \\local g3 = fs.glob("a/*.mah", ROOT)
        \\print("glob_prefix:" .. table.concat(g3, ","))
        \\local g4 = fs.glob("nonexistent/*.mah", ROOT)
        \\assert(#g4 == 0)
        \\local g5 = fs.glob("**", ROOT, { skip_hidden = true, kinds = { "directory" } })
        \\print("glob_dirs:" .. table.concat(g5, ","))
        \\
        \\-- mkdtemp inside ROOT
        \\local td = fs.mkdtemp("sub_", ROOT)
        \\assert(fs.is_dir(td) == true)
        \\assert(fs.remove_all(td) == true)
        \\assert(fs.remove_all(td) == false)
        \\assert(fs.exists(td) == false)
        \\
        \\-- remove_all subtree
        \\assert(fs.remove_all(ROOT .. "/a") == true)
        \\assert(fs.exists(ROOT .. "/a") == false)
        \\assert(fs.remove_all(ROOT .. "/a") == false)
        \\print("DONE")
    ;

    const r = try runWithReal(gpa, src, .{ .root_global = root });
    defer r.deinit(gpa);
    try testing.expectEqualStrings(
        "list:.hdir,.hidden.mah,a,single,top.mah\n" ++
            "walk1:.hdir:.hdir:directory:1|.hidden.mah:.hidden.mah:file:1|a:a:directory:1|single:single:directory:1|top.mah:top.mah:file:1\n" ++
            "walk_files:a/b/deep.txt@3,a/one.mah@2,a/two.lua@2,top.mah@1\n" ++
            "glob_all_mah:.hdir/in.mah,.hidden.mah,a/one.mah,top.mah\n" ++
            "glob_nohid:a/one.mah,a/two.lua,top.mah\n" ++
            "glob_prefix:a/one.mah\n" ++
            "glob_dirs:a,a/b,a/b/c,single\n" ++
            "DONE\n",
        r.out,
    );
}

test "doc 93: fs argument, mode, and option validation raises before host or effect log" {
    const gpa = testing.allocator;
    const src: [:0]const u8 =
        \\local function fail(fn, ...)
        \\    local ok, err = pcall(fn, ...)
        \\    assert(not ok, "expected error")
        \\    return err
        \\end
        \\fail(fs.exists, 123)
        \\fail(fs.exists, "a\0b")
        \\fail(fs.is_dir, {})
        \\fail(fs.stat, "x", { bogus = true })
        \\fail(fs.stat, "x", { follow_symlinks = "yes" })
        \\fail(fs.list, "x", { unknown = 1 })
        \\fail(fs.list, "x", { max_entries = -1 })
        \\fail(fs.walk, "x", { max_depth = 0 })
        \\fail(fs.walk, "x", { max_depth = 5000 })
        \\fail(fs.walk, "x", { kinds = { "bogus" } })
        \\fail(fs.walk, "x", { kinds = "file" })
        \\fail(fs.glob, "{a,{b,c}}")
        \\fail(fs.glob, "a**b")
        \\fail(fs.glob, "[]")
        \\fail(fs.glob, "*.mah", nil, { nope = true })
        \\fail(fs.mkdir, "x", { mode = "0o755" })
        \\fail(fs.mkdir, "x", { mode = "888" })
        \\fail(fs.mkdir, "x", { mode = "" })
        \\fail(fs.mkdir, "x", { mode = "12345" })
        \\fail(fs.mkdir, "x", { mode = -1 })
        \\fail(fs.mkdir, "x", { mode = 4096 })
        \\fail(fs.chmod, "x", "0o644")
        \\fail(fs.chmod, "x", 9999)
        \\fail(fs.mkdtemp, "a/b")
        \\fail(fs.mkdtemp, "..bad")
        \\fail(fs.remove_all, "")
        \\print("ALL_REJECTED")
    ;
    const rec = try runWithReal(gpa, src, .{ .mode = .record });
    defer rec.deinit(gpa);
    try testing.expectEqualStrings("ALL_REJECTED\n", rec.out);
    // Zero effects were logged — all bad-arg checks fired before host/log.
    var log = interp.EffectLog{};
    defer log.deinit(gpa);
    try effectser.decodeInto(&log, gpa, rec.log);
    try testing.expectEqual(@as(usize, 0), log.entries.items.len);
}

test "doc 93: fs --lua-io-errors mode, IoErrorModeMismatch, and EffectLogLimit" {
    const gpa = testing.allocator;
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    const src: [:0]const u8 =
        \\local v1, m1, c1 = fs.stat(ROOT .. "/nope")
        \\assert(v1 == nil and m1:find("not found", 1, true) ~= nil and c1 == 1)
        \\local v2, m2, c2 = fs.list(ROOT .. "/nope")
        \\assert(v2 == nil and m2:find("not found", 1, true) ~= nil and c2 == 1)
        \\local f = io.open(ROOT .. "/plain", "wb")
        \\f:write("x")
        \\f:close()
        \\local v3, m3, c3 = fs.list(ROOT .. "/plain")
        \\assert(v3 == nil and m3:find("not a directory", 1, true) ~= nil and c3 == 11)
        \\local v4, m4, c4 = fs.chmod(ROOT .. "/nope", "644")
        \\assert(v4 == nil and c4 == 1)
        \\local v5, m5, c5 = fs.mkdtemp("p_", ROOT .. "/nope")
        \\assert(v5 == nil and c5 == 1)
        \\print("LUA_IO_OK")
    ;

    const rec = try runWithReal(gpa, src, .{
        .mode = .record,
        .io_errors = .lua,
        .root_global = root,
    });
    defer rec.deinit(gpa);
    try testing.expectEqualStrings("LUA_IO_OK\n", rec.out);

    // Delete tree before replay — replay reproduces exact nil/msg/code!
    removeTempRoot(gpa, root);
    const rep = try runWithReal(gpa, src, .{
        .mode = .replay,
        .log = rec.log,
        .io_errors = .lua,
        .root_global = root,
    });
    defer rep.deinit(gpa);
    try testing.expectEqualStrings("LUA_IO_OK\n", rep.out);

    // Replaying with mismatched io_errors mode raises IoErrorModeMismatch.
    try testing.expectError(
        error.IoErrorModeMismatch,
        runWithReal(gpa, src, .{
            .mode = .replay,
            .log = rec.log,
            .io_errors = .raise,
            .root_global = root,
        }),
    );

    // EffectLogLimit is enforced on large fs_list record.
    const root2 = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root2);
        gpa.free(root2);
    }
    const fill_src: [:0]const u8 =
        \\for i = 1, 20 do
        \\    local f = io.open(ROOT .. "/file_with_a_reasonably_long_name_" .. i, "wb")
        \\    f:close()
        \\end
        \\local names = fs.list(ROOT)
        \\print(#names)
    ;
    try testing.expectError(
        error.EffectLogLimit,
        runWithReal(gpa, fill_src, .{
            .mode = .record,
            .effect_log_limit = 128,
            .root_global = root2,
        }),
    );
}

test "doc 93: fs group gating (files = false leaves fs == nil)" {
    const gpa = testing.allocator;
    const r = try runWithReal(gpa, "print(fs == nil, package.loaded.fs == nil)", .{
        .groups = .none,
    });
    defer r.deinit(gpa);
    try testing.expectEqualStrings("true\ttrue\n", r.out);

    const r2 = try runWithReal(gpa, "print(type(fs), require('fs') == fs)", .{
        .groups = .{ .files = true },
    });
    defer r2.deinit(gpa);
    try testing.expectEqualStrings("table\ttrue\n", r2.out);
}

test "doc 93: fs.glob literal prefix respects follow_symlinks = false on symlinked subdir" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    // Create target dir outside and symlink `root/link -> target`.
    const target = try std.fmt.allocPrint(gpa, "{s}/real_target", .{root});
    defer gpa.free(target);
    const link_path = try std.fmt.allocPrint(gpa, "{s}/link", .{root});
    defer gpa.free(link_path);

    const io = mio.hostIo();
    try std.Io.Dir.cwd().createDirPath(io, target);
    const f_path = try std.fmt.allocPrint(gpa, "{s}/secret.mah", .{target});
    defer gpa.free(f_path);
    var f = try std.Io.Dir.cwd().createFile(io, f_path, .{});
    f.close(io);
    try std.Io.Dir.cwd().symLink(io, target, link_path, .{ .is_directory = true });

    const src: [:0]const u8 =
        \\local g_no = fs.glob("link/*.mah", ROOT)
        \\local g_yes = fs.glob("link/*.mah", ROOT, { follow_symlinks = true })
        \\print(#g_no, #g_yes, g_yes[1] or "")
    ;
    const r = try runWithReal(gpa, src, .{ .root_global = root });
    defer r.deinit(gpa);
    try testing.expectEqualStrings("0\t1\tlink/secret.mah\n", r.out);
}

test "doc 93: every Lua example in docs/design/93-files-and-random.md runs cleanly" {
    const gpa = testing.allocator;
    const io = mio.hostIo();

    const fixture = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, fixture);
        gpa.free(fixture);
    }

    // Populate the workspace referenced by the 12 examples in doc 93 §2.2–§2.4.
    var fdir = try std.Io.Dir.cwd().openDir(io, fixture, .{});
    defer fdir.close(io);
    try fdir.writeFile(io, .{ .sub_path = "mahina.toml", .data = "version = 1\n" });
    try fdir.createDirPath(io, "tests");
    try fdir.createDirPath(io, "zig-out/bin");
    try fdir.writeFile(io, .{ .sub_path = "zig-out/bin/mahina", .data = "ELF" });
    try fdir.writeFile(io, .{ .sub_path = "copy_of_mahina", .data = "ELF" });
    if (builtin.os.tag != .windows) {
        try fdir.symLink(io, "zig-out/bin/mahina", "current", .{});
    } else {
        try fdir.writeFile(io, .{ .sub_path = "current", .data = "x" });
    }
    try fdir.createDirPath(io, "tools/fuzz");
    try fdir.writeFile(io, .{ .sub_path = "tools/fuzz/configs.mah", .data = "return {}\n" });
    try fdir.createDirPath(io, "bench");
    try fdir.writeFile(io, .{ .sub_path = "bench/run.mah", .data = "return 1\n" });
    try fdir.createDirPath(io, "dist");
    try fdir.writeFile(io, .{ .sub_path = "dist/mahina", .data = "bin" });
    try fdir.writeFile(io, .{ .sub_path = "dist/copy", .data = "bin" });

    var orig_cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const orig_cwd_len = try std.process.currentPath(io, &orig_cwd_buf);
    const orig_cwd = orig_cwd_buf[0..orig_cwd_len];
    try std.process.setCurrentPath(io, fixture);
    defer std.process.setCurrentPath(io, orig_cwd) catch {};

    const examples = [_][:0]const u8{
        // Example 1: fs.exists
        \\if fs.exists("mahina.toml") then
        \\    print("project found")
        \\end
        ,
        // Example 2: fs.is_dir
        \\if fs.is_dir("tests") then
        \\    print("tests directory exists")
        \\end
        ,
        // Example 3: fs.stat + fs.chmod round-trip
        \\local info = fs.stat("zig-out/bin/mahina")
        \\print(info.kind, info.size, info.mode)
        \\fs.chmod("copy_of_mahina", info.mode)
        \\
        \\local link = fs.stat("current", { follow_symlinks = false })
        \\if link.kind == "symlink" then
        \\    print("symlink detected")
        \\end
        ,
        // Example 4: fs.list
        \\for _, name in ipairs(fs.list("tools/fuzz")) do
        \\    print(name)
        \\end
        ,
        // Example 5: fs.walk
        \\for _, e in ipairs(fs.walk("bench", { skip_hidden = true, kinds = { "file" } })) do
        \\    print(e.path, e.depth)
        \\end
        ,
        // Example 6: fs.glob
        \\local scripts = fs.glob("bench/**/*.{mah,lua}", nil, { skip_hidden = true })
        \\for _, p in ipairs(scripts) do
        \\    print(p)
        \\end
        ,
        // Example 7: fs.mkdir
        \\fs.mkdir("build/out/artifacts")
        \\fs.mkdir("private_dir", { parents = false, mode = "700" })
        ,
        // Example 8: fs.mkdtemp + fs.remove_all
        \\local tmp = fs.mkdtemp("hashgate_")
        \\-- ... write files under tmp ...
        \\fs.remove_all(tmp)
        ,
        // Example 9: fs.chmod + fs.stat.mode round-trip
        \\fs.chmod("dist/mahina", "755")
        \\fs.chmod("dist/copy", fs.stat("dist/mahina").mode)
        ,
        // Example 10: fs.remove_all (with `tmp` prepared)
        \\local tmp = fs.mkdtemp("ex10_")
        \\local removed = fs.remove_all(tmp)
        \\assert(removed == true)
        ,
        // Example 11: os.cpu_count
        \\local jobs = math.max(1, os.cpu_count() // 2)
        \\assert(jobs >= 1)
        ,
        // Example 12: math.rng
        \\local r = math.rng("general:42")
        \\local x = r:float()                   -- [0, 1)
        \\local n = r:int(1, 100)               -- [1, 100]
        \\local coin = r:bool(0.25)             -- true 25% of the time
        \\local pick = r:choice({ "a", "b", "c" })
        \\local deck = r:shuffle({ 1, 2, 3, 4, 5 })
        \\local hand = r:sample(deck, 3)
        \\assert(x >= 0 and x < 1 and n >= 1 and n <= 100 and type(coin) == "boolean" and type(pick) == "string" and #deck == 5 and #hand == 3)
        ,
    };

    for (examples, 0..) |ex, idx| {
        const r = try runWithReal(gpa, ex, .{ .groups = .{ .files = true, .env = true, .random = true } });
        defer r.deinit(gpa);
        switch (idx) {
            0 => try testing.expectEqualStrings("project found\n", r.out),
            1 => try testing.expectEqualStrings("tests directory exists\n", r.out),
            2 => {
                try testing.expect(std.mem.indexOf(u8, r.out, "file\t3\t") != null);
                if (builtin.os.tag != .windows) {
                    try testing.expect(std.mem.indexOf(u8, r.out, "symlink detected\n") != null);
                }
            },
            3 => try testing.expectEqualStrings("configs.mah\n", r.out),
            4 => try testing.expectEqualStrings("run.mah\t1\n", r.out),
            5 => try testing.expectEqualStrings("bench/run.mah\n", r.out),
            else => {},
        }
    }
}

test "doc 93: full delete-before-replay parity across fs.*, os.cpu_count, math.rng, and mid-tree errors" {
    const gpa = testing.allocator;
    const io = mio.hostIo();
    const root = try makeTempRoot(gpa);
    defer {
        // Restore any locked dirs before final cleanup.
        if (builtin.os.tag != .windows) {
            const p1 = std.fmt.allocPrint(gpa, "{s}/locked_walk", .{root}) catch null;
            if (p1) |p| {
                defer gpa.free(p);
                _ = @import("fs_host.zig").chmod(gpa, p, 0o700);
            }
            const p2 = std.fmt.allocPrint(gpa, "{s}/rm_tree/locked_sub", .{root}) catch null;
            if (p2) |p| {
                defer gpa.free(p);
                _ = @import("fs_host.zig").chmod(gpa, p, 0o700);
            }
        }
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    // Populate a rich tree including symlink, unreadable dir, non-UTF-8 entry,
    // and a continue-on-error remove_all target.
    var rdir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer rdir.close(io);
    try rdir.createDirPath(io, "sub/nested");
    try rdir.writeFile(io, .{ .sub_path = "sub/a.mah", .data = "alpha" });
    try rdir.writeFile(io, .{ .sub_path = "sub/nested/b.lua", .data = "beta" });
    try rdir.createDirPath(io, "rm_tree/sibling_ok");
    try rdir.writeFile(io, .{ .sub_path = "rm_tree/sibling_ok/bye.txt", .data = "bye" });
    try rdir.createDirPath(io, "rm_tree/locked_sub");
    try rdir.writeFile(io, .{ .sub_path = "rm_tree/locked_sub/stuck.txt", .data = "stuck" });

    var check_posix_errs = false;
    if (builtin.os.tag != .windows) {
        try rdir.symLink(io, "sub/a.mah", "link_a", .{});
        // Non-UTF-8 entry inside `bad_utf8_dir`.
        try rdir.createDirPath(io, "bad_utf8_dir");
        try rdir.writeFile(io, .{ .sub_path = "bad_utf8_dir/good.txt", .data = "ok" });
        try rdir.writeFile(io, .{ .sub_path = "bad_utf8_dir/bad_\xff_name", .data = "x" });
        // Unreadable dir for mid-tree walk permission_denied (skip if running as root uid=0).
        const euid: u32 = if (builtin.os.tag == .linux)
            std.os.linux.geteuid()
        else if (comptime builtin.link_libc)
            @intCast(std.c.geteuid())
        else
            1;
        if (euid != 0) {
            check_posix_errs = true;
            try rdir.createDirPath(io, "locked_walk/inner");
            try rdir.writeFile(io, .{ .sub_path = "locked_walk/inner/x.txt", .data = "x" });
            const lp = try std.fmt.allocPrint(gpa, "{s}/locked_walk/inner", .{root});
            defer gpa.free(lp);
            try testing.expectEqual(@as(?system.ErrorClass, null), @import("fs_host.zig").chmod(gpa, lp, 0o000));

            const lrm = try std.fmt.allocPrint(gpa, "{s}/rm_tree/locked_sub", .{root});
            defer gpa.free(lrm);
            try testing.expectEqual(@as(?system.ErrorClass, null), @import("fs_host.zig").chmod(gpa, lrm, 0o500));
        }
    }

    const src: [:0]const u8 =
        \\print("exists:", fs.exists(ROOT .. "/sub/a.mah"), fs.exists(ROOT .. "/nope"))
        \\print("is_dir:", fs.is_dir(ROOT .. "/sub"), fs.is_dir(ROOT .. "/sub/a.mah"))
        \\local st = fs.stat(ROOT .. "/sub/a.mah")
        \\print("stat:", st.kind, st.size, st.mode, st.readonly)
        \\print("list_sub:", table.concat(fs.list(ROOT .. "/sub"), ","))
        \\local w = fs.walk(ROOT .. "/sub")
        \\local ws = {}
        \\for i = 1, #w do ws[i] = w[i].path .. ":" .. w[i].kind .. ":" .. w[i].depth end
        \\print("walk_sub:", table.concat(ws, "|"))
        \\print("glob_sub:", table.concat(fs.glob("**/*.{mah,lua}", ROOT .. "/sub"), ","))
        \\assert(fs.mkdir(ROOT .. "/mk/p") == true)
        \\assert(fs.chmod(ROOT .. "/sub/a.mah", "755") == true)
        \\local td = fs.mkdtemp("rep_", ROOT)
        \\print("mkdtemp_ok:", td:sub(1, #ROOT) == ROOT)
        \\print("rm_td:", fs.remove_all(td), fs.remove_all(td))
        \\print("cpus>=1:", os.cpu_count() >= 1, os.cpu_count())
        \\local r_auto = math.rng()
        \\local r_str = math.rng("replay-test")
        \\print("rng:", r_auto:next_u64(), r_str:float(), r_str:int(1, 50), r_str:bool(0.5))
        \\if POSIX_ERRS then
        \\    -- lstat on symlink
        \\    print("lstat:", fs.stat(ROOT .. "/link_a", { follow_symlinks = false }).kind)
        \\    -- not_utf8 naming directory, then skip_non_utf8 = true succeeding
        \\    local ok_u1, err_u1 = pcall(fs.list, ROOT .. "/bad_utf8_dir")
        \\    print("list_utf8:", ok_u1, err_u1)
        \\    local ok_u2, err_u2 = pcall(fs.walk, ROOT .. "/bad_utf8_dir")
        \\    print("walk_utf8:", ok_u2, err_u2)
        \\    print("list_skip_utf8:", table.concat(fs.list(ROOT .. "/bad_utf8_dir", { skip_non_utf8 = true }), ","))
        \\    -- mid-tree permission_denied in walk names the offending subdir
        \\    local ok_w, err_w = pcall(fs.walk, ROOT .. "/locked_walk")
        \\    print("walk_perm:", ok_w, err_w)
        \\    assert(not ok_w and err_w:find("locked_walk/inner", 1, true) ~= nil and err_w:find("permission denied", 1, true) ~= nil)
        \\    -- mid-tree continue-on-error in remove_all deletes sibling_ok and names offending path
        \\    local ok_rm, err_rm = pcall(fs.remove_all, ROOT .. "/rm_tree")
        \\    print("rm_err:", ok_rm, err_rm)
        \\    assert(not ok_rm and err_rm:find("locked_sub", 1, true) ~= nil)
        \\    print("sibling_deleted:", fs.exists(ROOT .. "/rm_tree/sibling_ok"))
        \\    assert(fs.exists(ROOT .. "/rm_tree/sibling_ok") == false)
        \\end
    ;

    const runOne = struct {
        fn go(
            alloc: std.mem.Allocator,
            script: [:0]const u8,
            mode: interp.EffectMode,
            log_bytes: []const u8,
            root_str: []const u8,
            posix_errs: bool,
        ) !RunResult {
            var sys = RealSystem.init(alloc, mio.hostIo(), null);
            defer sys.deinit();
            var vm = try Vm.init(alloc);
            defer vm.deinit();
            var out_buf = std.Io.Writer.Allocating.init(alloc);
            defer out_buf.deinit();
            vm.out = &out_buf.writer;
            try vm.enableSystem(.{ .files = true, .env = true, .random = true });
            if (mode != .replay) vm.system = sys.system();
            vm.effect_log_limit = 0;
            try vm.globals.set(alloc, try vm.heap.internValue("ROOT"), try vm.heap.internValue(root_str));
            try vm.globals.set(alloc, try vm.heap.internValue("POSIX_ERRS"), Value.boolean(posix_errs));
            if (mode == .replay) try effectser.decodeInto(vm.effect_log, alloc, log_bytes);
            vm.effect_mode = mode;
            try util.compileRun(alloc, &vm, script);
            if (mode == .replay) try testing.expectEqual(vm.effect_log.entries.items.len, vm.effect_cursor);
            return .{
                .out = try alloc.dupe(u8, out_buf.writer.buffered()),
                .log = if (mode == .record) try effectser.encodeFile(alloc, vm.effect_log) else try alloc.dupe(u8, ""),
            };
        }
    }.go;

    const rec = try runOne(gpa, src, .record, "", root, check_posix_errs);
    defer rec.deinit(gpa);

    // Restore permissions and DELETE the entire temp tree BEFORE replay!
    if (check_posix_errs) {
        const lp = try std.fmt.allocPrint(gpa, "{s}/locked_walk/inner", .{root});
        defer gpa.free(lp);
        _ = @import("fs_host.zig").chmod(gpa, lp, 0o700);
        const lrm = try std.fmt.allocPrint(gpa, "{s}/rm_tree/locked_sub", .{root});
        defer gpa.free(lrm);
        _ = @import("fs_host.zig").chmod(gpa, lrm, 0o700);
    }
    removeTempRoot(gpa, root);
    try testing.expect(!@import("fs_host.zig").probeExists(io, root));

    // Replay with `vm.system = null` and the entire tree gone!
    const rep = try runOne(gpa, src, .replay, rec.log, root, check_posix_errs);
    defer rep.deinit(gpa);

    try testing.expectEqualStrings(rec.out, rep.out);
}

test "doc 93: symlink cycles, non-cyclic DAG, built-in depth ceiling vs caller max_depth" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = mio.hostIo();
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    // 1. Symlink cycle + non-cyclic DAG.
    var rdir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer rdir.close(io);
    try rdir.createDirPath(io, "cyc/a/b");
    try rdir.writeFile(io, .{ .sub_path = "cyc/a/b/leaf.txt", .data = "hi" });
    try rdir.symLink(io, "..", "cyc/a/b/back_to_a", .{ .is_directory = true });

    try rdir.createDirPath(io, "dag/shared");
    try rdir.writeFile(io, .{ .sub_path = "dag/shared/item.txt", .data = "s" });
    try rdir.createDirPath(io, "dag/branch1");
    try rdir.createDirPath(io, "dag/branch2");
    try rdir.symLink(io, "../shared", "dag/branch1/ref", .{ .is_directory = true });
    try rdir.symLink(io, "../shared", "dag/branch2/ref", .{ .is_directory = true });

    // 2. Deep 260-level directory chain for built-in depth ceiling (256) vs caller max_depth.
    {
        try rdir.createDirPath(io, "deep");
        var cur = try rdir.openDir(io, "deep", .{});
        defer cur.close(io);
        var i: usize = 0;
        while (i < 260) : (i += 1) {
            try cur.createDir(io, "d", .default_dir);
            const next = try cur.openDir(io, "d", .{});
            cur.close(io);
            cur = next;
        }
    }

    const src: [:0]const u8 =
        \\-- Cycle terminates cleanly under follow_symlinks = true
        \\local cw = fs.walk(ROOT .. "/cyc", { follow_symlinks = true })
        \\assert(#cw >= 4)
        \\local cg = fs.glob("**/*.txt", ROOT .. "/cyc", { follow_symlinks = true })
        \\print("cyc_glob:" .. table.concat(cg, ","))
        \\
        \\-- Non-cyclic DAG visits shared subtree through both branches
        \\local dg = fs.glob("branch*/**/*.txt", ROOT .. "/dag", { follow_symlinks = true })
        \\print("dag_glob:" .. table.concat(dg, ","))
        \\
        \\-- Built-in depth ceiling (256) raises limit_exceeded when max_depth is omitted
        \\local ok_deep, err_deep = pcall(fs.walk, ROOT .. "/deep")
        \\assert(not ok_deep and err_deep:find("limit exceeded", 1, true) ~= nil, tostring(err_deep))
        \\
        \\-- Caller-supplied max_depth stops quietly (no error)
        \\local w5 = fs.walk(ROOT .. "/deep", { max_depth = 5 })
        \\assert(#w5 == 5 and w5[5].depth == 5)
        \\local w300 = fs.walk(ROOT .. "/deep", { max_depth = 300 })
        \\assert(#w300 == 260 and w300[260].depth == 260)
        \\
        \\-- remove_all removes the entire 260-deep chain cleanly
        \\assert(fs.remove_all(ROOT .. "/deep") == true)
        \\assert(fs.exists(ROOT .. "/deep") == false)
        \\print("ADVERSARIAL_OK")
    ;
    const r = try runWithReal(gpa, src, .{ .root_global = root });
    defer r.deinit(gpa);
    try testing.expectEqualStrings(
        "cyc_glob:a/b/leaf.txt\n" ++
            "dag_glob:branch1/ref/item.txt,branch2/ref/item.txt\n" ++
            "ADVERSARIAL_OK\n",
        r.out,
    );
}

test "doc 93: remove_all CWD/ancestor/root identity guard and symlink safety via VM" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = mio.hostIo();
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    var rdir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer rdir.close(io);
    try rdir.createDirPath(io, "outside");
    try rdir.writeFile(io, .{ .sub_path = "outside/keep.txt", .data = "safe" });
    try rdir.symLink(io, "outside", "root_link", .{ .is_directory = true });
    try rdir.createDirPath(io, "tree/sub");
    try rdir.writeFile(io, .{ .sub_path = "tree/inside.txt", .data = "stay" });
    try rdir.symLink(io, "../outside", "tree/sub_link", .{ .is_directory = true });

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.Io.Dir.cwd().realPath(io, &cwd_buf);
    const cwd_abs = cwd_buf[0..cwd_len];
    try rdir.symLink(io, cwd_abs, "link_to_cwd", .{ .is_directory = true });

    const src: [:0]const u8 =
        \\local cwd = os.getcwd()
        \\local cwd_base = cwd:match("([^/]+)$")
        \\local unsafe_cases = {
        \\    "", ".", "..", "/", "//",
        \\    cwd, cwd .. "/", cwd .. "//", cwd .. "/.", cwd .. "/..",
        \\    ROOT .. "/root_link/.", ROOT .. "/root_link/..",
        \\    ROOT .. "/tree/.", ROOT .. "/tree/sub/..",
        \\    ROOT .. "/link_to_cwd/.",
        \\    ROOT .. "/link_to_cwd/../" .. cwd_base,
        \\}
        \\for _, p in ipairs(unsafe_cases) do
        \\    local ok, err = pcall(fs.remove_all, p)
        \\    assert(not ok, "should refuse: " .. p)
        \\end
        \\-- Trailing slash on symlink must fail with not a directory and delete NOTHING.
        \\for _, p in ipairs({ ROOT .. "/root_link/", ROOT .. "/root_link//", ROOT .. "/link_to_cwd/" }) do
        \\    local ok, err = pcall(fs.remove_all, p)
        \\    assert(not ok and err:find("not a directory", 1, true) ~= nil, "bad err for " .. p .. ": " .. tostring(err))
        \\end
        \\assert(fs.exists(ROOT .. "/outside/keep.txt") == true)
        \\assert(fs.exists(ROOT .. "/tree/inside.txt") == true)
        \\assert(fs.stat(ROOT .. "/root_link", { follow_symlinks = false }).kind == "symlink")
        \\assert(fs.remove_all(ROOT .. "/root_link") == true)
        \\assert(fs.exists(ROOT .. "/outside/keep.txt") == true)
        \\assert(fs.remove_all(ROOT .. "/tree") == true)
        \\assert(fs.exists(ROOT .. "/outside/keep.txt") == true)
        \\print("GUARD_OK")
    ;
    const r = try runWithReal(gpa, src, .{ .root_global = root });
    defer r.deinit(gpa);
    try testing.expectEqualStrings("GUARD_OK\n", r.out);
}

test "doc 93: remove_all unsafe_path is logged and replayed identically in both error modes" {
    const gpa = testing.allocator;
    const src: [:0]const u8 =
        \\local cwd = os.getcwd()
        \\local ok1, e1 = pcall(fs.remove_all, ".")
        \\local ok2, e2 = pcall(fs.remove_all, cwd)
        \\local ok3, e3 = pcall(fs.remove_all, "")
        \\local ex = fs.exists(".")
        \\print(ok1, e1:find("refusing to remove", 1, true) ~= nil, ok2, e2:find("refusing to remove", 1, true) ~= nil, ok3, e3:find("empty path", 1, true) ~= nil, ex)
    ;

    for ([_]system.IoErrors{ .raise, .lua }) |io_mode| {
        const rec = try runWithReal(gpa, src, .{ .mode = .record, .io_errors = io_mode });
        defer rec.deinit(gpa);
        try testing.expectEqualStrings("false\ttrue\tfalse\ttrue\tfalse\ttrue\ttrue\n", rec.out);

        const rep = try runWithReal(gpa, src, .{ .mode = .replay, .log = rec.log, .io_errors = io_mode });
        defer rep.deinit(gpa);
        try testing.expectEqualStrings(rec.out, rep.out);
    }
}

test "doc 93: malformed replay payloads fail before advancing effect cursor" {
    const gpa = testing.allocator;

    const Payload = union(enum) { bytes: []const u8, int: i64 };
    const Case = struct {
        kind: interp.EffectKind,
        payload: Payload,
        need_io_mode: bool,
        src: [:0]const u8,
    };
    const cases = [_]Case{
        // Truncated fs_list (format 0) for fs.list
        .{ .kind = .fs_list, .payload = .{ .bytes = &.{ 0, 0, 1, 0, 0, 0 } }, .need_io_mode = true, .src = "return fs.list('.')" },
        // Format mismatch (format 0 given to fs.walk expecting format 1)
        .{ .kind = .fs_list, .payload = .{ .bytes = &.{ 0, 0, 0, 0, 0, 0 } }, .need_io_mode = true, .src = "return fs.walk('.')" },
        // Trailing garbage on fs_list ok record
        .{ .kind = .fs_list, .payload = .{ .bytes = &.{ 0, 0, 0, 0, 0, 0, 0xff } }, .need_io_mode = true, .src = "return fs.glob('*', '.')" },
        // Truncated fs_stat
        .{ .kind = .fs_stat, .payload = .{ .bytes = &.{ 0, 1, 2 } }, .need_io_mode = true, .src = "return fs.stat('.')" },
        // Invalid status byte on fs_remove_all
        .{ .kind = .fs_remove_all, .payload = .{ .bytes = &.{99} }, .need_io_mode = true, .src = "return fs.remove_all('x')" },
        // Zero and negative cpu_count
        .{ .kind = .cpu_count, .payload = .{ .int = 0 }, .need_io_mode = false, .src = "return os.cpu_count()" },
        .{ .kind = .cpu_count, .payload = .{ .int = -7 }, .need_io_mode = false, .src = "return os.cpu_count()" },
    };

    for (cases) |c| {
        var log: interp.EffectLog = .{};
        defer log.deinit(gpa);
        if (c.need_io_mode) {
            try log.append(gpa, interp.Effect.of(.io_error_mode, Value.int(0)));
        }
        switch (c.payload) {
            .bytes => |b| try log.appendBytes(gpa, c.kind, b),
            .int => |n| try log.append(gpa, interp.Effect.of(c.kind, Value.int(n))),
        }
        const encoded = try effectser.encodeFile(gpa, &log);
        defer gpa.free(encoded);

        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.{ .files = true, .env = true });
        try effectser.decodeInto(vm.effect_log, gpa, encoded);
        vm.effect_mode = .replay;

        const expected_cursor: usize = if (c.need_io_mode) 1 else 0;
        try testing.expectError(error.EffectKindMismatch, util.compileRun(gpa, &vm, c.src));
        try testing.expectEqual(expected_cursor, vm.effect_cursor);
    }
}

test "doc 93: fs.glob literal prefix preserves depth ceiling, dir matching, and empty explicit root error" {
    const gpa = testing.allocator;
    const io = mio.hostIo();
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    var rdir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer rdir.close(io);
    try rdir.createDirPath(io, "dir");
    try rdir.writeFile(io, .{ .sub_path = "dir/a.txt", .data = "a" });
    // Build a 256-level chain under `root/deep`: `deep` is depth 1, leaf dir is depth 256.
    {
        try rdir.createDirPath(io, "deep");
        var cur = try rdir.openDir(io, "deep", .{});
        defer cur.close(io);
        var i: usize = 0;
        while (i < 256) : (i += 1) {
            try cur.createDir(io, "d", .default_dir);
            const next = try cur.openDir(io, "d", .{});
            cur.close(io);
            cur = next;
        }
    }

    const src: [:0]const u8 =
        \\-- Both `**/*` and `deep/**` hit the built-in 256-level depth ceiling.
        \\local ok1, e1 = pcall(fs.glob, "**/*", ROOT .. "/deep")
        \\assert(not ok1 and e1:find("limit exceeded", 1, true) ~= nil, tostring(e1))
        \\local ok2, e2 = pcall(fs.glob, "d/**", ROOT .. "/deep")
        \\assert(not ok2 and e2:find("limit exceeded", 1, true) ~= nil, tostring(e2))
        \\-- Caller max_depth counts from root, not from after the literal prefix (`d/**` matches entries under `d`).
        \\local g5 = fs.glob("d/**", ROOT .. "/deep", { kinds = { "directory" }, max_depth = 5 })
        \\assert(#g5 == 4 and g5[1] == "d/d" and g5[4] == "d/d/d/d/d", table.concat(g5, ","))
        \\-- Explicit empty root `""` must fail just like `fs.list("")`, never bypass via prefix.
        \\local ok3, e3 = pcall(fs.glob, "dir/*", "")
        \\assert(not ok3, "expected error for explicit empty root")
        \\print("GLOB_PREFIX_OK")
    ;
    const r = try runWithReal(gpa, src, .{ .root_global = root });
    defer r.deinit(gpa);
    try testing.expectEqualStrings("GLOB_PREFIX_OK\n", r.out);
}

test "doc 93: interrupt and debugger terminate polling mid-walk/list/remove_all logs zero effects" {
    const gpa = testing.allocator;
    const io = mio.hostIo();
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    var rdir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer rdir.close(io);
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        var name_buf: [32]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "d{d:0>2}", .{i}) catch unreachable;
        try rdir.createDir(io, name, .default_dir);
    }

    // 1. Interrupt pending on Heap -> `fs.walk` unwinds with `error.Interrupted` and logs 0 effects.
    {
        var sys = RealSystem.init(gpa, io, null);
        defer sys.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.{ .files = true });
        vm.system = sys.system();
        vm.effect_mode = .record;
        // Invoke the registered `fs.walk` native while an interrupt is pending.
        vm.heap.requestInterrupt();
        const fs_val = vm.globals.get(try vm.heap.internValue("fs"));
        const fs_tbl = @import("table.zig").Table.fromHeader(fs_val.asHeap());
        const walk_fn = fs_tbl.get(try vm.heap.internValue("walk"));
        const nat = @import("function.zig").Native.fromHeader(walk_fn.asHeap());
        var out_vals: [4]Value = undefined;
        const arg0 = [_]Value{try vm.heap.internValue(root)};
        try testing.expectError(error.Interrupted, nat.multi.?(@ptrCast(&vm), &arg0, &out_vals));
        try testing.expectEqual(@as(usize, 0), vm.effect_log.entries.items.len);
    }

    // 2. Debugger `flag_terminate` -> `fs.walk`, `fs.list`, `fs.glob`, `fs.remove_all`
    //    all unwind with `error.DebugTerminated` and log 0 effects (and remove_all deletes nothing).
    {
        const DummyDbg = struct {
            fn check(_: *anyopaque, _: *Vm, _: *const @import("bytecode.zig").Proto, _: usize, _: u32) interp.Error!void {}
            fn raise(_: *anyopaque, _: *Vm, _: interp.Error, _: ?Value) void {}
            fn enter(_: *anyopaque, _: *Vm) interp.Error!void {}
            fn leave(_: *anyopaque, _: *Vm) void {}
        };
        var dummy: u8 = 0;
        var hooks: interp.DebugHooks = .{
            .flags = .init(interp.DebugHooks.flag_terminate),
            .ctx = @ptrCast(&dummy),
            .check = &DummyDbg.check,
            .raise = &DummyDbg.raise,
            .protect_enter = &DummyDbg.enter,
            .protect_leave = &DummyDbg.leave,
        };

        var sys = RealSystem.init(gpa, io, null);
        defer sys.deinit();
        var vm = try Vm.init(gpa);
        defer vm.deinit();
        try vm.enableSystem(.{ .files = true });
        vm.system = sys.system();
        vm.effect_mode = .record;
        vm.debug = &hooks;

        const fs_val = vm.globals.get(try vm.heap.internValue("fs"));
        const fs_tbl = @import("table.zig").Table.fromHeader(fs_val.asHeap());
        const root_v = try vm.heap.internValue(root);
        var out_vals: [4]Value = undefined;

        for ([_][]const u8{ "walk", "list", "remove_all" }) |fname| {
            const fval = fs_tbl.get(try vm.heap.internValue(fname));
            const nat = @import("function.zig").Native.fromHeader(fval.asHeap());
            try testing.expectError(error.DebugTerminated, nat.multi.?(@ptrCast(&vm), &.{root_v}, &out_vals));
        }
        const glob_v = fs_tbl.get(try vm.heap.internValue("glob"));
        const glob_nat = @import("function.zig").Native.fromHeader(glob_v.asHeap());
        try testing.expectError(
            error.DebugTerminated,
            glob_nat.multi.?(@ptrCast(&vm), &.{ try vm.heap.internValue("**/*"), root_v }, &out_vals),
        );
        try testing.expectEqual(@as(usize, 0), vm.effect_log.entries.items.len);
        // `remove_all` did not delete `root` when terminated.
        try testing.expect(@import("fs_host.zig").probeExists(io, root));
    }
}

test "doc 93: 100,000-entry scale verification (countable proxies, single fs_list effect, zero leaks)" {
    const gpa = testing.allocator;
    const io = mio.hostIo();
    const root = try makeTempRoot(gpa);
    defer {
        removeTempRoot(gpa, root);
        gpa.free(root);
    }

    // Create 200 subdirs x 500 empty files = 100,000 files (100,200 total entries).
    var rdir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer rdir.close(io);
    var d: usize = 0;
    while (d < 200) : (d += 1) {
        var dbuf: [16]u8 = undefined;
        const dname = std.fmt.bufPrint(&dbuf, "d{d:0>3}", .{d}) catch unreachable;
        try rdir.createDir(io, dname, .default_dir);
        var sub = try rdir.openDir(io, dname, .{});
        defer sub.close(io);
        var f: usize = 0;
        while (f < 500) : (f += 1) {
            var fbuf: [16]u8 = undefined;
            const fname = std.fmt.bufPrint(&fbuf, "f{d:0>3}.txt", .{f}) catch unreachable;
            var file = try sub.createFile(io, fname, .{});
            file.close(io);
        }
    }

    const HostAllocCounter = struct {
        backing: std.mem.Allocator,
        alloc_calls: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.alloc_calls += 1;
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.alloc_calls += 1;
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };
    var host_counter: HostAllocCounter = .{ .backing = gpa };
    var sys = RealSystem.init(host_counter.allocator(), io, null);
    defer sys.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var out_buf = std.Io.Writer.Allocating.init(gpa);
    defer out_buf.deinit();
    vm.out = &out_buf.writer;
    try vm.enableSystem(.{ .files = true });
    vm.system = sys.system();
    vm.effect_mode = .record;
    vm.effect_log_limit = 0; // explicit opt-in for 100k-entry recording
    try vm.globals.set(gpa, try vm.heap.internValue("ROOT"), try vm.heap.internValue(root));

    const src: [:0]const u8 =
        \\local g_one = fs.glob("d000/*.txt", ROOT)
        \\local g_all = fs.glob("**/*.txt", ROOT)
        \\local w_all = fs.walk(ROOT)
        \\local rm = fs.remove_all(ROOT)
        \\local gone = fs.exists(ROOT)
        \\print(#g_one, #g_all, #w_all, rm, gone)
    ;
    try util.compileRun(gpa, &vm, src);
    try testing.expectEqualStrings("500\t100000\t100200\ttrue\tfalse\n", out_buf.writer.buffered());

    // Countable proxy (Rule #22): exactly 6 effects total (1 io_error_mode + 3 fs_list + 1 fs_remove_all + 1 fs_probe),
    // proving single-record encoding with zero per-entry effects.
    try testing.expectEqual(@as(usize, 6), vm.effect_log.entries.items.len);
    try testing.expectEqual(interp.EffectKind.io_error_mode, vm.effect_log.entries.items[0].kind);
    try testing.expectEqual(interp.EffectKind.fs_list, vm.effect_log.entries.items[1].kind);
    try testing.expectEqual(interp.EffectKind.fs_list, vm.effect_log.entries.items[2].kind);
    try testing.expectEqual(interp.EffectKind.fs_list, vm.effect_log.entries.items[3].kind);
    try testing.expectEqual(interp.EffectKind.fs_remove_all, vm.effect_log.entries.items[4].kind);
    try testing.expectEqual(interp.EffectKind.fs_probe, vm.effect_log.entries.items[5].kind);
    // Flat scratch arenas: across 100,200 entries (glob + walk + remove_all),
    // host allocations grow logarithmically (< 500 vs >= 100,000 per-entry).
    try testing.expect(host_counter.alloc_calls < 500);
}
