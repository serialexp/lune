//! Best-effort, read-only-on-most-runs release notice (doc 97).
const std = @import("std");
const builtin = @import("builtin");
const store = @import("self_update_store.zig");
const release = @import("self_update_release.zig");
const ui = @import("mahina").io;
const Io = std.Io;
const Dir = Io.Dir;
const Path = std.fs.path;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Version = std.SemanticVersion;

const state_file = "notice.json";
const lock_file = "notice.lock";
const Notice = struct {
    // UTC day; store a high water mark so clock rollback cannot trigger retries.
    attempted_day: ?i64 = null,
    latest: ?[]const u8 = null,

    fn isClaimed(self: Notice, today: i64) bool {
        return if (self.attempted_day) |attempt| attempt >= today else false;
    }
};

pub fn isCi(env: *const Env) bool {
    return env.contains("CI") or env.contains("GITHUB_ACTIONS") or env.contains("GOTHAB_ACTIONS");
}

pub fn isDisabled(env: *const Env) bool {
    return std.mem.eql(u8, env.get("MAHINA_NO_UPDATE_NOTIFIER") orelse "", "1");
}

pub fn allTerminals(io: Io) bool {
    return (Io.File.stdin().isTty(io) catch false) and
        (Io.File.stdout().isTty(io) catch false) and (Io.File.stderr().isTty(io) catch false);
}

pub fn observe(install: store.Install, arena: Allocator, env: *const Env, running: Version) !void {
    const io = install.io;
    const cache = try openCache(arena, io, env, true);
    defer cache.close(io);
    const today = day(io);
    const cached = try read(arena, io, cache);
    if (cached.latest) |text| {
        if (Version.parse(text)) |latest| {
            if (latest.order(running) == .gt) {
                ui.eprint("mahina: {f} is available (you have {f}); run `mahina self-update` to install it.\n", .{ latest, running });
            }
        } else |_| {}
    }
    if (cached.isClaimed(today)) return;
    if (!(try claim(arena, io, cache, today))) return;
    var day_buf: [24]u8 = undefined;
    const day_arg = try std.fmt.bufPrint(&day_buf, "{d}", .{today});
    try spawn(install, day_arg);
}

fn claim(arena: Allocator, io: Io, cache: Dir, today: i64) !bool {
    const guard = store.lockDir(cache, io, lock_file) catch |err| switch (err) {
        error.WouldBlock => return false,
        else => |e| return e,
    };
    defer guard.close(io);
    var notice = try read(arena, io, cache);
    if (notice.isClaimed(today)) return false;
    notice.attempted_day = today;
    try store.writeJson(io, cache, state_file, notice);
    return true;
}

pub fn check(install: store.Install, arena: Allocator, env: *const Env, base: []const u8, claimed: i64) !void {
    // Linux/macOS detach the worker from the caller's terminal/session;
    // Windows spawns it without a console and closes the process handles.
    switch (builtin.os.tag) {
        .linux => if (std.os.linux.errno(std.os.linux.setsid()) != .SUCCESS) return error.DetachFailed,
        .macos => if (std.c.setsid() < 0) return error.DetachFailed,
        else => {},
    }
    if (isCi(env) or isDisabled(env)) return;
    const io = install.io;
    const cache = try openCache(arena, io, env, false);
    defer cache.close(io);
    const prev = try read(arena, io, cache);
    if (prev.attempted_day != claimed) return;
    const latest = try release.latest(install.gpa, io, env, base);
    const guard = try store.lockDir(cache, io, lock_file);
    defer guard.close(io);
    var notice = try read(arena, io, cache);
    // Don't publish a response over a newer day's claim.
    if (notice.attempted_day != claimed) return;
    var buf: [80]u8 = undefined;
    notice.latest = try std.fmt.bufPrint(&buf, "{f}", .{latest});
    try store.writeJson(io, cache, state_file, notice);
}

fn read(arena: Allocator, io: Io, cache: Dir) !Notice {
    const value = store.readJson(Notice, arena, io, cache, state_file) catch |err| switch (err) {
        error.InvalidUpdateState => return .{},
        else => |e| return e,
    };
    return value orelse .{};
}

fn day(io: Io) i64 {
    return @divFloor(store.seconds(io), 86_400);
}

fn openCache(arena: Allocator, io: Io, env: *const Env, create: bool) !Dir {
    const base = env.get(if (builtin.os.tag == .windows) "LOCALAPPDATA" else "XDG_CACHE_HOME");
    const folder = if (base != null and Path.isAbsolute(base.?))
        try Path.join(arena, &.{ base.?, "mahina", "release-notice" })
    else blk: {
        const home = env.get("HOME") orelse return error.NoUserCache;
        if (!Path.isAbsolute(home)) return error.NoUserCache;
        break :blk try Path.join(arena, &.{ home, ".cache", "mahina", "release-notice" });
    };
    if (create) {
        if (builtin.os.tag != .windows) {
            const dir = try Dir.cwd().createDirPathOpen(io, folder, .{ .permissions = store.private_dir });
            errdefer dir.close(io);
            try Dir.accessAbsolute(io, folder, .{ .write = true, .execute = true });
            return dir;
        }
        try Dir.cwd().createDirPath(io, folder);
        try store.checkDirWritable(arena, io, folder);
    }
    return Dir.openDirAbsolute(io, folder, .{});
}

fn spawn(install: store.Install, day_arg: []const u8) !void {
    const child = try std.process.spawn(install.io, .{
        .argv = &.{ install.path, "self-update", "_check", day_arg },
        .cwd = .{ .path = install.folder },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    });
    if (builtin.os.tag == .windows) {
        std.os.windows.CloseHandle(child.thread_handle);
        std.os.windows.CloseHandle(child.id.?);
    } else {
        // Reap if the caller is a long-lived REPL. The waiter owns only the
        // PID; it never refers to the caller's allocator, Io or child storage.
        const waiter = std.Thread.spawn(.{}, reap, .{child.id.?}) catch return;
        waiter.detach();
    }
}

fn reap(pid: std.posix.pid_t) void {
    if (builtin.os.tag == .linux) {
        var status: i32 = undefined;
        while (std.os.linux.errno(std.os.linux.waitpid(pid, &status, 0)) == .INTR) {}
    } else {
        while (true) {
            const rc = std.c.waitpid(pid, null, 0);
            if (std.posix.errno(rc) != .INTR) break;
        }
    }
}

test "self-update notice claims a day once, carries the last success forward and ignores clock rollback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try store.writeJson(io, tmp.dir, state_file, Notice{ .latest = "5.12.1" });
    try std.testing.expect(try claim(a, io, tmp.dir, 15));
    try std.testing.expect(!(try claim(a, io, tmp.dir, 15)));
    try std.testing.expect(!(try claim(a, io, tmp.dir, 14)));
    try std.testing.expect(try claim(a, io, tmp.dir, 16));
    try std.testing.expectEqualStrings("5.12.1", (try read(a, io, tmp.dir)).latest.?);
}
