//! CLI-only HTTP(S) client wrapper for package registry access (doc 92 §7, §8, §13).
//!
//! Confines all package `std.http.Client` use to one file beside `viz_server.zig`
//! (Rule Z-2); neither the VM core nor `libmahina` nor wasm imports this file.
//!
//! Security and streaming invariants enforced on every request:
//! - Generic `User-Agent: mahina` (no user, project, OS, or contact details).
//! - Manual redirect handling (`redirect_behavior = .unhandled`):
//!   - Refuses `https` -> `http` downgrade redirects before connecting.
//!   - Sends `Authorization: Bearer <token>` only on `https` requests whose exact
//!     origin `(scheme, canonical host, effective port)` matches `auth_origin`
//!     (never across cross-origin redirects, never on plain `http`).
//! - Streams response bodies with constant memory into a caller writer while
//!   optionally hashing SHA-256 and enforcing a hard byte limit.
//! - Detects both `Content-Length` truncation (`req.reader.state != .ready`) and
//!   chunked transfer truncation.
//! - Enforces per-request timeouts via `std.Io.Select` cancellation.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const http = std.http;
const Uri = std.Uri;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const user_agent = "mahina";

pub const AcceptEncoding = enum {
    /// Request `Accept-Encoding: identity` (used for already-compressed `.tar.gz` archives).
    identity,
    /// Allow `gzip` / `deflate` / `zstd` negotiation (used for text / NDJSON indexes).
    allow_compressed,
};

