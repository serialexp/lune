//! The CLI's `proc` host (doc 75 §3, §3.5): runs one program to completion
//! with its stdio serviced concurrently, and hands back how it ended and
//! what it wrote. The one file that forks, polls and kills (Rule Z-2), and
//! POSIX only for now (Windows and the Darwin floor are Phase 6).
//!
//! The pieces, in the order a call uses them:
//!   - the child's environment, a whole `Environ.Map`: the given one, or the
//!     host's. The pinned Zig spawn resolves `argv[0]` against the *parent's*
//!     `PATH` and ignores the map's (`SpawnOptions.environ_map`), so this
//!     file searches `PATH` itself, in the child's environment, and hands
//!     the spawn the file it found (`Exe.explicit`).
//!   - the child leads its own process group (`pgid = 0`), so a timeout, a
//!     Ctrl-C and VM close can signal it and everything it started.
//!   - one `poll` loop feeds stdin and drains stdout and stderr together
//!     (a child that fills stderr while the parent reads stdout, or a stdin
//!     larger than a pipe, would deadlock a sequential reader). The captured
//!     streams keep only the latest `max_bytes` (`Tail`), and keep draining.
//!   - a `timeout` sends the group SIGTERM, then SIGKILL after a grace
//!     period, and gives up on the pipes a second later (a descendant that
//!     left the group can hold them open); the child is always reaped.
//!
//! The memory a result points into belongs to the `Capture` the caller keeps.

const std = @import("std");
const builtin = @import("builtin");
const seam = @import("system.zig");
const mio = @import("io.zig");
const proc_wait = @import("proc_wait.zig");

const posix = std.posix;
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Per-fd byte quantum per multiplexer / poll pass (doc 95 §6): prevents the
/// old 64 KiB/call throttle while keeping 64 concurrent noisy jobs fair.
pub const max_fd_quantum: usize = 256 * 1024;

/// Options controlling host-level behavior of `runWith` / `Job.waitWith`.
/// Signals belong to the CLI, not the library (doc 95 §9): `handle_signals`
/// defaults to `false` so `libmahina` never touches `SIGINT`/`SIGTTOU` or
/// `tcsetpgrp`.
pub const RunOpts = struct {
    handle_signals: bool = false,
};

/// Whether this target can spawn at all.
pub const supported = switch (builtin.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

/// A process id, or a placeholder of the same size where nothing can spawn:
/// `posix.pid_t` is an opaque handle on Windows, so a field typed by it cannot
/// default to 0 there.
const Pid = if (supported) posix.pid_t else i32;

/// How long a SIGTERM'd group has before SIGKILL, and how long after SIGKILL
/// the pipes are waited on.
const term_grace_ns: u64 = 500 * std.time.ns_per_ms;
const drain_grace_ns: u64 = 1000 * std.time.ns_per_ms;

/// The latest `cap` bytes written to a stream: a ring once it is full.
pub const Tail = struct {
    buf: std.ArrayList(u8) = .empty,
    cap: usize = 0,
    /// Where the oldest byte is, once the ring is full.
    head: usize = 0,
    /// Earlier bytes were dropped.
    dropped: bool = false,

    pub fn deinit(self: *Tail, gpa: Allocator) void {
        self.buf.deinit(gpa);
    }

    pub fn reset(self: *Tail, cap: usize) void {
        self.buf.clearRetainingCapacity();
        self.cap = cap;
        self.head = 0;
        self.dropped = false;
    }

    pub fn push(self: *Tail, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        if (bytes.len == 0) return;
        if (self.cap == 0) {
            self.dropped = true;
            return;
        }
        if (bytes.len >= self.cap) {
            // Everything before these bytes, and any excess of them, goes.
            if (self.buf.items.len > 0 or bytes.len > self.cap) self.dropped = true;
            self.buf.clearRetainingCapacity();
            try self.buf.appendSlice(gpa, bytes[bytes.len - self.cap ..]);
            self.head = 0;
            return;
        }
        var rest = bytes;
        if (self.buf.items.len < self.cap) {
            const n = @min(rest.len, self.cap - self.buf.items.len);
            try self.buf.appendSlice(gpa, rest[0..n]);
            rest = rest[n..];
        }
        while (rest.len > 0) {
            const n = @min(rest.len, self.cap - self.head);
            @memcpy(self.buf.items[self.head..][0..n], rest[0..n]);
            self.head = (self.head + n) % self.cap;
            self.dropped = true;
            rest = rest[n..];
        }
    }

    /// The kept bytes in order. Valid until the next `push` or `reset`.
    pub fn finish(self: *Tail) []const u8 {
        if (self.head != 0) {
            std.mem.rotate(u8, self.buf.items, self.head);
            self.head = 0;
        }
        return self.buf.items;
    }
};

/// The most stages a pipeline has (`proc_max_stages`): up to three
/// descriptors a stage while it runs.
pub const max_stages = seam.proc_max_stages;

/// What a call leaves behind for its result to point into.
pub const Capture = struct {
    out: Tail = .{},
    /// One per stage.
    errs: std.ArrayList(Tail) = .empty,
    sigs: std.ArrayList([24]u8) = .empty,
    stages: std.ArrayList(seam.ProcStage) = .empty,

    pub fn deinit(self: *Capture, gpa: Allocator) void {
        self.out.deinit(gpa);
        for (self.errs.items) |*t| t.deinit(gpa);
        self.errs.deinit(gpa);
        self.sigs.deinit(gpa);
        self.stages.deinit(gpa);
    }

    /// Room for `n` stages, every stream empty and capped at `cap`.
    fn prepare(self: *Capture, gpa: Allocator, n: usize, cap: usize) Allocator.Error!void {
        self.out.reset(cap);
        while (self.errs.items.len < n) try self.errs.append(gpa, .{});
        for (self.errs.items[0..n]) |*t| t.reset(cap);
        try self.sigs.resize(gpa, n);
        try self.stages.resize(gpa, n);
    }
};

/// `SIGKILL`, `SIGSEGV`... by name, never by number: the numbers differ by
/// platform and a recording replays on any of them.
fn signalName(sig: u32, buf: *[24]u8) []const u8 {
    const info = @typeInfo(posix.SIG).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (sig == value) return "SIG" ++ name;
    }
    return std.fmt.bufPrint(buf, "SIG{d}", .{sig}) catch "SIG?";
}

pub fn closeFd(fd: posix.fd_t) void {
    if (comptime !supported) return;
    _ = posix.system.close(fd);
}

fn setNonblocking(fd: posix.fd_t) void {
    const got = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    const flags: u32 = @intCast(@max(0, @as(isize, @intCast(got))));
    const nb: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    _ = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, flags | nb));
}

pub fn nowNs() u64 {
    return @intCast(mio.monotonicNs());
}

/// How a start failure reads to the program.
pub fn startClass(err: anyerror) seam.ErrorClass {
    return switch (err) {
        error.FileNotFound, error.NotDir, error.InvalidExe => .not_found,
        error.AccessDenied, error.PermissionDenied => .permission_denied,
        error.IsDir => .is_a_directory,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.TooManyOpenFiles => .too_many_open_files,
        else => .other,
    };
}

/// Look `name` up on `path` ("a:b:c") the way `execvp` does: the first entry
/// holding an executable file of that name. A relative entry is relative to
/// the child's `cwd`. Null with `denied` set when a file was there but not
/// executable.
fn searchPath(io: Io, path: []const u8, name: []const u8, cwd: ?[]const u8, buf: []u8, denied: *bool) ?[]const u8 {
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |entry| {
        const dir = if (entry.len == 0) "." else entry;
        const candidate = std.fmt.bufPrint(buf, "{s}/{s}", .{ dir, name }) catch continue;
        var probe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const probe = if (cwd != null and dir[0] != '/')
            std.fmt.bufPrint(&probe_buf, "{s}/{s}", .{ cwd.?, candidate }) catch continue
        else
            candidate;
        Io.Dir.cwd().access(io, probe, .{ .execute = true }) catch |e| {
            if (e == error.AccessDenied or e == error.PermissionDenied) denied.* = true;
            continue;
        };
        return candidate;
    }
    return null;
}

/// Package registry token env vars hidden from mahina programs and spawned
/// children (doc 92 §8).
pub fn isHiddenPackageEnv(name: []const u8) bool {
    return std.mem.eql(u8, name, "MAHINA_TOKEN") or
        std.mem.eql(u8, name, "MAHINA_TOKEN_ORIGIN");
}

pub fn stripHiddenPackageEnv(m: *std.process.Environ.Map) void {
    _ = m.swapRemove("MAHINA_TOKEN");
    _ = m.swapRemove("MAHINA_TOKEN_ORIGIN");
}

