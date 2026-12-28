//! Mahina per-package NDJSON index parser and formatter
//! (`docs/design/mahina-registry.md` "Routes", doc 92 §6/§12).
//!
//! Pure, zero network or filesystem I/O — wasm32-freestanding clean (Rule Z-2).
//!
//! Wire format (one JSON object per `\n`-terminated line):
//! ```json
//! {"version":"2.1.0","sha256":"...","size":5120,"mahina":"0.2","deps":{"time":"std/time@1.0"},"yanked":false}
//! ```
//!
//! Parses directly with `std.json.Scanner` (no intermediate `std.json.Value`
//! AST) so a 10,000-version index stays fast and bounded in memory (§12).

const std = @import("std");
const archive = @import("archive.zig");
const manifest = @import("manifest.zig");
const select = @import("select.zig");
const ver = @import("version.zig");

pub const Error = error{
    InvalidJson,
    MissingField,
    InvalidFieldType,
    DuplicateField,
    InvalidVersion,
    DuplicateVersion,
    InvalidHash,
    InvalidSize,
    InvalidMahinaVersion,
    InvalidDepKey,
    InvalidDepSpec,
    DuplicateDepKey,
} || std.mem.Allocator.Error;

pub const OwnedIndex = struct {
    arena: std.heap.ArenaAllocator,
    versions: []const select.IndexVersion,

    pub fn deinit(self: *OwnedIndex) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn packageIndex(self: *const OwnedIndex) select.PackageIndex {
        return .{ .versions = self.versions };
    }
};

/// Parse an NDJSON package index document into a self-owning `OwnedIndex`.
///
/// Accepts an empty document (0 versions), or newline-delimited JSON objects
/// (with optional final `\n` and optional `\r\n` line endings). Refuses
/// blank interior lines, invalid UTF-8, malformed JSON, duplicate versions,
/// invalid SemVer/hashes/deps, or sizes exceeding `archive.max_packed_bytes`.
pub fn parseOwned(gpa: std.mem.Allocator, ndjson: []const u8) Error!OwnedIndex {
    if (!std.unicode.utf8ValidateSlice(ndjson)) return error.InvalidJson;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var versions: std.ArrayList(select.IndexVersion) = .empty;
    defer versions.deinit(gpa);

    var seen_versions: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_versions.deinit(gpa);

    var rest = ndjson;
    while (rest.len > 0) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n');
        var line = if (nl) |pos| rest[0..pos] else rest;
        rest = if (nl) |pos| rest[pos + 1 ..] else rest[rest.len..];

        if (line.len > 0 and line[line.len - 1] == '\r') {
            line = line[0 .. line.len - 1];
        }
        if (line.len == 0) return error.InvalidJson;

        const entry = try parseLine(a, gpa, line);
        const canon_ver = try entry.version.formatAlloc(a);
        if (seen_versions.contains(canon_ver)) return error.DuplicateVersion;
        try seen_versions.put(gpa, canon_ver, {});
        try versions.append(gpa, entry);
    }

    const owned_slice = try a.dupe(select.IndexVersion, versions.items);
    return .{
        .arena = arena,
        .versions = owned_slice,
    };
}

