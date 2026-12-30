//! End-to-end tests for `mahina publish [--check]` (doc 92 §9).
//!
//! Covers:
//! - Deterministic `.tar.gz` bytes across copy order / file permissions / dirs
//! - Every §9 and gothab archive/manifest refusal
//! - `.gitignore` filtering (both `git check-ignore` in a git repo and fallback outside git)
//! - CI credential resolution & origin/HTTPS/no-PAT invariants
//! - Local mock registry: 201 Created, idempotent 200 OK, 409 conflict/deleted,
//!   400/401/403/404/413/422/503 error bodies, 307/308 redirect refusal
//! - Real local TLS (`openssl s_server`) HTTPS PUT auth + redirect/origin/HTTP refusals
//! - Full end-to-end `publish` -> `add` -> `install --locked` -> `require()` execution

const std = @import("std");
const builtin = @import("builtin");
const mahina = @import("mahina");
const pkg_http = @import("pkg_http.zig");
const pkg_registry = @import("pkg_registry.zig");
const pkg_pack = @import("pkg_pack.zig");
const pkg_cli = @import("pkg_cli.zig");

const pkg = mahina.pkg;
const archive = pkg.archive;
const cache = pkg.cache;
const manifest = pkg.manifest;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

fn runPublish(
    ctx_in: pkg_cli.RunContext,
    args: []const []const u8,
    out_buf: *Io.Writer.Allocating,
    err_buf: *Io.Writer.Allocating,
) u8 {
    var ctx = ctx_in;
    ctx.stdout = &out_buf.writer;
    ctx.stderr = &err_buf.writer;
    return pkg_cli.run(&ctx, "publish", args);
}

fn runSubcmd(
    ctx_in: pkg_cli.RunContext,
    subcmd: []const u8,
    args: []const []const u8,
    out_buf: *Io.Writer.Allocating,
    err_buf: *Io.Writer.Allocating,
) u8 {
    var ctx = ctx_in;
    ctx.stdout = &out_buf.writer;
    ctx.stderr = &err_buf.writer;
    return pkg_cli.run(&ctx, subcmd, args);
}

fn writeFileRel(dir: Dir, io: Io, rel: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(rel)) |parent| {
        try dir.createDirPath(io, parent);
    }
    try dir.writeFile(io, .{ .sub_path = rel, .data = data });
}

fn writeValidPkg(dir: Dir, io: Io, manifest_toml: []const u8, init_mah: []const u8) !void {
    try writeFileRel(dir, io, "mahina.toml", manifest_toml);
    try writeFileRel(dir, io, "init.mah", init_mah);
}

const valid_manifest =
    \\version = 1
    \\
    \\[package]
    \\name = "acme/greeter"
    \\version = "1.0.0"
    \\mahina = "0.2"
    \\license = "MIT"
    \\description = "tiny greeter"
    \\
;

const valid_init =
    \\local helper = require("./sub/helper")
    \\
    \\return {
    \\    greet = function(who)
    \\        return helper.prefix() .. who
    \\    end,
    \\}
    \\
;

const valid_helper =
    \\return {
    \\    prefix = function()
    \\        return "hello, "
    \\    end,
    \\}
    \\
;

// ---------------------------------------------------------------------------
// Local publish + read-back mock registry
// ---------------------------------------------------------------------------

const PublishedEntry = struct {
    ns: []u8,
    name: []u8,
    version: []u8,
    tar_gz: []u8,
    sha256: [64]u8,
    deleted: bool = false,
};

const PublishMockRegistry = struct {
    gpa: Allocator,
    expected_token: []const u8 = "ci-job-jwt-123",
    forced_status: ?[]const u8 = null,
    forced_body: []const u8 = "",
    forced_location: ?[]const u8 = null,
    put_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    get_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    last_auth: ?[]u8 = null,
    last_content_type: ?[]u8 = null,
    last_put_target: ?[]u8 = null,
    entries: std.ArrayList(PublishedEntry) = .empty,
    index_bufs: std.ArrayList([]u8) = .empty,

    fn init(gpa: Allocator) PublishMockRegistry {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *PublishMockRegistry) void {
        if (self.last_auth) |s| self.gpa.free(s);
        if (self.last_content_type) |s| self.gpa.free(s);
        if (self.last_put_target) |s| self.gpa.free(s);
        for (self.entries.items) |e| {
            self.gpa.free(e.ns);
            self.gpa.free(e.name);
            self.gpa.free(e.version);
            self.gpa.free(e.tar_gz);
        }
        self.entries.deinit(self.gpa);
        for (self.index_bufs.items) |b| self.gpa.free(b);
        self.index_bufs.deinit(self.gpa);
    }

    fn markDeleted(self: *PublishMockRegistry, ns: []const u8, name: []const u8, version: []const u8) !void {
        try self.entries.append(self.gpa, .{
            .ns = try self.gpa.dupe(u8, ns),
            .name = try self.gpa.dupe(u8, name),
            .version = try self.gpa.dupe(u8, version),
            .tar_gz = try self.gpa.alloc(u8, 0),
            .sha256 = @splat('0'),
            .deleted = true,
        });
    }

    fn handle(ctx: *anyopaque, _: Allocator, req: pkg_http.TestRequest) pkg_http.TestResponse {
        const self: *PublishMockRegistry = @ptrCast(@alignCast(ctx));
        if (req.user_agent == null or !std.mem.eql(u8, req.user_agent.?, "mahina")) {
            return .{ .status_line = "400 Bad Request", .body = "{\"message\":\"bad user-agent\"}" };
        }

        const prefix = "/api/v1/mahina/";
        if (!std.mem.startsWith(u8, req.target, prefix)) {
            return .{ .status_line = "404 Not Found", .body = "{\"message\":\"not found\"}" };
        }
        const rest = req.target[prefix.len..];

        if (std.mem.eql(u8, req.method, "PUT")) {
            _ = self.put_count.fetchAdd(1, .monotonic);
            if (self.last_auth) |old| self.gpa.free(old);
            self.last_auth = if (req.authorization) |a| (self.gpa.dupe(u8, a) catch null) else null;
            if (self.last_content_type) |old| self.gpa.free(old);
            self.last_content_type = if (req.content_type) |ct| (self.gpa.dupe(u8, ct) catch null) else null;
            if (self.last_put_target) |old| self.gpa.free(old);
            self.last_put_target = self.gpa.dupe(u8, req.target) catch null;

            if (self.forced_status) |st| {
                return .{
                    .status_line = st,
                    .content_type = "application/json",
                    .location = self.forced_location,
                    .body = self.forced_body,
                };
            }

            // Auth check
            const auth = req.authorization orelse return .{
                .status_line = "401 Unauthorized",
                .content_type = "application/json",
                .body = "{\"message\":\"missing authorization header\"}",
            };
            const bearer_prefix = "Bearer ";
            if (!std.mem.startsWith(u8, auth, bearer_prefix) or !std.mem.eql(u8, auth[bearer_prefix.len..], self.expected_token)) {
                return .{
                    .status_line = "401 Unauthorized",
                    .content_type = "application/json",
                    .body = "{\"message\":\"invalid job token\"}",
                };
            }

            // Parse <ns>/<name>/<ver>
            const s1 = std.mem.indexOfScalar(u8, rest, '/') orelse return .{
                .status_line = "400 Bad Request",
                .content_type = "application/json",
                .body = "{\"message\":\"bad path\"}",
            };
            const ns = rest[0..s1];
            const rem1 = rest[s1 + 1 ..];
            const s2 = std.mem.indexOfScalar(u8, rem1, '/') orelse return .{
                .status_line = "400 Bad Request",
                .content_type = "application/json",
                .body = "{\"message\":\"bad path\"}",
            };
            const name = rem1[0..s2];
            const version = rem1[s2 + 1 ..];

            // Validate archive bytes with our archive validator too.
            var val = archive.validateSlice(self.gpa, req.body) catch return .{
                .status_line = "400 Bad Request",
                .content_type = "application/json",
                .body = "{\"message\":\"archive validation failed\"}",
            };
            val.deinit();

            const sha = cache.sha256HexBytes(req.body);
            for (self.entries.items) |e| {
                if (std.mem.eql(u8, e.ns, ns) and std.mem.eql(u8, e.name, name) and std.mem.eql(u8, e.version, version)) {
                    if (e.deleted) {
                        return .{
                            .status_line = "409 Conflict",
                            .content_type = "application/json",
                            .body = "{\"message\":\"version was previously deleted and cannot be republished\"}",
                        };
                    }
                    if (std.mem.eql(u8, &e.sha256, &sha)) {
                        return .{
                            .status_line = "200 OK",
                            .content_type = "application/json",
                            .body = "{\"status\":\"unchanged\"}",
                        };
                    }
                    return .{
                        .status_line = "409 Conflict",
                        .content_type = "application/json",
                        .body = "{\"message\":\"version already exists with a different archive\"}",
                    };
                }
            }

            const entry: PublishedEntry = .{
                .ns = self.gpa.dupe(u8, ns) catch return .{ .status_line = "500 Internal Server Error" },
                .name = self.gpa.dupe(u8, name) catch return .{ .status_line = "500 Internal Server Error" },
                .version = self.gpa.dupe(u8, version) catch return .{ .status_line = "500 Internal Server Error" },
                .tar_gz = self.gpa.dupe(u8, req.body) catch return .{ .status_line = "500 Internal Server Error" },
                .sha256 = sha,
            };
            self.entries.append(self.gpa, entry) catch return .{ .status_line = "500 Internal Server Error" };
            return .{
                .status_line = "201 Created",
                .content_type = "application/json",
                .body = "{\"status\":\"created\"}",
            };
        }

        if (std.mem.eql(u8, req.method, "GET")) {
            _ = self.get_count.fetchAdd(1, .monotonic);
            const s1 = std.mem.indexOfScalar(u8, rest, '/') orelse return .{ .status_line = "404 Not Found" };
            const ns = rest[0..s1];
            const after_ns = rest[s1 + 1 ..];
            if (std.mem.indexOfScalar(u8, after_ns, '/')) |s2| {
                const name = after_ns[0..s2];
                const after_name = after_ns[s2 + 1 ..];
                if (!std.mem.endsWith(u8, after_name, "/download")) return .{ .status_line = "404 Not Found" };
                const version = after_name[0 .. after_name.len - "/download".len];
                for (self.entries.items) |e| {
                    if (!e.deleted and std.mem.eql(u8, e.ns, ns) and std.mem.eql(u8, e.name, name) and std.mem.eql(u8, e.version, version)) {
                        return .{ .status_line = "200 OK", .body = e.tar_gz };
                    }
                }
                return .{ .status_line = "404 Not Found" };
            } else {
                const name = after_ns;
                var ndj: Io.Writer.Allocating = .init(self.gpa);
                var found = false;
                for (self.entries.items) |e| {
                    if (!e.deleted and std.mem.eql(u8, e.ns, ns) and std.mem.eql(u8, e.name, name)) {
                        found = true;
                        ndj.writer.print(
                            "{{\"version\":\"{s}\",\"sha256\":\"{s}\",\"size\":{d},\"mahina\":\"0.2\",\"deps\":{{}},\"yanked\":false}}\n",
                            .{ e.version, e.sha256, e.tar_gz.len },
                        ) catch {
                            ndj.deinit();
                            return .{ .status_line = "500 Internal Server Error" };
                        };
                    }
                }
                if (!found) {
                    ndj.deinit();
                    return .{ .status_line = "404 Not Found" };
                }
                const owned = ndj.toOwnedSlice() catch {
                    ndj.deinit();
                    return .{ .status_line = "500 Internal Server Error" };
                };
                self.index_bufs.append(self.gpa, owned) catch {
                    self.gpa.free(owned);
                    return .{ .status_line = "500 Internal Server Error" };
                };
                return .{
                    .status_line = "200 OK",
                    .content_type = "application/x-ndjson",
                    .etag = "\"etag-pub\"",
                    .body = owned,
                };
            }
        }

        return .{ .status_line = "405 Method Not Allowed" };
    }
};

