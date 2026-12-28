//! Doc 92 §5.2 & §5.5: CLI project discovery, lockfile verification, and
//! `PackageMap` + `PackageReader` construction.
//!
//! Host/CLI side only (uses `std.Io`); the VM core never imports this file.
//!
//! Walking up from the script's folder (or cwd for `-e`/REPL) locates the
//! nearest `mahina.toml`. When absent, startup performs only those walk-up
//! probes (zero extra file opens, §12). When present with dependencies, the
//! sibling `mahina-packages.lock` is parsed and verified against the project's
//! and every reachable path dependency's `[dependencies]` and `[registries]`;
//! a missing or stale lockfile fails with a message directing the user to
//! ``run `mahina install` ``.

const std = @import("std");
const mio = @import("../io.zig");
const pkg_map = @import("../pkg_map.zig");
const manifest = @import("manifest.zig");
const lockfile = @import("lockfile.zig");
const pkg_resolve = @import("../pkg_resolve.zig");
const cache = @import("cache.zig");

const Io = std.Io;

/// Countable file-open telemetry for §12 startup-cost tests.
pub const LoadStats = struct {
    file_opens: usize = 0,
};

pub const LoadOptions = struct {
    /// Optional ancestor directory at which to stop walking up (inclusive).
    /// Null walks all the way to the filesystem root.
    stop_dir: ?[]const u8 = null,
    /// Optional counter incremented on every file open attempt during load.
    stats: ?*LoadStats = null,
    /// Shared per-user registry package cache root (`$XDG_CACHE_HOME/mahina/packages`,
    /// doc 92 §7). When set, every `.registry` lockfile entry resolves to its
    /// unpacked cache folder, fails if absent (directing to `mahina install`),
    /// and touches its daily `.used` stamp file.
    cache_root: ?[]const u8 = null,
};

/// A loaded CLI project: owns its `PackageMap` and per-owner filesystem roots
/// for `PackageReader`.
pub const Project = struct {
    gpa: std.mem.Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    map: pkg_map.PackageMap,
    /// Absolute disk root for each owner (`owner_roots[0]` = project root;
    /// `owner_roots[i]` = resolved path dep root, or null for uncached registry
    /// packages until Phase 4 installs the cache).
    owner_roots: []const ?[]const u8,
    /// Scratch buffer backing the last borrowed `PackageReader.read` return.
    last: ?[]u8 = null,

    pub fn deinit(self: *Project) void {
        if (self.last) |b| self.gpa.free(b);
        self.last = null;
        self.arena.deinit();
    }

    pub fn reader(self: *Project) pkg_map.PackageReader {
        return .{ .ctx = self, .read = &readFn, .exists = &existsFn };
    }

    fn existsFn(ctx: *anyopaque, owner: pkg_map.OwnerId, _: []const u8, rel_path: []const u8) bool {
        const self: *Project = @ptrCast(@alignCast(ctx));
        if (owner >= self.owner_roots.len) return false;
        const root = self.owner_roots[owner] orelse return false;
        const full = std.fs.path.join(self.gpa, &.{ root, rel_path }) catch return false;
        defer self.gpa.free(full);
        const f = Io.Dir.cwd().openFile(self.io, full, .{ .mode = .read_only }) catch return false;
        defer f.close(self.io);
        const st = f.stat(self.io) catch return false;
        return st.kind != .directory;
    }

    /// Read a file under `owner`'s root. Ordinary OS read failures (missing
    /// file, permission denied, directory) return `.not_found`, matching how
    /// `RealSystem.readFile` treats the project's own files (L8).
    fn readFn(ctx: *anyopaque, owner: pkg_map.OwnerId, _: []const u8, rel_path: []const u8) pkg_map.ReadResult {
        const self: *Project = @ptrCast(@alignCast(ctx));
        if (self.last) |b| {
            self.gpa.free(b);
            self.last = null;
        }
        if (owner >= self.owner_roots.len) return .not_found;
        const root = self.owner_roots[owner] orelse return .not_found;
        const full = std.fs.path.join(self.gpa, &.{ root, rel_path }) catch return .not_found;
        defer self.gpa.free(full);
        const bytes = Io.Dir.cwd().readFileAlloc(
            self.io,
            full,
            self.gpa,
            Io.Limit.limited(mio.max_source_bytes),
        ) catch return .not_found;
        self.last = bytes;
        return .{ .found = bytes };
    }
};

pub const LoadResult = union(enum) {
    /// No `mahina.toml` was found in any ancestor directory.
    none,
    /// A `mahina.toml` was found and validated (with lockfile if it has deps).
    loaded: Project,
    /// A manifest or lockfile error; caller owns the formatted message.
    err: []u8,

    pub fn deinit(self: *LoadResult, gpa: std.mem.Allocator) void {
        switch (self.*) {
            .none => {},
            .loaded => |*p| p.deinit(),
            .err => |msg| gpa.free(msg),
        }
    }
};