pub const InitOptions = struct {
    /// Process environment map used to configure `HTTP_PROXY` / `HTTPS_PROXY` /
    /// `ALL_PROXY` and `SSL_CERT_FILE`.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Optional PEM CA certificate file path. Takes precedence over
    /// `SSL_CERT_FILE` from `environ_map`. When either is set, the client
    /// trusts ONLY that bundle and does not scan OS root certificates.
    custom_ca_cert_path: ?[]const u8 = null,
};

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    proxy_arena: std.heap.ArenaAllocator,
    http_client: http.Client,

    pub fn init(gpa: Allocator, io: Io, opts: InitOptions) !Client {
        var proxy_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer proxy_arena.deinit();

        var hc: http.Client = .{
            .allocator = gpa,
            .io = io,
        };
        errdefer hc.deinit();

        const ca_path: ?[]const u8 = opts.custom_ca_cert_path orelse blk: {
            const env = opts.environ_map orelse break :blk null;
            const raw = env.get("SSL_CERT_FILE") orelse break :blk null;
            break :blk if (raw.len > 0) raw else null;
        };
        if (ca_path) |path| {
            const now = Io.Clock.real.now(io);
            if (std.fs.path.isAbsolute(path)) {
                try hc.ca_bundle.addCertsFromFilePathAbsolute(gpa, io, now, path);
            } else {
                try hc.ca_bundle.addCertsFromFilePath(gpa, io, now, Io.Dir.cwd(), path);
            }
            hc.now = now;
        }

        if (opts.environ_map) |env| {
            try hc.initDefaultProxies(proxy_arena.allocator(), env);
        }

        return .{
            .gpa = gpa,
            .io = io,
            .proxy_arena = proxy_arena,
            .http_client = hc,
        };
    }

    pub fn deinit(self: *Client) void {
        self.http_client.deinit();
        self.proxy_arena.deinit();
        self.* = undefined;
    }

    pub const GetOptions = struct {
        url: []const u8,
        /// Canonical origin (`https://host` or `https://host:port`) that is
        /// allowed to receive `auth_bearer`.
        auth_origin: ?[]const u8 = null,
        /// Bearer token (raw secret, without `"Bearer "` prefix). Sent ONLY when
        /// the request URI is `https` and its exact origin matches `auth_origin`.
        auth_bearer: ?[]const u8 = null,
        /// Optional `If-None-Match` header value (for conditional index GETs).
        if_none_match: ?[]const u8 = null,
        /// Whether to request `Accept-Encoding: identity` or allow compression.
        accept_encoding: AcceptEncoding = .identity,
        /// Maximum number of redirects to follow.
        max_redirects: u8 = 10,
        /// Hard upper bound on response body bytes delivered to `sink`.
        max_bytes: u64 = 32 * 1024 * 1024,
        /// Overall wall-clock timeout in milliseconds (`0` disables the timeout).
        timeout_ms: u64 = 30_000,
        /// Compute SHA-256 over the received body bytes while streaming.
        compute_sha256: bool = false,
        /// Capture the response `ETag` header (caller must free `meta.etag` with `gpa`).
        capture_etag: bool = false,
    };

    pub const ResponseMeta = struct {
        status: http.Status,
        bytes_written: u64,
        sha256: ?[Sha256.digest_length]u8 = null,
        etag: ?[]u8 = null,
        redirects_followed: u8 = 0,
        final_host_buf: [256]u8 = undefined,
        final_host_len: usize = 0,

        pub fn finalHost(self: *const ResponseMeta) []const u8 {
            return self.final_host_buf[0..self.final_host_len];
        }

        pub fn deinit(self: *ResponseMeta, gpa: Allocator) void {
            if (self.etag) |e| gpa.free(e);
            self.etag = null;
        }
    };

    pub const GetError = http.Client.RequestError ||
        http.Client.Request.ReceiveHeadError ||
        http.Reader.BodyError ||
        Io.Writer.Error ||
        Io.ConcurrentError ||
        error{
            InvalidUrl,
            HttpsDowngradeRedirect,
            TooManyRedirects,
            MissingRedirectLocation,
            RedirectLocationOversize,
            ResponseTooLarge,
            TruncatedBody,
            TimedOut,
            UnsupportedCompressionMethod,
            ReadFailed,
            ProxyConnectFailed,
            TlsInitializationFailed,
            CertificateBundleLoadFailure,
            HttpHeadersInvalid,
            HttpHeadersOversize,
            HttpRequestTruncated,
            HttpConnectionClosing,
            HttpConnectionHeaderUnsupported,
            HttpContentEncodingUnsupported,
            HttpHeaderContinuationsUnsupported,
            HttpTransferEncodingUnsupported,
            InvalidContentLength,
        };

    /// Perform a GET request, streaming the response body to `sink` (or
    /// discarding it if `sink == null`) while enforcing redirect safety,
    /// truncation checks, size caps, and timeout.
    pub fn getToWriter(self: *Client, sink: ?*Io.Writer, opts: GetOptions) GetError!ResponseMeta {
        if (opts.timeout_ms == 0) {
            return self.getToWriterInner(sink, opts);
        }

        const Outcome = union(enum) {
            done: GetError!ResponseMeta,
            timeout: void,
        };
        const Work = struct {
            fn run(c: *Client, s: ?*Io.Writer, o: GetOptions) GetError!ResponseMeta {
                return c.getToWriterInner(s, o);
            }
            fn timer(io: Io, ms: u64) void {
                io.sleep(Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
            }
        };

        var buf: [2]Outcome = undefined;
        var sel: Io.Select(Outcome) = .init(self.io, &buf);
        defer {
            while (sel.cancel()) |extra| {
                switch (extra) {
                    .done => |res| {
                        if (res) |meta_val| {
                            var m = meta_val;
                            m.deinit(self.gpa);
                        } else |_| {}
                    },
                    .timeout => {},
                }
            }
        }

        try sel.concurrent(.done, Work.run, .{ self, sink, opts });
        try sel.concurrent(.timeout, Work.timer, .{ self.io, opts.timeout_ms });

        return switch (try sel.await()) {
            .done => |res| res,
            .timeout => error.TimedOut,
        };
    }

    fn getToWriterInner(self: *Client, sink: ?*Io.Writer, opts: GetOptions) GetError!ResponseMeta {
        var url_bufs: [2][8192]u8 = undefined;
        var active_buf: usize = 0;

        if (opts.url.len > url_bufs[0].len) return error.InvalidUrl;
        @memcpy(url_bufs[0][0..opts.url.len], opts.url);
        var cur_uri = Uri.parse(url_bufs[0][0..opts.url.len]) catch return error.InvalidUrl;
        if (!isHttpOrHttps(cur_uri.scheme)) return error.UnsupportedUriScheme;

        var started_https = isHttpsScheme(cur_uri.scheme);
        var hops: u8 = 0;

        // Pre-format `Bearer <token>` once if provided.
        var auth_header_val: ?[]u8 = null;
        defer if (auth_header_val) |v| {
            std.crypto.secureZero(u8, v);
            self.gpa.free(v);
        };
        if (opts.auth_bearer) |tok| {
            auth_header_val = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{tok});
        }

        while (true) {
            const cur_is_https = isHttpsScheme(cur_uri.scheme);
            if (cur_is_https) started_https = true;

            var extra_buf: [2]http.Header = undefined;
            var extra_len: usize = 0;

            if (cur_is_https and auth_header_val != null and opts.auth_origin != null) {
                if (uriMatchesExactOrigin(cur_uri, opts.auth_origin.?)) {
                    extra_buf[extra_len] = .{ .name = "authorization", .value = auth_header_val.? };
                    extra_len += 1;
                }
            }
            if (opts.if_none_match) |etag| {
                if (hops == 0) {
                    extra_buf[extra_len] = .{ .name = "if-none-match", .value = etag };
                    extra_len += 1;
                }
            }

            // Zig 0.17.0 `std.http.Client.connectProxied` sends CONNECT 200
            // without upgrading the tunnel to TLS (and falls back to plaintext
            // on CONNECT failure). For `https://` through `https_proxy`, perform
            // CONNECT + `std.crypto.tls.Client` ourselves, verifying the target
            // host's certificate and never falling back to plaintext (doc 92 §13).
            if (cur_is_https and self.http_client.https_proxy != null) {
                switch (try self.doHttpsViaProxy(cur_uri, extra_buf[0..extra_len], opts, sink, hops)) {
                    .done => |meta| return meta,
                    .redirect => |loc_owned| {
                        defer self.gpa.free(loc_owned);
                        if (hops >= opts.max_redirects) return error.TooManyRedirects;
                        const next_buf_idx = 1 - active_buf;
                        if (loc_owned.len > url_bufs[next_buf_idx].len) return error.RedirectLocationOversize;
                        @memcpy(url_bufs[next_buf_idx][0..loc_owned.len], loc_owned);
                        var resolved_buf: []u8 = &url_bufs[next_buf_idx];
                        const next_uri = cur_uri.resolveInPlace(loc_owned.len, &resolved_buf) catch return error.InvalidUrl;
                        if (!isHttpOrHttps(next_uri.scheme)) return error.UnsupportedUriScheme;
                        if (started_https and !isHttpsScheme(next_uri.scheme)) {
                            return error.HttpsDowngradeRedirect;
                        }
                        cur_uri = next_uri;
                        active_buf = next_buf_idx;
                        hops += 1;
                        continue;
                    },
                }
            }

            const accept_enc: http.Client.Request.Headers.Value = switch (opts.accept_encoding) {
                .identity => .{ .override = "identity" },
                .allow_compressed => .default,
            };

            var req = try self.http_client.request(.GET, cur_uri, .{
                .redirect_behavior = .unhandled,
                .keep_alive = false,
                .headers = .{
                    .user_agent = .{ .override = user_agent },
                    .accept_encoding = accept_enc,
                },
                .extra_headers = extra_buf[0..extra_len],
            });
            defer req.deinit();
            // Always close the underlying socket on request exit (including
            // redirects, errors, and cancellations) so `req.deinit()` never
            // blocks discarding an unread body or parks a half-read socket.
            defer if (req.connection) |c| {
                c.closing = true;
            };

            try req.sendBodiless();
            var response = try req.receiveHead(&.{});

            if (isRedirectStatus(response.head.status)) {
                const raw_loc = response.head.location orelse return error.MissingRedirectLocation;
                if (hops >= opts.max_redirects) return error.TooManyRedirects;

                const next_buf_idx = 1 - active_buf;
                if (raw_loc.len > url_bufs[next_buf_idx].len) return error.RedirectLocationOversize;
                @memcpy(url_bufs[next_buf_idx][0..raw_loc.len], raw_loc);
                var aux_slice: []u8 = &url_bufs[next_buf_idx];
                const next_uri = cur_uri.resolveInPlace(raw_loc.len, &aux_slice) catch |err| switch (err) {
                    error.NoSpaceLeft => return error.RedirectLocationOversize,
                    else => return error.InvalidUrl,
                };
                if (!isHttpOrHttps(next_uri.scheme)) return error.UnsupportedUriScheme;
                if (started_https and !isHttpsScheme(next_uri.scheme)) {
                    return error.HttpsDowngradeRedirect;
                }

                // Mark connection closing before dropping `req` at loop end.
                if (req.connection) |c| c.closing = true;
                cur_uri = next_uri;
                active_buf = next_buf_idx;
                hops += 1;
                continue;
            }

            var meta: ResponseMeta = .{
                .status = response.head.status,
                .bytes_written = 0,
                .redirects_followed = hops,
            };
            errdefer meta.deinit(self.gpa);

            var host_tmp: [Io.net.HostName.max_len]u8 = undefined;
            if (Io.net.HostName.fromUri(cur_uri, &host_tmp)) |h| {
                const n = @min(h.bytes.len, meta.final_host_buf.len);
                @memcpy(meta.final_host_buf[0..n], h.bytes[0..n]);
                meta.final_host_len = n;
            } else |_| {}

            if (opts.capture_etag) {
                var it = response.head.iterateHeaders();
                while (it.next()) |hdr| {
                    if (std.ascii.eqlIgnoreCase(hdr.name, "etag")) {
                        meta.etag = try self.gpa.dupe(u8, hdr.value);
                        break;
                    }
                }
            }

            const expected_cl = response.head.content_length;
            const transfer_enc = response.head.transfer_encoding;
            const content_enc = response.head.content_encoding;

            var transfer_buf: [8192]u8 = undefined;
            var decompress_buf: []u8 = &.{};
            defer if (decompress_buf.len > 0) self.gpa.free(decompress_buf);

            var decompress: http.Decompress = undefined;
            const body_reader: *Io.Reader = if (content_enc == .identity)
                response.reader(&transfer_buf)
            else blk: {
                decompress_buf = switch (content_enc) {
                    .identity => &.{},
                    .zstd => try self.gpa.alloc(u8, std.compress.zstd.default_window_len),
                    .deflate, .gzip => try self.gpa.alloc(u8, std.compress.flate.max_window_len),
                    .compress => return error.UnsupportedCompressionMethod,
                };
                break :blk response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
            };

            var sink_buf: [8192]u8 = undefined;
            var sink_wrap = StreamSink.init(sink, &sink_buf, opts.max_bytes, opts.compute_sha256);
            _ = body_reader.streamRemaining(&sink_wrap.writer) catch |err| switch (err) {
                error.ReadFailed => {
                    if (req.connection) |c| c.closing = true;
                    return response.bodyErr() orelse error.ReadFailed;
                },
                error.WriteFailed => {
                    if (req.connection) |c| c.closing = true;
                    if (sink_wrap.too_large) return error.ResponseTooLarge;
                    return error.WriteFailed;
                },
            };
            sink_wrap.writer.flush() catch {
                if (req.connection) |c| c.closing = true;
                if (sink_wrap.too_large) return error.ResponseTooLarge;
                return error.WriteFailed;
            };

            // Zig's `contentLengthStream` lets `streamRemaining` finish quietly
            // when the underlying socket hits EOF before `Content-Length` bytes
            // arrive (`req.reader.state` stays `.body_remaining_content_length`).
            // Explicitly require `.ready` whenever a framing length/chunking was
            // declared so truncated bodies are never accepted.
            if (expected_cl != null or transfer_enc == .chunked) {
                if (req.reader.state != .ready) {
                    if (req.connection) |c| c.closing = true;
                    return error.TruncatedBody;
                }
                if (content_enc == .identity) {
                    if (expected_cl) |cl| {
                        if (sink_wrap.bytes_written != cl) {
                            if (req.connection) |c| c.closing = true;
                            return error.TruncatedBody;
                        }
                    }
                }
            }

            meta.bytes_written = sink_wrap.bytes_written;
            if (opts.compute_sha256) {
                var digest: [Sha256.digest_length]u8 = undefined;
                sink_wrap.hasher.final(&digest);
                meta.sha256 = digest;
            }
            return meta;
        }
    }

    pub const PutOptions = struct {
        url: []const u8,
        /// Request body bytes (sent with exact `Content-Length`).
        body: []const u8,
        content_type: []const u8 = "application/gzip",
        /// Canonical origin (`https://host` or `https://host:port`) that is
        /// allowed to receive `auth_bearer`.
        auth_origin: ?[]const u8 = null,
        /// Bearer token (raw secret, without `"Bearer "` prefix). Sent ONLY when
        /// the request URI is `https` and its exact origin matches `auth_origin`.
        auth_bearer: ?[]const u8 = null,
        /// Hard upper bound on response body bytes delivered to `sink`.
        max_response_bytes: u64 = 64 * 1024,
        /// Overall wall-clock timeout in milliseconds (`0` disables the timeout).
        timeout_ms: u64 = 60_000,
        /// Test-only escape hatch allowing bearer auth to a loopback `http://127.0.0.1:<port>`
        /// `LoopbackTestServer`. Comptime-eliminated (`void`) in non-test builds.
        test_allow_http_loopback_auth: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},
    };

    pub const PutError = GetError || error{
        RedirectNotAllowed,
        AuthOriginMismatch,
        InsecureAuthOrigin,
    };

    /// Perform an authenticated or unauthenticated HTTP(S) `PUT` with exact
    /// `Content-Length`, streaming the response body to `sink` (if non-null).
    ///
    /// Security invariants (doc 92 §8/§9):
    /// - Never follows redirects (any 3xx returns `error.RedirectNotAllowed`).
    /// - Refuses before connecting if `auth_bearer` is set and the request URI's
    ///   exact origin does not match `auth_origin` (`error.AuthOriginMismatch`)
    ///   or is not `https://` (`error.InsecureAuthOrigin`).
    pub fn putBytes(self: *Client, sink: ?*Io.Writer, opts: PutOptions) PutError!ResponseMeta {
        if (opts.timeout_ms == 0) {
            return self.putBytesInner(sink, opts);
        }

        const Outcome = union(enum) {
            done: PutError!ResponseMeta,
            timeout: void,
        };
        const Work = struct {
            fn run(c: *Client, s: ?*Io.Writer, o: PutOptions) PutError!ResponseMeta {
                return c.putBytesInner(s, o);
            }
            fn timer(io: Io, ms: u64) void {
                io.sleep(Io.Duration.fromMilliseconds(@intCast(ms)), .awake) catch {};
            }
        };

        var buf: [2]Outcome = undefined;
        var sel: Io.Select(Outcome) = .init(self.io, &buf);
        defer {
            while (sel.cancel()) |extra| {
                switch (extra) {
                    .done => |res| {
                        if (res) |meta_val| {
                            var m = meta_val;
                            m.deinit(self.gpa);
                        } else |_| {}
                    },
                    .timeout => {},
                }
            }
        }

        try sel.concurrent(.done, Work.run, .{ self, sink, opts });
        try sel.concurrent(.timeout, Work.timer, .{ self.io, opts.timeout_ms });

        return switch (try sel.await()) {
            .done => |res| res,
            .timeout => error.TimedOut,
        };
    }

    fn putBytesInner(self: *Client, sink: ?*Io.Writer, opts: PutOptions) PutError!ResponseMeta {
        const uri = Uri.parse(opts.url) catch return error.InvalidUrl;
        if (!isHttpOrHttps(uri.scheme)) return error.UnsupportedUriScheme;
        const cur_is_https = isHttpsScheme(uri.scheme);

        var auth_header_val: ?[]u8 = null;
        defer if (auth_header_val) |v| {
            std.crypto.secureZero(u8, v);
            self.gpa.free(v);
        };

        var extra_buf: [1]http.Header = undefined;
        var extra_len: usize = 0;

        if (opts.auth_bearer) |tok| {
            const expected_origin = opts.auth_origin orelse return error.AuthOriginMismatch;
            if (!uriMatchesExactOrigin(uri, expected_origin)) {
                return error.AuthOriginMismatch;
            }
            if (!cur_is_https) {
                const allow_loopback = if (comptime builtin.is_test)
                    opts.test_allow_http_loopback_auth and isLoopbackIpv4Uri(uri)
                else
                    false;
                if (!allow_loopback) return error.InsecureAuthOrigin;
            }
            auth_header_val = try std.fmt.allocPrint(self.gpa, "Bearer {s}", .{tok});
            extra_buf[extra_len] = .{ .name = "authorization", .value = auth_header_val.? };
            extra_len += 1;
        }

        if (cur_is_https and self.http_client.https_proxy != null) {
            return self.doHttpsPutViaProxy(uri, extra_buf[0..extra_len], opts, sink);
        }

        var req = try self.http_client.request(.PUT, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .accept_encoding = .{ .override = "identity" },
                .content_type = .{ .override = opts.content_type },
            },
            .extra_headers = extra_buf[0..extra_len],
        });
        defer req.deinit();
        defer if (req.connection) |c| {
            c.closing = true;
        };

        req.transfer_encoding = .{ .content_length = opts.body.len };
        var send_buf: [8192]u8 = undefined;
        var bw = try req.sendBodyUnflushed(&send_buf);
        if (opts.body.len > 0) {
            try bw.writer.writeAll(opts.body);
        }
        try bw.end();
        try req.connection.?.flush();

        var response = try req.receiveHead(&.{});
        if (isRedirectStatus(response.head.status)) {
            if (req.connection) |c| c.closing = true;
            return error.RedirectNotAllowed;
        }

        var meta: ResponseMeta = .{
            .status = response.head.status,
            .bytes_written = 0,
            .redirects_followed = 0,
        };
        errdefer meta.deinit(self.gpa);

        var host_tmp: [Io.net.HostName.max_len]u8 = undefined;
        if (Io.net.HostName.fromUri(uri, &host_tmp)) |h| {
            const n = @min(h.bytes.len, meta.final_host_buf.len);
            @memcpy(meta.final_host_buf[0..n], h.bytes[0..n]);
            meta.final_host_len = n;
        } else |_| {}

        if (response.head.status == .no_content or response.head.status == .not_modified) {
            return meta;
        }

        const expected_cl = response.head.content_length;
        const transfer_enc = response.head.transfer_encoding;
        const content_enc = response.head.content_encoding;

        var transfer_buf: [8192]u8 = undefined;
        var decompress_buf: []u8 = &.{};
        defer if (decompress_buf.len > 0) self.gpa.free(decompress_buf);

        var decompress: http.Decompress = undefined;
        const body_reader: *Io.Reader = if (content_enc == .identity)
            response.reader(&transfer_buf)
        else blk: {
            decompress_buf = switch (content_enc) {
                .identity => &.{},
                .zstd => try self.gpa.alloc(u8, std.compress.zstd.default_window_len),
                .deflate, .gzip => try self.gpa.alloc(u8, std.compress.flate.max_window_len),
                .compress => return error.UnsupportedCompressionMethod,
            };
            break :blk response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);
        };

        var sink_buf: [8192]u8 = undefined;
        var sink_wrap = StreamSink.init(sink, &sink_buf, opts.max_response_bytes, false);
        _ = body_reader.streamRemaining(&sink_wrap.writer) catch |err| switch (err) {
            error.ReadFailed => {
                if (req.connection) |c| c.closing = true;
                return response.bodyErr() orelse error.ReadFailed;
            },
            error.WriteFailed => {
                if (req.connection) |c| c.closing = true;
                if (sink_wrap.too_large) return error.ResponseTooLarge;
                return error.WriteFailed;
            },
        };
        sink_wrap.writer.flush() catch {
            if (req.connection) |c| c.closing = true;
            if (sink_wrap.too_large) return error.ResponseTooLarge;
            return error.WriteFailed;
        };

        if (expected_cl != null or transfer_enc == .chunked) {
            if (req.reader.state != .ready) {
                if (req.connection) |c| c.closing = true;
                return error.TruncatedBody;
            }
            if (content_enc == .identity) {
                if (expected_cl) |cl| {
                    if (sink_wrap.bytes_written != cl) {
                        if (req.connection) |c| c.closing = true;
                        return error.TruncatedBody;
                    }
                }
            }
        }

        meta.bytes_written = sink_wrap.bytes_written;
        return meta;
    }

    fn doHttpsPutViaProxy(
        self: *Client,
        cur_uri: Uri,
        extra_headers: []const http.Header,
        opts: PutOptions,
        sink: ?*Io.Writer,
    ) PutError!ResponseMeta {
        const proxy = self.http_client.https_proxy orelse return error.ProxyConnectFailed;
        if (proxy.protocol != .plain) return error.ProxyConnectFailed;

        try self.ensureCaBundleLoaded();

        var target_host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const target_host = Io.net.HostName.fromUri(cur_uri, &target_host_buf) catch return error.InvalidUrl;
        const target_port: u16 = cur_uri.port orelse 443;

        const stream = proxy.host.connect(self.io, proxy.port, .{ .mode = .stream }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.ProxyConnectFailed,
        };
        defer stream.close(self.io);

        const tls_min = std.crypto.tls.Client.min_buffer_len;
        const socket_read_buf = try self.gpa.alloc(u8, tls_min);
        defer self.gpa.free(socket_read_buf);
        const socket_write_buf = try self.gpa.alloc(u8, tls_min);
        defer self.gpa.free(socket_write_buf);
        const tls_read_buf = try self.gpa.alloc(u8, tls_min + 16384);
        defer self.gpa.free(tls_read_buf);
        const tls_write_buf = try self.gpa.alloc(u8, tls_min);
        defer self.gpa.free(tls_write_buf);

        var sr = stream.reader(self.io, socket_read_buf);
        var sw = stream.writer(self.io, socket_write_buf);

        sw.interface.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{
            target_host.bytes, target_port, target_host.bytes, target_port,
        }) catch return error.ProxyConnectFailed;
        if (proxy.authorization) |pauth| {
            sw.interface.print("Proxy-Authorization: {s}\r\n", .{pauth}) catch return error.ProxyConnectFailed;
        }
        sw.interface.writeAll("\r\n") catch return error.ProxyConnectFailed;
        sw.interface.flush() catch return error.ProxyConnectFailed;

        var proxy_hr: http.Reader = .{
            .in = &sr.interface,
            .interface = undefined,
            .state = .ready,
            .max_head_len = 8192,
        };
        const proxy_head_bytes = proxy_hr.receiveHead() catch return error.ProxyConnectFailed;
        const proxy_head = http.Client.Response.Head.parse(proxy_head_bytes) catch return error.ProxyConnectFailed;
        if (proxy_head.status != .ok) return error.ProxyConnectFailed;

        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        self.io.random(&entropy);

        var tls_client = std.crypto.tls.Client.init(&sr.interface, &sw.interface, .{
            .host = .{ .explicit = target_host.bytes },
            .ca = .{
                .bundle = .{
                    .gpa = self.gpa,
                    .io = self.io,
                    .lock = &self.http_client.ca_bundle_lock,
                    .bundle = &self.http_client.ca_bundle,
                },
            },
            .read_buffer = tls_read_buf,
            .write_buffer = tls_write_buf,
            .entropy = &entropy,
            .realtime_now = self.http_client.now.?,
            .allow_truncation_attacks = false,
        }) catch return error.TlsInitializationFailed;
        defer {
            tls_client.end() catch {};
            sw.interface.flush() catch {};
        }

        const raw_path = switch (cur_uri.path) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        const req_path = if (raw_path.len == 0) "/" else raw_path;
        try tls_client.writer.writeAll("PUT ");
        try tls_client.writer.writeAll(req_path);
        if (cur_uri.query) |q| {
            const q_str = switch (q) {
                .raw => |s| s,
                .percent_encoded => |s| s,
            };
            try tls_client.writer.writeByte('?');
            try tls_client.writer.writeAll(q_str);
        }
        try tls_client.writer.writeAll(" HTTP/1.1\r\n");
        if (target_port == 443) {
            try tls_client.writer.print("Host: {s}\r\n", .{target_host.bytes});
        } else {
            try tls_client.writer.print("Host: {s}:{d}\r\n", .{ target_host.bytes, target_port });
        }
        try tls_client.writer.print("User-Agent: {s}\r\n", .{user_agent});
        try tls_client.writer.writeAll("Accept-Encoding: identity\r\n");
        try tls_client.writer.print("Content-Type: {s}\r\n", .{opts.content_type});
        try tls_client.writer.print("Content-Length: {d}\r\n", .{opts.body.len});
        for (extra_headers) |hdr| {
            try tls_client.writer.print("{s}: {s}\r\n", .{ hdr.name, hdr.value });
        }
        try tls_client.writer.writeAll("Connection: close\r\n\r\n");
        if (opts.body.len > 0) {
            try tls_client.writer.writeAll(opts.body);
        }
        try tls_client.writer.flush();
        try sw.interface.flush();

        var http_hr: http.Reader = .{
            .in = &tls_client.reader,
            .interface = undefined,
            .state = .ready,
            .max_head_len = 16384,
        };
        const head_bytes = try http_hr.receiveHead();
        const head = try http.Client.Response.Head.parse(head_bytes);
        if (isRedirectStatus(head.status)) return error.RedirectNotAllowed;

        var meta: ResponseMeta = .{
            .status = head.status,
            .bytes_written = 0,
            .redirects_followed = 0,
        };
        errdefer meta.deinit(self.gpa);

        const hn = @min(target_host.bytes.len, meta.final_host_buf.len);
        @memcpy(meta.final_host_buf[0..hn], target_host.bytes[0..hn]);
        meta.final_host_len = hn;

        if (head.status == .not_modified or head.status == .no_content) {
            return meta;
        }

        const expected_cl = head.content_length;
        const transfer_enc = head.transfer_encoding;
        const content_enc = head.content_encoding;

        var transfer_buf: [8192]u8 = undefined;
        var decompress_buf: []u8 = &.{};
        defer if (decompress_buf.len > 0) self.gpa.free(decompress_buf);

        var decompress: http.Decompress = undefined;
        const body_reader: *Io.Reader = if (content_enc == .identity)
            http_hr.bodyReader(&transfer_buf, transfer_enc, expected_cl)
        else blk: {
            decompress_buf = switch (content_enc) {
                .identity => &.{},
                .zstd => try self.gpa.alloc(u8, std.compress.zstd.default_window_len),
                .deflate, .gzip => try self.gpa.alloc(u8, std.compress.flate.max_window_len),
                .compress => return error.UnsupportedCompressionMethod,
            };
            break :blk http_hr.bodyReaderDecompressing(
                &transfer_buf,
                transfer_enc,
                expected_cl,
                content_enc,
                &decompress,
                decompress_buf,
            );
        };

        var sink_buf: [8192]u8 = undefined;
        var sink_wrap = StreamSink.init(sink, &sink_buf, opts.max_response_bytes, false);
        _ = body_reader.streamRemaining(&sink_wrap.writer) catch |err| switch (err) {
            error.ReadFailed => return http_hr.body_err orelse error.ReadFailed,
            error.WriteFailed => {
                if (sink_wrap.too_large) return error.ResponseTooLarge;
                return error.WriteFailed;
            },
        };
        sink_wrap.writer.flush() catch {
            if (sink_wrap.too_large) return error.ResponseTooLarge;
            return error.WriteFailed;
        };

        if (expected_cl != null or transfer_enc == .chunked) {
            if (http_hr.state != .ready) return error.TruncatedBody;
            if (content_enc == .identity) {
                if (expected_cl) |cl| {
                    if (sink_wrap.bytes_written != cl) return error.TruncatedBody;
                }
            }
        }

        meta.bytes_written = sink_wrap.bytes_written;
        return meta;
    }

    const ProxyHopOutcome = union(enum) {
        done: ResponseMeta,
        redirect: []u8,
    };

    fn ensureCaBundleLoaded(self: *Client) GetError!void {
        {
            try self.http_client.ca_bundle_lock.lockShared(self.io);
            defer self.http_client.ca_bundle_lock.unlockShared(self.io);
            if (self.http_client.now != null) return;
        }
        var bundle: std.crypto.Certificate.Bundle = .empty;
        defer bundle.deinit(self.gpa);
        const now = Io.Clock.real.now(self.io);
        bundle.rescan(self.gpa, self.io, now) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.CertificateBundleLoadFailure,
        };
        try self.http_client.ca_bundle_lock.lock(self.io);
        defer self.http_client.ca_bundle_lock.unlock(self.io);
        self.http_client.now = now;
        std.mem.swap(std.crypto.Certificate.Bundle, &self.http_client.ca_bundle, &bundle);
    }

    /// Perform one HTTPS GET hop through `self.http_client.https_proxy` using
    /// HTTP `CONNECT` followed by an in-place `std.crypto.tls.Client` handshake
    /// verifying the target host's certificate. Any CONNECT or TLS failure
    /// returns an error immediately and never falls back to plaintext.
    fn doHttpsViaProxy(
        self: *Client,
        cur_uri: Uri,
        extra_headers: []const http.Header,
        opts: GetOptions,
        sink: ?*Io.Writer,
        hops: u8,
    ) GetError!ProxyHopOutcome {
        const proxy = self.http_client.https_proxy orelse return error.ProxyConnectFailed;
        if (proxy.protocol != .plain) return error.ProxyConnectFailed;

        try self.ensureCaBundleLoaded();

        var target_host_buf: [Io.net.HostName.max_len]u8 = undefined;
        const target_host = Io.net.HostName.fromUri(cur_uri, &target_host_buf) catch return error.InvalidUrl;
        const target_port: u16 = cur_uri.port orelse 443;

        const stream = proxy.host.connect(self.io, proxy.port, .{ .mode = .stream }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.ProxyConnectFailed,
        };
        defer stream.close(self.io);

        const tls_min = std.crypto.tls.Client.min_buffer_len;
        const socket_read_buf = try self.gpa.alloc(u8, tls_min);
        defer self.gpa.free(socket_read_buf);
        const socket_write_buf = try self.gpa.alloc(u8, tls_min);
        defer self.gpa.free(socket_write_buf);
        const tls_read_buf = try self.gpa.alloc(u8, tls_min + 16384);
        defer self.gpa.free(tls_read_buf);
        const tls_write_buf = try self.gpa.alloc(u8, tls_min);
        defer self.gpa.free(tls_write_buf);

        var sr = stream.reader(self.io, socket_read_buf);
        var sw = stream.writer(self.io, socket_write_buf);

        // 1. Establish TCP tunnel via HTTP CONNECT.
        sw.interface.print("CONNECT {s}:{d} HTTP/1.1\r\nHost: {s}:{d}\r\n", .{
            target_host.bytes, target_port, target_host.bytes, target_port,
        }) catch return error.ProxyConnectFailed;
        if (proxy.authorization) |pauth| {
            sw.interface.print("Proxy-Authorization: {s}\r\n", .{pauth}) catch return error.ProxyConnectFailed;
        }
        sw.interface.writeAll("\r\n") catch return error.ProxyConnectFailed;
        sw.interface.flush() catch return error.ProxyConnectFailed;

        var proxy_hr: http.Reader = .{
            .in = &sr.interface,
            .interface = undefined,
            .state = .ready,
            .max_head_len = 8192,
        };
        const proxy_head_bytes = proxy_hr.receiveHead() catch return error.ProxyConnectFailed;
        const proxy_head = http.Client.Response.Head.parse(proxy_head_bytes) catch return error.ProxyConnectFailed;
        if (proxy_head.status != .ok) return error.ProxyConnectFailed;

        // 2. Upgrade the tunnelled TCP stream to TLS, verifying the target host's
        //    certificate against `ca_bundle`. Zero HTTP request bytes or tokens
        //    are sent before the TLS handshake completes.
        var entropy: [std.crypto.tls.Client.Options.entropy_len]u8 = undefined;
        self.io.random(&entropy);

        var tls_client = std.crypto.tls.Client.init(&sr.interface, &sw.interface, .{
            .host = .{ .explicit = target_host.bytes },
            .ca = .{
                .bundle = .{
                    .gpa = self.gpa,
                    .io = self.io,
                    .lock = &self.http_client.ca_bundle_lock,
                    .bundle = &self.http_client.ca_bundle,
                },
            },
            .read_buffer = tls_read_buf,
            .write_buffer = tls_write_buf,
            .entropy = &entropy,
            .realtime_now = self.http_client.now.?,
            .allow_truncation_attacks = false,
        }) catch return error.TlsInitializationFailed;
        defer {
            tls_client.end() catch {};
            sw.interface.flush() catch {};
        }

        // 3. Send the HTTP/1.1 GET request inside the encrypted TLS channel.
        const raw_path = switch (cur_uri.path) {
            .raw => |s| s,
            .percent_encoded => |s| s,
        };
        const req_path = if (raw_path.len == 0) "/" else raw_path;
        try tls_client.writer.writeAll("GET ");
        try tls_client.writer.writeAll(req_path);
        if (cur_uri.query) |q| {
            const q_str = switch (q) {
                .raw => |s| s,
                .percent_encoded => |s| s,
            };
            try tls_client.writer.writeByte('?');
            try tls_client.writer.writeAll(q_str);
        }
        try tls_client.writer.writeAll(" HTTP/1.1\r\n");

        if (target_port == 443) {
            try tls_client.writer.print("Host: {s}\r\n", .{target_host.bytes});
        } else {
            try tls_client.writer.print("Host: {s}:{d}\r\n", .{ target_host.bytes, target_port });
        }
        try tls_client.writer.print("User-Agent: {s}\r\n", .{user_agent});
        switch (opts.accept_encoding) {
            .identity => try tls_client.writer.writeAll("Accept-Encoding: identity\r\n"),
            .allow_compressed => try tls_client.writer.writeAll("Accept-Encoding: gzip, deflate\r\n"),
        }
        for (extra_headers) |hdr| {
            try tls_client.writer.print("{s}: {s}\r\n", .{ hdr.name, hdr.value });
        }
        try tls_client.writer.writeAll("Connection: close\r\n\r\n");
        try tls_client.writer.flush();
        try sw.interface.flush();

        // 4. Receive and validate the HTTP/1.1 response head & body over TLS.
        var http_hr: http.Reader = .{
            .in = &tls_client.reader,
            .interface = undefined,
            .state = .ready,
            .max_head_len = 16384,
        };
        const head_bytes = try http_hr.receiveHead();
        const head = try http.Client.Response.Head.parse(head_bytes);

        if (isRedirectStatus(head.status)) {
            const loc = head.location orelse return error.MissingRedirectLocation;
            return .{ .redirect = try self.gpa.dupe(u8, loc) };
        }

        var meta: ResponseMeta = .{
            .status = head.status,
            .bytes_written = 0,
            .redirects_followed = hops,
        };
        errdefer meta.deinit(self.gpa);

        const hn = @min(target_host.bytes.len, meta.final_host_buf.len);
        @memcpy(meta.final_host_buf[0..hn], target_host.bytes[0..hn]);
        meta.final_host_len = hn;

        if (opts.capture_etag) {
            var it = head.iterateHeaders();
            while (it.next()) |hdr| {
                if (std.ascii.eqlIgnoreCase(hdr.name, "etag")) {
                    meta.etag = try self.gpa.dupe(u8, hdr.value);
                    break;
                }
            }
        }

        // 304 Not Modified / 204 No Content carry no body.
        if (head.status == .not_modified or head.status == .no_content) {
            return .{ .done = meta };
        }

        const expected_cl = head.content_length;
        const transfer_enc = head.transfer_encoding;
        const content_enc = head.content_encoding;

        var transfer_buf: [8192]u8 = undefined;
        var decompress_buf: []u8 = &.{};
        defer if (decompress_buf.len > 0) self.gpa.free(decompress_buf);

        var decompress: http.Decompress = undefined;
        const body_reader: *Io.Reader = if (content_enc == .identity)
            http_hr.bodyReader(&transfer_buf, transfer_enc, expected_cl)
        else blk: {
            decompress_buf = switch (content_enc) {
                .identity => &.{},
                .zstd => try self.gpa.alloc(u8, std.compress.zstd.default_window_len),
                .deflate, .gzip => try self.gpa.alloc(u8, std.compress.flate.max_window_len),
                .compress => return error.UnsupportedCompressionMethod,
            };
            break :blk http_hr.bodyReaderDecompressing(
                &transfer_buf,
                transfer_enc,
                expected_cl,
                content_enc,
                &decompress,
                decompress_buf,
            );
        };

        var sink_buf: [8192]u8 = undefined;
        var sink_wrap = StreamSink.init(sink, &sink_buf, opts.max_bytes, opts.compute_sha256);
        _ = body_reader.streamRemaining(&sink_wrap.writer) catch |err| switch (err) {
            error.ReadFailed => return http_hr.body_err orelse error.ReadFailed,
            error.WriteFailed => {
                if (sink_wrap.too_large) return error.ResponseTooLarge;
                return error.WriteFailed;
            },
        };
        sink_wrap.writer.flush() catch {
            if (sink_wrap.too_large) return error.ResponseTooLarge;
            return error.WriteFailed;
        };

        if (expected_cl != null or transfer_enc == .chunked) {
            if (http_hr.state != .ready) return error.TruncatedBody;
            if (content_enc == .identity) {
                if (expected_cl) |cl| {
                    if (sink_wrap.bytes_written != cl) return error.TruncatedBody;
                }
            }
        }

        meta.bytes_written = sink_wrap.bytes_written;
        if (opts.compute_sha256) {
            var digest: [Sha256.digest_length]u8 = undefined;
            sink_wrap.hasher.final(&digest);
            meta.sha256 = digest;
        }
        return .{ .done = meta };
    }
};