fn parseLine(a: std.mem.Allocator, scratch_gpa: std.mem.Allocator, line: []const u8) Error!select.IndexVersion {
    var scanner = std.json.Scanner.initCompleteInput(scratch_gpa, line);
    defer scanner.deinit();

    const first = scanner.next() catch |e| return mapScanError(e);
    if (first != .object_begin) return error.InvalidJson;

    var got_version = false;
    var got_sha256 = false;
    var got_size = false;
    var got_mahina = false;
    var got_deps = false;
    var got_yanked = false;

    var version_val: ver.Version = undefined;
    var sha256_val: [64]u8 = undefined;
    var size_val: u64 = 0;
    var mahina_val: ver.Version = undefined;
    var deps_val: []const select.IndexDep = &.{};
    var yanked_val = false;

    while (true) {
        const tok = scanner.nextAlloc(a, .alloc_if_needed) catch |e| return mapAllocScanError(e);
        switch (tok) {
            .object_end => break,
            .string, .allocated_string => |key| {
                if (std.mem.eql(u8, key, "version")) {
                    if (got_version) return error.DuplicateField;
                    const s = try expectJsonString(&scanner, a);
                    version_val = ver.parseFull(s) orelse return error.InvalidVersion;
                    got_version = true;
                } else if (std.mem.eql(u8, key, "sha256")) {
                    if (got_sha256) return error.DuplicateField;
                    const s = try expectJsonString(&scanner, a);
                    if (!isLowerHex64(s)) return error.InvalidHash;
                    @memcpy(&sha256_val, s);
                    got_sha256 = true;
                } else if (std.mem.eql(u8, key, "size")) {
                    if (got_size) return error.DuplicateField;
                    const n = try expectJsonU64(&scanner, a);
                    if (n > archive.max_packed_bytes) return error.InvalidSize;
                    size_val = n;
                    got_size = true;
                } else if (std.mem.eql(u8, key, "mahina")) {
                    if (got_mahina) return error.DuplicateField;
                    const s = try expectJsonString(&scanner, a);
                    mahina_val = ver.parse(s) orelse return error.InvalidMahinaVersion;
                    got_mahina = true;
                } else if (std.mem.eql(u8, key, "deps")) {
                    if (got_deps) return error.DuplicateField;
                    deps_val = try parseDepsObject(&scanner, a, scratch_gpa);
                    got_deps = true;
                } else if (std.mem.eql(u8, key, "yanked")) {
                    if (got_yanked) return error.DuplicateField;
                    const t = scanner.next() catch |e| return mapScanError(e);
                    switch (t) {
                        .true => yanked_val = true,
                        .false => yanked_val = false,
                        else => return error.InvalidFieldType,
                    }
                    got_yanked = true;
                } else {
                    // Forward-compatible: skip unknown fields.
                    scanner.skipValue() catch |e| return mapScanError(e);
                }
            },
            else => return error.InvalidJson,
        }
    }

    const eof = scanner.next() catch |e| return mapScanError(e);
    if (eof != .end_of_document) return error.InvalidJson;

    if (!got_version or !got_sha256 or !got_size or !got_mahina) {
        return error.MissingField;
    }

    return .{
        .version = version_val,
        .sha256 = sha256_val,
        .size = size_val,
        .mahina = mahina_val,
        .deps = deps_val,
        .yanked = yanked_val,
    };
}

fn parseDepsObject(
    scanner: *std.json.Scanner,
    a: std.mem.Allocator,
    scratch_gpa: std.mem.Allocator,
) Error![]const select.IndexDep {
    const start = scanner.next() catch |e| return mapScanError(e);
    if (start != .object_begin) return error.InvalidFieldType;

    var deps: std.ArrayList(select.IndexDep) = .empty;
    defer deps.deinit(scratch_gpa);

    var seen_keys: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_keys.deinit(scratch_gpa);

    while (true) {
        const tok = scanner.nextAlloc(a, .alloc_if_needed) catch |e| return mapAllocScanError(e);
        switch (tok) {
            .object_end => break,
            .string, .allocated_string => |raw_key| {
                if (!manifest.isValidIdent(raw_key) or manifest.isBuiltinModule(raw_key)) {
                    return error.InvalidDepKey;
                }
                if (seen_keys.contains(raw_key)) return error.DuplicateDepKey;
                const key_copy = try a.dupe(u8, raw_key);
                try seen_keys.put(scratch_gpa, key_copy, {});

                const val_str = try expectJsonString(scanner, a);
                const spec = manifest.parseDepValue(val_str) orelse return error.InvalidDepSpec;
                const reg = switch (spec) {
                    .registry => |r| r,
                    .path => return error.InvalidDepSpec,
                };

                try deps.append(scratch_gpa, .{
                    .key = key_copy,
                    .id = .{
                        .namespace = try a.dupe(u8, reg.id.namespace),
                        .name = try a.dupe(u8, reg.id.name),
                    },
                    .version = reg.version,
                });
            },
            else => return error.InvalidJson,
        }
    }

    return try a.dupe(select.IndexDep, deps.items);
}

