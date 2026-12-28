//! The stdio host of the debug adapter (doc 86 §8.1): the thread and I/O
//! side of the sans-IO `adapter.zig`.
//!
//! Two threads. The **reader** (a concurrent task on the caller's `Io`)
//! reads bytes, frames them and queues the bodies; whenever it queues one it calls `Session.notifyRequests`, so a
//! running program comes to take it at its next prologue. The **adapter** (the
//! caller's thread) runs the VM and serves the queue. Only the adapter thread
//! touches the VM, the session and the output. When the adapter is done the
//! reader is canceled, which interrupts a `read` a client holds open, and
//! joined: nothing of the transport outlives `run`.
//!
//! The protocol owns stdin and stdout, which a debugged program must not
//! reach: `isolate` moves the protocol onto private descriptors first, and
//! points the program's stdout at stderr and its stdin at the empty device,
//! so even a child process the program starts cannot write into, or read
//! from, the protocol.
//!
//! This file is the adapter's `std.Io` surface (Rule Z-2); it is never
//! compiled into the wasm host.

const std = @import("std");
const builtin = @import("builtin");
const adapter_mod = @import("adapter.zig");
const jsonrpc = @import("../lsp/jsonrpc.zig");
const host_stdio = @import("../lsp/host_stdio.zig");
const interp = @import("../interp.zig");
const debug = @import("../debug.zig");
const io_mod = @import("../io.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const posix = std.posix;

pub const Transport = host_stdio.Transport;

/// What the host process adds to a launch: the VM's configuration (system
/// groups, clock, arguments, stdin).
pub const Hooks = struct {
    ctx: *anyopaque,
    resolve_launch: ?*const fn (ctx: *anyopaque, arena: Allocator, cfg: *adapter_mod.LaunchConfig) ?[]const u8 = null,
    configure: *const fn (ctx: *anyopaque, vm: *interp.Vm, cfg: adapter_mod.LaunchConfig) ?[]const u8,
    /// `adapter.Host.renew`: null when the process cannot rebuild the VM.
    renew: ?*const fn (ctx: *anyopaque, vm: *interp.Vm) ?[]const u8 = null,
};

pub const Config = struct {
    /// Largest accepted message body.
    max_body: usize = jsonrpc.FrameReader.default_max_body,
    /// Bytes of message bodies the reader may have queued before it waits for
    /// the adapter.
    max_queue_bytes: usize = 128 * 1024 * 1024,
    /// Diagnostics for the operator (stderr; stdout is the protocol).
    log: *const fn ([]const u8) void = logStderr,
};

fn logStderr(msg: []const u8) void {
    io_mod.eprint("mahina dap: {s}\n", .{msg});
}

// ---- the descriptors -----------------------------------------------------

/// The protocol's own ends, moved off fds 0 and 1.
pub const Channel = struct {
    in: Io.File,
    out: Io.File,
};

/// Move the protocol onto private descriptors (close-on-exec, so children do
/// not inherit them) and give the program fds 0 and 1 of its own: stdin is
/// the empty device and stdout is stderr. Call once, before anything writes.
/// Where descriptors cannot be moved (Windows) the protocol stays on the
/// standard handles, and a program's own stdout is its concern.
pub fn isolate(io: Io) !Channel {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        return .{ .in = Io.File.stdin(), .out = Io.File.stdout() };
    }
    const in_fd = try dupPrivate(posix.STDIN_FILENO);
    errdefer _ = posix.system.close(in_fd);
    const out_fd = try dupPrivate(posix.STDOUT_FILENO);
    errdefer _ = posix.system.close(out_fd);
    // stdout becomes stderr; stdin becomes the empty device.
    try Io.Threaded.dup2(posix.STDERR_FILENO, posix.STDOUT_FILENO);
    const null_dev = try Io.Dir.cwd().openFile(io, "/dev/null", .{});
    defer null_dev.close(io);
    try Io.Threaded.dup2(null_dev.handle, posix.STDIN_FILENO);
    return .{
        .in = .{ .handle = in_fd, .flags = .{ .nonblocking = false } },
        .out = .{ .handle = out_fd, .flags = .{ .nonblocking = false } },
    };
}

fn dupPrivate(fd: posix.fd_t) !posix.fd_t {
    // The lowest free descriptor above the standard three, close-on-exec.
    const rc = posix.system.fcntl(fd, posix.F.DUPFD_CLOEXEC, @as(c_int, 3));
    return switch (posix.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => error.DupFailed,
    };
}

