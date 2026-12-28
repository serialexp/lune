//! Tests for the §7 shared package cache (`src/pkg/cache.zig`) and its
//! runtime integration in `src/pkg/project.zig`.

const std = @import("std");
const builtin = @import("builtin");
const archive = @import("archive.zig");
const cache = @import("cache.zig");
const project = @import("project.zig");
const lockfile = @import("lockfile.zig");
const manifest = @import("manifest.zig");

const demo_manifest =
    \\version = 1
    \\
    \\[package]
    \\name = "acme/demo"
    \\version = "1.2.3"
    \\mahina = "0.2.0"
    \\
;

const demo_init = "return { answer = 42 }\n";
const demo_sub = "return 'helper'\n";

fn buildDemoArchive(gpa: std.mem.Allocator) ![]u8 {
    return archive.buildTarGz(gpa, &.{
        .{ .path = "mahina.toml", .content = demo_manifest },
        .{ .path = "init.mah", .content = demo_init },
        .{ .path = "sub/helper.mah", .content = demo_sub },
        .{ .path = "README.md", .content = "# demo\n" },
    });
}

fn demoKey(tar_bytes: []const u8) cache.PackageKey {
    return .{
        .origin = "https://gothab.io",
        .namespace = "acme",
        .name = "demo",
        .version = "1.2.3",
        .sha256 = cache.sha256HexBytes(tar_bytes),
    };
}

fn makeTempAbsPath(gpa: std.mem.Allocator, tmp: *std.testing.TmpDir, io: std.Io, sub: []const u8) ![]u8 {
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    return std.fs.path.join(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, sub });
}

test "cache: atomic install, permissions, idempotence, and verify clean" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);
    const key = demoKey(tar_bytes);

    // 1. Fresh install
    var res1 = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer res1.deinit(gpa);
    try std.testing.expectEqual(cache.InstallStatus.installed, res1.status);
    try std.testing.expect(try cache.isInstalled(gpa, io, cache_root, key));

    // Check unpacked files exist and match content
    const init_path = try std.fs.path.join(gpa, &.{ res1.pkg_dir, "init.mah" });
    defer gpa.free(init_path);
    const got_init = try std.Io.Dir.cwd().readFileAlloc(io, init_path, gpa, .limited(4096));
    defer gpa.free(got_init);
    try std.testing.expectEqualStrings(demo_init, got_init);

    // Check permissions on POSIX: cache root & package dir are 0700, files are read-only (0400)
    if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        const root_st = try std.Io.Dir.cwd().statFile(io, cache_root, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), root_st.permissions.toMode() & 0o777);

        const dir_st = try std.Io.Dir.cwd().statFile(io, res1.pkg_dir, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), dir_st.permissions.toMode() & 0o777);

        const file_st = try std.Io.Dir.cwd().statFile(io, init_path, .{});
        try std.testing.expect(file_st.permissions.readOnly());
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o400), file_st.permissions.toMode() & 0o777);

        const tar_path = try cache.archiveFilePath(gpa, res1.pkg_dir);
        defer gpa.free(tar_path);
        const tar_st = try std.Io.Dir.cwd().statFile(io, tar_path, .{});
        try std.testing.expect(tar_st.permissions.readOnly());
    } else if (builtin.os.tag == .windows) {
        try std.testing.expect(try cache.isPathReadOnly(std.Io.Dir.cwd(), io, init_path));

        const tar_path = try cache.archiveFilePath(gpa, res1.pkg_dir);
        defer gpa.free(tar_path);
        try std.testing.expect(try cache.isPathReadOnly(std.Io.Dir.cwd(), io, tar_path));
    }

    // 2. Second install hits already_present fast path
    var res2 = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer res2.deinit(gpa);
    try std.testing.expectEqual(cache.InstallStatus.already_present, res2.status);

    // 3. cache verify reports clean
    var vrep = try cache.verify(gpa, io, cache_root);
    defer vrep.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), vrep.checked);
    try std.testing.expectEqual(@as(usize, 1), vrep.ok);
    try std.testing.expect(vrep.isClean());
}

