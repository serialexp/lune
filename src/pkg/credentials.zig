//! Registry credentials store (doc 92 §8).
//!
//! Tokens belong to one canonical `https://` origin (scheme, host, port):
//! - `~/.config/mahina/credentials.toml` (or `$XDG_CONFIG_HOME/mahina/credentials.toml`),
//!   required to have mode `0600` on POSIX (no group/other access).
//! - `MAHINA_TOKEN` env var applies to `MAHINA_TOKEN_ORIGIN` (canonicalized,
//!   defaulting to `https://gothab.io`), overriding `credentials.toml`.
//! - Non-`https://` origins NEVER receive a token.
//!
//! Format of `credentials.toml`:
//! ```toml
//! version = 1
//!
//! [tokens]
//! "https://gothab.io" = "tok_..."
//! ```

const std = @import("std");
const builtin = @import("builtin");
const manifest = @import("manifest.zig");
const toml_lex = @import("toml_lex.zig");

const Io = std.Io;
const Dir = Io.Dir;

pub const Error = error{
    InsecurePermissions,
    InvalidOrigin,
    NonHttpsOrigin,
    MalformedCredentials,
    IoFailed,
} || std.mem.Allocator.Error;

pub const Store = struct {
    arena: std.heap.ArenaAllocator,
    tokens: std.StringHashMapUnmanaged([]const u8) = .empty,

    pub fn initEmpty(gpa: std.mem.Allocator) Store {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Store) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Look up the bearer token for `origin`. Always returns `null` for
    /// non-`https://` origins (doc 92 §8).
    pub fn tokenForOrigin(self: *const Store, origin: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, origin, "https://")) return null;
        return self.tokens.get(origin);
    }

    /// Parse `credentials.toml` bytes into `self`.
    pub fn loadTomlSource(self: *Store, source: []const u8) Error!void {
        const a = self.arena.allocator();
        if (toml_lex.findInvalidUtf8(source) != null) return error.MalformedCredentials;

        var lex: toml_lex.Lexer = .{ .src = source, .a = a };
        var in_tokens = false;
        var saw_version = false;

        while (true) {
            lex.skipBlanks();
            const c = lex.peek() orelse break;
            if (c == '#') {
                lex.skipComment() catch |e| return mapLexError(e);
                continue;
            }
            if (c == '\n' or c == '\r') {
                lex.consumeNewline() catch |e| return mapLexError(e);
                continue;
            }

            if (c == '[') {
                lex.i += 1;
                lex.skipBlanks();
                const tbl = lex.bareKey() catch |e| return mapLexError(e);
                lex.skipBlanks();
                if (lex.peek() != ']') return error.MalformedCredentials;
                lex.i += 1;
                if (!(lex.endOfLine() catch |e| return mapLexError(e))) return error.MalformedCredentials;
                if (!std.mem.eql(u8, tbl, "tokens")) return error.MalformedCredentials;
                if (in_tokens) return error.MalformedCredentials;
                in_tokens = true;
                continue;
            }

            if (!in_tokens) {
                const key = lex.bareKey() catch |e| return mapLexError(e);
                if (!std.mem.eql(u8, key, "version") or saw_version) return error.MalformedCredentials;
                lex.skipBlanks();
                if (lex.peek() != '=') return error.MalformedCredentials;
                lex.i += 1;
                lex.skipBlanks();
                const v = lex.integer() catch |e| return mapLexError(e);
                if (v != 1) return error.MalformedCredentials;
                if (!(lex.endOfLine() catch |e| return mapLexError(e))) return error.MalformedCredentials;
                saw_version = true;
            } else {
                const raw_origin = lex.string() catch |e| return mapLexError(e);
                lex.skipBlanks();
                if (lex.peek() != '=') return error.MalformedCredentials;
                lex.i += 1;
                lex.skipBlanks();
                const tok = lex.string() catch |e| return mapLexError(e);
                if (tok.len == 0) return error.MalformedCredentials;
                if (!(lex.endOfLine() catch |e| return mapLexError(e))) return error.MalformedCredentials;

                const canon = try canonicalHttpsOrigin(a, raw_origin);
                if (self.tokens.contains(canon)) return error.MalformedCredentials;
                try self.tokens.put(a, canon, tok);
            }
        }
    }

    /// Apply `MAHINA_TOKEN` and `MAHINA_TOKEN_ORIGIN` from `env_map` (overriding
    /// `credentials.toml` for that origin).
    pub fn applyEnv(self: *Store, env_map: *const std.process.Environ.Map) Error!void {
        const raw_tok = env_map.get("MAHINA_TOKEN") orelse return;
        if (raw_tok.len == 0) return;

        const a = self.arena.allocator();
        const raw_origin = if (env_map.get("MAHINA_TOKEN_ORIGIN")) |o|
            (if (o.len > 0) o else manifest.default_registry_origin)
        else
            manifest.default_registry_origin;

        const canon = try canonicalHttpsOrigin(a, raw_origin);
        const tok_copy = try a.dupe(u8, raw_tok);
        try self.tokens.put(a, canon, tok_copy);
    }

    /// Load credentials from `~/.config/mahina/credentials.toml` (if present,
    /// verifying mode `0600` on POSIX) and then overlay `MAHINA_TOKEN` /
    /// `MAHINA_TOKEN_ORIGIN` from `env_map`.
    pub fn load(gpa: std.mem.Allocator, io: Io, env_map: *const std.process.Environ.Map) Error!Store {
        var store = Store.initEmpty(gpa);
        errdefer store.deinit();

        if (try credentialsFilePath(gpa, env_map)) |path| {
            defer gpa.free(path);
            if (Dir.cwd().openFile(io, path, .{ .mode = .read_only })) |f| {
                defer f.close(io);
                if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
                    const st = f.stat(io) catch return error.IoFailed;
                    if (st.permissions.toMode() & 0o077 != 0) {
                        return error.InsecurePermissions;
                    }
                }
                const bytes = Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024)) catch return error.IoFailed;
                defer gpa.free(bytes);
                try store.loadTomlSource(bytes);
            } else |err| switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => return error.IoFailed,
            }
        }

        try store.applyEnv(env_map);
        return store;
    }
};