/// Discover and load the project for a script path (walking up from the
/// script's directory).
pub fn loadForScript(gpa: std.mem.Allocator, io: Io, script_path: []const u8, opts: LoadOptions) std.mem.Allocator.Error!LoadResult {
    const abs_script = if (std.fs.path.isAbsolute(script_path))
        try std.fs.path.resolveAlloc(gpa, &.{script_path})
    else blk: {
        const cwd = std.process.currentPathAlloc(io, gpa) catch return .none;
        defer gpa.free(cwd);
        break :blk try std.fs.path.resolveAlloc(gpa, &.{ cwd, script_path });
    };
    defer gpa.free(abs_script);
    const start_dir = std.fs.path.dirname(abs_script) orelse abs_script;
    return loadForDir(gpa, io, start_dir, opts);
}

/// Discover and load the project for the current working directory (used by
/// `-e` and the REPL).
pub fn loadForCwd(gpa: std.mem.Allocator, io: Io, opts: LoadOptions) std.mem.Allocator.Error!LoadResult {
    const cwd = std.process.currentPathAlloc(io, gpa) catch return .none;
    defer gpa.free(cwd);
    return loadForDir(gpa, io, cwd, opts);
}

/// Errors ignored while probing `mahina.toml` during the upward walk:
/// - Always skipped (in both `start_dir` and ancestors): `IsDir` (a folder
///   happens to be named `mahina.toml`), `SymLinkLoop`, `NameTooLong`, `BadPathName`.
/// - On strict ancestors only (`is_ancestor == true`): `AccessDenied` and
///   `PermissionDenied`, so a project-less script below an unreadable ancestor
///   folder or unreadable ancestor `mahina.toml` still runs as `.none`.
fn skipWalkError(err: anyerror, is_ancestor: bool) bool {
    return switch (err) {
        error.IsDir, error.SymLinkLoop, error.NameTooLong, error.BadPathName => true,
        error.AccessDenied, error.PermissionDenied => is_ancestor,
        else => false,
    };
}

fn readOptionalFile(gpa: std.mem.Allocator, io: Io, path: []const u8, stats: ?*LoadStats) union(enum) {
    ok: []u8,
    not_found,
    err: anyerror,
} {
    if (stats) |s| s.file_opens += 1;
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, Io.Limit.limited(mio.max_source_bytes)) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return .not_found,
        else => return .{ .err = e },
    };
    return .{ .ok = bytes };
}