test "cache: refuses hash mismatch, identity mismatch, and hostile archive leaving no entry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);

    // 1. Hash mismatch
    {
        var bad_key = demoKey(tar_bytes);
        bad_key.sha256[0] = if (bad_key.sha256[0] == 'a') 'b' else 'a';
        try std.testing.expectError(error.HashMismatch, cache.installFromBytes(gpa, io, cache_root, bad_key, tar_bytes));
        try std.testing.expect(!try cache.isInstalled(gpa, io, cache_root, bad_key));
    }

    // 2. Archive manifest claims a different package/version than requested
    {
        var wrong_key = demoKey(tar_bytes);
        wrong_key.name = "other";
        try std.testing.expectError(error.PackageIdentityMismatch, cache.installFromBytes(gpa, io, cache_root, wrong_key, tar_bytes));
        try std.testing.expect(!try cache.isInstalled(gpa, io, cache_root, wrong_key));
    }

    // 3. Hostile archive (x.mah beside x/init.mah) refused even when hash matches
    {
        const hostile = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = demo_manifest },
            .{ .path = "init.mah", .content = demo_init },
            .{ .path = "dup.mah", .content = "return 1\n" },
            .{ .path = "dup/init.mah", .content = "return 2\n" },
        });
        defer gpa.free(hostile);
        const hkey = demoKey(hostile);
        try std.testing.expectError(error.ModuleFileDirConflict, cache.installFromBytes(gpa, io, cache_root, hkey, hostile));
        try std.testing.expect(!try cache.isInstalled(gpa, io, cache_root, hkey));
    }

    // Verify no leftover packages or `.tmp-*` files remain.
    var vrep = try cache.verify(gpa, io, cache_root);
    defer vrep.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), vrep.checked);
    try std.testing.expect(vrep.isClean());
}

test "cache: concurrent installs racing on the same package both succeed cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);
    const key = demoKey(tar_bytes);

    const Worker = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        cache_root: []const u8,
        key: cache.PackageKey,
        tar_bytes: []const u8,
        status: ?cache.InstallStatus = null,
        err: ?anyerror = null,

        fn run(self: *@This()) void {
            if (cache.installFromBytes(self.gpa, self.io, self.cache_root, self.key, self.tar_bytes)) |*res| {
                var r = res.*;
                self.status = r.status;
                r.deinit(self.gpa);
            } else |e| {
                self.err = e;
            }
        }
    };

    // Spawn 4 concurrent threads installing the exact same package simultaneously.
    var workers: [4]Worker = undefined;
    var threads: [4]std.Thread = undefined;
    for (0..4) |i| {
        workers[i] = .{
            .gpa = gpa,
            .io = io,
            .cache_root = cache_root,
            .key = key,
            .tar_bytes = tar_bytes,
        };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
    }
    for (&threads) |*t| t.join();

    var installed_count: usize = 0;
    for (workers) |w| {
        try std.testing.expectEqual(@as(?anyerror, null), w.err);
        try std.testing.expect(w.status != null);
        if (w.status.? == .installed) installed_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), installed_count);

    // Final cache entry verifies cleanly with zero leftover `.tmp-*`.
    var vrep = try cache.verify(gpa, io, cache_root);
    defer vrep.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), vrep.checked);
    try std.testing.expect(vrep.isClean());

    const pkg_dir = try cache.packageDir(gpa, cache_root, key);
    defer gpa.free(pkg_dir);
    const parent = std.fs.path.dirname(pkg_dir).?;
    var pdir = try std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true });
    defer pdir.close(io);
    var it = pdir.iterate();
    while (try it.next(io)) |ent| {
        try std.testing.expect(!std.mem.startsWith(u8, ent.name, ".tmp-"));
    }
}

