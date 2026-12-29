//! `mahina.toml`, the project and package manifest (doc 74 §7.4, doc 92 §3).
//!
//! Strict TOML 1.0 subset: `[table]` headers with bare names (no repeated
//! headers), `key = value` lines (no duplicate keys), basic strings (valid
//! UTF-8, no raw control characters other than tab, `\"`/`\\`/`\n`/`\t`
//! escapes), integers (no leading zeros), booleans, and single- or multi-line
//! arrays of strings, with `#` comments. Every file this reader accepts is
//! valid standard TOML 1.0 with the exact same meaning. Anything outside the
//! subset, or any unknown table/key, is a located error (1-based line and
//! column), never a guess.
//!
//! Two validation modes (doc 92 §3):
//! - `.project`: a project's own `mahina.toml`. Every table applies.
//! - `.installed_package`: an installed package's `mahina.toml`. Only
//!   `[package]` (requiring `name`, `version`, `mahina`) and `[dependencies]`
//!   (forbidding `path:`) count; the other known tables (`[runtime]`,
//!   `[globals]`, `[diagnostics]`, `[registries]`, `[native]`) are checked for
//!   valid syntax and known keys/types, then ignored.

const std = @import("std");
const system = @import("../system.zig");
const stdlib_package = @import("../stdlib/package.zig");
const toml_lex = @import("toml_lex.zig");
const ver = @import("version.zig");

pub const Version = ver.Version;

/// The only `version` this reader understands.
pub const version = 1;

/// The canonical default registry origin (`std/...` always comes from here).
pub const default_registry_origin = "https://gothab.io";

/// Maximum `[dependencies]` count accepted by the registry when publishing
/// (gothab `docs/design/mahina-registry.md` "Publishing").
pub const max_publish_dependencies: usize = 256;

/// Lua's default searchers, as `package.path` (`stdlib/package.zig`).
pub const default_package_path = [_][]const u8{ "./?.mah", "./?/init.mah", "./?.lua", "./?/init.lua" };

pub const Mode = enum {
    /// A project's own `mahina.toml`: every table applies.
    project,
    /// An installed package's `mahina.toml`: only `[package]` and
    /// `[dependencies]` count.
    installed_package,
};

pub const Global = struct {
    name: []const u8,
    description: []const u8,
};

pub const PackageId = struct {
    namespace: []const u8,
    name: []const u8,

    pub fn eql(a: PackageId, b: PackageId) bool {
        return std.mem.eql(u8, a.namespace, b.namespace) and std.mem.eql(u8, a.name, b.name);
    }
};

pub const PackageInfo = struct {
    name: ?PackageId = null,
    version: ?Version = null,
    /// Raw `[package].version` string from `mahina.toml`, preserved so
    /// `mahina publish` can require full SemVer (`X.Y.Z` / `X.Y.Z-pre`)
    /// matching the registry's `parse_package_version`.
    raw_version: ?[]const u8 = null,
    mahina: ?Version = null,
    description: ?[]const u8 = null,
    license: ?[]const u8 = null,
};

pub const DepSpec = union(enum) {
    registry: struct {
        id: PackageId,
        version: Version,
    },
    path: []const u8,
};

pub const Dependency = struct {
    key: []const u8,
    spec: DepSpec,
};

pub const Registry = struct {
    namespace: []const u8,
    origin: []const u8,
};

pub const Manifest = struct {
    // [runtime]
    cwd: []const u8 = ".",
    package_path: []const []const u8 = &default_package_path,
    /// The system groups the host enables (doc 65 §5.2): every one unless the
    /// config says, as `mahina run` gives every one unless `--system` says.
    system: system.Groups = .all,
    // [globals]
    globals: []const Global = &.{},
    // [diagnostics]
    suppress: []const []const u8 = &.{},
    // [package]
    package: ?PackageInfo = null,
    // [dependencies]
    dependencies: []const Dependency = &.{},
    // [registries]
    registries: []const Registry = &.{},
    // [native]
    native_packages: []const []const u8 = &.{},

    /// Look up the registry origin for `namespace` (`std` is always gothab.io).
    pub fn originFor(self: Manifest, namespace: []const u8) []const u8 {
        if (std.mem.eql(u8, namespace, "std")) return default_registry_origin;
        for (self.registries) |r| {
            if (std.mem.eql(u8, r.namespace, namespace)) return r.origin;
        }
        return default_registry_origin;
    }
};

/// What the editor's `initializationOptions` set over every folder's
/// `mahina.toml` (doc 74 §7.4). A setting with one value (`cwd`,
/// `package_path`, `system`) replaces the file's; a list of names
/// (`globals`, `suppress`) is added to the file's, so an editor-wide
/// suppression does not undo a project's own.
pub const Overrides = struct {
    cwd: ?[]const u8 = null,
    package_path: ?[]const []const u8 = null,
    system: ?system.Groups = null,
    globals: []const Global = &.{},
    suppress: []const []const u8 = &.{},

    /// `base` with these applied; new lists are allocated in `a`.
    pub fn apply(self: Overrides, a: std.mem.Allocator, base: Manifest) std.mem.Allocator.Error!Manifest {
        var out = base;
        if (self.cwd) |c| out.cwd = c;
        if (self.package_path) |pp| out.package_path = pp;
        if (self.system) |s| out.system = s;
        if (self.globals.len > 0) out.globals = try std.mem.concat(a, Global, &.{ base.globals, self.globals });
        if (self.suppress.len > 0) out.suppress = try std.mem.concat(a, []const u8, &.{ base.suppress, self.suppress });
        return out;
    }
};

/// Where a manifest is wrong: 1-based line and column, and what is wrong.
pub const Failure = toml_lex.Failure;
pub const Loc = toml_lex.Loc;

pub const Parsed = union(enum) {
    ok: Manifest,
    failed: Failure,
};

/// Self-owning parse result for callers without a long-lived arena.
pub const OwnedParsed = struct {
    arena: std.heap.ArenaAllocator,
    result: Parsed,

    pub fn deinit(self: *OwnedParsed) void {
        self.arena.deinit();
    }
};

/// Byte ranges for one entry inside `[dependencies]`, collected by the parser
/// so `manifest_edit` operates on exact spans without re-lexing the file.
pub const DepSpan = struct {
    key: []const u8,
    line_start: usize,
    line_end: usize,
    val_start: usize,
    val_end: usize,
};

/// Byte-range layout of `[dependencies]` in a parsed manifest.
pub const DepsLayout = struct {
    has_deps_table: bool = false,
    /// Byte offset right after the last entry line in `[dependencies]` (or
    /// right after the `[dependencies]` header line if the table is empty).
    insert_pos: usize = 0,
    /// Whether the line ending at `insert_pos` is already terminated by `\n`.
    insert_has_eol: bool = false,
    entries: []const DepSpan = &.{},

    pub fn find(self: DepsLayout, key: []const u8) ?DepSpan {
        for (self.entries) |e| {
            if (std.mem.eql(u8, e.key, key)) return e;
        }
        return null;
    }
};

pub const ParsedWithLayout = union(enum) {
    ok: struct {
        manifest: Manifest,
        deps_layout: DepsLayout,
    },
    failed: Failure,
};

pub const OwnedParsedWithLayout = struct {
    arena: std.heap.ArenaAllocator,
    result: ParsedWithLayout,

    pub fn deinit(self: *OwnedParsedWithLayout) void {
        self.arena.deinit();
    }
};

// ---- Shared validation helpers (used by manifest, manifest_edit, lockfile) ---

/// `[a-z][a-z0-9-]{0,63}`: valid key, namespace, and package name (doc 92 §3).
pub fn isValidIdent(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    if (s[0] < 'a' or s[0] > 'z') return false;
    for (s[1..]) |c| {
        const ok = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9') or c == '-';
        if (!ok) return false;
    }
    return true;
}