pub fn credentialsFilePath(gpa: std.mem.Allocator, env_map: *const std.process.Environ.Map) std.mem.Allocator.Error!?[]u8 {
    if (env_map.get("XDG_CONFIG_HOME")) |x| if (x.len > 0 and x[0] == '/') {
        return try std.fs.path.join(gpa, &.{ x, "mahina", "credentials.toml" });
    };
    const home = env_map.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(gpa, &.{ home, ".config", "mahina", "credentials.toml" });
}

fn canonicalHttpsOrigin(a: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    const canon = switch (try manifest.validateRegistryOrigin(a, raw)) {
        .ok => try a.dupe(u8, raw),
        .non_canonical => |c| c,
        .invalid => return error.InvalidOrigin,
    };
    if (!std.mem.startsWith(u8, canon, "https://")) {
        return error.NonHttpsOrigin;
    }
    return canon;
}

fn mapLexError(e: toml_lex.Error) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Malformed => error.MalformedCredentials,
    };
}

/// Which environment variable supplied the publish credential.
pub const PublishTokenSource = enum {
    mahina_token,
    gothab_token,
    github_token,
};

/// Result of resolving a CI publish credential for a target registry origin.
///
/// Publishing is CI-only via trusted publishing (doc 92 §9, gothab
/// `mahina-registry.md`): this NEVER reads personal access tokens from
/// `credentials.toml`, NEVER sends a credential over non-`https://`, and NEVER
/// sends a credential to an origin other than the one it is bound to.
pub const PublishTokenResolution = union(enum) {
    ok: struct {
        token: []u8,
        origin: []const u8,
        source: PublishTokenSource,
    },
    /// No publish credential env var is set (`MAHINA_TOKEN`, `GOTHAB_TOKEN`, `GITHUB_TOKEN`).
    missing,
    /// Target registry origin is not `https://`.
    non_https_target,
    /// `GOTHAB_TOKEN` or `GITHUB_TOKEN` is set, but neither `GOTHAB_HOST` nor
    /// `GITHUB_SERVER_URL` identifies which origin owns it.
    missing_ci_origin: PublishTokenSource,
    /// The origin env var is syntactically invalid (e.g. contains a path or bad scheme).
    invalid_origin: []const u8,
    /// The credential's origin is `http://` rather than `https://`.
    non_https_token_origin: []const u8,
    /// The credential belongs to a different origin than `target_origin`.
    origin_mismatch: struct {
        token_origin: []const u8,
        source: PublishTokenSource,
    },

    pub fn deinit(self: *PublishTokenResolution, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |v| {
                std.crypto.secureZero(u8, v.token);
                gpa.free(v.token);
                gpa.free(v.origin);
            },
            .invalid_origin => |s| gpa.free(s),
            .non_https_token_origin => |s| gpa.free(s),
            .origin_mismatch => |m| gpa.free(m.token_origin),
            .missing, .non_https_target, .missing_ci_origin => {},
        }
        self.* = .missing;
    }
};