// ---------------------------------------------------------------------------
// 1. `--check` happy path + byte-for-byte determinism
// ---------------------------------------------------------------------------

test "publish: --check succeeds offline and produces byte-identical archives" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    // Copy A: create files in one order, include dotfiles and lockfile (must be skipped).
    try tmp.dir.createDirPath(io, "pkg_a");
    var dir_a = try tmp.dir.openDir(io, "pkg_a", .{});
    defer dir_a.close(io);
    try writeFileRel(dir_a, io, "mahina.toml", valid_manifest);
    try writeFileRel(dir_a, io, "init.mah", valid_init);
    try writeFileRel(dir_a, io, "sub/helper.mah", valid_helper);
    try writeFileRel(dir_a, io, "README.md", "# greeter\n");
    try writeFileRel(dir_a, io, "LICENSE", "MIT\n");
    try writeFileRel(dir_a, io, "mahina-packages.lock", "# lockfile skipped\n");
    try writeFileRel(dir_a, io, ".gothab/workflows/publish.yml", "name: publish\n");
    try writeFileRel(dir_a, io, "notes.txt", "disallowed extra file is skipped, not packed\n");

    // Copy B: reverse creation order, different directory name, different file mode on POSIX.
    try tmp.dir.createDirPath(io, "pkg_b");
    var dir_b = try tmp.dir.openDir(io, "pkg_b", .{});
    defer dir_b.close(io);
    try writeFileRel(dir_b, io, "LICENSE", "MIT\n");
    try writeFileRel(dir_b, io, "README.md", "# greeter\n");
    try writeFileRel(dir_b, io, "sub/helper.mah", valid_helper);
    try writeFileRel(dir_b, io, "init.mah", valid_init);
    try writeFileRel(dir_b, io, "mahina.toml", valid_manifest);
    if (builtin.os.tag != .windows) {
        var f = try dir_b.openFile(io, "init.mah", .{ .mode = .read_write });
        defer f.close(io);
        f.setPermissions(io, .fromMode(0o755)) catch {};
    }

    const root_a = try std.fs.path.join(gpa, &.{ tmp_abs, "pkg_a" });
    defer gpa.free(root_a);
    const root_b = try std.fs.path.join(gpa, &.{ tmp_abs, "pkg_b" });
    defer gpa.free(root_b);

    var err_a: Io.Writer.Allocating = .init(gpa);
    defer err_a.deinit();
    const out_a = try pkg_pack.packProject(gpa, io, root_a, &err_a.writer);
    var pk_a = switch (out_a) {
        .ok => |p| p,
        .refused => {
            std.debug.print("unexpected refusal A: {s}\n", .{err_a.written()});
            return error.UnexpectedRefusal;
        },
    };
    defer pk_a.deinit(gpa);

    var err_b: Io.Writer.Allocating = .init(gpa);
    defer err_b.deinit();
    const out_b = try pkg_pack.packProject(gpa, io, root_b, &err_b.writer);
    var pk_b = switch (out_b) {
        .ok => |p| p,
        .refused => {
            std.debug.print("unexpected refusal B: {s}\n", .{err_b.written()});
            return error.UnexpectedRefusal;
        },
    };
    defer pk_b.deinit(gpa);

    // Exact byte-for-byte determinism!
    try std.testing.expectEqualSlices(u8, pk_a.tar_gz, pk_b.tar_gz);
    try std.testing.expectEqualSlices(u8, &pk_a.sha256, &pk_b.sha256);
    try std.testing.expectEqual(@as(usize, 5), pk_a.files.len);
    try std.testing.expectEqualStrings("LICENSE", pk_a.files[0].path);
    try std.testing.expectEqualStrings("README.md", pk_a.files[1].path);
    try std.testing.expectEqualStrings("init.mah", pk_a.files[2].path);
    try std.testing.expectEqualStrings("mahina.toml", pk_a.files[3].path);
    try std.testing.expectEqualStrings("sub/helper.mah", pk_a.files[4].path);

    // Run CLI `mahina publish --check` with empty env (no token, no cache dir).
    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    var out_buf: Io.Writer.Allocating = .init(gpa);
    defer out_buf.deinit();
    var err_buf: Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();

    const code = runPublish(.{
        .gpa = gpa,
        .io = io,
        .environ_map = &env_map,
        .cwd = root_a,
        .stop_dir = tmp_abs,
        .stdout = undefined,
        .stderr = undefined,
    }, &.{"--check"}, &out_buf, &err_buf);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "acme/greeter@1.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), &pk_a.sha256) != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "sub/helper.mah") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), ".gothab") == null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "mahina-packages.lock") == null);
    try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "notes.txt") == null);
}