/// Parse `<namespace>/<name>` where both sides satisfy `isValidIdent`.
pub fn parsePackageId(s: []const u8) ?PackageId {
    const slash = std.mem.indexOfScalar(u8, s, '/') orelse return null;
    const ns = s[0..slash];
    const name = s[slash + 1 ..];
    if (!isValidIdent(ns) or !isValidIdent(name)) return null;
    return .{ .namespace = ns, .name = name };
}

/// Whether `name` is one of the runtime's built-in modules (`stdlib/package.zig`).
pub fn isBuiltinModule(name: []const u8) bool {
    return stdlib_package.isBuiltinModule(name);
}

pub const NormalizePathError = error{
    /// Syntactically invalid relative path (empty, absolute, `\`, `:`, control chars).
    InvalidPath,
    /// Path resolves to `.` (the manifest's own folder or the project root) or
    /// back to the path dependency's own folder.
    PointsToSelf,
    OutOfMemory,
};

/// Whether `s` is a syntactically valid relative path for a `path:` dependency:
/// non-empty, `/`-separated, no control characters, no leading `/`, no `\`, no `:`.
pub fn isValidRelativePath(s: []const u8) bool {
    if (s.len == 0) return false;
    if (s[0] == '/') return false;
    for (s) |c| {
        if (c < 0x20 or c == 0x7F or c == '\\' or c == ':') return false;
    }
    return true;
}

/// Whether `s` is already in canonical normalized relative folder form:
/// - passes `isValidRelativePath`
/// - not `"."`
/// - no empty segments (no trailing `/` or `//`)
/// - no `"."` segments anywhere
/// - `".."` segments may only appear at the front (never after a normal segment).
pub fn isNormalizedRelPath(s: []const u8) bool {
    if (!isValidRelativePath(s)) return false;
    var seen_normal = false;
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return false;
        if (std.mem.eql(u8, seg, ".")) return false;
        if (std.mem.eql(u8, seg, "..")) {
            if (seen_normal) return false;
        } else {
            seen_normal = true;
        }
    }
    return true;
}

/// Normalize a relative folder path (`./util`, `util/`, `a/../util` -> `util`).
/// Returns `error.PointsToSelf` if the path resolves to `.` (empty segment stack).
pub fn normalizeRelativePath(a: std.mem.Allocator, rel: []const u8) NormalizePathError![]u8 {
    if (!isValidRelativePath(rel)) return error.InvalidPath;
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(a);
    try pushPathSegments(a, &segs, rel);
    if (segs.items.len == 0) return error.PointsToSelf;
    return try joinSegments(a, segs.items);
}

/// Rebase a path dependency's own `path:` (`child_rel`, relative to `base_rel`)
/// onto the project root, returning a normalized path relative to the project.
/// Refuses paths that resolve to `.` (the project root) or to `base_rel` itself.
pub fn rebaseRelativePath(a: std.mem.Allocator, base_rel: []const u8, child_rel: []const u8) NormalizePathError![]u8 {
    const norm_base = try normalizeRelativePath(a, base_rel);
    defer a.free(norm_base);
    // Reject `path:.` / `path:a/..` in the child itself before joining.
    const norm_child = try normalizeRelativePath(a, child_rel);
    defer a.free(norm_child);

    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(a);
    try pushPathSegments(a, &segs, norm_base);
    try pushPathSegments(a, &segs, norm_child);
    if (segs.items.len == 0) return error.PointsToSelf;
    const joined = try joinSegments(a, segs.items);
    errdefer a.free(joined);
    if (std.mem.eql(u8, joined, norm_base)) return error.PointsToSelf;
    return joined;
}

fn pushPathSegments(a: std.mem.Allocator, segs: *std.ArrayList([]const u8), rel: []const u8) std.mem.Allocator.Error!void {
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0 and !std.mem.eql(u8, segs.items[segs.items.len - 1], "..")) {
                _ = segs.pop();
            } else {
                try segs.append(a, "..");
            }
        } else {
            try segs.append(a, seg);
        }
    }
}

fn joinSegments(a: std.mem.Allocator, segs: []const []const u8) std.mem.Allocator.Error![]u8 {
    var total: usize = 0;
    for (segs, 0..) |s, i| {
        if (i > 0) total += 1;
        total += s.len;
    }
    const out = try a.alloc(u8, total);
    var pos: usize = 0;
    for (segs, 0..) |s, i| {
        if (i > 0) {
            out[pos] = '/';
            pos += 1;
        }
        @memcpy(out[pos..][0..s.len], s);
        pos += s.len;
    }
    return out;
}

/// Whether `rel` is a valid relative path that resolves to `.`.
fn resolvesToSelf(rel: []const u8) bool {
    var normal_depth: usize = 0;
    var parent_count: usize = 0;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (normal_depth > 0) {
                normal_depth -= 1;
            } else {
                parent_count += 1;
            }
        } else {
            normal_depth += 1;
        }
    }
    return normal_depth == 0 and parent_count == 0;
}

/// Parse a dependency value: `path:<rel>` or `<namespace>/<name>@<version>`.
/// Refuses paths that resolve to `.` (the manifest's own folder).
pub fn parseDepValue(s: []const u8) ?DepSpec {
    if (std.mem.startsWith(u8, s, "path:")) {
        const rel = s["path:".len..];
        if (!isValidRelativePath(rel) or resolvesToSelf(rel)) return null;
        return .{ .path = rel };
    }
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return null;
    const id = parsePackageId(s[0..at]) orelse return null;
    const v = ver.parse(s[at + 1 ..]) orelse return null;
    return .{ .registry = .{ .id = id, .version = v } };
}

pub const OriginValidation = union(enum) {
    ok,
    /// Valid origin syntax, but not in canonical spelling; payload is the
    /// canonical form (lowercase scheme/host, RFC 5952 IPv6, default port omitted).
    non_canonical: []const u8,
    invalid,
};

