//! The localhost TCP helper of an embedded debug session (doc 86 §9.4): a
//! listener on 127.0.0.1 that carries one DAP client's bytes into a
//! `Pump`, so a host that only wants "debuggable on port N" writes no
//! transport of its own. The library's one user of `std.Io.net` (Rule Z-2).
//!
//! **Threads.** An acceptor thread accepts; each connection gets a reader
//! thread that frames and feeds. The VM's thread writes and waits through
//! `waitC` and `writeC`, which `capi` installs as the handle's callbacks.
//! Every net call goes through `io.hostIo()`, the process's single-threaded
//! `Io`: blocking syscalls work from any thread, and unlike a fresh
//! `Io.Threaded` it installs no signal handlers in the host's process
//! (sends pass `MSG_NOSIGNAL`, so a closed socket cannot raise SIGPIPE).
//! Nothing is cancelled through `Io`; a blocked read is woken by shutting
//! its socket down, and the acceptor by a connection to itself.
//!
//! **Newest client wins** (S1). A new connection ends the current one, so
//! a restarted editor whose old socket never saw a FIN still gets in.
//!
//! **Strict framing** (S2). A header line must be `Content-Length: <n>`,
//! one per block, `\r\n`-terminated; anything else (a browser's `POST /
//! HTTP/1.1`) drops the connection before a byte of it is fed. Only whole
//! frames are fed. A frame the queue's bound could never hold drops the
//! connection too; one that does not fit yet waits for room.
//!
//! **Locks.** `mutex` guards the connection slot and the counters. It is
//! taken before the pump's lock (a feed happens under it, so a superseded
//! connection can never feed into its successor's), never after: the pump
//! calls `onRoom` with its own lock released. No lock is held across a
//! socket read or write.

const std = @import("std");
const mahina = @import("mahina");

const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const Pump = mahina.dap.pump.Pump;

/// One accepted connection. Refcounted: the slot (`Server.current`), its
/// reader, and a write in flight each hold one, so the socket is closed
/// only once nothing can still use its handle.
const Conn = struct {
    stream: net.Stream,
    refs: u32,
    ended: bool = false,
};

pub const StartError = net.IpAddress.ListenError || std.Thread.SpawnError || Allocator.Error;