/// The process environment as a map, for a host that has none of its own.
pub fn processEnviron(gpa: Allocator) Allocator.Error!std.process.Environ.Map {
    var map = std.process.Environ.Map.init(gpa);
    errdefer map.deinit();
    if (comptime builtin.link_libc and supported) {
        var p: [*:null]?[*:0]u8 = std.c.environ;
        while (p[0]) |entry| : (p += 1) {
            const kv = std.mem.span(entry);
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            if (eq == 0) continue;
            try map.put(kv[0..eq], kv[eq + 1 ..]);
        }
    }
    return map;
}

/// Escalation state for a child that outlived its deadline.
const Deadline = struct {
    /// When the program asked the call to end; null: never.
    at: ?u64,
    timed_out: bool = false,
    term_at: u64 = 0,
    sent_kill: bool = false,
    kill_at: u64 = 0,
    /// The pipes are no longer waited on.
    give_up: bool = false,

    /// Move through TERM → KILL → give up as `now` passes each point. The
    /// group is signalled, not just the child.
    fn step(self: *Deadline, pid: posix.pid_t, now: u64) void {
        if (!self.timed_out) {
            const at = self.at orelse return;
            if (now < at) return;
            self.timed_out = true;
            self.term_at = now;
            _ = posix.system.kill(-pid, .TERM);
            return;
        }
        if (!self.sent_kill and now >= self.term_at + term_grace_ns) {
            self.sent_kill = true;
            self.kill_at = now;
            _ = posix.system.kill(-pid, .KILL);
            return;
        }
        if (self.sent_kill and now >= self.kill_at + drain_grace_ns) self.give_up = true;
    }

    /// Nanoseconds until the next deadline transition, or null if none.
    pub fn nextTimeoutNs(self: *const Deadline, now: u64) ?u64 {
        const next: ?u64 = if (!self.timed_out)
            self.at
        else if (!self.sent_kill)
            self.term_at + term_grace_ns
        else if (!self.give_up)
            self.kill_at + drain_grace_ns
        else
            null;
        const t = next orelse return null;
        return if (t <= now) 0 else t - now;
    }
};

/// This process's group.
fn ownPgrp() posix.pid_t {
    if (builtin.link_libc) {
        const C = struct {
            extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;
        };
        return C.getpgid(0);
    }
    return @intCast(posix.system.getpgid(0));
}

/// The terminal's foreground group (`tcgetpgrp`), or null when stdin is not a
/// terminal. libc builds call libc's, which std's wrapper does not reach.
fn ttyForeground() ?posix.pid_t {
    if (builtin.link_libc) {
        const C = struct {
            extern "c" fn tcgetpgrp(fd: c_int) posix.pid_t;
        };
        const g = C.tcgetpgrp(0);
        return if (g < 0) null else g;
    }
    return posix.tcgetpgrp(0) catch null;
}

fn ttySetForeground(pgrp: posix.pid_t) !void {
    if (builtin.link_libc) {
        const C = struct {
            extern "c" fn tcsetpgrp(fd: c_int, pgrp: posix.pid_t) c_int;
        };
        if (C.tcsetpgrp(0, pgrp) != 0) return error.NotATerminal;
        return;
    }
    try posix.tcsetpgrp(0, pgrp);
}

/// The terminal handed to a child that reads it (doc 75 §6): a child that
/// inherits stdin from a terminal we are the foreground group of becomes the
/// terminal's foreground group for its lifetime, or it would be stopped the
/// first time it read (`SIGTTIN`). The terminal then delivers Ctrl-C to it
/// directly. Handed back by `release`.
const Foreground = struct {
    saved: ?posix.pid_t = null,

    fn take(wanted: bool, pgid: posix.pid_t) Foreground {
        if (!wanted) return .{};
        const mine = ownPgrp();
        const fg = ttyForeground() orelse return .{};
        if (fg != mine) return .{};
        setForeground(pgid) catch return .{};
        // A child that read before it got the terminal is stopped: go on.
        _ = posix.system.kill(-pgid, .CONT);
        return .{ .saved = mine };
    }

    fn release(self: *Foreground) void {
        if (self.saved) |mine| setForeground(mine) catch {};
        self.saved = null;
    }

    /// `tcsetpgrp` from a background group raises SIGTTOU, so it is ignored
    /// around the call.
    fn setForeground(pgrp: posix.pid_t) !void {
        const ign: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
        var old: posix.Sigaction = undefined;
        posix.sigaction(.TTOU, &ign, &old);
        defer posix.sigaction(.TTOU, &old, null);
        try ttySetForeground(pgrp);
    }

    fn owns(self: *const Foreground) bool {
        return self.saved != null;
    }
};

const Pipes = struct {
    stdin: ?posix.fd_t = null,
    out: ?posix.fd_t = null,
    errs: [max_stages]?posix.fd_t = @splat(null),

    fn closeAll(self: *Pipes) void {
        if (self.stdin) |fd| closeFd(fd);
        self.stdin = null;
        if (self.out) |fd| closeFd(fd);
        self.out = null;
        for (&self.errs) |*p| {
            if (p.*) |fd| closeFd(fd);
            p.* = null;
        }
    }

    fn open(self: *const Pipes) bool {
        if (self.stdin != null or self.out != null) return true;
        for (self.errs) |p| if (p != null) return true;
        return false;
    }
};

