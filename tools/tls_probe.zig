//! Q1 probe (doc 92 §13): empirically verify Zig 0.17.0 `std.http.Client` and
//! `src/pkg_http.zig` against live `gothab.io` (public v0.2.0 release) and a
//! local suite covering TLS verification, redirects, downgrade refusal, auth
//! stripping, truncation, stalled-server / non-accepting-host timeouts,
//! post-timeout fd/thread leak checks, `HTTP_PROXY`/`HTTPS_PROXY`, and bounded
//! streaming memory.
//!
//! Run on Linux:
//!   zig build-exe -Mroot=tools/tls_probe.zig -Mpkg_http=src/pkg_http.zig --dep pkg_http -femit-bin=.zig-cache/tls_probe
//! Cross-build check (compile only):
//!   zig build-exe -target aarch64-macos  ...
//!   zig build-exe -target x86_64-macos   ...
//!   zig build-exe -target x86_64-windows ...
//!
//! Privacy: sends only `User-Agent: mahina`, never user/project/contact info.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const pkg_http = @import("pkg_http");

const release_base = "https://gothab.io/api/v1/repos/serialexp/lune/releases/download/v0.2.0";
const release_sums_url = release_base ++ "/mahina-v0.2.0-SHA256SUMS";
const release_asset_name = "mahina-v0.2.0-x86_64-linux.tar.gz";
const release_asset_url = release_base ++ "/" ++ release_asset_name;

/// Thread-safe peak-memory tracking allocator to prove streaming is O(1) RAM.
const PeakAllocator = struct {
    child: Allocator,
    live: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    peak: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    total_allocs: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn allocator(self: *PeakAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn recordAdd(self: *PeakAllocator, n: usize) void {
        const after = self.live.fetchAdd(n, .monotonic) + n;
        var cur = self.peak.load(.monotonic);
        while (after > cur) {
            if (self.peak.cmpxchgWeak(cur, after, .monotonic, .monotonic)) |prev| {
                cur = prev;
            } else break;
        }
    }

    fn recordSub(self: *PeakAllocator, n: usize) void {
        _ = self.live.fetchSub(n, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ra) orelse return null;
        _ = self.total_allocs.fetchAdd(1, .monotonic);
        self.recordAdd(len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        if (new_len >= memory.len) self.recordAdd(new_len - memory.len) else self.recordSub(memory.len - new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        if (new_len >= memory.len) self.recordAdd(new_len - memory.len) else self.recordSub(memory.len - new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *PeakAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
        self.recordSub(memory.len);
    }
};

fn log(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt ++ "\n", args);
}

fn elapsedMs(io: Io, t0: Io.Timestamp) i64 {
    return t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
}

fn countProcEntries(io: Io, path: []const u8) ?usize {
    if (builtin.os.tag != .linux) return null;
    var dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (it.next(io) catch return null) |_| count += 1;
    return count;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const environ_map = init.environ_map;

    var skip_live = false;
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args_it.deinit();
    _ = args_it.next(); // argv[0]
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--local-only")) skip_live = true;
    }

    log("=== Q1 TLS & std.http.Client probe ({s}-{s}) ===", .{ @tagName(builtin.cpu.arch), @tagName(builtin.os.tag) });

    var failures: usize = 0;

    if (!skip_live) {
        probeLiveGothab(gpa, io, environ_map) catch |err| {
            log("FAIL [1] live gothab.io download: {s}", .{@errorName(err)});
            failures += 1;
        };
    } else {
        log("SKIP [1] live gothab.io download (--local-only)", .{});
    }

    probeLocalHttpChecks(gpa, io, &failures) catch |err| {
        log("FAIL [local-http] unexpected harness error: {s}", .{@errorName(err)});
        failures += 1;
    };

    if (builtin.os.tag != .windows) {
        probeLocalTlsChecks(gpa, io, &failures) catch |err| {
            log("FAIL [local-tls] unexpected harness error: {s}", .{@errorName(err)});
            failures += 1;
        };
    } else {
        log("SKIP [local-tls] openssl s_server harness not implemented on Windows", .{});
    }

    log("=== Summary: {d} hard failure(s) ===", .{failures});
    if (failures != 0) return error.ProbeFailed;
}

fn probeLiveGothab(gpa: Allocator, io: Io, environ_map: *const std.process.Environ.Map) !void {
    var peak: PeakAllocator = .{ .child = gpa };
    const alloc = peak.allocator();

    var client = try pkg_http.Client.init(alloc, io, .{ .environ_map = environ_map });
    defer client.deinit();

    // Step 1a: fetch SHA256SUMS into an allocating writer (small text file).
    var sums_buf: Io.Writer.Allocating = .init(alloc);
    defer sums_buf.deinit();
    var sums_meta = try client.getToWriter(&sums_buf.writer, .{
        .url = release_sums_url,
        .accept_encoding = .allow_compressed,
        .max_bytes = 256 * 1024,
        .timeout_ms = 30_000,
    });
    defer sums_meta.deinit(alloc);
    if (sums_meta.status != .ok) {
        log("  SHA256SUMS status: {d}", .{@intFromEnum(sums_meta.status)});
        return error.UnexpectedStatus;
    }

    const expected_hex = parseSha256Sums(sums_buf.written(), release_asset_name) orelse {
        log("  asset '{s}' not found in SHA256SUMS", .{release_asset_name});
        return error.MissingChecksumEntry;
    };

    // Reset peak measurement to observe streaming peak for the archive itself.
    peak.peak.store(peak.live.load(.monotonic), .monotonic);
    const live_before = peak.live.load(.monotonic);

    // Step 1b: stream the release tarball (following redirect to storage host)
    // directly into SHA-256 without buffering the body.
    var asset_meta = try client.getToWriter(null, .{
        .url = release_asset_url,
        .accept_encoding = .identity,
        .max_bytes = 64 * 1024 * 1024,
        .timeout_ms = 60_000,
        .compute_sha256 = true,
    });
    defer asset_meta.deinit(alloc);
    if (asset_meta.status != .ok) {
        log("  tarball status: {d}", .{@intFromEnum(asset_meta.status)});
        return error.UnexpectedStatus;
    }
    const got_hex = pkg_http.sha256Hex(asset_meta.sha256.?);
    if (!std.mem.eql(u8, &got_hex, expected_hex)) {
        log("  SHA-256 mismatch! expected={s} got={s}", .{ expected_hex, got_hex });
        return error.ChecksumMismatch;
    }

    const peak_during = peak.peak.load(.monotonic);
    const delta_peak = peak_during -| live_before;
    log("PASS [1] live gothab.io v0.2.0: {d} bytes, {d} redirect(s) -> {s}, sha256={s} (OK), peak heap delta={d} KiB", .{
        asset_meta.bytes_written,
        asset_meta.redirects_followed,
        asset_meta.finalHost(),
        got_hex,
        delta_peak / 1024,
    });
    if (delta_peak > 1024 * 1024) {
        log("  WARNING: peak heap delta exceeded 1 MiB ({d} bytes)", .{delta_peak});
        return error.ExcessiveMemory;
    }
}

fn parseSha256Sums(text: []const u8, filename: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len < 66) continue;
        const hex = line[0..64];
        const rest = std.mem.trimStart(u8, line[64..], " *");
        if (std.mem.eql(u8, rest, filename)) return hex;
    }
    return null;
}

// ---- Local raw-TCP HTTP tests -----------------------------------------------