// ---------------------------------------------------------------------------
// 2. Every §9 refusal
// ---------------------------------------------------------------------------

test "publish: §9 manifest, dependency, compile, format, path, and cap refusals" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();

    const Case = struct {
        label: []const u8,
        manifest_toml: []const u8,
        init_mah: ?[]const u8 = "return 1\n",
        extra_path: ?[]const u8 = null,
        extra_content: []const u8 = "",
        extra2_path: ?[]const u8 = null,
        extra2_content: []const u8 = "",
        want_err: []const u8,
    };

    const cases = [_]Case{
        .{
            .label = "missing [package]",
            .manifest_toml = "version = 1\n",
            .want_err = "[package]",
        },
        .{
            .label = "missing license",
            .manifest_toml =
            \\version = 1
            \\[package]
            \\name = "acme/a"
            \\version = "1.0.0"
            \\mahina = "0.2"
            \\
            ,
            .want_err = "license",
        },
        .{
            .label = "whitespace-only license",
            .manifest_toml =
            \\version = 1
            \\[package]
            \\name = "acme/a"
            \\version = "1.0.0"
            \\mahina = "0.2"
            \\license = "   "
            \\
            ,
            .want_err = "license",
        },
        .{
            .label = "missing version",
            .manifest_toml =
            \\version = 1
            \\[package]
            \\name = "acme/a"
            \\mahina = "0.2"
            \\license = "MIT"
            \\
            ,
            .want_err = "version",
        },
        .{
            .label = "two-part version refused",
            .manifest_toml =
            \\version = 1
            \\[package]
            \\name = "acme/a"
            \\version = "1.0"
            \\mahina = "0.2"
            \\license = "MIT"
            \\
            ,
            .want_err = "X.Y.Z",
        },
        .{
            .label = "path dependency refused",
            .manifest_toml =
            \\version = 1
            \\[package]
            \\name = "acme/a"
            \\version = "1.0.0"
            \\mahina = "0.2"
            \\license = "MIT"
            \\[dependencies]
            \\local-dep = "path:../other"
            \\
            ,
            .want_err = "local path",
        },
        .{
            .label = "foreign registry dep from default registry refused",
            .manifest_toml =
            \\version = 1
            \\[package]
            \\name = "acme/a"
            \\version = "1.0.0"
            \\mahina = "0.2"
            \\license = "MIT"
            \\[registries]
            \\other = "https://other.example"
            \\[dependencies]
            \\lib = "other/lib@1.0"
            \\
            ,
            .want_err = "differs from this package's registry",
        },
        .{
            .label = "foreign registry dep from custom registry to default non-std refused",
            .manifest_toml =
            \\version = 1
            \\[package]
            \\name = "corp/a"
            \\version = "1.0.0"
            \\mahina = "0.2"
            \\license = "MIT"
            \\[registries]
            \\corp = "https://corp.example"
            \\[dependencies]
            \\lib = "acme/lib@1.0"
            \\
            ,
            .want_err = "differs from this package's registry",
        },
        .{
            .label = "missing init.mah",
            .manifest_toml = valid_manifest,
            .init_mah = null,
            .want_err = "init.mah",
        },
        .{
            .label = "parse error in .mah",
            .manifest_toml = valid_manifest,
            .init_mah = "local x =\n",
            .want_err = "expected an expression",
        },
        .{
            .label = "compile error in .mah",
            .manifest_toml = valid_manifest,
            .init_mah = "break\n",
            .want_err = "break",
        },
        .{
            .label = "unformatted .mah",
            .manifest_toml = valid_manifest,
            .init_mah = "return   {a=1,b=2}\n",
            .want_err = "mahina fmt",
        },
        .{
            .label = "ambiguous module pair at root",
            .manifest_toml = valid_manifest,
            .extra_path = "foo.mah",
            .extra_content = "return 1\n",
            .extra2_path = "foo/init.mah",
            .extra2_content = "return 2\n",
            .want_err = "ambiguous module",
        },
        .{
            .label = "ambiguous module pair in subdir",
            .manifest_toml = valid_manifest,
            .extra_path = "a/b.mah",
            .extra_content = "return 1\n",
            .extra2_path = "a/b/init.mah",
            .extra2_content = "return 2\n",
            .want_err = "ambiguous module",
        },
        .{
            .label = "windows reserved filename",
            .manifest_toml = valid_manifest,
            .extra_path = "con.mah",
            .extra_content = "return 1\n",
            .want_err = "invalid package file path",
        },
        .{
            .label = "file vs directory conflict",
            .manifest_toml = valid_manifest,
            .extra_path = "README",
            .extra_content = "hi\n",
            .extra2_path = "readme/sub.mah",
            .extra2_content = "return 1\n",
            .want_err = "conflicts",
        },
    };

    for (cases) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        try writeFileRel(tmp.dir, io, "mahina.toml", c.manifest_toml);
        if (c.init_mah) |im| try writeFileRel(tmp.dir, io, "init.mah", im);
        if (c.extra_path) |p| try writeFileRel(tmp.dir, io, p, c.extra_content);
        if (c.extra2_path) |p| try writeFileRel(tmp.dir, io, p, c.extra2_content);

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();

        const code = runPublish(.{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = tmp_abs,
            .stop_dir = tmp_abs,
            .stdout = undefined,
            .stderr = undefined,
        }, &.{"--check"}, &out_buf, &err_buf);
        if (code != 1) {
            std.debug.print("case '{s}' expected exit 1, got {d}; stdout={s} stderr={s}\n", .{
                c.label, code, out_buf.written(), err_buf.written(),
            });
            return error.ExpectedRefusal;
        }
        if (std.mem.indexOf(u8, err_buf.written(), c.want_err) == null) {
            std.debug.print("case '{s}' expected stderr containing '{s}', got:\n{s}\n", .{
                c.label, c.want_err, err_buf.written(),
            });
            return error.UnexpectedErrorMessage;
        }
    }

    // Positive check: custom-registry package depending on `std/*` IS allowed (§9).
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);
        try writeValidPkg(tmp.dir, io,
            \\version = 1
            \\[package]
            \\name = "corp/tool"
            \\version = "1.0.0"
            \\mahina = "0.2"
            \\license = "MIT"
            \\[registries]
            \\corp = "https://corp.example"
            \\[dependencies]
            \\csv = "std/csv@1.0"
            \\
        , "return 1\n");
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runPublish(.{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = tmp_abs,
            .stop_dir = tmp_abs,
            .stdout = undefined,
            .stderr = undefined,
        }, &.{"--check"}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "https://corp.example") != null);
    }

    // > 256 dependencies refused
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        var man: Io.Writer.Allocating = .init(gpa);
        defer man.deinit();
        try man.writer.writeAll(valid_manifest);
        try man.writer.writeAll("[dependencies]\n");
        for (0..257) |i| {
            try man.writer.print("d{d} = \"acme/dep-{d}@1.0\"\n", .{ i, i });
        }
        try writeValidPkg(tmp.dir, io, man.written(), "return 1\n");

        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const outcome = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
        try std.testing.expect(outcome == .refused);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "256") != null);
    }

    // > 256 KiB mahina.toml refused
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        var big: Io.Writer.Allocating = .init(gpa);
        defer big.deinit();
        try big.writer.writeAll(valid_manifest);
        while (big.written().len <= archive.max_manifest_bytes) {
            try big.writer.writeAll("# padding comment line to exceed 256 KiB manifest limit\n");
        }
        try writeValidPkg(tmp.dir, io, big.written(), "return 1\n");

        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const outcome = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
        try std.testing.expect(outcome == .refused);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "256") != null or std.mem.indexOf(u8, err_buf.written(), "limit") != null);
    }

    // > 2,000 files refused
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        try writeValidPkg(tmp.dir, io, valid_manifest, "return 1\n");
        try tmp.dir.createDirPath(io, "m");
        var mdir = try tmp.dir.openDir(io, "m", .{});
        defer mdir.close(io);
        var name_buf: [32]u8 = undefined;
        for (0..2000) |i| {
            const fname = try std.fmt.bufPrint(&name_buf, "f{d}.mah", .{i});
            try mdir.writeFile(io, .{ .sub_path = fname, .data = "return 1\n" });
        }

        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const outcome = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
        try std.testing.expect(outcome == .refused);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "2000") != null);
    }

    // > 4 MiB packed archive refused (incompressible pseudorandom README)
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        try writeValidPkg(tmp.dir, io, valid_manifest, "return 1\n");
        const rnd_buf = try gpa.alloc(u8, archive.max_packed_bytes + 256 * 1024);
        defer gpa.free(rnd_buf);
        var prng = std.Random.DefaultPrng.init(0x5eed1234);
        prng.random().bytes(rnd_buf);
        try writeFileRel(tmp.dir, io, "README", rnd_buf);

        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const outcome = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
        try std.testing.expect(outcome == .refused);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "4 MiB") != null or std.mem.indexOf(u8, err_buf.written(), "packed") != null);
    }

    // Symlink refused (POSIX)
    if (builtin.os.tag != .windows) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        try writeValidPkg(tmp.dir, io, valid_manifest, "return 1\n");
        try tmp.dir.symLink(io, "init.mah", "alias.mah", .{});

        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const outcome = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
        try std.testing.expect(outcome == .refused);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "symbolic links") != null);
    }
}

