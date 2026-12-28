//! Doc 92 §5: the VM's package map and path-resolution helpers.
//!
//! The VM reads no manifest or lockfile (§5.5). A host (the CLI via
//! `pkg/project.zig`, an embedder via the C/Rust API, or the keyframe/effect
//! restorer on replay) supplies a `PackageMap` describing each owner and its
//! direct dependencies, together with a `PackageReader` that reads package files
//! in `off`/`record` mode.
//!
//! Dependency-free on purpose (no `std.Io`, no OS): the VM core and
//! `wasm32-freestanding` import this file directly.

const std = @import("std");

/// Identifies the owner of a compiled chunk (`Proto.owner`).
/// Owner 0 is always the project; owners `1..owners.len` are packages.
pub const OwnerId = u32;

pub const project_owner: OwnerId = 0;

/// Kind of an owner in `PackageMap`. Wire ordinals are stored in
/// `schema/trace.json` (`PkgOwner.kind`); append-only.
pub const PackageKind = enum(u8) {
    project = 0,
    registry = 1,
    path = 2,
};

/// One direct dependency edge from an owner's `[dependencies]` table.
pub const DepEdge = struct {
    /// Short name as written in `[dependencies]` (e.g. `"csv"`, `"util"`).
    key: []const u8,
    /// Target package owner id (`>= 1` and `< owners.len`).
    owner: OwnerId,
};

/// One owner in the package graph.
pub const Owner = struct {
    kind: PackageKind,
    /// Prefix for `package.loaded` keys: `"pkg:<key_prefix>/<rel>"` for
    /// `.registry`, `"path:<key_prefix>:<rel>"` for `.path`.
    /// Empty for `.project`; `"<ns>/<name>"` for `.registry`; normalized
    /// project-relative folder (e.g. `"../util"`) for `.path`.
    key_prefix: []const u8,
    /// Prefix for shown names (`"<shown_prefix>/<rel>"`).
    /// Empty for `.project`; `"<ns>/<name>@<version>"` for `.registry`;
    /// normalized project-relative folder for `.path`.
    shown_prefix: []const u8,
    /// Direct dependencies of this owner (short name → target owner id).
    deps: []const DepEdge = &.{},

    /// Look up a dependency by short name. Uses O(log D) binary search when
    /// `sorted` is true (always set by `clone` and `project.loadForDir`), and
    /// falls back to linear scan only for uncloned hand-built maps.
    pub fn findDep(self: *const Owner, key: []const u8) ?OwnerId {
        return self.findDepImpl(key, false, null);
    }

    pub fn findDepSorted(self: *const Owner, key: []const u8, comparisons: ?*usize) ?OwnerId {
        return self.findDepImpl(key, true, comparisons);
    }

    fn findDepImpl(self: *const Owner, key: []const u8, sorted: bool, comparisons: ?*usize) ?OwnerId {
        if (sorted) {
            var lo: usize = 0;
            var hi: usize = self.deps.len;
            while (lo < hi) {
                if (comparisons) |c| c.* += 1;
                const mid = lo + (hi - lo) / 2;
                switch (std.mem.order(u8, key, self.deps[mid].key)) {
                    .eq => return self.deps[mid].owner,
                    .lt => hi = mid,
                    .gt => lo = mid + 1,
                }
            }
            return null;
        }
        for (self.deps) |d| {
            if (comparisons) |c| c.* += 1;
            if (std.mem.eql(u8, d.key, key)) return d.owner;
        }
        return null;
    }
};