/// Resolve the CI publish credential for `target_origin` from `env_map`.
///
/// Precedence:
/// 1. `MAHINA_TOKEN` bound to `MAHINA_TOKEN_ORIGIN` (default `https://gothab.io`).
/// 2. `GOTHAB_TOKEN`, else `GITHUB_TOKEN` (injected automatically by gothab CI
///    jobs in `gothab-ci/src/runtime/orchestrator.rs`), bound to
///    `{GOTHAB_PROTOCOL:-https}://{GOTHAB_HOST}` when `GOTHAB_HOST` is set,
///    else `GITHUB_SERVER_URL`.
pub fn resolvePublishToken(
    gpa: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    target_origin: []const u8,
) std.mem.Allocator.Error!PublishTokenResolution {
    if (!std.mem.startsWith(u8, target_origin, "https://")) {
        return .non_https_target;
    }

    // 1. Explicit MAHINA_TOKEN override (doc 92 §8).
    if (nonEmptyEnv(env_map, "MAHINA_TOKEN")) |tok| {
        const raw_origin = nonEmptyEnv(env_map, "MAHINA_TOKEN_ORIGIN") orelse manifest.default_registry_origin;
        return checkBoundToken(gpa, tok, raw_origin, .mahina_token, target_origin);
    }

    // 2. Gothab CI job token (`GOTHAB_TOKEN`, or `GITHUB_TOKEN` fallback).
    const ci_tok: struct { token: []const u8, source: PublishTokenSource } = if (nonEmptyEnv(env_map, "GOTHAB_TOKEN")) |t|
        .{ .token = t, .source = .gothab_token }
    else if (nonEmptyEnv(env_map, "GITHUB_TOKEN")) |t|
        .{ .token = t, .source = .github_token }
    else
        return .missing;

    var raw_origin_owned: ?[]u8 = null;
    defer if (raw_origin_owned) |o| gpa.free(o);

    const raw_origin: []const u8 = if (nonEmptyEnv(env_map, "GOTHAB_HOST")) |host| blk: {
        const proto = nonEmptyEnv(env_map, "GOTHAB_PROTOCOL") orelse "https";
        const trimmed_host = std.mem.trimEnd(u8, host, "/");
        raw_origin_owned = try std.fmt.allocPrint(gpa, "{s}://{s}", .{ proto, trimmed_host });
        break :blk raw_origin_owned.?;
    } else if (nonEmptyEnv(env_map, "GITHUB_SERVER_URL")) |srv| blk: {
        break :blk std.mem.trimEnd(u8, srv, "/");
    } else {
        return .{ .missing_ci_origin = ci_tok.source };
    };

    return checkBoundToken(gpa, ci_tok.token, raw_origin, ci_tok.source, target_origin);
}

