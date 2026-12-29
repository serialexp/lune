//! Executable staging and replacement. Caller holds the per-install lock.
const std = @import("std");
const builtin = @import("builtin");
const store = @import("self_update_store.zig");
const release = @import("self_update_release.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Path = std.fs.path;
const Env = std.process.Environ.Map;
const Version = std.SemanticVersion;

pub const Outcome = struct {
    version: Version,
    updated: bool,
};

pub fn update(install: store.Install, env: *const Env, base: []const u8, running: Version, state: *store.State) !Outcome {
    const target = try release.latest(install.gpa, install.io, env, base);
    if (target.order(running) != .gt) return .{ .version = running, .updated = false };
    var work = try Work.create(install);
    defer work.close();
    {
        const archive = try work.dir.createFile(install.io, "release.archive", .{ .read = true, .exclusive = true, .permissions = store.private_file });
        defer archive.close(install.io);
        const file = try work.dir.createFile(install.io, store.executable, .{ .exclusive = true, .permissions = store.executable_mode });
        defer file.close(install.io);
        try release.stage(install.gpa, install.io, env, base, target, archive, file);
        if (builtin.os.tag != .windows) try file.setPermissions(install.io, store.executable_mode);
        try file.sync(install.io);
    }
    const actual = try work.probe();
    if (actual.order(target) != .eq or actual.pre != null or actual.build != null) return error.UnexpectedExecutableVersion;
    try work.swap(state);
    return .{ .version = target, .updated = true };
}

pub fn checkBackup(install: store.Install) !void {
    const stat = install.dir.statFile(install.io, store.backup, .{ .follow_symlinks = false }) catch |err| return if (err == error.FileNotFound) error.NoBackup else err;
    if (stat.kind != .file) return error.InvalidBackup;
}

pub fn rollback(install: store.Install, state: *store.State) !void {
    try checkBackup(install);
    var work = try Work.create(install);
    defer work.close();
    try install.dir.copyFile(store.backup, work.dir, store.executable, install.io, .{ .replace = false, .permissions = store.executable_mode });
    if (builtin.os.tag != .windows) try syncFile(install.io, work.dir, store.executable);
    _ = try work.probe();
    try work.swap(state);
}

const Work = struct {
    install: store.Install,
    dir: Dir,
    name: [31]u8,

    fn create(install: store.Install) !Work {
        cleanupInterrupted(install);
        var self: Work = .{ .install = install, .dir = undefined, .name = undefined };
        var nonce: u64 = undefined;
        try install.io.randomSecure(std.mem.asBytes(&nonce));
        _ = try std.fmt.bufPrint(&self.name, ".mahina-update-{s}", .{std.fmt.hex(nonce)});
        try install.dir.createDir(install.io, &self.name, store.private_dir);
        errdefer install.dir.deleteDir(install.io, &self.name) catch {};
        self.dir = try install.dir.openDir(install.io, &self.name, .{ .follow_symlinks = false });
        return self;
    }

    fn close(self: *Work) void {
        const install = self.install;
        self.dir.close(install.io);
        install.dir.deleteTree(install.io, &self.name) catch {};
    }

    fn probe(self: *const Work) !Version {
        const install = self.install;
        const path = try Path.join(install.gpa, &.{ install.folder, &self.name, store.executable });
        defer install.gpa.free(path);
        const result = try std.process.run(install.gpa, install.io, .{
            .argv = &.{ path, "--version" },
            .cwd = .{ .dir = self.dir },
            .stdout_limit = .limited(4096),
            .stderr_limit = .limited(4096),
            .timeout = (Io.Timeout{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }).toDeadline(install.io),
        });
        defer install.gpa.free(result.stdout);
        defer install.gpa.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) return error.ExecutableVersionCheckFailed;
        const version = try parseVersionOutput(result.stdout);
        // All returned fields must outlive the captured output. Official
        // releases are stable and use no build identifier.
        if (version.pre != null or version.build != null) return error.UnexpectedExecutableVersion;
        return version;
    }

    fn swap(self: *const Work, state: *store.State) !void {
        const install = self.install;
        try install.checkCurrent();
        const candidate = store.Identity.from(try self.dir.statFile(install.io, store.executable, .{ .follow_symlinks = false }));
        const installed = state.*;
        if (installed.matchesInstaller(install.running)) {
            // Normalize a receipt from an earlier interrupted commit first.
            state.installer = install.running;
            state.pending_installer = candidate;
            try install.writeState(state.*);
        }
        errdefer state.* = installed;
        try self.replaceBinary();
        store.syncDir(install.io, install.dir) catch |err| @import("mahina").io.eprint("mahina self-update: directory sync failed: {s}\n", .{@errorName(err)});
        if (state.pending_installer) |pending| {
            if (pending.eql(candidate)) {
                state.installer = candidate;
                state.pending_installer = null;
            }
        }
    }

    fn replaceBinary(self: *const Work) !void {
        const install = self.install;
        const io = install.io;
        if (builtin.os.tag == .windows) {
            // No delete/overwrite of the mapped program image. Move it away,
            // then publish the new image at the vacated name. A failed second
            // rename restores the original before the update lock is dropped.
            try self.moveWindows();
        } else {
            try install.dir.copyFile(store.executable, install.dir, store.backup, io, .{ .permissions = store.executable_mode });
            try syncFile(io, install.dir, store.backup);
            try store.syncDir(io, install.dir);
            try self.dir.rename(store.executable, install.dir, store.executable, io);
        }
    }

    fn moveWindows(self: *const Work) !void {
        const install = self.install;
        const gpa = install.gpa;
        const candidate = try Path.join(gpa, &.{ install.folder, &self.name, store.executable });
        defer gpa.free(candidate);
        var aside_buf: [64]u8 = undefined;
        const aside_name = try std.fmt.bufPrint(&aside_buf, "{s}.old.exe", .{&self.name});
        const aside = try Path.join(gpa, &.{ install.folder, aside_name });
        defer gpa.free(aside);
        // Keep a readily recoverable copy at the stable backup path before
        // moving the running image. A different old process can still have
        // its own unique aside open, without blocking a later update.
        try install.dir.copyFile(store.executable, install.dir, store.backup, install.io, .{});
        try syncFile(install.io, install.dir, store.backup);
        // std.Io.Threaded opens a rename source with GENERIC_WRITE, which an
        // in-use image can refuse. MoveFileEx asks for rename/delete access.
        const old_w = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, install.path);
        defer gpa.free(old_w);
        const aside_w = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, aside);
        defer gpa.free(aside_w);
        const new_w = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, candidate);
        defer gpa.free(new_w);
        const Win = struct {
            extern "kernel32" fn MoveFileExW(from: [*:0]const u16, to: [*:0]const u16, flags: u32) callconv(.winapi) std.os.windows.BOOL;
            const write_through = 8;
        };
        if (!Win.MoveFileExW(old_w, aside_w, Win.write_through).toBool()) return error.BackupRenameFailed;
        if (!Win.MoveFileExW(new_w, old_w, Win.write_through).toBool()) {
            if (!Win.MoveFileExW(aside_w, old_w, Win.write_through).toBool()) return error.RestoreFromPreviousExecutable;
            return error.ExecutableRenameFailed;
        }
        install.dir.deleteFile(install.io, aside_name) catch {};
    }
};

