//! CLI-only registry client: ETag-cached index fetching, streaming archive
//! download into the §7 package cache, and bounded-concurrency batch installs
//! (doc 92 §6, §7, §8, §12).
//!
//! All network calls go through `src/pkg_http.zig` (Rule Z-2); neither the VM
//! core nor `libmahina` nor wasm imports this file.

const std = @import("std");
const builtin = @import("builtin");
const mahina = @import("mahina");
const pkg_http = @import("pkg_http.zig");

const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

const pkg = mahina.pkg;
const archive = pkg.archive;
const cache = pkg.cache;
const credentials = pkg.credentials;
const index_mod = pkg.index;
const manifest = pkg.manifest;
const select = pkg.select;
const pkg_resolve = mahina.pkg_resolve;

/// Maximum concurrent in-flight index/archive fetches (doc 92 §12).
pub const max_concurrency: usize = 16;

/// Maximum decompressed NDJSON index size accepted from a registry (32 MiB).
pub const max_index_bytes: u64 = 32 * 1024 * 1024;

/// Countable network & concurrency telemetry for §12 scale tests (Rule #22).
pub const FetchStats = struct {
    index_requests: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    index_304_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    archive_downloads: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    archive_cache_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    bytes_downloaded: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    in_flight: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    max_concurrent: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn enterInFlight(self: *FetchStats) void {
        const cur = self.in_flight.fetchAdd(1, .acq_rel) + 1;
        var prev = self.max_concurrent.load(.monotonic);
        while (cur > prev) {
            if (self.max_concurrent.cmpxchgWeak(prev, cur, .monotonic, .monotonic)) |p| {
                prev = p;
            } else break;
        }
    }

    fn leaveInFlight(self: *FetchStats) void {
        _ = self.in_flight.fetchSub(1, .acq_rel);
    }
};

pub const FetchError = error{
    PackageNotFound,
    VersionNotFound,
    Unauthorized,
    UnexpectedHttpStatus,
    HashMismatch,
    InvalidIndex,
    HttpFailed,
    CacheFailed,
} || cache.InstallError;

/// Optional transport-level origin rewrite for local integration tests (maps
/// logical registry origin like `"https://gothab.io"` to a loopback server
/// while preserving logical origins in manifests, lockfiles, and cache keys).
pub const OriginRewrite = struct {
    from: []const u8,
    to: []const u8,
};

pub const Options = struct {
    pkg_cache_root: []const u8,
    index_cache_root: ?[]const u8 = null,
    http_opts: pkg_http.InitOptions = .{},
    creds: *const credentials.Store,
    stats: ?*FetchStats = null,
    origin_rewrite: ?OriginRewrite = null,
    timeout_ms: u64 = 30_000,
    max_workers: usize = max_concurrency,
};