pub fn sortDepEdges(deps: []DepEdge) void {
    std.mem.sort(DepEdge, deps, {}, struct {
        fn lessThan(_: void, a: DepEdge, b: DepEdge) bool {
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lessThan);
}

/// The immutable package graph passed to a VM or recorded in a trace.
pub const PackageMap = struct {
    /// Whether the project has an active project root (e.g. `mahina.toml` was
    /// found, or the embedder configured one). When true, Rule 1 file reads for
    /// owner 0 go through `PackageReader` (relative to project root); when
    /// false, Rule 1 for owner 0 uses `obtainFileRead` (relative to cwd).
    has_project_root: bool = false,
    /// True when every owner's `deps` slice is sorted ascending by `key`
    /// (guaranteed by `clone` and `pkg/project.zig`), enabling O(log D)
    /// binary search in `findDep`.
    deps_sorted: bool = false,
    /// Owners indexed by `OwnerId`. Either empty (no packages configured; owner
    /// 0 has no dependencies), or `owners[0]` is `.project` and `owners[1..]`
    /// are `.registry`/`.path`.
    owners: []const Owner = &.{},

    pub fn isEmpty(self: *const PackageMap) bool {
        return !self.has_project_root and self.owners.len == 0;
    }

    pub fn ownerCount(self: *const PackageMap) usize {
        return if (self.owners.len == 0) 1 else self.owners.len;
    }

    pub fn isValidOwner(self: *const PackageMap, id: OwnerId) bool {
        if (self.owners.len == 0) return id == project_owner;
        return id < self.owners.len;
    }

    pub fn getOwner(self: *const PackageMap, id: OwnerId) ?*const Owner {
        if (id >= self.owners.len) return null;
        return &self.owners[id];
    }

    pub fn findDep(self: *const PackageMap, owner: OwnerId, short_name: []const u8) ?OwnerId {
        return self.findDepCounted(owner, short_name, null);
    }

    pub fn findDepCounted(self: *const PackageMap, owner: OwnerId, short_name: []const u8, comparisons: ?*usize) ?OwnerId {
        const o = self.getOwner(owner) orelse return null;
        return o.findDepImpl(short_name, self.deps_sorted, comparisons);
    }
};

/// An arena-owned deep copy of a `PackageMap`.
pub const OwnedPackageMap = struct {
    arena: std.heap.ArenaAllocator,
    map: PackageMap,

    pub fn deinit(self: *OwnedPackageMap) void {
        self.arena.deinit();
    }
};

/// Outcome of a `PackageReader.read` call.
/// - `.found`: file exists; borrowed bytes valid until the next call on the reader.
/// - `.not_found`: file missing (or ordinary OS read error, matching project files).
/// - `.err`: host callback failure (e.g. Rust reader panic or re-entrancy error);
///   raises a guest runtime error carrying the message instead of reporting "no file".
pub const ReadResult = union(enum) {
    found: []const u8,
    not_found,
    err: []const u8,
};

/// Host callback that reads files belonging to the project root (`owner == 0`)
/// or an installed/path package (`owner >= 1`).
///
/// Called only in `off`/`record` mode (never on `replay`). Returned bytes borrow
/// host memory and are valid only until the next call on the same reader; the VM
/// copies them immediately into its heap.
pub const PackageReader = struct {
    ctx: *anyopaque,
    read: *const fn (ctx: *anyopaque, owner: OwnerId, shown_name: []const u8, rel_path: []const u8) ReadResult,
    /// Optional existence check without reading file contents (doc 92 §5.2).
    /// When null, the VM falls back to `read(...)`.
    exists: ?*const fn (ctx: *anyopaque, owner: OwnerId, shown_name: []const u8, rel_path: []const u8) bool = null,
};

fn canonicalOwners(owners: []const Owner) []const Owner {
    if (owners.len == 1 and owners[0].kind == .project and owners[0].deps.len == 0) return &.{};
    return owners;
}

/// Structural equality of two canonical (`deps_sorted`) `PackageMap`s.
/// Treats an empty `owners` slice and a lone `.project` owner with no deps as
/// identical (matching `PackageMap.ownerCount`).
pub fn eql(a: PackageMap, b: PackageMap) bool {
    if (a.has_project_root != b.has_project_root) return false;
    const ao = canonicalOwners(a.owners);
    const bo = canonicalOwners(b.owners);
    if (ao.len != bo.len) return false;
    for (ao, bo) |x, y| {
        if (x.kind != y.kind) return false;
        if (!std.mem.eql(u8, x.key_prefix, y.key_prefix)) return false;
        if (!std.mem.eql(u8, x.shown_prefix, y.shown_prefix)) return false;
        if (x.deps.len != y.deps.len) return false;
        for (x.deps, y.deps) |dx, dy| {
            if (dx.owner != dy.owner) return false;
            if (!std.mem.eql(u8, dx.key, dy.key)) return false;
        }
    }
    return true;
}

/// One remembered `(owner, name) -> package.loaded key` resolution (doc 92 §5.3).
pub const ResolvedEntry = struct {
    owner: OwnerId,
    name: []u8,
    key: []u8,
};

/// Off-heap deterministic cache of successful `(owner, name) -> pkg:...` resolutions.
/// Kept off the GC heap so it never affects object ids or GC pacing; serialized
/// in `Keyframe.pkg_resolved` so a restored run skips repeat disk probes identically
/// to the original run.
pub const ResolvedCache = struct {
    entries: std.ArrayList(ResolvedEntry) = .empty,
    index: std.HashMapUnmanaged(Key, usize, KeyContext, std.hash_map.default_max_load_percentage) = .empty,

    pub const Key = struct {
        owner: OwnerId,
        name: []const u8,
    };

    pub const KeyContext = struct {
        pub fn hash(_: KeyContext, k: Key) u64 {
            var h = std.hash.Wyhash.init(@as(u64, k.owner));
            h.update(k.name);
            return h.final();
        }
        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.owner == b.owner and std.mem.eql(u8, a.name, b.name);
        }
    };

    pub fn deinit(self: *ResolvedCache, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| {
            gpa.free(e.name);
            gpa.free(e.key);
        }
        self.entries.deinit(gpa);
        self.index.deinit(gpa);
    }

    pub fn clear(self: *ResolvedCache, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| {
            gpa.free(e.name);
            gpa.free(e.key);
        }
        self.entries.clearRetainingCapacity();
        self.index.clearRetainingCapacity();
    }

    /// Zero-allocation O(1) lookup.
    pub fn get(self: *const ResolvedCache, owner: OwnerId, name: []const u8) ?[]const u8 {
        const idx = self.index.get(.{ .owner = owner, .name = name }) orelse return null;
        return self.entries.items[idx].key;
    }

    /// Record `(owner, name) -> key`. Preserves deterministic insertion order.
    pub fn put(self: *ResolvedCache, gpa: std.mem.Allocator, owner: OwnerId, name: []const u8, key: []const u8) std.mem.Allocator.Error!void {
        if (self.index.get(.{ .owner = owner, .name = name })) |idx| {
            const entry = &self.entries.items[idx];
            if (std.mem.eql(u8, entry.key, key)) return;
            const new_key = try gpa.dupe(u8, key);
            gpa.free(entry.key);
            entry.key = new_key;
            return;
        }
        const name_copy = try gpa.dupe(u8, name);
        errdefer gpa.free(name_copy);
        const key_copy = try gpa.dupe(u8, key);
        errdefer gpa.free(key_copy);
        try self.entries.ensureUnusedCapacity(gpa, 1);
        const idx = self.entries.items.len;
        try self.index.put(gpa, .{ .owner = owner, .name = name_copy }, idx);
        self.entries.appendAssumeCapacity(.{ .owner = owner, .name = name_copy, .key = key_copy });
    }
};

/// True when `key_bytes` carries a package module prefix (`pkg:` or `path:`).
pub fn isPkgLoadedKeyPrefix(key_bytes: []const u8) bool {
    return std.mem.startsWith(u8, key_bytes, "pkg:") or std.mem.startsWith(u8, key_bytes, "path:");
}

/// Format a package's canonical `package.loaded` key (doc 92 §5.3):
/// - `.registry` → `"pkg:<key_prefix>/<rel>"`
/// - `.path`     → `"path:<key_prefix>:<rel>"`
pub fn formatLoadedKey(
    buf: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    kind: PackageKind,
    key_prefix: []const u8,
    rel: []const u8,
) std.mem.Allocator.Error![]const u8 {
    buf.clearRetainingCapacity();
    switch (kind) {
        .registry => {
            try buf.appendSlice(gpa, "pkg:");
            try buf.appendSlice(gpa, key_prefix);
            try buf.append(gpa, '/');
        },
        .path => {
            try buf.appendSlice(gpa, "path:");
            try buf.appendSlice(gpa, key_prefix);
            try buf.append(gpa, ':');
        },
        .project => unreachable,
    }
    try buf.appendSlice(gpa, rel);
    return buf.items;
}

fn isValidNormalizedRel(rel: []const u8) bool {
    return rel.len > 0 and rel[0] != '/' and rel[rel.len - 1] != '/' and
        std.mem.indexOf(u8, rel, "//") == null;
}

/// Check whether `key_bytes` is a valid package `package.loaded` key for some
/// package owner (`>= 1`) in `map`:
/// - `"pkg:<owner.key_prefix>/<rel>"` for a `.registry` owner
/// - `"path:<owner.key_prefix>:<rel>"` for a `.path` owner
/// Used when validating untrusted keyframe state (in-flight `.require`
/// activations and `Keyframe.pkg_resolved`).
pub fn isValidPkgLoadedKey(map: PackageMap, key_bytes: []const u8) bool {
    if (map.owners.len <= 1) return false;
    if (std.mem.startsWith(u8, key_bytes, "pkg:")) {
        const rest = key_bytes["pkg:".len..];
        for (map.owners[1..]) |o| {
            if (o.kind != .registry) continue;
            if (std.mem.startsWith(u8, rest, o.key_prefix) and
                rest.len > o.key_prefix.len + 1 and
                rest[o.key_prefix.len] == '/')
            {
                if (isValidNormalizedRel(rest[o.key_prefix.len + 1 ..])) return true;
            }
        }
        return false;
    }
    if (std.mem.startsWith(u8, key_bytes, "path:")) {
        const rest = key_bytes["path:".len..];
        const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return false;
        const prefix = rest[0..colon];
        const rel = rest[colon + 1 ..];
        if (!isValidNormalizedRel(rel)) return false;
        for (map.owners[1..]) |o| {
            if (o.kind != .path) continue;
            if (std.mem.eql(u8, o.key_prefix, prefix)) return true;
        }
        return false;
    }
    return false;
}

pub const ValidateError = error{
    InvalidProjectOwner,
    InvalidPackageOwner,
    InvalidPrefix,
    DuplicateKeyPrefix,
    InvalidDepKey,
    DuplicateDepKey,
    InvalidDepTarget,
    OutOfMemory,
};

/// Validate a `PackageMap` as untrusted input (from a recording or embedding
/// host) before installing it on a VM. Runs in O(N log N) worst-case time
/// (using comparison sorting rather than hashing, so hostile recordings with
/// 100,000 keys cannot trigger quadratic behavior or hash collisions).
/// Refuses duplicate `(kind, key_prefix)` among package owners and duplicate
/// dependency keys within an owner.
pub fn validate(gpa: std.mem.Allocator, map: PackageMap) ValidateError!void {
    return validateCounted(gpa, map, null);
}

pub fn validateCounted(gpa: std.mem.Allocator, map: PackageMap, comparisons: ?*usize) ValidateError!void {
    if (map.owners.len == 0) return;

    const root = map.owners[0];
    if (root.kind != .project or root.key_prefix.len != 0 or root.shown_prefix.len != 0)
        return error.InvalidProjectOwner;

    const pkg_owners = map.owners[1..];
    for (pkg_owners) |o| {
        if (o.kind == .project) return error.InvalidPackageOwner;
        if (!isValidPrefix(o.key_prefix, false) or !isValidPrefix(o.shown_prefix, false))
            return error.InvalidPrefix;
        if (std.mem.indexOfScalar(u8, o.key_prefix, ':') != null)
            return error.InvalidPrefix;
    }

    // Check duplicate `(kind, key_prefix)` across package owners in O(P log P).
    if (pkg_owners.len > 1) {
        const OwnerKey = struct { kind: PackageKind, prefix: []const u8 };
        const keys = try gpa.alloc(OwnerKey, pkg_owners.len);
        defer gpa.free(keys);
        for (pkg_owners, 0..) |o, i| keys[i] = .{ .kind = o.kind, .prefix = o.key_prefix };
        const Ctx = struct {
            cmp: ?*usize,
            fn lessThan(ctx: @This(), a: OwnerKey, b: OwnerKey) bool {
                if (ctx.cmp) |c| c.* += 1;
                if (a.kind != b.kind) return @intFromEnum(a.kind) < @intFromEnum(b.kind);
                return std.mem.order(u8, a.prefix, b.prefix) == .lt;
            }
        };
        std.mem.sort(OwnerKey, keys, Ctx{ .cmp = comparisons }, Ctx.lessThan);
        for (1..keys.len) |i| {
            if (comparisons) |c| c.* += 1;
            if (keys[i - 1].kind == keys[i].kind and std.mem.eql(u8, keys[i - 1].prefix, keys[i].prefix))
                return error.DuplicateKeyPrefix;
        }
    }

    var dep_keys: std.ArrayList([]const u8) = .empty;
    defer dep_keys.deinit(gpa);

    for (map.owners, 0..) |o, owner_idx| {
        dep_keys.clearRetainingCapacity();
        try dep_keys.ensureUnusedCapacity(gpa, o.deps.len);
        for (o.deps) |d| {
            if (!isValidDepKey(d.key)) return error.InvalidDepKey;
            if (d.owner == project_owner or d.owner >= map.owners.len or d.owner == owner_idx)
                return error.InvalidDepTarget;
            dep_keys.appendAssumeCapacity(d.key);
        }
        if (dep_keys.items.len > 1) {
            const Ctx = struct {
                cmp: ?*usize,
                fn lessThan(ctx: @This(), a: []const u8, b: []const u8) bool {
                    if (ctx.cmp) |c| c.* += 1;
                    return std.mem.order(u8, a, b) == .lt;
                }
            };
            std.mem.sort([]const u8, dep_keys.items, Ctx{ .cmp = comparisons }, Ctx.lessThan);
            for (1..dep_keys.items.len) |i| {
                if (comparisons) |c| c.* += 1;
                if (std.mem.eql(u8, dep_keys.items[i - 1], dep_keys.items[i]))
                    return error.DuplicateDepKey;
            }
        }
    }
}

fn isValidPrefix(s: []const u8, allow_empty: bool) bool {
    if (s.len == 0) return allow_empty;
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    if (s[0] == '/' or s[s.len - 1] == '/') return false;
    for (s) |c| {
        if (c < 0x20 or c == 0x7f or c == '\\') return false;
    }
    return true;
}

fn isValidDepKey(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.unicode.utf8ValidateSlice(s)) return false;
    for (s) |c| {
        if (c < 0x20 or c == 0x7f or c == '.' or c == '/' or c == '\\' or c == ':') return false;
    }
    return true;
}