// ---------------------------------------------------------------------------
// 3. Gitignore filtering (fallback + real git worktree)
// ---------------------------------------------------------------------------

test "publish: gitignore excludes files both outside git and inside a git repo" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 3a: Outside git (.gitignore fallback, including dir rules, negation, and nested .gitignore)
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        try writeValidPkg(tmp.dir, io, valid_manifest, "return 1\n");
        try writeFileRel(tmp.dir, io, ".gitignore", "*.tmp.mah\nbuild/\n!keep.tmp.mah\n");
        try writeFileRel(tmp.dir, io, "scratch.tmp.mah", "broken syntax = =\n");
        try writeFileRel(tmp.dir, io, "keep.tmp.mah", "return 42\n");
        try writeFileRel(tmp.dir, io, "build/gen.mah", "broken syntax = =\n");
        try writeFileRel(tmp.dir, io, "sub/.gitignore", "local_only.mah\n");
        try writeFileRel(tmp.dir, io, "sub/local_only.mah", "broken syntax = =\n");
        try writeFileRel(tmp.dir, io, "sub/ok.mah", "return 7\n");

        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const out = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
        var pk = switch (out) {
            .ok => |p| p,
            .refused => {
                std.debug.print("fallback gitignore unexpected refusal: {s}\n", .{err_buf.written()});
                return error.UnexpectedRefusal;
            },
        };
        defer pk.deinit(gpa);

        var has_keep = false;
        var has_sub_ok = false;
        for (pk.files) |f| {
            try std.testing.expect(!std.mem.eql(u8, f.path, "scratch.tmp.mah"));
            try std.testing.expect(!std.mem.startsWith(u8, f.path, "build/"));
            try std.testing.expect(!std.mem.eql(u8, f.path, "sub/local_only.mah"));
            if (std.mem.eql(u8, f.path, "keep.tmp.mah")) has_keep = true;
            if (std.mem.eql(u8, f.path, "sub/ok.mah")) has_sub_ok = true;
        }
        try std.testing.expect(has_keep);
        try std.testing.expect(has_sub_ok);
    }

    // 3b: Inside a real `git init` repo (git check-ignore)
    if (builtin.os.tag != .windows) {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(tmp_abs);

        const init_res = std.process.run(gpa, io, .{
            .argv = &.{ "git", "init", "-q" },
            .cwd = .{ .path = tmp_abs },
        }) catch null;
        if (init_res) |ir| {
            defer gpa.free(ir.stdout);
            defer gpa.free(ir.stderr);
            if (ir.term == .exited and ir.term.exited == 0) {
                try writeValidPkg(tmp.dir, io, valid_manifest, "return 1\n");
                try writeFileRel(tmp.dir, io, ".gitignore", "ignored.mah\n/gen/\n");
                try writeFileRel(tmp.dir, io, "ignored.mah", "not valid syntax =\n");
                try writeFileRel(tmp.dir, io, "gen/bad.mah", "not valid syntax =\n");
                try writeFileRel(tmp.dir, io, "good.mah", "return 9\n");

                var err_buf: Io.Writer.Allocating = .init(gpa);
                defer err_buf.deinit();
                const out = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
                var pk = switch (out) {
                    .ok => |p| p,
                    .refused => {
                        std.debug.print("git check-ignore unexpected refusal: {s}\n", .{err_buf.written()});
                        return error.UnexpectedRefusal;
                    },
                };
                defer pk.deinit(gpa);

                var has_good = false;
                for (pk.files) |f| {
                    try std.testing.expect(!std.mem.eql(u8, f.path, "ignored.mah"));
                    try std.testing.expect(!std.mem.startsWith(u8, f.path, "gen/"));
                    if (std.mem.eql(u8, f.path, "good.mah")) has_good = true;
                }
                try std.testing.expect(has_good);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 4. Credential refusal invariants (no PAT fallback, origin/HTTPS checks)
// ---------------------------------------------------------------------------

test "publish: refuses missing/mismatched/http credentials without contacting registry" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    try writeValidPkg(tmp.dir, io, valid_manifest, "return 1\n");

    // Write a credentials.toml PAT to XDG_CONFIG_HOME to prove publish NEVER uses it.
    try writeFileRel(tmp.dir, io, "xdg_cfg/mahina/credentials.toml",
        \\["https://gothab.io"]
        \\token = "pat-must-never-be-used-for-publish"
        \\
    );
    const xdg_cfg = try std.fs.path.join(gpa, &.{ tmp_abs, "xdg_cfg" });
    defer gpa.free(xdg_cfg);

    var mock = PublishMockRegistry.init(gpa);
    defer mock.deinit();
    var srv = try pkg_http.LoopbackTestServer.start(gpa, io, &mock, PublishMockRegistry.handle);
    defer srv.stop();
    const srv_origin = try srv.originAlloc(gpa);
    defer gpa.free(srv_origin);

    const EnvPair = struct { k: []const u8, v: []const u8 };
    const Case = struct {
        label: []const u8,
        envs: []const EnvPair,
        want_err: []const u8,
    };

    const cases = [_]Case{
        .{
            .label = "no CI token (PAT in credentials.toml ignored)",
            .envs = &.{.{ .k = "XDG_CONFIG_HOME", .v = xdg_cfg }},
            .want_err = "no CI publish credential",
        },
        .{
            .label = "GITHUB_TOKEN without origin env",
            .envs = &.{.{ .k = "GITHUB_TOKEN", .v = "ghs_abc" }},
            .want_err = "GITHUB_SERVER_URL",
        },
        .{
            .label = "GOTHAB_TOKEN for wrong host",
            .envs = &.{
                .{ .k = "GOTHAB_TOKEN", .v = "jwt_other" },
                .{ .k = "GOTHAB_HOST", .v = "other.example" },
                .{ .k = "GOTHAB_PROTOCOL", .v = "https" },
            },
            .want_err = "refusing to send GOTHAB_TOKEN",
        },
        .{
            .label = "GOTHAB_TOKEN on http protocol",
            .envs = &.{
                .{ .k = "GOTHAB_TOKEN", .v = "jwt_http" },
                .{ .k = "GOTHAB_HOST", .v = "gothab.io" },
                .{ .k = "GOTHAB_PROTOCOL", .v = "http" },
            },
            .want_err = "non-https",
        },
        .{
            .label = "MAHINA_TOKEN for wrong origin",
            .envs = &.{
                .{ .k = "MAHINA_TOKEN", .v = "tok" },
                .{ .k = "MAHINA_TOKEN_ORIGIN", .v = "https://other.example" },
            },
            .want_err = "refusing to send MAHINA_TOKEN",
        },
    };

    for (cases) |c| {
        var env_map = std.process.Environ.Map.init(gpa);
        defer env_map.deinit();
        for (c.envs) |kv| try env_map.put(kv.k, kv.v);

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();

        const code = runPublish(.{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = tmp_abs,
            .stop_dir = tmp_abs,
            .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
            .stdout = undefined,
            .stderr = undefined,
        }, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 1), code);
        if (std.mem.indexOf(u8, err_buf.written(), c.want_err) == null) {
            std.debug.print("cred case '{s}' expected '{s}', got: {s}\n", .{ c.label, c.want_err, err_buf.written() });
            return error.UnexpectedErrorMessage;
        }
    }

    // Zero HTTP requests must have been attempted!
    try std.testing.expectEqual(@as(usize, 0), mock.put_count.load(.monotonic));
}

// ---------------------------------------------------------------------------
// 5. Mock registry upload: 201, idempotent 200, 409, all server errors, 307 redirect refusal
// ---------------------------------------------------------------------------

test "publish: 201 Created, idempotent 200 OK, 409 conflicts, server errors, and redirect refusal" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    try writeValidPkg(tmp.dir, io, valid_manifest, valid_init);
    try writeFileRel(tmp.dir, io, "sub/helper.mah", valid_helper);

    var mock = PublishMockRegistry.init(gpa);
    defer mock.deinit();
    var srv = try pkg_http.LoopbackTestServer.start(gpa, io, &mock, PublishMockRegistry.handle);
    defer srv.stop();
    const srv_origin = try srv.originAlloc(gpa);
    defer gpa.free(srv_origin);

    // Secondary server to verify redirects are NEVER followed.
    var redir_target_mock = PublishMockRegistry.init(gpa);
    defer redir_target_mock.deinit();
    var redir_srv = try pkg_http.LoopbackTestServer.start(gpa, io, &redir_target_mock, PublishMockRegistry.handle);
    defer redir_srv.stop();
    const redir_origin = try redir_srv.originAlloc(gpa);
    defer gpa.free(redir_origin);
    const redir_loc = try std.fmt.allocPrint(gpa, "{s}/api/v1/mahina/acme/greeter/1.0.0", .{redir_origin});
    defer gpa.free(redir_loc);

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("GOTHAB_TOKEN", "ci-job-jwt-123");
    try env_map.put("GOTHAB_HOST", "gothab.io");
    try env_map.put("GOTHAB_PROTOCOL", "https");

    const base_ctx: pkg_cli.RunContext = .{
        .gpa = gpa,
        .io = io,
        .environ_map = &env_map,
        .cwd = tmp_abs,
        .stop_dir = tmp_abs,
        .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
        .stdout = undefined,
        .stderr = undefined,
    };

    // 5a: 201 Created
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runPublish(base_ctx, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "published acme/greeter@1.0.0") != null);
        try std.testing.expectEqualStrings("Bearer ci-job-jwt-123", mock.last_auth.?);
        try std.testing.expectEqualStrings("application/gzip", mock.last_content_type.?);
        try std.testing.expectEqualStrings("/api/v1/mahina/acme/greeter/1.0.0", mock.last_put_target.?);
    }

    // 5b: Idempotent 200 OK repeat
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runPublish(base_ctx, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "already published") != null);
    }

    // 5c: 409 Conflict (same version, different bytes)
    {
        try writeFileRel(tmp.dir, io, "README.md", "changed bytes\n");
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runPublish(base_ctx, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "HTTP 409") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "different archive") != null);
    }

    // 5d: 409 Conflict (tombstoned / deleted version)
    {
        try mock.markDeleted("acme", "greeter", "2.0.0");
        try writeFileRel(tmp.dir, io, "mahina.toml",
            \\version = 1
            \\[package]
            \\name = "acme/greeter"
            \\version = "2.0.0"
            \\mahina = "0.2"
            \\license = "MIT"
            \\
        );
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runPublish(base_ctx, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "HTTP 409") != null);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "previously deleted") != null);
    }

    // 5e: Server error matrix (400, 401, 403, 404, 413, 422, 503)
    const ErrCase = struct {
        status: []const u8,
        body: []const u8,
        want1: []const u8,
        want2: []const u8,
    };
    const err_cases = [_]ErrCase{
        .{ .status = "400 Bad Request", .body = "{\"message\":\"missing dependency std/foo\"}", .want1 = "HTTP 400", .want2 = "missing dependency std/foo" },
        .{ .status = "401 Unauthorized", .body = "{\"message\":\"expired job token\"}", .want1 = "HTTP 401", .want2 = "expired job token" },
        .{ .status = "403 Forbidden", .body = "{\"message\":\"version_from_ref mismatch\"}", .want1 = "HTTP 403", .want2 = "version_from_ref mismatch" },
        .{ .status = "404 Not Found", .body = "{\"message\":\"namespace not found\"}", .want1 = "HTTP 404", .want2 = "namespace not found" },
        .{ .status = "413 Payload Too Large", .body = "{\"message\":\"namespace storage quota exceeded\"}", .want1 = "HTTP 413", .want2 = "storage quota" },
        .{ .status = "422 Unprocessable Entity", .body = "{\"message\":\"provenance mismatch\"}", .want1 = "HTTP 422", .want2 = "provenance mismatch" },
        .{ .status = "503 Service Unavailable", .body = "{\"message\":\"signing key unavailable\"}", .want1 = "HTTP 503", .want2 = "signing key unavailable" },
    };

    for (err_cases) |ec| {
        mock.forced_status = ec.status;
        mock.forced_body = ec.body;
        mock.forced_location = null;

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();

        const code = runPublish(base_ctx, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), ec.want1) != null);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), ec.want2) != null);
    }

    // 5f: Redirect refusal (307 & 308) — MUST NOT follow redirect!
    for ([_][]const u8{ "307 Temporary Redirect", "308 Permanent Redirect" }) |st| {
        mock.forced_status = st;
        mock.forced_body = "";
        mock.forced_location = redir_loc;

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();

        const code = runPublish(base_ctx, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "redirect") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), redir_target_mock.put_count.load(.monotonic));
}