/// Validate `s` as a canonical registry origin:
/// - lowercase scheme (`https://` or `http://`)
/// - lowercase hostname or RFC 5952 canonical bracketed IPv6 literal
/// - optional non-default port (`:443` forbidden on `https`, `:80` forbidden on `http`)
/// - no path, trailing slash, query, fragment, userinfo, or control characters.
///
/// If `s` is structurally valid but non-canonical (uppercase letters, default
/// port, or non-RFC-5952 IPv6), returns `.{ .non_canonical = canonical }` so
/// callers can report the exact canonical spelling.
pub fn validateRegistryOrigin(a: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error!OriginValidation {
    const sep = std.mem.indexOf(u8, s, "://") orelse return .invalid;
    const raw_scheme = s[0..sep];
    const scheme: []const u8 = if (std.ascii.eqlIgnoreCase(raw_scheme, "https"))
        "https"
    else if (std.ascii.eqlIgnoreCase(raw_scheme, "http"))
        "http"
    else
        return .invalid;
    const default_port: u16 = if (std.mem.eql(u8, scheme, "https")) 443 else 80;
    const rest = s[sep + 3 ..];
    if (rest.len == 0) return .invalid;

    var port: ?u16 = null;
    var port_str: ?[]const u8 = null;

    var canonical_host_buf: [64]u8 = undefined;
    var canonical_host: []const u8 = undefined;
    var is_ipv6 = false;
    var changed = !std.mem.eql(u8, raw_scheme, scheme);

    if (rest[0] == '[') {
        is_ipv6 = true;
        const close = std.mem.indexOfScalar(u8, rest, ']') orelse return .invalid;
        const raw_ip = rest[1..close];
        const groups = parseIpv6(raw_ip) orelse return .invalid;
        canonical_host = formatIpv6Canonical(groups, &canonical_host_buf);
        if (!std.mem.eql(u8, raw_ip, canonical_host)) changed = true;

        const after = rest[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return .invalid;
            port_str = after[1..];
        }
    } else {
        var host: []const u8 = undefined;
        if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
            host = rest[0..colon];
            port_str = rest[colon + 1 ..];
        } else {
            host = rest;
        }
        if (host.len == 0) return .invalid;
        if (host[0] == '.' or host[host.len - 1] == '.') return .invalid;
        var prev_dot = false;
        for (host) |c| {
            const is_dot = c == '.';
            const ok = is_dot or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '-';
            if (!ok) return .invalid;
            if (is_dot and prev_dot) return .invalid;
            if (c >= 'A' and c <= 'Z') changed = true;
            prev_dot = is_dot;
        }
        canonical_host = host;
    }

    if (port_str) |ps| {
        if (ps.len == 0 or ps.len > 5 or ps[0] == '0') return .invalid;
        for (ps) |c| {
            if (c < '0' or c > '9') return .invalid;
        }
        const parsed_port = std.fmt.parseInt(u32, ps, 10) catch return .invalid;
        if (parsed_port == 0 or parsed_port > 65535) return .invalid;
        const p16: u16 = @intCast(parsed_port);
        if (p16 == default_port) {
            changed = true;
            port = null;
        } else {
            port = p16;
        }
    }

    if (!changed) return .ok;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, scheme);
    try out.appendSlice(a, "://");
    if (is_ipv6) {
        try out.append(a, '[');
        try out.appendSlice(a, canonical_host);
        try out.append(a, ']');
    } else {
        for (canonical_host) |c| {
            try out.append(a, std.ascii.toLower(c));
        }
    }
    if (port) |p| {
        var pbuf: [8]u8 = undefined;
        const ps = std.fmt.bufPrint(&pbuf, ":{d}", .{p}) catch unreachable;
        try out.appendSlice(a, ps);
    }
    return .{ .non_canonical = try out.toOwnedSlice(a) };
}

/// Whether `s` is already a valid canonical registry origin.
pub fn isValidRegistryOrigin(s: []const u8) bool {
    var stack: [1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack);
    const res = validateRegistryOrigin(fba.allocator(), s) catch return false;
    return res == .ok;
}

fn parseIpv4Tail(s: []const u8) ?[2]u16 {
    var octets: [4]u8 = undefined;
    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |part| {
        if (idx >= 4 or part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        for (part) |c| {
            if (c < '0' or c > '9') return null;
        }
        const v = std.fmt.parseInt(u16, part, 10) catch return null;
        if (v > 255) return null;
        octets[idx] = @intCast(v);
        idx += 1;
    }
    if (idx != 4) return null;
    return .{
        (@as(u16, octets[0]) << 8) | octets[1],
        (@as(u16, octets[2]) << 8) | octets[3],
    };
}

fn parseIpv6Side(s: []const u8, allow_ipv4: bool, out: *[8]u16) ?usize {
    if (s.len == 0) return 0;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |part| {
        if (part.len == 0) return null;
        if (std.mem.indexOfScalar(u8, part, '.') != null) {
            if (!allow_ipv4 or it.peek() != null) return null;
            const pair = parseIpv4Tail(part) orelse return null;
            if (count + 2 > 8) return null;
            out[count] = pair[0];
            out[count + 1] = pair[1];
            count += 2;
        } else {
            if (part.len > 4 or count >= 8) return null;
            var val: u16 = 0;
            for (part) |c| {
                const d: u16 = if (c >= '0' and c <= '9')
                    c - '0'
                else if (c >= 'a' and c <= 'f')
                    c - 'a' + 10
                else if (c >= 'A' and c <= 'F')
                    c - 'A' + 10
                else
                    return null;
                val = (val << 4) | d;
            }
            out[count] = val;
            count += 1;
        }
    }
    return count;
}

fn parseIpv6(s: []const u8) ?[8]u16 {
    if (s.len == 0) return null;
    var groups: [8]u16 = @splat(0);
    if (std.mem.indexOf(u8, s, "::")) |dbl| {
        const left_str = s[0..dbl];
        const right_str = s[dbl + 2 ..];
        // At most one `::` allowed.
        if (std.mem.indexOf(u8, right_str, "::") != null) return null;
        var left: [8]u16 = undefined;
        var right: [8]u16 = undefined;
        const left_n = parseIpv6Side(left_str, false, &left) orelse return null;
        const right_n = parseIpv6Side(right_str, true, &right) orelse return null;
        // `::` must elide at least one 16-bit group.
        if (left_n + right_n >= 8) return null;
        @memcpy(groups[0..left_n], left[0..left_n]);
        @memcpy(groups[8 - right_n .. 8], right[0..right_n]);
        return groups;
    } else {
        const n = parseIpv6Side(s, true, &groups) orelse return null;
        if (n != 8) return null;
        return groups;
    }
}

/// Format an IPv6 address in RFC 5952 canonical text representation.
fn formatIpv6Canonical(groups: [8]u16, buf: *[64]u8) []const u8 {
    // RFC 5952 §5: IPv4-mapped addresses `::ffff:a.b.c.d`.
    if (groups[0] == 0 and groups[1] == 0 and groups[2] == 0 and groups[3] == 0 and groups[4] == 0 and groups[5] == 0xffff) {
        return std.fmt.bufPrint(buf, "::ffff:{d}.{d}.{d}.{d}", .{
            groups[6] >> 8,
            groups[6] & 0xff,
            groups[7] >> 8,
            groups[7] & 0xff,
        }) catch unreachable;
    }

    // RFC 5952 §4.2: longest run of >= 2 all-zero groups; earliest wins ties.
    var best_start: usize = 8;
    var best_len: usize = 0;
    var i: usize = 0;
    while (i < 8) {
        if (groups[i] != 0) {
            i += 1;
            continue;
        }
        const run_start = i;
        while (i < 8 and groups[i] == 0) : (i += 1) {}
        const run_len = i - run_start;
        if (run_len >= 2 and run_len > best_len) {
            best_start = run_start;
            best_len = run_len;
        }
    }

    var pos: usize = 0;
    var idx: usize = 0;
    while (idx < 8) {
        if (idx == best_start) {
            buf[pos] = ':';
            buf[pos + 1] = ':';
            pos += 2;
            idx += best_len;
            continue;
        }
        if (idx > 0 and idx != best_start + best_len) {
            buf[pos] = ':';
            pos += 1;
        }
        const s = std.fmt.bufPrint(buf[pos..], "{x}", .{groups[idx]}) catch unreachable;
        pos += s.len;
        idx += 1;
    }
    return buf[0..pos];
}

/// Return the 1-based line and column of the first invalid UTF-8 byte in `src`,
/// or `null` if `src` is valid UTF-8.
pub const findInvalidUtf8 = toml_lex.findInvalidUtf8;

/// The groups `names` lists, or the first name that is no group.
pub fn groupsOf(names: []const []const u8) union(enum) { ok: system.Groups, unknown: []const u8 } {
    var out: system.Groups = .none;
    for (names) |n| {
        const group = std.meta.stringToEnum(system.Group, n) orelse return .{ .unknown = n };
        switch (group) {
            inline else => |t| @field(out, @tagName(t)) = true,
        }
    }
    return .{ .ok = out };
}

fn hasControlChar(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7F) return true;
    }
    return false;
}

// ---- Parser ------------------------------------------------------------------

const Error = toml_lex.Error;
const Lexer = toml_lex.Lexer;
const LocatedString = toml_lex.LocatedString;

