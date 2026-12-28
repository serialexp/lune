//! Recording manifest (`run.json`), SHA-256 source-hash verification, and
//! replay metadata helpers (doc 96 §3.7, Phase 6).
//!
//! The data structures, SHA-256 hashing, and JSON codecs are pure and
//! `wasm32-freestanding`-clean (Rule Z-2). Filesystem verification helpers
//! take `std.Io` and are only instantiated on host targets.

const std = @import("std");
const system = @import("system.zig");
const pkg_map = @import("pkg_map.zig");
const stdtesting = @import("stdlib/testing.zig");
const interp = @import("interp.zig");

const Allocator = std.mem.Allocator;

pub const schema_version: u32 = 1;
pub const default_record_effect_log_limit: usize = 16 * 1024 * 1024; // 16 MiB (doc 96 §3.7)

pub const EngineFlags = struct {
    lua_io_errors: bool = false,
    trace: bool = false,
    jit_native: bool = false,
    effect_log_limit: usize = default_record_effect_log_limit,
};

pub const SourceHash = struct {
    path: []const u8,
    sha256: []const u8,
};

pub const FailedCase = struct {
    name: []const u8,
    start_safepoint: u64 = 0,
    fail_safepoint: u64 = 0,
    location: []const u8 = "",
    message: []const u8 = "",
};

pub const RunManifest = struct {
    schema: u32 = schema_version,
    mahina_version: []const u8 = "",
    mahina_commit: []const u8 = "",
    file: []const u8 = "",
    cwd: []const u8 = "",
    argv: []const []const u8 = &.{},
    system_groups: system.Groups = .all,
    engine_flags: EngineFlags = .{},
    test_config: stdtesting.TestConfig = .{},
    package_map: pkg_map.PackageMap = .{},
    sources: []const SourceHash = &.{},
    timed_out: bool = false,
    failed_cases: []const FailedCase = &.{},
};

/// Owns all slices referenced by `manifest` inside a single arena.
pub const OwnedRunManifest = struct {
    arena: std.heap.ArenaAllocator,
    manifest: RunManifest,

    pub fn deinit(self: *OwnedRunManifest) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex_chars = "0123456789abcdef";
    var out: [64]u8 = undefined;
    for (digest, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0f];
    }
    return out;
}

pub fn systemGroupsToMask(g: system.Groups) u32 {
    var m: u32 = 0;
    if (g.files) m |= 1 << 0;
    if (g.stdio) m |= 1 << 1;
    if (g.env) m |= 1 << 2;
    if (g.time) m |= 1 << 3;
    if (g.clock) m |= 1 << 4;
    if (g.random) m |= 1 << 5;
    return m;
}

pub fn systemGroupsFromMask(mask: u32) system.Groups {
    return .{
        .files = (mask & (1 << 0)) != 0,
        .stdio = (mask & (1 << 1)) != 0,
        .env = (mask & (1 << 2)) != 0,
        .time = (mask & (1 << 3)) != 0,
        .clock = (mask & (1 << 4)) != 0,
        .random = (mask & (1 << 5)) != 0,
    };
}

/// Sanitize a test file path into a safe single directory component under
/// `<record-dir>/` (e.g. `tools/test_hashgate.mah` -> `tools_test_hashgate`).
pub fn sanitizeFileName(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    var s = path;
    if (std.mem.endsWith(u8, s, ".mah")) {
        s = s[0 .. s.len - 4];
    } else if (std.mem.endsWith(u8, s, ".lua")) {
        s = s[0 .. s.len - 4];
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            try out.append(gpa, c);
        } else {
            if (out.items.len == 0 or out.items[out.items.len - 1] != '_') {
                try out.append(gpa, '_');
            }
        }
    }
    while (out.items.len > 0 and out.items[0] == '_') {
        _ = out.orderedRemove(0);
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '_') {
        _ = out.pop();
    }
    if (out.items.len == 0) try out.appendSlice(gpa, "test");
    return out.toOwnedSlice(gpa);
}

fn appendJsonStr(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(gpa, '"');
    for (s) |b| {
        switch (b) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            else => {
                if (b < 0x20) {
                    var buf: [6]u8 = undefined;
                    const esc = std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{b}) catch unreachable;
                    try out.appendSlice(gpa, esc);
                } else {
                    try out.append(gpa, b);
                }
            },
        }
    }
    try out.append(gpa, '"');
}