const StreamSink = struct {
    downstream: ?*Io.Writer,
    max_bytes: u64,
    bytes_written: u64 = 0,
    compute_hash: bool,
    hasher: Sha256 = Sha256.init(.{}),
    too_large: bool = false,
    writer: Io.Writer,

    fn init(downstream: ?*Io.Writer, buf: []u8, max_bytes: u64, compute_hash: bool) StreamSink {
        return .{
            .downstream = downstream,
            .max_bytes = max_bytes,
            .compute_hash = compute_hash,
            .writer = .{
                .vtable = &.{ .drain = drain },
                .buffer = buf,
            },
        };
    }

    fn feedSlice(self: *StreamSink, slice: []const u8) Io.Writer.Error!void {
        if (slice.len == 0) return;
        const next_total = std.math.add(u64, self.bytes_written, slice.len) catch {
            self.too_large = true;
            return error.WriteFailed;
        };
        if (next_total > self.max_bytes) {
            self.too_large = true;
            return error.WriteFailed;
        }
        if (self.compute_hash) {
            self.hasher.update(slice);
        }
        if (self.downstream) |d| {
            try d.writeAll(slice);
        }
        self.bytes_written = next_total;
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *StreamSink = @alignCast(@fieldParentPtr("writer", w));
        var consumed: usize = 0;
        if (w.end > 0) {
            try self.feedSlice(w.buffer[0..w.end]);
            w.end = 0;
        }
        if (data.len == 0) return 0;
        for (data[0 .. data.len - 1]) |s| {
            try self.feedSlice(s);
            consumed += s.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.feedSlice(last);
            consumed += last.len;
        }
        return consumed;
    }
};