/// Walk up from `start_dir` to find the nearest `mahina.toml` and build the
/// `Project`.
pub fn loadForDir(gpa: std.mem.Allocator, io: Io, start_dir: []const u8, opts: LoadOptions) std.mem.Allocator.Error!LoadResult {
    const resolved_start = try std.fs.path.resolveAlloc(gpa, &.{start_dir});
    defer gpa.free(resolved_start);

    const stop_resolved: ?[]u8 = if (opts.stop_dir) |sd|
        try std.fs.path.resolveAlloc(gpa, &.{sd})
    else
        null;
    defer if (stop_resolved) |sr| gpa.free(sr);

    var cur: []const u8 = resolved_start;
    var found_root: ?[]const u8 = null;
    var manifest_bytes: ?[]u8 = null;
    defer if (manifest_bytes) |b| gpa.free(b);

    var is_ancestor = false;
    while (true) {
        const candidate = try std.fs.path.join(gpa, &.{ cur, "mahina.toml" });
        defer gpa.free(candidate);
        switch (readOptionalFile(gpa, io, candidate, opts.stats)) {
            .ok => |bytes| {
                found_root = cur;
                manifest_bytes = bytes;
                break;
            },
            .not_found => {},
            .err => |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                if (!skipWalkError(e, is_ancestor)) {
                    const msg = try std.fmt.allocPrint(gpa, "cannot read '{s}': {s}", .{ candidate, @errorName(e) });
                    return .{ .err = msg };
                }
            },
        }
        if (stop_resolved) |sr| {
            if (std.mem.eql(u8, cur, sr)) break;
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
        is_ancestor = true;
    }

    const project_root = found_root orelse return .none;
    const m_bytes = manifest_bytes.?;

    var proj_parsed = try manifest.parseOwned(gpa, m_bytes, .project);
    defer proj_parsed.deinit();
    const proj_manifest = switch (proj_parsed.result) {
        .ok => |m| m,
        .failed => |e| {
            const msg = try std.fmt.allocPrint(gpa, "{s}/mahina.toml:{d}:{d}: {s}", .{ project_root, e.line, e.column, e.message });
            return .{ .err = msg };
        },
    };

    // §4: A project without dependencies needs no lockfile, but Rule 1 still
    // resolves relative to the project root.
    if (proj_manifest.dependencies.len == 0) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const roots = try a.alloc(?[]const u8, 1);
        roots[0] = try a.dupe(u8, project_root);
        return .{ .loaded = .{
            .gpa = gpa,
            .io = io,
            .arena = arena,
            .map = .{ .has_project_root = true, .owners = &.{} },
            .owner_roots = roots,
        } };
    }

    // Has dependencies → require and verify `mahina-packages.lock`.
    const lock_path = try std.fs.path.join(gpa, &.{ project_root, "mahina-packages.lock" });
    defer gpa.free(lock_path);
    const lock_bytes = switch (readOptionalFile(gpa, io, lock_path, opts.stats)) {
        .ok => |b| b,
        .not_found => {
            const msg = try std.fmt.allocPrint(gpa, "{s} not found (run `mahina install`)", .{lock_path});
            return .{ .err = msg };
        },
        .err => |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(gpa, "cannot read '{s}': {s}", .{ lock_path, @errorName(e) });
            return .{ .err = msg };
        },
    };
    defer gpa.free(lock_bytes);

    var lock_parsed = try lockfile.parseOwned(gpa, lock_bytes);
    defer lock_parsed.deinit();
    const lock = switch (lock_parsed.result) {
        .ok => |lf| lf,
        .failed => |e| {
            const msg = try std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}", .{ lock_path, e.line, e.column, e.message });
            return .{ .err = msg };
        },
    };

    // Collect reachable path dependency manifests transitively to verify the
    // lockfile's `inputs` hash.
    var path_manifests: std.ArrayList(struct {
        rel: []u8,
        owned: ?manifest.OwnedParsed,
    }) = .empty;
    defer {
        for (path_manifests.items) |*pm| {
            gpa.free(pm.rel);
            if (pm.owned) |*om| om.deinit();
        }
        path_manifests.deinit(gpa);
    }

    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_paths.deinit(gpa);

    var queue: std.ArrayList([]u8) = .empty;
    defer {
        for (queue.items) |q| gpa.free(q);
        queue.deinit(gpa);
    }

    for (proj_manifest.dependencies) |dep| {
        switch (dep.spec) {
            .path => |p| {
                if (!seen_paths.contains(p)) {
                    const dup = try gpa.dupe(u8, p);
                    var queued = false;
                    errdefer if (!queued) gpa.free(dup);
                    try queue.append(gpa, dup);
                    queued = true;
                    try seen_paths.put(gpa, dup, {});
                }
            },
            .registry => {},
        }
    }

    var q_idx: usize = 0;
    while (q_idx < queue.items.len) : (q_idx += 1) {
        const rel = queue.items[q_idx];
        const dep_dir = try std.fs.path.resolveAlloc(gpa, &.{ project_root, rel });
        defer gpa.free(dep_dir);
        const dep_toml = try std.fs.path.join(gpa, &.{ dep_dir, "mahina.toml" });
        defer gpa.free(dep_toml);

        var dep_owned: ?manifest.OwnedParsed = null;
        defer if (dep_owned) |*om| om.deinit();
        switch (readOptionalFile(gpa, io, dep_toml, opts.stats)) {
            .ok => |bytes| {
                defer gpa.free(bytes);
                var parsed = try manifest.parseOwned(gpa, bytes, .project);
                switch (parsed.result) {
                    .ok => dep_owned = parsed,
                    .failed => |e| {
                        defer parsed.deinit();
                        const msg = try std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}", .{ dep_toml, e.line, e.column, e.message });
                        return .{ .err = msg };
                    },
                }
            },
            .not_found => {},
            .err => |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                const msg = try std.fmt.allocPrint(gpa, "cannot read '{s}': {s}", .{ dep_toml, @errorName(e) });
                return .{ .err = msg };
            },
        }

        if (dep_owned) |om| {
            for (om.result.ok.dependencies) |sub_dep| {
                switch (sub_dep.spec) {
                    .path => |sub_p| {
                        const rebased = manifest.rebaseRelativePath(gpa, rel, sub_p) catch |e| {
                            if (e == error.OutOfMemory) return error.OutOfMemory;
                            const msg = try std.fmt.allocPrint(gpa, "{s}: invalid path dependency '{s}': {s}", .{ dep_toml, sub_p, @errorName(e) });
                            return .{ .err = msg };
                        };
                        if (std.mem.eql(u8, rebased, rel)) {
                            gpa.free(rebased);
                            const msg = try std.fmt.allocPrint(gpa, "{s}: path dependency '{s}' points to itself", .{ dep_toml, sub_p });
                            return .{ .err = msg };
                        }
                        if (!seen_paths.contains(rebased)) {
                            var queued = false;
                            errdefer if (!queued) gpa.free(rebased);
                            try queue.append(gpa, rebased);
                            queued = true;
                            try seen_paths.put(gpa, rebased, {});
                        } else {
                            gpa.free(rebased);
                        }
                    },
                    .registry => {},
                }
            }
        }

        const rel_copy = try gpa.dupe(u8, rel);
        errdefer gpa.free(rel_copy);
        try path_manifests.append(gpa, .{
            .rel = rel_copy,
            .owned = dep_owned,
        });
        dep_owned = null;
    }

    const path_inputs = try gpa.alloc(lockfile.PathManifestInputs, path_manifests.items.len);
    defer gpa.free(path_inputs);
    for (path_manifests.items, 0..) |pm, i| {
        path_inputs[i] = .{
            .path = pm.rel,
            .inputs = if (pm.owned) |om| .{
                .dependencies = om.result.ok.dependencies,
                .registries = om.result.ok.registries,
            } else .{},
        };
    }

    const expected_inputs = lockfile.computeInputsHash(gpa, .{
        .dependencies = proj_manifest.dependencies,
        .registries = proj_manifest.registries,
    }, path_inputs) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const msg = try std.fmt.allocPrint(gpa, "failed to compute lockfile inputs hash: {s}", .{@errorName(e)});
        return .{ .err = msg };
    };

    if (!std.mem.eql(u8, &expected_inputs, &lock.inputs)) {
        const msg = try std.fmt.allocPrint(gpa, "{s} is out of date (run `mahina install`)", .{lock_path});
        return .{ .err = msg };
    }

    // Build `PackageMap` and `owner_roots`.
    var arena = std.heap.ArenaAllocator.init(gpa);
    var arena_owned = true;
    defer if (arena_owned) arena.deinit();
    const a = arena.allocator();

    const pkgs = lock.entries;
    var lock_index = try LockIndex.build(gpa, pkgs);
    defer lock_index.deinit(gpa);

    const owners = try a.alloc(pkg_map.Owner, 1 + pkgs.len);
    const roots = try a.alloc(?[]const u8, 1 + pkgs.len);
    roots[0] = try a.dupe(u8, project_root);

    // Build project's direct dep edges (owner 0).
    const proj_deps = try a.alloc(pkg_map.DepEdge, proj_manifest.dependencies.len);
    for (proj_manifest.dependencies, 0..) |dep, i| {
        const target_owner = lock_index.findSpec(dep.spec) orelse {
            const msg = try std.fmt.allocPrint(gpa, "{s} is out of date: missing dependency '{s}' (run `mahina install`)", .{ lock_path, dep.key });
            return .{ .err = msg };
        };
        proj_deps[i] = .{
            .key = try a.dupe(u8, dep.key),
            .owner = target_owner,
        };
    }
    pkg_map.sortDepEdges(proj_deps);
    owners[0] = .{
        .kind = .project,
        .key_prefix = "",
        .shown_prefix = "",
        .deps = proj_deps,
    };

    // Build package owners 1..pkgs.len.
    for (pkgs, 0..) |entry, idx| {
        const owner_idx = idx + 1;
        switch (entry) {
            .registry => |r| {
                const key_prefix = try std.fmt.allocPrint(a, "{s}/{s}", .{ r.id.namespace, r.id.name });
                const ver_str = try r.version.formatAlloc(a);
                const shown_prefix = try std.fmt.allocPrint(a, "{s}/{s}@{s}", .{ r.id.namespace, r.id.name, ver_str });
                const deps = try buildLockDeps(a, &lock_index, r.deps) orelse {
                    const msg = try std.fmt.allocPrint(gpa, "{s} has a dangling dependency (run `mahina install`)", .{lock_path});
                    return .{ .err = msg };
                };
                owners[owner_idx] = .{
                    .kind = .registry,
                    .key_prefix = key_prefix,
                    .shown_prefix = shown_prefix,
                    .deps = deps,
                };
                if (opts.cache_root) |cache_root| {
                    const pkg_dir = try pkg_resolve.packageCacheDir(
                        a,
                        cache_root,
                        r.registry,
                        r.id.namespace,
                        r.id.name,
                        ver_str,
                        &r.sha256,
                    );
                    const dir_ok = if (Io.Dir.cwd().statFile(io, pkg_dir, .{})) |st|
                        st.kind == .directory
                    else |_|
                        false;
                    if (!dir_ok) {
                        const msg = try std.fmt.allocPrint(
                            gpa,
                            "package '{s}/{s}@{s}' is not installed in the cache (run `mahina install`)",
                            .{ r.id.namespace, r.id.name, ver_str },
                        );
                        return .{ .err = msg };
                    }
                    try cache.touchStampBestEffort(gpa, io, pkg_dir);
                    roots[owner_idx] = pkg_dir;
                } else {
                    roots[owner_idx] = null;
                }
            },
            .path => |p| {
                const dup_path = try a.dupe(u8, p.path);
                const deps = try buildLockDeps(a, &lock_index, p.deps) orelse {
                    const msg = try std.fmt.allocPrint(gpa, "{s} has a dangling dependency (run `mahina install`)", .{lock_path});
                    return .{ .err = msg };
                };
                owners[owner_idx] = .{
                    .kind = .path,
                    .key_prefix = dup_path,
                    .shown_prefix = dup_path,
                    .deps = deps,
                };
                roots[owner_idx] = try std.fs.path.resolveAlloc(a, &.{ project_root, p.path });
            },
        }
    }

    const map: pkg_map.PackageMap = .{
        .has_project_root = true,
        .deps_sorted = true,
        .owners = owners,
    };
    pkg_map.validate(gpa, map) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const msg = try std.fmt.allocPrint(gpa, "invalid package graph from '{s}': {s}", .{ lock_path, @errorName(e) });
        return .{ .err = msg };
    };

    arena_owned = false;
    return .{ .loaded = .{
        .gpa = gpa,
        .io = io,
        .arena = arena,
        .map = map,
        .owner_roots = roots,
    } };
}

