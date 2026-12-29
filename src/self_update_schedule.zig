//! Per-user nightly self-update jobs (doc 97). The caller owns consent and
//! serializes changes under the install lock. A saved job is never consent:
//! `_scheduled` must recheck it, including after a failed activation/removal.

const std = @import("std");
const builtin = @import("builtin");
const mahina = @import("mahina");
const tzif = mahina.tzif;
const datetime = mahina.datetime;
const Io = std.Io;
const Dir = Io.Dir;

pub const Scheduler = struct {
    gpa: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    /// Absolute path of the registered installation, not argv[0] or PATH.
    binary_path: []const u8,
    /// Only an explicit test-updater build may enable test command overrides.
    test_commands: bool = false,

    pub fn available(self: Scheduler) bool {
        return self.availableWith(native_backend, Command{ .scheduler = self });
    }

    pub fn enable(self: Scheduler) !void {
        return self.enableWith(native_backend, Command{ .scheduler = self });
    }

    /// Revoke consent before calling this. Remove config even if the scheduler
    /// is temporarily offline; in that case a stale loaded job is harmless.
    pub fn disable(self: Scheduler) !void {
        return self.disableWith(native_backend, Command{ .scheduler = self });
    }

    /// The latest due macOS night, as a local civil-day index since 1970-01-01.
    /// Before today's slot this names yesterday, allowing login-time catch-up.
    /// Compare against a persisted high-water mark; Linux does not need this.
    pub fn dueDay(self: Scheduler) !i64 {
        if (native_backend != .launchd) return error.UnsupportedScheduler;
        try validateBinary(.launchd, self.binary_path);
        const utc: i64 = @intCast(@divFloor(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
        // launchd matches the user's system time zone, not a TZ override from
        // the process which enabled updates (or the one invoking the guard).
        const bytes = try Dir.cwd().readFileAlloc(self.io, "/etc/localtime", self.gpa, .limited(1 << 20));
        defer self.gpa.free(bytes);
        var zone = try tzif.TzInfo.parse(self.gpa, bytes);
        defer zone.deinit(self.gpa);
        return dueDayAt(utc, zone.lookup(utc).offset, scheduleMinute(self.binary_path));
    }

    fn fallbackDir(self: Scheduler, backend: Backend) ![]u8 {
        try validateBinary(backend, self.binary_path);
        const home = self.env.get("HOME") orelse "";
        const config = self.env.get("XDG_CONFIG_HOME") orelse "";
        return switch (backend) {
            .systemd => if (validAbsolute(config))
                std.fmt.allocPrint(self.gpa, "{s}/systemd/user", .{config})
            else if (validAbsolute(home))
                std.fmt.allocPrint(self.gpa, "{s}/.config/systemd/user", .{home})
            else
                error.InvalidSchedulerDirectory,
            .launchd => if (validAbsolute(home))
                std.fmt.allocPrint(self.gpa, "{s}/Library/LaunchAgents", .{home})
            else
                error.InvalidSchedulerDirectory,
            .unsupported => unreachable,
        };
    }

    fn availableWith(self: Scheduler, comptime backend: Backend, cmd: anytype) bool {
        if (backend == .unsupported) return false;
        validateBinary(backend, self.binary_path) catch return false;
        switch (backend) {
            .systemd => {
                const path = systemdDirectory(self.gpa, cmd) catch return false;
                self.gpa.free(path);
                return true;
            },
            .launchd => {
                const path = self.fallbackDir(.launchd) catch return false;
                self.gpa.free(path);
                var domain_buf: [24]u8 = undefined;
                const domain = guiDomain(cmd, &domain_buf) catch return false;
                return (cmd.run(&.{ launchctl, "print", domain }, null) catch return false) != null;
            },
            .unsupported => unreachable,
        }
    }

    fn enableWith(self: Scheduler, comptime backend: Backend, cmd: anytype) !void {
        if (backend == .unsupported) return error.UnsupportedScheduler;
        try validateBinary(backend, self.binary_path);
        const names = Names.init(self.binary_path);
        switch (backend) {
            .systemd => {
                const path = try systemdDirectory(self.gpa, cmd);
                defer self.gpa.free(path);
                const dir = try makeDir(self.io, path);
                defer dir.close(self.io);
                var buf: [Io.Dir.max_path_bytes * 2 + 256]u8 = undefined;
                var writer: Io.Writer = .fixed(&buf);
                try systemdService(&writer, self.binary_path);
                const service = names.service();
                const timer = names.timer();
                try replaceConfig(self.io, dir, &service, writer.buffered());
                try replaceConfig(self.io, dir, &timer, systemd_timer);
                try require(cmd, &systemd_reload, error.SchedulerActivationFailed);
                for ([_][]const u8{ &service, &timer }) |unit| {
                    try checkFragment(self.gpa, self.io, cmd, path, unit);
                }
                try require(cmd, &.{ systemctl, "--user", "enable", "--now", &timer }, error.SchedulerActivationFailed);
            },
            .launchd => {
                const path = try self.fallbackDir(.launchd);
                defer self.gpa.free(path);
                var domain_buf: [24]u8 = undefined;
                const domain = try guiDomain(cmd, &domain_buf);
                try require(cmd, &.{ launchctl, "print", domain }, error.SchedulerUnavailable);
                const dir = try makeDir(self.io, path);
                defer dir.close(self.io);
                var buf: [Io.Dir.max_path_bytes * 6 + 1024]u8 = undefined;
                var writer: Io.Writer = .fixed(&buf);
                try launchAgent(&writer, &names.label, self.binary_path);
                const plist = names.plist();
                var target_buf: [domain_buf.len + 1 + names.label.len]u8 = undefined;
                const target = try std.fmt.bufPrint(&target_buf, "{s}/{s}", .{ domain, &names.label });
                const bytes = writer.buffered();
                if (try cmd.run(&.{ launchctl, "print", target }, null) != null) {
                    if (try configMatches(self.gpa, self.io, dir, &plist, bytes)) return;
                    try require(cmd, &.{ launchctl, "bootout", target }, error.SchedulerActivationFailed);
                }
                try replaceConfig(self.io, dir, &plist, bytes);
                const plist_path = try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ path, &plist });
                defer self.gpa.free(plist_path);
                try require(cmd, &.{ launchctl, "enable", target }, error.SchedulerActivationFailed);
                try require(cmd, &.{ launchctl, "bootstrap", domain, plist_path }, error.SchedulerActivationFailed);
            },
            .unsupported => unreachable,
        }
    }

    fn disableWith(self: Scheduler, comptime backend: Backend, cmd: anytype) !void {
        if (backend == .unsupported) return error.UnsupportedScheduler;
        try validateBinary(backend, self.binary_path);
        // The manager's path is authoritative. If it's down, attempt to clean
        // the conventional config path as well, but report the failed lookup.
        var failure: ?anyerror = null;
        const path = if (backend == .systemd) systemdDirectory(self.gpa, cmd) catch |err| blk: {
            failure = err;
            break :blk try self.fallbackDir(.systemd);
        } else try self.fallbackDir(.launchd);
        defer self.gpa.free(path);
        const have_manager = failure == null;
        const names = Names.init(self.binary_path);
        const dir = Dir.openDirAbsolute(self.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => if (failure) |prior| return prior else return,
            else => return err,
        };
        defer dir.close(self.io);
        switch (backend) {
            .systemd => {
                const timer = names.timer();
                const service = names.service();
                const wants = "timers.target.wants/" ++ names.timer();
                // Try to stop a running timer before unlinking config. Do not
                // stop the service: it may be finishing an update. If the bus
                // is gone, remove the enable symlink ourselves as well.
                const has_timer = hasFile(self.io, dir, &timer) catch |err| blk: {
                    if (failure == null) failure = err;
                    break :blk true;
                };
                if (has_timer and have_manager) {
                    require(cmd, &.{ systemctl, "--user", "disable", "--now", &timer }, error.SchedulerRemovalFailed) catch |err| {
                        if (failure == null) failure = err;
                    };
                    // Discard Persistent=true's last-trigger stamp so a
                    // later opt-in does not catch up nights before consent.
                    require(cmd, &.{ systemctl, "--user", "clean", "--what=state", &timer }, error.SchedulerRemovalFailed) catch |err| {
                        if (failure == null) failure = err;
                    };
                }
                var changed = has_timer;
                for ([_][]const u8{ wants, &timer, &service }) |file| {
                    if (removeConfig(self.io, dir, file) catch |err| blk: {
                        if (failure == null) failure = err;
                        break :blk false;
                    }) changed = true;
                }
                if (changed and have_manager) require(cmd, &systemd_reload, error.SchedulerRemovalFailed) catch |err| {
                    if (failure == null) failure = err;
                };
                if (failure) |err| return err;
            },
            .launchd => {
                const plist = names.plist();
                // Unlink first so an agent cannot be loaded at the next
                // login, even if launchd is currently unreachable.
                _ = try removeConfig(self.io, dir, &plist);
                var domain_buf: [24]u8 = undefined;
                const domain = try guiDomain(cmd, &domain_buf);
                var target_buf: [domain_buf.len + 1 + names.label.len]u8 = undefined;
                const target = try std.fmt.bufPrint(&target_buf, "{s}/{s}", .{ domain, &names.label });
                if (try cmd.run(&.{ launchctl, "print", target }, null) != null) {
                    try require(cmd, &.{ launchctl, "bootout", target }, error.SchedulerRemovalFailed);
                }
            },
            .unsupported => unreachable,
        }
    }
};