fn nonEmptyEnv(env_map: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const v = env_map.get(key) orelse return null;
    if (v.len == 0) return null;
    return v;
}

fn checkBoundToken(
    gpa: std.mem.Allocator,
    token: []const u8,
    raw_origin: []const u8,
    source: PublishTokenSource,
    target_origin: []const u8,
) std.mem.Allocator.Error!PublishTokenResolution {
    const canon = switch (try manifest.validateRegistryOrigin(gpa, raw_origin)) {
        .ok => try gpa.dupe(u8, raw_origin),
        .non_canonical => |c| c,
        .invalid => return .{ .invalid_origin = try gpa.dupe(u8, raw_origin) },
    };
    errdefer gpa.free(canon);

    if (!std.mem.startsWith(u8, canon, "https://")) {
        return .{ .non_https_token_origin = canon };
    }
    if (!std.mem.eql(u8, canon, target_origin)) {
        return .{ .origin_mismatch = .{ .token_origin = canon, .source = source } };
    }

    const tok_copy = try gpa.dupe(u8, token);
    return .{ .ok = .{ .token = tok_copy, .origin = canon, .source = source } };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "credentials: parses TOML, overrides with MAHINA_TOKEN, refuses http origins" {
    const gpa = std.testing.allocator;
    var store = Store.initEmpty(gpa);
    defer store.deinit();

    try store.loadTomlSource(
        \\version = 1
        \\
        \\[tokens]
        \\"https://gothab.io" = "file-tok"
        \\"HTTPS://Git.Acme.Dev:8443" = "acme-tok"
        \\
    );
    try std.testing.expectEqualStrings("file-tok", store.tokenForOrigin("https://gothab.io").?);
    try std.testing.expectEqualStrings("acme-tok", store.tokenForOrigin("https://git.acme.dev:8443").?);
    try std.testing.expectEqual(@as(?[]const u8, null), store.tokenForOrigin("http://gothab.io"));

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("MAHINA_TOKEN", "env-override");
    try store.applyEnv(&env);
    try std.testing.expectEqualStrings("env-override", store.tokenForOrigin("https://gothab.io").?);

    // Non-https origin in TOML or MAHINA_TOKEN_ORIGIN is rejected.
    var bad = Store.initEmpty(gpa);
    defer bad.deinit();
    try std.testing.expectError(error.NonHttpsOrigin, bad.loadTomlSource(
        \\version = 1
        \\[tokens]
        \\"http://insecure.example" = "secret"
        \\
    ));
}

test "credentials: enforces 0600 permissions on POSIX" {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    const xdg = try std.fs.path.join(gpa, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "cfg" });
    defer gpa.free(xdg);
    const mah_dir = try std.fs.path.join(gpa, &.{ xdg, "mahina" });
    defer gpa.free(mah_dir);
    try Dir.cwd().createDirPath(io, mah_dir);
    const cred_path = try std.fs.path.join(gpa, &.{ mah_dir, "credentials.toml" });
    defer gpa.free(cred_path);

    try Dir.cwd().writeFile(io, .{
        .sub_path = cred_path,
        .data = "version = 1\n[tokens]\n\"https://gothab.io\" = \"sec\"\n",
    });

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("XDG_CONFIG_HOME", xdg);

    // Group/world readable -> rejected
    try Dir.cwd().setFilePermissions(io, cred_path, Io.File.Permissions.fromMode(0o644), .{});
    try std.testing.expectError(error.InsecurePermissions, Store.load(gpa, io, &env));

    // Mode 0600 -> accepted
    try Dir.cwd().setFilePermissions(io, cred_path, Io.File.Permissions.fromMode(0o600), .{});
    var store = try Store.load(gpa, io, &env);
    defer store.deinit();
    try std.testing.expectEqualStrings("sec", store.tokenForOrigin("https://gothab.io").?);
}