pub fn sha256Hex(digest: [Sha256.digest_length]u8) [64]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

fn isHttpsScheme(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "https");
}

fn isHttpOrHttps(scheme: []const u8) bool {
    return std.ascii.eqlIgnoreCase(scheme, "https") or std.ascii.eqlIgnoreCase(scheme, "http");
}

fn isRedirectStatus(status: http.Status) bool {
    return switch (status) {
        .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => true,
        else => false,
    };
}

/// Exact origin match: same scheme (case-insensitive), same host
/// (case-insensitive), and same effective port (443 for https, 80 for http).
pub fn uriMatchesExactOrigin(uri: Uri, canonical_origin: []const u8) bool {
    const origin_uri = Uri.parse(canonical_origin) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, origin_uri.scheme)) return false;

    const uri_default: u16 = if (isHttpsScheme(uri.scheme)) 443 else 80;
    const orig_default: u16 = if (isHttpsScheme(origin_uri.scheme)) 443 else 80;
    if ((uri.port orelse uri_default) != (origin_uri.port orelse orig_default)) return false;

    var buf_a: [Io.net.HostName.max_len]u8 = undefined;
    var buf_b: [Io.net.HostName.max_len]u8 = undefined;
    const host_a = Io.net.HostName.fromUri(uri, &buf_a) catch return false;
    const host_b = Io.net.HostName.fromUri(origin_uri, &buf_b) catch return false;
    return host_a.eql(host_b);
}