// ---------------------------------------------------------------------------
// 6. Full end-to-end: publish -> add -> install --locked -> require() in VM
// ---------------------------------------------------------------------------

test "publish: end-to-end publish -> add -> install -> require() runs published package" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    // Prepare publisher package
    try tmp.dir.createDirPath(io, "pub_pkg");
    var pub_dir = try tmp.dir.openDir(io, "pub_pkg", .{});
    defer pub_dir.close(io);
    try writeValidPkg(pub_dir, io, valid_manifest, valid_init);
    try writeFileRel(pub_dir, io, "sub/helper.mah", valid_helper);

    // Prepare consumer project
    try tmp.dir.createDirPath(io, "consumer");
    var cons_dir = try tmp.dir.openDir(io, "consumer", .{});
    defer cons_dir.close(io);
    try writeFileRel(cons_dir, io, "mahina.toml", "version = 1\n");
    try writeFileRel(cons_dir, io, "main.mah",
        \\local g = require("greeter")
        \\print(g.greet("mahina"))
        \\
    );

    const pub_root = try std.fs.path.join(gpa, &.{ tmp_abs, "pub_pkg" });
    defer gpa.free(pub_root);
    const cons_root = try std.fs.path.join(gpa, &.{ tmp_abs, "consumer" });
    defer gpa.free(cons_root);
    const pkg_cache = try std.fs.path.join(gpa, &.{ tmp_abs, "cache", "packages" });
    defer gpa.free(pkg_cache);
    const idx_cache = try std.fs.path.join(gpa, &.{ tmp_abs, "cache", "indexes" });
    defer gpa.free(idx_cache);
    const lock_dir = try std.fs.path.join(gpa, &.{ tmp_abs, "cache", "locks" });
    defer gpa.free(lock_dir);

    var mock = PublishMockRegistry.init(gpa);
    defer mock.deinit();
    var srv = try pkg_http.LoopbackTestServer.start(gpa, io, &mock, PublishMockRegistry.handle);
    defer srv.stop();
    const srv_origin = try srv.originAlloc(gpa);
    defer gpa.free(srv_origin);

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("GOTHAB_TOKEN", "ci-job-jwt-123");
    try env_map.put("GOTHAB_HOST", "gothab.io");
    try env_map.put("GOTHAB_PROTOCOL", "https");

    // Step 1: mahina publish
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runPublish(.{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = pub_root,
            .stop_dir = tmp_abs,
            .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
            .stdout = undefined,
            .stderr = undefined,
        }, &.{}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    // Step 2: mahina add acme/greeter (anonymous consumer env)
    var cons_env = std.process.Environ.Map.init(gpa);
    defer cons_env.deinit();
    var empty_creds = pkg.credentials.Store.initEmpty(gpa);
    defer empty_creds.deinit();
    const cons_ctx: pkg_cli.RunContext = .{
        .gpa = gpa,
        .io = io,
        .environ_map = &cons_env,
        .cwd = cons_root,
        .stop_dir = tmp_abs,
        .pkg_cache_root = pkg_cache,
        .index_cache_root = idx_cache,
        .lock_dir_root = lock_dir,
        .current_mahina_override = "0.2.0",
        .creds_override = &empty_creds,
        .origin_rewrite = .{ .from = manifest.default_registry_origin, .to = srv_origin },
        .stdout = undefined,
        .stderr = undefined,
    };
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runSubcmd(cons_ctx, "add", &.{"acme/greeter"}, &out_buf, &err_buf);
        if (code != 0) {
            std.debug.print("add failed: {s}\n", .{err_buf.written()});
            return error.AddFailed;
        }
    }

    // Step 3: mahina install --locked
    {
        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const code = runSubcmd(cons_ctx, "install", &.{"--locked"}, &out_buf, &err_buf);
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    // Step 4: Load project and execute main.mah with require("greeter") in VM!
    const main_path = try std.fs.path.join(gpa, &.{ cons_root, "main.mah" });
    defer gpa.free(main_path);
    var loaded_res = try pkg.project.loadForScript(gpa, io, main_path, .{
        .stop_dir = tmp_abs,
        .cache_root = pkg_cache,
    });
    defer loaded_res.deinit(gpa);
    const loaded_proj = switch (loaded_res) {
        .loaded => |*p| p,
        .none => return error.ExpectedLoadedProject,
        .err => |msg| {
            std.debug.print("loadForScript error: {s}\n", .{msg});
            return error.LoadProjectFailed;
        },
    };

    const main_raw = try Dir.cwd().readFileAlloc(io, main_path, gpa, .limited(64 * 1024));
    defer gpa.free(main_raw);
    const main_src = try gpa.dupeSentinel(u8, main_raw, 0);
    defer gpa.free(main_src);

    var vm_out: Io.Writer.Allocating = .init(gpa);
    defer vm_out.deinit();
    var vm = try mahina.interp.Vm.init(gpa);
    defer vm.deinit();
    vm.out = &vm_out.writer;
    try vm.setPackageMap(loaded_proj.map, loaded_proj.reader());

    var diags = mahina.diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var ast = try mahina.parser.parse(gpa, main_src, &diags);
    defer ast.deinit();
    try std.testing.expect(!diags.hasErrors());
    var compiled = try mahina.compiler.compileWithOptions(gpa, vm.heap, main_src, ast.root, &diags, .{
        .known_globals = &mahina.interp.builtin_global_names,
    });
    defer compiled.deinit();
    try std.testing.expect(!diags.hasErrors());

    _ = try vm.run(compiled.proto);
    try std.testing.expectEqualStrings("hello, mahina\n", vm_out.written());
}