fn appendFmt(gpa: Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    var buf: [128]u8 = undefined;
    const slice = std.fmt.bufPrint(&buf, fmt, args) catch unreachable;
    try out.appendSlice(gpa, slice);
}

pub fn writePackageMapJson(gpa: Allocator, out: *std.ArrayList(u8), pm: pkg_map.PackageMap) Allocator.Error!void {
    try out.appendSlice(gpa, "{\"has_project_root\":");
    try out.appendSlice(gpa, if (pm.has_project_root) "true" else "false");
    try out.appendSlice(gpa, ",\"owners\":[");
    for (pm.owners, 0..) |o, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"kind\":");
        try appendJsonStr(gpa, out, @tagName(o.kind));
        try out.appendSlice(gpa, ",\"key_prefix\":");
        try appendJsonStr(gpa, out, o.key_prefix);
        try out.appendSlice(gpa, ",\"shown_prefix\":");
        try appendJsonStr(gpa, out, o.shown_prefix);
        try out.appendSlice(gpa, ",\"deps\":[");
        for (o.deps, 0..) |d, j| {
            if (j > 0) try out.append(gpa, ',');
            try out.appendSlice(gpa, "{\"key\":");
            try appendJsonStr(gpa, out, d.key);
            try appendFmt(gpa, out, ",\"owner\":{d}}}", .{d.owner});
        }
        try out.appendSlice(gpa, "]}");
    }
    try out.appendSlice(gpa, "]}");
}

pub fn writeTestConfigJson(gpa: Allocator, out: *std.ArrayList(u8), tc: stdtesting.TestConfig) Allocator.Error!void {
    try out.appendSlice(gpa, "{\"file\":");
    try appendJsonStr(gpa, out, tc.file);
    try out.appendSlice(gpa, ",\"filters\":[");
    for (tc.filters, 0..) |f, i| {
        if (i > 0) try out.append(gpa, ',');
        try appendJsonStr(gpa, out, f);
    }
    try out.appendSlice(gpa, "],\"fail_fast\":");
    try out.appendSlice(gpa, if (tc.fail_fast) "true" else "false");
    try out.appendSlice(gpa, ",\"list_only\":");
    try out.appendSlice(gpa, if (tc.list_only) "true" else "false");
    try out.append(gpa, '}');
}

pub fn writeRunManifestJson(gpa: Allocator, m: RunManifest) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "{\n  \"schema\": ");
    try appendFmt(gpa, &out, "{d}", .{m.schema});
    try out.appendSlice(gpa, ",\n  \"mahina_version\": ");
    try appendJsonStr(gpa, &out, m.mahina_version);
    try out.appendSlice(gpa, ",\n  \"mahina_commit\": ");
    try appendJsonStr(gpa, &out, m.mahina_commit);
    try out.appendSlice(gpa, ",\n  \"file\": ");
    try appendJsonStr(gpa, &out, m.file);
    try out.appendSlice(gpa, ",\n  \"cwd\": ");
    try appendJsonStr(gpa, &out, m.cwd);

    try out.appendSlice(gpa, ",\n  \"argv\": [");
    for (m.argv, 0..) |a, i| {
        if (i > 0) try out.appendSlice(gpa, ", ");
        try appendJsonStr(gpa, &out, a);
    }
    try out.append(gpa, ']');

    try out.appendSlice(gpa, ",\n  \"system_groups\": [");
    var first_g = true;
    const groups_list = [_]struct { on: bool, name: []const u8 }{
        .{ .on = m.system_groups.files, .name = "files" },
        .{ .on = m.system_groups.stdio, .name = "stdio" },
        .{ .on = m.system_groups.env, .name = "env" },
        .{ .on = m.system_groups.time, .name = "time" },
        .{ .on = m.system_groups.clock, .name = "clock" },
        .{ .on = m.system_groups.random, .name = "random" },
    };
    for (groups_list) |g| {
        if (!g.on) continue;
        if (!first_g) try out.appendSlice(gpa, ", ");
        first_g = false;
        try appendJsonStr(gpa, &out, g.name);
    }
    try out.append(gpa, ']');

    try out.appendSlice(gpa, ",\n  \"engine_flags\": {\n    \"lua_io_errors\": ");
    try out.appendSlice(gpa, if (m.engine_flags.lua_io_errors) "true" else "false");
    try out.appendSlice(gpa, ",\n    \"trace\": ");
    try out.appendSlice(gpa, if (m.engine_flags.trace) "true" else "false");
    try out.appendSlice(gpa, ",\n    \"jit_native\": ");
    try out.appendSlice(gpa, if (m.engine_flags.jit_native) "true" else "false");
    try appendFmt(gpa, &out, ",\n    \"effect_log_limit\": {d}\n  }}", .{m.engine_flags.effect_log_limit});

    try out.appendSlice(gpa, ",\n  \"test_config\": ");
    try writeTestConfigJson(gpa, &out, m.test_config);

    try out.appendSlice(gpa, ",\n  \"package_map\": ");
    try writePackageMapJson(gpa, &out, m.package_map);

    try out.appendSlice(gpa, ",\n  \"sources\": [");
    for (m.sources, 0..) |src, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "\n    {\"path\": ");
        try appendJsonStr(gpa, &out, src.path);
        try out.appendSlice(gpa, ", \"sha256\": ");
        try appendJsonStr(gpa, &out, src.sha256);
        try out.append(gpa, '}');
    }
    if (m.sources.len > 0) try out.appendSlice(gpa, "\n  ");
    try out.append(gpa, ']');

    try out.appendSlice(gpa, ",\n  \"timed_out\": ");
    try out.appendSlice(gpa, if (m.timed_out) "true" else "false");

    try out.appendSlice(gpa, ",\n  \"failed_cases\": [");
    for (m.failed_cases, 0..) |fc, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "\n    {\"name\": ");
        try appendJsonStr(gpa, &out, fc.name);
        try appendFmt(gpa, &out, ", \"start_safepoint\": {d}, \"fail_safepoint\": {d}, \"location\": ", .{ fc.start_safepoint, fc.fail_safepoint });
        try appendJsonStr(gpa, &out, fc.location);
        try out.appendSlice(gpa, ", \"message\": ");
        try appendJsonStr(gpa, &out, fc.message);
        try out.append(gpa, '}');
    }
    if (m.failed_cases.len > 0) try out.appendSlice(gpa, "\n  ");
    try out.appendSlice(gpa, "]\n}\n");

    return out.toOwnedSlice(gpa);
}

