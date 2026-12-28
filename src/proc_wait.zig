//! OS-native event waiter for processes and pipes (doc 95 §5, Rule Z-2).
//!
//! All platform wait primitives live in this one file:
//!   - Linux:   `epoll` + `std.os.linux.pidfd_open` (no pre-5.3 fallback:
//!              Zig 0.17's minimum Linux kernel is 5.10) + `eventfd` wakeup.
//!   - macOS / BSD: `kqueue` + `EVFILT.PROC`/`NOTE.EXIT` + self-pipe wakeup.
//!   - Windows: I/O Completion Port + `RegisterWaitForSingleObject` on process
//!              handles + Job Objects (cross-compiled from Linux; not yet run
//!              on a Windows runner).
//!
//! Signals belong to the CLI, not the library (doc 95 §9): `watch_sigint`
//! defaults to `false`, and when `false` this module never calls `sigaction`
//! or installs any signal handler. `SIGCHLD` is never touched on any target,
//! and process waits only ever observe specific child PIDs/handles (never -1).

const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;

pub const is_linux = builtin.os.tag == .linux;
pub const is_bsd = switch (builtin.os.tag) {
    .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
pub const is_windows = builtin.os.tag == .windows;
pub const is_supported = is_linux or is_bsd or is_windows;

pub const Token = u64;

pub const Fd = if (is_windows) std.os.windows.HANDLE else if (is_supported) posix.fd_t else i32;
pub const Pid = if (is_windows) std.os.windows.HANDLE else if (is_supported) posix.pid_t else i32;

pub const Interest = packed struct(u8) {
    read: bool = false,
    write: bool = false,
    _pad: u6 = 0,
};

pub const Event = struct {
    token: Token = 0,
    readable: bool = false,
    writable: bool = false,
    hup: bool = false,
    err: bool = false,
    exited: bool = false,
    wakeup: bool = false,
    sigint: bool = false,
};

pub const Error = error{
    TooManyOpenFiles,
    OutOfMemory,
    Unexpected,
};

const wake_token: Token = std.math.maxInt(Token);
const proc_token_bit: Token = @as(Token, 1) << 63;

/// Handle returned by `Waiter.addProcess`, released by `Waiter.removeProcess`.
pub const ProcessWatch = if (is_linux) struct {
    pidfd: ?posix.fd_t = null,
    already_exited: bool = false,
} else if (is_bsd) struct {
    pid: posix.pid_t = 0,
    active: bool = false,
    already_exited: bool = false,
} else if (is_windows) struct {
    proc_handle: ?std.os.windows.HANDLE = null,
    wait_handle: ?std.os.windows.HANDLE = null,
    ctx: ?*WindowsProcCtx = null,
    already_exited: bool = false,
} else struct {
    already_exited: bool = false,
};

/// Open any OS descriptor needed to watch `pid` before handing it to a `Waiter`
/// (Linux: `pidfd_open(pid, 0)`, surfacing `EMFILE`/`ENFILE` at spawn time so
/// the caller can fail cleanly with `.too_many_open_files` and zero zombies).
pub fn openProcessWatch(pid: Pid) Error!ProcessWatch {
    if (comptime is_linux) {
        const linux = std.os.linux;
        const rc = linux.pidfd_open(pid, 0);
        return switch (posix.errno(rc)) {
            .SUCCESS => .{ .pidfd = @intCast(rc) },
            .SRCH => .{ .already_exited = true },
            .MFILE, .NFILE => error.TooManyOpenFiles,
            .NOMEM => error.OutOfMemory,
            else => error.Unexpected,
        };
    } else if (comptime is_bsd) {
        return .{ .pid = pid, .active = false, .already_exited = false };
    } else if (comptime is_windows) {
        return .{ .proc_handle = pid };
    } else {
        return .{ .already_exited = true };
    }
}

/// Release a `ProcessWatch` that was opened by `openProcessWatch` and never
/// registered on a `Waiter` (or after deregistration).
pub fn closeProcessWatch(pw: *ProcessWatch) void {
    if (comptime is_linux) {
        if (pw.pidfd) |pfd| {
            _ = posix.system.close(pfd);
            pw.pidfd = null;
        }
    } else if (comptime is_bsd) {
        pw.active = false;
    } else if (comptime is_windows) {
        pw.proc_handle = null;
    }
}

// ---------------------------------------------------------------------------
// CLI-only SIGINT hub (POSIX): never touched unless `watch_sigint == true`.
// ---------------------------------------------------------------------------

pub const SigIntHub = if (is_linux or is_bsd) struct {
    const max_slots = 8;
    pub const InterruptFn = *const fn (?*anyopaque) void;
    /// Wake fds (Linux: eventfd; BSD: write end of self-pipe) of active CLI
    /// waiters, or -1 when a slot is empty. Touched by the async-signal-safe
    /// SIGINT handler.
    var slots: [max_slots]std.atomic.Value(i32) = initSlots();
    /// Optional async-signal-safe interrupt callback (used by the interactive
    /// terminal REPL so `repl.zig` and `proc_wait` share one reference-counted
    /// `SIGINT` disposition instead of overwriting each other).
    var interrupt_cb: std.atomic.Value(?InterruptFn) = .init(null);
    var interrupt_ctx: std.atomic.Value(?*anyopaque) = .init(null);
    var seq: std.atomic.Value(u64) = .init(0);
    var users: std.atomic.Value(u32) = .init(0);
    var old_act: posix.Sigaction = undefined;
    var lock: std.atomic.Value(bool) = .init(false);

    fn initSlots() [max_slots]std.atomic.Value(i32) {
        var arr: [max_slots]std.atomic.Value(i32) = undefined;
        for (&arr) |*s| s.* = .init(-1);
        return arr;
    }

    fn spinLock() void {
        while (lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn spinUnlock() void {
        lock.store(false, .release);
    }

    fn handler(_: posix.SIG) callconv(.c) void {
        _ = seq.fetchAdd(1, .acq_rel);
        if (interrupt_cb.load(.acquire)) |cb| {
            cb(interrupt_ctx.load(.acquire));
        }
        for (&slots) |*slot| {
            const fd = slot.load(.acquire);
            if (fd < 0) continue;
            if (comptime is_linux) {
                const one: u64 = 1;
                _ = posix.system.write(fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
            } else {
                const b: [1]u8 = .{'I'};
                _ = posix.system.write(fd, &b, 1);
            }
        }
    }

    /// Install an async-signal-safe `SIGINT` callback (e.g. REPL VM interrupt)
    /// participating in the same refcount as `Waiter`'s `watch_sigint`.
    pub fn acquireInterrupt(cb: InterruptFn, ctx: ?*anyopaque) void {
        spinLock();
        defer spinUnlock();
        interrupt_ctx.store(ctx, .release);
        interrupt_cb.store(cb, .release);
        if (users.fetchAdd(1, .acq_rel) == 0) {
            const act: posix.Sigaction = .{
                .handler = .{ .handler = handler },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.INT, &act, &old_act);
        }
    }

    pub fn releaseInterrupt() void {
        spinLock();
        defer spinUnlock();
        interrupt_cb.store(null, .release);
        if (users.fetchSub(1, .acq_rel) == 1) {
            posix.sigaction(.INT, &old_act, null);
        }
        interrupt_ctx.store(null, .release);
    }

    /// Register `wake_fd` for CLI SIGINT wakeups. Returns the slot index (or
    /// null if all slots are full) and the current sequence number.
    fn acquire(wake_fd: posix.fd_t) struct { slot: ?usize, seq: u64 } {
        spinLock();
        defer spinUnlock();
        const prev = users.fetchAdd(1, .acq_rel);
        if (prev == 0) {
            const act: posix.Sigaction = .{
                .handler = .{ .handler = handler },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.INT, &act, &old_act);
        }
        var chosen: ?usize = null;
        for (&slots, 0..) |*slot, i| {
            if (slot.load(.monotonic) < 0) {
                slot.store(wake_fd, .release);
                chosen = i;
                break;
            }
        }
        return .{ .slot = chosen, .seq = seq.load(.acquire) };
    }

    fn release(slot_idx: ?usize) void {
        spinLock();
        defer spinUnlock();
        if (slot_idx) |i| slots[i].store(-1, .release);
        if (users.fetchSub(1, .acq_rel) == 1) {
            posix.sigaction(.INT, &old_act, null);
        }
    }

    fn currentSeq() u64 {
        return seq.load(.acquire);
    }
} else struct {
    pub const InterruptFn = *const fn (?*anyopaque) void;
    pub fn acquireInterrupt(_: InterruptFn, _: ?*anyopaque) void {}
    pub fn releaseInterrupt() void {}
};

// ---------------------------------------------------------------------------
// Windows kernel32 externs and Job Object wrapper (Rule Z-2)
// ---------------------------------------------------------------------------

const win_ext = if (is_windows) struct {
    const w = std.os.windows;
    const HANDLE = w.HANDLE;
    const DWORD = w.DWORD;
    const BOOL = w.BOOL;
    const ULONG_PTR = w.ULONG_PTR;
    const PVOID = ?*anyopaque;
    const INVALID_HANDLE: HANDLE = @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))));
    const WAIT_TIMEOUT: DWORD = 258;
    const INFINITE: DWORD = 0xFFFFFFFF;
    const WT_EXECUTEONLYONCE: DWORD = 0x00000008;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x00002000;
    const JobObjectExtendedLimitInformation: c_int = 9;

    const WaitCallback = *const fn (param: PVOID, timer_or_wait_fired: w.BOOLEAN) callconv(.winapi) void;

    const IO_COUNTERS = extern struct {
        ReadOperationCount: u64 = 0,
        WriteOperationCount: u64 = 0,
        OtherOperationCount: u64 = 0,
        ReadTransferCount: u64 = 0,
        WriteTransferCount: u64 = 0,
        OtherTransferCount: u64 = 0,
    };

    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: DWORD = 0,
        MinimumWorkingSetSize: usize = 0,
        MaximumWorkingSetSize: usize = 0,
        ActiveProcessLimit: DWORD = 0,
        Affinity: ULONG_PTR = 0,
        PriorityClass: DWORD = 0,
        SchedulingClass: DWORD = 0,
    };

    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
        IoInfo: IO_COUNTERS = .{},
        ProcessMemoryLimit: usize = 0,
        JobMemoryLimit: usize = 0,
        PeakProcessMemoryUsed: usize = 0,
        PeakJobMemoryUsed: usize = 0,
    };

    extern "kernel32" fn CreateIoCompletionPort(
        file_handle: HANDLE,
        existing_port: ?HANDLE,
        completion_key: ULONG_PTR,
        concurrent_threads: DWORD,
    ) callconv(.winapi) ?HANDLE;

    const OVERLAPPED = opaque {};

    extern "kernel32" fn GetQueuedCompletionStatus(
        port: HANDLE,
        bytes_transferred: *DWORD,
        completion_key: *ULONG_PTR,
        overlapped: *?*OVERLAPPED,
        milliseconds: DWORD,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn PostQueuedCompletionStatus(
        port: HANDLE,
        bytes_transferred: DWORD,
        completion_key: ULONG_PTR,
        overlapped: ?*OVERLAPPED,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn RegisterWaitForSingleObject(
        new_wait_object: *?HANDLE,
        object: HANDLE,
        callback: WaitCallback,
        context: PVOID,
        milliseconds: DWORD,
        flags: DWORD,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn UnregisterWaitEx(
        wait_handle: HANDLE,
        completion_event: ?HANDLE,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn CreateJobObjectW(
        attrs: PVOID,
        name: ?[*:0]const u16,
    ) callconv(.winapi) ?HANDLE;

    extern "kernel32" fn SetInformationJobObject(
        job: HANDLE,
        info_class: c_int,
        info: PVOID,
        info_len: DWORD,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn AssignProcessToJobObject(
        job: HANDLE,
        process: HANDLE,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn TerminateJobObject(
        job: HANDLE,
        exit_code: u32,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn CloseHandle(h: HANDLE) callconv(.winapi) BOOL;
} else struct {};

const WindowsProcCtx = if (is_windows) struct {
    iocp: std.os.windows.HANDLE,
    token: Token,
    gpa: std.mem.Allocator,
} else struct {};

/// Per-job Windows Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`), mirroring
/// POSIX process groups (`pgid`). Cross-compiled on Linux; not run on Windows.
pub const WindowsJob = if (is_windows) struct {
    handle: std.os.windows.HANDLE,

    pub fn init() Error!WindowsJob {
        const h = win_ext.CreateJobObjectW(null, null) orelse return error.Unexpected;
        var info: win_ext.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
        info.BasicLimitInformation.LimitFlags = win_ext.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (win_ext.SetInformationJobObject(
            h,
            win_ext.JobObjectExtendedLimitInformation,
            &info,
            @sizeOf(win_ext.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
        ) == .FALSE) {
            _ = win_ext.CloseHandle(h);
            return error.Unexpected;
        }
        return .{ .handle = h };
    }

    pub fn assign(self: *const WindowsJob, proc_handle: std.os.windows.HANDLE) Error!void {
        if (win_ext.AssignProcessToJobObject(self.handle, proc_handle) == .FALSE) {
            return error.Unexpected;
        }
    }

    pub fn terminate(self: *const WindowsJob, exit_code: u32) void {
        _ = win_ext.TerminateJobObject(self.handle, exit_code);
    }

    pub fn deinit(self: *WindowsJob) void {
        _ = win_ext.CloseHandle(self.handle);
    }
} else struct {};

// ---------------------------------------------------------------------------
// Waiter implementation
// ---------------------------------------------------------------------------

pub const Waiter = if (is_linux) struct {
    epfd: posix.fd_t,
    wake_fd: posix.fd_t,
    wake_pending: std.atomic.Value(bool) = .init(false),
    watch_sigint: bool = false,
    sigint_slot: ?usize = null,
    seen_sigint: u64 = 0,

    pub fn init(watch_sigint: bool) Error!Waiter {
        const linux = std.os.linux;
        const ep_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        const epfd: posix.fd_t = switch (posix.errno(ep_rc)) {
            .SUCCESS => @intCast(ep_rc),
            .MFILE, .NFILE => return error.TooManyOpenFiles,
            .NOMEM => return error.OutOfMemory,
            else => return error.Unexpected,
        };
        errdefer _ = posix.system.close(epfd);

        const efd_rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        const wake_fd: posix.fd_t = switch (posix.errno(efd_rc)) {
            .SUCCESS => @intCast(efd_rc),
            .MFILE, .NFILE => return error.TooManyOpenFiles,
            .NOMEM => return error.OutOfMemory,
            else => return error.Unexpected,
        };
        errdefer _ = posix.system.close(wake_fd);

        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN,
            .data = .{ .u64 = wake_token },
        };
        switch (posix.errno(linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, wake_fd, &ev))) {
            .SUCCESS => {},
            .NOMEM => return error.OutOfMemory,
            else => return error.Unexpected,
        }

        var w: Waiter = .{
            .epfd = epfd,
            .wake_fd = wake_fd,
            .watch_sigint = watch_sigint,
        };
        if (watch_sigint) {
            const acq = SigIntHub.acquire(wake_fd);
            w.sigint_slot = acq.slot;
            w.seen_sigint = acq.seq;
        }
        return w;
    }

    pub fn setWatchSigInt(self: *Waiter, enable: bool) void {
        if (enable == self.watch_sigint) return;
        if (enable) {
            const acq = SigIntHub.acquire(self.wake_fd);
            self.sigint_slot = acq.slot;
            self.seen_sigint = acq.seq;
            self.watch_sigint = true;
        } else {
            SigIntHub.release(self.sigint_slot);
            self.sigint_slot = null;
            self.watch_sigint = false;
        }
    }

    pub fn deinit(self: *Waiter) void {
        self.setWatchSigInt(false);
        _ = posix.system.close(self.wake_fd);
        _ = posix.system.close(self.epfd);
    }

    pub fn addFd(self: *Waiter, fd: Fd, token: Token, interest: Interest) Error!void {
        const linux = std.os.linux;
        var ev: linux.epoll_event = .{
            .events = epollMask(interest),
            .data = .{ .u64 = token },
        };
        switch (posix.errno(linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, fd, &ev))) {
            .SUCCESS => {},
            .NOMEM, .NOSPC => return error.OutOfMemory,
            else => return error.Unexpected,
        }
    }

    pub fn modFd(self: *Waiter, fd: Fd, token: Token, interest: Interest) Error!void {
        const linux = std.os.linux;
        var ev: linux.epoll_event = .{
            .events = epollMask(interest),
            .data = .{ .u64 = token },
        };
        switch (posix.errno(linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_MOD, fd, &ev))) {
            .SUCCESS => {},
            .NOMEM => return error.OutOfMemory,
            else => return error.Unexpected,
        }
    }

    pub fn removeFd(self: *Waiter, fd: Fd) void {
        const linux = std.os.linux;
        _ = linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, fd, null);
    }

    /// Register an already-opened `ProcessWatch` on this `Waiter`'s epoll fd.
    pub fn registerProcessWatch(self: *Waiter, pw: *ProcessWatch, token: Token) Error!void {
        if (pw.already_exited) return;
        const pfd = pw.pidfd orelse return;
        const linux = std.os.linux;
        var ev: linux.epoll_event = .{
            .events = linux.EPOLL.IN,
            .data = .{ .u64 = token | proc_token_bit },
        };
        switch (posix.errno(linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, pfd, &ev))) {
            .SUCCESS => {},
            .NOMEM, .NOSPC => return error.OutOfMemory,
            else => return error.Unexpected,
        }
    }

    /// Watch `pid` for exit via `pidfd_open(pid, 0)`. Zig 0.17 requires
    /// Linux >= 5.10, so `pidfd_open` (Linux 5.3+) is always available.
    pub fn addProcess(self: *Waiter, pid: Pid, token: Token) Error!ProcessWatch {
        var pw = try openProcessWatch(pid);
        errdefer closeProcessWatch(&pw);
        try self.registerProcessWatch(&pw, token);
        return pw;
    }

    pub fn removeProcess(self: *Waiter, pw: *ProcessWatch) void {
        if (pw.pidfd) |pfd| {
            self.removeFd(pfd);
            _ = posix.system.close(pfd);
            pw.pidfd = null;
        }
    }

    /// Wake a blocked `wait()` from any thread.
    pub fn wake(self: *Waiter) void {
        self.wake_pending.store(true, .release);
        const one: u64 = 1;
        _ = posix.system.write(self.wake_fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
    }

    pub fn wait(self: *Waiter, out: []Event, timeout_ns: ?u64) Error!usize {
        if (out.len == 0) return 0;
        // Fast check for a SIGINT that arrived before entering epoll_wait.
        if (self.watch_sigint) {
            const cur = SigIntHub.currentSeq();
            if (cur != self.seen_sigint) {
                self.seen_sigint = cur;
                self.drainWakeFd();
                out[0] = .{ .sigint = true };
                return 1;
            }
        }
        const linux = std.os.linux;
        var raw_buf: [64]linux.epoll_event = undefined;
        const max_ev: usize = @min(out.len, raw_buf.len);
        const timeout_ms: i32 = timeoutNsToMs(timeout_ns);
        while (true) {
            const rc = linux.epoll_wait(self.epfd, &raw_buf, @intCast(max_ev), timeout_ms);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    const count: usize = @intCast(rc);
                    var n: usize = 0;
                    for (raw_buf[0..count]) |ev| {
                        if (ev.data.u64 == wake_token) {
                            self.drainWakeFd();
                            const got_sigint = self.watch_sigint and blk: {
                                const cur = SigIntHub.currentSeq();
                                if (cur != self.seen_sigint) {
                                    self.seen_sigint = cur;
                                    break :blk true;
                                }
                                break :blk false;
                            };
                            const got_wake = self.wake_pending.swap(false, .acq_rel);
                            if (got_sigint or got_wake) {
                                out[n] = .{
                                    .wakeup = got_wake,
                                    .sigint = got_sigint,
                                };
                                n += 1;
                            }
                            continue;
                        }
                        if (ev.data.u64 & proc_token_bit != 0) {
                            out[n] = .{
                                .token = ev.data.u64 & ~proc_token_bit,
                                .exited = true,
                            };
                            n += 1;
                            continue;
                        }
                        out[n] = .{
                            .token = ev.data.u64,
                            .readable = (ev.events & linux.EPOLL.IN) != 0,
                            .writable = (ev.events & linux.EPOLL.OUT) != 0,
                            .hup = (ev.events & (linux.EPOLL.HUP | linux.EPOLL.RDHUP)) != 0,
                            .err = (ev.events & linux.EPOLL.ERR) != 0,
                        };
                        n += 1;
                    }
                    return n;
                },
                .INTR => {
                    if (self.watch_sigint) {
                        const cur = SigIntHub.currentSeq();
                        if (cur != self.seen_sigint) {
                            self.seen_sigint = cur;
                            self.drainWakeFd();
                            out[0] = .{ .sigint = true };
                            return 1;
                        }
                    }
                    continue;
                },
                else => return error.Unexpected,
            }
        }
    }

    fn drainWakeFd(self: *Waiter) void {
        var val: u64 = 0;
        _ = posix.system.read(self.wake_fd, std.mem.asBytes(&val).ptr, @sizeOf(u64));
    }

    fn epollMask(interest: Interest) u32 {
        const linux = std.os.linux;
        var m: u32 = 0;
        if (interest.read) m |= linux.EPOLL.IN;
        if (interest.write) m |= linux.EPOLL.OUT;
        return m;
    }
} else if (is_bsd) struct {
    kq: posix.fd_t,
    wake_r: posix.fd_t,
    wake_w: posix.fd_t,
    wake_pending: std.atomic.Value(bool) = .init(false),
    watch_sigint: bool = false,
    sigint_slot: ?usize = null,
    seen_sigint: u64 = 0,

    pub fn init(watch_sigint: bool) Error!Waiter {
        const kq_rc = std.c.kqueue();
        if (kq_rc < 0) return switch (posix.errno(kq_rc)) {
            .MFILE, .NFILE => error.TooManyOpenFiles,
            .NOMEM => error.OutOfMemory,
            else => error.Unexpected,
        };
        const kq: posix.fd_t = @intCast(kq_rc);
        errdefer _ = posix.system.close(kq);
        _ = posix.system.fcntl(kq, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));

        const pipe_fds = std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true }) catch |e| return switch (e) {
            error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.TooManyOpenFiles,
            else => error.Unexpected,
        };
        errdefer {
            _ = posix.system.close(pipe_fds[0]);
            _ = posix.system.close(pipe_fds[1]);
        }

        const change = [1]std.c.Kevent{.{
            .ident = @intCast(pipe_fds[0]),
            .filter = std.c.EVFILT.READ,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE,
            .fflags = 0,
            .data = 0,
            .udata = @intCast(wake_token),
        }};
        if (std.c.kevent(kq, &change, 1, &.{}, 0, null) < 0) return error.Unexpected;

        var w: Waiter = .{
            .kq = kq,
            .wake_r = pipe_fds[0],
            .wake_w = pipe_fds[1],
            .watch_sigint = watch_sigint,
        };
        if (watch_sigint) {
            const acq = SigIntHub.acquire(pipe_fds[1]);
            w.sigint_slot = acq.slot;
            w.seen_sigint = acq.seq;
        }
        return w;
    }

    pub fn setWatchSigInt(self: *Waiter, enable: bool) void {
        if (enable == self.watch_sigint) return;
        if (enable) {
            const acq = SigIntHub.acquire(self.wake_w);
            self.sigint_slot = acq.slot;
            self.seen_sigint = acq.seq;
            self.watch_sigint = true;
        } else {
            SigIntHub.release(self.sigint_slot);
            self.sigint_slot = null;
            self.watch_sigint = false;
        }
    }

    pub fn deinit(self: *Waiter) void {
        self.setWatchSigInt(false);
        _ = posix.system.close(self.wake_r);
        _ = posix.system.close(self.wake_w);
        _ = posix.system.close(self.kq);
    }

    pub fn addFd(self: *Waiter, fd: Fd, token: Token, interest: Interest) Error!void {
        var changes: [2]std.c.Kevent = undefined;
        var n: usize = 0;
        if (interest.read) {
            changes[n] = .{
                .ident = @intCast(fd),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.ADD | std.c.EV.ENABLE,
                .fflags = 0,
                .data = 0,
                .udata = @intCast(token),
            };
            n += 1;
        }
        if (interest.write) {
            changes[n] = .{
                .ident = @intCast(fd),
                .filter = std.c.EVFILT.WRITE,
                .flags = std.c.EV.ADD | std.c.EV.ENABLE,
                .fflags = 0,
                .data = 0,
                .udata = @intCast(token),
            };
            n += 1;
        }
        if (n == 0) return;
        if (std.c.kevent(self.kq, &changes, @intCast(n), &.{}, 0, null) < 0) {
            return switch (posix.errno(-1)) {
                .NOMEM => error.OutOfMemory,
                else => error.Unexpected,
            };
        }
    }

    pub fn modFd(self: *Waiter, fd: Fd, token: Token, interest: Interest) Error!void {
        self.removeFd(fd);
        try self.addFd(fd, token, interest);
    }

    pub fn removeFd(self: *Waiter, fd: Fd) void {
        const del = [2]std.c.Kevent{
            .{
                .ident = @intCast(fd),
                .filter = std.c.EVFILT.READ,
                .flags = std.c.EV.DELETE,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            },
            .{
                .ident = @intCast(fd),
                .filter = std.c.EVFILT.WRITE,
                .flags = std.c.EV.DELETE,
                .fflags = 0,
                .data = 0,
                .udata = 0,
            },
        };
        // Pass a 2-slot eventlist so an ENOENT receipt on EVFILT.READ does not
        // short-circuit deleting EVFILT.WRITE.
        var receipts: [2]std.c.Kevent = undefined;
        _ = std.c.kevent(self.kq, &del, 2, &receipts, 2, null);
    }

    pub fn registerProcessWatch(self: *Waiter, pw: *ProcessWatch, token: Token) Error!void {
        if (pw.already_exited) return;
        const change = [1]std.c.Kevent{.{
            .ident = @intCast(pw.pid),
            .filter = std.c.EVFILT.PROC,
            .flags = std.c.EV.ADD | std.c.EV.ENABLE | std.c.EV.ONESHOT | std.c.EV.RECEIPT,
            .fflags = std.c.NOTE.EXIT,
            .data = 0,
            .udata = @intCast(token | proc_token_bit),
        }};
        var receipt: [1]std.c.Kevent = undefined;
        const rc = std.c.kevent(self.kq, &change, 1, &receipt, 1, null);
        if (rc < 0) return error.Unexpected;
        if (rc == 1 and (receipt[0].flags & std.c.EV.ERROR) != 0 and receipt[0].data != 0) {
            const e: posix.E = @enumFromInt(@as(u16, @intCast(receipt[0].data)));
            if (e == .SRCH) {
                pw.already_exited = true;
                return;
            }
            if (e == .NOMEM) return error.OutOfMemory;
            return error.Unexpected;
        }
        pw.active = true;
    }

    pub fn addProcess(self: *Waiter, pid: Pid, token: Token) Error!ProcessWatch {
        var pw = try openProcessWatch(pid);
        try self.registerProcessWatch(&pw, token);
        return pw;
    }

    pub fn removeProcess(self: *Waiter, pw: *ProcessWatch) void {
        if (!pw.active) return;
        const del = [1]std.c.Kevent{.{
            .ident = @intCast(pw.pid),
            .filter = std.c.EVFILT.PROC,
            .flags = std.c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        }};
        _ = std.c.kevent(self.kq, &del, 1, &.{}, 0, null);
        pw.active = false;
    }

    pub fn wake(self: *Waiter) void {
        self.wake_pending.store(true, .release);
        const b: [1]u8 = .{'W'};
        _ = posix.system.write(self.wake_w, &b, 1);
    }

    pub fn wait(self: *Waiter, out: []Event, timeout_ns: ?u64) Error!usize {
        if (out.len == 0) return 0;
        if (self.watch_sigint) {
            const cur = SigIntHub.currentSeq();
            if (cur != self.seen_sigint) {
                self.seen_sigint = cur;
                self.drainWakePipe();
                out[0] = .{ .sigint = true };
                return 1;
            }
        }
        var raw_buf: [64]std.c.Kevent = undefined;
        const max_ev: usize = @min(out.len, raw_buf.len);
        var ts: posix.timespec = undefined;
        const ts_ptr: ?*const posix.timespec = if (timeout_ns) |ns| blk: {
            ts = .{
                .sec = @intCast(ns / std.time.ns_per_s),
                .nsec = @intCast(ns % std.time.ns_per_s),
            };
            break :blk &ts;
        } else null;

        while (true) {
            const rc = std.c.kevent(self.kq, &.{}, 0, &raw_buf, @intCast(max_ev), ts_ptr);
            if (rc < 0) {
                if (posix.errno(rc) == .INTR) {
                    if (self.watch_sigint) {
                        const cur = SigIntHub.currentSeq();
                        if (cur != self.seen_sigint) {
                            self.seen_sigint = cur;
                            self.drainWakePipe();
                            out[0] = .{ .sigint = true };
                            return 1;
                        }
                    }
                    continue;
                }
                return error.Unexpected;
            }
            const count: usize = @intCast(rc);
            var n: usize = 0;
            for (raw_buf[0..count]) |ev| {
                const u: u64 = @intCast(ev.udata);
                if (u == wake_token) {
                    self.drainWakePipe();
                    const got_sigint = self.watch_sigint and blk: {
                        const cur = SigIntHub.currentSeq();
                        if (cur != self.seen_sigint) {
                            self.seen_sigint = cur;
                            break :blk true;
                        }
                        break :blk false;
                    };
                    const got_wake = self.wake_pending.swap(false, .acq_rel);
                    if (got_sigint or got_wake) {
                        out[n] = .{ .wakeup = got_wake, .sigint = got_sigint };
                        n += 1;
                    }
                    continue;
                }
                if (ev.filter == std.c.EVFILT.PROC) {
                    out[n] = .{
                        .token = u & ~proc_token_bit,
                        .exited = true,
                    };
                    n += 1;
                    continue;
                }
                out[n] = .{
                    .token = u,
                    .readable = ev.filter == std.c.EVFILT.READ,
                    .writable = ev.filter == std.c.EVFILT.WRITE,
                    .hup = (ev.flags & std.c.EV.EOF) != 0,
                    .err = (ev.flags & std.c.EV.ERROR) != 0,
                };
                n += 1;
            }
            return n;
        }
    }

    fn drainWakePipe(self: *Waiter) void {
        var buf: [64]u8 = undefined;
        while (true) {
            const rc = posix.system.read(self.wake_r, &buf, buf.len);
            if (rc <= 0) break;
        }
    }
} else if (is_windows) struct {
    iocp: std.os.windows.HANDLE,
    gpa: std.mem.Allocator,
    watch_sigint: bool = false,

    pub fn initWithAllocator(gpa: std.mem.Allocator, watch_sigint: bool) Error!Waiter {
        const iocp = win_ext.CreateIoCompletionPort(win_ext.INVALID_HANDLE, null, 0, 1) orelse return error.Unexpected;
        return .{ .iocp = iocp, .gpa = gpa, .watch_sigint = watch_sigint };
    }

    pub fn init(watch_sigint: bool) Error!Waiter {
        return initWithAllocator(std.heap.page_allocator, watch_sigint);
    }

    pub fn setWatchSigInt(self: *Waiter, enable: bool) void {
        self.watch_sigint = enable;
    }

    pub fn deinit(self: *Waiter) void {
        _ = win_ext.CloseHandle(self.iocp);
    }

    pub fn addFd(self: *Waiter, fd: Fd, token: Token, _: Interest) Error!void {
        if (win_ext.CreateIoCompletionPort(fd, self.iocp, @intCast(token), 0) == null) {
            return error.Unexpected;
        }
    }

    pub fn modFd(_: *Waiter, _: Fd, _: Token, _: Interest) Error!void {}
    pub fn removeFd(_: *Waiter, _: Fd) void {}

    fn procExitCallback(param: win_ext.PVOID, _: std.os.windows.BOOLEAN) callconv(.winapi) void {
        const ctx: *WindowsProcCtx = @ptrCast(@alignCast(param.?));
        _ = win_ext.PostQueuedCompletionStatus(
            ctx.iocp,
            0,
            @intCast(ctx.token | proc_token_bit),
            null,
        );
    }

    pub fn registerProcessWatch(self: *Waiter, pw: *ProcessWatch, token: Token) Error!void {
        if (pw.already_exited) return;
        const pid = pw.proc_handle orelse return;
        const ctx = self.gpa.create(WindowsProcCtx) catch return error.OutOfMemory;
        ctx.* = .{ .iocp = self.iocp, .token = token, .gpa = self.gpa };
        var wh: ?std.os.windows.HANDLE = null;
        if (win_ext.RegisterWaitForSingleObject(
            &wh,
            pid,
            procExitCallback,
            ctx,
            win_ext.INFINITE,
            win_ext.WT_EXECUTEONLYONCE,
        ) == .FALSE) {
            self.gpa.destroy(ctx);
            return error.Unexpected;
        }
        pw.wait_handle = wh;
        pw.ctx = ctx;
    }

    pub fn addProcess(self: *Waiter, pid: Pid, token: Token) Error!ProcessWatch {
        var pw = try openProcessWatch(pid);
        try self.registerProcessWatch(&pw, token);
        return pw;
    }

    pub fn removeProcess(_: *Waiter, pw: *ProcessWatch) void {
        if (pw.wait_handle) |wh| {
            _ = win_ext.UnregisterWaitEx(wh, win_ext.INVALID_HANDLE);
            pw.wait_handle = null;
        }
        if (pw.ctx) |ctx| {
            ctx.gpa.destroy(ctx);
            pw.ctx = null;
        }
    }

    pub fn wake(self: *Waiter) void {
        _ = win_ext.PostQueuedCompletionStatus(self.iocp, 0, @intCast(wake_token), null);
    }

    pub fn wait(self: *Waiter, out: []Event, timeout_ns: ?u64) Error!usize {
        if (out.len == 0) return 0;
        const ms: win_ext.DWORD = if (timeout_ns) |ns| blk: {
            if (ns == 0) break :blk 0;
            const rounded = (ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
            break :blk @intCast(@min(rounded, win_ext.INFINITE - 1));
        } else win_ext.INFINITE;

        var bytes: win_ext.DWORD = 0;
        var key: win_ext.ULONG_PTR = 0;
        var ov: ?*win_ext.OVERLAPPED = null;
        const ok = win_ext.GetQueuedCompletionStatus(self.iocp, &bytes, &key, &ov, ms);
        if (ok == .FALSE and ov == null) return 0;
        const tok: u64 = @intCast(key);
        if (tok == wake_token) {
            out[0] = .{ .wakeup = true };
            return 1;
        }
        if ((tok & proc_token_bit) != 0) {
            out[0] = .{ .token = tok & ~proc_token_bit, .exited = true };
            return 1;
        }
        out[0] = .{ .token = tok, .readable = true, .hup = ok == .FALSE };
        return 1;
    }
} else struct {
    pub fn init(_: bool) Error!Waiter {
        return .{};
    }
    pub fn setWatchSigInt(_: *Waiter, _: bool) void {}
    pub fn deinit(_: *Waiter) void {}
    pub fn addFd(_: *Waiter, _: Fd, _: Token, _: Interest) Error!void {}
    pub fn modFd(_: *Waiter, _: Fd, _: Token, _: Interest) Error!void {}
    pub fn removeFd(_: *Waiter, _: Fd) void {}
    pub fn registerProcessWatch(_: *Waiter, _: *ProcessWatch, _: Token) Error!void {}
    pub fn addProcess(_: *Waiter, _: Pid, _: Token) Error!ProcessWatch {
        return .{ .already_exited = true };
    }
    pub fn removeProcess(_: *Waiter, _: *ProcessWatch) void {}
    pub fn wake(_: *Waiter) void {}
    pub fn wait(_: *Waiter, _: []Event, _: ?u64) Error!usize {
        return 0;
    }
};

fn timeoutNsToMs(timeout_ns: ?u64) i32 {
    const ns = timeout_ns orelse return -1;
    if (ns == 0) return 0;
    const ms = (ns + std.time.ns_per_ms - 1) / std.time.ns_per_ms;
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

/// Whether two open file descriptors refer to the same underlying file
/// (`(dev, ino)` on POSIX). Used to refuse `stdout` and `stderr` redirecting
/// to the same file via symlinks or relative path aliases (doc 95 §3.2).
pub fn sameOpenFile(a: Fd, b: Fd) bool {
    if (comptime is_linux) {
        const linux = std.os.linux;
        var sa = std.mem.zeroes(linux.Statx);
        var sb = std.mem.zeroes(linux.Statx);
        const mask: linux.STATX = .{ .INO = true };
        if (linux.errno(linux.statx(a, "", linux.AT.EMPTY_PATH, mask, &sa)) != .SUCCESS) return false;
        if (linux.errno(linux.statx(b, "", linux.AT.EMPTY_PATH, mask, &sb)) != .SUCCESS) return false;
        return sa.dev_major == sb.dev_major and sa.dev_minor == sb.dev_minor and sa.ino == sb.ino;
    } else if (comptime is_bsd) {
        const fstat_sym = if (posix.lfs64_abi) posix.system.fstat64 else posix.system.fstat;
        var sa = std.mem.zeroes(posix.Stat);
        var sb = std.mem.zeroes(posix.Stat);
        if (posix.errno(fstat_sym(a, &sa)) != .SUCCESS) return false;
        if (posix.errno(fstat_sym(b, &sb)) != .SUCCESS) return false;
        return sa.dev == sb.dev and sa.ino == sb.ino;
    } else {
        return false;
    }
}

/// Truncate an open writable file descriptor to 0 bytes (best-effort; ignores
/// errors on non-regular files such as `/dev/null` or FIFOs).
pub fn truncateFd(fd: Fd) void {
    if (comptime is_linux or is_bsd) {
        const ftruncate_sym = if (posix.lfs64_abi) posix.system.ftruncate64 else posix.system.ftruncate;
        while (true) {
            if (posix.errno(ftruncate_sym(fd, 0)) != .INTR) break;
        }
    }
}

// ---------------------------------------------------------------------------
// Tests (Linux / BSD native)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "proc_wait: pipe readability, EOF, and cross-thread wake" {
    if (comptime !is_linux and !is_bsd) return error.SkipZigTest;
    var w = try Waiter.init(false);
    defer w.deinit();

    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer {
        _ = posix.system.close(fds[0]);
        if (fds[1] >= 0) _ = posix.system.close(fds[1]);
    }
    var write_fd: posix.fd_t = fds[1];
    try w.addFd(fds[0], 42, .{ .read = true });

    var evs: [4]Event = undefined;
    try testing.expectEqual(@as(usize, 0), try w.wait(&evs, 0));

    // Write triggers readable event on token 42.
    const msg = "hi";
    _ = posix.system.write(write_fd, msg.ptr, msg.len);
    const n1 = try w.wait(&evs, 100 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 1), n1);
    try testing.expectEqual(@as(Token, 42), evs[0].token);
    try testing.expect(evs[0].readable);

    var buf: [8]u8 = undefined;
    _ = posix.system.read(fds[0], &buf, buf.len);

    // Cross-thread wakeup unblocks wait immediately.
    const t = try std.Thread.spawn(.{}, struct {
        fn run(waiter: *Waiter) void {
            waiter.wake();
        }
    }.run, .{&w});
    defer t.join();
    const n2 = try w.wait(&evs, 5 * std.time.ns_per_s);
    try testing.expect(n2 >= 1);
    try testing.expect(evs[0].wakeup);

    // Closing write end produces HUP/EOF.
    _ = posix.system.close(write_fd);
    write_fd = -1;
    const n3 = try w.wait(&evs, 100 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 1), n3);
    try testing.expectEqual(@as(Token, 42), evs[0].token);
    try testing.expect(evs[0].hup or evs[0].readable);
    w.removeFd(fds[0]);
}