/// O(1) lookup index over `lock.entries` so building a 1,000-package graph
/// is O(P + E) instead of O(P * E) (§12).
pub const LockIndex = struct {
    const RegKey = struct { ns: []const u8, name: []const u8 };
    const RegCtx = struct {
        pub fn hash(_: RegCtx, k: RegKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.ns);
            h.update(&.{0});
            h.update(k.name);
            return h.final();
        }
        pub fn eql(_: RegCtx, a: RegKey, b: RegKey) bool {
            return std.mem.eql(u8, a.ns, b.ns) and std.mem.eql(u8, a.name, b.name);
        }
    };

    reg: std.HashMapUnmanaged(RegKey, pkg_map.OwnerId, RegCtx, std.hash_map.default_max_load_percentage) = .empty,
    path: std.StringHashMapUnmanaged(pkg_map.OwnerId) = .empty,
    lookups: usize = 0,

    pub fn build(gpa: std.mem.Allocator, pkgs: []const lockfile.Entry) std.mem.Allocator.Error!LockIndex {
        var idx: LockIndex = .{};
        errdefer idx.deinit(gpa);
        try idx.reg.ensureTotalCapacity(gpa, @intCast(pkgs.len));
        try idx.path.ensureTotalCapacity(gpa, @intCast(pkgs.len));
        for (pkgs, 0..) |entry, i| {
            const owner_id: pkg_map.OwnerId = @intCast(i + 1);
            switch (entry) {
                .registry => |r| try idx.reg.put(gpa, .{ .ns = r.id.namespace, .name = r.id.name }, owner_id),
                .path => |p| try idx.path.put(gpa, p.path, owner_id),
            }
        }
        return idx;
    }

    pub fn deinit(self: *LockIndex, gpa: std.mem.Allocator) void {
        self.reg.deinit(gpa);
        self.path.deinit(gpa);
    }

    pub fn findSpec(self: *LockIndex, src: manifest.DepSpec) ?pkg_map.OwnerId {
        self.lookups += 1;
        return switch (src) {
            .registry => |r| self.reg.get(.{ .ns = r.id.namespace, .name = r.id.name }),
            .path => |p| self.path.get(p),
        };
    }

    pub fn findTarget(self: *LockIndex, target: lockfile.DepTarget) ?pkg_map.OwnerId {
        self.lookups += 1;
        return switch (target) {
            .registry => |id| self.reg.get(.{ .ns = id.namespace, .name = id.name }),
            .path => |p| self.path.get(p),
        };
    }
};