test "cache: verify detects every kind of damage" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);
    const key = demoKey(tar_bytes);

    var res = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer res.deinit(gpa);

    // 1. Tamper with an unpacked file's content -> file_mismatch
    {
        const init_path = try std.fs.path.join(gpa, &.{ res.pkg_dir, "init.mah" });
        defer gpa.free(init_path);
        try cache.setPathPermissions(std.Io.Dir.cwd(), io, init_path, cache.writableFilePerms());
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init_path, .data = "return { answer = 99 }\n" });
        var rep = try cache.verify(gpa, io, cache_root);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), rep.damaged.items.len);
        try std.testing.expectEqual(cache.DamageReason.file_mismatch, rep.damaged.items[0].reason);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = init_path, .data = demo_init });
    }

    // 2. Inject an unexpected extra file -> extra_file
    {
        const extra_path = try std.fs.path.join(gpa, &.{ res.pkg_dir, "injected.mah" });
        defer gpa.free(extra_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = extra_path, .data = "return 0\n" });
        var rep = try cache.verify(gpa, io, cache_root);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), rep.damaged.items.len);
        try std.testing.expectEqual(cache.DamageReason.extra_file, rep.damaged.items[0].reason);
        try std.Io.Dir.cwd().deleteFile(io, extra_path);
    }

    // 3. Delete an unpacked file -> missing_file
    {
        const sub_path = try std.fs.path.join(gpa, &.{ res.pkg_dir, "sub", "helper.mah" });
        defer gpa.free(sub_path);
        try cache.setPathPermissions(std.Io.Dir.cwd(), io, sub_path, cache.writableFilePerms());
        try std.Io.Dir.cwd().deleteFile(io, sub_path);
        var rep = try cache.verify(gpa, io, cache_root);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), rep.damaged.items.len);
        try std.testing.expectEqual(cache.DamageReason.missing_file, rep.damaged.items[0].reason);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sub_path, .data = demo_sub });
    }

    // 4. Corrupt the kept .tar.gz -> archive_hash_mismatch
    {
        const tar_path = try cache.archiveFilePath(gpa, res.pkg_dir);
        defer gpa.free(tar_path);
        try cache.setPathPermissions(std.Io.Dir.cwd(), io, tar_path, cache.writableFilePerms());
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tar_path, .data = "corrupted archive" });
        var rep = try cache.verify(gpa, io, cache_root);
        defer rep.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), rep.damaged.items.len);
        try std.testing.expectEqual(cache.DamageReason.archive_hash_mismatch, rep.damaged.items[0].reason);

        // 5. Missing kept .tar.gz -> missing_archive
        try std.Io.Dir.cwd().deleteFile(io, tar_path);
        var rep2 = try cache.verify(gpa, io, cache_root);
        defer rep2.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), rep2.damaged.items.len);
        try std.testing.expectEqual(cache.DamageReason.missing_archive, rep2.damaged.items[0].reason);
    }
}

test "cache: crash leftovers, daily stamp throttling, and 90-day clean" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);
    const key = demoKey(tar_bytes);

    var res = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer res.deinit(gpa);

    // Simulate crash leftovers beside the installed package
    const parent = std.fs.path.dirname(res.pkg_dir).?;
    const crash_dir = try std.fs.path.join(gpa, &.{ parent, ".tmp-1.2.3-deadbeef-0001" });
    defer gpa.free(crash_dir);
    try std.Io.Dir.cwd().createDir(io, crash_dir, cache.privateDirPerms());
    const crash_file = try std.fs.path.join(gpa, &.{ crash_dir, "partial.mah" });
    defer gpa.free(crash_file);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = crash_file, .data = "partial" });
    const crash_tar = try std.fs.path.join(gpa, &.{ parent, ".tmp-1.2.3-deadbeef-0001.tar.gz" });
    defer gpa.free(crash_tar);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = crash_tar, .data = "half download" });

    // Daily stamp throttling: set stamp to T0, verify T0+1h does NOT touch, T0+25h DOES touch.
    const t0: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
    const stamp_path = try cache.stampFilePath(gpa, res.pkg_dir);
    defer gpa.free(stamp_path);
    try std.Io.Dir.cwd().deleteFile(io, stamp_path);
    try std.testing.expect(try cache.touchStampIfStale(gpa, io, res.pkg_dir, t0));
    try std.testing.expect(!try cache.touchStampIfStale(gpa, io, res.pkg_dir, t0 + 3600));
    try std.testing.expect(try cache.touchStampIfStale(gpa, io, res.pkg_dir, t0 + 25 * 3600));

    // Clean at T0 + 25h + 10 days (with stale_temp_age_seconds = 0 to sweep crash leftovers):
    // package kept, crash leftovers removed!
    const rep1 = try cache.clean(gpa, io, cache_root, .{
        .max_age_seconds = cache.default_clean_max_age_seconds,
        .stale_temp_age_seconds = 0,
        .now_seconds = t0 + 25 * 3600 + 10 * 86400,
    });
    try std.testing.expectEqual(@as(usize, 1), rep1.kept_packages);
    try std.testing.expectEqual(@as(usize, 0), rep1.removed_packages);
    try std.testing.expectEqual(@as(usize, 2), rep1.removed_temps);
    try std.testing.expect(try cache.isInstalled(gpa, io, cache_root, key));

    // Clean at T0 + 25h + 91 days: package removed (including read-only files & kept .tar.gz)!
    const rep2 = try cache.clean(gpa, io, cache_root, .{
        .max_age_seconds = cache.default_clean_max_age_seconds,
        .stale_temp_age_seconds = 0,
        .now_seconds = t0 + 25 * 3600 + 91 * 86400,
    });
    try std.testing.expectEqual(@as(usize, 0), rep2.kept_packages);
    try std.testing.expectEqual(@as(usize, 1), rep2.removed_packages);
    try std.testing.expect(rep2.freed_bytes > 0);
    try std.testing.expect(!try cache.isInstalled(gpa, io, cache_root, key));
}