const Backend = enum { systemd, launchd, unsupported };
const native_backend: Backend = switch (builtin.os.tag) {
    .linux => .systemd,
    .macos => .launchd,
    else => .unsupported,
};

const systemctl = "/usr/bin/systemctl";
const busctl = "/usr/bin/busctl";
const launchctl = "/bin/launchctl";
const systemd_probe = [_][]const u8{
    busctl,                      "--user",                           "--json=short", "get-property", "org.freedesktop.systemd1",
    "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager", "UnitPath",
};
const fragment_property = "--property=FragmentPath";
const systemd_reload = [_][]const u8{ systemctl, "--user", "daemon-reload" };

const Command = struct {
    scheduler: Scheduler,

    /// Null for a rejected command, stdout byte count on success. No shell,
    /// PATH lookup, inherited terminal streams, or unbounded capture.
    fn run(self: Command, argv: []const []const u8, out: ?[]u8) !?usize {
        const s = self.scheduler;
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
        var env_copy: ?std.process.Environ.Map = null;
        defer if (env_copy) |*env| env.deinit();
        if (std.mem.eql(u8, argv[0], systemctl) and
            (s.env.contains("SYSTEMCTL_INSTALL_CLIENT_SIDE") or s.env.contains("SYSTEMD_OFFLINE")))
        {
            env_copy = try s.env.clone(s.gpa);
            _ = env_copy.?.swapRemove("SYSTEMCTL_INSTALL_CLIENT_SIDE");
            _ = env_copy.?.swapRemove("SYSTEMD_OFFLINE");
        }
        const override = if (!s.test_commands) null else if (std.mem.eql(u8, argv[0], systemctl))
            s.env.get("MAHINA_TEST_SYSTEMCTL")
        else if (std.mem.eql(u8, argv[0], busctl))
            s.env.get("MAHINA_TEST_BUSCTL")
        else
            null;
        const exe: std.process.ReplaceOptions.Exe = if (override) |path| blk: {
            if (!validAbsolute(path)) return error.InvalidSchedulerCommand;
            break :blk .{ .explicit = .{ .dir = .cwd(), .path = path } };
        } else .detect;
        const result = try std.process.run(s.gpa, s.io, .{
            .exe = exe,
            .argv = argv,
            .environ_map = if (env_copy) |*env| env else s.env,
            .stdout_limit = .limited(if (out) |b| b.len else 1 << 20),
            .stderr_limit = .limited(64 << 10),
            .timeout = timeout.toDeadline(s.io),
        });
        defer s.gpa.free(result.stdout);
        defer s.gpa.free(result.stderr);
        if (!result.term.success()) return null;
        if (out) |b| {
            if (result.stdout.len > b.len) return error.StreamTooLong;
            @memcpy(b[0..result.stdout.len], result.stdout);
            return result.stdout.len;
        }
        return 0;
    }
};