fn buildLockDeps(a: std.mem.Allocator, index: *LockIndex, deps: []const lockfile.Dep) std.mem.Allocator.Error!?[]const pkg_map.DepEdge {
    const out = try a.alloc(pkg_map.DepEdge, deps.len);
    for (deps, 0..) |d, i| {
        const owner = index.findTarget(d.target) orelse return null;
        out[i] = .{
            .key = try a.dupe(u8, d.key),
            .owner = owner,
        };
    }
    pkg_map.sortDepEdges(out);
    return out;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "project: no mahina.toml performs only walk-up opens (§12)" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a/b/c");
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const leaf_abs = try std.fs.path.join(gpa, &.{ root_abs, "a", "b", "c" });
    defer gpa.free(leaf_abs);

    var stats: LoadStats = .{};
    var res = try loadForDir(gpa, io, leaf_abs, .{
        .stop_dir = root_abs,
        .stats = &stats,
    });
    defer res.deinit(gpa);

    try std.testing.expect(res == .none);
    // Exactly 4 dirs probed: .../a/b/c, .../a/b, .../a, and tmp root.
    try std.testing.expectEqual(@as(usize, 4), stats.file_opens);
}

test "project: without dependencies needs no lockfile and sets project root" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "mahina.toml", .data = "version = 1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "helper.mah", .data = "return 'from-root'\n" });
    try tmp.dir.createDirPath(io, "sub");

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const sub_abs = try std.fs.path.join(gpa, &.{ root_abs, "sub" });
    defer gpa.free(sub_abs);

    var stats: LoadStats = .{};
    var res = try loadForDir(gpa, io, sub_abs, .{ .stop_dir = root_abs, .stats = &stats });
    defer res.deinit(gpa);

    // 2 opens: sub/mahina.toml (miss) + mahina.toml (hit). Zero lockfile opens!
    try std.testing.expectEqual(@as(usize, 2), stats.file_opens);
    switch (res) {
        .loaded => |*proj| {
            try std.testing.expect(proj.map.has_project_root);
            try std.testing.expectEqual(@as(usize, 0), proj.map.owners.len);
            const r = proj.reader();
            const got = switch (r.read(r.ctx, 0, "helper.mah", "helper.mah")) {
                .found => |bytes| bytes,
                else => return error.TestUnexpectedResult,
            };
            try std.testing.expectEqualStrings("return 'from-root'\n", got);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "project: missing and stale lockfile fail with run mahina install" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.createDirPath(io, "util");
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/mahina.toml",
        .data = "version = 1\n[dependencies]\nutil = \"path:../util\"\n",
    });
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const proj_abs = try std.fs.path.join(gpa, &.{ root_abs, "proj" });
    defer gpa.free(proj_abs);

    // 1. Missing lockfile.
    {
        var res = try loadForDir(gpa, io, proj_abs, .{ .stop_dir = root_abs });
        defer res.deinit(gpa);
        switch (res) {
            .err => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "run `mahina install`") != null),
            else => return error.TestUnexpectedResult,
        }
    }

    // 2. Stale lockfile (wrong inputs hash).
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/mahina-packages.lock",
        .data =
        \\version = 1
        \\inputs = "0000000000000000000000000000000000000000000000000000000000000000"
        \\
        \\[[package]]
        \\path = "../util"
        \\
        ,
    });
    {
        var res = try loadForDir(gpa, io, proj_abs, .{ .stop_dir = root_abs });
        defer res.deinit(gpa);
        switch (res) {
            .err => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "run `mahina install`") != null),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "project: transitive path dependencies load end-to-end into VM and detect nested staleness" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const interp = @import("../interp.zig");
    const util_test = @import("../interp_testutil.zig");

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.createDirPath(io, "dep_a");
    try tmp.dir.createDirPath(io, "dep_b");

    const proj_toml = "version = 1\n[dependencies]\na = \"path:../dep_a\"\nb-alias = \"path:../dep_b\"\n";
    const a_toml = "version = 1\n[dependencies]\nb = \"path:../dep_b\"\n";

    try tmp.dir.writeFile(io, .{ .sub_path = "proj/mahina.toml", .data = proj_toml });
    try tmp.dir.writeFile(io, .{ .sub_path = "dep_a/mahina.toml", .data = a_toml });
    try tmp.dir.writeFile(io, .{ .sub_path = "dep_a/init.mah", .data = "local b, db = require('b'); return { b = b, db = db }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dep_b/init.mah", .data = "b_loads = (b_loads or 0) + 1; return { n = b_loads }\n" });

    var pm_proj = try manifest.parseOwned(gpa, proj_toml, .project);
    defer pm_proj.deinit();
    var pm_a = try manifest.parseOwned(gpa, a_toml, .project);
    defer pm_a.deinit();

    const inputs_hash = try lockfile.computeInputsHash(gpa, .{
        .dependencies = pm_proj.result.ok.dependencies,
        .registries = pm_proj.result.ok.registries,
    }, &.{
        .{ .path = "../dep_a", .inputs = .{ .dependencies = pm_a.result.ok.dependencies } },
        .{ .path = "../dep_b", .inputs = .{} },
    });

    const lf_bytes = try lockfile.write(gpa, .{
        .inputs = inputs_hash,
        .entries = &.{
            .{ .path = .{ .path = "../dep_a", .deps = &.{.{ .key = "b", .target = .{ .path = "../dep_b" } }} } },
            .{ .path = .{ .path = "../dep_b", .deps = &.{} } },
        },
    });
    defer gpa.free(lf_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/mahina-packages.lock", .data = lf_bytes });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const proj_abs = try std.fs.path.join(gpa, &.{ root_abs, "proj" });
    defer gpa.free(proj_abs);

    var res = try loadForDir(gpa, io, proj_abs, .{ .stop_dir = root_abs });
    defer res.deinit(gpa);
    const proj = switch (res) {
        .loaded => |*p| p,
        .err => |msg| {
            std.debug.print("unexpected err: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
        .none => return error.TestUnexpectedResult,
    };

    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();
    var sink_buf: [512]u8 = undefined;
    var sink = mio.Writer.fixed(&sink_buf);
    vm.out = &sink;
    try vm.setPackageMap(proj.map, proj.reader());

    try util_test.compileRun(gpa, &vm,
        \\local a, da = require("a")
        \\local b, db = require("b-alias")
        \\print(a.b == b, b.n, da, a.db, db)
    );
    try std.testing.expectEqualStrings("true\t1\t../dep_a/init.mah\t../dep_b/init.mah\tnil\n", sink.buffered());

    // Editing a nested path dependency's `mahina.toml` makes the lockfile stale.
    try tmp.dir.writeFile(io, .{ .sub_path = "dep_b/mahina.toml", .data = "version = 1\n[registries]\nacme = \"https://git.acme.dev\"\n" });
    var res2 = try loadForDir(gpa, io, proj_abs, .{ .stop_dir = root_abs });
    defer res2.deinit(gpa);
    switch (res2) {
        .err => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "run `mahina install`") != null),
        else => return error.TestUnexpectedResult,
    }
}

