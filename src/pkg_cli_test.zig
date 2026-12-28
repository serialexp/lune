//! End-to-end integration and §12 scale tests for `pkg_cli` (doc 92 §8, §12).

const std = @import("std");
const mahina = @import("mahina");
const pkg_http = @import("pkg_http.zig");
const pkg_registry = @import("pkg_registry.zig");
const pkg_cli = @import("pkg_cli.zig");

const pkg = mahina.pkg;
const archive = pkg.archive;
const cache = pkg.cache;
const credentials = pkg.credentials;
const lockfile = pkg.lockfile;
const manifest = pkg.manifest;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

fn runCliCapture(
    ctx_in: pkg_cli.RunContext,
    subcmd: []const u8,
    args: []const []const u8,
    out_buf: *Io.Writer.Allocating,
    err_buf: *Io.Writer.Allocating,
) u8 {
    var ctx = ctx_in;
    ctx.stdout = &out_buf.writer;
    ctx.stderr = &err_buf.writer;
    return pkg_cli.run(&ctx, subcmd, args);
}

const MockPkg = struct {
    ns: []const u8,
    name: []const u8,
    version: []const u8,
    tar_gz: []u8,
    sha256: [64]u8,
};

const MockIndex = struct {
    ns: []const u8,
    name: []const u8,
    ndjson: []u8,
    etag: []const u8,
};

const MockRegistry = struct {
    gpa: Allocator,
    pkgs: std.ArrayList(MockPkg) = .empty,
    indexes: std.ArrayList(MockIndex) = .empty,

    fn init(gpa: Allocator) MockRegistry {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *MockRegistry) void {
        for (self.pkgs.items) |p| self.gpa.free(p.tar_gz);
        self.pkgs.deinit(self.gpa);
        for (self.indexes.items) |idx| self.gpa.free(idx.ndjson);
        self.indexes.deinit(self.gpa);
    }

    fn addPkg(
        self: *MockRegistry,
        ns: []const u8,
        name: []const u8,
        version: []const u8,
        mahina_req: []const u8,
        deps_toml: []const u8,
        init_mah: []const u8,
    ) ![64]u8 {
        const man = try std.fmt.allocPrint(self.gpa,
            \\version = 1
            \\[package]
            \\name = "{s}/{s}"
            \\version = "{s}"
            \\mahina = "{s}"
            \\{s}
        , .{ ns, name, version, mahina_req, deps_toml });
        defer self.gpa.free(man);

        const tar = try archive.buildTarGz(self.gpa, &.{
            .{ .path = "mahina.toml", .content = man },
            .{ .path = "init.mah", .content = init_mah },
        });
        errdefer self.gpa.free(tar);
        const sha = cache.sha256HexBytes(tar);
        try self.pkgs.append(self.gpa, .{
            .ns = ns,
            .name = name,
            .version = version,
            .tar_gz = tar,
            .sha256 = sha,
        });
        return sha;
    }

    fn setIndex(self: *MockRegistry, ns: []const u8, name: []const u8, ndjson: []const u8, etag: []const u8) !void {
        const dup = try self.gpa.dupe(u8, ndjson);
        errdefer self.gpa.free(dup);
        try self.indexes.append(self.gpa, .{
            .ns = ns,
            .name = name,
            .ndjson = dup,
            .etag = etag,
        });
    }

    fn handle(ctx: *anyopaque, _: Allocator, req: pkg_http.TestRequest) pkg_http.TestResponse {
        const self: *MockRegistry = @ptrCast(@alignCast(ctx));
        if (req.user_agent == null or !std.mem.eql(u8, req.user_agent.?, "mahina")) {
            return .{ .status_line = "400 Bad Request", .body = "bad ua" };
        }
        const prefix = "/api/v1/mahina/";
        if (!std.mem.startsWith(u8, req.target, prefix)) {
            return .{ .status_line = "404 Not Found" };
        }
        const rest = req.target[prefix.len..];
        const slash1 = std.mem.indexOfScalar(u8, rest, '/') orelse return .{ .status_line = "404 Not Found" };
        const ns = rest[0..slash1];
        const after_ns = rest[slash1 + 1 ..];

        if (std.mem.indexOfScalar(u8, after_ns, '/')) |slash2| {
            // Download: `<ns>/<name>/<ver>/download`
            const name = after_ns[0..slash2];
            const after_name = after_ns[slash2 + 1 ..];
            if (!std.mem.endsWith(u8, after_name, "/download")) return .{ .status_line = "404 Not Found" };
            const version = after_name[0 .. after_name.len - "/download".len];
            for (self.pkgs.items) |p| {
                if (std.mem.eql(u8, p.ns, ns) and std.mem.eql(u8, p.name, name) and std.mem.eql(u8, p.version, version)) {
                    return .{ .status_line = "200 OK", .body = p.tar_gz };
                }
            }
            return .{ .status_line = "404 Not Found" };
        } else {
            // Index: `<ns>/<name>`
            const name = after_ns;
            for (self.indexes.items) |idx| {
                if (std.mem.eql(u8, idx.ns, ns) and std.mem.eql(u8, idx.name, name)) {
                    if (req.if_none_match) |inm| {
                        if (std.mem.eql(u8, inm, idx.etag)) {
                            return .{ .status_line = "304 Not Modified", .etag = idx.etag };
                        }
                    }
                    return .{
                        .status_line = "200 OK",
                        .etag = idx.etag,
                        .content_type = "application/x-ndjson",
                        .body = idx.ndjson,
                    };
                }
            }
            return .{ .status_line = "404 Not Found" };
        }
    }
};