pub const ParseError = error{
    InvalidManifest,
    UnsupportedSchema,
    OutOfMemory,
};

fn jsonStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jsonBool(obj: std.json.ObjectMap, key: []const u8, default: bool) bool {
    const v = obj.get(key) orelse return default;
    return switch (v) {
        .bool => |b| b,
        else => default,
    };
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8, default: u64) u64 {
    const v = obj.get(key) orelse return default;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else default,
        else => default,
    };
}

pub fn parseTestConfigFromObject(a: Allocator, obj: std.json.ObjectMap) ParseError!stdtesting.TestConfig {
    var filters: std.ArrayList([]const u8) = .empty;
    if (obj.get("filters")) |fv| {
        if (fv == .array) {
            for (fv.array.items) |it| {
                if (it == .string) try filters.append(a, try a.dupe(u8, it.string));
            }
        }
    }
    return .{
        .file = if (jsonStr(obj, "file")) |s| try a.dupe(u8, s) else "",
        .filters = try filters.toOwnedSlice(a),
        .fail_fast = jsonBool(obj, "fail_fast", false),
        .list_only = jsonBool(obj, "list_only", false),
    };
}

pub fn parseTestConfigJson(a: Allocator, bytes: []const u8) ParseError!stdtesting.TestConfig {
    if (bytes.len == 0) return .{};
    var parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch return error.InvalidManifest;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    return parseTestConfigFromObject(a, parsed.value.object);
}