test "credentials: resolvePublishToken binds MAHINA_TOKEN, GOTHAB_TOKEN, and GITHUB_TOKEN strictly by https origin" {
    const gpa = std.testing.allocator;

    // Empty env -> missing
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        var res = try resolvePublishToken(gpa, &env, "https://gothab.io");
        defer res.deinit(gpa);
        try std.testing.expect(res == .missing);
    }

    // Non-https target -> refused even with a token
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("MAHINA_TOKEN", "tok");
        var res = try resolvePublishToken(gpa, &env, "http://gothab.io");
        defer res.deinit(gpa);
        try std.testing.expect(res == .non_https_target);
    }

    // GOTHAB_TOKEN + GOTHAB_HOST + GOTHAB_PROTOCOL=https -> accepted for matching origin
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("GOTHAB_TOKEN", "ci-job-jwt");
        try env.put("GOTHAB_HOST", "GOTHAB.IO");
        try env.put("GOTHAB_PROTOCOL", "https");
        var res = try resolvePublishToken(gpa, &env, "https://gothab.io");
        defer res.deinit(gpa);
        try std.testing.expect(res == .ok);
        try std.testing.expectEqualStrings("ci-job-jwt", res.ok.token);
        try std.testing.expectEqualStrings("https://gothab.io", res.ok.origin);
        try std.testing.expectEqual(PublishTokenSource.gothab_token, res.ok.source);
    }

    // GOTHAB_TOKEN with GOTHAB_PROTOCOL=http -> refused
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("GOTHAB_TOKEN", "ci-job-jwt");
        try env.put("GOTHAB_HOST", "gothab.io");
        try env.put("GOTHAB_PROTOCOL", "http");
        var res = try resolvePublishToken(gpa, &env, "https://gothab.io");
        defer res.deinit(gpa);
        try std.testing.expect(res == .non_https_token_origin);
    }

    // GITHUB_TOKEN + GITHUB_SERVER_URL -> accepted only for that exact origin
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("GITHUB_TOKEN", "gh-job-jwt");
        try env.put("GITHUB_SERVER_URL", "https://git.acme.dev/");
        var ok_res = try resolvePublishToken(gpa, &env, "https://git.acme.dev");
        defer ok_res.deinit(gpa);
        try std.testing.expect(ok_res == .ok);
        try std.testing.expectEqualStrings("gh-job-jwt", ok_res.ok.token);
        try std.testing.expectEqual(PublishTokenSource.github_token, ok_res.ok.source);

        var bad_res = try resolvePublishToken(gpa, &env, "https://gothab.io");
        defer bad_res.deinit(gpa);
        try std.testing.expect(bad_res == .origin_mismatch);
        try std.testing.expectEqualStrings("https://git.acme.dev", bad_res.origin_mismatch.token_origin);
    }

    // GITHUB_TOKEN without GOTHAB_HOST or GITHUB_SERVER_URL -> refused (never leaks GitHub token to gothab.io)
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("GITHUB_TOKEN", "gh-unrelated");
        var res = try resolvePublishToken(gpa, &env, "https://gothab.io");
        defer res.deinit(gpa);
        try std.testing.expect(res == .missing_ci_origin);
    }

    // MAHINA_TOKEN takes precedence over GOTHAB_TOKEN and defaults origin to gothab.io
    {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("MAHINA_TOKEN", "explicit-tok");
        try env.put("GOTHAB_TOKEN", "ci-tok");
        try env.put("GOTHAB_HOST", "other.example");
        var res = try resolvePublishToken(gpa, &env, "https://gothab.io");
        defer res.deinit(gpa);
        try std.testing.expect(res == .ok);
        try std.testing.expectEqualStrings("explicit-tok", res.ok.token);
        try std.testing.expectEqual(PublishTokenSource.mahina_token, res.ok.source);
    }
}
