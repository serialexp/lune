//! CLI entry points for manual and overnight release updates (doc 97).
const std = @import("std");
const builtin = @import("builtin");
const options = @import("cli_options");
const mahina = @import("mahina");
const store = @import("self_update_store.zig");
const binary = @import("self_update_binary.zig");
const notice = @import("self_update_notice.zig");
const Scheduler = @import("self_update_schedule.zig").Scheduler;
const Io = std.Io;
const Version = std.SemanticVersion;
const ui = mahina.io;

pub const available = options.self_update and builtin.mode != .debug and
    (builtin.os.tag == .linux or builtin.os.tag == .macos or builtin.os.tag == .windows) and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64);
const release_api = "https://gothab.io/api/v1/repos/serialexp/lune/releases";

fn base(env: *const std.process.Environ.Map) []const u8 {
    return if (options.self_update_test) env.get("MAHINA_TEST_UPDATE_BASE") orelse release_api else release_api;
}

fn running(env: *const std.process.Environ.Map) !Version {
    const printed_version = if (options.self_update_test) env.get("MAHINA_TEST_UPDATE_VERSION") orelse mahina.version else mahina.version;
    return Version.parse(printed_version);
}
const usage =
    \\usage: mahina self-update [now|status|enable|disable|rollback]
    \\
    \\  now       Install the latest stable release (default).
    \\  status    Show overnight preferences and the last update result.
    \\  enable    Allow updates overnight on this installation.
    \\  disable   Turn off overnight updates and remove the job.
    \\  rollback  Restore the previous executable.
    \\
    \\Set MAHINA_NO_UPDATE_NOTIFIER=1 to hide new-version notices.
    \\
;
const Action = enum { now, status, enable, disable, rollback, _scheduled, _check };

pub fn main(init: std.process.Init, it: *std.process.Args.Iterator) u8 {
    const command = it.next() orelse "now";
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        ui.print("{s}", .{usage});
        return 0;
    }
    if (comptime available and builtin.os.tag != .windows) {
        if (std.mem.eql(u8, command, "_install") or std.mem.eql(u8, command, "_install-legacy")) {
            const name = it.next() orelse return badCommand();
            if (it.next() != null) return badCommand();
            installFromScript(init, name, std.mem.eql(u8, command, "_install-legacy")) catch |err| {
                printError(err);
                return 1;
            };
            return 0;
        }
    }
    const action = std.meta.stringToEnum(Action, command) orelse return badCommand();
    const claimed = if (action == ._check) std.fmt.parseInt(i64, it.next() orelse return badCommand(), 10) catch return badCommand() else 0;
    if (it.next() != null) return badCommand();
    if (comptime !available) {
        ui.eprint("mahina self-update: not available in this build; use a distributed release.\n", .{});
        return 1;
    }
    if ((action == ._scheduled or action == ._check) and notice.isCi(init.environ_map)) return 0;
    dispatch(init, action, claimed) catch |err| {
        if (action != ._check and !(action == ._scheduled and err == error.WouldBlock)) printError(err);
        if (action == ._scheduled and err == error.WouldBlock) return 0;
        return 1;
    };
    return 0;
}

fn badCommand() u8 {
    ui.eprint("{s}", .{usage});
    return 2;
}

fn printError(err: anyerror) void {
    const explanation: []const u8 = switch (err) {
        error.WouldBlock => "another self-update action is already running; try again when it finishes.",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "the installation or update state isn't writable.",
        error.PrivilegedInstall => "run as the user who installed mahina, not as root.",
        error.NotInstalledAtCanonicalName => "the installed executable must be named mahina (mahina.exe on Windows).",
        error.NoInstallerReceipt => "overnight updates are only available for an installation made by install.sh.",
        error.NoNightlyScheduler, error.UnsupportedScheduler => "no supported user scheduler is available; you can still update by hand.",
        error.NoBackup => "there is no previous executable to restore.",
        error.RestoreFromPreviousExecutable => "could not restore mahina.exe in place; copy mahina.previous.exe to mahina.exe to recover.",
        else => @errorName(err),
    };
    ui.eprint("mahina self-update: {s}\n", .{explanation});
}