pub const Server = struct {
    gpa: Allocator,
    pump: *Pump,
    io: Io,
    listener: net.Server,
    /// The bound port (the OS's choice when asked for 0).
    port: u16,
    acceptor: std.Thread = undefined,

    mutex: Io.Mutex = .init,
    /// Signalled on every feed, connection end, room and stop.
    cond: Io.Condition = .init,

    // ---- under `mutex` ---------------------------------------------------
    current: ?*Conn = null,
    /// Bumped on every feed and connection end (`waitC`).
    events: u64 = 0,
    /// Bumped when the pump made room (`onRoom`).
    rooms: u64 = 0,
    stopping: bool = false,

    // ---- the acceptor thread ---------------------------------------------
    reader: ?std.Thread = null,

    // ---- the VM's thread -------------------------------------------------
    /// The `events` the last `waitC` returned on.
    vm_seen: u64 = 0,

    /// std's default: reserved, not committed. A small stack is refused by
    /// pthread_create when the process's static TLS does not fit in it.
    const thread_config: std.Thread.SpawnConfig = .{};
    const header_line_max = 256;

    /// Listen on 127.0.0.1:`port` and start accepting. The pump must
    /// outlive the server (`stop`).
    pub fn start(gpa: Allocator, pump: *Pump, port: u16) StartError!*Server {
        const io = mahina.io.hostIo();
        const address: net.IpAddress = .{ .ip4 = .loopback(port) };
        var listener = try address.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .pump = pump,
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
        };
        pump.room = .{ .ctx = s, .f = onRoom };
        errdefer pump.room = null;
        s.acceptor = try std.Thread.spawn(thread_config, acceptLoop, .{s});
        return s;
    }

    /// The VM's thread: end the connection, stop and join both threads,
    /// close the listener and free the server.
    pub fn stop(s: *Server) void {
        s.lock();
        s.stopping = true;
        if (s.current) |c| s.endLocked(c);
        s.cond.broadcast(s.io);
        s.unlock();
        s.wakeAcceptor();
        s.acceptor.join();
        s.listener.deinit(s.io);
        s.pump.room = null;
        s.gpa.destroy(s);
    }

    fn lock(s: *Server) void {
        s.mutex.lockUncancelable(s.io);
    }

    fn unlock(s: *Server) void {
        s.mutex.unlock(s.io);
    }

    /// A blocked `accept` is woken by a connection to the listener; it then
    /// sees `stopping`. If none can be made, shutting the listener down
    /// wakes it where the OS supports that (Linux).
    fn wakeAcceptor(s: *Server) void {
        const address: net.IpAddress = .{ .ip4 = .loopback(s.port) };
        if (address.connect(s.io, .{ .mode = .stream })) |stream| {
            stream.close(s.io);
        } else |_| {
            const listening: net.Stream = .{ .socket = s.listener.socket };
            listening.shutdown(s.io, .both) catch {};
        }
    }

    fn release(s: *Server, c: *Conn) void {
        s.lock();
        c.refs -= 1;
        const last = c.refs == 0;
        s.unlock();
        if (last) {
            c.stream.close(s.io);
            s.gpa.destroy(c);
        }
    }

    /// End `c`, under `mutex`. The current connection's queued bytes go
    /// (`Pump.close`) before the slot empties, so a `waitC` that sees no
    /// client always finds the session's input ended.
    fn endLocked(s: *Server, c: *Conn) void {
        if (!c.ended) {
            c.ended = true;
            // Wakes its reader's read and any write in flight.
            c.stream.shutdown(s.io, .both) catch {};
        }
        if (s.current == c) {
            s.pump.close();
            s.current = null;
            c.refs -= 1; // the slot's; the reader still holds one
            s.events +%= 1;
        }
        s.cond.broadcast(s.io);
    }

    fn acceptLoop(s: *Server) void {
        while (true) {
            const stream = s.listener.accept(s.io) catch |e| switch (e) {
                error.ConnectionAborted => continue,
                // The listener is gone or the process is out of handles:
                // nothing more can be accepted.
                else => break,
            };
            s.lock();
            if (s.stopping) {
                s.unlock();
                stream.close(s.io);
                break;
            }
            if (s.current) |old| s.endLocked(old);
            s.unlock();
            // The old reader exits once its socket is shut down.
            if (s.reader) |t| t.join();
            s.reader = null;
            const c = s.gpa.create(Conn) catch {
                stream.close(s.io);
                continue;
            };
            c.* = .{ .stream = stream, .refs = 2 };
            s.lock();
            if (s.stopping) {
                s.unlock();
                stream.close(s.io);
                s.gpa.destroy(c);
                break;
            }
            s.current = c;
            s.unlock();
            s.reader = std.Thread.spawn(thread_config, readLoop, .{ s, c }) catch {
                s.lock();
                s.endLocked(c);
                s.unlock();
                s.release(c);
                continue;
            };
        }
        if (s.reader) |t| t.join();
        s.reader = null;
    }

    fn readLoop(s: *Server, c: *Conn) void {
        defer {
            s.lock();
            s.endLocked(c);
            s.unlock();
            s.release(c);
        }
        var buf: [4096]u8 = undefined;
        var r = c.stream.reader(s.io, &buf);
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(s.gpa);
        while (true) {
            frame.clearRetainingCapacity();
            const len = readHeader(&r.interface, &frame, s.gpa) orelse return;
            const total = frame.items.len + len;
            if (!s.pump.fits(total)) return;
            frame.ensureTotalCapacity(s.gpa, total) catch return;
            const body_at = frame.items.len;
            frame.items.len = total;
            r.interface.readSliceAll(frame.items[body_at..]) catch return;
            if (!s.feedFrame(c, frame.items)) return;
        }
    }

    /// One header block, strictly: `Content-Length: <n>\r\n` then `\r\n`.
    /// Appends it to `frame` and returns `n`; null drops the connection.
    fn readHeader(r: *Io.Reader, frame: *std.ArrayList(u8), gpa: Allocator) ?usize {
        var len: ?usize = null;
        while (true) {
            const line = takeLine(r) orelse return null;
            if (line.len < 2 or line[line.len - 2] != '\r') return null;
            const content = line[0 .. line.len - 2];
            if (content.len == 0) {
                const n = len orelse return null;
                frame.appendSlice(gpa, "\r\n") catch return null;
                return n;
            }
            if (len != null) return null;
            len = parseContentLength(content) orelse return null;
            frame.appendSlice(gpa, line) catch return null;
        }
    }

    /// A line of at most `header_line_max` bytes, `\n` included.
    fn takeLine(r: *Io.Reader) ?[]const u8 {
        const line = r.peekDelimiterInclusive('\n') catch return null;
        if (line.len > header_line_max) return null;
        r.toss(line.len);
        return line;
    }

    /// Feed one whole frame, unless `c` has been superseded; wait for room
    /// when the queue is full. False drops the connection.
    fn feedFrame(s: *Server, c: *Conn, bytes: []const u8) bool {
        s.lock();
        defer s.unlock();
        while (true) {
            if (c.ended or s.stopping or s.current != c) return false;
            const seen = s.rooms;
            if (s.pump.feed(bytes)) |_| {
                s.events +%= 1;
                s.cond.broadcast(s.io);
                return true;
            } else |e| switch (e) {
                error.OutOfMemory => return false,
                error.QueueFull => while (s.rooms == seen and !c.ended and !s.stopping) {
                    s.cond.waitUncancelable(s.io, &s.mutex);
                },
            }
        }
    }

    fn onRoom(ctx: *anyopaque) void {
        const s: *Server = @ptrCast(@alignCast(ctx));
        s.lock();
        defer s.unlock();
        s.rooms +%= 1;
        s.cond.broadcast(s.io);
    }

    // ---- the handle's callbacks (the VM's thread) --------------------------

    /// Block until a frame was fed or the connection changed; nonzero when
    /// no client is connected.
    pub fn waitC(userdata: ?*anyopaque) callconv(.c) c_int {
        const s: *Server = @ptrCast(@alignCast(userdata.?));
        s.lock();
        defer s.unlock();
        while (s.events == s.vm_seen and s.current != null and !s.stopping) {
            s.cond.waitUncancelable(s.io, &s.mutex);
        }
        s.vm_seen = s.events;
        return @intFromBool(s.current == null or s.stopping);
    }

    /// Bytes for the client, on the current connection. A failed write
    /// shuts it down; its reader then ends it.
    pub fn writeC(userdata: ?*anyopaque, bytes: ?[*]const u8, len: usize) callconv(.c) void {
        const s: *Server = @ptrCast(@alignCast(userdata.?));
        if (len == 0) return;
        s.lock();
        const c = s.current orelse {
            s.unlock();
            return;
        };
        c.refs += 1;
        s.unlock();
        defer s.release(c);
        var buf: [1024]u8 = undefined;
        var w = c.stream.writer(s.io, &buf);
        w.interface.writeAll(bytes.?[0..len]) catch {
            c.stream.shutdown(s.io, .both) catch {};
            return;
        };
        w.interface.flush() catch {
            c.stream.shutdown(s.io, .both) catch {};
        };
    }
};