pub const Registry = struct {
    gpa: Allocator,
    io: Io,
    opts: Options,
    /// Reusable HTTP client for sequential index fetches (avoids reloading CA
    /// bundle / proxy configuration on every package index request).
    index_client: ?pkg_http.Client = null,
    /// In-memory index cache for the lifetime of this `Registry` instance
    /// (ensures `select` never fetches the same `(origin, ns/name)` twice).
    loaded_indexes: std.StringHashMapUnmanaged(index_mod.OwnedIndex) = .empty,
    /// Formatted error messages owned across `IndexProvider.fetch` calls.
    err_arena: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, io: Io, opts: Options) Registry {
        return .{
            .gpa = gpa,
            .io = io,
            .opts = opts,
            .err_arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *Registry) void {
        if (self.index_client) |*c| c.deinit();
        var it = self.loaded_indexes.iterator();
        while (it.next()) |e| {
            self.gpa.free(e.key_ptr.*);
            e.value_ptr.deinit();
        }
        self.loaded_indexes.deinit(self.gpa);
        self.err_arena.deinit();
        self.* = undefined;
    }

    fn transportOrigin(self: *const Registry, origin: []const u8) []const u8 {
        if (self.opts.origin_rewrite) |rw| {
            if (std.mem.eql(u8, origin, rw.from)) return rw.to;
        }
        return origin;
    }

    /// Return a `select.IndexProvider` backed by this `Registry`.
    pub fn indexProvider(self: *Registry) select.IndexProvider {
        return .{
            .ctx = self,
            .fetch = providerFetch,
        };
    }

    fn providerFetch(
        ctx: ?*anyopaque,
        _: Allocator,
        origin: []const u8,
        id: manifest.PackageId,
    ) Allocator.Error!select.FetchResult {
        const self: *Registry = @ptrCast(@alignCast(ctx.?));
        const idx = self.getOrFetchIndex(origin, id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PackageNotFound => return .not_found,
            else => {
                const msg = try std.fmt.allocPrint(
                    self.err_arena.allocator(),
                    "failed to fetch index for {s}/{s} from {s}: {s}",
                    .{ id.namespace, id.name, origin, @errorName(err) },
                );
                return .{ .err = msg };
            },
        };
        return .{ .ok = idx.packageIndex() };
    }

    /// Fetch (or return cached-in-memory) the parsed index for `(origin, id)`.
    pub fn getOrFetchIndex(self: *Registry, origin: []const u8, id: manifest.PackageId) FetchError!*const index_mod.OwnedIndex {
        const key = try std.fmt.allocPrint(self.gpa, "{s}|{s}/{s}", .{ origin, id.namespace, id.name });
        defer self.gpa.free(key);

        if (self.loaded_indexes.getPtr(key)) |existing| {
            return existing;
        }

        var owned = try self.fetchIndexOnce(origin, id);
        errdefer owned.deinit();

        const owned_key = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(owned_key);
        try self.loaded_indexes.put(self.gpa, owned_key, owned);
        return self.loaded_indexes.getPtr(owned_key).?;
    }

    /// Fetch one package's NDJSON index from `<origin>/api/v1/mahina/<ns>/<name>`,
    /// using the on-disk ETag cache when configured (`304 Not Modified` reuses
    /// the cached NDJSON without re-downloading).
    pub fn fetchIndexOnce(self: *Registry, origin: []const u8, id: manifest.PackageId) FetchError!index_mod.OwnedIndex {
        if (self.opts.stats) |st| st.enterInFlight();
        defer if (self.opts.stats) |st| st.leaveInFlight();

        var cached_raw: ?[]u8 = null;
        defer if (cached_raw) |r| self.gpa.free(r);
        var cached_etag: ?[]const u8 = null;
        var cached_body: ?[]const u8 = null;

        var cache_paths: ?IndexCachePaths = null;
        defer if (cache_paths) |*cp| cp.deinit(self.gpa);

        if (self.opts.index_cache_root) |idx_root| {
            cache_paths = try IndexCachePaths.init(self.gpa, idx_root, origin, id);
            const max_cache_file: usize = @intCast(max_index_bytes + max_cached_etag_bytes + index_cache_magic.len + 16);
            if (Dir.cwd().readFileAlloc(self.io, cache_paths.?.cache_path, self.gpa, .limited(max_cache_file))) |raw| {
                if (parseIndexCacheFile(raw)) |entry| {
                    cached_raw = raw;
                    cached_etag = entry.etag;
                    cached_body = entry.body;
                } else {
                    self.gpa.free(raw);
                }
            } else |_| {}
        }

        const eff_origin = self.transportOrigin(origin);
        const url = try std.fmt.allocPrint(self.gpa, "{s}/api/v1/mahina/{s}/{s}", .{ eff_origin, id.namespace, id.name });
        defer self.gpa.free(url);

        if (self.index_client == null) {
            self.index_client = pkg_http.Client.init(self.gpa, self.io, self.opts.http_opts) catch return error.HttpFailed;
        }
        const client = &self.index_client.?;

        // Attempt 0 may send `If-None-Match` from the atomic on-disk cache. If a
        // 304 response arrives for a cached body that turns out unparsable on disk,
        // drop the corrupt cache entry and perform one unconditional refetch.
        for (0..2) |attempt| {
            if (self.opts.stats) |st| _ = st.index_requests.fetchAdd(1, .monotonic);

            var body: Io.Writer.Allocating = .init(self.gpa);
            defer body.deinit();

            var meta = client.getToWriter(&body.writer, .{
                .url = url,
                .auth_origin = eff_origin,
                .auth_bearer = self.opts.creds.tokenForOrigin(origin),
                .if_none_match = if (attempt == 0) cached_etag else null,
                .accept_encoding = .allow_compressed,
                .max_bytes = max_index_bytes,
                .timeout_ms = self.opts.timeout_ms,
                .capture_etag = true,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.HttpFailed,
            };
            defer meta.deinit(self.gpa);

            if (self.opts.stats) |st| _ = st.bytes_downloaded.fetchAdd(meta.bytes_written, .monotonic);

            switch (meta.status) {
                .not_modified => {
                    if (attempt == 0) {
                        if (cached_body) |cached| {
                            if (index_mod.parseOwned(self.gpa, cached)) |parsed| {
                                if (self.opts.stats) |st| _ = st.index_304_hits.fetchAdd(1, .monotonic);
                                return parsed;
                            } else |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => {
                                    // Cached body is corrupt; discard it and refetch unconditionally.
                                    if (cache_paths) |cp| {
                                        Dir.cwd().deleteFile(self.io, cp.cache_path) catch {};
                                    }
                                    cached_etag = null;
                                    cached_body = null;
                                    continue;
                                },
                            }
                        }
                    }
                    return error.HttpFailed;
                },
                .ok => {
                    const ndjson = body.written();
                    var parsed = index_mod.parseOwned(self.gpa, ndjson) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return error.InvalidIndex,
                    };
                    errdefer parsed.deinit();

                    // Save updated ETag + NDJSON as a single atomic cache file.
                    if (cache_paths) |cp| {
                        if (meta.etag) |etag| {
                            saveIndexCacheAtomically(self.gpa, self.io, cp, ndjson, etag) catch {};
                        }
                    }
                    return parsed;
                },
                .not_found => return error.PackageNotFound,
                .unauthorized, .forbidden => return error.Unauthorized,
                else => return error.UnexpectedHttpStatus,
            }
        }
        return error.HttpFailed;
    }

    /// Download (if missing) and install one package into the §7 cache.
    /// Streams directly to a temp file beside the cache slot (O(1) RAM),
    /// verifies HTTP 200 and SHA-256, then validates and atomically unpacks
    /// via `cache.installFromReader`.
    pub fn downloadAndInstallOne(self: *const Registry, key: cache.PackageKey) FetchError!cache.InstallStatus {
        var client: ?pkg_http.Client = null;
        defer if (client) |*c| c.deinit();
        return self.downloadAndInstallOneWithClient(&client, key);
    }

    fn downloadAndInstallOneWithClient(
        self: *const Registry,
        client_slot: *?pkg_http.Client,
        key: cache.PackageKey,
    ) FetchError!cache.InstallStatus {
        if (try cache.isInstalled(self.gpa, self.io, self.opts.pkg_cache_root, key)) {
            const pkg_dir = try cache.packageDir(self.gpa, self.opts.pkg_cache_root, key);
            defer self.gpa.free(pkg_dir);
            try cache.touchStampBestEffort(self.gpa, self.io, pkg_dir);
            if (self.opts.stats) |st| _ = st.archive_cache_hits.fetchAdd(1, .monotonic);
            return .already_present;
        }

        if (self.opts.stats) |st| st.enterInFlight();
        defer if (self.opts.stats) |st| st.leaveInFlight();

        const pkg_dir = try cache.packageDir(self.gpa, self.opts.pkg_cache_root, key);
        defer self.gpa.free(pkg_dir);
        const parent_path = std.fs.path.dirname(pkg_dir) orelse return error.CacheFailed;
        const leaf_name = std.fs.path.basename(pkg_dir);

        // Ensure cache parent hierarchy exists (0700).
        _ = Dir.cwd().createDirPathStatus(self.io, self.opts.pkg_cache_root, cache.privateDirPerms()) catch return error.CacheFailed;
        cache.setPathPermissions(Dir.cwd(), self.io, self.opts.pkg_cache_root, cache.privateDirPerms()) catch {};
        _ = Dir.cwd().createDirPathStatus(self.io, parent_path, cache.privateDirPerms()) catch return error.CacheFailed;

        var rand_bytes: [8]u8 = undefined;
        self.io.random(&rand_bytes);
        const nonce = std.fmt.bytesToHex(rand_bytes, .lower);
        const dl_path = try std.fmt.allocPrint(self.gpa, "{s}/.tmp-dl-{s}-{s}.tar.gz", .{ parent_path, leaf_name, &nonce });
        defer self.gpa.free(dl_path);
        defer Dir.cwd().deleteFile(self.io, dl_path) catch {};

        const eff_origin = self.transportOrigin(key.origin);
        const url = try std.fmt.allocPrint(
            self.gpa,
            "{s}/api/v1/mahina/{s}/{s}/{s}/download",
            .{ eff_origin, key.namespace, key.name, key.version },
        );
        defer self.gpa.free(url);

        // 1. Stream HTTP response body directly to temp file while hashing SHA-256.
        {
            const f = Dir.cwd().createFile(self.io, dl_path, .{
                .truncate = true,
                .exclusive = true,
                .permissions = cache.writableFilePerms(),
            }) catch return error.CacheFailed;
            defer f.close(self.io);

            var wbuf: [8192]u8 = undefined;
            var fw = f.writer(self.io, &wbuf);

            if (client_slot.* == null) {
                client_slot.* = pkg_http.Client.init(self.gpa, self.io, self.opts.http_opts) catch return error.HttpFailed;
            }
            const client = &client_slot.*.?;

            if (self.opts.stats) |st| _ = st.archive_downloads.fetchAdd(1, .monotonic);

            var meta = client.getToWriter(&fw.interface, .{
                .url = url,
                .auth_origin = eff_origin,
                .auth_bearer = self.opts.creds.tokenForOrigin(key.origin),
                .accept_encoding = .identity,
                .max_bytes = archive.max_packed_bytes,
                .timeout_ms = self.opts.timeout_ms,
                .compute_sha256 = true,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ResponseTooLarge => return error.ArchiveTooLarge,
                else => return error.HttpFailed,
            };
            defer meta.deinit(self.gpa);
            fw.interface.flush() catch return error.CacheFailed;

            if (self.opts.stats) |st| _ = st.bytes_downloaded.fetchAdd(meta.bytes_written, .monotonic);

            switch (meta.status) {
                .ok => {},
                .not_found => return error.VersionNotFound,
                .unauthorized, .forbidden => return error.Unauthorized,
                else => return error.UnexpectedHttpStatus,
            }

            const digest = meta.sha256 orelse return error.HashMismatch;
            const hex = pkg_http.sha256Hex(digest);
            if (!std.mem.eql(u8, &hex, &key.sha256)) {
                return error.HashMismatch;
            }
        }

        // 2. Stream verified temp archive into §7 cache (validates archive + unpacks + atomic rename).
        const rf = Dir.cwd().openFile(self.io, dl_path, .{ .mode = .read_only }) catch return error.CacheFailed;
        defer rf.close(self.io);
        var rbuf: [8192]u8 = undefined;
        var fr = rf.reader(self.io, &rbuf);

        var res = try cache.installFromReader(self.gpa, self.io, self.opts.pkg_cache_root, key, &fr.interface);
        defer res.deinit(self.gpa);
        return res.status;
    }

    /// Download and install all `keys` with concurrency capped at
    /// `min(opts.max_workers, max_concurrency)` (always `<= 16`, doc 92 §12).
    pub fn downloadAndInstallAll(self: *const Registry, keys: []const cache.PackageKey) FetchError!void {
        if (keys.len == 0) return;
        const limit = @min(@max(self.opts.max_workers, 1), max_concurrency);
        const workers = @min(keys.len, limit);

        if (workers <= 1) {
            var client: ?pkg_http.Client = null;
            defer if (client) |*c| c.deinit();
            for (keys) |k| {
                _ = try self.downloadAndInstallOneWithClient(&client, k);
            }
            return;
        }

        const Shared = struct {
            reg: *const Registry,
            keys: []const cache.PackageKey,
            next_idx: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            err_lock: Io.Mutex = .init,
            first_err: ?FetchError = null,

            fn workerMain(s: *@This()) void {
                var client: ?pkg_http.Client = null;
                defer if (client) |*c| c.deinit();
                while (!s.failed.load(.acquire)) {
                    const idx = s.next_idx.fetchAdd(1, .acq_rel);
                    if (idx >= s.keys.len) break;
                    _ = s.reg.downloadAndInstallOneWithClient(&client, s.keys[idx]) catch |err| {
                        s.err_lock.lockUncancelable(s.reg.io);
                        if (s.first_err == null) s.first_err = err;
                        s.err_lock.unlock(s.reg.io);
                        s.failed.store(true, .release);
                        return;
                    };
                }
            }
        };

        var shared: Shared = .{ .reg = self, .keys = keys };
        var threads: [max_concurrency]?std.Thread = @splat(null);
        var spawned: usize = 0;
        defer {
            for (threads[0..spawned]) |mt| {
                if (mt) |t| t.join();
            }
        }

        for (0..workers) |i| {
            threads[i] = std.Thread.spawn(.{}, Shared.workerMain, .{&shared}) catch {
                // Fall back to finishing remaining work on this thread if spawning fails.
                Shared.workerMain(&shared);
                break;
            };
            spawned += 1;
        }

        for (threads[0..spawned]) |*mt| {
            if (mt.*) |t| {
                t.join();
                mt.* = null;
            }
        }

        if (shared.first_err) |e| return e;
    }
};