pub fn parsePackageMapFromObject(a: Allocator, obj: std.json.ObjectMap) ParseError!pkg_map.PackageMap {
    const has_root = jsonBool(obj, "has_project_root", false);
    var owners: std.ArrayList(pkg_map.Owner) = .empty;
    if (obj.get("owners")) |ov| {
        if (ov == .array) {
            for (ov.array.items) |item| {
                if (item != .object) return error.InvalidManifest;
                const oobj = item.object;
                const kind_s = jsonStr(oobj, "kind") orelse return error.InvalidManifest;
                const kind: pkg_map.PackageKind = if (std.mem.eql(u8, kind_s, "project"))
                    .project
                else if (std.mem.eql(u8, kind_s, "registry"))
                    .registry
                else if (std.mem.eql(u8, kind_s, "path"))
                    .path
                else
                    return error.InvalidManifest;

                var deps: std.ArrayList(pkg_map.DepEdge) = .empty;
                if (oobj.get("deps")) |dv| {
                    if (dv == .array) {
                        for (dv.array.items) |di| {
                            if (di != .object) return error.InvalidManifest;
                            const dkey = jsonStr(di.object, "key") orelse return error.InvalidManifest;
                            const downer = jsonU64(di.object, "owner", 0);
                            try deps.append(a, .{
                                .key = try a.dupe(u8, dkey),
                                .owner = @intCast(downer),
                            });
                        }
                    }
                }
                const deps_slice = try deps.toOwnedSlice(a);
                pkg_map.sortDepEdges(deps_slice);
                try owners.append(a, .{
                    .kind = kind,
                    .key_prefix = try a.dupe(u8, jsonStr(oobj, "key_prefix") orelse ""),
                    .shown_prefix = try a.dupe(u8, jsonStr(oobj, "shown_prefix") orelse ""),
                    .deps = deps_slice,
                });
            }
        }
    }
    return .{
        .has_project_root = has_root,
        .deps_sorted = true,
        .owners = try owners.toOwnedSlice(a),
    };
}

pub fn parsePackageMapJson(a: Allocator, bytes: []const u8) ParseError!pkg_map.PackageMap {
    if (bytes.len == 0) return .{};
    var parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch return error.InvalidManifest;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    return parsePackageMapFromObject(a, parsed.value.object);
}

pub fn parseRunManifest(gpa: Allocator, bytes: []const u8) ParseError!OwnedRunManifest {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, bytes, .{}) catch return error.InvalidManifest;
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidManifest;
    const obj = parsed.value.object;

    const schema = jsonU64(obj, "schema", 0);
    if (schema != schema_version) return error.UnsupportedSchema;

    var argv: std.ArrayList([]const u8) = .empty;
    if (obj.get("argv")) |av| {
        if (av == .array) {
            for (av.array.items) |it| {
                if (it == .string) try argv.append(a, try a.dupe(u8, it.string));
            }
        }
    }

    var groups: system.Groups = .none;
    if (obj.get("system_groups")) |gv| {
        if (gv == .array) {
            for (gv.array.items) |it| {
                if (it != .string) continue;
                if (std.mem.eql(u8, it.string, "files")) groups.files = true;
                if (std.mem.eql(u8, it.string, "stdio")) groups.stdio = true;
                if (std.mem.eql(u8, it.string, "env")) groups.env = true;
                if (std.mem.eql(u8, it.string, "time")) groups.time = true;
                if (std.mem.eql(u8, it.string, "clock")) groups.clock = true;
                if (std.mem.eql(u8, it.string, "random")) groups.random = true;
            }
        }
    }

    var engine_flags = EngineFlags{};
    if (obj.get("engine_flags")) |efv| {
        if (efv == .object) {
            engine_flags.lua_io_errors = jsonBool(efv.object, "lua_io_errors", false);
            engine_flags.trace = jsonBool(efv.object, "trace", false);
            engine_flags.jit_native = jsonBool(efv.object, "jit_native", false);
            engine_flags.effect_log_limit = @intCast(jsonU64(efv.object, "effect_log_limit", default_record_effect_log_limit));
        }
    }

    const file_s = try a.dupe(u8, jsonStr(obj, "file") orelse "");
    var test_cfg = stdtesting.TestConfig{ .file = file_s };
    if (obj.get("test_config")) |tcv| {
        if (tcv == .object) {
            test_cfg = try parseTestConfigFromObject(a, tcv.object);
            if (test_cfg.file.len == 0) test_cfg.file = file_s;
        }
    }

    var pm = pkg_map.PackageMap{};
    if (obj.get("package_map")) |pmv| {
        if (pmv == .object) {
            pm = try parsePackageMapFromObject(a, pmv.object);
        }
    }

    var sources: std.ArrayList(SourceHash) = .empty;
    if (obj.get("sources")) |sv| {
        if (sv == .array) {
            for (sv.array.items) |it| {
                if (it != .object) continue;
                const sp = jsonStr(it.object, "path") orelse continue;
                const sh = jsonStr(it.object, "sha256") orelse continue;
                try sources.append(a, .{
                    .path = try a.dupe(u8, sp),
                    .sha256 = try a.dupe(u8, sh),
                });
            }
        }
    }

    var failed_cases: std.ArrayList(FailedCase) = .empty;
    if (obj.get("failed_cases")) |fv| {
        if (fv == .array) {
            for (fv.array.items) |it| {
                if (it != .object) continue;
                try failed_cases.append(a, .{
                    .name = try a.dupe(u8, jsonStr(it.object, "name") orelse ""),
                    .start_safepoint = jsonU64(it.object, "start_safepoint", 0),
                    .fail_safepoint = jsonU64(it.object, "fail_safepoint", 0),
                    .location = try a.dupe(u8, jsonStr(it.object, "location") orelse ""),
                    .message = try a.dupe(u8, jsonStr(it.object, "message") orelse ""),
                });
            }
        }
    }

    return .{
        .arena = arena,
        .manifest = .{
            .schema = @intCast(schema),
            .mahina_version = try a.dupe(u8, jsonStr(obj, "mahina_version") orelse ""),
            .mahina_commit = try a.dupe(u8, jsonStr(obj, "mahina_commit") orelse ""),
            .file = file_s,
            .cwd = try a.dupe(u8, jsonStr(obj, "cwd") orelse ""),
            .argv = try argv.toOwnedSlice(a),
            .system_groups = groups,
            .engine_flags = engine_flags,
            .test_config = test_cfg,
            .package_map = pm,
            .sources = try sources.toOwnedSlice(a),
            .timed_out = jsonBool(obj, "timed_out", false),
            .failed_cases = try failed_cases.toOwnedSlice(a),
        },
    };
}