test "cache: project.loadForScript wires cached registry packages and refuses missing ones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const proj_dir = try makeTempAbsPath(gpa, &tmp, io, "proj");
    defer gpa.free(proj_dir);
    try std.Io.Dir.cwd().createDir(io, proj_dir, .default_dir);

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);
    const key = demoKey(tar_bytes);

    const proj_toml =
        \\version = 1
        \\
        \\[dependencies]
        \\demo = "acme/demo@1.2.3"
        \\
    ;
    var parsed_proj = try manifest.parseOwned(gpa, proj_toml, .project);
    defer parsed_proj.deinit();
    const inputs_hash = try lockfile.computeInputsHash(gpa, .{
        .dependencies = parsed_proj.result.ok.dependencies,
        .registries = parsed_proj.result.ok.registries,
    }, &.{});

    const lock_src = try std.fmt.allocPrint(gpa,
        \\# Generated by mahina. Do not edit.
        \\version = 1
        \\inputs = "{s}"
        \\
        \\[[package]]
        \\name = "acme/demo"
        \\version = "1.2.3"
        \\registry = "https://gothab.io"
        \\sha256 = "{s}"
        \\mahina = "0.2.0"
        \\
    , .{ &inputs_hash, &key.sha256 });
    defer gpa.free(lock_src);

    const toml_path = try std.fs.path.join(gpa, &.{ proj_dir, "mahina.toml" });
    defer gpa.free(toml_path);
    const lock_path = try std.fs.path.join(gpa, &.{ proj_dir, "mahina-packages.lock" });
    defer gpa.free(lock_path);
    const main_path = try std.fs.path.join(gpa, &.{ proj_dir, "main.mah" });
    defer gpa.free(main_path);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = toml_path, .data = proj_toml });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = lock_path, .data = lock_src });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = main_path, .data = "return require('demo').answer\n" });

    // 1. Before package is cached -> loadForScript returns error directing to `mahina install`.
    {
        var loaded = try project.loadForScript(gpa, io, main_path, .{
            .stop_dir = proj_dir,
            .cache_root = cache_root,
        });
        defer loaded.deinit(gpa);
        try std.testing.expect(loaded == .err);
        try std.testing.expect(std.mem.indexOf(u8, loaded.err, "mahina install") != null);
    }

    // 2. Install into cache -> loadForScript succeeds and PackageReader reads `init.mah`!
    var inst = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer inst.deinit(gpa);

    {
        var loaded = try project.loadForScript(gpa, io, main_path, .{
            .stop_dir = proj_dir,
            .cache_root = cache_root,
        });
        defer loaded.deinit(gpa);
        try std.testing.expect(loaded == .loaded);
        const rdr = loaded.loaded.reader();
        try std.testing.expect(rdr.exists.?(rdr.ctx, 1, "acme/demo", "init.mah"));
        const read_res = rdr.read(rdr.ctx, 1, "acme/demo", "init.mah");
        try std.testing.expect(read_res == .found);
        try std.testing.expectEqualStrings(demo_init, read_res.found);
    }
}