// ---------------------------------------------------------------------------
// 7. Real local TLS HTTPS PUT tests (POSIX with `openssl` available)
// ---------------------------------------------------------------------------

fn runOpenssl(gpa: Allocator, io: Io, argv: []const []const u8) !bool {
    const res = std.process.run(gpa, io, .{ .argv = argv }) catch return false;
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    return res.term == .exited and res.term.exited == 0;
}

fn pickFreeLoopbackPort(io: Io) !u16 {
    const addr = Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var srv = try addr.listen(io, .{ .reuse_address = true });
    defer srv.deinit(io);
    return srv.socket.address.getPort();
}

const TlsPutResponder = struct {
    child: std.process.Child,
    worker: ?Io.Future(void) = null,

    fn start(
        self: *TlsPutResponder,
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
                    "-quiet",  "-naccept",
                    "1",
                },
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .ignore,
            }),
            .worker = null,
        };
        errdefer self.child.kill(io);

        const W = struct {
            fn parseContentLength(hdrs: []const u8) usize {
                var it = std.mem.splitSequence(u8, hdrs, "\r\n");
                while (it.next()) |line| {
                    if (line.len > 15 and std.ascii.eqlIgnoreCase(line[0..15], "content-length:")) {
                        return std.fmt.parseInt(usize, std.mem.trim(u8, line[15..], " \t"), 10) catch 0;
                    }
                }
                return 0;
            }

            fn run(gpa_: Allocator, io_: Io, ch: *std.process.Child, resp: []const u8, out: *std.ArrayList(u8)) void {
                var got_req = false;
                if (ch.stdout) |out_f| {
                    var rbuf: [2048]u8 = undefined;
                    var r = out_f.reader(io_, &rbuf);
                    var header_end: ?usize = null;
                    var want_total: usize = 64 * 1024;
                    while (out.items.len < want_total) {
                        const avail = r.interface.peekGreedy(1) catch break;
                        const copy_len = @min(avail.len, want_total - out.items.len);
                        out.appendSlice(gpa_, avail[0..copy_len]) catch break;
                        r.interface.toss(copy_len);
                        if (header_end == null) {
                            if (std.mem.indexOf(u8, out.items, "\r\n\r\n")) |idx| {
                                header_end = idx + 4;
                                const cl = parseContentLength(out.items[0..idx]);
                                want_total = idx + 4 + cl;
                                if (out.items.len >= want_total) {
                                    got_req = true;
                                    break;
                                }
                            }
                        } else if (out.items.len >= want_total) {
                            got_req = true;
                            break;
                        }
                    }
                    if (header_end != null and out.items.len >= want_total) got_req = true;
                }
                if (got_req) {
                    if (ch.stdin) |in_f| {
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

        io.sleep(Io.Duration.fromMilliseconds(200), .awake) catch {};
        self.worker = try io.concurrent(W.run, .{ gpa, io, &self.child, response_bytes, captured_req });
    }

    fn finish(self: *TlsPutResponder, io: Io) void {
        if (self.worker) |*w| {
            w.await(io);
            self.worker = null;
        }
        _ = self.child.wait(io) catch {
            self.child.kill(io);
        };
    }

    fn stop(self: *TlsPutResponder, io: Io) void {
        if (self.worker) |*w| {
            w.cancel(io);
            self.worker = null;
        }
        self.child.kill(io);
    }
};

test "publish: real HTTPS PUT sends auth only to matching origin and refuses redirects/http" {
    if (builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Skip cleanly if openssl is not installed in the test environment.
    if (!try runOpenssl(gpa, io, &.{ "openssl", "version" })) return;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const ca_key = try std.fs.path.join(gpa, &.{ tmp_abs, "ca.key" });
    defer gpa.free(ca_key);
    const ca_crt = try std.fs.path.join(gpa, &.{ tmp_abs, "ca.crt" });
    defer gpa.free(ca_crt);
    const leaf_key = try std.fs.path.join(gpa, &.{ tmp_abs, "leaf.key" });
    defer gpa.free(leaf_key);
    const leaf_csr = try std.fs.path.join(gpa, &.{ tmp_abs, "leaf.csr" });
    defer gpa.free(leaf_csr);
    const leaf_crt = try std.fs.path.join(gpa, &.{ tmp_abs, "leaf.crt" });
    defer gpa.free(leaf_crt);
    const leaf_ext = try std.fs.path.join(gpa, &.{ tmp_abs, "leaf.ext" });
    defer gpa.free(leaf_ext);

    try writeFileRel(tmp.dir, io, "leaf.ext", "basicConstraints=CA:FALSE\nsubjectAltName=IP:127.0.0.1,DNS:localhost\n");
    try std.testing.expect(try runOpenssl(gpa, io, &.{ "openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", ca_key, "-out", ca_crt, "-days", "1", "-subj", "/CN=Mahina Publish Test CA" }));
    try std.testing.expect(try runOpenssl(gpa, io, &.{ "openssl", "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", leaf_key, "-out", leaf_csr, "-subj", "/CN=localhost" }));
    try std.testing.expect(try runOpenssl(gpa, io, &.{ "openssl", "x509", "-req", "-in", leaf_csr, "-CA", ca_crt, "-CAkey", ca_key, "-CAcreateserial", "-out", leaf_crt, "-days", "1", "-extfile", leaf_ext }));

    // 7a: Direct pkg_http.Client.putBytes invariants (no connection made!)
    {
        var client = try pkg_http.Client.init(gpa, io, .{ .custom_ca_cert_path = ca_crt });
        defer client.deinit();
        var resp_buf: Io.Writer.Allocating = .init(gpa);
        defer resp_buf.deinit();

        // Refuses http:// with auth_bearer
        try std.testing.expectError(error.InsecureAuthOrigin, client.putBytes(&resp_buf.writer, .{
            .url = "http://127.0.0.1:9/api/v1/mahina/acme/a/1.0.0",
            .body = "abc",
            .auth_origin = "http://127.0.0.1:9",
            .auth_bearer = "secret",
        }));

        // Refuses mismatched auth_origin
        try std.testing.expectError(error.AuthOriginMismatch, client.putBytes(&resp_buf.writer, .{
            .url = "https://127.0.0.1:9/api/v1/mahina/acme/a/1.0.0",
            .body = "abc",
            .auth_origin = "https://gothab.io",
            .auth_bearer = "secret",
        }));
    }

    // 7b: Real HTTPS `mahina publish` against https://127.0.0.1:<port> (NO origin_rewrite!)
    {
        const port = try pickFreeLoopbackPort(io);
        const tls_origin = try std.fmt.allocPrint(gpa, "https://127.0.0.1:{d}", .{port});
        defer gpa.free(tls_origin);
        const host_port = try std.fmt.allocPrint(gpa, "127.0.0.1:{d}", .{port});
        defer gpa.free(host_port);

        try tmp.dir.createDirPath(io, "tls_pkg");
        var pdir = try tmp.dir.openDir(io, "tls_pkg", .{});
        defer pdir.close(io);
        const man = try std.fmt.allocPrint(gpa,
            \\version = 1
            \\[package]
            \\name = "acme/tlsdemo"
            \\version = "0.1.0"
            \\mahina = "0.2"
            \\license = "MIT"
            \\[registries]
            \\acme = "{s}"
            \\
        , .{tls_origin});
        defer gpa.free(man);
        try writeValidPkg(pdir, io, man, "return 123\n");
        const pkg_root = try std.fs.path.join(gpa, &.{ tmp_abs, "tls_pkg" });
        defer gpa.free(pkg_root);

        // Compute expected archive bytes first.
        var perr: Io.Writer.Allocating = .init(gpa);
        defer perr.deinit();
        var pk = (try pkg_pack.packProject(gpa, io, pkg_root, &perr.writer)).ok;
        defer pk.deinit(gpa);

        var captured: std.ArrayList(u8) = .empty;
        defer captured.deinit(gpa);
        var tls_srv: TlsPutResponder = undefined;
        try tls_srv.start(
            gpa,
            io,
            port,
            leaf_crt,
            leaf_key,
            "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"ok\":true    }",
            &captured,
        );
        errdefer tls_srv.stop(io);

        var env_map = std.process.Environ.Map.init(gpa);
        defer env_map.deinit();
        try env_map.put("GOTHAB_TOKEN", "real-tls-jwt-999");
        try env_map.put("GOTHAB_HOST", host_port);
        try env_map.put("GOTHAB_PROTOCOL", "https");

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();

        const code = runPublish(.{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = pkg_root,
            .stop_dir = tmp_abs,
            .http_opts = .{ .custom_ca_cert_path = ca_crt },
            .stdout = undefined,
            .stderr = undefined,
        }, &.{}, &out_buf, &err_buf);
        tls_srv.finish(io);

        if (code != 0) {
            std.debug.print("real TLS publish failed: stderr={s}\n", .{err_buf.written()});
            return error.TlsPublishFailed;
        }
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "published acme/tlsdemo@0.1.0") != null);
        const sep = std.mem.indexOf(u8, captured.items, "\r\n\r\n") orelse return error.MissingHeaders;
        const hdrs = captured.items[0..sep];
        const body = captured.items[sep + 4 ..];
        try std.testing.expect(std.mem.indexOf(u8, hdrs, "PUT /api/v1/mahina/acme/tlsdemo/0.1.0 ") != null);
        try std.testing.expect(std.mem.indexOf(u8, hdrs, "Bearer real-tls-jwt-999") != null);
        try std.testing.expectEqualSlices(u8, pk.tar_gz, body);
    }

    // 7c: Real HTTPS 307 redirect on PUT is refused cleanly
    {
        const port = try pickFreeLoopbackPort(io);
        const url = try std.fmt.allocPrint(gpa, "https://127.0.0.1:{d}/api/v1/mahina/acme/tlsdemo/0.1.0", .{port});
        defer gpa.free(url);
        const origin = try std.fmt.allocPrint(gpa, "https://127.0.0.1:{d}", .{port});
        defer gpa.free(origin);

        var captured: std.ArrayList(u8) = .empty;
        defer captured.deinit(gpa);
        var tls_srv: TlsPutResponder = undefined;
        try tls_srv.start(
            gpa,
            io,
            port,
            leaf_crt,
            leaf_key,
            "HTTP/1.1 307 Temporary Redirect\r\nLocation: https://evil.example/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            &captured,
        );
        errdefer tls_srv.stop(io);

        var client = try pkg_http.Client.init(gpa, io, .{ .custom_ca_cert_path = ca_crt });
        defer client.deinit();
        var resp_buf: Io.Writer.Allocating = .init(gpa);
        defer resp_buf.deinit();

        const res = client.putBytes(&resp_buf.writer, .{
            .url = url,
            .body = "payload",
            .auth_origin = origin,
            .auth_bearer = "secret-jwt",
        });
        tls_srv.finish(io);
        try std.testing.expectError(error.RedirectNotAllowed, res);
    }

    // 7d: SSL_CERT_FILE in environ_map (exact CLI path via main.zig) trusts custom CA,
    // empty SSL_CERT_FILE is ignored, and missing SSL_CERT_FILE fails closed.
    {
        const port = try pickFreeLoopbackPort(io);
        const host_port = try std.fmt.allocPrint(gpa, "127.0.0.1:{d}", .{port});
        defer gpa.free(host_port);
        const origin = try std.fmt.allocPrint(gpa, "https://{s}", .{host_port});
        defer gpa.free(origin);

        const pkg_root = try std.fs.path.join(gpa, &.{ tmp_abs, "pkg-ssl-env" });
        defer gpa.free(pkg_root);
        const toml_src = try std.fmt.allocPrint(gpa,
            \\version = 1
            \\[package]
            \\name = "acme/tlsenv"
            \\version = "0.1.0"
            \\license = "MIT"
            \\mahina = "0.3"
            \\[registries]
            \\acme = "{s}"
            \\
        , .{origin});
        defer gpa.free(toml_src);
        try writeFileRel(tmp.dir, io, "pkg-ssl-env/mahina.toml", toml_src);
        try writeFileRel(tmp.dir, io, "pkg-ssl-env/init.mah", "return 123\n");

        var captured: std.ArrayList(u8) = .empty;
        defer captured.deinit(gpa);
        var tls_srv: TlsPutResponder = undefined;
        try tls_srv.start(
            gpa,
            io,
            port,
            leaf_crt,
            leaf_key,
            "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"ok\":true    }",
            &captured,
        );
        errdefer tls_srv.stop(io);

        var env_map = std.process.Environ.Map.init(gpa);
        defer env_map.deinit();
        try env_map.put("GOTHAB_TOKEN", "ssl-env-jwt");
        try env_map.put("GOTHAB_HOST", host_port);
        try env_map.put("GOTHAB_PROTOCOL", "https");
        try env_map.put("SSL_CERT_FILE", ca_crt);

        var out_buf: Io.Writer.Allocating = .init(gpa);
        defer out_buf.deinit();
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();

        const code = runPublish(.{
            .gpa = gpa,
            .io = io,
            .environ_map = &env_map,
            .cwd = pkg_root,
            .stop_dir = tmp_abs,
            .http_opts = .{ .environ_map = &env_map },
            .stdout = undefined,
            .stderr = undefined,
        }, &.{}, &out_buf, &err_buf);
        if (code != 0) {
            tls_srv.stop(io);
            std.debug.print("SSL_CERT_FILE TLS publish failed: stderr={s}\n", .{err_buf.written()});
            return error.TlsPublishFailed;
        }
        tls_srv.finish(io);
        try std.testing.expect(std.mem.indexOf(u8, out_buf.written(), "published acme/tlsenv@0.1.0") != null);

        // Missing SSL_CERT_FILE fails closed on Client.init.
        var bad_env = std.process.Environ.Map.init(gpa);
        defer bad_env.deinit();
        try bad_env.put("SSL_CERT_FILE", "/nonexistent/mahina-ca.pem");
        try std.testing.expectError(error.FileNotFound, pkg_http.Client.init(gpa, io, .{ .environ_map = &bad_env }));

        // Empty SSL_CERT_FILE is treated as unset.
        var empty_env = std.process.Environ.Map.init(gpa);
        defer empty_env.deinit();
        try empty_env.put("SSL_CERT_FILE", "");
        var empty_client = try pkg_http.Client.init(gpa, io, .{ .environ_map = &empty_env });
        empty_client.deinit();
    }
}

// ---------------------------------------------------------------------------
// 8. Review regression tests (git pathspec magic, fail-closed git, parent-ignored pkg)
// ---------------------------------------------------------------------------

test "publish: pathspec-magic filenames and git failures inside a git repo fail closed" {
    if (builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const init_res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "init", "-q" },
        .cwd = .{ .path = tmp_abs },
    }) catch return;
    defer gpa.free(init_res.stdout);
    defer gpa.free(init_res.stderr);
    if (init_res.term != .exited or init_res.term.exited != 0) return;

    try writeValidPkg(tmp.dir, io, valid_manifest, "return 1\n");
    try writeFileRel(tmp.dir, io, ".gitignore", "secret.mah\nREADME.md\n");
    try writeFileRel(tmp.dir, io, "secret.mah", "syntax error = =\n");
    try writeFileRel(tmp.dir, io, "README.md", "must stay ignored\n");
    // Filename that triggers git pathspec magic if passed unprefixed to `git check-ignore`.
    try writeFileRel(tmp.dir, io, ":(exclude)notes.txt", "disallowed file with magic prefix\n");

    // 8a: `:(exclude)notes.txt` must NOT cause exit 128 or leak ignored files into the archive.
    {
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const out = try pkg_pack.packProject(gpa, io, tmp_abs, &err_buf.writer);
        var pk = switch (out) {
            .ok => |p| p,
            .refused => {
                std.debug.print("unexpected refusal with :(exclude) file: {s}\n", .{err_buf.written()});
                return error.UnexpectedRefusal;
            },
        };
        defer pk.deinit(gpa);
        for (pk.files) |f| {
            try std.testing.expect(!std.mem.eql(u8, f.path, "secret.mah"));
            try std.testing.expect(!std.mem.eql(u8, f.path, "README.md"));
            try std.testing.expect(!std.mem.eql(u8, f.path, ":(exclude)notes.txt"));
        }
        try std.testing.expectEqual(@as(usize, 2), pk.files.len);
    }

    // 8b: Unrunnable `git` inside a git work tree MUST refuse to pack (fail closed).
    {
        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const out = try pkg_pack.packProjectWithOptions(gpa, io, tmp_abs, &err_buf.writer, .{
            .git_executable = "mahina-nonexistent-git-binary-for-test",
        });
        try std.testing.expect(out == .refused);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "inside a git repository") != null);
    }

    // 8c: `git check-ignore --stdin -z` exiting 128 MUST refuse to pack (never silently pack ignored files).
    {
        const fake_git_rel = ".fake-git.sh";
        const fake_git_script = try std.fmt.allocPrint(gpa,
            \\#!/bin/sh
            \\if [ "$1" = "rev-parse" ]; then
            \\  printf 'true\n{s}\n.git/info/exclude\n'
            \\  exit 0
            \\fi
            \\if [ "$1" = "check-ignore" ] && [ "$2" = "--no-index" ]; then
            \\  exit 1
            \\fi
            \\echo "fatal: simulated check-ignore failure" >&2
            \\exit 128
            \\
        , .{tmp_abs});
        defer gpa.free(fake_git_script);
        try writeFileRel(tmp.dir, io, fake_git_rel, fake_git_script);
        {
            var fg = try tmp.dir.openFile(io, fake_git_rel, .{ .mode = .read_write });
            defer fg.close(io);
            try fg.setPermissions(io, .fromMode(0o755));
        }

        const fake_git_abs = try std.fs.path.join(gpa, &.{ tmp_abs, fake_git_rel });
        defer gpa.free(fake_git_abs);

        var err_buf: Io.Writer.Allocating = .init(gpa);
        defer err_buf.deinit();
        const out = try pkg_pack.packProjectWithOptions(gpa, io, tmp_abs, &err_buf.writer, .{
            .git_executable = fake_git_abs,
        });
        try std.testing.expect(out == .refused);
        try std.testing.expect(std.mem.indexOf(u8, err_buf.written(), "exit 128") != null);
    }
}