fn makeTempWorkspace(gpa: Allocator, io: Io) !struct { tmp: std.testing.TmpDir, root: [:0]u8 } {
    var tmp = std.testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    return .{ .tmp = tmp, .root = root };
}

test "pkg_cli: full command lifecycle (add, update, install --locked, show, VM run, cache verify/clean, remove)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ws = try makeTempWorkspace(gpa, io);
    defer ws.tmp.cleanup();
    defer gpa.free(ws.root);

    const proj_dir = try std.fs.path.join(gpa, &.{ ws.root, "app" });
    defer gpa.free(proj_dir);
    const util_dir = try std.fs.path.join(gpa, &.{ ws.root, "util" });
    defer gpa.free(util_dir);
    const pkg_cache = try std.fs.path.join(gpa, &.{ ws.root, "cache", "packages" });
    defer gpa.free(pkg_cache);
    const idx_cache = try std.fs.path.join(gpa, &.{ ws.root, "cache", "indexes" });
    defer gpa.free(idx_cache);
    const lock_dir = try std.fs.path.join(gpa, &.{ ws.root, "cache", "locks" });
    defer gpa.free(lock_dir);
    try Dir.cwd().createDirPath(io, proj_dir);
    try Dir.cwd().createDirPath(io, util_dir);

    // Create local path dependency `../util`.
    {
        const util_init = try std.fs.path.join(gpa, &.{ util_dir, "init.mah" });
        defer gpa.free(util_init);
        const f = try Dir.cwd().createFile(io, util_init, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "return { label = function() return 'local-util' end }\n");
    }

    var mock = MockRegistry.init(gpa);
    defer mock.deinit();

    // Populate registry packages:
    // - std/time: 1.0.0, 1.1.0
    const sha_time_100 = try mock.addPkg("std", "time", "1.0.0", "0.2.0", "", "return { ver = function() return 'time-1.0.0' end }\n");
    const sha_time_110 = try mock.addPkg("std", "time", "1.1.0", "0.2.0", "", "return { ver = function() return 'time-1.1.0' end }\n");
    {
        const ndj = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":1,"mahina":"0.2","deps":{{}},"yanked":false}}
            \\{{"version":"1.1.0","sha256":"{s}","size":1,"mahina":"0.2","deps":{{}},"yanked":false}}
            \\
        , .{ &sha_time_100, &sha_time_110 });
        defer gpa.free(ndj);
        try mock.setIndex("std", "time", ndj, "\"time-v1\"");
    }

    // - std/csv: 1.0.0, 1.2.0 (depends on std/time@1.0), 2.0.0, 2.1.0-rc.1 (pre), 2.2.0 (yanked)
    const sha_csv_100 = try mock.addPkg("std", "csv", "1.0.0", "0.2.0", "", "return { greet = function() return 'csv-1.0.0' end }\n");
    const sha_csv_120 = try mock.addPkg(
        "std",
        "csv",
        "1.2.0",
        "0.2.0",
        "[dependencies]\ntime = \"std/time@1.0\"\n",
        "local t = require('time')\nreturn { greet = function() return 'csv-1.2.0:' .. t.ver() end }\n",
    );
    const sha_csv_200 = try mock.addPkg("std", "csv", "2.0.0", "0.2.0", "", "return { greet = function() return 'csv-2.0.0' end }\n");
    const sha_csv_210rc = try mock.addPkg("std", "csv", "2.1.0-rc.1", "0.2.0", "", "return { greet = function() return 'csv-rc' end }\n");
    const sha_csv_220 = try mock.addPkg("std", "csv", "2.2.0", "0.2.0", "", "return { greet = function() return 'csv-yanked' end }\n");
    {
        const ndj = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":1,"mahina":"0.2","deps":{{}},"yanked":false}}
            \\{{"version":"1.2.0","sha256":"{s}","size":1,"mahina":"0.2","deps":{{"time":"std/time@1.0"}},"yanked":false}}
            \\{{"version":"2.0.0","sha256":"{s}","size":1,"mahina":"0.2","deps":{{}},"yanked":false}}
            \\{{"version":"2.1.0-rc.1","sha256":"{s}","size":1,"mahina":"0.2","deps":{{}},"yanked":false}}
            \\{{"version":"2.2.0","sha256":"{s}","size":1,"mahina":"0.2","deps":{{}},"yanked":true}}
            \\
        , .{ &sha_csv_100, &sha_csv_120, &sha_csv_200, &sha_csv_210rc, &sha_csv_220 });
        defer gpa.free(ndj);
        try mock.setIndex("std", "csv", ndj, "\"csv-v1\"");
    }

    // - acme/csv: 1.0.0 (to test short-name collision + --as)
    const sha_acme_csv = try mock.addPkg("acme", "csv", "1.0.0", "0.2.0", "", "return { tag = function() return 'acme-1.0.0' end }\n");
    {
        const ndj = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":1,"mahina":"0.2","deps":{{}},"yanked":false}}
            \\
        , .{&sha_acme_csv});
        defer gpa.free(ndj);
        try mock.setIndex("acme", "csv", ndj, "\"acme-csv-v1\"");
    }

    // - acme/future: 1.0.0 requiring mahina = "9.0.0"
    const sha_future = try mock.addPkg("acme", "future", "1.0.0", "9.0.0", "", "return 1\n");
    {
        const ndj = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":1,"mahina":"9.0.0","deps":{{}},"yanked":false}}
            \\
        , .{&sha_future});
        defer gpa.free(ndj);
        try mock.setIndex("acme", "future", ndj, "\"future-v1\"");
    }

    const srv = try pkg_http.LoopbackTestServer.start(gpa, io, &mock, MockRegistry.handle);
    defer srv.stop();
    const srv_origin = try srv.originAlloc(gpa);
    defer gpa.free(srv_origin);

    // Create project mahina.toml with comments that must be preserved across edits.
    const manifest_path = try std.fs.path.join(gpa, &.{ proj_dir, "mahina.toml" });
    defer gpa.free(manifest_path);
    const lock_path = try std.fs.path.join(gpa, &.{ proj_dir, lockfile.file_name });
    defer gpa.free(lock_path);

    {
        const f = try Dir.cwd().createFile(io, manifest_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\# Project comment preserved
            \\version = 1
            \\
            \\[package]
            \\name = "demo/app"
            \\version = "0.1.0"
            \\mahina = "0.2.0"
            \\
        );
    }

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("MAHINA_TOKEN", "secret-must-not-leak-to-guest");
    try env_map.put("MAHINA_TOKEN_ORIGIN", "https://gothab.io");
    try env_map.put("PKG_TEST_VISIBLE", "yes");

    var creds = credentials.Store.initEmpty(gpa);
    defer creds.deinit();

    var dummy_out: Io.Writer.Allocating = .init(gpa);
    defer dummy_out.deinit();
    var dummy_err: Io.Writer.Allocating = .init(gpa);
    defer dummy_err.deinit();

    var stats: pkg_registry.FetchStats = .{};
    const base_ctx: pkg_cli.RunContext = .{
        .gpa = gpa,
        .io = io,
        .environ_map = &env_map,
        .cwd = proj_dir,
        .stop_dir = ws.root,
        .pkg_cache_root = pkg_cache,
        .index_cache_root = idx_cache,
        .lock_dir_root = lock_dir,
        .current_mahina_override = "0.2.0",
        .creds_override = &creds,
        .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
        .stats = &stats,
        .stdout = &dummy_out.writer,
        .stderr = &dummy_err.writer,
    };

    // 1. `mahina add csv` -> resolves `std/csv`, picks newest non-yanked release `2.0.0` (skips 2.1.0-rc.1 and yanked 2.2.0).
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const code = runCliCapture(base_ctx, "add", &.{"csv"}, &out, &err_w);
        try std.testing.expectEqual(@as(u8, 0), code);
        const m_txt = try Dir.cwd().readFileAlloc(io, manifest_path, gpa, .limited(65536));
        defer gpa.free(m_txt);
        try std.testing.expect(std.mem.indexOf(u8, m_txt, "# Project comment preserved") != null);
        try std.testing.expect(std.mem.indexOf(u8, m_txt, "csv = \"std/csv@2.0.0\"") != null);
    }

    // 2. `mahina add std/csv@1.0` -> updates existing `csv` to 1.0, then `mahina update` raises it to 1.2.0 (same line, NOT 2.0.0) and pulls transitive `std/time@1.0.0`.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "add", &.{"std/csv@1.0"}, &out, &err_w));

        out.clearRetainingCapacity();
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "update", &.{}, &out, &err_w));

        const m_txt = try Dir.cwd().readFileAlloc(io, manifest_path, gpa, .limited(65536));
        defer gpa.free(m_txt);
        try std.testing.expect(std.mem.indexOf(u8, m_txt, "csv = \"std/csv@1.2.0\"") != null);

        // `update time` must fail: update only changes the project's own dependencies (§8).
        out.clearRetainingCapacity();
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 1), runCliCapture(base_ctx, "update", &.{"time"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "not in mahina.toml") != null);
    }

    // 3. Built-in module name refusal, short-name collision suggesting `--as`, and path dep add.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();

        try std.testing.expectEqual(@as(u8, 1), runCliCapture(base_ctx, "add", &.{"std/string@1.0"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "--as") != null);

        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 1), runCliCapture(base_ctx, "add", &.{"acme/csv@1.0"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "--as") != null);

        // With `--as acme-csv` it succeeds (doc 92 §3: `[a-z][a-z0-9-]{0,63}`).
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "add", &.{ "acme/csv@1.0", "--as", "acme-csv" }, &out, &err_w));

        // Add local path dependency `path:../util`.
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "add", &.{"path:../util"}, &out, &err_w));
    }

    // 4. `mahina` version mismatch fails BEFORE touching mahina.toml or mahina-packages.lock!
    {
        const before_m = try Dir.cwd().readFileAlloc(io, manifest_path, gpa, .limited(65536));
        defer gpa.free(before_m);
        const before_l = try Dir.cwd().readFileAlloc(io, lock_path, gpa, .limited(65536));
        defer gpa.free(before_l);

        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try std.testing.expectEqual(@as(u8, 1), runCliCapture(base_ctx, "add", &.{"acme/future@1.0"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "9.0.0") != null);

        const after_m = try Dir.cwd().readFileAlloc(io, manifest_path, gpa, .limited(65536));
        defer gpa.free(after_m);
        const after_l = try Dir.cwd().readFileAlloc(io, lock_path, gpa, .limited(65536));
        defer gpa.free(after_l);
        try std.testing.expectEqualStrings(before_m, after_m);
        try std.testing.expectEqualStrings(before_l, after_l);
    }

    // 5. `install --locked` succeeds with 0 index requests when up to date, and fails when manifest changes.
    {
        var locked_stats: pkg_registry.FetchStats = .{};
        var lctx = base_ctx;
        lctx.stats = &locked_stats;

        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(lctx, "install", &.{"--locked"}, &out, &err_w));
        try std.testing.expectEqual(@as(usize, 0), locked_stats.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), locked_stats.archive_downloads.load(.monotonic));

        // Perturb manifest and verify `--locked` refuses without modifying lockfile.
        const saved_m = try Dir.cwd().readFileAlloc(io, manifest_path, gpa, .limited(65536));
        defer gpa.free(saved_m);
        const edited = try pkg.manifest_edit.changeDependency(gpa, saved_m, "csv", "std/csv@1.0.0");
        defer gpa.free(edited);
        {
            const f = try Dir.cwd().createFile(io, manifest_path, .{ .truncate = true });
            defer f.close(io);
            try f.writeStreamingAll(io, edited);
        }
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 1), runCliCapture(lctx, "install", &.{"--locked"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "out of date") != null);
        // Restore manifest.
        {
            const f = try Dir.cwd().createFile(io, manifest_path, .{ .truncate = true });
            defer f.close(io);
            try f.writeStreamingAll(io, saved_m);
        }
    }

    // 6. `show` (offline) for transitive (`time`) and path (`util`) packages.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "show", &.{"time"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "package: std/time") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "version: 1.0.0") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "std/csv@1.2.0 (as time)") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "not installed") == null);

        out.clearRetainingCapacity();
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "show", &.{"util"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "package: path:../util") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "project (as util)") != null);
    }

    // 7. End-to-end VM run: load installed project via `pkg.project.loadForScript` + `RealSystem`
    // and execute a script requiring direct + transitive registry packages, path dep, AND verifying MAHINA_TOKEN is stripped.
    {
        const script_path = try std.fs.path.join(gpa, &.{ proj_dir, "main.mah" });
        defer gpa.free(script_path);
        const script_src: [:0]const u8 =
            \\local csv = require("csv")
            \\local acme = require("acme-csv")
            \\local util = require("util")
            \\local tok = os.getenv("MAHINA_TOKEN")
            \\local orig = os.getenv("MAHINA_TOKEN_ORIGIN")
            \\local vis = os.getenv("PKG_TEST_VISIBLE")
            \\print(csv.greet() .. "|" .. acme.tag() .. "|" .. util.label() .. "|" .. tostring(tok) .. "|" .. tostring(orig) .. "|" .. tostring(vis))
            \\
        ;
        {
            const f = try Dir.cwd().createFile(io, script_path, .{ .truncate = true });
            defer f.close(io);
            try f.writeStreamingAll(io, script_src);
        }

        var loaded = try pkg.project.loadForScript(gpa, io, script_path, .{
            .stop_dir = ws.root,
            .cache_root = pkg_cache,
        });
        defer loaded.deinit(gpa);
        try std.testing.expect(loaded == .loaded);

        var vm = try mahina.interp.Vm.init(gpa);
        defer vm.deinit();
        var real_sys = mahina.host_system.RealSystem.init(gpa, io, &env_map);
        defer real_sys.deinit();
        vm.system = real_sys.system();
        try vm.enableSystem(.all);
        try vm.setPackageMap(loaded.loaded.map, loaded.loaded.reader());

        var captured: Io.Writer.Allocating = .init(gpa);
        defer captured.deinit();
        vm.out = &captured.writer;

        var diags = mahina.diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var ast = try mahina.parser.parse(gpa, script_src, &diags);
        defer ast.deinit();
        try std.testing.expect(!diags.hasErrors());
        var chunk = try mahina.compiler.compileWithOptions(gpa, vm.heap, script_src, ast.root, &diags, .{
            .known_globals = &mahina.interp.builtin_global_names,
            .chunk_name = script_path,
        });
        defer chunk.deinit();
        try std.testing.expect(!diags.hasErrors());

        _ = try vm.run(chunk.proto);
        try std.testing.expectEqualStrings("csv-1.2.0:time-1.0.0|acme-1.0.0|local-util|nil|nil|yes\n", captured.written());
    }

    // 8. `cache verify` clean, then tamper one file and verify it exits 1; then `cache clean`.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "cache", &.{"verify"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "damaged 0") != null);

        // Tamper std/time@1.0.0 init.mah
        const time_dir = try cache.packageDir(gpa, pkg_cache, .{
            .origin = manifest.default_registry_origin,
            .namespace = "std",
            .name = "time",
            .version = "1.0.0",
            .sha256 = sha_time_100,
        });
        defer gpa.free(time_dir);
        const init_path = try std.fs.path.join(gpa, &.{ time_dir, "init.mah" });
        defer gpa.free(init_path);
        cache.setPathPermissions(Dir.cwd(), io, init_path, cache.writableFilePerms()) catch {};
        {
            const f = try Dir.cwd().createFile(io, init_path, .{ .truncate = true });
            defer f.close(io);
            try f.writeStreamingAll(io, "-- tampered\n");
        }

        out.clearRetainingCapacity();
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 1), runCliCapture(base_ctx, "cache", &.{"verify"}, &out, &err_w));
        try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "file_mismatch") != null);

        out.clearRetainingCapacity();
        err_w.clearRetainingCapacity();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "cache", &.{"clean"}, &out, &err_w));
    }

    // 9. `remove`: removing acme-csv and util updates lockfile; removing last dep (`csv`) deletes lockfile.
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "remove", &.{"acme-csv"}, &out, &err_w));
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "remove", &.{"util"}, &out, &err_w));
        try std.testing.expectEqual(@as(u8, 0), runCliCapture(base_ctx, "remove", &.{"csv"}, &out, &err_w));
        try std.testing.expectError(error.FileNotFound, Dir.cwd().statFile(io, lock_path, .{}));
    }
}