// ---------------------------------------------------------------------------
// Publishing (`PUT /api/v1/mahina/<namespace>/<name>/<version>`, doc 92 §9)
// ---------------------------------------------------------------------------

pub const PublishOutcome = enum {
    /// HTTP 201 Created — new version stored.
    created,
    /// HTTP 200 OK — byte-identical archive already published; nothing changed.
    unchanged,
};

pub const PublishFailureKind = enum {
    bad_request, // 400
    unauthorized, // 401
    forbidden, // 403
    not_found, // 404
    conflict, // 409
    payload_too_large, // 413
    unprocessable_entity, // 422
    service_unavailable, // 503
    redirect_refused, // 3xx (never followed)
    auth_origin_mismatch,
    insecure_origin,
    timed_out,
    http_error,
    unexpected_status,
};

pub const PublishResponse = union(enum) {
    ok: struct {
        outcome: PublishOutcome,
        status_code: u16,
    },
    err: struct {
        kind: PublishFailureKind,
        status_code: u16 = 0,
        detail: []u8,
    },

    pub fn deinit(self: *PublishResponse, gpa: Allocator) void {
        switch (self.*) {
            .ok => {},
            .err => |e| gpa.free(e.detail),
        }
    }
};

pub const PublishOptions = struct {
    /// Logical target registry origin (e.g. `"https://gothab.io"`).
    origin: []const u8,
    namespace: []const u8,
    name: []const u8,
    version: []const u8,
    archive_bytes: []const u8,
    /// CI job bearer token (already origin-verified by `credentials.resolvePublishToken`).
    auth_bearer: []const u8,
    http_opts: pkg_http.InitOptions = .{},
    origin_rewrite: ?OriginRewrite = null,
    timeout_ms: u64 = 60_000,
};