fn dispatch(init: std.process.Init, action: Action, claimed: i64) !void {
    const arena = init.arena.allocator();
    const install = try store.Install.open(init.gpa, init.io);
    defer install.close();
    if (action == ._check) return notice.check(install, arena, init.environ_map, base(init.environ_map), claimed);
    if (action == .status) return status(install, try running(init.environ_map), try install.readState(arena));
    if (action == .enable or action == .disable or action == ._scheduled) {
        if (!unprivileged()) return error.PrivilegedInstall;
    }
    const lock = try install.lock();
    defer lock.close(install.io);
    var state = install.readState(arena) catch |err| switch (err) {
        error.InvalidUpdateState, error.UnknownUpdateState => if (action == .now or action == .rollback or action == .disable) store.State{} else return err,
        else => return err,
    };
    const scheduler = getScheduler(install, init.environ_map);
    switch (action) {
        .enable => {
            try enable(install, scheduler, &state);
            ui.print("Overnight updates enabled.\n", .{});
        },
        .disable => {
            state.consent = .disabled;
            try install.writeState(state);
            if (builtin.os.tag != .windows) try scheduler.disable();
            ui.print("Overnight updates disabled.\n", .{});
        },
        .now, ._scheduled, .rollback => {
            if (action == ._scheduled) {
                if (!state.matchesInstaller(install.running) or state.consent != .enabled) return;
                if (comptime builtin.os.tag == .macos) {
                    const due_day = try scheduler.dueDay();
                    if (state.scheduled_day) |prev| if (prev >= due_day) return;
                    state.scheduled_day = due_day;
                    try install.writeState(state);
                }
            }
            if (action == .rollback and state.consent == .enabled) {
                // Don't let the next night reinstall the version being rolled back.
                try binary.checkBackup(install);
                state.consent = .disabled;
                try install.writeState(state);
                if (unprivileged() and builtin.os.tag != .windows) scheduler.disable() catch |err| printError(err);
                ui.eprint("Overnight updates disabled for rollback.\n", .{});
            }
            performWithRetry(install, init.environ_map, action, &state) catch |err| {
                state.last = .{ .epoch_seconds = store.seconds(install.io), .result = .failed, .detail = @errorName(err) };
                install.writeState(state) catch {};
                return err;
            };
            // The swap already committed. If status could not be saved, the
            // prepared receipt still identifies the new and old executables.
            install.writeState(state) catch |err| {
                ui.eprint("mahina self-update: couldn't save the last result: {s}\n", .{@errorName(err)});
            };
        },
        ._check, .status => unreachable,
    }
}

fn performWithRetry(install: store.Install, env: *const std.process.Environ.Map, action: Action, state: *store.State) !void {
    if (action != ._scheduled) return perform(install, env, action, state);
    for (0..2) |_| {
        perform(install, env, action, state) catch |err| switch (@as(anyerror, err)) {
            // Limited retries for a network that isn't ready just after wake.
            // Checksum, version, policy and disk errors never retry.
            error.ConnectionRefused, error.NetworkUnreachable, error.ConnectionResetByPeer, error.TemporaryNameServerFailure, error.TimedOut => {
                try install.io.sleep(.fromSeconds(20), .awake);
                continue;
            },
            else => return err,
        };
        return;
    }
    return perform(install, env, action, state);
}