fn require(cmd: anytype, argv: []const []const u8, err: anyerror) !void {
    if (try cmd.run(argv, null) == null) return err;
}

fn systemdDirectory(gpa: std.mem.Allocator, cmd: anytype) ![]u8 {
    const out = try gpa.alloc(u8, 64 << 10);
    defer gpa.free(out);
    const n = try cmd.run(&systemd_probe, out) orelse return error.SchedulerUnavailable;
    const UnitPath = struct { data: []const []const u8 };
    const parsed = try std.json.parseFromSlice(UnitPath, gpa, out[0..n], .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    // systemd's persistent <config>/systemd/user.control is advertised
    // before its corresponding unit directory (distinct from /etc/systemd/user).
    for (parsed.value.data, 0..) |control, i| {
        if (!validAbsolute(control) or !std.mem.endsWith(u8, control, "/systemd/user.control")) continue;
        const candidate = control[0 .. control.len - ".control".len];
        for (parsed.value.data[i + 1 ..]) |path| {
            if (std.mem.eql(u8, candidate, path)) return gpa.dupe(u8, candidate);
        }
    }
    return error.InvalidSchedulerDirectory;
}

fn checkFragment(gpa: std.mem.Allocator, io: Io, cmd: anytype, dir: []const u8, unit: []const u8) !void {
    var out: [Dir.max_path_bytes + 1]u8 = undefined;
    const n = try cmd.run(&.{ systemctl, "--user", "show", fragment_property, "--value", unit }, &out) orelse return error.SchedulerActivationFailed;
    const path = std.mem.trimEnd(u8, out[0..n], "\n");
    if (!validAbsolute(path)) return error.SchedulerActivationFailed;
    const expected = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir, unit });
    defer gpa.free(expected);
    var got_buf: [Dir.max_path_bytes]u8 = undefined;
    var expected_buf: [Dir.max_path_bytes]u8 = undefined;
    const got_len = Dir.realPathFileAbsolute(io, path, &got_buf) catch return error.SchedulerActivationFailed;
    const expected_len = try Dir.realPathFileAbsolute(io, expected, &expected_buf);
    if (!std.mem.eql(u8, got_buf[0..got_len], expected_buf[0..expected_len])) return error.SchedulerActivationFailed;
}