const Table = enum {
    root,
    runtime,
    globals,
    diagnostics,
    package,
    dependencies,
    registries,
    native,
};

fn parseHeader(l: *Lexer) Error!struct { table: Table, name: []const u8, col: u32 } {
    l.i += 1;
    l.skipBlanks();
    const at = l.column();
    const name = try l.bareKey();
    l.skipBlanks();
    if (l.peek() != ']') return l.fail("expected ']' after the table name", .{});
    l.i += 1;
    const table: Table = if (std.mem.eql(u8, name, "runtime"))
        .runtime
    else if (std.mem.eql(u8, name, "globals"))
        .globals
    else if (std.mem.eql(u8, name, "diagnostics"))
        .diagnostics
    else if (std.mem.eql(u8, name, "package"))
        .package
    else if (std.mem.eql(u8, name, "dependencies"))
        .dependencies
    else if (std.mem.eql(u8, name, "registries"))
        .registries
    else if (std.mem.eql(u8, name, "native"))
        .native
    else
        return l.failAt(l.line, at, "unknown table [{s}] (package, dependencies, registries, native, runtime, globals and diagnostics are the tables)", .{name});
    return .{ .table = table, .name = name, .col = at };
}

/// Parse `source` in `mode`. The result's slices live in `a`, which the caller
/// keeps for as long as the manifest is used (typically an `ArenaAllocator`).
pub fn parse(a: std.mem.Allocator, source: []const u8, mode: Mode) std.mem.Allocator.Error!Parsed {
    return switch (try parseWithLayout(a, source, mode)) {
        .ok => |r| .{ .ok = r.manifest },
        .failed => |f| .{ .failed = f },
    };
}

/// Parse `source` in `mode` and also return exact byte spans for `[dependencies]`.
pub fn parseWithLayout(a: std.mem.Allocator, source: []const u8, mode: Mode) std.mem.Allocator.Error!ParsedWithLayout {
    return parseWithLayoutScratch(a, a, source, mode);
}