/// Deep-copy `map` into a self-contained arena so the VM does not borrow host
/// or deserialization memory.
pub fn clone(gpa: std.mem.Allocator, map: PackageMap) std.mem.Allocator.Error!OwnedPackageMap {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const owners = try a.alloc(Owner, map.owners.len);
    for (map.owners, 0..) |o, i| {
        const deps = try a.alloc(DepEdge, o.deps.len);
        for (o.deps, 0..) |d, j| {
            deps[j] = .{
                .key = try a.dupe(u8, d.key),
                .owner = d.owner,
            };
        }
        sortDepEdges(deps);
        owners[i] = .{
            .kind = o.kind,
            .key_prefix = try a.dupe(u8, o.key_prefix),
            .shown_prefix = try a.dupe(u8, o.shown_prefix),
            .deps = deps,
        };
    }

    return .{
        .arena = arena,
        .map = .{
            .has_project_root = map.has_project_root,
            .deps_sorted = true,
            .owners = owners,
        },
    };
}

// ---------------------------------------------------------------------------
// Path & module-name rules (§5.2) — shared by runtime `require` and LSP (§5.6)
// ---------------------------------------------------------------------------

/// Rule 1 trigger: `name` ends in `.mah` or `.lua`.
pub fn hasScriptExt(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".mah") or std.mem.endsWith(u8, name, ".lua");
}