// ---- the queue -----------------------------------------------------------

/// State shared by the two threads. `run` owns it and frees it once the
/// reader has been joined.
const Shared = struct {
    gpa: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    /// Signalled when a message is queued or input closes (adapter waits).
    ready: Io.Condition = .init,
    /// Signalled when the adapter drains the queue or stops (reader waits).
    room: Io.Condition = .init,
    queue: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    queued_bytes: usize = 0,
    input_closed: bool = false,
    stopped: bool = false,
    /// The session to wake when a message arrives (`Host.watch`). Set and
    /// cleared under the lock, which the reader holds while it wakes, so the
    /// reader never touches a session that has been let go.
    session: ?*debug.Session = null,
    cfg: Config,
    channel: Channel,

    /// Free what is still queued. Only once the reader has been joined.
    fn deinit(self: *Shared) void {
        for (self.queue.items[self.head..]) |b| self.gpa.free(b);
        self.queue.deinit(self.gpa);
    }

    fn lock(self: *Shared) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Shared) void {
        self.mutex.unlock(self.io);
    }

    /// Reader side: queue a body (ownership passes), and wake the program.
    /// Waits while the queue is over its byte budget; returns false if the
    /// adapter has stopped.
    fn push(self: *Shared, body: []u8) bool {
        self.lock();
        defer self.unlock();
        while (self.queued_bytes >= self.cfg.max_queue_bytes and !self.stopped) {
            self.room.waitUncancelable(self.io, &self.mutex);
        }
        if (self.stopped) {
            self.gpa.free(body);
            return false;
        }
        self.queue.append(self.gpa, body) catch {
            self.gpa.free(body);
            return true; // dropping one message beats dying
        };
        self.queued_bytes += body.len;
        if (self.session) |s| s.notifyRequests();
        self.ready.signal(self.io);
        return true;
    }

    /// Reader side: the client is gone. A running program is woken as for
    /// a message, so it comes to see the end of input even when it neither
    /// prints nor stops.
    fn closeInput(self: *Shared) void {
        self.lock();
        defer self.unlock();
        self.input_closed = true;
        if (self.session) |s| s.notifyRequests();
        self.ready.signal(self.io);
    }

    fn stop(self: *Shared) void {
        self.lock();
        defer self.unlock();
        self.stopped = true;
        self.room.broadcast(self.io);
    }

    /// Adapter side. Caller holds the lock.
    fn popLocked(self: *Shared) ?[]u8 {
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
            return null;
        }
        const b = self.queue.items[self.head];
        self.head += 1;
        self.queued_bytes -= b.len;
        self.room.signal(self.io);
        return b;
    }
};

fn readerMain(sh: *Shared) void {
    readLoop(sh) catch |e| switch (e) {
        // The adapter is done and stopped the reader.
        error.Canceled => {},
        else => {
            var buf: [96]u8 = undefined;
            sh.cfg.log(std.fmt.bufPrint(&buf, "input stopped: {s}", .{@errorName(e)}) catch "input stopped");
        },
    };
    sh.closeInput();
}

fn readLoop(sh: *Shared) !void {
    var frames = jsonrpc.FrameReader.init(sh.gpa);
    defer frames.deinit();
    frames.max_body = sh.cfg.max_body;
    const chunk = try sh.gpa.alloc(u8, 64 * 1024);
    defer sh.gpa.free(chunk);

    while (true) {
        const n = sh.channel.in.readStreaming(sh.io, &.{chunk}) catch |e| switch (e) {
            error.EndOfStream => return,
            else => return e,
        };
        if (n == 0) return;
        try frames.feed(chunk[0..n]);
        while (true) {
            const maybe = frames.next() catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.HeaderTooLong, error.BadHeader, error.BodyTooLong => {
                    sh.cfg.log(switch (e) {
                        error.HeaderTooLong => "dropped a message: header too long",
                        error.BadHeader => "dropped a message: bad header",
                        else => "dropped a message: body too large",
                    });
                    continue;
                },
            };
            const body = maybe orelse break;
            const owned = try sh.gpa.dupe(u8, body);
            if (!sh.push(owned)) return;
        }
    }
}

// ---- the host ------------------------------------------------------------