/// One launched call: its children, the pipes to them and what they have
/// written so far. `run` makes one on the stack and waits for it at once; a
/// spawned background job (doc 75 Phase 3) is one on the heap that `advance`
/// moves along whenever the program looks at it.
pub const Job = struct {
    gpa: Allocator,
    n: usize = 0,
    pids: [max_stages]Pid = undefined,
    /// Whether each stage's exit has been observed (stage 0 is kept un-reaped
    /// while captured pipes or later stages remain active so the kernel cannot
    /// recycle `pgid == pids[0]`, doc 95 review H4).
    stage_exited: [max_stages]bool = @splat(false),
    /// How each child ended, once it has been reaped.
    ended: [max_stages]?Reaped = @splat(null),
    pgid: Pid = 0,
    pipes: Pipes = .{},
    /// What the first stage's stdin is fed from, and how much has gone.
    input: []const u8 = "",
    input_owned: bool = false,
    fed: usize = 0,
    stdout_captured: bool = false,
    stderr_captured: bool = false,
    /// Where the captured streams collect; the result points into it.
    cap: *Capture,
    dl: Deadline,
    /// Every child is reaped and the pipes are closed.
    finished: bool = false,
    /// The pump hit an error that left the stream state unknown.
    failed: bool = false,
    /// Failure classification when `failed == true` (e.g. `.too_many_open_files` on EMFILE, H3).
    fail_class: seam.ErrorClass = .other,

    pub fn init(gpa: Allocator, cap: *Capture) Job {
        return .{ .gpa = gpa, .cap = cap, .dl = .{ .at = null } };
    }

    /// Release the descriptors and the owned input. A job still running is
    /// `terminate`d first by whoever owns it.
    pub fn deinit(self: *Job) void {
        self.pipes.closeAll();
        if (self.input_owned) self.gpa.free(@constCast(self.input));
        self.input = "";
    }

    pub fn pid(self: *const Job) posix.pid_t {
        return self.pgid;
    }

    pub fn stagePids(self: *const Job, buf: *[max_stages]i32) []const i32 {
        for (0..self.n) |i| buf[i] = @intCast(self.pids[i]);
        return buf[0..self.n];
    }

    /// Whether the job still has to be waited on.
    pub fn running(self: *const Job) bool {
        return !self.finished;
    }

    /// Signal the whole group, unless every child has already been reaped:
    /// a reaped pid may be recycled, so a finished job is never signalled.
    pub fn signal(self: *Job, sig: posix.SIG) bool {
        if (comptime !supported) return false;
        if (self.finished) return false;
        _ = posix.system.kill(-self.pgid, sig);
        return true;
    }

    /// End the job now: SIGTERM, a moment to leave (OS-native wait, zero
    /// sleep polling), then SIGKILL, and reap everything. For a VM that is
    /// closing with children still running.
    pub fn terminate(self: *Job) void {
        if (comptime !supported) return;
        if (self.finished) return;
        _ = posix.system.kill(-self.pgid, .TERM);
        self.reapWithGrace(term_grace_ns);
        self.pipes.closeAll();
        self.finished = true;
    }

    pub fn allStagesReaped(self: *const Job) bool {
        for (0..self.n) |i| {
            if (self.ended[i] == null) return false;
        }
        return true;
    }

    /// True once every direct stage has reported exit (even if stage 0 is
    /// deliberately held un-reaped until captured pipes close so `pgid` cannot
    /// be recycled, doc 95 review H4).
    pub fn allStagesExited(self: *const Job) bool {
        for (0..self.n) |i| {
            if (!self.stage_exited[i] and self.ended[i] == null) return false;
        }
        return true;
    }

    /// Record that stage `idx` exited. Non-leader stages (`idx > 0`) are reaped
    /// blocking right away (handles macOS XNU `NOTE_EXIT`/`ESRCH` arriving
    /// before zombie transition, H6); stage 0 (`pgid` leader) is held un-reaped
    /// until `!pipesOpen() and allStagesExited()` so `-pgid` stays un-recyclable (H4).
    pub fn noteStageExited(self: *Job, idx: usize) void {
        self.stage_exited[idx] = true;
        if (idx > 0 and self.ended[idx] == null) {
            self.ended[idx] = reapBlocking(self.pids[idx], self.pgid, false);
        }
    }

    pub fn reapStageBlocking(self: *Job, idx: usize) void {
        self.stage_exited[idx] = true;
        if (self.ended[idx] == null) self.ended[idx] = reapBlocking(self.pids[idx], self.pgid, false);
    }

    pub fn stepDeadline(self: *Job, now: u64) void {
        self.dl.step(self.pgid, now);
    }

    pub fn nextDeadlineNs(self: *const Job, now: u64) ?u64 {
        return self.dl.nextTimeoutNs(now);
    }

    pub fn pipesOpen(self: *const Job) bool {
        return self.pipes.open();
    }

    pub fn closeAllPipes(self: *Job) void {
        self.pipes.closeAll();
    }

    pub fn giveUpPipes(self: *const Job) bool {
        return self.dl.give_up;
    }

    /// Reap remaining stages up to `grace_ns` using `proc_wait.Waiter`
    /// (`pidfd_open`/`kqueue`), then `SIGKILL` any survivors and reap them.
    fn reapWithGrace(self: *Job, grace_ns: u64) void {
        for (0..self.n) |i| {
            if (self.ended[i] == null) {
                if (tryReap(self.pids[i], self.pgid, false)) |r| {
                    self.ended[i] = r;
                    self.stage_exited[i] = true;
                }
            }
        }
        if (self.allStagesReaped()) return;

        const give_up = nowNs() + grace_ns;
        if (proc_wait.Waiter.init(false)) |w_init| {
            var waiter = w_init;
            defer waiter.deinit();
            var watches: [max_stages]proc_wait.ProcessWatch = @splat(.{});
            defer for (0..self.n) |i| waiter.removeProcess(&watches[i]);
            var ok_all = true;
            for (0..self.n) |i| {
                if (self.ended[i] != null) continue;
                watches[i] = waiter.addProcess(self.pids[i], i) catch {
                    ok_all = false;
                    break;
                };
                if (watches[i].already_exited) {
                    // Blocking reap on exit notification avoids macOS XNU
                    // pre-zombie WNOHANG==0 hang (H6).
                    self.ended[i] = reapBlocking(self.pids[i], self.pgid, false);
                    self.stage_exited[i] = true;
                }
            }
            if (ok_all) {
                var evs: [16]proc_wait.Event = undefined;
                while (!self.allStagesReaped()) {
                    const now = nowNs();
                    if (now >= give_up) break;
                    const n_ev = waiter.wait(&evs, give_up - now) catch break;
                    for (evs[0..n_ev]) |ev| {
                        if (!ev.exited) continue;
                        const idx: usize = @intCast(ev.token);
                        if (idx < self.n and self.ended[idx] == null) {
                            waiter.removeProcess(&watches[idx]);
                            self.ended[idx] = reapBlocking(self.pids[idx], self.pgid, false);
                            self.stage_exited[idx] = true;
                        }
                    }
                }
            }
        } else |_| {}

        if (!self.allStagesReaped()) {
            _ = posix.system.kill(-self.pgid, .KILL);
            for (0..self.n) |i| {
                if (self.ended[i] == null) {
                    self.ended[i] = reapBlocking(self.pids[i], self.pgid, false);
                    self.stage_exited[i] = true;
                }
            }
        }
    }

    /// Move the job along synchronously until every captured pipe has closed
    /// (or `dl.give_up` expired) and every stage is reaped, using `waiter`
    /// (zero sleep polling, self-pipe SIGINT when `waiter.watch_sigint`).
    pub fn waitOn(self: *Job, waiter: *proc_wait.Waiter, watch_stop: bool) void {
        if (self.finished) return;
        self.driveBlocking(waiter, watch_stop) catch |e| {
            _ = posix.system.kill(-self.pgid, .KILL);
            self.pipes.closeAll();
            self.failed = true;
            self.fail_class = startClass(e);
            for (0..self.n) |i| {
                if (self.ended[i] == null) self.ended[i] = reapBlocking(self.pids[i], self.pgid, false);
                self.stage_exited[i] = true;
            }
            self.finished = true;
            return;
        };
        self.pipes.closeAll();
        self.finished = true;
    }

    fn driveBlocking(self: *Job, waiter: *proc_wait.Waiter, watch_stop: bool) !void {
        const pipes = &self.pipes;
        // Register open pipes (tokens: 0 stdin, 1 stdout, 2+i stderr[i]).
        var reg_stdin = false;
        var reg_out = false;
        var reg_errs: [max_stages]bool = @splat(false);
        var watches: [max_stages]proc_wait.ProcessWatch = @splat(.{});
        defer {
            if (reg_stdin) if (pipes.stdin) |fd| waiter.removeFd(fd);
            if (reg_out) if (pipes.out) |fd| waiter.removeFd(fd);
            for (0..self.n) |i| {
                if (reg_errs[i]) if (pipes.errs[i]) |fd| waiter.removeFd(fd);
                waiter.removeProcess(&watches[i]);
            }
        }

        if (pipes.stdin) |fd| {
            try waiter.addFd(fd, 0, .{ .write = true });
            reg_stdin = true;
        }
        if (pipes.out) |fd| {
            try waiter.addFd(fd, 1, .{ .read = true });
            reg_out = true;
        }
        for (0..self.n) |i| {
            if (pipes.errs[i]) |fd| {
                try waiter.addFd(fd, @intCast(2 + i), .{ .read = true });
                reg_errs[i] = true;
            }
            if (!self.stage_exited[i] and self.ended[i] == null) {
                watches[i] = try waiter.addProcess(self.pids[i], @intCast(100 + i));
                if (watches[i].already_exited) {
                    waiter.removeProcess(&watches[i]);
                    self.noteStageExited(i);
                }
            }
        }

        var evs: [32]proc_wait.Event = undefined;
        while (true) {
            const now = nowNs();
            self.dl.step(self.pgid, now);
            if (self.dl.give_up and pipes.open()) {
                if (reg_stdin) if (pipes.stdin) |fd| waiter.removeFd(fd);
                if (reg_out) if (pipes.out) |fd| waiter.removeFd(fd);
                for (0..self.n) |i| {
                    if (reg_errs[i]) if (pipes.errs[i]) |fd| waiter.removeFd(fd);
                    reg_errs[i] = false;
                }
                reg_stdin = false;
                reg_out = false;
                pipes.closeAll();
            }
            if (!pipes.open() and self.allStagesExited()) {
                for (0..self.n) |i| {
                    if (self.ended[i] == null) {
                        waiter.removeProcess(&watches[i]);
                        self.ended[i] = reapBlocking(self.pids[i], self.pgid, watch_stop);
                    }
                }
                return;
            }

            // Interactive terminal foreground job (`watch_stop`) with no pipes:
            // pidfd / kqueue NOTE_EXIT report exits, not SIGSTOP. Without a
            // timeout, block directly in `wait4(WUNTRACED)`; with a timeout,
            // poll `WUNTRACED` and cap `waiter.wait` at 25 ms so both SIGSTOP
            // and timeout/SIGINT are observed promptly (M1).
            if (watch_stop and !pipes.open()) {
                if (self.dl.at == null and !self.dl.timed_out) {
                    for (0..self.n) |i| {
                        if (self.ended[i] == null) {
                            waiter.removeProcess(&watches[i]);
                            self.ended[i] = reapBlocking(self.pids[i], self.pgid, true);
                            self.stage_exited[i] = true;
                        }
                    }
                    return;
                }
                for (0..self.n) |i| {
                    if (self.ended[i] == null and !self.stage_exited[i]) {
                        if (tryReap(self.pids[i], self.pgid, true)) |r| {
                            waiter.removeProcess(&watches[i]);
                            self.ended[i] = r;
                            self.stage_exited[i] = true;
                        }
                    }
                }
                if (self.allStagesExited()) {
                    for (0..self.n) |i| {
                        if (self.ended[i] == null) {
                            waiter.removeProcess(&watches[i]);
                            self.ended[i] = reapBlocking(self.pids[i], self.pgid, true);
                        }
                    }
                    return;
                }
            }

            var timeout_ns = self.dl.nextTimeoutNs(now);
            if (watch_stop and !pipes.open()) {
                const stop_poll_ns: u64 = 25 * std.time.ns_per_ms;
                timeout_ns = if (timeout_ns) |t| @min(t, stop_poll_ns) else stop_poll_ns;
            }
            const n_ev = try waiter.wait(&evs, timeout_ns);
            for (evs[0..n_ev]) |ev| {
                if (ev.sigint) {
                    _ = posix.system.kill(-self.pgid, .INT);
                    continue;
                }
                if (ev.wakeup) continue;
                if (ev.exited) {
                    const idx: usize = @intCast(ev.token - 100);
                    if (idx < self.n and !self.stage_exited[idx]) {
                        waiter.removeProcess(&watches[idx]);
                        self.noteStageExited(idx);
                    }
                    continue;
                }
                if (ev.token == 0) {
                    if (pipes.stdin) |fd| {
                        if (ev.err or ev.hup or !feedStdinQuantum(fd, self.input, &self.fed, max_fd_quantum)) {
                            waiter.removeFd(fd);
                            reg_stdin = false;
                            closeFd(fd);
                            pipes.stdin = null;
                        }
                    }
                } else if (ev.token == 1) {
                    if (pipes.out) |fd| {
                        if (!try drainFdQuantum(self.gpa, fd, &self.cap.out, max_fd_quantum)) {
                            waiter.removeFd(fd);
                            reg_out = false;
                            closeFd(fd);
                            pipes.out = null;
                        }
                    }
                } else if (ev.token >= 2 and ev.token < 2 + self.n) {
                    const i: usize = @intCast(ev.token - 2);
                    if (pipes.errs[i]) |fd| {
                        if (!try drainFdQuantum(self.gpa, fd, &self.cap.errs.items[i], max_fd_quantum)) {
                            waiter.removeFd(fd);
                            reg_errs[i] = false;
                            closeFd(fd);
                            pipes.errs[i] = null;
                        }
                    }
                }
            }
        }
    }

    /// Non-blocking pass over the job: drain up to `max_fd_quantum` (256 KiB)
    /// per ready pipe fd, step the deadline, and non-blockingly reap any
    /// exited stages. True once every pipe is closed (or `dl.give_up`) and
    /// every stage is reaped.
    pub fn poll(self: *Job) bool {
        if (self.finished) return true;
        self.pumpNonBlocking() catch {
            _ = posix.system.kill(-self.pgid, .KILL);
            self.pipes.closeAll();
            self.failed = true;
            for (0..self.n) |i| {
                if (self.ended[i] == null) self.ended[i] = reapBlocking(self.pids[i], self.pgid, false);
            }
            self.finished = true;
            return true;
        };
        if (self.dl.give_up) self.pipes.closeAll();
        for (0..self.n) |i| {
            if (self.ended[i] == null) {
                if (i == 0 and self.pipes.open()) continue;
                if (tryReap(self.pids[i], self.pgid, false)) |r| {
                    self.ended[i] = r;
                    self.stage_exited[i] = true;
                }
            }
        }
        if (self.pipes.open() or !self.allStagesReaped()) return false;
        self.finished = true;
        return true;
    }

    fn pumpNonBlocking(self: *Job) !void {
        const pipes = &self.pipes;
        self.dl.step(self.pgid, nowNs());
        if (self.dl.give_up or !pipes.open()) return;
        if (pipes.stdin) |fd| {
            if (!feedStdinQuantum(fd, self.input, &self.fed, max_fd_quantum)) {
                closeFd(fd);
                pipes.stdin = null;
            }
        }
        if (pipes.out) |fd| {
            if (!try drainFdQuantum(self.gpa, fd, &self.cap.out, max_fd_quantum)) {
                closeFd(fd);
                pipes.out = null;
            }
        }
        for (0..self.n) |i| {
            if (pipes.errs[i]) |fd| {
                if (!try drainFdQuantum(self.gpa, fd, &self.cap.errs.items[i], max_fd_quantum)) {
                    closeFd(fd);
                    pipes.errs[i] = null;
                }
            }
        }
    }

    /// Block until the job ends.
    pub fn wait(self: *Job) void {
        self.waitWith(false);
    }

    pub fn waitWith(self: *Job, handle_signals: bool) void {
        if (self.finished) return;
        var waiter = proc_wait.Waiter.init(handle_signals) catch |e| {
            _ = posix.system.kill(-self.pgid, .KILL);
            self.pipes.closeAll();
            self.failed = true;
            self.fail_class = startClass(e);
            for (0..self.n) |i| {
                if (self.ended[i] == null) self.ended[i] = reapBlocking(self.pids[i], self.pgid, false);
                self.stage_exited[i] = true;
            }
            self.finished = true;
            return;
        };
        defer waiter.deinit();
        self.waitOn(&waiter, false);
    }

    /// What the finished job did. Slices point into `cap`.
    pub fn result(self: *Job) seam.ProcResult {
        if (self.failed) return .{ .fail = .{ .class = self.fail_class } };
        var truncated = self.stdout_captured and self.cap.out.dropped;
        for (0..self.n) |i| {
            const stderr_bytes: []const u8 = if (self.stderr_captured) blk: {
                if (self.cap.errs.items[i].dropped) truncated = true;
                break :blk self.cap.errs.items[i].finish();
            } else "";
            self.cap.stages.items[i] = .{
                .status = switch (self.ended[i].?) {
                    .exited => |c| .{ .exited = c },
                    .signaled => |sig| .{ .signaled = signalName(sig, &self.cap.sigs.items[i]) },
                },
                .stderr = stderr_bytes,
            };
        }
        return .{ .done = .{
            .stages = self.cap.stages.items,
            .stdout = if (self.stdout_captured) self.cap.out.finish() else "",
            .timed_out = self.dl.timed_out,
            .truncated = truncated,
            .stdout_captured = self.stdout_captured,
            .stderr_captured = self.stderr_captured,
        } };
    }
};