// ---------------------------------------------------------------------------
// Host filesystem helpers (std.Io — never instantiated on wasm32)
// ---------------------------------------------------------------------------

pub const VerifyResult = union(enum) {
    ok,
    /// Owned human-readable error message naming every missing/modified file.
    mismatch: []u8,
};

/// Resolve a recorded source path against `manifest.cwd` when relative.
pub fn resolveSourcePath(gpa: Allocator, cwd: []const u8, path: []const u8) Allocator.Error![]u8 {
    if (std.fs.path.isAbsolute(path) or cwd.len == 0) return gpa.dupe(u8, path);
    return std.fs.path.join(gpa, &.{ cwd, path });
}

/// Verify SHA-256 of every file listed in `manifest.sources` on disk.
/// Returns `.ok` when all match, or `.mismatch` with a clear error naming
/// every missing or modified file.
pub fn verifySourcesOnDisk(gpa: Allocator, io: std.Io, manifest: RunManifest) Allocator.Error!VerifyResult {
    var problems: std.ArrayList(u8) = .empty;
    errdefer problems.deinit(gpa);

    for (manifest.sources) |src| {
        const full = try resolveSourcePath(gpa, manifest.cwd, src.path);
        defer gpa.free(full);

        const data = std.Io.Dir.cwd().readFileAlloc(io, full, gpa, .limited(64 * 1024 * 1024)) catch |err| {
            if (problems.items.len > 0) try problems.appendSlice(gpa, "; ");
            try problems.appendSlice(gpa, src.path);
            try problems.appendSlice(gpa, " (missing/unreadable: ");
            try problems.appendSlice(gpa, @errorName(err));
            try problems.append(gpa, ')');
            continue;
        };
        defer gpa.free(data);

        const actual = sha256Hex(data);
        if (!std.mem.eql(u8, &actual, src.sha256)) {
            if (problems.items.len > 0) try problems.appendSlice(gpa, "; ");
            try problems.appendSlice(gpa, src.path);
            try problems.appendSlice(gpa, " (modified since recording)");
        }
    }

    if (problems.items.len == 0) {
        problems.deinit(gpa);
        return .ok;
    }

    const msg = try std.fmt.allocPrint(gpa, "replay refused: source files changed since recording: {s}", .{problems.items});
    problems.deinit(gpa);
    return .{ .mismatch = msg };
}

pub const ResolvedRecording = struct {
    effects_path: []u8,
    manifest_path: ?[]u8,

    pub fn deinit(self: *ResolvedRecording, gpa: Allocator) void {
        gpa.free(self.effects_path);
        if (self.manifest_path) |p| gpa.free(p);
        self.* = undefined;
    }
};