pub const Rule1Error = error{
    AbsolutePath,
    Backslash,
    Colon,
    NulByte,
    ParentSegment,
    OutOfMemory,
};

/// Validate a Rule 1 file path (`name` ends in `.mah` or `.lua`) per §5.2 and
/// return a normalized relative path (`./` and empty `//` segments dropped).
/// Rejects leading `/`, `\`, `:`, NUL, and any `..` segment.
/// Zero-allocation validation of a Rule 1 file path (`name` ends in `.mah` or `.lua`).
/// Rejects leading `/`, `\`, `:`, NUL, and any `..` segment.
pub fn validateRule1Path(name: []const u8) Rule1Error!void {
    if (name.len > 0 and name[0] == '/') return error.AbsolutePath;
    for (name) |c| {
        if (c == '\\') return error.Backslash;
        if (c == ':') return error.Colon;
        if (c == 0) return error.NulByte;
    }
    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return error.ParentSegment;
    }
}

/// Validate a Rule 1 file path (`name` ends in `.mah` or `.lua`) per §5.2 and
/// return a normalized relative path (`./` and empty `//` segments dropped).
/// Rejects leading `/`, `\`, `:`, NUL, and any `..` segment.
pub fn validateAndNormalizeRule1Path(gpa: std.mem.Allocator, name: []const u8) Rule1Error![]u8 {
    try validateRule1Path(name);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var it = std.mem.splitScalar(u8, name, '/');
    var first = true;
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (!first) try out.append(gpa, '/');
        try out.appendSlice(gpa, seg);
        first = false;
    }
    return out.toOwnedSlice(gpa);
}