const Reaped = union(enum) { exited: u32, signaled: u32 };

/// The signal a name stands for (`"TERM"` or `"SIGTERM"`), or null.
/// Restricted to `seam.isValidSignalName` so live hosts and replay agree on all targets.
pub fn parseSignal(name: []const u8) ?posix.SIG {
    if (!seam.isValidSignalName(name)) return null;
    const bare = if (std.mem.startsWith(u8, name, "SIG")) name[3..] else name;
    const info = @typeInfo(posix.SIG).@"enum";
    inline for (info.field_names, info.field_values) |field, value| {
        if (std.mem.eql(u8, field, bare) and @intFromEnum(@as(posix.SIG, @enumFromInt(value))) > 0)
            return @enumFromInt(value);
    }
    return null;
}

/// Drain a non-blocking pipe `fd` into `tail` up to `quantum` bytes or until
/// `EAGAIN`/`EOF`. Returns `true` if `fd` stays open, `false` on EOF/error.
pub fn drainFdQuantum(gpa: Allocator, fd: posix.fd_t, tail: *Tail, quantum: usize) Allocator.Error!bool {
    var scratch: [64 * 1024]u8 = undefined;
    var drained: usize = 0;
    while (drained < quantum) {
        const want = @min(scratch.len, quantum - drained);
        const rc = posix.system.read(fd, &scratch, want);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const got: usize = @intCast(rc);
                if (got == 0) return false;
                try tail.push(gpa, scratch[0..got]);
                drained += got;
            },
            .AGAIN => return true,
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

/// Read and discard up to `quantum` bytes from a non-blocking pipe `fd`.
/// Returns `true` if `fd` stays open (`EAGAIN` or quantum reached), `false` on EOF/error.
pub fn drainDiscardQuantum(fd: posix.fd_t, quantum: usize) bool {
    var scratch: [16 * 1024]u8 = undefined;
    var drained: usize = 0;
    while (drained < quantum) {
        const want = @min(scratch.len, quantum - drained);
        const rc = posix.system.read(fd, &scratch, want);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                drained += @intCast(rc);
            },
            .AGAIN => return true,
            .INTR => continue,
            else => return false,
        }
    }
    return true;
}