test "pkg_cli scale: large archive streams with O(1) peak heap (doc 92 §12)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ws = try makeTempWorkspace(gpa, io);
    defer ws.tmp.cleanup();
    defer gpa.free(ws.root);

    const proj_dir = try std.fs.path.join(gpa, &.{ ws.root, "bigapp" });
    defer gpa.free(proj_dir);
    const pkg_cache = try std.fs.path.join(gpa, &.{ ws.root, "cache", "packages" });
    defer gpa.free(pkg_cache);
    const idx_cache = try std.fs.path.join(gpa, &.{ ws.root, "cache", "indexes" });
    defer gpa.free(idx_cache);
    const lock_dir = try std.fs.path.join(gpa, &.{ ws.root, "cache", "locks" });
    defer gpa.free(lock_dir);
    try Dir.cwd().createDirPath(io, proj_dir);

    // Build a 10 MiB unpacked .mah file (highly compressible so packed << 4 MiB).
    const big_size: usize = 10 * 1024 * 1024;
    const big_buf = try gpa.alloc(u8, big_size);
    defer gpa.free(big_buf);
    const header = "-- large streaming archive scale test\nlocal s = [[\n";
    const footer = "\n]]\nreturn #s\n";
    @memcpy(big_buf[0..header.len], header);
    @memset(big_buf[header.len .. big_size - footer.len], 'a');
    @memcpy(big_buf[big_size - footer.len ..], footer);

    var mock = MockRegistry.init(gpa);
    defer mock.deinit();
    const sha_big = try mock.addPkg("acme", "big", "1.0.0", "0.2.0", "", big_buf);
    {
        const ndj = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":{d},"mahina":"0.2","deps":{{}},"yanked":false}}
            \\
        , .{ &sha_big, mock.pkgs.items[0].tar_gz.len });
        defer gpa.free(ndj);
        try mock.setIndex("acme", "big", ndj, "\"big-v1\"");
    }

    const srv = try pkg_http.LoopbackTestServer.start(gpa, io, &mock, MockRegistry.handle);
    defer srv.stop();
    const srv_origin = try srv.originAlloc(gpa);
    defer gpa.free(srv_origin);

    const manifest_path = try std.fs.path.join(gpa, &.{ proj_dir, "mahina.toml" });
    defer gpa.free(manifest_path);
    {
        const f = try Dir.cwd().createFile(io, manifest_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\version = 1
            \\[dependencies]
            \\big = "acme/big@1.0.0"
            \\
        );
    }

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    var creds = credentials.Store.initEmpty(gpa);
    defer creds.deinit();

    // Measure client peak heap independently of the in-process mock server.
    var tracker = mahina.mem.TrackingAllocator.init(gpa);
    const tgpa = tracker.allocator();

    var out: Io.Writer.Allocating = .init(tgpa);
    defer out.deinit();
    var err_w: Io.Writer.Allocating = .init(tgpa);
    defer err_w.deinit();

    const ctx: pkg_cli.RunContext = .{
        .gpa = tgpa,
        .io = io,
        .environ_map = &env_map,
        .cwd = proj_dir,
        .stop_dir = ws.root,
        .pkg_cache_root = pkg_cache,
        .index_cache_root = idx_cache,
        .lock_dir_root = lock_dir,
        .current_mahina_override = "0.2.0",
        .creds_override = &creds,
        .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
        .stdout = &out.writer,
        .stderr = &err_w.writer,
    };

    try std.testing.expectEqual(@as(u8, 0), pkg_cli.run(&ctx, "install", &.{}));
    // 10 MiB unpacked archive must stream with < 2 MiB peak heap!
    try std.testing.expect(tracker.stats.peak_bytes < 2 * 1024 * 1024);

    // Verify unpacked 10 MiB file matches kept archive cleanly.
    var report = try cache.verify(gpa, io, pkg_cache);
    defer report.deinit(gpa);
    try std.testing.expect(report.isClean());
    try std.testing.expectEqual(@as(usize, 1), report.ok);
}