fn parseWithLayoutScratch(out_a: std.mem.Allocator, scratch: std.mem.Allocator, source: []const u8, mode: Mode) std.mem.Allocator.Error!ParsedWithLayout {
    if (findInvalidUtf8(source)) |loc| {
        return .{ .failed = .{
            .line = loc.line,
            .column = loc.column,
            .message = try std.fmt.allocPrint(out_a, "invalid UTF-8", .{}),
        } };
    }
    var l: Lexer = .{ .a = out_a, .src = source };
    return parseInto(&l, scratch, mode) catch |e| switch (e) {
        error.Malformed => .{ .failed = l.failure },
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// Parse `source` into a self-owning `OwnedParsed` (frees everything on `deinit`).
pub fn parseOwned(gpa: std.mem.Allocator, source: []const u8, mode: Mode) std.mem.Allocator.Error!OwnedParsed {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const res: Parsed = switch (try parseWithLayoutScratch(arena.allocator(), gpa, source, mode)) {
        .ok => |r| .{ .ok = r.manifest },
        .failed => |f| .{ .failed = f },
    };
    return .{ .arena = arena, .result = res };
}

/// Parse `source` into a self-owning `OwnedParsedWithLayout` (frees everything on `deinit`).
pub fn parseOwnedWithLayout(gpa: std.mem.Allocator, source: []const u8, mode: Mode) std.mem.Allocator.Error!OwnedParsedWithLayout {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const res = try parseWithLayoutScratch(arena.allocator(), gpa, source, mode);
    return .{ .arena = arena, .result = res };
}

fn parseInto(l: *Lexer, scratch: std.mem.Allocator, mode: Mode) Error!ParsedWithLayout {
    var m: Manifest = .{};
    var globals: std.ArrayList(Global) = .empty;
    defer globals.deinit(scratch);
    var deps: std.ArrayList(Dependency) = .empty;
    defer deps.deinit(scratch);
    var dep_spans: std.ArrayList(DepSpan) = .empty;
    defer dep_spans.deinit(scratch);
    var deps_layout: DepsLayout = .{};
    var registries: std.ArrayList(Registry) = .empty;
    defer registries.deinit(scratch);
    var native_located: ?[]const LocatedString = null;
    defer if (native_located) |nl| l.a.free(nl);
    var pkg_info: PackageInfo = .{};
    var has_package_table = false;
    var pkg_header_loc: Loc = .{ .line = 1, .column = 1 };

    // Because repeated table headers are forbidden, a key can only duplicate
    // within the current table section. Clearing `seen` on each header avoids
    // allocating compound keys and keeps peak scratch O(keys in largest table).
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(scratch);
    var dep_keys: std.StringHashMapUnmanaged(void) = .empty;
    defer dep_keys.deinit(scratch);

    var seen_tables: [@typeInfo(Table).@"enum".field_names.len]bool = @splat(false);
    seen_tables[@backingInt(Table.root)] = true;
    var seen_version = false;
    var table: Table = .root;

    while (l.peek()) |c| {
        switch (c) {
            ' ', '\t' => l.skipBlanks(),
            '\n', '\r' => _ = try l.endOfLine(),
            '#' => _ = try l.endOfLine(),
            '[' => {
                const hdr = try parseHeader(l);
                if (seen_tables[@backingInt(hdr.table)]) {
                    return l.failAt(l.line, hdr.col, "table [{s}] is repeated", .{hdr.name});
                }
                seen_tables[@backingInt(hdr.table)] = true;
                table = hdr.table;
                seen.clearRetainingCapacity();
                if (table == .package) {
                    has_package_table = true;
                    pkg_header_loc = .{ .line = l.line, .column = hdr.col };
                }
                const had_eol = try l.endOfLine();
                if (table == .dependencies) {
                    deps_layout.has_deps_table = true;
                    deps_layout.insert_pos = l.i;
                    deps_layout.insert_has_eol = had_eol;
                }
            },
            else => {
                const entry_line_start = l.line_start;
                const key_line = l.line;
                const key_at = l.column();
                const key = try l.bareKey();
                l.skipBlanks();
                if (l.peek() != '=') return l.fail("expected '=' after '{s}'", .{key});
                l.i += 1;
                l.skipBlanks();
                if ((try seen.getOrPut(scratch, key)).found_existing) {
                    return l.failAt(key_line, key_at, "'{s}' is set twice", .{key});
                }
                const val_line = l.line;
                const val_at = l.column();
                var dep_span_pending: ?struct { key: []const u8, val_start: usize, val_end: usize } = null;

                switch (table) {
                    .root => {
                        if (!std.mem.eql(u8, key, "version")) return unknownKey(l, key_line, key_at, key, "the top level");
                        const v = try l.value();
                        if (v != .integer or v.integer != version) {
                            return l.failAt(key_line, key_at, "version must be {d}", .{version});
                        }
                        seen_version = true;
                    },
                    .runtime => {
                        if (std.mem.eql(u8, key, "cwd")) {
                            const s = try l.string();
                            if (mode == .project) m.cwd = s;
                        } else if (std.mem.eql(u8, key, "package_path")) {
                            const arr = try l.stringArray();
                            if (mode == .project) m.package_path = arr;
                        } else if (std.mem.eql(u8, key, "system")) {
                            const arr = try l.stringArray();
                            if (mode == .project) {
                                switch (groupsOf(arr)) {
                                    .ok => |g| m.system = g,
                                    .unknown => |n| return l.failAt(key_line, key_at, "unknown system group '{s}'", .{n}),
                                }
                            }
                        } else return unknownKey(l, key_line, key_at, key, "[runtime]");
                    },
                    .globals => {
                        const description = try l.string();
                        if (mode == .project) {
                            try globals.append(scratch, .{ .name = try l.a.dupe(u8, key), .description = description });
                        }
                    },
                    .diagnostics => {
                        if (!std.mem.eql(u8, key, "suppress")) return unknownKey(l, key_line, key_at, key, "[diagnostics]");
                        const arr = try l.stringArray();
                        if (mode == .project) m.suppress = arr;
                    },
                    .package => {
                        if (std.mem.eql(u8, key, "name")) {
                            const raw = try l.string();
                            pkg_info.name = parsePackageId(raw) orelse {
                                return l.failAt(val_line, val_at, "invalid package name '{s}' (expected namespace/name with [a-z][a-z0-9-]{{0,63}})", .{raw});
                            };
                        } else if (std.mem.eql(u8, key, "version")) {
                            const raw = try l.string();
                            pkg_info.version = ver.parse(raw) orelse {
                                return l.failAt(val_line, val_at, "invalid version '{s}' (expected X.Y, X.Y.Z, or X.Y.Z-pre without build metadata)", .{raw});
                            };
                            pkg_info.raw_version = raw;
                        } else if (std.mem.eql(u8, key, "mahina")) {
                            const raw = try l.string();
                            pkg_info.mahina = ver.parse(raw) orelse {
                                return l.failAt(val_line, val_at, "invalid mahina version '{s}' (expected X.Y, X.Y.Z, or X.Y.Z-pre without build metadata)", .{raw});
                            };
                        } else if (std.mem.eql(u8, key, "description")) {
                            pkg_info.description = try l.string();
                        } else if (std.mem.eql(u8, key, "license")) {
                            const raw = try l.string();
                            if (raw.len == 0 or hasControlChar(raw)) {
                                return l.failAt(val_line, val_at, "invalid license string", .{});
                            }
                            pkg_info.license = raw;
                        } else return unknownKey(l, key_line, key_at, key, "[package]");
                    },
                    .dependencies => {
                        if (!isValidIdent(key)) {
                            return l.failAt(key_line, key_at, "invalid dependency key '{s}' (must match [a-z][a-z0-9-]{{0,63}})", .{key});
                        }
                        if (isBuiltinModule(key)) {
                            return l.failAt(key_line, key_at, "'{s}' is a built-in module and cannot be a dependency name", .{key});
                        }
                        const sp = try l.stringSpan();
                        var spec = parseDepValue(sp.value) orelse {
                            if (std.mem.startsWith(u8, sp.value, "path:") and isValidRelativePath(sp.value["path:".len..])) {
                                return l.failAt(val_line, val_at, "path dependency '{s}' cannot refer to its own folder", .{sp.value});
                            }
                            return l.failAt(val_line, val_at, "invalid dependency '{s}' (expected namespace/name@version or path:<dir>)", .{sp.value});
                        };
                        if (mode == .installed_package and spec == .path) {
                            return l.failAt(val_line, val_at, "path dependencies are not allowed in an installed package", .{});
                        }
                        if (spec == .path) {
                            spec.path = normalizeRelativePath(l.a, spec.path) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                error.InvalidPath => return l.failAt(val_line, val_at, "invalid path dependency '{s}'", .{sp.value}),
                                error.PointsToSelf => return l.failAt(val_line, val_at, "path dependency '{s}' cannot refer to its own folder", .{sp.value}),
                            };
                        }
                        const key_owned = try l.a.dupe(u8, key);
                        try deps.append(scratch, .{ .key = key_owned, .spec = spec });
                        try dep_keys.put(scratch, key_owned, {});
                        dep_span_pending = .{ .key = key_owned, .val_start = sp.start, .val_end = sp.end };
                    },
                    .registries => {
                        const raw = try l.string();
                        if (mode == .project) {
                            if (!isValidIdent(key)) {
                                return l.failAt(key_line, key_at, "invalid registry namespace '{s}' (must match [a-z][a-z0-9-]{{0,63}})", .{key});
                            }
                            if (std.mem.eql(u8, key, "std")) {
                                return l.failAt(key_line, key_at, "'std' always comes from {s} and cannot be set in [registries]", .{default_registry_origin});
                            }
                            switch (try validateRegistryOrigin(scratch, raw)) {
                                .ok => {},
                                .non_canonical => |canon| {
                                    defer scratch.free(canon);
                                    return l.failAt(val_line, val_at, "registry origin '{s}' must be canonical; use '{s}'", .{ raw, canon });
                                },
                                .invalid => return l.failAt(val_line, val_at, "invalid registry origin '{s}' (expected https://host[:port] or http://host[:port])", .{raw}),
                            }
                            try registries.append(scratch, .{ .namespace = try l.a.dupe(u8, key), .origin = raw });
                        }
                    },
                    .native => {
                        if (!std.mem.eql(u8, key, "packages")) return unknownKey(l, key_line, key_at, key, "[native]");
                        const items = try l.stringArrayLocated();
                        if (mode == .project) {
                            native_located = items;
                        } else {
                            l.a.free(items);
                        }
                    },
                }
                const had_eol = try l.endOfLine();
                if (dep_span_pending) |dsp| {
                    try dep_spans.append(scratch, .{
                        .key = dsp.key,
                        .line_start = entry_line_start,
                        .line_end = l.i,
                        .val_start = dsp.val_start,
                        .val_end = dsp.val_end,
                    });
                    deps_layout.insert_pos = l.i;
                    deps_layout.insert_has_eol = had_eol;
                }
            },
        }
    }

    if (!seen_version) {
        return l.failAt(1, 1, "the file must start with version = {d}", .{version});
    }

    if (mode == .installed_package) {
        if (!has_package_table) {
            return l.failAt(1, 1, "an installed package manifest must have a [package] table", .{});
        }
        if (pkg_info.name == null) {
            return l.failAt(pkg_header_loc.line, pkg_header_loc.column, "[package] is missing required key 'name'", .{});
        }
        if (pkg_info.version == null) {
            return l.failAt(pkg_header_loc.line, pkg_header_loc.column, "[package] is missing required key 'version'", .{});
        }
        if (pkg_info.mahina == null) {
            return l.failAt(pkg_header_loc.line, pkg_header_loc.column, "[package] is missing required key 'mahina'", .{});
        }
    }

    // Validate [native].packages against [dependencies] after all tables are
    // parsed, so table order does not matter.
    if (mode == .project) {
        if (native_located) |items| {
            var seen_native: std.StringHashMapUnmanaged(void) = .empty;
            defer seen_native.deinit(scratch);
            const names = try l.a.alloc([]const u8, items.len);
            for (items, names) |it, *slot| {
                if (!isValidIdent(it.value)) {
                    return l.failAt(it.line, it.column, "invalid package key '{s}' in [native].packages", .{it.value});
                }
                if ((try seen_native.getOrPut(scratch, it.value)).found_existing) {
                    return l.failAt(it.line, it.column, "duplicate package '{s}' in [native].packages", .{it.value});
                }
                if (!dep_keys.contains(it.value)) {
                    return l.failAt(it.line, it.column, "unknown dependency '{s}' in [native].packages", .{it.value});
                }
                slot.* = it.value;
            }
            m.native_packages = names;
        }
    }

    if (has_package_table) m.package = pkg_info;
    m.globals = try l.a.dupe(Global, globals.items);
    m.dependencies = try l.a.dupe(Dependency, deps.items);
    m.registries = try l.a.dupe(Registry, registries.items);
    deps_layout.entries = try l.a.dupe(DepSpan, dep_spans.items);
    return .{ .ok = .{ .manifest = m, .deps_layout = deps_layout } };
}

fn unknownKey(l: *Lexer, line: u32, at: u32, key: []const u8, where: []const u8) Error {
    return l.failAt(line, at, "unknown key '{s}' in {s}", .{ key, where });
}

// ---- tests -------------------------------------------------------------------

const testing = std.testing;

fn parseOk(arena: std.mem.Allocator, source: []const u8) !Manifest {
    return parseOkMode(arena, source, .project);
}

fn parseOkMode(arena: std.mem.Allocator, source: []const u8, mode: Mode) !Manifest {
    return switch (try parse(arena, source, mode)) {
        .ok => |c| c,
        .failed => |f| {
            std.debug.print("unexpected failure at {d}:{d}: {s}\n", .{ f.line, f.column, f.message });
            return error.UnexpectedFailure;
        },
    };
}

fn parseFailure(arena: std.mem.Allocator, source: []const u8) !Failure {
    return parseFailureMode(arena, source, .project);
}

fn parseFailureMode(arena: std.mem.Allocator, source: []const u8, mode: Mode) !Failure {
    return switch (try parse(arena, source, mode)) {
        .ok => error.UnexpectedSuccess,
        .failed => |f| f,
    };
}

test "manifest: overrides replace single settings and add to lists" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try parseOk(a, "version = 1\n[runtime]\ncwd = \"src\"\n[globals]\nspawn = \"x\"\n[diagnostics]\nsuppress = [\"W0001\"]\n");
    const o: Overrides = .{
        .package_path = &.{"./lib/?.mah"},
        .system = .none,
        .globals = &.{.{ .name = "emit", .description = "y" }},
        .suppress = &.{"unresolved-require"},
    };
    const c = try o.apply(a, base);
    try testing.expectEqualStrings("src", c.cwd);
    try testing.expectEqualStrings("./lib/?.mah", c.package_path[0]);
    try testing.expectEqual(system.Groups.none, c.system);
    try testing.expectEqual(@as(usize, 2), c.globals.len);
    try testing.expectEqualStrings("emit", c.globals[1].name);
    try testing.expectEqual(@as(usize, 2), c.suppress.len);
    try testing.expectEqualStrings("W0001", (try (Overrides{}).apply(a, base)).suppress[0]);
}