/// Upload a packed `.tar.gz` archive via `PUT /api/v1/mahina/<ns>/<name>/<ver>`.
/// Does not require a package cache directory (works in minimal CI environments).
pub fn publishArchive(gpa: Allocator, io: Io, opts: PublishOptions) Allocator.Error!PublishResponse {
    var eff_origin = opts.origin;
    var used_rewrite = false;
    if (opts.origin_rewrite) |rw| {
        if (std.mem.eql(u8, opts.origin, rw.from)) {
            eff_origin = rw.to;
            used_rewrite = true;
        }
    }

    const url = try std.fmt.allocPrint(
        gpa,
        "{s}/api/v1/mahina/{s}/{s}/{s}",
        .{ eff_origin, opts.namespace, opts.name, opts.version },
    );
    defer gpa.free(url);

    var client = pkg_http.Client.init(gpa, io, opts.http_opts) catch |err| {
        return .{ .err = .{
            .kind = .http_error,
            .detail = try std.fmt.allocPrint(gpa, "failed to initialize HTTP client: {s}", .{@errorName(err)}),
        } };
    };
    defer client.deinit();

    var resp_body: Io.Writer.Allocating = .init(gpa);
    defer resp_body.deinit();

    var put_opts: pkg_http.Client.PutOptions = .{
        .url = url,
        .body = opts.archive_bytes,
        .content_type = "application/gzip",
        .auth_origin = eff_origin,
        .auth_bearer = opts.auth_bearer,
        .max_response_bytes = 64 * 1024,
        .timeout_ms = opts.timeout_ms,
    };
    if (comptime builtin.is_test) {
        // Only enable loopback HTTP auth in tests when an explicit `origin_rewrite`
        // points a logical `https://` origin at a local HTTP test server.
        put_opts.test_allow_http_loopback_auth = used_rewrite and std.mem.startsWith(u8, opts.origin, "https://");
    } else if (used_rewrite) {}

    var meta = client.putBytes(&resp_body.writer, put_opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RedirectNotAllowed => return .{ .err = .{
            .kind = .redirect_refused,
            .detail = try gpa.dupe(u8, "server responded with a redirect; credentials are never sent through redirects"),
        } },
        error.AuthOriginMismatch => return .{ .err = .{
            .kind = .auth_origin_mismatch,
            .detail = try gpa.dupe(u8, "credential origin does not match upload target origin"),
        } },
        error.InsecureAuthOrigin => return .{ .err = .{
            .kind = .insecure_origin,
            .detail = try gpa.dupe(u8, "refusing to send publish credential over non-https origin"),
        } },
        error.TimedOut => return .{ .err = .{
            .kind = .timed_out,
            .detail = try gpa.dupe(u8, "upload timed out"),
        } },
        else => return .{ .err = .{
            .kind = .http_error,
            .detail = try std.fmt.allocPrint(gpa, "{s}", .{@errorName(err)}),
        } },
    };
    defer meta.deinit(gpa);

    const code: u16 = @backingInt(meta.status);
    switch (meta.status) {
        .created => return .{ .ok = .{ .outcome = .created, .status_code = code } },
        .ok => return .{ .ok = .{ .outcome = .unchanged, .status_code = code } },
        else => {},
    }

    const detail = try extractServerMessage(gpa, resp_body.written(), meta.status);
    const kind: PublishFailureKind = switch (meta.status) {
        .bad_request => .bad_request,
        .unauthorized => .unauthorized,
        .forbidden => .forbidden,
        .not_found => .not_found,
        .conflict => .conflict,
        .payload_too_large => .payload_too_large,
        .unprocessable_entity => .unprocessable_entity,
        .service_unavailable => .service_unavailable,
        else => .unexpected_status,
    };
    return .{ .err = .{
        .kind = kind,
        .status_code = code,
        .detail = detail,
    } };
}