test "pkg_cli scale: 200-package DAG install bounds index fetches, concurrency <= 16, and hits 304 ETag cache (doc 92 §12)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ws = try makeTempWorkspace(gpa, io);
    defer ws.tmp.cleanup();
    defer gpa.free(ws.root);

    const proj_dir = try std.fs.path.join(gpa, &.{ ws.root, "manyapp" });
    defer gpa.free(proj_dir);
    const pkg_cache = try std.fs.path.join(gpa, &.{ ws.root, "cache", "packages" });
    defer gpa.free(pkg_cache);
    const idx_cache = try std.fs.path.join(gpa, &.{ ws.root, "cache", "indexes" });
    defer gpa.free(idx_cache);
    const lock_dir = try std.fs.path.join(gpa, &.{ ws.root, "cache", "locks" });
    defer gpa.free(lock_dir);
    try Dir.cwd().createDirPath(io, proj_dir);

    const num_pkgs: usize = 200;
    const num_hubs: usize = 10;

    var mock = MockRegistry.init(gpa);
    defer mock.deinit();

    var names: [num_pkgs][]u8 = undefined;
    var etags: [num_pkgs][]u8 = undefined;
    var built: usize = 0;
    defer {
        for (0..built) |i| {
            gpa.free(names[i]);
            gpa.free(etags[i]);
        }
    }

    for (0..num_pkgs) |i| {
        names[i] = try std.fmt.allocPrint(gpa, "p{d}", .{i});
        etags[i] = try std.fmt.allocPrint(gpa, "\"etag-{d}\"", .{i});
        built += 1;
    }

    // Build a 200-package DAG:
    // - p0..p9 are hubs (direct deps of project); each hub depends on 19 leaves (p10..p199) + next hub.
    for (0..num_pkgs) |i| {
        var deps_toml: std.ArrayList(u8) = .empty;
        defer deps_toml.deinit(gpa);
        var deps_json: std.ArrayList(u8) = .empty;
        defer deps_json.deinit(gpa);
        try deps_json.append(gpa, '{');
        var first_dep = true;

        if (i < num_hubs) {
            try deps_toml.appendSlice(gpa, "[dependencies]\n");
            const start = num_hubs + i * 19;
            const end = @min(start + 19, num_pkgs);
            for (start..end) |leaf| {
                try deps_toml.print(gpa, "{s} = \"acme/{s}@1.0.0\"\n", .{ names[leaf], names[leaf] });
                if (!first_dep) try deps_json.append(gpa, ',');
                first_dep = false;
                try deps_json.print(gpa, "\"{s}\":\"acme/{s}@1.0.0\"", .{ names[leaf], names[leaf] });
            }
            if (i + 1 < num_hubs) {
                const next_hub = i + 1;
                try deps_toml.print(gpa, "{s} = \"acme/{s}@1.0.0\"\n", .{ names[next_hub], names[next_hub] });
                if (!first_dep) try deps_json.append(gpa, ',');
                first_dep = false;
                try deps_json.print(gpa, "\"{s}\":\"acme/{s}@1.0.0\"", .{ names[next_hub], names[next_hub] });
            }
        }
        try deps_json.append(gpa, '}');

        const sha = try mock.addPkg("acme", names[i], "1.0.0", "0.2.0", deps_toml.items, "return 1\n");
        const ndj = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":{d},"mahina":"0.2","deps":{s},"yanked":false}}
            \\
        , .{ &sha, mock.pkgs.items[i].tar_gz.len, deps_json.items });
        defer gpa.free(ndj);
        try mock.setIndex("acme", names[i], ndj, etags[i]);
    }

    const srv = try pkg_http.LoopbackTestServer.start(gpa, io, &mock, MockRegistry.handle);
    defer srv.stop();
    const srv_origin = try srv.originAlloc(gpa);
    defer gpa.free(srv_origin);

    const manifest_path = try std.fs.path.join(gpa, &.{ proj_dir, "mahina.toml" });
    defer gpa.free(manifest_path);
    const lock_path = try std.fs.path.join(gpa, &.{ proj_dir, lockfile.file_name });
    defer gpa.free(lock_path);

    {
        var mbuf: std.ArrayList(u8) = .empty;
        defer mbuf.deinit(gpa);
        try mbuf.appendSlice(gpa, "version = 1\n[dependencies]\n");
        for (0..num_hubs) |h| {
            try mbuf.print(gpa, "{s} = \"acme/{s}@1.0.0\"\n", .{ names[h], names[h] });
        }
        const f = try Dir.cwd().createFile(io, manifest_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, mbuf.items);
    }

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    var creds = credentials.Store.initEmpty(gpa);
    defer creds.deinit();

    // 1. Cold install: every package fetched once (200 index requests, <= 16 concurrent, 200 downloads).
    var cold_stats: pkg_registry.FetchStats = .{};
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const ctx: pkg_cli.RunContext = .{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = proj_dir,
            .stop_dir = ws.root,
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .lock_dir_root = lock_dir,
            .current_mahina_override = "0.2.0",
            .creds_override = &creds,
            .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
            .stats = &cold_stats,
            .stdout = &out.writer,
            .stderr = &err_w.writer,
        };
        try std.testing.expectEqual(@as(u8, 0), pkg_cli.run(&ctx, "install", &.{}));
        try std.testing.expectEqual(@as(usize, num_pkgs), cold_stats.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, num_pkgs), cold_stats.archive_downloads.load(.monotonic));
        try std.testing.expect(cold_stats.max_concurrent.load(.monotonic) <= pkg_registry.max_concurrency);
        try std.testing.expect(srv.max_active_handlers.load(.monotonic) <= pkg_registry.max_concurrency);
    }

    // 2. Warm `install --locked`: 0 index fetches, 0 downloads, 200 cache hits.
    var warm_locked_stats: pkg_registry.FetchStats = .{};
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const ctx: pkg_cli.RunContext = .{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = proj_dir,
            .stop_dir = ws.root,
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .lock_dir_root = lock_dir,
            .current_mahina_override = "0.2.0",
            .creds_override = &creds,
            .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
            .stats = &warm_locked_stats,
            .stdout = &out.writer,
            .stderr = &err_w.writer,
        };
        try std.testing.expectEqual(@as(u8, 0), pkg_cli.run(&ctx, "install", &.{"--locked"}));
        try std.testing.expectEqual(@as(usize, 0), warm_locked_stats.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), warm_locked_stats.archive_downloads.load(.monotonic));
        try std.testing.expectEqual(@as(usize, num_pkgs), warm_locked_stats.archive_cache_hits.load(.monotonic));
    }

    // 3. Re-resolve (delete lockfile) with warm ETag index cache + warm package cache:
    // 200/200 304 Not Modified hits, 0 bytes downloaded, 0 archive downloads!
    try Dir.cwd().deleteFile(io, lock_path);
    var re_stats: pkg_registry.FetchStats = .{};
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err_w: Io.Writer.Allocating = .init(gpa);
        defer err_w.deinit();
        const ctx: pkg_cli.RunContext = .{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = proj_dir,
            .stop_dir = ws.root,
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .lock_dir_root = lock_dir,
            .current_mahina_override = "0.2.0",
            .creds_override = &creds,
            .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
            .stats = &re_stats,
            .stdout = &out.writer,
            .stderr = &err_w.writer,
        };
        try std.testing.expectEqual(@as(u8, 0), pkg_cli.run(&ctx, "install", &.{}));
        try std.testing.expectEqual(@as(usize, num_pkgs), re_stats.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, num_pkgs), re_stats.index_304_hits.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 0), re_stats.bytes_downloaded.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), re_stats.archive_downloads.load(.monotonic));
        try std.testing.expectEqual(@as(usize, num_pkgs), re_stats.archive_cache_hits.load(.monotonic));
    }
}