// ---------------------------------------------------------------------------
// Multi-connection loopback HTTP/1.1 test server (for registry & CLI tests)
// Confined here so `std.Io.net` stays inside `pkg_http.zig` (Rule Z-2).
// ---------------------------------------------------------------------------

fn isLoopbackIpv4Uri(uri: Uri) bool {
    var buf: [Io.net.HostName.max_len]u8 = undefined;
    const h = Io.net.HostName.fromUri(uri, &buf) catch return false;
    return std.mem.eql(u8, h.bytes, "127.0.0.1");
}

pub const TestRequest = struct {
    method: []const u8,
    target: []const u8,
    if_none_match: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    accept_encoding: ?[]const u8 = null,
    user_agent: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    body: []const u8 = "",
};

pub const TestResponse = struct {
    status_line: []const u8 = "200 OK",
    etag: ?[]const u8 = null,
    content_type: []const u8 = "application/octet-stream",
    content_encoding: ?[]const u8 = null,
    location: ?[]const u8 = null,
    body: []const u8 = "",
    /// If true, `LoopbackTestServer` frees `body` with its `gpa` after writing.
    owned_body: bool = false,
};

pub const LoopbackTestServer = struct {
    pub const HandlerFn = *const fn (ctx: *anyopaque, gpa: Allocator, req: TestRequest) TestResponse;

    gpa: Allocator,
    io: Io,
    server: Io.net.Server,
    port: u16,
    ctx: *anyopaque,
    handler: HandlerFn,
    stop_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    accept_thread: ?std.Thread = null,
    requests_served: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    active_handlers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    max_active_handlers: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn start(gpa: Allocator, io: Io, ctx: *anyopaque, handler: HandlerFn) !*LoopbackTestServer {
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        var srv = try addr.listen(io, .{ .reuse_address = true, .kernel_backlog = 128 });
        errdefer srv.deinit(io);
        const port = srv.socket.address.getPort();

        const self = try gpa.create(LoopbackTestServer);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .server = srv,
            .port = port,
            .ctx = ctx,
            .handler = handler,
        };
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
        return self;
    }

    pub fn originAlloc(self: *const LoopbackTestServer, gpa: Allocator) Allocator.Error![]u8 {
        return std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{self.port});
    }

    pub fn stop(self: *LoopbackTestServer) void {
        self.stop_flag.store(true, .release);
        // Unblock `accept()` with a quick loopback wake-up connection.
        if (Io.net.IpAddress.parse("127.0.0.1", self.port)) |addr| {
            if (addr.connect(self.io, .{ .mode = .stream })) |st| {
                st.close(self.io);
            } else |_| {}
        } else |_| {}
        if (self.accept_thread) |t| {
            t.join();
            self.accept_thread = null;
        }
        self.server.deinit(self.io);
        self.gpa.destroy(self);
    }

    const WorkerSlot = struct {
        thread: ?std.Thread = null,
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    };

    fn handleConnSlot(self: *LoopbackTestServer, stream: Io.net.Stream, slot: *WorkerSlot) void {
        defer slot.done.store(true, .release);
        self.handleConn(stream);
    }

    fn acceptLoop(self: *LoopbackTestServer) void {
        var slots: [32]WorkerSlot = @splat(.{});
        defer {
            for (&slots) |*s| {
                if (s.thread) |t| {
                    t.join();
                    s.thread = null;
                }
            }
        }

        while (!self.stop_flag.load(.acquire)) {
            const stream = self.server.accept(self.io) catch break;
            if (self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            // Reap finished worker threads so thousands of requests never accumulate stacks.
            var free_slot: ?*WorkerSlot = null;
            for (&slots) |*s| {
                if (s.thread) |t| {
                    if (s.done.load(.acquire)) {
                        t.join();
                        s.thread = null;
                    }
                }
                if (s.thread == null and free_slot == null) {
                    free_slot = s;
                }
            }
            if (free_slot) |s| {
                s.done.store(false, .release);
                if (std.Thread.spawn(.{}, handleConnSlot, .{ self, stream, s })) |t| {
                    s.thread = t;
                } else |_| {
                    self.handleConn(stream);
                }
            } else {
                // All 32 slots busy: wait for slot 0 to finish, then reuse it.
                slots[0].thread.?.join();
                slots[0].thread = null;
                slots[0].done.store(false, .release);
                if (std.Thread.spawn(.{}, handleConnSlot, .{ self, stream, &slots[0] })) |t| {
                    slots[0].thread = t;
                } else |_| {
                    self.handleConn(stream);
                }
            }
        }
    }

    fn handleConn(self: *LoopbackTestServer, stream: Io.net.Stream) void {
        defer stream.close(self.io);
        const cur = self.active_handlers.fetchAdd(1, .acq_rel) + 1;
        defer _ = self.active_handlers.fetchSub(1, .acq_rel);
        var prev_max = self.max_active_handlers.load(.monotonic);
        while (cur > prev_max) {
            if (self.max_active_handlers.cmpxchgWeak(prev_max, cur, .monotonic, .monotonic)) |p| {
                prev_max = p;
            } else break;
        }

        var rbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var wbuf: [8192]u8 = undefined;
        var sw = stream.writer(self.io, &wbuf);

        var req_raw: [8192]u8 = undefined;
        var total: usize = 0;
        while (total < req_raw.len) {
            const avail = sr.interface.peekGreedy(1) catch return;
            const take = @min(avail.len, req_raw.len - total);
            @memcpy(req_raw[total .. total + take], avail[0..take]);
            sr.interface.toss(take);
            total += take;
            if (std.mem.indexOf(u8, req_raw[0..total], "\r\n\r\n") != null) break;
        }
        const head_end = std.mem.indexOf(u8, req_raw[0..total], "\r\n\r\n") orelse return;
        const head_slice = req_raw[0..head_end];

        var lines = std.mem.splitSequence(u8, head_slice, "\r\n");
        const first = lines.first();
        var parts = std.mem.splitScalar(u8, first, ' ');
        const method = parts.next() orelse return;
        const target = parts.next() orelse return;

        var req: TestRequest = .{ .method = method, .target = target };
        var content_length: usize = 0;
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "if-none-match")) {
                req.if_none_match = val;
            } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
                req.authorization = val;
            } else if (std.ascii.eqlIgnoreCase(name, "accept-encoding")) {
                req.accept_encoding = val;
            } else if (std.ascii.eqlIgnoreCase(name, "user-agent")) {
                req.user_agent = val;
            } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                req.content_type = val;
            } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                content_length = std.fmt.parseInt(usize, val, 10) catch 0;
            }
        }

        var body_owned: ?[]u8 = null;
        defer if (body_owned) |b| self.gpa.free(b);
        if (content_length > 0) {
            if (content_length > 8 * 1024 * 1024) return;
            const buf = self.gpa.alloc(u8, content_length) catch return;
            body_owned = buf;
            const body_start = head_end + 4;
            const already = @min(total - body_start, content_length);
            if (already > 0) {
                @memcpy(buf[0..already], req_raw[body_start .. body_start + already]);
            }
            var filled: usize = already;
            while (filled < content_length) {
                const n = sr.interface.readSliceShort(buf[filled..]) catch return;
                if (n == 0) return;
                filled += n;
            }
            req.body = buf;
        }

        _ = self.requests_served.fetchAdd(1, .monotonic);
        const resp = self.handler(self.ctx, self.gpa, req);
        defer if (resp.owned_body) self.gpa.free(resp.body);

        sw.interface.print("HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n", .{
            resp.status_line, resp.content_type, resp.body.len,
        }) catch return;
        if (resp.etag) |e| {
            sw.interface.print("ETag: {s}\r\n", .{e}) catch return;
        }
        if (resp.content_encoding) |ce| {
            sw.interface.print("Content-Encoding: {s}\r\n", .{ce}) catch return;
        }
        if (resp.location) |loc| {
            sw.interface.print("Location: {s}\r\n", .{loc}) catch return;
        }
        sw.interface.writeAll("Connection: close\r\n\r\n") catch return;
        if (resp.body.len > 0) {
            sw.interface.writeAll(resp.body) catch return;
        }
        sw.interface.flush() catch {};
    }
};