fn listenLoopback(io: Io) !Io.net.Server {
    const addr = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    return addr.listen(io, .{ .reuse_address = true });
}

/// Read available bytes incrementally until `\r\n\r\n`, EOF, or `buf` full.
/// Uses `peekGreedy(1)` + `toss` so short HTTP requests return immediately
/// instead of blocking until a fixed-size slice fills up.
fn readHttpRequestLineAndHeaders(io: Io, stream: Io.net.Stream, buf: []u8) usize {
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var total: usize = 0;
    while (total < buf.len) {
        const avail = r.interface.peekGreedy(1) catch break;
        const copy_len = @min(avail.len, buf.len - total);
        @memcpy(buf[total .. total + copy_len], avail[0..copy_len]);
        r.interface.toss(copy_len);
        total += copy_len;
        if (std.mem.indexOf(u8, buf[0..total], "\r\n\r\n") != null) break;
    }
    return total;
}

fn writeAllSocket(io: Io, stream: Io.net.Stream, data: []const u8) void {
    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(data) catch return;
    w.interface.flush() catch return;
}

fn probeLocalHttpChecks(gpa: Allocator, io: Io, failures: *usize) !void {
    // [2] Cross-host redirect (127.0.0.1:<p1> -> localhost:<p2>), User-Agent: mahina, no auth on plain http
    {
        var s1 = try listenLoopback(io);
        defer s1.deinit(io);
        var s2 = try listenLoopback(io);
        defer s2.deinit(io);
        const p1 = s1.socket.address.getPort();
        const p2 = s2.socket.address.getPort();

        const S1 = struct {
            fn serve(io_: Io, srv: *Io.net.Server, dest_port: u16, saw_auth: *bool) void {
                const st = srv.accept(io_) catch return;
                defer st.close(io_);
                var req_buf: [2048]u8 = undefined;
                const n = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                if (std.mem.indexOf(u8, req_buf[0..n], "plain-secret") != null) saw_auth.* = true;
                var resp_buf: [512]u8 = undefined;
                const resp = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 302 Found\r\nLocation: http://localhost:{d}/final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{dest_port}) catch return;
                writeAllSocket(io_, st, resp);
            }
        };
        const S2 = struct {
            fn serve(io_: Io, srv: *Io.net.Server, saw_ua: *bool, saw_auth: *bool) void {
                const st = srv.accept(io_) catch return;
                defer st.close(io_);
                var req_buf: [2048]u8 = undefined;
                const n = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                if (std.mem.indexOf(u8, req_buf[0..n], "user-agent: mahina\r\n") != null or
                    std.mem.indexOf(u8, req_buf[0..n], "User-Agent: mahina\r\n") != null)
                {
                    saw_ua.* = true;
                }
                if (std.mem.indexOf(u8, req_buf[0..n], "plain-secret") != null) saw_auth.* = true;
                writeAllSocket(io_, st, "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\nredirect!");
            }
        };

        var saw_ua = false;
        var saw_auth_1 = false;
        var saw_auth_2 = false;
        var f1 = try io.concurrent(S1.serve, .{ io, &s1, p2, &saw_auth_1 });
        defer f1.cancel(io);
        var f2 = try io.concurrent(S2.serve, .{ io, &s2, &saw_ua, &saw_auth_2 });
        defer f2.cancel(io);

        var client = try pkg_http.Client.init(gpa, io, .{});
        defer client.deinit();
        var body: Io.Writer.Allocating = .init(gpa);
        defer body.deinit();
        var orig_buf: [128]u8 = undefined;
        const orig = try std.fmt.bufPrint(&orig_buf, "http://127.0.0.1:{d}", .{p1});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}/start", .{orig});
        if (client.getToWriter(&body.writer, .{
            .url = url,
            .auth_origin = orig,
            .auth_bearer = "plain-secret",
            .timeout_ms = 5000,
        })) |meta_val| {
            var meta = meta_val;
            defer meta.deinit(gpa);
            f1.await(io);
            f2.await(io);

            if (meta.status == .ok and meta.redirects_followed == 1 and
                std.mem.eql(u8, body.written(), "redirect!") and
                saw_ua and !saw_auth_1 and !saw_auth_2)
            {
                log("PASS [2] cross-host redirect (127.0.0.1 -> localhost, User-Agent: mahina, no token on http)", .{});
            } else {
                log("FAIL [2] cross-host redirect mismatch: status={d} hops={d} body='{s}' ua={} auth1={} auth2={}", .{
                    @intFromEnum(meta.status), meta.redirects_followed, body.written(), saw_ua, saw_auth_1, saw_auth_2,
                });
                failures.* += 1;
            }
        } else |err| {
            log("FAIL [2] cross-host redirect: {s}", .{@errorName(err)});
            failures.* += 1;
        }
    }

    // [3] Truncated Content-Length body MUST fail with exact error.TruncatedBody
    {
        var srv = try listenLoopback(io);
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const S = struct {
            fn serve(io_: Io, s: *Io.net.Server) void {
                const st = s.accept(io_) catch return;
                defer st.close(io_);
                var req_buf: [1024]u8 = undefined;
                _ = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                writeAllSocket(io_, st, "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\nConnection: close\r\n\r\nshort-body");
            }
        };
        var f = try io.concurrent(S.serve, .{ io, &srv });
        defer f.cancel(io);

        var client = try pkg_http.Client.init(gpa, io, .{});
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/trunc-cl", .{port});
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 5000 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [3] truncated Content-Length was accepted ({d} bytes)", .{m.bytes_written});
            failures.* += 1;
        } else |err| {
            if (err == error.TruncatedBody) {
                log("PASS [3] truncated Content-Length refused ({s})", .{@errorName(err)});
            } else {
                log("FAIL [3] truncated Content-Length expected TruncatedBody, got {s}", .{@errorName(err)});
                failures.* += 1;
            }
        }
        f.await(io);
    }

    // [4] Truncated chunked body MUST fail with exact truncation error (NOT TimedOut)
    {
        var srv = try listenLoopback(io);
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const S = struct {
            fn serve(io_: Io, s: *Io.net.Server) void {
                const st = s.accept(io_) catch return;
                defer st.close(io_);
                var req_buf: [1024]u8 = undefined;
                _ = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                writeAllSocket(io_, st, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n10\r\npartial");
            }
        };
        var f = try io.concurrent(S.serve, .{ io, &srv });
        defer f.cancel(io);

        var client = try pkg_http.Client.init(gpa, io, .{});
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/trunc-chunk", .{port});
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 5000 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [4] truncated chunked body was accepted", .{});
            failures.* += 1;
        } else |err| {
            if (err == error.HttpChunkTruncated or err == error.TruncatedBody) {
                log("PASS [4] truncated chunked body refused ({s})", .{@errorName(err)});
            } else {
                log("FAIL [4] truncated chunked body expected HttpChunkTruncated/TruncatedBody, got {s}", .{@errorName(err)});
                failures.* += 1;
            }
        }
        f.await(io);
    }

    // [5a/5b] Stalled server (pre-header stall and mid-body stall) hits TimedOut promptly
    for ([_]bool{ false, true }) |send_partial_body| {
        var srv = try listenLoopback(io);
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        var release_stall = std.atomic.Value(bool).init(false);

        const S = struct {
            fn serve(io_: Io, s: *Io.net.Server, partial: bool, release: *std.atomic.Value(bool)) void {
                const st = s.accept(io_) catch return;
                defer st.close(io_);
                var req_buf: [1024]u8 = undefined;
                _ = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                if (partial) {
                    writeAllSocket(io_, st, "HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n0123456789");
                }
                while (!release.load(.acquire)) {
                    io_.sleep(Io.Duration.fromMilliseconds(20), .awake) catch break;
                }
            }
        };
        var f = try io.concurrent(S.serve, .{ io, &srv, send_partial_body, &release_stall });
        defer {
            release_stall.store(true, .release);
            f.cancel(io);
        }

        var client = try pkg_http.Client.init(gpa, io, .{});
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/stall", .{port});
        const label = if (send_partial_body) "5b mid-body stall" else "5a pre-header stall";
        const t0 = Io.Clock.awake.now(io);
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 300 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [{s}] unexpectedly succeeded", .{label});
            failures.* += 1;
        } else |err| {
            const dt = elapsedMs(io, t0);
            if (err == error.TimedOut and dt < 1500) {
                log("PASS [{s}] hit timeout promptly ({s} in {d} ms)", .{ label, @errorName(err), dt });
            } else {
                log("FAIL [{s}] expected TimedOut < 1500ms, got {s} in {d} ms", .{ label, @errorName(err), dt });
                failures.* += 1;
            }
        }
        release_stall.store(true, .release);
        f.await(io);
    }

    // [5c] Server stalls during TLS handshake (accepts TCP, reads ClientHello, never replies)
    {
        var srv = try listenLoopback(io);
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        var release_stall = std.atomic.Value(bool).init(false);

        const S = struct {
            fn serve(io_: Io, s: *Io.net.Server, release: *std.atomic.Value(bool)) void {
                const st = s.accept(io_) catch return;
                defer st.close(io_);
                // Read the ClientHello bytes so the client finishes writing, then stall.
                var rbuf: [1024]u8 = undefined;
                var r = st.reader(io_, &rbuf);
                if (r.interface.peekGreedy(1)) |avail| {
                    r.interface.toss(avail.len);
                } else |_| {}
                while (!release.load(.acquire)) {
                    io_.sleep(Io.Duration.fromMilliseconds(20), .awake) catch break;
                }
            }
        };
        var f = try io.concurrent(S.serve, .{ io, &srv, &release_stall });
        defer {
            release_stall.store(true, .release);
            f.cancel(io);
        }

        var client = try pkg_http.Client.init(gpa, io, .{});
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/tls-stall", .{port});
        const t0 = Io.Clock.awake.now(io);
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 300 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [5c TLS handshake stall] unexpectedly succeeded", .{});
            failures.* += 1;
        } else |err| {
            const dt = elapsedMs(io, t0);
            if (err == error.TimedOut and dt < 1500) {
                log("PASS [5c TLS handshake stall] hit timeout promptly ({s} in {d} ms)", .{ @errorName(err), dt });
            } else {
                log("FAIL [5c TLS handshake stall] expected TimedOut < 1500ms, got {s} in {d} ms", .{ @errorName(err), dt });
                failures.* += 1;
            }
        }
        release_stall.store(true, .release);
        f.await(io);
    }

    // [5d] Host that never accepts (non-accepting TCP connect hangs in SYN_SENT -> TimedOut promptly)
    {
        // Fill a local listener with kernel_backlog=1 without calling accept().
        // On Linux, once the accept queue (backlog+1) is full, further SYNs are
        // silently dropped (tcp_abort_on_overflow=0) so connect() hangs in SYN_SENT
        // completely locally without sending packets to the internet.
        const addr = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
        var srv = try addr.listen(io, .{ .reuse_address = true, .kernel_backlog = 1 });
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const connect_addr = Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;

        // Fill the accept queue (on Linux backlog=1 accepts 2 sockets into the queue).
        var fillers: [4]?Io.net.Stream = .{ null, null, null, null };
        defer for (&fillers) |*slot| {
            if (slot.*) |st| st.close(io);
        };
        var filled: usize = 0;
        for (&fillers) |*slot| {
            // Try connecting with a short race: once connect blocks > 150ms, the queue is full!
            const ConnOut = union(enum) {
                connected: anyerror!Io.net.Stream,
                full: void,
            };
            const C = struct {
                fn doConnect(io_: Io, a: Io.net.IpAddress) anyerror!Io.net.Stream {
                    return a.connect(io_, .{ .mode = .stream });
                }
                fn timer(io_: Io) void {
                    io_.sleep(Io.Duration.fromMilliseconds(150), .awake) catch {};
                }
            };
            var cbuf: [2]ConnOut = undefined;
            var csel: Io.Select(ConnOut) = .init(io, &cbuf);
            defer while (csel.cancel()) |extra| {
                switch (extra) {
                    .connected => |res| if (res) |st| st.close(io) else |_| {},
                    .full => {},
                }
            };
            try csel.concurrent(.connected, C.doConnect, .{ io, connect_addr });
            try csel.concurrent(.full, C.timer, .{io});
            switch (try csel.await()) {
                .connected => |res| {
                    if (res) |st| {
                        slot.* = st;
                        filled += 1;
                    } else |_| break;
                },
                .full => break,
            }
        }

        var client = try pkg_http.Client.init(gpa, io, .{});
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/no-accept", .{port});
        const t0 = Io.Clock.awake.now(io);
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 300 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [5d non-accepting host] unexpectedly succeeded (filled={d})", .{filled});
            failures.* += 1;
        } else |err| {
            const dt = elapsedMs(io, t0);
            if (err == error.TimedOut and dt < 1500) {
                log("PASS [5d non-accepting host] connect() timed out promptly ({s} in {d} ms, queue_filled={d})", .{ @errorName(err), dt, filled });
            } else {
                log("FAIL [5d non-accepting host] expected TimedOut < 1500ms, got {s} in {d} ms (filled={d})", .{ @errorName(err), dt, filled });
                failures.* += 1;
            }
        }
    }

    // [5e] Post-timeout resource leak check (Linux /proc/self/fd and /proc/self/task):
    // Run 5 consecutive timeouts against a persistent stalling server using one Client;
    // verify zero fd leak after each timeout and bounded thread count (no thread leak).
    if (builtin.os.tag == .linux) {
        var srv = try listenLoopback(io);
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        var stop_srv = std.atomic.Value(bool).init(false);

        const S = struct {
            fn serve(io_: Io, s: *Io.net.Server, stop: *std.atomic.Value(bool)) void {
                var i: usize = 0;
                while (i < 5 and !stop.load(.acquire)) : (i += 1) {
                    const st = s.accept(io_) catch return;
                    defer st.close(io_);
                    // Wait until peer closes (client timed out and closed socket) or stop.
                    var rbuf: [256]u8 = undefined;
                    var r = st.reader(io_, &rbuf);
                    while (!stop.load(.acquire)) {
                        const avail = r.interface.peekGreedy(1) catch break;
                        r.interface.toss(avail.len);
                    }
                }
            }
        };
        var f = try io.concurrent(S.serve, .{ io, &srv, &stop_srv });
        defer {
            stop_srv.store(true, .release);
            f.cancel(io);
        }

        var client = try pkg_http.Client.init(gpa, io, .{});
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/leak-check", .{port});

        // Warm up once so any thread-pool initialization is settled, then measure baseline.
        var fd_after_1: usize = 0;
        var tasks_after_1: usize = 0;
        var all_timed_out = true;
        var max_dt: i64 = 0;

        for (0..5) |iter| {
            const t0 = Io.Clock.awake.now(io);
            if (client.getToWriter(null, .{ .url = url, .timeout_ms = 150 })) |meta_val| {
                var m = meta_val;
                m.deinit(gpa);
                all_timed_out = false;
            } else |err| {
                if (err != error.TimedOut) all_timed_out = false;
            }
            const dt = elapsedMs(io, t0);
            if (dt > max_dt) max_dt = dt;
            // Give server loop a brief moment to observe peer close on its side.
            io.sleep(Io.Duration.fromMilliseconds(20), .awake) catch {};
            if (iter == 0) {
                fd_after_1 = countProcEntries(io, "/proc/self/fd") orelse 0;
                tasks_after_1 = countProcEntries(io, "/proc/self/task") orelse 0;
            }
        }
        const fd_after_5 = countProcEntries(io, "/proc/self/fd") orelse 0;
        const tasks_after_5 = countProcEntries(io, "/proc/self/task") orelse 0;
        stop_srv.store(true, .release);
        f.await(io);

        if (all_timed_out and max_dt < 1000 and fd_after_5 <= fd_after_1 and tasks_after_5 <= tasks_after_1 + 1) {
            log("PASS [5e] 5x consecutive timeouts: max={d} ms, fds {d}->{d}, threads {d}->{d} (no socket/thread leak)", .{
                max_dt, fd_after_1, fd_after_5, tasks_after_1, tasks_after_5,
            });
        } else {
            log("FAIL [5e] timeout leak/slow: all_timed_out={} max_dt={d} ms fds {d}->{d} threads {d}->{d}", .{
                all_timed_out, max_dt, fd_after_1, fd_after_5, tasks_after_1, tasks_after_5,
            });
            failures.* += 1;
        }
    }

    // [6] HTTP_PROXY behaviour
    {
        var proxy_srv = try listenLoopback(io);
        defer proxy_srv.deinit(io);
        const proxy_port = proxy_srv.socket.address.getPort();
        var saw_proxy_req = false;

        const P = struct {
            fn serve(io_: Io, s: *Io.net.Server, saw: *bool) void {
                const st = s.accept(io_) catch return;
                defer st.close(io_);
                var req_buf: [2048]u8 = undefined;
                const n = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                const head = req_buf[0..n];
                if (std.mem.startsWith(u8, head, "CONNECT ")) {
                    saw.* = true;
                    writeAllSocket(io_, st, "HTTP/1.1 200 Connection Established\r\n\r\n");
                    const n2 = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                    if (n2 > 0) {
                        writeAllSocket(io_, st, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nvia-connect");
                    }
                } else if (std.mem.startsWith(u8, head, "GET http://")) {
                    saw.* = true;
                    writeAllSocket(io_, st, "HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\nvia-proxy");
                }
            }
        };
        var f = try io.concurrent(P.serve, .{ io, &proxy_srv, &saw_proxy_req });
        defer f.cancel(io);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var pbuf: [64]u8 = undefined;
        const pval = try std.fmt.bufPrint(&pbuf, "http://127.0.0.1:{d}", .{proxy_port});
        try env.put("HTTP_PROXY", pval);

        var client = try pkg_http.Client.init(gpa, io, .{ .environ_map = &env });
        defer client.deinit();
        var body: Io.Writer.Allocating = .init(gpa);
        defer body.deinit();
        if (client.getToWriter(&body.writer, .{ .url = "http://example.invalid/pkg", .timeout_ms = 5000 })) |meta_val| {
            var m = meta_val;
            defer m.deinit(gpa);
            f.await(io);
            if (saw_proxy_req and m.status == .ok and
                (std.mem.eql(u8, body.written(), "via-proxy") or std.mem.eql(u8, body.written(), "via-connect")))
            {
                log("PASS [6] HTTP_PROXY routed request through proxy (body='{s}')", .{body.written()});
            } else {
                log("FAIL [6] HTTP_PROXY unexpected result: saw={} status={d} body='{s}'", .{ saw_proxy_req, @intFromEnum(m.status), body.written() });
                failures.* += 1;
            }
        } else |err| {
            f.cancel(io);
            log("FAIL [6] HTTP_PROXY failed: {s}", .{@errorName(err)});
            failures.* += 1;
        }
    }

    // [7] Large file streaming (16 MiB) -> bounded peak memory
    {
        const total_bytes: u64 = 16 * 1024 * 1024;
        var expected_hasher = Sha256.init(.{});
        var chunk: [64 * 1024]u8 = undefined;
        for (&chunk, 0..) |*b, i| b.* = @truncate((i * 31 + 7) & 0xff);
        for (0..(total_bytes / chunk.len)) |_| expected_hasher.update(&chunk);
        var expected_digest: [Sha256.digest_length]u8 = undefined;
        expected_hasher.final(&expected_digest);

        var srv = try listenLoopback(io);
        defer srv.deinit(io);
        const port = srv.socket.address.getPort();
        const S = struct {
            fn serve(io_: Io, s: *Io.net.Server, pat: *const [64 * 1024]u8, total: u64) void {
                const st = s.accept(io_) catch return;
                defer st.close(io_);
                var req_buf: [1024]u8 = undefined;
                _ = readHttpRequestLineAndHeaders(io_, st, &req_buf);
                var hdr_buf: [256]u8 = undefined;
                const hdr = std.fmt.bufPrint(&hdr_buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{total}) catch return;
                var wbuf: [16 * 1024]u8 = undefined;
                var w = st.writer(io_, &wbuf);
                w.interface.writeAll(hdr) catch return;
                var sent: u64 = 0;
                while (sent < total) {
                    const n: usize = @intCast(@min(pat.len, total - sent));
                    w.interface.writeAll(pat[0..n]) catch return;
                    sent += n;
                }
                w.interface.flush() catch return;
            }
        };
        var f = try io.concurrent(S.serve, .{ io, &srv, &chunk, total_bytes });
        defer f.cancel(io);

        var peak: PeakAllocator = .{ .child = gpa };
        const alloc = peak.allocator();
        var client = try pkg_http.Client.init(alloc, io, .{});
        defer client.deinit();

        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/big", .{port});
        var meta = client.getToWriter(null, .{
            .url = url,
            .max_bytes = total_bytes,
            .timeout_ms = 15_000,
            .compute_sha256 = true,
        }) catch |err| {
            log("FAIL [7] 16 MiB stream failed: {s}", .{@errorName(err)});
            failures.* += 1;
            return;
        };
        defer meta.deinit(alloc);
        f.await(io);

        const peak_bytes = peak.peak.load(.monotonic);
        const hash_ok = std.mem.eql(u8, &meta.sha256.?, &expected_digest);
        if (meta.bytes_written == total_bytes and hash_ok and peak_bytes < 512 * 1024) {
            log("PASS [7] 16 MiB stream: {d} bytes, sha256 OK, peak heap={d} KiB (< 512 KiB)", .{ meta.bytes_written, peak_bytes / 1024 });
        } else {
            log("FAIL [7] 16 MiB stream: bytes={d} hash_ok={} peak={d} bytes", .{ meta.bytes_written, hash_ok, peak_bytes });
            failures.* += 1;
        }
    }
}