/// Write non-blocking stdin bytes from `input[fed.*..]` up to `quantum` bytes.
/// Returns `true` if `fd` stays open, `false` once all bytes are sent or the
/// child closed stdin (`EPIPE`/error).
pub fn feedStdinQuantum(fd: posix.fd_t, input: []const u8, fed: *usize, quantum: usize) bool {
    var sent: usize = 0;
    while (fed.* < input.len and sent < quantum) {
        const rem = input.len - fed.*;
        const want = @min(rem, quantum - sent);
        const rc = posix.system.write(fd, input[fed.*..].ptr, want);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const wrote: usize = @intCast(rc);
                fed.* += wrote;
                sent += wrote;
            },
            .AGAIN => return true,
            .INTR => continue,
            else => return false,
        }
    }
    return fed.* < input.len;
}

/// One non-blocking look at whether `pid` has ended (exact PID only, never -1).
pub fn tryReap(pid: posix.pid_t, pgid: posix.pid_t, watch_stop: bool) ?Reaped {
    while (true) {
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        var options: u32 = posix.W.NOHANG;
        if (watch_stop) options |= posix.W.UNTRACED;
        const rc = posix.system.wait4(pid, &status, @intCast(options), null);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                const s: u32 = @bitCast(@as(i32, status));
                if (watch_stop and (s & 0xff == 0x7f)) {
                    const sig = (s >> 8) & 0xff;
                    _ = posix.system.kill(-pgid, .KILL);
                    _ = reapBlocking(pid, pgid, false);
                    return .{ .signaled = sig };
                }
                if (posix.W.IFSIGNALED(s)) return .{ .signaled = @intFromEnum(posix.W.TERMSIG(s)) };
                return .{ .exited = posix.W.EXITSTATUS(s) };
            },
            .INTR => continue,
            // Already reaped: nothing more to learn.
            else => return .{ .exited = 0 },
        }
    }
}

/// Blocking wait on a single specific `pid` (never -1), used after `SIGKILL`
/// or for interactive `watch_stop` jobs with no pipes and no timeout.
fn reapBlocking(pid: posix.pid_t, pgid: posix.pid_t, watch_stop: bool) Reaped {
    var stopped_by: ?u32 = null;
    while (true) {
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        const options: u32 = if (watch_stop) posix.W.UNTRACED else 0;
        const rc = posix.system.wait4(pid, &status, @intCast(options), null);
        switch (posix.errno(rc)) {
            .SUCCESS => if (rc != 0) {
                const s: u32 = @bitCast(@as(i32, status));
                // (std's `IFSTOPPED` takes a core-dumped SIGSEGV for a stop.)
                if (s & 0xff == 0x7f) {
                    stopped_by = (s >> 8) & 0xff;
                    _ = posix.system.kill(-pgid, .KILL);
                    continue;
                }
                if (stopped_by) |sig| return .{ .signaled = sig };
                if (posix.W.IFSIGNALED(s)) return .{ .signaled = @intFromEnum(posix.W.TERMSIG(s)) };
                return .{ .exited = posix.W.EXITSTATUS(s) };
            },
            .INTR => continue,
            .CHILD => return .{ .exited = 0 },
            else => return .{ .exited = 0 },
        }
    }
}