test "proc_wait: watch_sigint=false never alters SIGINT or SIGCHLD handlers" {
    if (comptime !is_linux and !is_bsd) return error.SkipZigTest;
    var before_int: posix.Sigaction = undefined;
    var before_chld: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before_int);
    posix.sigaction(.CHLD, null, &before_chld);

    var w = try Waiter.init(false);
    var during_int: posix.Sigaction = undefined;
    var during_chld: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &during_int);
    posix.sigaction(.CHLD, null, &during_chld);
    w.deinit();

    try testing.expectEqual(before_int.handler.handler, during_int.handler.handler);
    try testing.expectEqual(before_chld.handler.handler, during_chld.handler.handler);
}

test "proc_wait: addProcess wakes on child exit without sleep polling" {
    if (comptime !is_linux and !is_bsd) return error.SkipZigTest;
    var w = try Waiter.init(false);
    defer w.deinit();

    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    const child = try std.process.spawn(threaded.io(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    var pw = try w.addProcess(pid, 77);
    defer w.removeProcess(&pw);

    if (!pw.already_exited) {
        var evs: [4]Event = undefined;
        const n = try w.wait(&evs, 5 * std.time.ns_per_s);
        try testing.expect(n >= 1);
        try testing.expect(evs[0].exited);
        try testing.expectEqual(@as(Token, 77), evs[0].token);
    }

    var status: if (builtin.link_libc) c_int else i32 = 0;
    const rc = posix.system.wait4(pid, &status, 0, null);
    try testing.expectEqual(pid, @as(posix.pid_t, @intCast(rc)));
}

test "proc_wait: setWatchSigInt restores prior SIGINT handler and coexists with SigIntHub.acquireInterrupt" {
    if (comptime !is_linux and !is_bsd) return error.SkipZigTest;
    var before_int: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &before_int);

    // 1. Toggle watch_sigint on then off with no other users -> restores prior disposition.
    var w = try Waiter.init(false);
    defer w.deinit();
    w.setWatchSigInt(true);
    var armed_int: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &armed_int);
    try testing.expect(armed_int.handler.handler != before_int.handler.handler);

    w.setWatchSigInt(false);
    var disarmed_int: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &disarmed_int);
    try testing.expectEqual(before_int.handler.handler, disarmed_int.handler.handler);

    // 2. Coexistence with acquireInterrupt (REPL): arming/disarming Waiter keeps
    //    the hub handler installed until releaseInterrupt, and a real SIGINT
    //    fires both the interrupt callback and the waiter wake.
    var fired = std.atomic.Value(u32).init(0);
    const cb = struct {
        fn onInt(ctx: ?*anyopaque) void {
            const ptr: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx.?));
            _ = ptr.fetchAdd(1, .acq_rel);
        }
    }.onInt;
    SigIntHub.acquireInterrupt(&cb, &fired);
    defer SigIntHub.releaseInterrupt();

    w.setWatchSigInt(true);
    _ = posix.system.kill(posix.system.getpid(), .INT);
    var evs: [4]Event = undefined;
    const n = try w.wait(&evs, 2 * std.time.ns_per_s);
    try testing.expect(n >= 1);
    try testing.expect(evs[0].sigint);
    try testing.expectEqual(@as(u32, 1), fired.load(.acquire));

    // Disarming the waiter must leave the hub handler active for acquireInterrupt.
    w.setWatchSigInt(false);
    var still_armed: posix.Sigaction = undefined;
    posix.sigaction(.INT, null, &still_armed);
    try testing.expectEqual(armed_int.handler.handler, still_armed.handler.handler);
}

test "proc_wait: compile surface across targets" {
    _ = Waiter.init;
    _ = Waiter.setWatchSigInt;
    _ = Waiter.deinit;
    _ = Waiter.addFd;
    _ = Waiter.modFd;
    _ = Waiter.removeFd;
    _ = openProcessWatch;
    _ = closeProcessWatch;
    _ = Waiter.registerProcessWatch;
    _ = Waiter.addProcess;
    _ = Waiter.removeProcess;
    _ = Waiter.wake;
    _ = Waiter.wait;
    _ = sameOpenFile;
    _ = truncateFd;
    if (comptime is_windows) {
        _ = WindowsJob.init;
        _ = WindowsJob.assign;
        _ = WindowsJob.terminate;
        _ = WindowsJob.deinit;
    }
}