const Host = struct {
    sh: *Shared,
    hooks: Hooks,
    /// Frames one outgoing body.
    frame: std.ArrayList(u8) = .empty,
    /// The peer closed its end: nothing more is written.
    broken: bool = false,

    fn adapterHost(self: *Host) adapter_mod.Host {
        return .{
            .ctx = self,
            .recv = recv,
            .send = send,
            .watch = watch,
            .now_ns = nowNs,
            .read_file = readFile,
            .resolve_launch = if (self.hooks.resolve_launch != null) resolveLaunch else null,
            .configure = configure,
            .renew = if (self.hooks.renew != null) renew else null,
            .cwd = cwd,
        };
    }

    fn recv(ctx: *anyopaque, _: Allocator, block: bool) adapter_mod.Recv {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const sh = self.sh;
        sh.lock();
        defer sh.unlock();
        while (true) {
            if (sh.popLocked()) |b| return .{ .body = b };
            if (sh.input_closed) return .eof;
            if (!block) return .empty;
            sh.ready.waitUncancelable(sh.io, &sh.mutex);
        }
    }

    fn send(ctx: *anyopaque, body: []const u8) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        if (self.broken) return;
        const gpa = self.sh.gpa;
        self.frame.clearRetainingCapacity();
        jsonrpc.writeFrame(gpa, &self.frame, body) catch return;
        self.sh.channel.out.writeStreamingAll(self.sh.io, self.frame.items) catch |e| {
            self.broken = true;
            var buf: [96]u8 = undefined;
            self.sh.cfg.log(std.fmt.bufPrint(&buf, "output stopped: {s}", .{@errorName(e)}) catch "output stopped");
        };
    }

    fn watch(ctx: *anyopaque, s: ?*debug.Session) void {
        const self: *Host = @ptrCast(@alignCast(ctx));
        self.sh.lock();
        defer self.sh.unlock();
        self.sh.session = s;
    }

    fn nowNs(_: *anyopaque) u64 {
        return @intCast(io_mod.monotonicNs());
    }

    fn readFile(ctx: *anyopaque, gpa: Allocator, path: []const u8) ?[:0]u8 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        return io_mod.readFileZ(gpa, self.sh.io, path) catch null;
    }

    fn resolveLaunch(ctx: *anyopaque, arena: Allocator, cfg: *adapter_mod.LaunchConfig) ?[]const u8 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        return self.hooks.resolve_launch.?(self.hooks.ctx, arena, cfg);
    }

    fn configure(ctx: *anyopaque, vm: *interp.Vm, cfg: adapter_mod.LaunchConfig) ?[]const u8 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        return self.hooks.configure(self.hooks.ctx, vm, cfg);
    }

    fn cwd(ctx: *anyopaque, gpa: Allocator) ?[]u8 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        const z = std.process.currentPathAlloc(self.sh.io, gpa) catch return null;
        defer gpa.free(z);
        return gpa.dupe(u8, z) catch null;
    }

    fn renew(ctx: *anyopaque, vm: *interp.Vm) ?[]const u8 {
        const self: *Host = @ptrCast(@alignCast(ctx));
        return self.hooks.renew.?(self.hooks.ctx, vm);
    }
};

/// Run the adapter on `channel` until the client disconnects or goes away.
/// Returns the process exit code. `vm` must be idle and outlive the call;
/// `gpa` must be thread-safe (the reader allocates what the adapter frees).
/// `io` must run concurrent tasks (the process's `std.process.Init.io`): the
/// reader is one.
pub fn run(gpa: Allocator, io: Io, vm: *interp.Vm, channel: Channel, hooks: Hooks, cfg: Config) !u8 {
    var shared: Shared = .{ .gpa = gpa, .io = io, .cfg = cfg, .channel = channel };
    const sh = &shared;
    defer sh.deinit();
    var reader = io.concurrent(readerMain, .{sh}) catch return error.ThreadSpawnFailed;
    defer {
        // A reader waiting for room sees the stop; one blocked in `read`
        // (a client that keeps the pipe open) is interrupted. Either way it
        // is joined before `shared` goes.
        sh.stop();
        reader.cancel(io);
    }

    var host: Host = .{ .sh = sh, .hooks = hooks };
    defer host.frame.deinit(gpa);
    var adapter: adapter_mod.Adapter = undefined;
    adapter.init(gpa, vm, host.adapterHost());
    defer adapter.deinit();
    return adapter.serve();
}