/// Extract the human-readable error message from a gothab JSON error envelope
/// (`{"message":"..."}`), falling back to a trimmed plain-text snippet or the
/// HTTP reason phrase.
fn extractServerMessage(gpa: Allocator, body: []const u8, status: std.http.Status) Allocator.Error![]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > 0) {
        if (std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (parsed.value.object.get("message")) |mv| {
                    if (mv == .string and mv.string.len > 0) {
                        const capped = mv.string[0..@min(mv.string.len, 512)];
                        return gpa.dupe(u8, capped);
                    }
                }
            }
        } else |_| {}

        // Non-JSON body: keep a short printable single-line snippet.
        var snippet: std.ArrayList(u8) = .empty;
        defer snippet.deinit(gpa);
        const cap = @min(trimmed.len, 256);
        for (trimmed[0..cap]) |b| {
            if (b == '\r' or b == '\n') {
                if (snippet.items.len > 0 and snippet.items[snippet.items.len - 1] != ' ') {
                    try snippet.append(gpa, ' ');
                }
            } else if (b >= 0x20 and b < 0x7f) {
                try snippet.append(gpa, b);
            }
        }
        const s = std.mem.trim(u8, snippet.items, " ");
        if (s.len > 0) return gpa.dupe(u8, s);
    }
    return gpa.dupe(u8, status.phrase() orelse "request failed");
}

const index_cache_magic = "mahina-index-cache-v1\netag:";
const max_cached_etag_bytes: usize = 4096;

const IndexCacheEntry = struct {
    etag: []const u8,
    body: []const u8,
};

fn parseIndexCacheFile(raw: []const u8) ?IndexCacheEntry {
    if (!std.mem.startsWith(u8, raw, index_cache_magic)) return null;
    const after_magic = raw[index_cache_magic.len..];
    const sep = std.mem.indexOf(u8, after_magic, "\n\n") orelse return null;
    const etag = after_magic[0..sep];
    if (etag.len == 0 or etag.len > max_cached_etag_bytes) return null;
    if (std.mem.indexOfAny(u8, etag, "\r\n") != null) return null;
    return .{
        .etag = etag,
        .body = after_magic[sep + 2 ..],
    };
}

const IndexCachePaths = struct {
    dir_path: []u8,
    cache_path: []u8,

    fn init(gpa: Allocator, index_cache_root: []const u8, origin: []const u8, id: manifest.PackageId) Allocator.Error!IndexCachePaths {
        const orig_dir = try pkg_resolve.originCacheDirName(gpa, origin);
        defer gpa.free(orig_dir);

        const dir_path = try std.fs.path.join(gpa, &.{ index_cache_root, orig_dir, id.namespace });
        errdefer gpa.free(dir_path);

        const cache_name = try std.fmt.allocPrint(gpa, "{s}.cache", .{id.name});
        defer gpa.free(cache_name);
        const cache_path = try std.fs.path.join(gpa, &.{ dir_path, cache_name });

        return .{
            .dir_path = dir_path,
            .cache_path = cache_path,
        };
    }

    fn deinit(self: *IndexCachePaths, gpa: Allocator) void {
        gpa.free(self.dir_path);
        gpa.free(self.cache_path);
    }
};

fn saveIndexCacheAtomically(
    gpa: Allocator,
    io: Io,
    cp: IndexCachePaths,
    ndjson: []const u8,
    raw_etag: []const u8,
) !void {
    const etag = std.mem.trim(u8, raw_etag, " \t");
    if (etag.len == 0 or etag.len > max_cached_etag_bytes) return;
    if (std.mem.indexOfAny(u8, etag, "\r\n") != null) return;

    _ = try Dir.cwd().createDirPathStatus(io, cp.dir_path, cache.privateDirPerms());
    cache.setPathPermissions(Dir.cwd(), io, cp.dir_path, cache.privateDirPerms()) catch {};

    var rand_bytes: [6]u8 = undefined;
    io.random(&rand_bytes);
    const nonce = std.fmt.bytesToHex(rand_bytes, .lower);

    const tmp_path = try std.fmt.allocPrint(gpa, "{s}.tmp-{s}", .{ cp.cache_path, &nonce });
    defer gpa.free(tmp_path);
    var renamed = false;
    defer if (!renamed) {
        Dir.cwd().deleteFile(io, tmp_path) catch {};
    };

    {
        const f = try Dir.cwd().createFile(io, tmp_path, .{
            .truncate = true,
            .permissions = cache.writableFilePerms(),
        });
        defer f.close(io);
        try f.writeStreamingAll(io, index_cache_magic);
        try f.writeStreamingAll(io, etag);
        try f.writeStreamingAll(io, "\n\n");
        try f.writeStreamingAll(io, ndjson);
    }

    // Single atomic rename guarantees ETag and NDJSON body always match one response.
    try Dir.renameAbsolute(tmp_path, cp.cache_path, io);
    renamed = true;
}