fn perform(install: store.Install, env: *const std.process.Environ.Map, action: Action, state: *store.State) !void {
    const result: store.State.Last = if (action == .rollback) blk: {
        try binary.rollback(install, state);
        ui.print("Restored the previous mahina executable.\n", .{});
        break :blk .{ .epoch_seconds = store.seconds(install.io), .result = .rolled_back };
    } else blk: {
        const current = try running(env);
        const outcome = try binary.update(install, env, base(env), current, state);
        if (outcome.updated) {
            ui.print("Updated mahina from {f} to {f}.\n", .{ current, outcome.version });
        } else {
            ui.print("mahina {f} is already up to date.\n", .{current});
        }
        break :blk .{ .epoch_seconds = store.seconds(install.io), .result = if (outcome.updated) .updated else .current };
    };
    state.last = result;
}

fn status(install: store.Install, current: Version, state: store.State) void {
    ui.print("Installed: mahina {f}\nOvernight updates: {s}\n", .{
        current,
        if (!state.matchesInstaller(install.running)) "not registered by install.sh" else switch (state.consent) {
            .unasked => "not yet decided",
            .enabled => "enabled",
            .disabled, .prompted => "disabled",
        },
    });
    if (state.last) |last| {
        ui.print("Last result: {s} at Unix time {d}{s}{s}\n", .{
            @tagName(last.result), last.epoch_seconds, if (last.detail.len == 0) "" else ": ", last.detail,
        });
    } else ui.print("Last result: none\n", .{});
}

fn getScheduler(install: store.Install, env: *const std.process.Environ.Map) Scheduler {
    return .{ .gpa = install.gpa, .io = install.io, .env = env, .binary_path = install.path, .test_commands = options.self_update_test };
}

fn enable(install: store.Install, scheduler: Scheduler, state: *store.State) !void {
    if (!state.matchesInstaller(install.running)) return error.NoInstallerReceipt;
    if (!scheduler.available()) return error.NoNightlyScheduler;
    const due_day = if (comptime builtin.os.tag == .macos) try scheduler.dueDay() else null;
    try scheduler.enable();
    state.consent = .enabled;
    state.scheduled_day = due_day;
    try install.writeState(state.*);
}

/// Called before a normal CLI invocation, never from worker/protocol paths.
/// Prompt only before a bare REPL; a script owns its own stdin, even on a PTY.
pub fn startup(init: std.process.Init, allow_prompt: bool) void {
    if (comptime !available) return;
    if (notice.isCi(init.environ_map) or !notice.allTerminals(init.io)) return;
    if (!allow_prompt and notice.isDisabled(init.environ_map)) return;
    const install = store.Install.open(init.gpa, init.io) catch return;
    defer install.close();
    const arena = init.arena.allocator();
    if (!notice.isDisabled(init.environ_map)) notice.observe(install, arena, init.environ_map, running(init.environ_map) catch return) catch {};
    if (allow_prompt and unprivileged() and foreground()) prompt(install, arena, init.environ_map) catch {};
}

fn unprivileged() bool {
    return switch (builtin.os.tag) {
        .linux => std.os.linux.geteuid() != 0 and std.os.linux.geteuid() == std.os.linux.getuid(),
        .macos => std.c.geteuid() != 0 and std.c.geteuid() == std.c.getuid(),
        else => true,
    };
}