/// Pure lexical normalization of a `package.path` candidate path (POSIX `/`,
/// dropping `.` and empty segments and collapsing `dir/..`). Used to decide
/// whether two templates in `package.path` refer to the same file (doc 92 §5.2).
pub fn normalizeCandidatePath(gpa: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]u8 {
    const is_abs = raw.len > 0 and raw[0] == '/';
    var segs: std.ArrayList([]const u8) = .empty;
    defer segs.deinit(gpa);

    var it = std.mem.splitScalar(u8, raw, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (segs.items.len > 0 and !std.mem.eql(u8, segs.items[segs.items.len - 1], "..")) {
                _ = segs.pop();
            } else if (!is_abs) {
                try segs.append(gpa, "..");
            }
            continue;
        }
        try segs.append(gpa, seg);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (is_abs) {
        if (segs.items.len == 0) {
            try out.append(gpa, '/');
            return out.toOwnedSlice(gpa);
        }
        for (segs.items) |s| {
            try out.append(gpa, '/');
            try out.appendSlice(gpa, s);
        }
        return out.toOwnedSlice(gpa);
    }
    if (segs.items.len == 0) {
        try out.append(gpa, '.');
        return out.toOwnedSlice(gpa);
    }
    for (segs.items, 0..) |s, i| {
        if (i > 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, s);
    }
    return out.toOwnedSlice(gpa);
}