fn openOutFile(path: []const u8, append: bool, trunc: bool) posix.OpenError!posix.fd_t {
    var flags: posix.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = trunc,
        .APPEND = append,
        .CLOEXEC = true,
    };
    if (@hasField(posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    return posix.openat(posix.AT.FDCWD, path, flags, 0o666);
}

/// Start `req` on `job`: every stage is launched before any is waited on, all
/// in one process group. `host_env` is the environment an omitted `req.env`
/// means; null: the process environment. A stage that cannot be started ends
/// the ones before it and fails the call, leaving `job` with nothing to wait
/// on. `own_input` copies stdin bytes into the job, for a job that outlives
/// the request.
pub fn start(job: *Job, io: Io, host_env: ?*const std.process.Environ.Map, req: seam.ProcRequest, own_input: bool) ?seam.ProcFail {
    if (comptime !supported) return .{ .class = .other };
    const gpa = job.gpa;
    const cap = job.cap;
    const n = req.stages.len;
    if (n == 0 or n > max_stages) return .{ .class = .other };
    for (req.stages, 0..) |argv, i| {
        if (argv.len == 0) return .{ .stage = @intCast(i), .class = .not_found };
    }

    // The children's whole environment.
    var own_env: ?std.process.Environ.Map = null;
    defer if (own_env) |*m| m.deinit();
    const env: *const std.process.Environ.Map = blk: {
        if (req.env) |pairs| {
            own_env = std.process.Environ.Map.init(gpa);
            for (pairs) |kv| own_env.?.put(kv.name, kv.value) catch return .{ .class = .other };
            break :blk &own_env.?;
        }
        if (host_env) |m| break :blk m;
        own_env = processEnviron(gpa) catch return .{ .class = .other };
        stripHiddenPackageEnv(&own_env.?);
        break :blk &own_env.?;
    };

    // The programs: a name with a slash is used as given (relative to the
    // child's cwd, as exec does); a bare name is searched for on its PATH.
    // All of them are found before any is started.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var exes: [max_stages][]const u8 = undefined;
    for (req.stages, 0..) |argv, i| {
        const prog = argv[0];
        if (std.mem.indexOfScalar(u8, prog, '/') != null) {
            exes[i] = prog;
            continue;
        }
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var denied = false;
        const found = searchPath(io, env.get("PATH") orelse "", prog, req.cwd, &path_buf, &denied) orelse
            return .{ .stage = @intCast(i), .class = if (denied) .permission_denied else .not_found };
        exes[i] = arena.dupe(u8, found) catch return .{ .class = .other };
    }

    // The first stage's stdin.
    var stdin_file: ?Io.File = null;
    defer if (stdin_file) |f| f.close(io);
    const input: []const u8 = switch (req.stdin) {
        .bytes => |b| b,
        else => "",
    };
    const first_stdin: std.process.SpawnOptions.StdIo = switch (req.stdin) {
        .empty => .ignore,
        .bytes => .pipe,
        .inherit => .inherit,
        .file => |path| blk: {
            stdin_file = Io.Dir.cwd().openFile(io, path, .{}) catch |e| return .{ .class = startClass(e) };
            break :blk .{ .file = stdin_file.? };
        },
    };

    // Redirected output files (doc 95 §3.2): opened relative to the parent's
    // cwd with CLOEXEC, checked for same-(dev, ino) aliasing when both stdout
    // and stderr target files (without truncating an existing file on error),
    // and closed in the parent immediately after spawning all stages.
    var stdout_file_fd: ?posix.fd_t = null;
    defer if (stdout_file_fd) |fd| closeFd(fd);
    var stderr_file_fd: ?posix.fd_t = null;
    defer if (stderr_file_fd) |fd| closeFd(fd);
    const both_files = req.stdout == .file and req.stderr == .file;
    switch (req.stdout) {
        .file => |f| {
            stdout_file_fd = openOutFile(f.path, f.append, !f.append and !both_files) catch |e|
                return .{ .stage = 0, .class = startClass(e) };
        },
        else => {},
    }
    switch (req.stderr) {
        .file => |f| {
            // Multi-stage pipeline stderr shares one open file description;
            // O_APPEND ensures concurrent stage writes append atomically.
            const use_append = f.append or n > 1;
            stderr_file_fd = openOutFile(f.path, use_append, !f.append and !both_files) catch |e|
                return .{ .stage = 0, .class = startClass(e) };
        },
        else => {},
    }
    if (both_files) {
        if (proc_wait.sameOpenFile(stdout_file_fd.?, stderr_file_fd.?)) {
            return .{ .stage = 0, .class = .same_output_file };
        }
        if (!req.stdout.file.append) proc_wait.truncateFd(stdout_file_fd.?);
        if (!req.stderr.file.append) proc_wait.truncateFd(stderr_file_fd.?);
    }

    cap.prepare(gpa, n, req.max_bytes) catch return .{ .class = .other };

    var pipes: Pipes = .{};
    var pids: [max_stages]posix.pid_t = undefined;
    var started: usize = 0;
    var pgid: posix.pid_t = 0;
    // The read end that feeds the next stage, and (for stderr merged into a
    // captured stdout) the pipe the last stage writes both streams to.
    var prev_r: ?posix.fd_t = null;
    var merged: ?[2]posix.fd_t = null;
    var failure: ?seam.ProcFail = null;

    for (req.stages, 0..) |argv, i| {
        const last = i == n - 1;
        const stdin_mode: std.process.SpawnOptions.StdIo = if (i == 0)
            first_stdin
        else
            .{ .file = .{ .handle = prev_r.?, .flags = .{ .nonblocking = false } } };

        var next_r: ?posix.fd_t = null;
        var w: ?posix.fd_t = null;
        var out_spawn: std.process.SpawnOptions.StdIo = undefined;
        var err_mode: std.process.SpawnOptions.StdIo = switch (req.stderr) {
            .capture, .stream => .pipe,
            .discard => .ignore,
            .inherit => .inherit,
            .merge => .ignore,
            .file => .{ .file = .{ .handle = stderr_file_fd.?, .flags = .{ .nonblocking = false } } },
        };
        if (!last) {
            // This stage's stdout is the next one's stdin.
            // std's pipe2 falls back to pipe() + F_SETFD where the platform has
            // no pipe2 (macOS); posix.system.pipe2 is void there.
            const fds = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |e| {
                failure = .{ .stage = @intCast(i), .class = startClass(e) };
                break;
            };
            next_r = fds[0];
            w = fds[1];
            out_spawn = .{ .file = .{ .handle = fds[1], .flags = .{ .nonblocking = false } } };
            if (req.stderr == .merge) err_mode = out_spawn;
        } else {
            const out_mode: std.process.SpawnOptions.StdIo = switch (req.stdout) {
                .capture, .stream => .pipe,
                .discard => .ignore,
                .inherit => .inherit,
                .file => .{ .file = .{ .handle = stdout_file_fd.?, .flags = .{ .nonblocking = false } } },
                .merge => unreachable,
            };
            out_spawn = out_mode;
            if (req.stderr == .merge and (req.stdout == .capture or req.stdout == .stream)) {
                // One pipe, both streams: this file reads it.
                const fds = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |e| {
                    failure = .{ .stage = @intCast(i), .class = startClass(e) };
                    break;
                };
                merged = fds;
                out_spawn = .{ .file = .{ .handle = fds[1], .flags = .{ .nonblocking = false } } };
                err_mode = out_spawn;
            } else if (req.stderr == .merge) {
                // stdout is not piped: stderr goes where stdout goes (file, discard, or inherit).
                err_mode = out_mode;
            }
        }

        const child = std.process.spawn(io, .{
            .argv = argv,
            .exe = .{ .explicit = .{ .dir = Io.Dir.cwd(), .path = exes[i] } },
            .cwd = if (req.cwd) |path| .{ .path = path } else .inherit,
            .environ_map = env,
            .stdin = stdin_mode,
            .stdout = out_spawn,
            .stderr = err_mode,
            .pgid = pgid,
        }) catch |e| {
            if (next_r) |fd| closeFd(fd);
            if (w) |fd| closeFd(fd);
            if (merged) |m| {
                closeFd(m[0]);
                closeFd(m[1]);
                merged = null;
            }
            failure = .{ .stage = @intCast(i), .class = startClass(e) };
            break;
        };
        // Only the children hold these ends now; a read end reaches EOF when
        // its writer and that writer's descendants let go.
        if (w) |fd| closeFd(fd);
        if (merged) |m| closeFd(m[1]);
        if (prev_r) |fd| closeFd(fd);
        prev_r = next_r;

        const pid: posix.pid_t = child.id.?;
        pids[i] = pid;
        if (i == 0) {
            pgid = pid;
            if (child.stdin) |f| pipes.stdin = f.handle;
        }
        if (child.stderr) |f| {
            setNonblocking(f.handle);
            pipes.errs[i] = f.handle;
        }
        if (last) {
            if (child.stdout) |f| {
                setNonblocking(f.handle);
                pipes.out = f.handle;
            }
            if (merged) |m| {
                setNonblocking(m[0]);
                pipes.out = m[0];
            }
        }
        started += 1;
    }

    if (failure) |f| {
        if (prev_r) |fd| closeFd(fd);
        pipes.closeAll();
        if (started > 0) _ = posix.system.kill(-pgid, .KILL);
        for (pids[0..started]) |pid| _ = reapBlocking(pid, pgid, false);
        return f;
    }

    job.n = n;
    job.pids = pids;
    job.stage_exited = @splat(false);
    job.ended = @splat(null);
    job.failed = false;
    job.fail_class = .other;
    job.pgid = pgid;
    job.pipes = pipes;
    job.stdout_captured = req.stdout == .capture;
    job.stderr_captured = req.stderr == .capture;
    job.dl = .{ .at = if (req.timeout_ns) |t| nowNs() +| t else null };
    job.fed = 0;
    if (job.pipes.stdin) |fd| {
        if (input.len == 0) {
            closeFd(fd);
            job.pipes.stdin = null;
        } else {
            setNonblocking(fd);
            if (own_input) {
                job.input = gpa.dupe(u8, input) catch {
                    job.terminate();
                    return .{ .class = .other };
                };
                job.input_owned = true;
            } else job.input = input;
        }
    }
    return null;
}

/// Run `req` to completion with default options (`handle_signals = false`).
pub fn run(gpa: Allocator, io: Io, host_env: ?*const std.process.Environ.Map, req: seam.ProcRequest, cap: *Capture) seam.ProcResult {
    return runWith(gpa, io, host_env, req, cap, .{});
}

/// Run `req` to completion. See `start`. The result points into `cap`.
/// When `opts.handle_signals` is true (CLI only), installs the self-pipe
/// `SIGINT` handler before spawning and hands the terminal foreground to an
/// interactive `stdin = .inherit` child.
pub fn runWith(
    gpa: Allocator,
    io: Io,
    host_env: ?*const std.process.Environ.Map,
    req: seam.ProcRequest,
    cap: *Capture,
    opts: RunOpts,
) seam.ProcResult {
    if (comptime !supported) return .{ .fail = .{ .class = .other } };
    var waiter = proc_wait.Waiter.init(opts.handle_signals) catch |e| return .{ .fail = .{ .class = startClass(e) } };
    defer waiter.deinit();

    var job = Job.init(gpa, cap);
    defer job.deinit();
    if (start(&job, io, host_env, req, false)) |fail| return .{ .fail = fail };
    var fg = Foreground.take(opts.handle_signals and req.stdin == .inherit, job.pgid);
    defer fg.release();
    job.waitOn(&waiter, fg.owns());
    return job.result();
}

const testing = std.testing;

test "signals are found by name, with or without the prefix" {
    try testing.expectEqual(posix.SIG.TERM, parseSignal("TERM").?);
    try testing.expectEqual(posix.SIG.INT, parseSignal("SIGINT").?);
    try testing.expect(parseSignal("NOPE") == null);
    try testing.expect(parseSignal("") == null);
    try testing.expect(parseSignal("SIG") == null);
}

test "Tail keeps the latest bytes and says when it dropped some" {
    var t: Tail = .{};
    defer t.deinit(testing.allocator);
    t.reset(4);
    try t.push(testing.allocator, "ab");
    try testing.expectEqualStrings("ab", t.finish());
    try testing.expect(!t.dropped);
    try t.push(testing.allocator, "cd");
    try testing.expect(!t.dropped);
    try t.push(testing.allocator, "ef");
    try testing.expectEqualStrings("cdef", t.finish());
    try testing.expect(t.dropped);
    try t.push(testing.allocator, "ghijklm");
    try testing.expectEqualStrings("jklm", t.finish());
    t.reset(3);
    try t.push(testing.allocator, "abc");
    try testing.expect(!t.dropped);
    try testing.expectEqualStrings("abc", t.finish());
    t.reset(0);
    try t.push(testing.allocator, "x");
    try testing.expectEqualStrings("", t.finish());
    try testing.expect(t.dropped);
}

test "Tail ring wraps without losing order" {
    var t: Tail = .{};
    defer t.deinit(testing.allocator);
    t.reset(5);
    var expect: [64]u8 = undefined;
    var n: usize = 0;
    var c: u8 = 'a';
    while (n < 60) : (n += 1) {
        expect[n] = c;
        try t.push(testing.allocator, &.{c});
        c = if (c == 'z') 'a' else c + 1;
    }
    try testing.expectEqualStrings(expect[55..60], t.finish());
}

// ---- Real-process tests: Ctrl-C forwarding, timeouts and VM-close cleanup ----

/// Whether anything is left in process group `pgid`, waiting a moment for
/// the kernel and init to reap what was killed.
fn groupGone(pgid: posix.pid_t) bool {
    var tries: usize = 0;
    while (tries < 600) : (tries += 1) {
        posix.kill(-pgid, @enumFromInt(0)) catch |e| return e == error.ProcessNotFound;
        _ = posix.poll(&.{}, 5) catch {};
    }
    return false;
}

fn pidGone(pid: posix.pid_t) bool {
    return groupGone(pid);
}

test "[REQ-48.1] [REQ-48.2] Ctrl-C reaches the child's group, and the call ends as the child does" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const r = runWith(testing.allocator, threaded.io(), null, .{
        .stages = &.{&.{ "/bin/sh", "-c", "trap 'echo got; exit 7' INT; kill -INT $PPID; while :; do sleep 0.05; done" }},
        .max_bytes = 64,
        .timeout_ns = 20 * std.time.ns_per_s,
    }, &cap, .{ .handle_signals = true });
    try testing.expect(!r.done.timed_out);
    try testing.expectEqual(@as(u32, 7), r.done.stages[0].status.exited);
    try testing.expectEqualStrings("got\n", r.done.stdout);
}