fn guiDomain(cmd: anytype, buf: []u8) ![]const u8 {
    // Ask the OS rather than trusting an environment UID. Using `id` also
    // keeps libc out of the CLI's link requirements.
    var uid_buf: [32]u8 = undefined;
    const n = try cmd.run(&.{ "/usr/bin/id", "-u" }, &uid_buf) orelse return error.SchedulerUnavailable;
    const uid = std.fmt.parseInt(u32, std.mem.trim(u8, uid_buf[0..n], "\r\n"), 10) catch return error.SchedulerUnavailable;
    return std.fmt.bufPrint(buf, "gui/{d}", .{uid});
}

fn validAbsolute(path: []const u8) bool {
    if (!std.fs.path.isAbsolutePosix(path) or path.len >= Io.Dir.max_path_bytes) return false;
    // Never put a literal line break, NUL, or other ASCII control in native
    // config, filenames, or scheduler argv. Whitespace spaces are supported.
    for (path) |c| if (c < 0x20 or c == 0x7f) return false;
    return true;
}

fn validateBinary(backend: Backend, path: []const u8) !void {
    if (backend == .unsupported) return error.UnsupportedScheduler;
    if (!validAbsolute(path) or path[path.len - 1] == '/') return error.InvalidInstallPath;
    // GNU env treats words containing '=' as assignments even after '--'.
    if (backend == .systemd and needsEnv(path) and std.mem.findScalar(u8, path, '=') != null) return error.InvalidInstallPath;
    if (backend == .launchd and (!std.unicode.utf8ValidateSlice(path) or
        std.mem.find(u8, path, "\xef\xbf\xbe") != null or
        std.mem.find(u8, path, "\xef\xbf\xbf") != null)) return error.InvalidInstallPath;
}

fn installHash(path: []const u8) u64 {
    // FNV-1a over path bytes: stable across builds, architectures and restarts.
    // Identifies a job, not an authenticated installation.
    var hash: u64 = 0xcbf29ce484222325;
    for (path) |c| hash = (hash ^ c) *% 0x100000001b3;
    return hash;
}

const Names = struct {
    const label_len = "mahina-self-update-".len + 16;
    label: [label_len]u8,

    fn init(path: []const u8) Names {
        var names: Names = undefined;
        _ = std.fmt.bufPrint(&names.label, "mahina-self-update-{x:0>16}", .{installHash(path)}) catch unreachable;
        return names;
    }

    fn service(self: Names) [label_len + ".service".len]u8 {
        return self.label ++ @as([8]u8, ".service".*);
    }

    fn timer(self: Names) [label_len + ".timer".len]u8 {
        return self.label ++ @as([6]u8, ".timer".*);
    }

    fn plist(self: Names) [label_len + ".plist".len]u8 {
        return self.label ++ @as([6]u8, ".plist".*);
    }
};

fn makeDir(io: Io, path: []const u8) !Dir {
    return Dir.cwd().createDirPathOpen(io, path, .{ .permissions = .fromMode(0o700) });
}