test "manifest: a full file reads every table including package tables" {
    var owned = try parseOwned(testing.allocator,
        \\# the project
        \\version = 1
        \\
        \\[package]
        \\name = "serialexp/strings"
        \\version = "1.2.0"
        \\mahina = "0.2"
        \\description = "Splitting, trimming and padding"
        \\license = "MIT"
        \\
        \\[dependencies]
        \\time = "std/time@1.0"
        \\csv = "serialexp/csv@2.1.3-rc.1"
        \\util = "path:../util"
        \\
        \\[registries]
        \\acme = "https://git.acme.dev"
        \\local = "http://127.0.0.1:8080"
        \\
        \\[native]
        \\packages = ["csv"]
        \\
        \\[runtime]
        \\cwd = "src"   # relative to the root
        \\package_path = ["./?.mah", "./?/init.mah",]
        \\system = ["files", "stdio"]
        \\
        \\[globals]
        \\spawn = "starts a host process"
        \\
        \\[diagnostics]
        \\suppress = ["unused-local"]
        \\
    , .project);
    defer owned.deinit();

    const m = owned.result.ok;
    const pkg = m.package.?;
    try testing.expectEqualStrings("serialexp", pkg.name.?.namespace);
    try testing.expectEqualStrings("strings", pkg.name.?.name);
    try testing.expect(pkg.version.?.eql(ver.parse("1.2.0").?));
    try testing.expect(pkg.mahina.?.eql(ver.parse("0.2.0").?));
    try testing.expectEqualStrings("Splitting, trimming and padding", pkg.description.?);
    try testing.expectEqualStrings("MIT", pkg.license.?);

    try testing.expectEqual(@as(usize, 3), m.dependencies.len);
    try testing.expectEqualStrings("time", m.dependencies[0].key);
    try testing.expectEqualStrings("std", m.dependencies[0].spec.registry.id.namespace);
    try testing.expectEqualStrings("time", m.dependencies[0].spec.registry.id.name);
    try testing.expect(m.dependencies[0].spec.registry.version.eql(ver.parse("1.0.0").?));
    try testing.expectEqualStrings("rc.1", m.dependencies[1].spec.registry.version.pre);
    try testing.expectEqualStrings("../util", m.dependencies[2].spec.path);

    try testing.expectEqualStrings("https://git.acme.dev", m.originFor("acme"));
    try testing.expectEqualStrings("http://127.0.0.1:8080", m.originFor("local"));
    try testing.expectEqualStrings(default_registry_origin, m.originFor("std"));
    try testing.expectEqualStrings(default_registry_origin, m.originFor("serialexp"));

    try testing.expectEqual(@as(usize, 1), m.native_packages.len);
    try testing.expectEqualStrings("csv", m.native_packages[0]);

    try testing.expectEqualStrings("src", m.cwd);
    try testing.expectEqual(@as(usize, 2), m.package_path.len);
    try testing.expectEqualStrings("./?/init.mah", m.package_path[1]);
    try testing.expectEqual(system.Groups{ .files = true, .stdio = true }, m.system);
    try testing.expectEqualStrings("spawn", m.globals[0].name);
    try testing.expectEqualStrings("starts a host process", m.globals[0].description);
    try testing.expectEqualStrings("unused-local", m.suppress[0]);
}

test "manifest: defaults when tables are absent and string escapes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const c = try parseOk(arena.allocator(), "version = 1\n[globals]\nq = \"say \\\"hi\\\"\"\n");
    try testing.expectEqualStrings(".", c.cwd);
    try testing.expectEqual(default_package_path.len, c.package_path.len);
    try testing.expectEqualStrings("say \"hi\"", c.globals[0].description);
}

test "manifest: version is required and must be 1 without leading zero" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try parseFailure(a, "[runtime]\ncwd = \".\"\n");
    try testing.expectEqual(@as(u32, 1), missing.line);
    try testing.expect(std.mem.indexOf(u8, missing.message, "version = 1") != null);
    const wrong = try parseFailure(a, "version = 2\n");
    try testing.expectEqual(@as(u32, 1), wrong.line);
    try testing.expectEqual(@as(u32, 1), wrong.column);
    const leading_zero = try parseFailure(a, "version = 01\n");
    try testing.expectEqual(@as(u32, 1), leading_zero.line);
}

test "manifest: mistakes are located at exact line and column" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unknown_key = try parseFailure(a, "version = 1\n[runtime]\ncwdd = \".\"\n");
    try testing.expectEqual(@as(u32, 3), unknown_key.line);
    try testing.expectEqual(@as(u32, 1), unknown_key.column);
    try testing.expect(std.mem.indexOf(u8, unknown_key.message, "cwdd") != null);

    const unknown_table = try parseFailure(a, "version = 1\n[runtme]\n");
    try testing.expectEqual(@as(u32, 2), unknown_table.line);
    try testing.expectEqual(@as(u32, 2), unknown_table.column);

    const group = try parseFailure(a, "version = 1\n[runtime]\nsystem = [\"disk\"]\n");
    try testing.expectEqual(@as(u32, 3), group.line);
    try testing.expect(std.mem.indexOf(u8, group.message, "disk") != null);
}

test "manifest: repeated table headers and duplicate keys are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rep_hdr = try parseFailure(a, "version = 1\n[runtime]\ncwd = \".\"\n[runtime]\nsystem = []\n");
    try testing.expectEqual(@as(u32, 4), rep_hdr.line);
    try testing.expectEqual(@as(u32, 2), rep_hdr.column);

    const twice = try parseFailure(a, "version = 1\n[runtime]\ncwd = \".\"\ncwd = \"x\"\n");
    try testing.expectEqual(@as(u32, 4), twice.line);

    // Same key in two distinct tables is allowed.
    _ = try parseOk(a, "version = 1\n[runtime]\ncwd = \".\"\n[globals]\ncwd = \"a host value\"\n");
}