fn syncFile(io: Io, dir: Dir, name: []const u8) !void {
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .mode = .read_write });
    defer file.close(io);
    try file.sync(io);
}

fn cleanupInterrupted(install: store.Install) void {
    const io = install.io;
    const scan = install.dir.openDir(io, ".", .{ .iterate = true }) catch return;
    defer scan.close(io);
    var it = scan.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind == .directory and isScratchName(entry.name)) scan.deleteTree(io, entry.name) catch {};
        const suffix = ".old.exe";
        if (builtin.os.tag == .windows and entry.kind == .file and std.mem.endsWith(u8, entry.name, suffix) and
            isScratchName(entry.name[0 .. entry.name.len - suffix.len])) scan.deleteFile(io, entry.name) catch {};
    }
}

fn isScratchName(name: []const u8) bool {
    const prefix = ".mahina-update-";
    if (name.len != prefix.len + 16 or !std.mem.startsWith(u8, name, prefix)) return false;
    for (name[prefix.len..]) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn parseVersionOutput(stdout: []const u8) !Version {
    const end = std.mem.findScalar(u8, stdout, '\n') orelse stdout.len;
    const line = std.mem.trimEnd(u8, stdout[0..end], "\r");
    const prefix = "mahina ";
    if (!std.mem.startsWith(u8, line, prefix)) return error.ExecutableVersionCheckFailed;
    return Version.parse(line[prefix.len..]) catch error.ExecutableVersionCheckFailed;
}

test "self-update scratch cleanup only recognizes owned path shapes" {
    try std.testing.expect(isScratchName(".mahina-update-1234567890abcdef"));
    try std.testing.expect(!isScratchName(".mahina-update-1234567890abcdeg"));
    try std.testing.expect(!isScratchName(".mahina-update.json"));
}

test "self-update version probe parses the first line only" {
    try std.testing.expectEqual(@as(u64, 12), (try parseVersionOutput("mahina 1.12.3\r\ncommit: unknown\n")).minor);
    try std.testing.expectError(error.ExecutableVersionCheckFailed, parseVersionOutput("gt 1.12.3\nmahina 1.12.3\n"));
    try std.testing.expectError(error.ExecutableVersionCheckFailed, parseVersionOutput("mahina 1.12.no\n"));
}