fn replaceConfig(io: Io, dir: Dir, basename: []const u8, bytes: []const u8) !void {
    var af = try dir.createFileAtomic(io, basename, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer af.deinit(io);
    try af.file.writeStreamingAll(io, bytes);
    try af.file.sync(io);
    try af.replace(io);
}

fn configMatches(gpa: std.mem.Allocator, io: Io, dir: Dir, name: []const u8, expected: []const u8) !bool {
    const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    if (st.kind != .file or st.permissions.toMode() & 0o177 != 0 or st.size != expected.len) return false;
    const current = dir.readFileAlloc(io, name, gpa, .limited(expected.len + 1)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => return false,
        else => return err,
    };
    defer gpa.free(current);
    return std.mem.eql(u8, current, expected);
}

fn hasFile(io: Io, dir: Dir, name: []const u8) !bool {
    _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn removeConfig(io: Io, dir: Dir, name: []const u8) !bool {
    dir.deleteFile(io, name) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn needsEnv(path: []const u8) bool {
    return std.mem.findAny(u8, path, "\"'\\*?[") != null;
}

fn systemdService(w: *Io.Writer, path: []const u8) !void {
    // systemd rejects quotes and backslashes in the executable token even
    // after parsing a properly escaped unit. Use env's argv-only exec to
    // support those paths, without a shell or PATH lookup (path is absolute).
    // A colon disables $VAR substitution; %% still escapes unit specifiers.
    try w.writeAll("[Unit]\nDescription=Mahina nightly self-update\n\n[Service]\nType=oneshot\nTimeoutStartSec=15min\nExecStart=:");
    if (needsEnv(path)) try w.writeAll("/usr/bin/env -- ");
    try w.writeByte('"');
    for (path) |c| switch (c) {
        '%' => try w.writeAll("%%"),
        '"', '\\' => {
            try w.writeByte('\\');
            try w.writeByte(c);
        },
        else => try w.writeByte(c),
    };
    try w.writeAll("\" self-update _scheduled\n");
}

const systemd_timer =
    "[Unit]\nDescription=Mahina nightly self-update timer\n\n" ++
    "[Timer]\nOnCalendar=*-*-* 03:00:00\nPersistent=true\nRandomizedDelaySec=1h\nAccuracySec=1s\n\n" ++
    "[Install]\nWantedBy=timers.target\n";

fn scheduleMinute(path: []const u8) u8 {
    return @intCast(installHash(path) % 60);
}

fn dueDayAt(utc: i64, offset: i32, minute: u8) i64 {
    const slot = 3 * 3600 + @as(i64, minute) * 60;
    return @divFloor(utc + offset - slot, datetime.seconds_per_day);
}

fn launchAgent(w: *Io.Writer, label: []const u8, path: []const u8) !void {
    try w.print(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
            "<plist version=\"1.0\"><dict>\n<key>Label</key><string>{s}</string>\n" ++
            "<key>ProgramArguments</key><array>\n<string>",
        .{label},
    );
    for (path) |c| switch (c) {
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '"' => try w.writeAll("&quot;"),
        '\'' => try w.writeAll("&apos;"),
        else => try w.writeByte(c),
    };
    try w.print(
        "</string>\n<string>self-update</string>\n<string>_scheduled</string>\n</array>\n" ++
            "<key>RunAtLoad</key><true/>\n" ++
            "<key>StartCalendarInterval</key><dict>\n" ++
            "<key>Hour</key><integer>3</integer>\n<key>Minute</key><integer>{d}</integer>\n" ++
            "</dict>\n</dict></plist>\n",
        .{scheduleMinute(path)},
    );
}

const testing = std.testing;

const Stub = struct {
    const Call = struct {
        argv: []const []const u8,
        stdout: ?[]const u8 = "",
    };
    calls: []const Call,
    next: usize = 0,

    fn run(self: *Stub, argv: []const []const u8, out: ?[]u8) !?usize {
        // Fail even in available(), which otherwise swallows command errors.
        if (self.next >= self.calls.len) @panic("unexpected scheduler command");
        const call = self.calls[self.next];
        self.next += 1;
        testing.expectEqual(call.argv.len, argv.len) catch @panic("wrong scheduler argument count");
        for (call.argv, argv) |want, got| {
            testing.expectEqualStrings(want, got) catch @panic("wrong scheduler argv");
        }
        const stdout = call.stdout orelse return null;
        if (out) |dest| @memcpy(dest[0..stdout.len], stdout) else try testing.expectEqual(0, stdout.len);
        return stdout.len;
    }

    fn done(self: Stub) !void {
        try testing.expectEqual(self.calls.len, self.next);
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    home: [:0]u8,
    env: std.process.Environ.Map,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(testing.io, "home with spaces");
        var path_buf: [Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPathFile(testing.io, "home with spaces", &path_buf);
        const home = try testing.allocator.dupeSentinel(u8, path_buf[0..len], 0);
        errdefer testing.allocator.free(home);
        var env = std.process.Environ.Map.init(testing.allocator);
        errdefer env.deinit();
        try env.put("HOME", home);
        return .{ .tmp = tmp, .home = home, .env = env };
    }

    fn deinit(self: *Fixture) void {
        self.env.deinit();
        testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    fn scheduler(self: *const Fixture, binary: []const u8) Scheduler {
        return .{ .gpa = testing.allocator, .io = testing.io, .env = &self.env, .binary_path = binary };
    }

    fn expectConfig(dir: Dir, basename: []const u8, expected: []const u8) !void {
        const bytes = try dir.readFileAlloc(testing.io, basename, testing.allocator, .limited(4096));
        defer testing.allocator.free(bytes);
        try testing.expectEqualStrings(expected, bytes);
        const st = try dir.statFile(testing.io, basename, .{ .follow_symlinks = false });
        // A stricter process umask is allowed.
        try testing.expect(st.permissions.toMode() & 0o177 == 0);
    }
};

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try testing.expect(std.mem.find(u8, haystack, needle) != null);
}

test "scheduler: invalid path never probes and disconnected Linux is unavailable" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/not-used");
    const scheduler: Scheduler = .{ .gpa = testing.allocator, .io = testing.io, .env = &env, .binary_path = "/install/mahina" };
    var stub: Stub = .{ .calls = &.{} };
    try testing.expect(!scheduler.availableWith(.unsupported, &stub));
    try testing.expectError(error.UnsupportedScheduler, scheduler.enableWith(.unsupported, &stub));
    try testing.expectError(error.UnsupportedScheduler, scheduler.disableWith(.unsupported, &stub));
    for ([_][]const u8{ "", "mahina", "/bad\n[Service]/mahina", "/bad\tmahina", "/bad\x00mahina", "/bad\x7fmahina", "/dir/" }) |path| {
        var invalid = scheduler;
        invalid.binary_path = path;
        try testing.expect(!invalid.availableWith(.systemd, &stub));
        try testing.expect(!invalid.availableWith(.launchd, &stub));
        try testing.expectError(error.InvalidInstallPath, invalid.enableWith(.systemd, &stub));
    }
    try testing.expectError(error.InvalidInstallPath, validateBinary(.systemd, "/bad=quote'mahina"));
    try testing.expectError(error.InvalidInstallPath, validateBinary(.launchd, "/bad\xffmahina"));
    try testing.expectError(error.InvalidInstallPath, validateBinary(.launchd, "/bad\u{fffe}mahina"));
    try stub.done();
    stub = .{ .calls = &.{ .{ .argv = &systemd_probe, .stdout = null }, .{ .argv = &systemd_probe, .stdout = null } } };
    try testing.expect(!scheduler.availableWith(.systemd, &stub));
    try testing.expectError(error.SchedulerUnavailable, scheduler.enableWith(.systemd, &stub));
    try stub.done();
}

test "scheduler: systemd private units and cleanup even with a down bus" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    // A relative XDG_CONFIG_HOME must never be interpreted relative to cwd.
    try f.env.put("XDG_CONFIG_HOME", "relative config");
    const scheduler = f.scheduler("/opt/some dir/with\"quotes'\\and%N${HOME}/mahina");
    const names = Names.init(scheduler.binary_path);
    const service = names.service();
    const timer = names.timer();
    const path = try scheduler.fallbackDir(.systemd);
    defer testing.allocator.free(path);
    const control = try std.fmt.allocPrint(testing.allocator, "{s}.control", .{path});
    defer testing.allocator.free(control);
    const probe_json = try std.json.Stringify.valueAlloc(testing.allocator, .{ .type = "as", .data = [_][]const u8{ control, path } }, .{});
    defer testing.allocator.free(probe_json);
    const service_reply = try std.fmt.allocPrint(testing.allocator, "{s}/{s}\n", .{ path, &service });
    defer testing.allocator.free(service_reply);
    const timer_reply = try std.fmt.allocPrint(testing.allocator, "{s}/{s}\n", .{ path, &timer });
    defer testing.allocator.free(timer_reply);
    const probe: Stub.Call = .{ .argv = &systemd_probe, .stdout = probe_json };
    var stub: Stub = .{ .calls = &.{
        probe,
        probe,
        .{ .argv = &systemd_reload },
        .{ .argv = &.{ systemctl, "--user", "show", fragment_property, "--value", &service }, .stdout = service_reply },
        .{ .argv = &.{ systemctl, "--user", "show", fragment_property, "--value", &timer }, .stdout = timer_reply },
        .{ .argv = &.{ systemctl, "--user", "enable", "--now", &timer } },
    } };
    try testing.expect(scheduler.availableWith(.systemd, &stub));
    try scheduler.enableWith(.systemd, &stub);
    try stub.done();

    const dir = try f.tmp.dir.openDir(testing.io, "home with spaces/.config/systemd/user", .{});
    defer dir.close(testing.io);
    try Fixture.expectConfig(dir, &service, "[Unit]\nDescription=Mahina nightly self-update\n\n[Service]\nType=oneshot\nTimeoutStartSec=15min\n" ++
        "ExecStart=:/usr/bin/env -- \"/opt/some dir/with\\\"quotes'\\\\and%%N${HOME}/mahina\" self-update _scheduled\n");
    try Fixture.expectConfig(dir, &timer, systemd_timer);
    try expectContains(systemd_timer, "OnCalendar=*-*-* 03:00:00\nPersistent=true\nRandomizedDelaySec=1h\n");
    const perms = (try dir.stat(testing.io)).permissions.toMode();
    try testing.expect(perms & 0o077 == 0);
    try dir.createDirPath(testing.io, "timers.target.wants");
    const want = "timers.target.wants/" ++ names.timer();
    try dir.symLink(testing.io, &timer, want, .{});
    stub = .{ .calls = &.{
        .{ .argv = &systemd_probe, .stdout = null },
    } };
    try testing.expectError(error.SchedulerUnavailable, scheduler.disableWith(.systemd, &stub));
    try stub.done();
    for ([_][]const u8{ &service, &timer, want }) |file| try testing.expect(!try hasFile(testing.io, dir, file));
    stub = .{ .calls = &.{probe} };
    try scheduler.disableWith(.systemd, &stub);
    try stub.done();

    const xdg = try std.fmt.allocPrint(testing.allocator, "{s}/xdg config", .{f.home});
    defer testing.allocator.free(xdg);
    try f.env.put("XDG_CONFIG_HOME", xdg);
    const xdg_path = try scheduler.fallbackDir(.systemd);
    defer testing.allocator.free(xdg_path);
    try testing.expect(std.mem.startsWith(u8, xdg_path, xdg));
    try testing.expectEqualStrings("/systemd/user", xdg_path[xdg.len..]);
    stub = .{ .calls = &.{probe} };
    const authoritative = try systemdDirectory(testing.allocator, &stub);
    defer testing.allocator.free(authoritative);
    try testing.expectEqualStrings(path, authoritative);
    try stub.done();

    // A shadowing unit is not activated, even if systemctl returns a path.
    stub = .{ .calls = &.{
        probe,
        .{ .argv = &systemd_reload },
        .{ .argv = &.{ systemctl, "--user", "show", fragment_property, "--value", &service }, .stdout = timer_reply },
    } };
    try testing.expectError(error.SchedulerActivationFailed, scheduler.enableWith(.systemd, &stub));
    try stub.done();
    stub = .{ .calls = &.{
        probe,
        .{ .argv = &.{ systemctl, "--user", "disable", "--now", &timer } },
        .{ .argv = &.{ systemctl, "--user", "clean", "--what=state", &timer } },
        .{ .argv = &systemd_reload },
    } };
    try scheduler.disableWith(.systemd, &stub);
    try stub.done();
    for ([_][]const u8{ &service, &timer }) |file| try testing.expect(!try hasFile(testing.io, dir, file));
}

test "scheduler: launchd argv and XML escaping, idempotent activation and removal" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    const scheduler = f.scheduler("/opt/space & <yes> \"it's\" $100%/mahina");
    const names = Names.init(scheduler.binary_path);
    const plist = names.plist();
    const plist_path = try std.fmt.allocPrint(testing.allocator, "{s}/Library/LaunchAgents/{s}", .{ f.home, &plist });
    defer testing.allocator.free(plist_path);
    const target = "gui/1001/" ++ names.label;
    const uid: Stub.Call = .{ .argv = &.{ "/usr/bin/id", "-u" }, .stdout = "1001\n" };
    const probe: Stub.Call = .{ .argv = &.{ launchctl, "print", "gui/1001" } };
    const loaded: Stub.Call = .{ .argv = &.{ launchctl, "print", target } };
    var stub: Stub = .{ .calls = &.{
        uid,                                                               probe,
        uid,                                                               probe,
        .{ .argv = loaded.argv, .stdout = null },                          .{ .argv = &.{ launchctl, "enable", target } },
        .{ .argv = &.{ launchctl, "bootstrap", "gui/1001", plist_path } }, uid,
        probe,                                                             loaded,
    } };
    try testing.expect(scheduler.availableWith(.launchd, &stub));
    try scheduler.enableWith(.launchd, &stub);
    try scheduler.enableWith(.launchd, &stub);
    try stub.done();

    const dir = try f.tmp.dir.openDir(testing.io, "home with spaces/Library/LaunchAgents", .{});
    defer dir.close(testing.io);
    const data = try dir.readFileAlloc(testing.io, &plist, testing.allocator, .limited(4096));
    defer testing.allocator.free(data);
    try expectContains(data, "<string>/opt/space &amp; &lt;yes&gt; &quot;it&apos;s&quot; $100%/mahina</string>\n<string>self-update</string>\n<string>_scheduled</string>");
    try expectContains(data, "<key>RunAtLoad</key><true/>");
    var slot_buf: [100]u8 = undefined;
    const slot = try std.fmt.bufPrint(&slot_buf, "<key>Hour</key><integer>3</integer>\n<key>Minute</key><integer>{d}</integer>", .{scheduleMinute(scheduler.binary_path)});
    try expectContains(data, slot);
    try Fixture.expectConfig(dir, &plist, data);
    try replaceConfig(testing.io, dir, &plist, "stale config");
    stub = .{ .calls = &.{
        uid,                                             probe,                                          loaded,
        .{ .argv = &.{ launchctl, "bootout", target } }, .{ .argv = &.{ launchctl, "enable", target } }, .{ .argv = &.{ launchctl, "bootstrap", "gui/1001", plist_path } },
    } };
    try scheduler.enableWith(.launchd, &stub);
    try stub.done();
    try Fixture.expectConfig(dir, &plist, data);
    stub = .{ .calls = &.{ uid, loaded, .{ .argv = &.{ launchctl, "bootout", target } } } };
    try scheduler.disableWith(.launchd, &stub);
    try stub.done();
    try testing.expect(!try hasFile(testing.io, dir, &plist));
}

test "scheduler: stable per-install labels and local catch-up day boundaries" {
    try testing.expectEqualStrings("mahina-self-update-a430d84680aabd0b", &Names.init("hello").label);
    try testing.expect(!std.mem.eql(u8, &Names.init("/one/mahina").label, &Names.init("/two/mahina").label));
    const minute = scheduleMinute("/one/mahina");
    try testing.expect(minute < 60);
    const day = 1234;
    const midnight = day * datetime.seconds_per_day;
    const slot = 3 * 3600 + @as(i64, minute) * 60;
    const offset = 5 * 3600 + 1800;
    try testing.expectEqual(day - 1, dueDayAt(midnight - offset, offset, minute));
    try testing.expectEqual(day - 1, dueDayAt(midnight + slot - offset - 1, offset, minute));
    try testing.expectEqual(day, dueDayAt(midnight + slot - offset, offset, minute));
    try testing.expectEqual(day, dueDayAt(midnight + datetime.seconds_per_day - offset, offset, minute));
    // During a repeated DST hour a smaller answer cannot clear the caller's
    // high-water mark. The guard also handles civil dates before the epoch.
    try testing.expectEqual(day - 1, dueDayAt(midnight + slot - offset, offset - 3600, minute));
    try testing.expectEqual(-1, dueDayAt(0, 0, minute));
}

test "scheduler: native entry points do not call platform commands for an invalid install" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const scheduler: Scheduler = .{ .gpa = testing.allocator, .io = testing.io, .env = &env, .binary_path = "not absolute" };
    try testing.expect(!scheduler.available());
    const expected = if (native_backend == .unsupported) error.UnsupportedScheduler else error.InvalidInstallPath;
    try testing.expectError(expected, scheduler.enable());
    try testing.expectError(expected, scheduler.disable());
    try testing.expectError(if (native_backend == .launchd) error.InvalidInstallPath else error.UnsupportedScheduler, scheduler.dueDay());
}

test "scheduler: explicit test tool overrides execute only the stub with literal argv" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("MAHINA_TEST_SYSTEMCTL", "/bin/echo");
    try env.put("MAHINA_TEST_BUSCTL", "/bin/echo");
    try env.put("SYSTEMD_OFFLINE", "1");
    const scheduler: Scheduler = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .env = &env,
        .binary_path = "/install/mahina",
        .test_commands = true,
    };
    const cmd: Command = .{ .scheduler = scheduler };
    var out: [256]u8 = undefined;
    for ([_][]const u8{ systemctl, busctl }) |tool| {
        const n = (try cmd.run(&.{ tool, "hello world", "literal $HOME%" }, &out)).?;
        try testing.expectEqualStrings("hello world literal $HOME%\n", out[0..n]);
    }
    try testing.expectEqualStrings("1", env.get("SYSTEMD_OFFLINE").?);
    try env.put("MAHINA_TEST_SYSTEMCTL", "relative");
    try testing.expectError(error.InvalidSchedulerCommand, cmd.run(&.{systemctl}, null));
}