pub const PackageModulePathError = error{
    AbsolutePath,
    Backslash,
    Colon,
    NulByte,
    ParentSegment,
    InvalidSegment,
    OutOfMemory,
};

/// Validate and normalize a package module name (Rule 4 inside a package, or
/// the submodule tail after the first dot in Rule 3). Allows both `.` and `/`
/// separators (so `require("sub/x")`, `require("./sub//x")`, and
/// `require("sub.x")` map to the same normalized relative path `"sub/x"` and
/// identical `package.loaded` key), while applying Rule 1's refusals (no
/// leading `/`, `\`, `:`, NUL, or `..` segments) and refusing trailing `/` or
/// empty dot segments (`.a`, `a.`, `a..b`).
pub fn normalizePackageModulePath(gpa: std.mem.Allocator, raw: []const u8) PackageModulePathError![]u8 {
    if (raw.len == 0) return error.InvalidSegment;
    if (raw[0] == '/') return error.AbsolutePath;
    if (raw[raw.len - 1] == '/') return error.InvalidSegment;
    for (raw) |c| {
        if (c == '\\') return error.Backslash;
        if (c == ':') return error.Colon;
        if (c == 0) return error.NulByte;
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    var slash_it = std.mem.splitScalar(u8, raw, '/');
    var first = true;
    while (slash_it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) return error.ParentSegment;

        var dot_it = std.mem.splitScalar(u8, seg, '.');
        while (dot_it.next()) |part| {
            if (part.len == 0) return error.InvalidSegment;
            if (!first) try out.append(gpa, '/');
            try out.appendSlice(gpa, part);
            first = false;
        }
    }
    if (out.items.len == 0) return error.InvalidSegment;
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "pkg_map: validate accepts empty and well-formed graphs" {
    const gpa = std.testing.allocator;
    try validate(gpa, .{});
    try validate(gpa, .{ .has_project_root = true });

    const owners = [_]Owner{
        .{
            .kind = .project,
            .key_prefix = "",
            .shown_prefix = "",
            .deps = &.{
                .{ .key = "csv", .owner = 1 },
                .{ .key = "util", .owner = 2 },
            },
        },
        .{
            .kind = .registry,
            .key_prefix = "serialexp/csv",
            .shown_prefix = "serialexp/csv@2.1.0",
            .deps = &.{},
        },
        .{
            .kind = .path,
            .key_prefix = "../util",
            .shown_prefix = "../util",
            .deps = &.{
                .{ .key = "csv", .owner = 1 },
            },
        },
    };
    const m: PackageMap = .{ .has_project_root = true, .owners = &owners };
    try validate(gpa, m);

    var owned = try clone(std.testing.allocator, m);
    defer owned.deinit();
    try std.testing.expectEqual(@as(usize, 3), owned.map.owners.len);
    try std.testing.expectEqual(@as(?OwnerId, 1), owned.map.findDep(0, "csv"));
    try std.testing.expectEqual(@as(?OwnerId, 2), owned.map.findDep(0, "util"));
    try std.testing.expectEqual(@as(?OwnerId, 1), owned.map.findDep(2, "csv"));
    try std.testing.expectEqual(@as(?OwnerId, null), owned.map.findDep(1, "util"));
}

test "pkg_map: validate rejects malformed untrusted maps" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidProjectOwner, validate(gpa, .{
        .owners = &.{.{ .kind = .registry, .key_prefix = "a/b", .shown_prefix = "a/b@1.0.0" }},
    }));
    try std.testing.expectError(error.InvalidPackageOwner, validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
        },
    }));
    try std.testing.expectError(error.InvalidDepTarget, validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = &.{.{ .key = "x", .owner = 5 }} },
        },
    }));
    try std.testing.expectError(error.InvalidDepTarget, validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .path, .key_prefix = "../a", .shown_prefix = "../a", .deps = &.{.{ .key = "root", .owner = 0 }} },
        },
    }));
    try std.testing.expectError(error.InvalidDepTarget, validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .path, .key_prefix = "../a", .shown_prefix = "../a", .deps = &.{.{ .key = "self", .owner = 1 }} },
        },
    }));
    try std.testing.expectError(error.DuplicateDepKey, validate(gpa, .{
        .owners = &.{
            .{
                .kind = .project,
                .key_prefix = "",
                .shown_prefix = "",
                .deps = &.{
                    .{ .key = "a", .owner = 1 },
                    .{ .key = "a", .owner = 1 },
                },
            },
            .{ .kind = .path, .key_prefix = "../a", .shown_prefix = "../a" },
        },
    }));
    try std.testing.expectError(error.InvalidPrefix, validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .path, .key_prefix = "pkg:a", .shown_prefix = "a" },
        },
    }));
}