test "project: unreadable ancestor and directory named mahina.toml are skipped during walk-up (B4)" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // 1. Directory named `mahina.toml` in an ancestor -> skipped, returns `.none`.
    try tmp.dir.createDirPath(io, "dir_case/mahina.toml");
    try tmp.dir.createDirPath(io, "dir_case/sub");
    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);
    const dir_sub = try std.fs.path.join(gpa, &.{ root_abs, "dir_case", "sub" });
    defer gpa.free(dir_sub);
    {
        var r = try loadForDir(gpa, io, dir_sub, .{ .stop_dir = root_abs });
        defer r.deinit(gpa);
        try std.testing.expect(r == .none);
    }

    // 2. Unreadable `mahina.toml` (0000) in an ancestor directory -> skipped,
    //    so a project-less script in `sub` still returns `.none`.
    //    (Skip permission check when running as root, which bypasses 0000.)
    if (builtin.os.tag == .linux and std.os.linux.geteuid() != 0) {
        try tmp.dir.createDirPath(io, "perm_case/sub");
        try tmp.dir.writeFile(io, .{ .sub_path = "perm_case/mahina.toml", .data = "version = 1\n" });
        const f = try tmp.dir.openFile(io, "perm_case/mahina.toml", .{ .mode = .read_only });
        defer {
            f.setPermissions(io, Io.File.Permissions.fromMode(0o644)) catch {};
            f.close(io);
        }
        try f.setPermissions(io, Io.File.Permissions.fromMode(0o000));

        const perm_sub = try std.fs.path.join(gpa, &.{ root_abs, "perm_case", "sub" });
        defer gpa.free(perm_sub);
        {
            var r = try loadForDir(gpa, io, perm_sub, .{ .stop_dir = root_abs });
            defer r.deinit(gpa);
            try std.testing.expect(r == .none);
        }

        // In contrast, an unreadable `mahina.toml` directly inside `start_dir`
        // itself is still reported as an error.
        const perm_dir = try std.fs.path.join(gpa, &.{ root_abs, "perm_case" });
        defer gpa.free(perm_dir);
        {
            var r = try loadForDir(gpa, io, perm_dir, .{ .stop_dir = root_abs });
            defer r.deinit(gpa);
            switch (r) {
                .err => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "cannot read") != null),
                else => return error.TestUnexpectedResult,
            }
        }
    }
}