/// `Content-Length: <digits>`: the name in any case, optional spaces or
/// tabs after the colon, and nothing after the digits.
fn parseContentLength(line: []const u8) ?usize {
    const name = "content-length:";
    if (line.len <= name.len or !std.ascii.eqlIgnoreCase(line[0..name.len], name)) return null;
    const rest = std.mem.trimStart(u8, line[name.len..], " \t");
    if (rest.len == 0) return null;
    for (rest) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(usize, rest, 10) catch null;
}

test parseContentLength {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 12), parseContentLength("Content-Length: 12"));
    try t.expectEqual(@as(?usize, 0), parseContentLength("content-length:0"));
    try t.expectEqual(@as(?usize, 7), parseContentLength("CONTENT-LENGTH:\t 7"));
    try t.expectEqual(@as(?usize, null), parseContentLength("Content-Length: "));
    try t.expectEqual(@as(?usize, null), parseContentLength("Content-Length: 12 "));
    try t.expectEqual(@as(?usize, null), parseContentLength("Content-Length: -1"));
    try t.expectEqual(@as(?usize, null), parseContentLength("Content-Type: x"));
    try t.expectEqual(@as(?usize, null), parseContentLength("POST / HTTP/1.1"));
    try t.expectEqual(@as(?usize, null), parseContentLength("Content-Length: 99999999999999999999999"));
}