test "publish: parent-ignored package directory preserves parent, info/exclude, global, and tracked git rules" {
    if (builtin.os.tag == .windows) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(tmp_abs);

    const init_res = std.process.run(gpa, io, .{
        .argv = &.{ "git", "init", "-q" },
        .cwd = .{ .path = tmp_abs },
    }) catch return;
    defer gpa.free(init_res.stdout);
    defer gpa.free(init_res.stderr);
    if (init_res.term != .exited or init_res.term.exited != 0) return;

    // Parent .gitignore ignores both `pkg/` itself AND `*.secret.mah`.
    try writeFileRel(tmp.dir, io, ".gitignore", "pkg/\n*.secret.mah\n");
    try writeFileRel(tmp.dir, io, ".git/info/exclude", "*.excl.mah\n");
    try writeFileRel(tmp.dir, io, "global_excludes", "*.glob.mah\n");
    const global_excl_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "global_excludes" });
    defer gpa.free(global_excl_abs);

    const cfg_res = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "config", "core.excludesFile", global_excl_abs },
        .cwd = .{ .path = tmp_abs },
    });
    defer gpa.free(cfg_res.stdout);
    defer gpa.free(cfg_res.stderr);
    try std.testing.expect(cfg_res.term == .exited and cfg_res.term.exited == 0);

    try tmp.dir.createDirPath(io, "pkg");
    var pdir = try tmp.dir.openDir(io, "pkg", .{});
    defer pdir.close(io);
    try writeValidPkg(pdir, io, valid_manifest, "return 1\n");
    try writeFileRel(pdir, io, ".gitignore", "local.mah\n!keep.secret.mah\n");
    // Ignored by parent, info/exclude, global excludes, and local .gitignore (invalid syntax to prove exclusion).
    try writeFileRel(pdir, io, "notes.secret.mah", "invalid = =\n");
    try writeFileRel(pdir, io, "foo.excl.mah", "invalid = =\n");
    try writeFileRel(pdir, io, "bar.glob.mah", "invalid = =\n");
    try writeFileRel(pdir, io, "local.mah", "invalid = =\n");
    // Re-included by local negation and force-tracked in git.
    try writeFileRel(pdir, io, "keep.secret.mah", "return 10\n");
    try writeFileRel(pdir, io, "tracked.secret.mah", "return 20\n");

    const add_res = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "add", "-f", "pkg/tracked.secret.mah" },
        .cwd = .{ .path = tmp_abs },
    });
    defer gpa.free(add_res.stdout);
    defer gpa.free(add_res.stderr);
    try std.testing.expect(add_res.term == .exited and add_res.term.exited == 0);

    const pkg_abs = try std.fs.path.join(gpa, &.{ tmp_abs, "pkg" });
    defer gpa.free(pkg_abs);

    var err_buf: Io.Writer.Allocating = .init(gpa);
    defer err_buf.deinit();
    const out = try pkg_pack.packProject(gpa, io, pkg_abs, &err_buf.writer);
    var pk = switch (out) {
        .ok => |p| p,
        .refused => {
            std.debug.print("unexpected refusal on parent-ignored pkg: {s}\n", .{err_buf.written()});
            return error.UnexpectedRefusal;
        },
    };
    defer pk.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 4), pk.files.len);
    try std.testing.expectEqualStrings("init.mah", pk.files[0].path);
    try std.testing.expectEqualStrings("keep.secret.mah", pk.files[1].path);
    try std.testing.expectEqualStrings("mahina.toml", pk.files[2].path);
    try std.testing.expectEqualStrings("tracked.secret.mah", pk.files[3].path);
}