// ---------------------------------------------------------------------------
// Tests against local loopback test registry
// ---------------------------------------------------------------------------

test "pkg_registry: index ETag 304 cache, streaming download, hash check, and <=16 concurrency" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const base_tmp = try std.fs.path.join(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base_tmp);
    const pkg_cache = try std.fs.path.join(gpa, &.{ base_tmp, "packages" });
    defer gpa.free(pkg_cache);
    const idx_cache = try std.fs.path.join(gpa, &.{ base_tmp, "indexes" });
    defer gpa.free(idx_cache);
    defer {
        if (Dir.cwd().openDir(io, base_tmp, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "packages") catch {};
            cache.deleteTreeReadOnlySafe(gpa, io, p, "indexes") catch {};
        } else |_| {}
    }

    // Build 24 tiny valid packages to test concurrent download cap <= 16.
    const num_pkgs: usize = 24;
    var tar_blobs: [num_pkgs][]u8 = undefined;
    var shas: [num_pkgs][64]u8 = undefined;
    var names: [num_pkgs][]u8 = undefined;
    var ndjsons: [num_pkgs][]u8 = undefined;
    var built: usize = 0;
    defer {
        for (0..built) |i| {
            gpa.free(tar_blobs[i]);
            gpa.free(names[i]);
            gpa.free(ndjsons[i]);
        }
    }

    for (0..num_pkgs) |i| {
        const pname = try std.fmt.allocPrint(gpa, "pkg{d}", .{i});
        errdefer gpa.free(pname);
        const man = try std.fmt.allocPrint(gpa,
            \\version = 1
            \\[package]
            \\name = "acme/{s}"
            \\version = "1.0.0"
            \\mahina = "0.2.0"
            \\
        , .{pname});
        defer gpa.free(man);
        const tar = try archive.buildTarGz(gpa, &.{
            .{ .path = "mahina.toml", .content = man },
            .{ .path = "init.mah", .content = "return 1\n" },
        });
        errdefer gpa.free(tar);
        const sha = cache.sha256HexBytes(tar);
        const ndj = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":{d},"mahina":"0.2","deps":{{}},"yanked":false}}
            \\
        , .{ &sha, tar.len });

        names[i] = pname;
        tar_blobs[i] = tar;
        shas[i] = sha;
        ndjsons[i] = ndj;
        built += 1;
    }

    const overlap_target: usize = 4;
    const MockState = struct {
        io: Io,
        names: []const []u8,
        tar_blobs: []const []u8,
        ndjsons: []const []u8,
        barrier_enabled: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
        dl_entered: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn handle(ctx: *anyopaque, _: Allocator, req: pkg_http.TestRequest) pkg_http.TestResponse {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // Verify User-Agent: mahina on every request.
            if (req.user_agent == null or !std.mem.eql(u8, req.user_agent.?, "mahina")) {
                return .{ .status_line = "400 Bad Request", .body = "bad ua" };
            }
            if (!std.mem.startsWith(u8, req.target, "/api/v1/mahina/acme/")) {
                return .{ .status_line = "404 Not Found" };
            }
            const rest = req.target["/api/v1/mahina/acme/".len..];
            for (self.names, 0..) |nm, i| {
                if (std.mem.eql(u8, rest, nm)) {
                    const etag = "\"m-test-rev1\"";
                    if (req.if_none_match) |inm| {
                        if (std.mem.eql(u8, inm, etag)) {
                            return .{ .status_line = "304 Not Modified", .etag = etag };
                        }
                    }
                    return .{
                        .status_line = "200 OK",
                        .etag = etag,
                        .content_type = "application/x-ndjson",
                        .body = self.ndjsons[i],
                    };
                }
                if (std.mem.startsWith(u8, rest, nm) and std.mem.endsWith(u8, rest, "/1.0.0/download") and
                    rest.len == nm.len + "/1.0.0/download".len)
                {
                    if (self.barrier_enabled.load(.acquire)) {
                        const entered = self.dl_entered.fetchAdd(1, .acq_rel) + 1;
                        if (entered < overlap_target) {
                            // Hold until `overlap_target` downloads are simultaneously in flight
                            // (with a generous 2s hang-prevention guard so serial execution fails
                            // the `>= overlap_target` assertion instead of hanging).
                            var spins: usize = 0;
                            while (self.dl_entered.load(.acquire) < overlap_target and spins < 2000) : (spins += 1) {
                                self.io.sleep(Io.Duration.fromMilliseconds(1), .awake) catch break;
                            }
                        }
                    }
                    return .{
                        .status_line = "200 OK",
                        .body = self.tar_blobs[i],
                    };
                }
            }
            return .{ .status_line = "404 Not Found" };
        }
    };

    var mock: MockState = .{
        .io = io,
        .names = &names,
        .tar_blobs = &tar_blobs,
        .ndjsons = &ndjsons,
    };
    const srv = try pkg_http.LoopbackTestServer.start(gpa, io, &mock, MockState.handle);
    defer srv.stop();

    const origin = try srv.originAlloc(gpa);
    defer gpa.free(origin);

    var creds = credentials.Store.initEmpty(gpa);
    defer creds.deinit();

    // 1. Index fetch: first time 200 OK, second Registry instance gets 304 Not Modified!
    var stats1: FetchStats = .{};
    {
        var reg1 = Registry.init(gpa, io, .{
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .creds = &creds,
            .stats = &stats1,
        });
        defer reg1.deinit();
        const idx = try reg1.getOrFetchIndex(origin, .{ .namespace = "acme", .name = "pkg0" });
        try std.testing.expectEqual(@as(usize, 1), idx.versions.len);
        // Second call on same Registry uses in-memory cache (still only 1 HTTP request).
        _ = try reg1.getOrFetchIndex(origin, .{ .namespace = "acme", .name = "pkg0" });
        try std.testing.expectEqual(@as(usize, 1), stats1.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), stats1.index_304_hits.load(.monotonic));

        // 404 returns PackageNotFound
        try std.testing.expectError(
            error.PackageNotFound,
            reg1.getOrFetchIndex(origin, .{ .namespace = "acme", .name = "missing" }),
        );
    }

    var stats2: FetchStats = .{};
    {
        var reg2 = Registry.init(gpa, io, .{
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .creds = &creds,
            .stats = &stats2,
        });
        defer reg2.deinit();
        const idx = try reg2.getOrFetchIndex(origin, .{ .namespace = "acme", .name = "pkg0" });
        try std.testing.expectEqual(@as(usize, 1), idx.versions.len);
        try std.testing.expectEqual(@as(usize, 1), stats2.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), stats2.index_304_hits.load(.monotonic));
        try std.testing.expectEqual(@as(u64, 0), stats2.bytes_downloaded.load(.monotonic));
    }

    // 2. Concurrent download of 24 packages with max_workers = 32 -> capped at <= 16!
    var keys: [num_pkgs]cache.PackageKey = undefined;
    for (0..num_pkgs) |i| {
        keys[i] = .{
            .origin = origin,
            .namespace = "acme",
            .name = names[i],
            .version = "1.0.0",
            .sha256 = shas[i],
        };
    }

    var dl_stats: FetchStats = .{};
    {
        var reg = Registry.init(gpa, io, .{
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .creds = &creds,
            .stats = &dl_stats,
            .max_workers = 32, // must be clamped to max_concurrency (16)
        });
        defer reg.deinit();
        try reg.downloadAndInstallAll(&keys);

        try std.testing.expectEqual(num_pkgs, dl_stats.archive_downloads.load(.monotonic));
        try std.testing.expect(dl_stats.max_concurrent.load(.monotonic) <= max_concurrency);
        try std.testing.expect(dl_stats.max_concurrent.load(.monotonic) >= overlap_target);
        try std.testing.expect(srv.max_active_handlers.load(.monotonic) >= overlap_target);
        try std.testing.expect(srv.max_active_handlers.load(.monotonic) <= max_concurrency);

        // Disable barrier before single-package download tests.
        mock.barrier_enabled.store(false, .release);

        // Second run hits cache for all 24 packages (0 downloads).
        try reg.downloadAndInstallAll(&keys);
        try std.testing.expectEqual(num_pkgs, dl_stats.archive_downloads.load(.monotonic));
        try std.testing.expectEqual(num_pkgs, dl_stats.archive_cache_hits.load(.monotonic));

        // Hash mismatch refused before unpacking.
        var bad_key = keys[0];
        bad_key.sha256[0] = if (bad_key.sha256[0] == 'a') 'b' else 'a';
        try std.testing.expectError(error.HashMismatch, reg.downloadAndInstallOne(bad_key));
    }

    // All 24 cached packages pass `cache.verify` cleanly!
    var vrep = try cache.verify(gpa, io, pkg_cache);
    defer vrep.deinit(gpa);
    try std.testing.expectEqual(num_pkgs, vrep.checked);
    try std.testing.expect(vrep.isClean());
}