test "cache: install replaces pre-existing non-empty damaged leaf directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);
    const key = demoKey(tar_bytes);

    // Plant a non-empty leaf directory with bogus contents before install (no `.tar.gz`).
    const pkg_dir = try cache.packageDir(gpa, cache_root, key);
    defer gpa.free(pkg_dir);
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, pkg_dir, cache.privateDirPerms());
    const planted_init = try std.fs.path.join(gpa, &.{ pkg_dir, "init.mah" });
    defer gpa.free(planted_init);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = planted_init, .data = "GARBAGE\n" });

    // Install must detect that the existing directory fails verification, replace it
    // with the verified archive contents, and NOT accept it as `.raced_already_present`.
    var res = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer res.deinit(gpa);
    try std.testing.expectEqual(cache.InstallStatus.installed, res.status);

    const actual_init = try std.Io.Dir.cwd().readFileAlloc(io, planted_init, gpa, .limited(4096));
    defer gpa.free(actual_init);
    try std.testing.expectEqualStrings(demo_init, actual_init);

    // Cache verify must be completely clean, and a second install hits fast path with real bytes.
    var vrep = try cache.verify(gpa, io, cache_root);
    defer vrep.deinit(gpa);
    try std.testing.expect(vrep.isClean());
    try std.testing.expectEqual(@as(usize, 1), vrep.ok);

    var res2 = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer res2.deinit(gpa);
    try std.testing.expectEqual(cache.InstallStatus.already_present, res2.status);
}

test "cache: clean keeps sibling archive when package directory deletion fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cache_root = try makeTempAbsPath(gpa, &tmp, io, "cache");
    defer gpa.free(cache_root);
    defer {
        if (std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(cache_root).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "cache") catch {};
        } else |_| {}
    }

    const tar_bytes = try buildDemoArchive(gpa);
    defer gpa.free(tar_bytes);
    const key = demoKey(tar_bytes);

    var res = try cache.installFromBytes(gpa, io, cache_root, key, tar_bytes);
    defer res.deinit(gpa);

    const leaf_name = std.fs.path.basename(res.pkg_dir);
    const rep = try cache.clean(gpa, io, cache_root, .{
        .max_age_seconds = 0,
        .stale_temp_age_seconds = 0,
        .now_seconds = 2_000_000_000,
        .test_fail_delete_entry = leaf_name,
    });

    try std.testing.expectEqual(@as(usize, 0), rep.removed_packages);
    try std.testing.expectEqual(@as(usize, 1), rep.kept_packages);
    try std.testing.expectEqual(@as(usize, 0), rep.removed_temps);
    try std.testing.expectEqual(@as(u64, 0), rep.freed_bytes);
    try std.testing.expect(try cache.isInstalled(gpa, io, cache_root, key));

    // Sibling `.tar.gz` must still exist and pass `cache.verify` cleanly.
    var vrep = try cache.verify(gpa, io, cache_root);
    defer vrep.deinit(gpa);
    try std.testing.expect(vrep.isClean());
    try std.testing.expectEqual(@as(usize, 1), vrep.ok);
}

test "cache: setPathPermissions toggles file read-only and handles directories" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "sub", cache.privateDirPerms());
    try cache.setPathPermissions(tmp.dir, io, "sub", cache.privateDirPerms());

    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "v1" });
    try cache.setPathPermissions(tmp.dir, io, "sub/a.txt", cache.readOnlyFilePerms());
    if (builtin.os.tag != .wasi) {
        try std.testing.expect(try cache.isPathReadOnly(tmp.dir, io, "sub/a.txt"));
    }

    try cache.setPathPermissions(tmp.dir, io, "sub/a.txt", cache.writableFilePerms());
    if (builtin.os.tag != .wasi) {
        try std.testing.expect(!(try cache.isPathReadOnly(tmp.dir, io, "sub/a.txt")));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/a.txt", .data = "v2" });
    const got = try tmp.dir.readFileAlloc(io, "sub/a.txt", gpa, .limited(64));
    defer gpa.free(got);
    try std.testing.expectEqualStrings("v2", got);
    try tmp.dir.deleteFile(io, "sub/a.txt");
}