test "project: L5 no leak of dep_owned on .err returns for invalid or self-pointing transitive path dep" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root_toml =
        \\version = 1
        \\[dependencies]
        \\dep = "path:packages/dep"
        \\
    ;
    const lock_toml =
        \\version = 1
        \\inputs = "0000000000000000000000000000000000000000000000000000000000000000"
        \\[[package]]
        \\path = "packages/dep"
        \\
    ;
    try tmp.dir.createDirPath(io, "packages/dep");
    try tmp.dir.writeFile(io, .{ .sub_path = "mahina.toml", .data = root_toml });
    try tmp.dir.writeFile(io, .{ .sub_path = "mahina-packages.lock", .data = lock_toml });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);

    // Case 1: transitive path dep pointing back to the project root (`../..` from `packages/dep`) -> `.err`, zero leaks.
    try tmp.dir.writeFile(io, .{
        .sub_path = "packages/dep/mahina.toml",
        .data = "version = 1\n[dependencies]\nroot = \"path:../..\"\n",
    });
    {
        var r = try loadForDir(gpa, io, root_abs, .{ .stop_dir = root_abs });
        defer r.deinit(gpa);
        switch (r) {
            .err => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "invalid path dependency") != null),
            else => return error.TestUnexpectedResult,
        }
    }

    // Case 2: transitive path dep pointing to itself (`../dep` from `packages/dep`) -> `.err`, zero leaks.
    try tmp.dir.writeFile(io, .{
        .sub_path = "packages/dep/mahina.toml",
        .data = "version = 1\n[dependencies]\nme = \"path:../dep\"\n",
    });
    {
        var r = try loadForDir(gpa, io, root_abs, .{ .stop_dir = root_abs });
        defer r.deinit(gpa);
        switch (r) {
            .err => |msg| try std.testing.expect(std.mem.indexOf(u8, msg, "PointsToSelf") != null),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "project: checkAllAllocationFailures across loadForDir valid and error paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "cache/packages/gothab.io/serialexp/csv/1.0.0");
    try tmp.dir.createDirPath(io, "deps/util");
    try tmp.dir.writeFile(io, .{
        .sub_path = "cache/packages/gothab.io/serialexp/csv/1.0.0/init.mah",
        .data = "return 1\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "deps/util/mahina.toml",
        .data = "version = 1\n[dependencies]\ncsv = \"serialexp/csv@1.0\"\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "deps/util/init.mah",
        .data = "return 2\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "mahina.toml",
        .data =
            \\version = 1
            \\[dependencies]
            \\csv = "serialexp/csv@1.0"
            \\util = "path:deps/util"
            \\
        ,
    });

    const root_deps = [_]manifest.Dependency{
        .{ .key = "csv", .spec = .{ .registry = .{ .id = .{ .namespace = "serialexp", .name = "csv" }, .version = .{ .major = 1, .minor = 0, .patch = 0 } } } },
        .{ .key = "util", .spec = .{ .path = "deps/util" } },
    };
    const sub_deps = [_]manifest.Dependency{
        .{ .key = "csv", .spec = .{ .registry = .{ .id = .{ .namespace = "serialexp", .name = "csv" }, .version = .{ .major = 1, .minor = 0, .patch = 0 } } } },
    };
    const h = try lockfile.computeInputsHash(gpa, .{ .dependencies = &root_deps }, &.{
        .{ .path = "deps/util", .inputs = .{ .dependencies = &sub_deps } },
    });
    const lf_bytes = try lockfile.write(gpa, .{
        .inputs = h,
        .entries = &.{
            .{ .registry = .{
                .id = .{ .namespace = "serialexp", .name = "csv" },
                .version = .{ .major = 1, .minor = 0, .patch = 0 },
                .registry = manifest.default_registry_origin,
                .sha256 = @splat('a'),
                .mahina = .{ .major = 0, .minor = 2, .patch = 0 },
            } },
            .{ .path = .{
                .path = "deps/util",
                .deps = &.{.{ .key = "csv", .target = .{ .registry = .{ .namespace = "serialexp", .name = "csv" } } }},
            } },
        },
    });
    defer gpa.free(lf_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "mahina-packages.lock", .data = lf_bytes });

    const root_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root_abs);

    const runValid = struct {
        fn run(a: std.mem.Allocator, io_arg: std.Io, root: []const u8) !void {
            var r = try loadForDir(a, io_arg, root, .{ .stop_dir = root });
            defer r.deinit(a);
            try std.testing.expect(r == .loaded);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(gpa, runValid, .{ io, root_abs });

    try tmp.dir.writeFile(io, .{ .sub_path = "mahina-packages.lock", .data = "version = 99\n" });
    const runErr = struct {
        fn run(a: std.mem.Allocator, io_arg: std.Io, root: []const u8) !void {
            var r = try loadForDir(a, io_arg, root, .{ .stop_dir = root });
            defer r.deinit(a);
            try std.testing.expect(r == .err);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(gpa, runErr, .{ io, root_abs });
}