test "pkg_registry: concurrent index cache saves never tear ETag and body" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const idx_cache = try std.fs.path.join(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "indexes" });
    defer gpa.free(idx_cache);
    defer {
        if (Dir.cwd().openDir(io, std.fs.path.dirname(idx_cache).?, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "indexes") catch {};
        } else |_| {}
    }

    var cp = try IndexCachePaths.init(gpa, idx_cache, "https://gothab.io", .{ .namespace = "acme", .name = "race" });
    defer cp.deinit(gpa);

    const etag_a = "\"rev-old\"";
    const body_a = "{\"version\":\"1.0.0\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"size\":10,\"mahina\":\"0.2\",\"deps\":{},\"yanked\":false}\n";
    const etag_b = "\"rev-new\"";
    const body_b = "{\"version\":\"1.0.0\",\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"size\":10,\"mahina\":\"0.2\",\"deps\":{},\"yanked\":true}\n";

    // Seed initial file so readers see valid content immediately.
    try saveIndexCacheAtomically(gpa, io, cp, body_a, etag_a);

    const WriterCtx = struct {
        gpa: Allocator,
        io: Io,
        cp: IndexCachePaths,
        body: []const u8,
        etag: []const u8,
        err_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn run(self: *@This()) void {
            for (0..120) |_| {
                saveIndexCacheAtomically(self.gpa, self.io, self.cp, self.body, self.etag) catch {
                    _ = self.err_count.fetchAdd(1, .monotonic);
                };
            }
        }
    };

    const ReaderCtx = struct {
        gpa: Allocator,
        io: Io,
        cache_path: []const u8,
        done: *std.atomic.Value(bool),
        mismatches: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        reads: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn run(self: *@This()) void {
            while (!self.done.load(.acquire) or self.reads.load(.monotonic) < 50) {
                if (Dir.cwd().readFileAlloc(self.io, self.cache_path, self.gpa, .limited(65536))) |raw| {
                    defer self.gpa.free(raw);
                    _ = self.reads.fetchAdd(1, .monotonic);
                    const entry = parseIndexCacheFile(raw) orelse {
                        _ = self.mismatches.fetchAdd(1, .monotonic);
                        continue;
                    };
                    const is_a = std.mem.eql(u8, entry.etag, etag_a) and std.mem.eql(u8, entry.body, body_a);
                    const is_b = std.mem.eql(u8, entry.etag, etag_b) and std.mem.eql(u8, entry.body, body_b);
                    if (!is_a and !is_b) {
                        _ = self.mismatches.fetchAdd(1, .monotonic);
                    }
                } else |_| {}
            }
        }
    };

    var done = std.atomic.Value(bool).init(false);
    var wa: WriterCtx = .{ .gpa = gpa, .io = io, .cp = cp, .body = body_a, .etag = etag_a };
    var wb: WriterCtx = .{ .gpa = gpa, .io = io, .cp = cp, .body = body_b, .etag = etag_b };
    var rd: ReaderCtx = .{ .gpa = gpa, .io = io, .cache_path = cp.cache_path, .done = &done };

    const ta = try std.Thread.spawn(.{}, WriterCtx.run, .{&wa});
    const tb = try std.Thread.spawn(.{}, WriterCtx.run, .{&wb});
    const tr = try std.Thread.spawn(.{}, ReaderCtx.run, .{&rd});

    ta.join();
    tb.join();
    done.store(true, .release);
    tr.join();

    try std.testing.expectEqual(@as(usize, 0), wa.err_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), wb.err_count.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 0), rd.mismatches.load(.monotonic));
    try std.testing.expect(rd.reads.load(.monotonic) >= 50);
}