test "manifest: UTF-8, control characters, and bare CR are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Invalid UTF-8 on line 2.
    const bad_utf8 = try parseFailure(a, "version = 1\n# \xff\n");
    try testing.expectEqual(@as(u32, 2), bad_utf8.line);
    try testing.expectEqual(@as(u32, 3), bad_utf8.column);

    // Control characters inside strings (NUL, BEL, CR, DEL).
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, "version = 1\n[globals]\na = \"x\x00y\"\n")).line);
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, "version = 1\n[globals]\na = \"x\x07y\"\n")).line);
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, "version = 1\n[globals]\na = \"x\ry\"\n")).line);
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, "version = 1\n[globals]\na = \"x\x7fy\"\n")).line);

    // Control character in comment and bare CR at line end.
    try testing.expectEqual(@as(u32, 2), (try parseFailure(a, "version = 1\n# bad\x07comment\n")).line);
    try testing.expectEqual(@as(u32, 1), (try parseFailure(a, "version = 1\r# no lf\n")).line);

    // Valid CRLF and valid non-ASCII UTF-8 pass.
    const ok = try parseOk(a, "version = 1\r\n[package]\r\ndescription = \"日本語 café\"\r\n");
    try testing.expectEqualStrings("日本語 café", ok.package.?.description.?);
}

test "manifest: dependency keys refuse built-in modules and invalid names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every runtime built-in module (including `json`) is refused as a dep key.
    for (stdlib_package.builtin_modules) |mod| {
        const src = try std.fmt.allocPrint(a, "version = 1\n[dependencies]\n{s} = \"serialexp/x@1.0\"\n", .{mod});
        const f = try parseFailure(a, src);
        try testing.expectEqual(@as(u32, 3), f.line);
        try testing.expectEqual(@as(u32, 1), f.column);
    }

    // Invalid key spellings: uppercase, underscore, leading digit, >64 chars.
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, "version = 1\n[dependencies]\nCsv = \"serialexp/csv@1.0\"\n")).line);
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, "version = 1\n[dependencies]\nmy_csv = \"serialexp/csv@1.0\"\n")).line);
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, "version = 1\n[dependencies]\n1csv = \"serialexp/csv@1.0\"\n")).line);
    const long65: [65]u8 = @splat('a');
    const long_src = try std.fmt.allocPrint(a, "version = 1\n[dependencies]\n{s} = \"serialexp/csv@1.0\"\n", .{&long65});
    try testing.expectEqual(@as(u32, 3), (try parseFailure(a, long_src)).line);
    // Exact 64 chars passes.
    const ok64: [64]u8 = @splat('a');
    const ok_src = try std.fmt.allocPrint(a, "version = 1\n[dependencies]\n{s} = \"serialexp/csv@1.0\"\n", .{&ok64});
    _ = try parseOk(a, ok_src);
}

test "manifest: canonical registry origin refuses uppercase, default port, and non-RFC-5952 IPv6 with exact suggestion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_]struct { raw: []const u8, expected: []const u8 }{
        .{ .raw = "https://Git.Acme.dev", .expected = "https://git.acme.dev" },
        .{ .raw = "HTTPS://git.acme.dev", .expected = "https://git.acme.dev" },
        .{ .raw = "https://git.acme.dev:443", .expected = "https://git.acme.dev" },
        .{ .raw = "http://localhost:80", .expected = "http://localhost" },
        .{ .raw = "http://[0:0:0:0:0:0:0:1]:8080", .expected = "http://[::1]:8080" },
        .{ .raw = "https://[2001:DB8::1]", .expected = "https://[2001:db8::1]" },
        .{ .raw = "https://[2001:db8::1:2:3:4:5]", .expected = "https://[2001:db8:0:1:2:3:4:5]" },
        .{ .raw = "https://[2001:db8:0:0:1:0:0:1]", .expected = "https://[2001:db8::1:0:0:1]" },
        .{ .raw = "https://[2001:db8:0:1:0:0:1:1]", .expected = "https://[2001:db8:0:1::1:1]" },
        .{ .raw = "http://[::ffff:7f00:1]:8080", .expected = "http://[::ffff:127.0.0.1]:8080" },
        .{ .raw = "http://[::1]:80", .expected = "http://[::1]" },
    };
    for (cases) |c| {
        const res = try validateRegistryOrigin(a, c.raw);
        switch (res) {
            .non_canonical => |canon| try testing.expectEqualStrings(c.expected, canon),
            else => {
                std.debug.print("expected non_canonical for '{s}', got {any}\n", .{ c.raw, res });
                return error.TestExpectedEqual;
            },
        }
        // And parsing a manifest reports the canonical spelling in its error message.
        const src = try std.fmt.allocPrint(a, "version = 1\n[registries]\nacme = \"{s}\"\n", .{c.raw});
        const f = (try parse(a, src, .project)).failed;
        try testing.expectEqual(@as(u32, 3), f.line);
        try testing.expect(std.mem.indexOf(u8, f.message, c.expected) != null);
    }

    // Valid canonical origins pass.
    const valid = [_][]const u8{
        "https://gothab.io",
        "https://git.acme.dev:8443",
        "http://localhost:8080",
        "http://127.0.0.1:8080",
        "https://[::1]",
        "http://[::1]:8080",
        "https://[2001:db8::1]",
        "https://[2001:db8:0:1:2:3:4:5]",
        "http://[::ffff:127.0.0.1]:8080",
    };
    for (valid) |v| {
        try testing.expect(isValidRegistryOrigin(v));
    }

    // Invalid IPv6 syntax is rejected as invalid (not non_canonical).
    const bad = [_][]const u8{
        "https://[::1::2]",
        "https://[1:2:3:4:5:6:7:8:9]",
        "https://[1:2:3:4:5:6:7]",
        "https://[1:2:3:4:5:6:7:8::]",
        "https://[::1%eth0]",
        "https://[::ffff:256.0.0.1]",
        "https://[::ffff:01.0.0.1]",
    };
    for (bad) |b| {
        try testing.expect((try validateRegistryOrigin(a, b)) == .invalid);
    }
}

test "manifest: registries refuse std and invalid origins" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const std_err = try parseFailure(a, "version = 1\n[registries]\nstd = \"https://evil.example\"\n");
    try testing.expectEqual(@as(u32, 3), std_err.line);
    try testing.expectEqual(@as(u32, 1), std_err.column);

    // Invalid origins: trailing slash, path, query, scheme, userinfo, port 0.
    const bad_origins = [_][]const u8{
        "https://git.acme.dev/",
        "https://git.acme.dev/api",
        "https://git.acme.dev?x=1",
        "ftp://git.acme.dev",
        "https://user@git.acme.dev",
        "https://git.acme.dev:0",
        "https://git.acme.dev:99999",
        "https://",
    };
    for (bad_origins) |origin| {
        const src = try std.fmt.allocPrint(a, "version = 1\n[registries]\nacme = \"{s}\"\n", .{origin});
        try testing.expectEqual(@as(u32, 3), (try parseFailure(a, src)).line);
    }
}

test "manifest: [native].packages checks dependencies regardless of table order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // [native] before [dependencies] is valid when the dependency exists.
    const ok = try parseOk(a,
        \\version = 1
        \\[native]
        \\packages = ["csv"]
        \\[dependencies]
        \\csv = "serialexp/csv@2.1"
        \\
    );
    try testing.expectEqual(@as(usize, 1), ok.native_packages.len);

    // Unknown dependency in [native].packages is located at the offending element.
    const unk = try parseFailure(a,
        \\version = 1
        \\[native]
        \\packages = ["missing"]
        \\
    );
    try testing.expectEqual(@as(u32, 3), unk.line);
    try testing.expectEqual(@as(u32, 13), unk.column);

    // Duplicate entry in [native].packages is refused.
    const dup = try parseFailure(a,
        \\version = 1
        \\[dependencies]
        \\csv = "serialexp/csv@2.1"
        \\[native]
        \\packages = ["csv", "csv"]
        \\
    );
    try testing.expectEqual(@as(u32, 5), dup.line);
}