// ---- Local TLS tests (using openssl to mint certs + s_server) ---------------

fn pickFreePort(io: Io) !u16 {
    var srv = try listenLoopback(io);
    const port = srv.socket.address.getPort();
    srv.deinit(io);
    return port;
}

fn runCmdChecked(gpa: Allocator, io: Io, argv: []const []const u8) !void {
    const res = try std.process.run(gpa, io, .{ .argv = argv });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    log("  command failed ({s}): {s}", .{ argv[0], res.stderr });
    return error.CommandFailed;
}

const TlsResponder = struct {
    child: std.process.Child,
    worker: ?Io.Future(void) = null,

    fn start(
        self: *TlsResponder,
        gpa: Allocator,
        io: Io,
        port: u16,
        cert_path: []const u8,
        key_path: []const u8,
        response_bytes: []const u8,
        captured_req: *std.ArrayList(u8),
    ) !void {
        var port_arg_buf: [64]u8 = undefined;
        const accept_arg = try std.fmt.bufPrint(&port_arg_buf, "127.0.0.1:{d}", .{port});
        self.* = .{
            .child = try std.process.spawn(io, .{
                .argv = &.{
                    "openssl", "s_server",
                    "-accept", accept_arg,
                    "-cert",   cert_path,
                    "-key",    key_path,
                    "-quiet",  "-naccept", "1",
                },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            }),
            .worker = null,
        };
        errdefer self.child.kill(io);

        const W = struct {
            fn run(gpa_: Allocator, io_: Io, ch: *std.process.Child, resp: []const u8, out: *std.ArrayList(u8)) void {
                var got_headers = false;
                if (ch.stdout) |out_f| {
                    var rbuf: [1024]u8 = undefined;
                    var r = out_f.reader(io_, &rbuf);
                    while (out.items.len < 4096) {
                        const avail = r.interface.peekGreedy(1) catch break;
                        const copy_len = @min(avail.len, 4096 - out.items.len);
                        out.appendSlice(gpa_, avail[0..copy_len]) catch break;
                        r.interface.toss(copy_len);
                        if (std.mem.indexOf(u8, out.items, "\r\n\r\n") != null) {
                            got_headers = true;
                            break;
                        }
                    }
                }
                if (got_headers) {
                    if (ch.stdin) |in_f| {
                        // Transfer ownership out of `ch.stdin` before closing so
                        // `child.kill()` / `child.wait()` can never close it twice.
                        ch.stdin = null;
                        defer in_f.close(io_);
                        var wbuf: [1024]u8 = undefined;
                        var w = in_f.writer(io_, &wbuf);
                        w.interface.writeAll(resp) catch {};
                        w.interface.flush() catch {};
                    }
                }
            }
        };

        // Wait briefly for openssl s_server to bind (do NOT connect with TCP probe
        // because `-naccept 1` counts a bare TCP connect as the single accepted conn!).
        io.sleep(Io.Duration.fromMilliseconds(200), .awake) catch {};

        self.worker = try io.concurrent(W.run, .{ gpa, io, &self.child, response_bytes, captured_req });
    }

    fn stop(self: *TlsResponder, io: Io) void {
        if (self.worker) |*w| {
            w.cancel(io);
            self.worker = null;
        }
        self.child.kill(io);
    }

    fn finish(self: *TlsResponder, io: Io) void {
        if (self.worker) |*w| {
            w.await(io);
            self.worker = null;
        }
        if (self.child.id != null) {
            _ = self.child.wait(io) catch {};
        }
    }
};