test "pkg_registry: 304 Not Modified with unparsable cached body refetches and repairs cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const base_tmp = try std.fs.path.join(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer gpa.free(base_tmp);
    const pkg_cache = try std.fs.path.join(gpa, &.{ base_tmp, "packages" });
    defer gpa.free(pkg_cache);
    const idx_cache = try std.fs.path.join(gpa, &.{ base_tmp, "indexes" });
    defer gpa.free(idx_cache);
    defer {
        if (Dir.cwd().openDir(io, base_tmp, .{})) |p| {
            defer p.close(io);
            cache.deleteTreeReadOnlySafe(gpa, io, p, "indexes") catch {};
        } else |_| {}
    }

    const valid_ndjson =
        \\{"version":"1.0.0","sha256":"0000000000000000000000000000000000000000000000000000000000000000","size":10,"mahina":"0.2","deps":{},"yanked":false}
        \\
    ;
    const rev_etag = "\"m-corrupt-test-v1\"";

    const MockState = struct {
        fn handle(_: *anyopaque, _: Allocator, req: pkg_http.TestRequest) pkg_http.TestResponse {
            if (!std.mem.eql(u8, req.target, "/api/v1/mahina/acme/demo")) {
                return .{ .status_line = "404 Not Found" };
            }
            if (req.if_none_match) |inm| {
                if (std.mem.eql(u8, inm, rev_etag)) {
                    return .{ .status_line = "304 Not Modified", .etag = rev_etag };
                }
            }
            return .{
                .status_line = "200 OK",
                .etag = rev_etag,
                .content_type = "application/x-ndjson",
                .body = valid_ndjson,
            };
        }
    };

    var dummy: u8 = 0;
    const srv = try pkg_http.LoopbackTestServer.start(gpa, io, &dummy, MockState.handle);
    defer srv.stop();
    const origin = try srv.originAlloc(gpa);
    defer gpa.free(origin);

    var creds = credentials.Store.initEmpty(gpa);
    defer creds.deinit();

    // Plant a corrupt NDJSON body with a matching ETag in the single cache file.
    var cp = try IndexCachePaths.init(gpa, idx_cache, origin, .{ .namespace = "acme", .name = "demo" });
    defer cp.deinit(gpa);
    try saveIndexCacheAtomically(gpa, io, cp, "{not valid ndjson\n", rev_etag);

    // First fetch receives 304 for the matching ETag, detects corrupt cached body,
    // drops the bad entry, refetches unconditionally (200 OK), and repairs disk cache.
    var stats1: FetchStats = .{};
    {
        var reg1 = Registry.init(gpa, io, .{
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .creds = &creds,
            .stats = &stats1,
        });
        defer reg1.deinit();
        const idx = try reg1.getOrFetchIndex(origin, .{ .namespace = "acme", .name = "demo" });
        try std.testing.expectEqual(@as(usize, 1), idx.versions.len);
        try std.testing.expectEqual(@as(usize, 2), stats1.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 0), stats1.index_304_hits.load(.monotonic));
    }

    // Subsequent fetch hits 304 cleanly on the repaired cache file.
    var stats2: FetchStats = .{};
    {
        var reg2 = Registry.init(gpa, io, .{
            .pkg_cache_root = pkg_cache,
            .index_cache_root = idx_cache,
            .creds = &creds,
            .stats = &stats2,
        });
        defer reg2.deinit();
        const idx = try reg2.getOrFetchIndex(origin, .{ .namespace = "acme", .name = "demo" });
        try std.testing.expectEqual(@as(usize, 1), idx.versions.len);
        try std.testing.expectEqual(@as(usize, 1), stats2.index_requests.load(.monotonic));
        try std.testing.expectEqual(@as(usize, 1), stats2.index_304_hits.load(.monotonic));
    }
}