test "pkg_map: Rule 1 path validation and normalization" {
    const a = std.testing.allocator;
    const p1 = try validateAndNormalizeRule1Path(a, "./sub//foo.mah");
    defer a.free(p1);
    try std.testing.expectEqualStrings("sub/foo.mah", p1);

    const p2 = try validateAndNormalizeRule1Path(a, "a.b/c.lua");
    defer a.free(p2);
    try std.testing.expectEqualStrings("a.b/c.lua", p2);

    try std.testing.expectError(error.AbsolutePath, validateAndNormalizeRule1Path(a, "/etc/a.mah"));
    try std.testing.expectError(error.ParentSegment, validateAndNormalizeRule1Path(a, "../a.mah"));
    try std.testing.expectError(error.ParentSegment, validateAndNormalizeRule1Path(a, "sub/../a.mah"));
    try std.testing.expectError(error.Colon, validateAndNormalizeRule1Path(a, "pkg:a.mah"));
    try std.testing.expectError(error.Backslash, validateAndNormalizeRule1Path(a, "a\\b.mah"));
}

test "pkg_map: package module path validation and normalization (L7)" {
    const a = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "write", .want = "write" },
        .{ .in = "sub.write", .want = "sub/write" },
        .{ .in = "sub/write", .want = "sub/write" },
        .{ .in = "./sub//write", .want = "sub/write" },
        .{ .in = "a/b.c", .want = "a/b/c" },
        .{ .in = "my-sub.v2", .want = "my-sub/v2" },
    };
    for (cases) |tc| {
        const got = try normalizePackageModulePath(a, tc.in);
        defer a.free(got);
        try std.testing.expectEqualStrings(tc.want, got);
    }

    try std.testing.expectError(error.InvalidSegment, normalizePackageModulePath(a, ""));
    try std.testing.expectError(error.InvalidSegment, normalizePackageModulePath(a, "."));
    try std.testing.expectError(error.InvalidSegment, normalizePackageModulePath(a, "./"));
    try std.testing.expectError(error.InvalidSegment, normalizePackageModulePath(a, ".a"));
    try std.testing.expectError(error.InvalidSegment, normalizePackageModulePath(a, "a."));
    try std.testing.expectError(error.InvalidSegment, normalizePackageModulePath(a, "a..b"));
    try std.testing.expectError(error.InvalidSegment, normalizePackageModulePath(a, "sub/"));
    try std.testing.expectError(error.AbsolutePath, normalizePackageModulePath(a, "/sub/x"));
    try std.testing.expectError(error.ParentSegment, normalizePackageModulePath(a, "../x"));
    try std.testing.expectError(error.ParentSegment, normalizePackageModulePath(a, "sub/../x"));
    try std.testing.expectError(error.Backslash, normalizePackageModulePath(a, "sub\\x"));
    try std.testing.expectError(error.Colon, normalizePackageModulePath(a, "sub:x"));
    try std.testing.expectError(error.NulByte, normalizePackageModulePath(a, "sub\x00x"));
}

test "pkg_map: M2 distinct pkg: and path: loaded keys and validation" {
    const a = std.testing.allocator;
    const m: PackageMap = .{
        .has_project_root = true,
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .registry, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv@2.1.0" },
            .{ .kind = .path, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv" },
            .{ .kind = .path, .key_prefix = "../util", .shown_prefix = "../util" },
            .{ .kind = .path, .key_prefix = "../util/sub", .shown_prefix = "../util/sub" },
        },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);

    try std.testing.expectEqualStrings("pkg:serialexp/csv/init.mah", try formatLoadedKey(&buf, a, .registry, "serialexp/csv", "init.mah"));
    try std.testing.expectEqualStrings("path:serialexp/csv:init.mah", try formatLoadedKey(&buf, a, .path, "serialexp/csv", "init.mah"));
    try std.testing.expectEqualStrings("path:../util:sub/init.mah", try formatLoadedKey(&buf, a, .path, "../util", "sub/init.mah"));
    try std.testing.expectEqualStrings("path:../util/sub:init.mah", try formatLoadedKey(&buf, a, .path, "../util/sub", "init.mah"));

    try std.testing.expect(isValidPkgLoadedKey(m, "pkg:serialexp/csv/init.mah"));
    try std.testing.expect(isValidPkgLoadedKey(m, "path:serialexp/csv:init.mah"));
    try std.testing.expect(isValidPkgLoadedKey(m, "path:../util:sub/init.mah"));
    try std.testing.expect(isValidPkgLoadedKey(m, "path:../util/sub:init.mah"));
    // Wrong kind prefix rejected:
    try std.testing.expect(!isValidPkgLoadedKey(m, "pkg:../util/init.mah"));
    try std.testing.expect(!isValidPkgLoadedKey(m, "path:acme/ghost:init.mah"));
    try std.testing.expect(!isValidPkgLoadedKey(m, "path:../util/init.mah"));
    try std.testing.expect(!isValidPkgLoadedKey(m, "path:../util:"));
}