/// Accept either a recording directory `<dir>` (with `effects.mahinaeff` and
/// optional `run.json`) OR a direct `.mahinaeff` file path (checking for a
/// sibling `run.json` in the same directory).
pub fn resolveRecording(gpa: Allocator, io: std.Io, input: []const u8) !ResolvedRecording {
    const st = try std.Io.Dir.cwd().statFile(io, input, .{});
    if (st.kind == .directory) {
        const eff = try std.fs.path.join(gpa, &.{ input, "effects.mahinaeff" });
        errdefer gpa.free(eff);
        const man = try std.fs.path.join(gpa, &.{ input, "run.json" });
        errdefer gpa.free(man);
        const has_man = if (std.Io.Dir.cwd().statFile(io, man, .{})) |_| true else |_| false;
        if (!has_man) {
            gpa.free(man);
            return .{ .effects_path = eff, .manifest_path = null };
        }
        return .{ .effects_path = eff, .manifest_path = man };
    }
    const eff = try gpa.dupe(u8, input);
    errdefer gpa.free(eff);
    const parent = std.fs.path.dirname(input) orelse ".";
    const man = try std.fs.path.join(gpa, &.{ parent, "run.json" });
    errdefer gpa.free(man);
    const has_man = if (std.Io.Dir.cwd().statFile(io, man, .{})) |_| true else |_| false;
    if (!has_man) {
        gpa.free(man);
        return .{ .effects_path = eff, .manifest_path = null };
    }
    return .{ .effects_path = eff, .manifest_path = man };
}

test "test_record: manifest JSON roundtrip and sanitizeFileName" {
    const t = std.testing;
    const s1 = try sanitizeFileName(t.allocator, "tools/test_hashgate.mah");
    defer t.allocator.free(s1);
    try t.expectEqualStrings("tools_test_hashgate", s1);

    const h = sha256Hex("hello");
    try t.expectEqualStrings("2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", &h);

    const filters = [_][]const u8{"bytes.equal"};
    const argv = [_][]const u8{"tools/test_hashgate.mah"};
    const srcs = [_]SourceHash{.{ .path = "tools/test_hashgate.mah", .sha256 = &h }};
    const fails = [_]FailedCase{.{
        .name = "bytes.equal",
        .start_safepoint = 12,
        .fail_safepoint = 45,
        .location = "tools/test_hashgate.mah:25",
        .message = "expected 1, got 2",
    }};
    const deps = [_]pkg_map.DepEdge{.{ .key = "util", .owner = 1 }};
    const owners = [_]pkg_map.Owner{
        .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &deps },
        .{ .kind = .path, .key_prefix = "../util", .shown_prefix = "../util", .deps = &.{} },
    };
    const m = RunManifest{
        .mahina_version = "0.2.0",
        .mahina_commit = "abc123",
        .file = "tools/test_hashgate.mah",
        .cwd = "/tmp/repo",
        .argv = &argv,
        .system_groups = .{ .clock = true, .random = true },
        .engine_flags = .{ .lua_io_errors = true, .trace = false, .jit_native = false, .effect_log_limit = 4096 },
        .test_config = .{ .file = "tools/test_hashgate.mah", .filters = &filters, .fail_fast = true, .list_only = false },
        .package_map = .{ .has_project_root = true, .deps_sorted = true, .owners = &owners },
        .sources = &srcs,
        .timed_out = true,
        .failed_cases = &fails,
    };

    const json_bytes = try writeRunManifestJson(t.allocator, m);
    defer t.allocator.free(json_bytes);

    var owned = try parseRunManifest(t.allocator, json_bytes);
    defer owned.deinit();

    try t.expectEqual(@as(u32, 1), owned.manifest.schema);
    try t.expectEqualStrings("tools/test_hashgate.mah", owned.manifest.file);
    try t.expectEqual(true, owned.manifest.system_groups.clock);
    try t.expectEqual(true, owned.manifest.system_groups.random);
    try t.expectEqual(false, owned.manifest.system_groups.files);
    try t.expectEqual(true, owned.manifest.engine_flags.lua_io_errors);
    try t.expectEqual(@as(usize, 4096), owned.manifest.engine_flags.effect_log_limit);
    try t.expectEqual(true, owned.manifest.test_config.fail_fast);
    try t.expectEqual(@as(usize, 1), owned.manifest.test_config.filters.len);
    try t.expectEqualStrings("bytes.equal", owned.manifest.test_config.filters[0]);
    try t.expectEqual(true, owned.manifest.package_map.has_project_root);
    try t.expectEqual(@as(usize, 2), owned.manifest.package_map.owners.len);
    try t.expectEqual(@as(u64, 45), owned.manifest.failed_cases[0].fail_safepoint);
    try t.expectEqual(true, owned.manifest.timed_out);
}