fn expectJsonString(scanner: *std.json.Scanner, a: std.mem.Allocator) Error![]const u8 {
    const tok = scanner.nextAlloc(a, .alloc_if_needed) catch |e| return mapAllocScanError(e);
    return switch (tok) {
        .string, .allocated_string => |s| s,
        else => error.InvalidFieldType,
    };
}

fn expectJsonU64(scanner: *std.json.Scanner, a: std.mem.Allocator) Error!u64 {
    const tok = scanner.nextAlloc(a, .alloc_if_needed) catch |e| return mapAllocScanError(e);
    const slice = switch (tok) {
        .number, .allocated_number => |s| s,
        else => return error.InvalidFieldType,
    };
    return std.fmt.parseInt(u64, slice, 10) catch return error.InvalidSize;
}

fn mapScanError(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
}

fn mapAllocScanError(e: anyerror) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
}

fn isLowerHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

/// Format a slice of `select.IndexVersion` rows into canonical NDJSON
/// (sorted in ascending SemVer order, matching gothab's wire output).
pub fn formatNdjson(gpa: std.mem.Allocator, versions: []const select.IndexVersion) std.mem.Allocator.Error![]u8 {
    const order_idx = try gpa.alloc(usize, versions.len);
    defer gpa.free(order_idx);
    for (order_idx, 0..) |*slot, i| slot.* = i;

    std.mem.sort(usize, order_idx, versions, struct {
        fn lessThan(vs: []const select.IndexVersion, a: usize, b: usize) bool {
            return vs[a].version.order(vs[b].version) == .lt;
        }
    }.lessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    for (order_idx) |idx| {
        const v = versions[idx];
        try out.appendSlice(gpa, "{\"version\":\"");
        try v.version.appendCanonical(gpa, &out);
        try out.appendSlice(gpa, "\",\"sha256\":\"");
        try out.appendSlice(gpa, &v.sha256);
        try out.appendSlice(gpa, "\",\"size\":");
        try out.print(gpa, "{d}", .{v.size});
        try out.appendSlice(gpa, ",\"mahina\":\"");
        try v.mahina.appendCanonical(gpa, &out);
        try out.appendSlice(gpa, "\",\"deps\":{");
        for (v.deps, 0..) |d, di| {
            if (di > 0) try out.append(gpa, ',');
            try out.append(gpa, '"');
            try out.appendSlice(gpa, d.key);
            try out.appendSlice(gpa, "\":\"");
            try out.appendSlice(gpa, d.id.namespace);
            try out.append(gpa, '/');
            try out.appendSlice(gpa, d.id.name);
            try out.append(gpa, '@');
            try d.version.appendCanonical(gpa, &out);
            try out.append(gpa, '"');
        }
        try out.appendSlice(gpa, "},\"yanked\":");
        try out.appendSlice(gpa, if (v.yanked) "true" else "false");
        try out.appendSlice(gpa, "}\n");
    }

    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "index: parses gothab NDJSON including shorthand mahina and dep versions" {
    const gpa = std.testing.allocator;
    const sha: [64]u8 = @splat('a');
    const doc = try std.fmt.allocPrint(gpa,
        \\{{"version":"1.0.0","sha256":"{s}","size":1234,"mahina":"0.2","deps":{{}},"yanked":true}}
        \\{{"version":"2.1.0","sha256":"{s}","size":5120,"mahina":"0.2.0","deps":{{"time":"std/time@1.0","util":"acme/util@0.3.1"}},"yanked":false}}
        \\
    , .{ &sha, &sha });
    defer gpa.free(doc);

    var idx = try parseOwned(gpa, doc);
    defer idx.deinit();

    try std.testing.expectEqual(@as(usize, 2), idx.versions.len);
    try std.testing.expect(idx.versions[0].yanked);
    try std.testing.expectEqual(@as(u64, 1234), idx.versions[0].size);
    try std.testing.expectEqual(@as(u32, 0), idx.versions[0].mahina.major);
    try std.testing.expectEqual(@as(u32, 2), idx.versions[0].mahina.minor);
    try std.testing.expectEqual(@as(u32, 0), idx.versions[0].mahina.patch);

    try std.testing.expect(!idx.versions[1].yanked);
    try std.testing.expectEqual(@as(usize, 2), idx.versions[1].deps.len);
    try std.testing.expectEqualStrings("time", idx.versions[1].deps[0].key);
    try std.testing.expectEqualStrings("std", idx.versions[1].deps[0].id.namespace);
    try std.testing.expectEqualStrings("time", idx.versions[1].deps[0].id.name);

    // Round-trip through formatNdjson
    const formatted = try formatNdjson(gpa, idx.versions);
    defer gpa.free(formatted);
    var idx2 = try parseOwned(gpa, formatted);
    defer idx2.deinit();
    try std.testing.expectEqual(@as(usize, 2), idx2.versions.len);
}

test "index: rejects malformed lines, bad hashes, bad deps, oversized archives, and duplicates" {
    const gpa = std.testing.allocator;
    const sha: [64]u8 = @splat('b');

    try std.testing.expectError(error.InvalidJson, parseOwned(gpa, "not json\n"));
    try std.testing.expectError(error.InvalidJson, parseOwned(gpa, "\n"));

    // Duplicate version
    {
        const dup = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":10,"mahina":"0.2"}}
            \\{{"version":"1.0.0","sha256":"{s}","size":10,"mahina":"0.2"}}
            \\
        , .{ &sha, &sha });
        defer gpa.free(dup);
        try std.testing.expectError(error.DuplicateVersion, parseOwned(gpa, dup));
    }

    // Bad hash (uppercase)
    {
        const upper_sha: [64]u8 = @splat('A');
        const bad = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":10,"mahina":"0.2"}}
        , .{&upper_sha});
        defer gpa.free(bad);
        try std.testing.expectError(error.InvalidHash, parseOwned(gpa, bad));
    }

    // Size > 4 MiB
    {
        const big = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":{d},"mahina":"0.2"}}
        , .{ &sha, archive.max_packed_bytes + 1 });
        defer gpa.free(big);
        try std.testing.expectError(error.InvalidSize, parseOwned(gpa, big));
    }

    // Path dep in index
    {
        const path_dep = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":10,"mahina":"0.2","deps":{{"x":"path:../x"}}}}
        , .{&sha});
        defer gpa.free(path_dep);
        try std.testing.expectError(error.InvalidDepSpec, parseOwned(gpa, path_dep));
    }

    // Built-in dep key
    {
        const bi = try std.fmt.allocPrint(gpa,
            \\{{"version":"1.0.0","sha256":"{s}","size":10,"mahina":"0.2","deps":{{"string":"acme/str@1.0"}}}}
        , .{&sha});
        defer gpa.free(bi);
        try std.testing.expectError(error.InvalidDepKey, parseOwned(gpa, bi));
    }

    // Allocation failures leak nothing
    const ok_doc = try std.fmt.allocPrint(gpa,
        \\{{"version":"1.0.0","sha256":"{s}","size":10,"mahina":"0.2","deps":{{"time":"std/time@1.0"}}}}
        \\{{"version":"1.1.0","sha256":"{s}","size":20,"mahina":"0.2","deps":{{"time":"std/time@1.1"}},"yanked":true}}
        \\
    , .{ &sha, &sha });
    defer gpa.free(ok_doc);
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run(alloc: std.mem.Allocator, data: []const u8) !void {
            var idx = try parseOwned(alloc, data);
            idx.deinit();
        }
    }.run, .{ok_doc});
}