test "manifest: relative path normalization, rebasing, and self-path rejection" {
    const a = testing.allocator;

    const eq_cases = [_]struct { raw: []const u8, norm: []const u8 }{
        .{ .raw = "util", .norm = "util" },
        .{ .raw = "./util", .norm = "util" },
        .{ .raw = "util/", .norm = "util" },
        .{ .raw = "./util/", .norm = "util" },
        .{ .raw = "a/../util", .norm = "util" },
        .{ .raw = "a//b/./c/", .norm = "a/b/c" },
        .{ .raw = "../util/", .norm = "../util" },
        .{ .raw = "../a/../util", .norm = "../util" },
        .{ .raw = "../../shared/lib", .norm = "../../shared/lib" },
    };
    for (eq_cases) |c| {
        const got = try normalizeRelativePath(a, c.raw);
        defer a.free(got);
        try testing.expectEqualStrings(c.norm, got);
        try testing.expect(isNormalizedRelPath(got));
    }

    try testing.expect(!isNormalizedRelPath("."));
    try testing.expect(!isNormalizedRelPath("./util"));
    try testing.expect(!isNormalizedRelPath("util/"));
    try testing.expect(!isNormalizedRelPath("a/../util"));
    try testing.expect(!isNormalizedRelPath("a//b"));
    try testing.expect(!isNormalizedRelPath("a/./b"));
    try testing.expect(!isNormalizedRelPath("../a/../b"));

    try testing.expectError(error.PointsToSelf, normalizeRelativePath(a, "."));
    try testing.expectError(error.PointsToSelf, normalizeRelativePath(a, "./"));
    try testing.expectError(error.PointsToSelf, normalizeRelativePath(a, "a/.."));
    try testing.expectError(error.PointsToSelf, normalizeRelativePath(a, "a/b/../.."));

    // Rebasing a path dependency's own path: onto the project root.
    {
        const r1 = try rebaseRelativePath(a, "libs/a", "../b");
        defer a.free(r1);
        try testing.expectEqualStrings("libs/b", r1);

        const r2 = try rebaseRelativePath(a, "../util", "../shared/");
        defer a.free(r2);
        try testing.expectEqualStrings("../shared", r2);

        const r3 = try rebaseRelativePath(a, "libs/a", "./sub/");
        defer a.free(r3);
        try testing.expectEqualStrings("libs/a/sub", r3);

        // Pointing back to the project root itself or to itself is refused.
        try testing.expectError(error.PointsToSelf, rebaseRelativePath(a, "util", ".."));
        try testing.expectError(error.PointsToSelf, rebaseRelativePath(a, "libs/a", "../.."));
        try testing.expectError(error.PointsToSelf, rebaseRelativePath(a, "util", "."));
        try testing.expectError(error.PointsToSelf, rebaseRelativePath(a, "libs/a", "../a"));
    }
}

test "manifest: installed_package mode judges only [package] and [dependencies]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Other tables ([runtime], [globals], [diagnostics], [registries], [native])
    // are accepted syntactically and ignored in installed_package mode.
    const m = try parseOkMode(a,
        \\version = 1
        \\
        \\[package]
        \\name = "serialexp/csv"
        \\version = "2.1.0"
        \\mahina = "0.2"
        \\
        \\[dependencies]
        \\time = "std/time@1.0"
        \\
        \\[runtime]
        \\cwd = "examples"
        \\system = ["future_group"]
        \\
        \\[globals]
        \\dev_hook = "only for local dev"
        \\
        \\[diagnostics]
        \\suppress = ["unused-local"]
        \\
        \\[registries]
        \\acme = "https://git.acme.dev"
        \\
        \\[native]
        \\packages = ["nonexistent_dev_dep"]
        \\
    , .installed_package);

    try testing.expectEqualStrings("serialexp", m.package.?.name.?.namespace);
    try testing.expectEqual(@as(usize, 1), m.dependencies.len);
    // Ignored tables stay at defaults / empty.
    try testing.expectEqualStrings(".", m.cwd);
    try testing.expectEqual(system.Groups.all, m.system);
    try testing.expectEqual(@as(usize, 0), m.globals.len);
    try testing.expectEqual(@as(usize, 0), m.suppress.len);
    try testing.expectEqual(@as(usize, 0), m.registries.len);
    try testing.expectEqual(@as(usize, 0), m.native_packages.len);

    // Missing [package], missing required fields, or path: deps are refused.
    _ = try parseFailureMode(a, "version = 1\n[dependencies]\ntime = \"std/time@1.0\"\n", .installed_package);
    _ = try parseFailureMode(a, "version = 1\n[package]\nname = \"a/b\"\nversion = \"1.0.0\"\n", .installed_package);
    const path_err = try parseFailureMode(a,
        \\version = 1
        \\[package]
        \\name = "serialexp/csv"
        \\version = "1.0.0"
        \\mahina = "0.2"
        \\[dependencies]
        \\util = "path:../util"
        \\
    , .installed_package);
    try testing.expectEqual(@as(u32, 7), path_err.line);

    // Unknown tables are still refused in installed_package mode.
    _ = try parseFailureMode(a,
        \\version = 1
        \\[package]
        \\name = "a/b"
        \\version = "1.0.0"
        \\mahina = "0.2"
        \\[bogus]
        \\
    , .installed_package);
}

test "manifest: checkAllAllocationFailures across project, installed, and error paths" {
    const gpa = testing.allocator;

    const full_src =
        \\version = 1
        \\[package]
        \\name = "serialexp/demo"
        \\version = "1.2.3-rc.1"
        \\mahina = "0.2"
        \\description = "OOM test"
        \\license = "MIT"
        \\[dependencies]
        \\time = "std/time@1.0"
        \\csv = "acme/csv@2.1"
        \\util = "path:../util"
        \\[registries]
        \\acme = "https://git.acme.dev"
        \\[native]
        \\packages = ["csv"]
        \\[globals]
        \\APP = "global app table"
        \\[diagnostics]
        \\suppress = ["unused-local"]
        \\
    ;

    const runValid = struct {
        fn run(a: std.mem.Allocator, src: []const u8, mode: Mode) !void {
            var owned = try parseOwned(a, src, mode);
            defer owned.deinit();
            try testing.expect(owned.result == .ok);
        }
    }.run;

    const runErr = struct {
        fn run(a: std.mem.Allocator, src: []const u8, mode: Mode) !void {
            var owned = try parseOwned(a, src, mode);
            defer owned.deinit();
            try testing.expect(owned.result == .failed);
        }
    }.run;

    try testing.checkAllAllocationFailures(gpa, runValid, .{ full_src, Mode.project });
    try testing.checkAllAllocationFailures(gpa, runValid, .{
        "version = 1\n[package]\nname = \"a/b\"\nversion = \"1.0.0\"\nmahina = \"0.2\"\n[dependencies]\ntime = \"std/time@1.0\"\n",
        Mode.installed_package,
    });
    try testing.checkAllAllocationFailures(gpa, runErr, .{
        "version = 1\n[registries]\nacme = \"https://Git.Acme.dev\"\n",
        Mode.project,
    });
    try testing.checkAllAllocationFailures(gpa, runErr, .{
        "version = 1\n[native]\npackages = [\"missing\"]\n",
        Mode.project,
    });
}