fn probeLocalTlsChecks(gpa: Allocator, io: Io, failures: *usize) !void {
    // Create temp dir inside cwd `.zig-cache/q1-tls-probe` (never `/tmp`, cleaned up on exit).
    const rel_dir = ".zig-cache/q1-tls-probe";
    Io.Dir.cwd().deleteTree(io, rel_dir) catch {};
    try Io.Dir.cwd().createDirPath(io, rel_dir);
    defer Io.Dir.cwd().deleteTree(io, rel_dir) catch {};

    const dir_abs = try Io.Dir.cwd().realPathFileAlloc(io, rel_dir, gpa);
    defer gpa.free(dir_abs);

    const ca_key = try std.fs.path.join(gpa, &.{ dir_abs, "ca.key" });
    defer gpa.free(ca_key);
    const ca_crt = try std.fs.path.join(gpa, &.{ dir_abs, "ca.crt" });
    defer gpa.free(ca_crt);
    const ok_key = try std.fs.path.join(gpa, &.{ dir_abs, "ok.key" });
    defer gpa.free(ok_key);
    const ok_csr = try std.fs.path.join(gpa, &.{ dir_abs, "ok.csr" });
    defer gpa.free(ok_csr);
    const ok_crt = try std.fs.path.join(gpa, &.{ dir_abs, "ok.crt" });
    defer gpa.free(ok_crt);
    const ok_ext = try std.fs.path.join(gpa, &.{ dir_abs, "ok.ext" });
    defer gpa.free(ok_ext);

    const wrong_key = try std.fs.path.join(gpa, &.{ dir_abs, "wrong.key" });
    defer gpa.free(wrong_key);
    const wrong_csr = try std.fs.path.join(gpa, &.{ dir_abs, "wrong.csr" });
    defer gpa.free(wrong_csr);
    const wrong_crt = try std.fs.path.join(gpa, &.{ dir_abs, "wrong.crt" });
    defer gpa.free(wrong_crt);
    const wrong_ext = try std.fs.path.join(gpa, &.{ dir_abs, "wrong.ext" });
    defer gpa.free(wrong_ext);

    const self_key = try std.fs.path.join(gpa, &.{ dir_abs, "self.key" });
    defer gpa.free(self_key);
    const self_crt = try std.fs.path.join(gpa, &.{ dir_abs, "self.crt" });
    defer gpa.free(self_crt);

    {
        var d = try Io.Dir.openDirAbsolute(io, dir_abs, .{});
        defer d.close(io);
        try d.writeFile(io, .{ .sub_path = "ok.ext", .data = "basicConstraints=CA:FALSE\nsubjectAltName=IP:127.0.0.1,DNS:localhost\n" });
        try d.writeFile(io, .{ .sub_path = "wrong.ext", .data = "basicConstraints=CA:FALSE\nsubjectAltName=DNS:wrong.example.test\n" });
    }

    // Mint test CA, valid 127.0.0.1/localhost leaf signed by CA, wrong-hostname leaf signed by CA, and untrusted self-signed cert.
    try runCmdChecked(gpa, io, &.{ "openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", ca_key, "-out", ca_crt, "-days", "1", "-subj", "/CN=Mahina Test CA" });
    try runCmdChecked(gpa, io, &.{ "openssl", "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", ok_key, "-out", ok_csr, "-subj", "/CN=localhost" });
    try runCmdChecked(gpa, io, &.{ "openssl", "x509", "-req", "-in", ok_csr, "-CA", ca_crt, "-CAkey", ca_key, "-CAcreateserial", "-out", ok_crt, "-days", "1", "-extfile", ok_ext });

    try runCmdChecked(gpa, io, &.{ "openssl", "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", wrong_key, "-out", wrong_csr, "-subj", "/CN=wrong.example.test" });
    try runCmdChecked(gpa, io, &.{ "openssl", "x509", "-req", "-in", wrong_csr, "-CA", ca_crt, "-CAkey", ca_key, "-CAcreateserial", "-out", wrong_crt, "-days", "1", "-extfile", wrong_ext });

    try runCmdChecked(gpa, io, &.{ "openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", self_key, "-out", self_crt, "-days", "1", "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost" });

    // [8] Valid TLS cert signed by trusted CA succeeds
    {
        const port = try pickFreePort(io);
        var req_cap: std.ArrayList(u8) = .empty;
        defer req_cap.deinit(gpa);
        var h: TlsResponder = undefined;
        try h.start(gpa, io, port, ok_crt, ok_key, "HTTP/1.1 200 OK\r\nContent-Length: 6\r\nConnection: close\r\n\r\ntls-ok", &req_cap);
        defer h.stop(io);

        var client = try pkg_http.Client.init(gpa, io, .{ .custom_ca_cert_path = ca_crt });
        defer client.deinit();
        var body: Io.Writer.Allocating = .init(gpa);
        defer body.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/ok", .{port});
        if (client.getToWriter(&body.writer, .{ .url = url, .timeout_ms = 5000 })) |meta_val| {
            var m = meta_val;
            defer m.deinit(gpa);
            h.finish(io);
            if (m.status == .ok and std.mem.eql(u8, body.written(), "tls-ok")) {
                log("PASS [8] local TLS valid cert (trusted test CA, SAN 127.0.0.1) succeeded", .{});
            } else {
                log("FAIL [8] local TLS valid cert bad body='{s}'", .{body.written()});
                failures.* += 1;
            }
        } else |err| {
            log("FAIL [8] local TLS valid cert failed: {s}", .{@errorName(err)});
            failures.* += 1;
        }
    }

    // [9] Wrong hostname (signed by trusted CA, SAN=wrong.example.test, connecting to 127.0.0.1) MUST fail with TlsInitializationFailed
    {
        const port = try pickFreePort(io);
        var req_cap: std.ArrayList(u8) = .empty;
        defer req_cap.deinit(gpa);
        var h: TlsResponder = undefined;
        try h.start(gpa, io, port, wrong_crt, wrong_key, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nbad", &req_cap);
        defer h.stop(io);

        var client = try pkg_http.Client.init(gpa, io, .{ .custom_ca_cert_path = ca_crt });
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/wrong-host", .{port});
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 5000 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [9] wrong-hostname certificate was ACCEPTED!", .{});
            failures.* += 1;
        } else |err| {
            if (err == error.TlsInitializationFailed) {
                log("PASS [9] wrong-hostname certificate refused ({s})", .{@errorName(err)});
            } else {
                log("FAIL [9] wrong-hostname certificate expected TlsInitializationFailed, got {s}", .{@errorName(err)});
                failures.* += 1;
            }
        }
    }

    // [10] Self-signed certificate (against default OS CA bundle) MUST fail with TlsInitializationFailed
    {
        const port = try pickFreePort(io);
        var req_cap: std.ArrayList(u8) = .empty;
        defer req_cap.deinit(gpa);
        var h: TlsResponder = undefined;
        try h.start(gpa, io, port, self_crt, self_key, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\nConnection: close\r\n\r\nbad", &req_cap);
        defer h.stop(io);

        var client = try pkg_http.Client.init(gpa, io, .{}); // system CA bundle!
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/self-signed", .{port});
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 5000 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [10] self-signed certificate was ACCEPTED!", .{});
            failures.* += 1;
        } else |err| {
            if (err == error.TlsInitializationFailed) {
                log("PASS [10] self-signed certificate refused against OS CA bundle ({s})", .{@errorName(err)});
            } else {
                log("FAIL [10] self-signed certificate expected TlsInitializationFailed, got {s}", .{@errorName(err)});
                failures.* += 1;
            }
        }
    }

    // [11] HTTPS -> HTTP downgrade redirect MUST fail with HttpsDowngradeRedirect WITHOUT contacting HTTP target
    {
        var http_srv = try listenLoopback(io);
        defer http_srv.deinit(io);
        const http_port = http_srv.socket.address.getPort();
        var http_hit = std.atomic.Value(bool).init(false);

        const Watch = struct {
            fn serve(io_: Io, s: *Io.net.Server, hit: *std.atomic.Value(bool)) void {
                const st = s.accept(io_) catch return;
                hit.store(true, .release);
                st.close(io_);
            }
        };
        var wf = try io.concurrent(Watch.serve, .{ io, &http_srv, &http_hit });
        defer wf.cancel(io);

        const tls_port = try pickFreePort(io);
        var redir_resp_buf: [256]u8 = undefined;
        const redir_resp = try std.fmt.bufPrint(&redir_resp_buf, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/downgraded\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{http_port});
        var req_cap: std.ArrayList(u8) = .empty;
        defer req_cap.deinit(gpa);
        var h: TlsResponder = undefined;
        try h.start(gpa, io, tls_port, ok_crt, ok_key, redir_resp, &req_cap);
        defer h.stop(io);

        var client = try pkg_http.Client.init(gpa, io, .{ .custom_ca_cert_path = ca_crt });
        defer client.deinit();
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "https://127.0.0.1:{d}/down", .{tls_port});
        if (client.getToWriter(null, .{ .url = url, .timeout_ms = 5000 })) |meta_val| {
            var m = meta_val;
            m.deinit(gpa);
            log("FAIL [11] HTTPS->HTTP downgrade redirect was ACCEPTED!", .{});
            failures.* += 1;
        } else |err| {
            if (err == error.HttpsDowngradeRedirect and !http_hit.load(.acquire)) {
                log("PASS [11] HTTPS->HTTP downgrade redirect refused ({s}, HTTP target never contacted)", .{@errorName(err)});
            } else {
                log("FAIL [11] expected HttpsDowngradeRedirect & no HTTP hit; got {s} hit={}", .{ @errorName(err), http_hit.load(.acquire) });
                failures.* += 1;
            }
        }
    }

    // [12] HTTPS -> HTTPS cross-origin redirect strips Authorization header
    {
        const p1 = try pickFreePort(io);
        const p2 = try pickFreePort(io);
        var redir_buf: [256]u8 = undefined;
        const redir_resp = try std.fmt.bufPrint(&redir_buf, "HTTP/1.1 302 Found\r\nLocation: https://localhost:{d}/storage\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{p2});

        var cap1: std.ArrayList(u8) = .empty;
        defer cap1.deinit(gpa);
        var cap2: std.ArrayList(u8) = .empty;
        defer cap2.deinit(gpa);

        var h1: TlsResponder = undefined;
        try h1.start(gpa, io, p1, ok_crt, ok_key, redir_resp, &cap1);
        defer h1.stop(io);
        var h2: TlsResponder = undefined;
        try h2.start(gpa, io, p2, ok_crt, ok_key, "HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nstorage", &cap2);
        defer h2.stop(io);

        var client = try pkg_http.Client.init(gpa, io, .{ .custom_ca_cert_path = ca_crt });
        defer client.deinit();
        var body: Io.Writer.Allocating = .init(gpa);
        defer body.deinit();
        var orig_buf: [128]u8 = undefined;
        const orig = try std.fmt.bufPrint(&orig_buf, "https://127.0.0.1:{d}", .{p1});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}/private", .{orig});

        if (client.getToWriter(&body.writer, .{
            .url = url,
            .auth_origin = orig,
            .auth_bearer = "top-secret-token",
            .timeout_ms = 5000,
        })) |meta_val| {
            var meta = meta_val;
            defer meta.deinit(gpa);
            h1.finish(io);
            h2.finish(io);

            const s1_saw_auth = std.mem.indexOf(u8, cap1.items, "top-secret-token") != null;
            const s2_saw_auth = std.mem.indexOf(u8, cap2.items, "top-secret-token") != null;
            if (s1_saw_auth and !s2_saw_auth and std.mem.eql(u8, body.written(), "storage")) {
                log("PASS [12] HTTPS cross-origin redirect kept Authorization on origin and stripped it on target", .{});
            } else {
                log("FAIL [12] auth-strip mismatch: s1_auth={} s2_auth={} body='{s}'", .{ s1_saw_auth, s2_saw_auth, body.written() });
                failures.* += 1;
            }
        } else |err| {
            log("FAIL [12] HTTPS cross-origin auth-strip failed: {s}", .{@errorName(err)});
            failures.* += 1;
        }
    }

    // [13] HTTPS_PROXY TLS-over-CONNECT suite:
    //   [13a] valid cert + bearer token: encrypted over tunnel, server sees token, wire has zero plaintext
    //   [13b] wrong-host cert: refused with TlsInitializationFailed, zero plaintext/token leaked
    //   [13c] self-signed cert (OS CA bundle): refused with TlsInitializationFailed, zero plaintext/token leaked
    //   [13d] CONNECT rejected (403): refused with ProxyConnectFailed, never falls back to plaintext
    const ConnectTunnel = struct {
        const Capture = struct {
            saw_connect: bool = false,
            saw_tls_client_hello: bool = false,
            saw_plaintext_after_connect: bool = false,
            extra_connections: usize = 0,
            wire_buf: [16384]u8 = undefined,
            wire_len: usize = 0,

            fn recordWire(self: *@This(), data: []const u8) void {
                const avail = self.wire_buf.len - self.wire_len;
                const n = @min(avail, data.len);
                if (n > 0) {
                    @memcpy(self.wire_buf[self.wire_len .. self.wire_len + n], data[0..n]);
                    self.wire_len += n;
                }
            }

            fn leakedPlaintext(self: *const @This(), secret: []const u8) bool {
                const w = self.wire_buf[0..self.wire_len];
                return self.saw_plaintext_after_connect or
                    std.mem.indexOf(u8, w, "GET ") != null or
                    std.mem.indexOf(u8, w, "Authorization") != null or
                    std.mem.indexOf(u8, w, "authorization") != null or
                    std.mem.indexOf(u8, w, secret) != null;
            }
        };

        fn pump(io_: Io, src: Io.net.Stream, dst: Io.net.Stream, cap: ?*Capture) void {
            var rbuf: [4096]u8 = undefined;
            var r = src.reader(io_, &rbuf);
            var wbuf: [4096]u8 = undefined;
            var w = dst.writer(io_, &wbuf);
            var first = cap != null;
            while (true) {
                const avail = r.interface.peekGreedy(1) catch break;
                if (cap) |c| {
                    c.recordWire(avail);
                    if (first) {
                        first = false;
                        if (avail.len >= 2 and avail[0] == 0x16 and avail[1] == 0x03) {
                            c.saw_tls_client_hello = true;
                        } else if (avail.len >= 4 and std.mem.startsWith(u8, avail, "GET ")) {
                            c.saw_plaintext_after_connect = true;
                        }
                    }
                }
                w.interface.writeAll(avail) catch break;
                w.interface.flush() catch break;
                r.interface.toss(avail.len);
            }
        }

        fn serve(io_: Io, s: *Io.net.Server, target_port: u16, cap: *Capture) void {
            const client_st = s.accept(io_) catch return;
            defer client_st.close(io_);
            var req_buf: [2048]u8 = undefined;
            const n = readHttpRequestLineAndHeaders(io_, client_st, &req_buf);
            if (!std.mem.startsWith(u8, req_buf[0..n], "CONNECT ")) {
                cap.saw_plaintext_after_connect = true;
                return;
            }
            cap.saw_connect = true;

            const addr = Io.net.IpAddress.parse("127.0.0.1", target_port) catch return;
            const up_st = addr.connect(io_, .{ .mode = .stream }) catch return;
            defer up_st.close(io_);

            writeAllSocket(io_, client_st, "HTTP/1.1 200 Connection Established\r\n\r\n");

            var f_up = io_.concurrent(pump, .{ io_, client_st, up_st, cap }) catch return;
            defer f_up.cancel(io_);
            var f_dn = io_.concurrent(pump, .{ io_, up_st, client_st, null }) catch return;
            defer f_dn.cancel(io_);
            f_up.await(io_);
            f_dn.await(io_);
        }

        fn serveRejectConnect(io_: Io, s: *Io.net.Server, cap: *Capture) void {
            // Accept up to 2 connections so we also detect any plaintext fallback retry.
            for (0..2) |idx| {
                const client_st = s.accept(io_) catch return;
                defer client_st.close(io_);
                var req_buf: [2048]u8 = undefined;
                const n = readHttpRequestLineAndHeaders(io_, client_st, &req_buf);
                if (idx == 0 and std.mem.startsWith(u8, req_buf[0..n], "CONNECT ")) {
                    cap.saw_connect = true;
                    writeAllSocket(io_, client_st, "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                } else {
                    cap.extra_connections += 1;
                    cap.recordWire(req_buf[0..n]);
                    cap.saw_plaintext_after_connect = true;
                    writeAllSocket(io_, client_st, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nleak");
                }
            }
        }
    };

    const proxy_secret = "secret-proxy-tok-92";

    // [13a] HTTPS_PROXY + valid cert + bearer token
    {
        const tls_port = try pickFreePort(io);
        var cap_tls: std.ArrayList(u8) = .empty;
        defer cap_tls.deinit(gpa);
        var h: TlsResponder = undefined;
        try h.start(gpa, io, tls_port, ok_crt, ok_key, "HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nproxied", &cap_tls);
        defer h.stop(io);

        var proxy_srv = try listenLoopback(io);
        defer proxy_srv.deinit(io);
        const proxy_port = proxy_srv.socket.address.getPort();
        var cap: ConnectTunnel.Capture = .{};
        var tf = try io.concurrent(ConnectTunnel.serve, .{ io, &proxy_srv, tls_port, &cap });
        defer tf.cancel(io);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var pbuf: [64]u8 = undefined;
        try env.put("HTTPS_PROXY", try std.fmt.bufPrint(&pbuf, "http://127.0.0.1:{d}", .{proxy_port}));

        var client = try pkg_http.Client.init(gpa, io, .{
            .environ_map = &env,
            .custom_ca_cert_path = ca_crt,
        });
        defer client.deinit();
        var body: Io.Writer.Allocating = .init(gpa);
        defer body.deinit();
        var orig_buf: [64]u8 = undefined;
        const origin = try std.fmt.bufPrint(&orig_buf, "https://127.0.0.1:{d}", .{tls_port});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}/via-https-proxy", .{origin});

        if (client.getToWriter(&body.writer, .{
            .url = url,
            .auth_origin = origin,
            .auth_bearer = proxy_secret,
            .timeout_ms = 5000,
        })) |meta_val| {
            var m = meta_val;
            defer m.deinit(gpa);
            const server_saw_token = std.mem.indexOf(u8, cap_tls.items, proxy_secret) != null;
            if (cap.saw_connect and cap.saw_tls_client_hello and !cap.leakedPlaintext(proxy_secret) and
                server_saw_token and std.mem.eql(u8, body.written(), "proxied"))
            {
                log("PASS [13a] HTTPS_PROXY CONNECT+TLS valid cert succeeded (wire_bytes={d}, zero plaintext, token delivered inside TLS)", .{cap.wire_len});
            } else {
                log("FAIL [13a] HTTPS_PROXY valid cert check failed: connect={} tls={} leaked={} srv_tok={} body='{s}'", .{
                    cap.saw_connect, cap.saw_tls_client_hello, cap.leakedPlaintext(proxy_secret), server_saw_token, body.written(),
                });
                failures.* += 1;
            }
        } else |err| {
            log("FAIL [13a] HTTPS_PROXY valid cert errored: {s}", .{@errorName(err)});
            failures.* += 1;
        }
    }

    // [13b] HTTPS_PROXY + wrong-host cert -> TlsInitializationFailed, zero plaintext/token leaked
    {
        const tls_port = try pickFreePort(io);
        var cap_tls: std.ArrayList(u8) = .empty;
        defer cap_tls.deinit(gpa);
        var h: TlsResponder = undefined;
        try h.start(gpa, io, tls_port, wrong_crt, wrong_key, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nevil", &cap_tls);
        defer h.stop(io);

        var proxy_srv = try listenLoopback(io);
        defer proxy_srv.deinit(io);
        const proxy_port = proxy_srv.socket.address.getPort();
        var cap: ConnectTunnel.Capture = .{};
        var tf = try io.concurrent(ConnectTunnel.serve, .{ io, &proxy_srv, tls_port, &cap });
        defer tf.cancel(io);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var pbuf: [64]u8 = undefined;
        try env.put("HTTPS_PROXY", try std.fmt.bufPrint(&pbuf, "http://127.0.0.1:{d}", .{proxy_port}));

        var client = try pkg_http.Client.init(gpa, io, .{
            .environ_map = &env,
            .custom_ca_cert_path = ca_crt,
        });
        defer client.deinit();
        var orig_buf: [64]u8 = undefined;
        const origin = try std.fmt.bufPrint(&orig_buf, "https://127.0.0.1:{d}", .{tls_port});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}/wrong-host", .{origin});

        if (client.getToWriter(null, .{
            .url = url,
            .auth_origin = origin,
            .auth_bearer = proxy_secret,
            .timeout_ms = 5000,
        })) |meta_val| {
            var m = meta_val;
            defer m.deinit(gpa);
            log("FAIL [13b] HTTPS_PROXY accepted wrong-host cert!", .{});
            failures.* += 1;
        } else |err| {
            if (err == error.TlsInitializationFailed and cap.saw_connect and cap.saw_tls_client_hello and
                !cap.leakedPlaintext(proxy_secret) and cap_tls.items.len == 0)
            {
                log("PASS [13b] HTTPS_PROXY refused wrong-host cert (TlsInitializationFailed, zero plaintext/token leaked)", .{});
            } else {
                log("FAIL [13b] HTTPS_PROXY wrong-host mismatch: err={s} connect={} tls={} leaked={} srv_len={d}", .{
                    @errorName(err), cap.saw_connect, cap.saw_tls_client_hello, cap.leakedPlaintext(proxy_secret), cap_tls.items.len,
                });
                failures.* += 1;
            }
        }
    }

    // [13c] HTTPS_PROXY + self-signed cert (against OS CA bundle) -> TlsInitializationFailed, zero plaintext/token leaked
    {
        const tls_port = try pickFreePort(io);
        var cap_tls: std.ArrayList(u8) = .empty;
        defer cap_tls.deinit(gpa);
        var h: TlsResponder = undefined;
        try h.start(gpa, io, tls_port, ok_crt, ok_key, "HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nevil", &cap_tls);
        defer h.stop(io);

        var proxy_srv = try listenLoopback(io);
        defer proxy_srv.deinit(io);
        const proxy_port = proxy_srv.socket.address.getPort();
        var cap: ConnectTunnel.Capture = .{};
        var tf = try io.concurrent(ConnectTunnel.serve, .{ io, &proxy_srv, tls_port, &cap });
        defer tf.cancel(io);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var pbuf: [64]u8 = undefined;
        try env.put("HTTPS_PROXY", try std.fmt.bufPrint(&pbuf, "http://127.0.0.1:{d}", .{proxy_port}));

        // Note: custom_ca_cert_path = null -> verifies against OS CA bundle!
        var client = try pkg_http.Client.init(gpa, io, .{
            .environ_map = &env,
        });
        defer client.deinit();
        var orig_buf: [64]u8 = undefined;
        const origin = try std.fmt.bufPrint(&orig_buf, "https://127.0.0.1:{d}", .{tls_port});
        var url_buf: [128]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "{s}/self-signed", .{origin});

        if (client.getToWriter(null, .{
            .url = url,
            .auth_origin = origin,
            .auth_bearer = proxy_secret,
            .timeout_ms = 5000,
        })) |meta_val| {
            var m = meta_val;
            defer m.deinit(gpa);
            log("FAIL [13c] HTTPS_PROXY accepted untrusted self-signed cert!", .{});
            failures.* += 1;
        } else |err| {
            if (err == error.TlsInitializationFailed and cap.saw_connect and cap.saw_tls_client_hello and
                !cap.leakedPlaintext(proxy_secret) and cap_tls.items.len == 0)
            {
                log("PASS [13c] HTTPS_PROXY refused self-signed cert against OS CA bundle (TlsInitializationFailed, zero plaintext/token leaked)", .{});
            } else {
                log("FAIL [13c] HTTPS_PROXY self-signed mismatch: err={s} connect={} tls={} leaked={} srv_len={d}", .{
                    @errorName(err), cap.saw_connect, cap.saw_tls_client_hello, cap.leakedPlaintext(proxy_secret), cap_tls.items.len,
                });
                failures.* += 1;
            }
        }
    }

    // [13d] HTTPS_PROXY CONNECT rejected (403) -> ProxyConnectFailed, never falls back to plaintext
    {
        var proxy_srv = try listenLoopback(io);
        defer proxy_srv.deinit(io);
        const proxy_port = proxy_srv.socket.address.getPort();
        var cap: ConnectTunnel.Capture = .{};
        var tf = try io.concurrent(ConnectTunnel.serveRejectConnect, .{ io, &proxy_srv, &cap });
        defer tf.cancel(io);

        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var pbuf: [64]u8 = undefined;
        try env.put("HTTPS_PROXY", try std.fmt.bufPrint(&pbuf, "http://127.0.0.1:{d}", .{proxy_port}));

        var client = try pkg_http.Client.init(gpa, io, .{
            .environ_map = &env,
            .custom_ca_cert_path = ca_crt,
        });
        defer client.deinit();

        if (client.getToWriter(null, .{
            .url = "https://127.0.0.1:44443/refused",
            .auth_origin = "https://127.0.0.1:44443",
            .auth_bearer = proxy_secret,
            .timeout_ms = 5000,
        })) |meta_val| {
            var m = meta_val;
            defer m.deinit(gpa);
            log("FAIL [13d] HTTPS_PROXY succeeded despite 403 CONNECT!", .{});
            failures.* += 1;
        } else |err| {
            if (err == error.ProxyConnectFailed and cap.saw_connect and cap.extra_connections == 0 and !cap.leakedPlaintext(proxy_secret)) {
                log("PASS [13d] HTTPS_PROXY refused 403 CONNECT (ProxyConnectFailed, zero plaintext fallback)", .{});
            } else {
                log("FAIL [13d] HTTPS_PROXY 403 CONNECT mismatch: err={s} connect={} extra={} leaked={}", .{
                    @errorName(err), cap.saw_connect, cap.extra_connections, cap.leakedPlaintext(proxy_secret),
                });
                failures.* += 1;
            }
        }
    }
}
