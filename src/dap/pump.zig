//! The byte pump of an embedded debug session (doc 86 §9.4): DAP bytes an
//! embedding host feeds in from any thread, framed and queued, and an
//! attach-mode adapter that serves them on the VM's thread. It does no I/O
//! of its own: the host's `Transport` writes the adapter's replies and
//! waits for more bytes while the program is stopped.
//!
//! **Threads.** `feed` and `close` may run on any thread, the host's `wait`
//! included. They touch only the queue, under `mutex`, and never the VM;
//! the session pointer they wake (`notifyRequests`) is published and
//! withdrawn under the same lock (`watch`), so a feeding thread never wakes
//! a session that has gone. Everything else runs on the VM's thread. No
//! lock is held across `wait` or `write`.
//!
//! **Connections.** `close` ends one: its queued messages and any partly
//! framed bytes go, and `gen` moves on, so no byte of an old client reaches
//! the next one. A session belongs to the connection it was started for;
//! once that has closed, its receive reads end of input.
//!
//! **Sessions.** A client is a session. Its first message is served only by
//! `poll`, while the VM is idle, which makes the adapter and attaches it. A
//! session the client left (disconnect, close, or `wait` reporting it
//! gone) is inert, and is detached once the VM is idle again: at the end
//! of the poll that left it, or at the next poll or outermost-entry exit
//! (`idle`).
//!
//! The allocator must be thread-safe: `feed` allocates the bodies the
//! adapter frees. It is never a `mem.TrackingAllocator`.

const std = @import("std");
const adapter_mod = @import("adapter.zig");
const jsonrpc = @import("../lsp/jsonrpc.zig");
const interp = @import("../interp.zig");
const debug = @import("../debug.zig");
const io_mod = @import("../io.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Adapter = adapter_mod.Adapter;
const Session = debug.Session;
const Vm = interp.Vm;

/// The host's side of the connection, called on the VM's thread only.
pub const Transport = struct {
    ctx: *anyopaque,
    /// Block until bytes were fed or the connection closed. True when the
    /// client is gone.
    wait: *const fn (ctx: *anyopaque) bool,
    /// Bytes for the client: one framed message.
    write: *const fn (ctx: *anyopaque, bytes: []const u8) void,
};

/// Told, on the VM's thread with no lock held, that a pop made room after a
/// `feed` the bound refused: a reader waiting for room tries again. A close
/// does not call it: what a closed connection waits to feed is not wanted.
pub const RoomHook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,
};

pub const FeedError = error{
    /// Taking the bytes would put more than `max_queue_bytes` in the
    /// queue; none were taken.
    QueueFull,
    OutOfMemory,
};