test "doc 95 §9: run with handle_signals=false never touches SIGINT or SIGCHLD handlers" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var before_int: posix.Sigaction = undefined;
    var before_chld: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before_int);
    posix.sigaction(.CHLD, null, &before_chld);

    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const r = run(testing.allocator, threaded.io(), null, .{
        .stages = &.{&.{ "/bin/sh", "-c", "echo ok" }},
        .max_bytes = 64,
    }, &cap);
    try testing.expectEqualStrings("ok\n", r.done.stdout);

    var after_int: posix.Sigaction = undefined;
    var after_chld: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &after_int);
    posix.sigaction(.CHLD, null, &after_chld);
    try testing.expectEqual(before_int.handler.handler, after_int.handler.handler);
    try testing.expectEqual(before_chld.handler.handler, after_chld.handler.handler);
}

test "doc 95 §6: job.poll drains up to 256 KiB per pass instead of throttling at 64 KiB" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var job = Job.init(testing.allocator, &cap);
    defer job.deinit();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    // Emit 256 KiB and exit; wait briefly for data to enter the pipe, then poll.
    const fail = start(&job, threaded.io(), null, .{
        .stages = &.{&.{ "/bin/sh", "-c", "head -c 262144 /dev/zero" }},
        .max_bytes = 512 * 1024,
        .timeout_ns = 10 * std.time.ns_per_s,
    }, true);
    try testing.expect(fail == null);
    var polls: usize = 0;
    var max_single_gain: usize = 0;
    while (!job.poll()) {
        const before = cap.out.buf.items.len;
        // Let the producer refill the pipe slightly between polls.
        _ = posix.poll(&.{}, 1) catch {};
        _ = job.poll();
        const gain = cap.out.buf.items.len - before;
        if (gain > max_single_gain) max_single_gain = gain;
        polls += 1;
        if (polls > 2000) return error.TestUnexpectedResult;
    }
    try testing.expectEqual(@as(usize, 262144), job.result().done.stdout.len);
    // With the old 64 KiB/call cap, a single poll could never read > 65536 bytes.
    // On a fast kernel pipe, draining in a loop finishes 256 KiB in very few polls.
    try testing.expect(polls <= 16);
}

test "doc 95 §6: RLIMIT_NOFILE exhaustion fails spawn cleanly and leaves running jobs intact" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // Run inside a forked child so lowering RLIMIT_NOFILE cannot affect other tests.
    const pid_rc = std.os.linux.fork();
    const fork_pid: isize = @bitCast(pid_rc);
    if (fork_pid < 0) return error.Unexpected;
    if (fork_pid == 0) {
        // Child: start one real job first, then exhaust almost all remaining FDs
        // under a tight RLIMIT_NOFILE, verify a second spawn fails cleanly with
        // .too_many_open_files, release dummy FDs, and verify job 1 completes.
        const rc_exit: u8 = blk: {
            var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{ .async_limit = .nothing });
            defer threaded.deinit();
            var cap1: Capture = .{};
            defer cap1.deinit(std.heap.page_allocator);
            var job1 = Job.init(std.heap.page_allocator, &cap1);
            defer job1.deinit();
            if (start(&job1, threaded.io(), null, .{
                .stages = &.{&.{ "/bin/sh", "-c", "sleep 0.05; echo alive" }},
                .max_bytes = 64,
                .timeout_ns = 10 * std.time.ns_per_s,
            }, true) != null) break :blk 2;

            const lim = posix.getrlimit(.NOFILE) catch break :blk 3;
            const low: u64 = 32;
            const new_cur = @min(lim.cur, low);
            posix.setrlimit(.NOFILE, .{ .cur = new_cur, .max = lim.max }) catch break :blk 4;

            // Fill remaining FD slots with /dev/null until open fails with EMFILE.
            var fillers: [64]posix.fd_t = @splat(-1);
            var nfill: usize = 0;
            while (nfill < fillers.len) {
                const orc = posix.system.open("/dev/null", .{ .CLOEXEC = true }, 0);
                if (posix.errno(orc) != .SUCCESS) break;
                fillers[nfill] = @intCast(orc);
                nfill += 1;
            }

            // Now a second spawn (pipeline requiring pipes + spawn) must fail
            // cleanly with too_many_open_files (or other if spawn hits it).
            var cap2: Capture = .{};
            defer cap2.deinit(std.heap.page_allocator);
            var job2 = Job.init(std.heap.page_allocator, &cap2);
            defer job2.deinit();
            const f2 = start(&job2, threaded.io(), null, .{
                .stages = &.{ &.{ "/bin/sh", "-c", "echo a" }, &.{ "/bin/sh", "-c", "cat" } },
                .max_bytes = 64,
            }, true);
            if (f2 == null) break :blk 5;
            if (f2.?.class != .too_many_open_files) break :blk 6;

            // Release filler FDs so Waiter can open epoll/eventfd/pidfd and wait on job1.
            for (fillers[0..nfill]) |fd| _ = posix.system.close(fd);
            job1.wait();
            const r1 = job1.result();
            if (r1 != .done or !std.mem.eql(u8, r1.done.stdout, "alive\n")) break :blk 7;
            break :blk 0;
        };
        std.os.linux.exit_group(rc_exit);
    }
    const reaped = reapBlocking(@intCast(fork_pid), @intCast(fork_pid), false);
    try testing.expectEqual(Reaped{ .exited = 0 }, reaped);
}

test "[REQ-49.1] a timeout ends the program and everything it started" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const r = run(testing.allocator, threaded.io(), null, .{
        .stages = &.{&.{ "/bin/sh", "-c", "sleep 30 & echo $!; wait" }},
        .max_bytes = 64,
        .timeout_ns = 200 * std.time.ns_per_ms,
    }, &cap);
    try testing.expect(r.done.timed_out);
    const line = std.mem.trimEnd(u8, r.done.stdout, "\n");
    const grandchild = try std.fmt.parseInt(posix.pid_t, line, 10);
    try testing.expect(pidGone(grandchild));
}