test "pkg_map: validate refuses duplicate (kind, key_prefix) but allows registry and path with same folder" {
    const gpa = std.testing.allocator;
    // Two registry owners with the same key_prefix -> DuplicateKeyPrefix.
    try std.testing.expectError(error.DuplicateKeyPrefix, validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .registry, .key_prefix = "acme/csv", .shown_prefix = "acme/csv@1.0.0" },
            .{ .kind = .registry, .key_prefix = "acme/csv", .shown_prefix = "acme/csv@2.0.0" },
        },
    }));
    // Two path owners with the same key_prefix -> DuplicateKeyPrefix.
    try std.testing.expectError(error.DuplicateKeyPrefix, validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .path, .key_prefix = "../util", .shown_prefix = "../util" },
            .{ .kind = .path, .key_prefix = "../util", .shown_prefix = "../util" },
        },
    }));
    // Registry package and path dependency with the same string are distinct kinds -> allowed.
    try validate(gpa, .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "" },
            .{ .kind = .registry, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv@2.1.0" },
            .{ .kind = .path, .key_prefix = "serialexp/csv", .shown_prefix = "serialexp/csv" },
        },
    });
}

test "pkg_map: scale (§12) — 1,000-package binary search and 10,000-key O(n log n) validate" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. 1,000 packages, 1,000 deps on owner 0 in reverse order -> clone sorts,
    //    binary search takes <= 12 comparisons (not 1,000).
    const n_pkgs: usize = 1000;
    const owners = try a.alloc(Owner, 1 + n_pkgs);
    const deps = try a.alloc(DepEdge, n_pkgs);
    for (0..n_pkgs) |i| {
        const idx = n_pkgs - 1 - i; // reversed input order
        const key = try std.fmt.allocPrint(a, "pkg_{d:0>4}", .{idx});
        const pref = try std.fmt.allocPrint(a, "ns/pkg_{d:0>4}", .{idx});
        const shown = try std.fmt.allocPrint(a, "ns/pkg_{d:0>4}@1.0.0", .{idx});
        deps[i] = .{ .key = key, .owner = @intCast(i + 1) };
        owners[i + 1] = .{ .kind = .registry, .key_prefix = pref, .shown_prefix = shown };
    }
    owners[0] = .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = deps };
    const map: PackageMap = .{ .has_project_root = true, .owners = owners };

    var val_cmps: usize = 0;
    try validateCounted(gpa, map, &val_cmps);
    // O(N log N) for 1,000 owners + 1,000 deps: << 100,000 comparisons (quadratic would be ~1,000,000).
    try std.testing.expect(val_cmps < 60_000);

    var owned = try clone(gpa, map);
    defer owned.deinit();
    try std.testing.expect(owned.map.deps_sorted);

    // Every lookup takes <= ceil(log2(1000)) + 1 = 11 comparisons.
    for ([_][]const u8{ "pkg_0000", "pkg_0499", "pkg_0999", "pkg_missing" }) |needle| {
        var cmps: usize = 0;
        const found = owned.map.findDepCounted(0, needle, &cmps);
        try std.testing.expect(cmps <= 12);
        if (std.mem.eql(u8, needle, "pkg_missing")) {
            try std.testing.expect(found == null);
        } else {
            try std.testing.expect(found != null);
        }
    }

    // 2. Hostile recording with 10,000 keys on one owner: O(n log n) stays under 300k comparisons
    //    (quadratic would be 50,000,000 comparisons).
    const n_keys: usize = 10_000;
    const many_deps = try a.alloc(DepEdge, n_keys);
    for (0..n_keys) |i| {
        many_deps[i] = .{
            .key = try std.fmt.allocPrint(a, "k_{d:0>5}", .{n_keys - 1 - i}),
            .owner = 1,
        };
    }
    const big_map: PackageMap = .{
        .owners = &.{
            .{ .kind = .project, .key_prefix = "", .shown_prefix = "", .deps = many_deps },
            .{ .kind = .registry, .key_prefix = "ns/one", .shown_prefix = "ns/one@1.0.0" },
        },
    };
    var big_cmps: usize = 0;
    try validateCounted(gpa, big_map, &big_cmps);
    try std.testing.expect(big_cmps < 300_000);
}