pub const Pump = struct {
    gpa: Allocator,
    vm: *Vm,
    transport: Transport,
    /// Relative chunk names resolve against it (owned).
    source_root: ?[]u8,
    io: Io,
    mutex: Io.Mutex = .init,

    // ---- under `mutex` ---------------------------------------------------
    frames: jsonrpc.FrameReader,
    queue: std.ArrayList([]u8) = .empty,
    head: usize = 0,
    /// Bytes of queued bodies, plus those the frame reader holds.
    queued_bytes: usize = 0,
    /// The connection: `close` moves it on.
    gen: u64 = 0,
    /// The session `feed` and `close` wake (`Host.watch`).
    watched: ?*Session = null,
    /// A `feed` was refused for want of room since the last pop or close.
    starved: bool = false,
    /// Set once, before any thread feeds (`debug_tcp`).
    room: ?RoomHook = null,
    /// How the host records, for a session's history (doc 86 §9.6). Set
    /// once, before the first poll; null keeps no history.
    recorder: ?adapter_mod.Recorder = null,
    /// Bodies `feed` queued, for the allocation budget's test (doc 86 §9.4).
    bodies_queued: u64 = 0,

    // ---- the VM's thread -------------------------------------------------
    adapter: ?*Adapter = null,
    /// The connection the adapter serves.
    bound_gen: u64 = 0,
    /// One outgoing frame's scratch.
    out_frame: std.ArrayList(u8) = .empty,
    max_queue_bytes: usize = default_max_queue_bytes,

    pub const default_max_queue_bytes: usize = 16 * 1024 * 1024;

    pub fn init(gpa: Allocator, vm: *Vm, transport: Transport, source_root: ?[]const u8) Allocator.Error!Pump {
        return .{
            .gpa = gpa,
            .vm = vm,
            .transport = transport,
            .source_root = if (source_root) |r| try gpa.dupe(u8, r) else null,
            .io = io_mod.hostIo(),
            .frames = .init(gpa),
        };
    }

    /// Free the queue. The session must have ended (`detach`).
    pub fn deinit(self: *Pump) void {
        std.debug.assert(self.adapter == null);
        self.dropQueued();
        self.queue.deinit(self.gpa);
        self.frames.deinit();
        self.out_frame.deinit(self.gpa);
        if (self.source_root) |r| self.gpa.free(r);
    }

    fn lock(self: *Pump) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Pump) void {
        self.mutex.unlock(self.io);
    }

    /// Any thread: take bytes of the client's stream, however they are
    /// split. Complete messages are queued and wake a running session.
    /// Never blocks: past the bound, nothing is taken.
    pub fn feed(self: *Pump, bytes: []const u8) FeedError!void {
        self.lock();
        defer self.unlock();
        const held = self.frames.buf.items.len - self.frames.start;
        if (self.queued_bytes + held + bytes.len > self.max_queue_bytes) {
            self.starved = true;
            return error.QueueFull;
        }
        try self.frames.feed(bytes);
        var queued = false;
        while (true) {
            const body = self.frames.next() catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // A malformed frame is dropped; the stream resynchronises.
                error.HeaderTooLong, error.BadHeader, error.BodyTooLong => continue,
            } orelse break;
            const owned = try self.gpa.dupe(u8, body);
            self.queue.append(self.gpa, owned) catch {
                self.gpa.free(owned);
                return error.OutOfMemory;
            };
            self.queued_bytes += owned.len;
            self.bodies_queued += 1;
            queued = true;
        }
        if (queued) if (self.watched) |s| s.notifyRequests();
    }

    /// Any thread: the connection ended. What it left queued is dropped,
    /// and the next `feed` starts a new one.
    pub fn close(self: *Pump) void {
        self.lock();
        defer self.unlock();
        self.closeLocked();
    }

    /// Any thread: whether a frame of `len` bytes could ever be queued.
    pub fn fits(self: *Pump, len: usize) bool {
        self.lock();
        defer self.unlock();
        return len <= self.max_queue_bytes;
    }

    fn takeStarvedLocked(self: *Pump) bool {
        const s = self.starved;
        self.starved = false;
        return s;
    }

    fn roomFreed(self: *Pump) void {
        if (self.room) |h| h.f(h.ctx);
    }

    fn closeLocked(self: *Pump) void {
        self.dropQueued();
        self.frames.deinit();
        self.frames = .init(self.gpa);
        self.gen +%= 1;
        self.starved = false;
        // A running session comes to see its end of input.
        if (self.watched) |s| s.notifyRequests();
    }

    fn dropQueued(self: *Pump) void {
        for (self.queue.items[self.head..]) |b| self.gpa.free(b);
        self.queue.clearRetainingCapacity();
        self.head = 0;
        self.queued_bytes = 0;
    }

    fn popLocked(self: *Pump) ?[]u8 {
        if (self.head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.head = 0;
            return null;
        }
        const b = self.queue.items[self.head];
        self.head += 1;
        self.queued_bytes -= b.len;
        return b;
    }

    /// Any thread: how many bodies `feed` has queued, ever.
    pub fn fedTotal(self: *Pump) u64 {
        self.lock();
        defer self.unlock();
        return self.bodies_queued;
    }

    pub fn hasQueued(self: *Pump) bool {
        self.lock();
        defer self.unlock();
        return self.head < self.queue.items.len;
    }

    /// The VM's thread, VM idle: serve what was fed. A first message starts
    /// a session; a session left inert is detached.
    pub fn poll(self: *Pump) Allocator.Error!void {
        if (self.adapter) |a| if (a.inert()) self.endSession();
        if (self.adapter == null) {
            if (!self.hasQueued()) return;
            try self.startSession();
        }
        const a = self.adapter.?;
        a.pollOnce();
        if (a.inert()) self.endSession();
    }

    /// The VM's thread: the host's outermost call returned, so the VM is
    /// idle. Pending output goes out, a history asked for while the VM ran
    /// starts, and an inert session is detached.
    pub fn idle(self: *Pump) void {
        const a = self.adapter orelse return;
        if (a.inert()) self.endSession() else a.atIdle();
    }

    /// The VM's thread, VM idle: end the session, if there is one. A client
    /// still connected is sent `terminated`.
    pub fn detach(self: *Pump) void {
        if (self.adapter != null) self.endSession();
    }

    /// Whether a session is attached (it holds the JIT off).
    pub fn attached(self: *const Pump) bool {
        return self.adapter != null;
    }

    fn startSession(self: *Pump) Allocator.Error!void {
        const a = try self.gpa.create(Adapter);
        errdefer self.gpa.destroy(a);
        self.lock();
        self.bound_gen = self.gen;
        self.unlock();
        try a.initAttach(self.gpa, self.vm, self.host(), self.source_root);
        self.adapter = a;
    }

    fn endSession(self: *Pump) void {
        const a = self.adapter.?;
        a.deinit();
        self.gpa.destroy(a);
        self.adapter = null;
    }

    // ---- the adapter's host ----------------------------------------------

    fn host(self: *Pump) adapter_mod.Host {
        return .{ .ctx = self, .recv = recv, .send = send, .watch = watch, .now_ns = nowNs, .recorder = self.recorder };
    }

    fn recv(ctx: *anyopaque, _: Allocator, block: bool) adapter_mod.Recv {
        const self: *Pump = @ptrCast(@alignCast(ctx));
        self.lock();
        while (true) {
            if (self.gen != self.bound_gen) {
                self.unlock();
                return .eof;
            }
            if (self.popLocked()) |b| {
                const wake = self.takeStarvedLocked();
                self.unlock();
                if (wake) self.roomFreed();
                return .{ .body = b };
            }
            if (!block) {
                self.unlock();
                return .empty;
            }
            self.unlock();
            const gone = self.transport.wait(self.transport.ctx);
            self.lock();
            if (gone) {
                if (self.gen == self.bound_gen) self.closeLocked();
                self.unlock();
                return .eof;
            }
        }
    }

    fn send(ctx: *anyopaque, body: []const u8) void {
        const self: *Pump = @ptrCast(@alignCast(ctx));
        self.lock();
        const current = self.gen == self.bound_gen;
        self.unlock();
        // A closed connection's replies reach no one, the next client least.
        if (!current) return;
        self.out_frame.clearRetainingCapacity();
        jsonrpc.writeFrame(self.gpa, &self.out_frame, body) catch return;
        self.transport.write(self.transport.ctx, self.out_frame.items);
    }

    fn watch(ctx: *anyopaque, s: ?*Session) void {
        const self: *Pump = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        self.watched = s;
    }

    fn nowNs(_: *anyopaque) u64 {
        return @intCast(io_mod.monotonicNs());
    }
};