test "pkg_cli: install --locked with zero dependencies fails on unreadable lockfile" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var ws = try makeTempWorkspace(gpa, io);
    defer ws.tmp.cleanup();
    defer gpa.free(ws.root);

    const proj_dir = try std.fs.path.join(gpa, &.{ ws.root, "emptyapp" });
    defer gpa.free(proj_dir);
    const pkg_cache = try std.fs.path.join(gpa, &.{ ws.root, "cache", "packages" });
    defer gpa.free(pkg_cache);
    const lock_dir = try std.fs.path.join(gpa, &.{ ws.root, "cache", "locks" });
    defer gpa.free(lock_dir);

    _ = try Dir.cwd().createDirPathStatus(io, proj_dir, .default_dir);
    const manifest_path = try std.fs.path.join(gpa, &.{ proj_dir, "mahina.toml" });
    defer gpa.free(manifest_path);
    {
        const f = try Dir.cwd().createFile(io, manifest_path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, "version = 1\n");
    }

    // Create a directory at `mahina-packages.lock` so reading it fails with `IsDir`
    // (non-FileNotFound) portably across platforms.
    const lock_path = try std.fs.path.join(gpa, &.{ proj_dir, "mahina-packages.lock" });
    defer gpa.free(lock_path);
    try Dir.cwd().createDir(io, lock_path, .default_dir);

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    var creds = credentials.Store.initEmpty(gpa);
    defer creds.deinit();

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err_w: Io.Writer.Allocating = .init(gpa);
    defer err_w.deinit();

    const ctx: pkg_cli.RunContext = .{
        .gpa = gpa,
        .io = io,
        .environ_map = &env_map,
        .cwd = proj_dir,
        .stop_dir = ws.root,
        .pkg_cache_root = pkg_cache,
        .lock_dir_root = lock_dir,
        .current_mahina_override = "0.2.0",
        .creds_override = &creds,
        .stdout = &out.writer,
        .stderr = &err_w.writer,
    };

    try std.testing.expectEqual(@as(u8, 1), pkg_cli.run(&ctx, "install", &.{"--locked"}));
    try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "error reading") != null);
    try std.testing.expect(std.mem.indexOf(u8, err_w.written(), "mahina-packages.lock") != null);
}