test "doc 95 §3.2: file redirection (truncate, append, merge, pipeline, same-file symlink refusal, open error)" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const io_inst = threaded.io();

    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var sym_buf: [256]u8 = undefined;
    var rel_buf: [256]u8 = undefined;
    const out_path = try std.fmt.bufPrint(&out_buf, ".zig-cache/tmp/{s}/out.txt", .{&tmp.sub_path});
    const err_path = try std.fmt.bufPrint(&err_buf, ".zig-cache/tmp/{s}/err.txt", .{&tmp.sub_path});
    const sym_path = try std.fmt.bufPrint(&sym_buf, ".zig-cache/tmp/{s}/out-link.txt", .{&tmp.sub_path});
    const rel_path = try std.fmt.bufPrint(&rel_buf, ".zig-cache/tmp/{s}/./out.txt", .{&tmp.sub_path});

    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);

    // 1. Single command: stdout and stderr to separate files (truncate).
    {
        const r = run(testing.allocator, io_inst, null, .{
            .stages = &.{&.{ "/bin/sh", "-c", "printf 'first-out'; printf 'first-err' >&2" }},
            .stdout = .{ .file = .{ .path = out_path, .append = false } },
            .stderr = .{ .file = .{ .path = err_path, .append = false } },
            .max_bytes = 64,
        }, &cap);
        try testing.expect(r == .done);
        try testing.expect(!r.done.stdout_captured);
        try testing.expect(!r.done.stderr_captured);
        const o1 = try tmp.dir.readFileAlloc(io_inst, "out.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(o1);
        const e1 = try tmp.dir.readFileAlloc(io_inst, "err.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(e1);
        try testing.expectEqualStrings("first-out", o1);
        try testing.expectEqualStrings("first-err", e1);
    }

    // 2. Append = true appends without truncating; append = false truncates.
    {
        const r = run(testing.allocator, io_inst, null, .{
            .stages = &.{&.{ "/bin/sh", "-c", "printf '+more'" }},
            .stdout = .{ .file = .{ .path = out_path, .append = true } },
            .stderr = .discard,
            .max_bytes = 64,
        }, &cap);
        try testing.expect(r == .done);
        const o2 = try tmp.dir.readFileAlloc(io_inst, "out.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(o2);
        try testing.expectEqualStrings("first-out+more", o2);
    }

    // 3. Same-file refusal via relative alias and symlink MUST NOT truncate existing content!
    {
        const r_rel = run(testing.allocator, io_inst, null, .{
            .stages = &.{&.{ "/bin/sh", "-c", "echo boom" }},
            .stdout = .{ .file = .{ .path = out_path, .append = false } },
            .stderr = .{ .file = .{ .path = rel_path, .append = false } },
            .max_bytes = 64,
        }, &cap);
        try testing.expect(r_rel == .fail);
        try testing.expectEqual(seam.ErrorClass.same_output_file, r_rel.fail.class);

        try tmp.dir.symLink(io_inst, "out.txt", "out-link.txt", .{});
        const r_sym = run(testing.allocator, io_inst, null, .{
            .stages = &.{&.{ "/bin/sh", "-c", "echo boom" }},
            .stdout = .{ .file = .{ .path = out_path, .append = false } },
            .stderr = .{ .file = .{ .path = sym_path, .append = false } },
            .max_bytes = 64,
        }, &cap);
        try testing.expect(r_sym == .fail);
        try testing.expectEqual(seam.ErrorClass.same_output_file, r_sym.fail.class);

        const kept = try tmp.dir.readFileAlloc(io_inst, "out.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(kept);
        try testing.expectEqualStrings("first-out+more", kept);
    }

    // 4. stdout = { file = p } with stderr = .merge writes both to the shared fd.
    {
        const r = run(testing.allocator, io_inst, null, .{
            .stages = &.{&.{ "/bin/sh", "-c", "printf 'A'; printf 'B' >&2" }},
            .stdout = .{ .file = .{ .path = out_path, .append = false } },
            .stderr = .merge,
            .max_bytes = 64,
        }, &cap);
        try testing.expect(r == .done);
        const merged = try tmp.dir.readFileAlloc(io_inst, "out.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(merged);
        try testing.expectEqualStrings("AB", merged);
    }

    // 5. Pipeline: stdout redirects last stage; stderr shares one fd across all stages.
    {
        const r = run(testing.allocator, io_inst, null, .{
            .stages = &.{
                &.{ "/bin/sh", "-c", "printf 'hello'; printf 'E1\n' >&2" },
                &.{ "/bin/sh", "-c", "cat; printf ' world'; printf 'E2\n' >&2" },
            },
            .stdout = .{ .file = .{ .path = out_path, .append = false } },
            .stderr = .{ .file = .{ .path = err_path, .append = false } },
            .max_bytes = 64,
        }, &cap);
        try testing.expect(r == .done);
        const po = try tmp.dir.readFileAlloc(io_inst, "out.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(po);
        const pe = try tmp.dir.readFileAlloc(io_inst, "err.txt", testing.allocator, .unlimited);
        defer testing.allocator.free(pe);
        try testing.expectEqualStrings("hello world", po);
        try testing.expect(std.mem.indexOf(u8, pe, "E1\n") != null);
        try testing.expect(std.mem.indexOf(u8, pe, "E2\n") != null);
    }

    // 6. Open failure fails before spawning any child.
    {
        var missing_buf: [256]u8 = undefined;
        const missing_path = try std.fmt.bufPrint(&missing_buf, ".zig-cache/tmp/{s}/no-such-dir/out.txt", .{&tmp.sub_path});
        const r = run(testing.allocator, io_inst, null, .{
            .stages = &.{&.{ "/bin/sh", "-c", "echo never" }},
            .stdout = .{ .file = .{ .path = missing_path, .append = false } },
            .max_bytes = 64,
        }, &cap);
        try testing.expect(r == .fail);
        try testing.expectEqual(seam.ErrorClass.not_found, r.fail.class);
    }
}

/// Start `script` as a background job with its stdout captured, and wait
/// until it has printed `ready`.
fn startReady(job: *Job, script: []const u8) !void {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const fail = start(job, threaded.io(), null, .{
        .stages = &.{&.{ "/bin/sh", "-c", script }},
        .max_bytes = 64,
    }, true);
    try testing.expect(fail == null);
    var tries: usize = 0;
    while (tries < 2000) : (tries += 1) {
        _ = job.poll();
        if (job.cap.out.buf.items.len != 0) return;
        _ = posix.poll(&.{}, 5) catch {};
    }
    return error.TestUnexpectedResult;
}

test "[REQ-50.1] [REQ-50.2] closing the VM ends a running job and everything it started" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var job = Job.init(testing.allocator, &cap);
    defer job.deinit();
    try startReady(&job, "sleep 30 & echo ready; wait");
    const pgid = job.pid();
    try testing.expect(job.running());
    job.terminate();
    try testing.expect(!job.running());
    try testing.expectEqual(Reaped{ .signaled = @intFromEnum(posix.SIG.TERM) }, job.ended[0].?);
    try testing.expect(groupGone(pgid));
}

test "[REQ-50.3] closing the VM kills a job that ignores SIGTERM" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var job = Job.init(testing.allocator, &cap);
    defer job.deinit();
    try startReady(&job, "trap '' TERM; echo ready; while :; do sleep 0.05; done");
    const pgid = job.pid();
    job.terminate();
    try testing.expect(!job.running());
    try testing.expectEqual(Reaped{ .signaled = @intFromEnum(posix.SIG.KILL) }, job.ended[0].?);
    try testing.expect(groupGone(pgid));
}

test "doc 95 review M1: watch_stop observes SIGSTOP promptly even when timeout is set" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded = mio.signalSafeThreaded(testing.allocator);
    defer threaded.deinit();
    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var job = Job.init(testing.allocator, &cap);
    defer job.deinit();

    const fail = start(&job, threaded.io(), null, .{
        .stages = &.{&.{ "/bin/sh", "-c", "kill -STOP $$" }},
        .stdin = .empty,
        .stdout = .discard,
        .stderr = .discard,
        .max_bytes = 64,
        .timeout_ns = 10 * std.time.ns_per_s,
    }, false);
    try testing.expect(fail == null);
    const pgid = job.pid();
    var waiter = try proc_wait.Waiter.init(false);
    defer waiter.deinit();
    job.waitOn(&waiter, true);
    const r = job.result();
    try testing.expect(r == .done);
    try testing.expect(!r.done.timed_out);
    try testing.expect(r.done.stages[0].status == .signaled);
    try testing.expectEqualStrings("SIGSTOP", r.done.stages[0].status.signaled);
    try testing.expect(groupGone(pgid));
}

test "proc_host: spawn (own_input = true) copies mutable stdin bytes at call time (doc 94 §2.4)" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var threaded = Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var cap: Capture = .{};
    defer cap.deinit(testing.allocator);
    var job = Job.init(testing.allocator, &cap);
    defer job.deinit();

    var input = [_]u8{ 'A', 'B', 'C', 'D' };
    const fail = start(&job, threaded.io(), null, .{
        .stages = &.{&.{ "/bin/sh", "-c", "sleep 0.05; cat" }},
        .stdin = .{ .bytes = &input },
        .stdout = .capture,
        .stderr = .discard,
        .max_bytes = 64,
    }, true);
    try testing.expect(fail == null);

    // Mutate caller buffer immediately after spawn: child must still see "ABCD".
    input[0] = 'X';
    input[1] = 'Y';

    job.wait();
    try testing.expectEqualStrings("ABCD", cap.out.finish());
}

test "proc_host: vm proc.spawn copies mutable guest bytes stdin at call time (doc 94 §2.4)" {
    if (!supported or builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const interp = @import("interp.zig");
    const parser = @import("parser.zig");
    const compiler = @import("compiler.zig");
    const diag = @import("diag.zig");
    const host_system = @import("host_system.zig");
    const aio_host = @import("aio_host.zig");

    var real_sys = host_system.RealSystem.init(gpa, mio.hostIo(), null);
    defer real_sys.deinit();
    var host = aio_host.AioHost.init(gpa, mio.hostIo());
    defer host.deinit();
    host.env_sys = &real_sys;

    var out_buf: [256]u8 = undefined;
    var sink = mio.Writer.fixed(&out_buf);
    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();
    vm.out = &sink;
    vm.system = real_sys.system();
    try vm.enableSystem(.{ .proc = true });
    try vm.enableAio(host.host());

    const source =
        \\local b = bytes.from_table({ 65, 66, 67, 68 })
        \\local j = proc.spawn({ "/bin/sh", "-c", "sleep 0.05; cat", stdin = b, stdout = "capture", stderr = "null" })
        \\b:fill(88) -- mutate guest bytes immediately after spawn
        \\local r = j:wait()
        \\assert(type(r.stdout) == "bytes")
        \\assert(r.stdout == bytes.from_table({ 65, 66, 67, 68 }))
        \\print(r.stdout:decode())
    ;

    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("ABCD\n", sink.buffered());
}