fn installFromScript(init: std.process.Init, staged: []const u8, legacy: bool) !void {
    const prefix = ".mahina-install.";
    if (!std.mem.startsWith(u8, staged, prefix) or staged.len != prefix.len + 8) return error.InvalidStagedExecutable;
    for (staged[prefix.len..]) |c| if (!std.ascii.isAlphanumeric(c)) return error.InvalidStagedExecutable;
    const install = try store.Install.openAt(init.gpa, init.io, if (legacy) store.executable else staged);
    defer install.close();
    const lock = try install.lockRaw();
    defer lock.close(init.io);
    try install.checkName(if (legacy) store.executable else staged);
    const candidate = try install.dir.openFile(init.io, staged, .{ .follow_symlinks = false, .allow_directory = false });
    defer candidate.close(init.io);
    const candidate_stat = try candidate.stat(init.io);
    if (candidate_stat.kind != .file) return error.InvalidStagedExecutable;
    try candidate.sync(init.io);
    var state = install.readState(init.arena.allocator()) catch |err| switch (err) {
        error.InvalidUpdateState, error.UnknownUpdateState => store.State{},
        else => return err,
    };
    const current_stat = install.dir.statFile(init.io, store.executable, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    const current_id = if (current_stat) |stat| if (stat.kind == .file) store.Identity.from(stat) else null else null;
    if (current_id == null or !state.matchesInstaller(current_id.?)) state = .{};
    if (!legacy and unprivileged()) {
        state.pending_installer = .from(candidate_stat);
        try install.writeState(state);
    }
    try install.dir.rename(staged, install.dir, store.executable, init.io);
    try store.syncDir(init.io, install.dir);
    if (state.pending_installer != null and !legacy and unprivileged()) {
        state.installer = state.pending_installer;
        state.pending_installer = null;
        install.writeState(state) catch |err| printError(err); // pending receipt is already valid
    }
}

fn foreground() bool {
    return switch (builtin.os.tag) {
        .linux, .macos => blk: {
            if (builtin.link_libc) {
                const C = struct {
                    extern "c" fn tcgetpgrp(fd: c_int) std.posix.pid_t;
                    extern "c" fn getpgrp() std.posix.pid_t;
                };
                break :blk C.tcgetpgrp(0) == C.getpgrp();
            }
            const tty = std.posix.tcgetpgrp(0) catch break :blk false;
            break :blk tty == std.os.linux.getpgid(0);
        },
        else => false,
    };
}

fn prompt(install: store.Install, arena: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
    const quick = try install.readState(arena);
    if (!quick.matchesInstaller(install.running) or quick.consent != .unasked) return;
    const scheduler = getScheduler(install, env);
    if (!scheduler.available()) return;
    {
        const lock = try install.lock();
        defer lock.close(install.io);
        var state = try install.readState(arena);
        if (!state.matchesInstaller(install.running) or state.consent != .unasked) return;
        // Claim before reading. Explicit enable/disable cancels a pending
        // question, and an interrupted prompt is effectively a refusal.
        state.consent = .prompted;
        try install.writeState(state);
    }
    ui.eprint("Allow mahina to install updates overnight? [y/N] ", .{});
    var one_byte: [1]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(install.io, &one_byte);
    if (try readAnswer(&reader.interface)) {
        const lock = try install.lock();
        defer lock.close(install.io);
        var state = try install.readState(arena);
        if (state.consent != .prompted) return;
        enable(install, scheduler, &state) catch |err| {
            printError(err);
            return;
        };
        ui.eprint("Overnight updates enabled.\n", .{});
    }
}

fn readAnswer(reader: *Io.Reader) !bool {
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    var overflow = false;
    while (true) {
        const byte = reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => return false,
            else => |e| return e,
        };
        if (byte == '\n') break;
        if (len == buf.len) overflow = true else {
            buf[len] = byte;
            len += 1;
        }
    }
    if (overflow) return false;
    const word = std.mem.trim(u8, buf[0..len], " \r\t");
    return std.ascii.eqlIgnoreCase(word, "y") or std.ascii.eqlIgnoreCase(word, "yes");
}

test "self-update needs explicit consent and consumes only the answer line" {
    var reader = Io.Reader.fixed("YES \r\nprint(7)\n");
    try std.testing.expect(try readAnswer(&reader));
    try std.testing.expectEqual(@as(u8, 'p'), try reader.takeByte());
    for ([_][]const u8{ "\n", "n\n", "yeah\n", "yes", "yes                               \n" }) |text| {
        reader = Io.Reader.fixed(text);
        try std.testing.expect(!try readAnswer(&reader));
    }
}

test {
    _ = binary;
    _ = store;
    _ = notice;
    _ = Scheduler;
}
