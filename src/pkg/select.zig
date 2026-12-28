//! Minimal Version Selection (doc 92 §6).
//!
//! Pure function over package indexes: zero network, zero filesystem access,
//! wasm32-freestanding clean (Rule Z-2).
//!
//! Algorithm (doc 92 §6):
//! 1. **Walk.** Starting from the project's requests (and reachable path
//!    dependencies), turn each registry request into a single version:
//!    - If the requested version is a pre-release, only an exact match satisfies
//!      it.
//!    - Otherwise, the lowest non-prerelease version on the same compatibility
//!      line (`>= X.Y.Z, < (X+1).0.0` for `major >= 1`; `>= 0.Y.Z, < 0.(Y+1).0`
//!      for `major == 0`) that is `>= requested`.
//!    - Yanked (withdrawn) versions are skipped unless already present in
//!      `Options.locked` (the existing lockfile).
//!    Follow each reached version's dependencies (registry packages resolve
//!    their dependencies from their own registry origin, except `std/*` which
//!    always comes from `https://gothab.io`). Each `(origin, id, version)` is
//!    visited at most once, so cycles terminate.
//! 2. **Choose.** Per `(origin, id, line)`, pick the highest SemVer version
//!    visited in Step 1.
//! 3. **Prune.** Starting from the project, keep only what is reachable when
//!    following the chosen versions (a request made only by a version that lost
//!    in Step 2 no longer counts).
//! 4. **Check.** If any `namespace/name` survives on two different registries
//!    or two different compatibility lines, return a structured error with the
//!    full requirement chain behind each branch.
//!
//! Complexity (§12):
//! Let P = distinct reached `(origin, id)` packages, V_tot = total index
//! entries across those P packages, V_max = max versions in one package,
//! N = distinct visited `(origin, id, version)` nodes, E = edges walked,
//! L = surviving chosen nodes.
//! - Each reached package's index is fetched at most once (`index_fetches <= P`).
//! - Index ingestion is O(V_p) when already SemVer-sorted (gothab's wire order)
//!   or O(V_p log V_p) when unsorted, building a compact `eligible_releases`
//!   index so every request lookup is pure O(log V_p) binary search (even when
//!   nearly all versions are yanked or pre-releases). Unvisited versions' `deps`
//!   slices are never touched.
//! - Walk + Choose + Prune + Check run in O(V_tot + N log N + E log V_max +
//!   E log D_max) time and O(V_tot + N + E) memory.
//! - Both successful selections and error reports/chains are 100% independent
//!   of input slice order (project deps, path deps, package deps, index order).

const std = @import("std");
const manifest = @import("manifest.zig");
const lockfile = @import("lockfile.zig");
const ver = @import("version.zig");

pub const Version = ver.Version;
pub const PackageId = manifest.PackageId;
pub const Sha256Hex = lockfile.Sha256Hex;

/// One dependency declared inside a registry index entry (`"time": "std/time@1.0"`).
pub const IndexDep = struct {
    key: []const u8,
    id: PackageId,
    version: Version,
};

/// One version row in a package's registry index (`mahina-registry.md`).
pub const IndexVersion = struct {
    version: Version,
    sha256: Sha256Hex,
    size: u64 = 0,
    mahina: Version,
    deps: []const IndexDep = &.{},
    yanked: bool = false,
};

/// All versions of one `(origin, namespace/name)` package from its registry index.
/// Versions need not be sorted; `select` produces the same result in any order.
pub const PackageIndex = struct {
    versions: []const IndexVersion,
};

/// Outcome of fetching one `(origin, id)` index from an `IndexProvider`.
pub const FetchResult = union(enum) {
    ok: PackageIndex,
    not_found,
    err: []const u8,
};

/// Pure index lookup callback (no network or disk inside `select`).
/// `select` guarantees each `(origin, id)` is fetched at most once.
pub const IndexProvider = struct {
    ctx: ?*anyopaque = null,
    fetch: *const fn (
        ctx: ?*anyopaque,
        a: std.mem.Allocator,
        origin: []const u8,
        id: PackageId,
    ) std.mem.Allocator.Error!FetchResult,
};

/// Project root inputs for version selection.
pub const ProjectInput = struct {
    dependencies: []const manifest.Dependency = &.{},
    registries: []const manifest.Registry = &.{},
    /// Optional `[package].mahina` from the project's own manifest (checked
    /// post-selection by `checkMahinaVersion`, never filtering selection).
    mahina: ?Version = null,
};

/// One local `path:` dependency's manifest inputs.
/// `path` is normalized relative to the project root (e.g. `"../util"`).
pub const PathDepInput = struct {
    path: []const u8,
    dependencies: []const manifest.Dependency = &.{},
    registries: []const manifest.Registry = &.{},
    /// Optional `[package].mahina` from the path dependency's manifest (checked
    /// post-selection by `checkMahinaVersion` when reachable).
    mahina: ?Version = null,
};

/// A version already present in an existing lockfile; allows a yanked version
/// to remain valid (§6).
pub const LockedVersion = struct {
    registry: []const u8,
    id: PackageId,
    version: Version,
};

/// Countable complexity counters for tests (§12, Rule #22 — no wall clocks).
pub const Stats = struct {
    /// Distinct `(origin, id)` index fetches performed.
    index_fetches: usize = 0,
    /// Distinct `(origin, id, version)` nodes walked in Step 1.
    versions_visited: usize = 0,
    /// Distinct path dependencies walked in Step 1.
    path_deps_visited: usize = 0,
    /// Total dependency edges traversed in Step 1.
    edges_walked: usize = 0,
    /// Total binary search comparison iterations across all version lookups.
    binary_search_steps: usize = 0,
    /// Number of surviving chosen registry packages after Step 3.
    chosen_packages: usize = 0,
    /// Number of surviving path dependencies after Step 3.
    chosen_path_packages: usize = 0,
};

/// Optional parameters to `select` / `selectOwned`.
pub const Options = struct {
    /// Local path dependencies known to the caller, keyed by project-relative
    /// path (normalized or unnormalized; normalized on ingestion).
    path_deps: []const PathDepInput = &.{},
    /// Versions currently in `mahina-packages.lock` (yanked versions stay valid).
    locked: []const LockedVersion = &.{},
    /// Optional complexity counters populated during the run.
    stats: ?*Stats = null,
};

/// Extract `LockedVersion` entries from a parsed `lockfile.Lockfile`.
pub fn lockedFromLockfile(a: std.mem.Allocator, lf: lockfile.Lockfile) std.mem.Allocator.Error![]LockedVersion {
    var out: std.ArrayList(LockedVersion) = .empty;
    errdefer out.deinit(a);
    for (lf.entries) |e| {
        switch (e) {
            .registry => |r| try out.append(a, .{
                .registry = r.registry,
                .id = r.id,
                .version = r.version,
            }),
            .path => {},
        }
    }
    return out.toOwnedSlice(a);
}

/// One chosen registry package in the resolved graph (canonically sorted by `id`).
pub const SelectedPackage = struct {
    id: PackageId,
    version: Version,
    registry: []const u8,
    sha256: Sha256Hex,
    size: u64,
    mahina: Version,
    /// Direct dependencies sorted by `key`.
    deps: []const lockfile.Dep,
};

/// One reachable local path dependency in the resolved graph (sorted by `path`).
pub const SelectedPathPackage = struct {
    /// Normalized project-relative folder path.
    path: []const u8,
    /// Optional `[package].mahina` from the path dependency's manifest.
    mahina: ?Version = null,
    /// Direct dependencies sorted by `key`.
    deps: []const lockfile.Dep,
};

/// Output of a successful version selection.
pub const SelectedGraph = struct {
    /// Chosen registry packages sorted by `(namespace, name)`.
    packages: []const SelectedPackage,
    /// Reachable path dependencies sorted by `path`.
    path_packages: []const SelectedPathPackage,
    /// Optional `[package].mahina` from the project's own manifest.
    project_mahina: ?Version = null,

    /// Convert into canonical `lockfile.Entry` slice ready for `lockfile.write`.
    pub fn toLockfileEntries(self: SelectedGraph, a: std.mem.Allocator) std.mem.Allocator.Error![]lockfile.Entry {
        const out = try a.alloc(lockfile.Entry, self.packages.len + self.path_packages.len);
        var i: usize = 0;
        for (self.packages) |p| {
            out[i] = .{ .registry = .{
                .id = p.id,
                .version = p.version,
                .registry = p.registry,
                .sha256 = p.sha256,
                .mahina = p.mahina,
                .deps = p.deps,
            } };
            i += 1;
        }
        for (self.path_packages) |p| {
            out[i] = .{ .path = .{
                .path = p.path,
                .deps = p.deps,
            } };
            i += 1;
        }
        return out;
    }
};

/// One manifest in a chosen graph (the project itself, a chosen registry
/// package, or a reachable path dependency) whose `[package].mahina` exceeds
/// the running mahina version (§3: checked AFTER selection so the choice never
/// depends on which mahina made it).
pub const MahinaMismatch = struct {
    source: Source,
    required_mahina: Version,

    pub const Source = union(enum) {
        project,
        path: []const u8,
        registry: struct {
            id: PackageId,
            version: Version,
        },
    };
};

/// Post-selection check (§3): checks the project's own `[package].mahina` (if
/// set), every chosen registry package (in canonical `id` order), and every
/// reachable path dependency with `[package].mahina` (in canonical `path`
/// order). Returns the first mismatch, or null if all are compatible.
pub fn checkMahinaVersion(graph: SelectedGraph, current_mahina: Version) ?MahinaMismatch {
    if (graph.project_mahina) |req| {
        if (Version.order(current_mahina, req) == .lt) {
            return .{ .source = .project, .required_mahina = req };
        }
    }
    for (graph.packages) |p| {
        if (Version.order(current_mahina, p.mahina) == .lt) {
            return .{
                .source = .{ .registry = .{ .id = p.id, .version = p.version } },
                .required_mahina = p.mahina,
            };
        }
    }
    for (graph.path_packages) |p| {
        if (p.mahina) |req| {
            if (Version.order(current_mahina, req) == .lt) {
                return .{
                    .source = .{ .path = p.path },
                    .required_mahina = req,
                };
            }
        }
    }
    return null;
}

/// One node along a requirement chain in an error message.
pub const ChainStep = union(enum) {
    project,
    path: []const u8,
    registry: struct {
        origin: []const u8,
        id: PackageId,
        version: Version,
    },
};

/// One side of a line or registry conflict.
pub const ConflictBranch = struct {
    origin: []const u8,
    version: Version,
    line: Version.Line,
    chain: []const ChainStep,
};

/// Why a version request had no eligible match in an existing package index.
pub const NoMatchReason = enum {
    /// Index contains versions, none matching the request (wrong line or below min).
    none_on_line,
    /// A matching version exists but is yanked (withdrawn) and not in the lockfile.
    only_yanked,
    /// Only pre-release versions exist >= requested on this line (request was a release).
    only_prerelease,
    /// Package index has zero versions.
    empty_index,
};

/// Structured selection error, always carrying the requirement chain and a
/// human-readable `message`.
pub const SelectionError = struct {
    kind: Kind,
    message: []const u8,

    pub const Kind = union(enum) {
        package_not_found: struct {
            origin: []const u8,
            id: PackageId,
            requested: Version,
            chain: []const ChainStep,
        },
        no_matching_version: struct {
            origin: []const u8,
            id: PackageId,
            requested: Version,
            reason: NoMatchReason,
            chain: []const ChainStep,
        },
        conflicting_lines: struct {
            id: PackageId,
            first: ConflictBranch,
            second: ConflictBranch,
        },
        conflicting_registries: struct {
            id: PackageId,
            first: ConflictBranch,
            second: ConflictBranch,
        },
        missing_path_dep: struct {
            path: []const u8,
            chain: []const ChainStep,
        },
        invalid_path_dep: struct {
            path: []const u8,
            chain: []const ChainStep,
        },
        invalid_index: struct {
            origin: []const u8,
            id: PackageId,
            detail: []const u8,
            chain: []const ChainStep,
        },
        provider_error: struct {
            origin: []const u8,
            id: PackageId,
            detail: []const u8,
            chain: []const ChainStep,
        },
    };
};

pub const Result = union(enum) {
    ok: SelectedGraph,
    err: SelectionError,
};

/// Self-owning selection result backed by an arena.
pub const OwnedResult = struct {
    arena: std.heap.ArenaAllocator,
    result: Result,

    pub fn deinit(self: *OwnedResult) void {
        self.arena.deinit();
    }
};

/// Run Minimal Version Selection, returning an arena-backed `OwnedResult`.
/// All returned slices and strings remain valid until `deinit()`.
pub fn selectOwned(
    gpa: std.mem.Allocator,
    project: ProjectInput,
    provider: IndexProvider,
    opts: Options,
) std.mem.Allocator.Error!OwnedResult {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const res = try select(arena.allocator(), gpa, project, provider, opts);
    return .{ .arena = arena, .result = res };
}

/// Run Minimal Version Selection.
/// - `out_arena`: allocator for returned graph / error structures (and fetched indexes).
/// - `scratch`: allocator for temporary maps/queues freed before return.
pub fn select(
    out_arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    project: ProjectInput,
    provider: IndexProvider,
    opts: Options,
) std.mem.Allocator.Error!Result {
    var s = Selector.init(out_arena, scratch, project, provider, opts);
    defer s.deinit();
    return s.run();
}

// ---- Internal implementation -------------------------------------------------

const OriginPkgKey = struct {
    origin: []const u8,
    namespace: []const u8,
    name: []const u8,
};

const OriginPkgCtx = struct {
    pub fn hash(_: @This(), k: OriginPkgKey) u64 {
        var h = std.hash.Wyhash.init(0x51e1_c701);
        h.update(k.origin);
        h.update("\x00");
        h.update(k.namespace);
        h.update("\x00");
        h.update(k.name);
        return h.final();
    }
    pub fn eql(_: @This(), a: OriginPkgKey, b: OriginPkgKey) bool {
        return std.mem.eql(u8, a.origin, b.origin) and
            std.mem.eql(u8, a.namespace, b.namespace) and
            std.mem.eql(u8, a.name, b.name);
    }
};

const LockedKey = struct {
    origin: []const u8,
    namespace: []const u8,
    name: []const u8,
    version: Version,
};

const LockedCtx = struct {
    pub fn hash(_: @This(), k: LockedKey) u64 {
        var h = std.hash.Wyhash.init(0x10c8_ed01);
        h.update(k.origin);
        h.update("\x00");
        h.update(k.namespace);
        h.update("\x00");
        h.update(k.name);
        h.update("\x00");
        h.update(std.mem.asBytes(&k.version.major));
        h.update(std.mem.asBytes(&k.version.minor));
        h.update(std.mem.asBytes(&k.version.patch));
        h.update(k.version.pre);
        return h.final();
    }
    pub fn eql(_: @This(), a: LockedKey, b: LockedKey) bool {
        return std.mem.eql(u8, a.origin, b.origin) and
            std.mem.eql(u8, a.namespace, b.namespace) and
            std.mem.eql(u8, a.name, b.name) and
            Version.eql(a.version, b.version);
    }
};

const PkgVerKey = struct {
    pkg_idx: u32,
    ver_idx: u32,
};

const PkgVerCtx = struct {
    pub fn hash(_: @This(), k: PkgVerKey) u64 {
        const packed_v: u64 = (@as(u64, k.pkg_idx) << 32) | k.ver_idx;
        return std.hash.Wyhash.hash(0x9a1c_0001, std.mem.asBytes(&packed_v));
    }
    pub fn eql(_: @This(), a: PkgVerKey, b: PkgVerKey) bool {
        return a.pkg_idx == b.pkg_idx and a.ver_idx == b.ver_idx;
    }
};

const PkgLineKey = struct {
    pkg_idx: u32,
    major: u64,
    minor: u64,
    has_minor: bool,

    fn from(pkg_idx: u32, line: Version.Line) PkgLineKey {
        return .{
            .pkg_idx = pkg_idx,
            .major = line.major,
            .minor = line.minor orelse 0,
            .has_minor = line.minor != null,
        };
    }

    fn toLine(self: PkgLineKey) Version.Line {
        return .{
            .major = self.major,
            .minor = if (self.has_minor) self.minor else null,
        };
    }
};

const PkgLineCtx = struct {
    pub fn hash(_: @This(), k: PkgLineKey) u64 {
        var h = std.hash.Wyhash.init(0x11ae_0001);
        h.update(std.mem.asBytes(&k.pkg_idx));
        h.update(std.mem.asBytes(&k.major));
        h.update(std.mem.asBytes(&k.minor));
        const b: u8 = @intFromBool(k.has_minor);
        h.update(&.{b});
        return h.final();
    }
    pub fn eql(_: @This(), a: PkgLineKey, b: PkgLineKey) bool {
        return a.pkg_idx == b.pkg_idx and
            a.major == b.major and
            a.minor == b.minor and
            a.has_minor == b.has_minor;
    }
};

const FailedReqKey = struct {
    pkg_idx: u32,
    version: Version,
};

const FailedReqCtx = struct {
    pub fn hash(_: @This(), k: FailedReqKey) u64 {
        var h = std.hash.Wyhash.init(0xfa11_ed01);
        h.update(std.mem.asBytes(&k.pkg_idx));
        h.update(std.mem.asBytes(&k.version.major));
        h.update(std.mem.asBytes(&k.version.minor));
        h.update(std.mem.asBytes(&k.version.patch));
        h.update(k.version.pre);
        return h.final();
    }
    pub fn eql(_: @This(), a: FailedReqKey, b: FailedReqKey) bool {
        return a.pkg_idx == b.pkg_idx and Version.eql(a.version, b.version);
    }
};

const SurvivingMissing = struct {
    parent_pnode: u32,
    pkg_idx: u32,
    req_ver: Version,
    not_found: bool,
};

const LoadedPackage = struct {
    origin: []const u8,
    id: PackageId,
    /// True when `provider.fetch` returned `.not_found` for this `(origin, id)`.
    /// Cached so repeated requests never re-fetch (§12), and deferred to Step 3
    /// so requests made only by losing versions do not fail selection (§6.3).
    not_found: bool = false,
    /// SemVer-ascending copy of index versions (empty when `not_found`).
    versions: []const IndexVersion,
    /// Indices into `versions` for eligible non-prerelease versions (not yanked
    /// or present in `locked`), in ascending SemVer order. Enables pure
    /// O(log V) lookup even with thousands of yanked or pre-release entries.
    eligible_releases: []const u32,
};

const NormPathDep = struct {
    path: []const u8,
    dependencies: []const manifest.Dependency,
    registries: []const manifest.Registry,
    mahina: ?Version,
};

const WalkNodeKind = union(enum) {
    project,
    path: u32, // index into `norm_paths`
    reg: PkgVerKey,
};

const WalkNode = struct {
    kind: WalkNodeKind,
    parent: ?u32,
};

const PruneNodeKind = union(enum) {
    project,
    path: u32,
    reg: PkgLineKey,
};

const PruneNode = struct {
    kind: PruneNodeKind,
    parent: ?u32,
    chosen_ver_idx: u32 = 0, // for `.reg`
    deps: []const lockfile.Dep = &.{},
};

const Selector = struct {
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    project: ProjectInput,
    provider: IndexProvider,
    opts: Options,
    stats: Stats = .{},

    locked_set: std.HashMapUnmanaged(LockedKey, void, LockedCtx, std.hash_map.default_max_load_percentage) = .empty,
    norm_paths: std.ArrayList(NormPathDep) = .empty,
    path_index: std.StringHashMapUnmanaged(u32) = .empty,

    loaded_pkgs: std.ArrayList(LoadedPackage) = .empty,
    pkg_index: std.HashMapUnmanaged(OriginPkgKey, u32, OriginPkgCtx, std.hash_map.default_max_load_percentage) = .empty,

    // Step 1 (Walk)
    walk_nodes: std.ArrayList(WalkNode) = .empty,
    visited_reg: std.HashMapUnmanaged(PkgVerKey, u32, PkgVerCtx, std.hash_map.default_max_load_percentage) = .empty,
    visited_path: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    failed_no_match: std.HashMapUnmanaged(FailedReqKey, void, FailedReqCtx, std.hash_map.default_max_load_percentage) = .empty,

    // Step 2 (Choose)
    chosen_by_line: std.HashMapUnmanaged(PkgLineKey, u32, PkgLineCtx, std.hash_map.default_max_load_percentage) = .empty,

    // Step 3 (Prune)
    prune_nodes: std.ArrayList(PruneNode) = .empty,
    pruned_reg: std.HashMapUnmanaged(PkgLineKey, u32, PkgLineCtx, std.hash_map.default_max_load_percentage) = .empty,
    pruned_path: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    surviving_missing: std.ArrayList(SurvivingMissing) = .empty,

    fn init(
        arena: std.mem.Allocator,
        scratch: std.mem.Allocator,
        project: ProjectInput,
        provider: IndexProvider,
        opts: Options,
    ) Selector {
        return .{
            .arena = arena,
            .scratch = scratch,
            .project = project,
            .provider = provider,
            .opts = opts,
        };
    }

    fn deinit(self: *Selector) void {
        self.locked_set.deinit(self.scratch);
        self.norm_paths.deinit(self.scratch);
        self.path_index.deinit(self.scratch);
        for (self.loaded_pkgs.items) |lp| {
            if (!lp.not_found) {
                self.scratch.free(lp.versions);
                self.scratch.free(lp.eligible_releases);
            }
        }
        self.loaded_pkgs.deinit(self.scratch);
        self.pkg_index.deinit(self.scratch);
        self.walk_nodes.deinit(self.scratch);
        self.visited_reg.deinit(self.scratch);
        self.visited_path.deinit(self.scratch);
        self.failed_no_match.deinit(self.scratch);
        self.chosen_by_line.deinit(self.scratch);
        self.prune_nodes.deinit(self.scratch);
        self.pruned_reg.deinit(self.scratch);
        self.pruned_path.deinit(self.scratch);
        self.surviving_missing.deinit(self.scratch);
    }

    fn run(self: *Selector) std.mem.Allocator.Error!Result {
        defer if (self.opts.stats) |sp| {
            sp.* = self.stats;
        };

        // Build O(1) locked-version lookup set.
        if (self.opts.locked.len > 0) {
            try self.locked_set.ensureTotalCapacity(self.scratch, @intCast(self.opts.locked.len));
            for (self.opts.locked) |lv| {
                try self.locked_set.put(self.scratch, .{
                    .origin = lv.registry,
                    .namespace = lv.id.namespace,
                    .name = lv.id.name,
                    .version = lv.version,
                }, {});
            }
        }

        // Index caller-supplied path dependencies by normalized project-relative path.
        if (self.opts.path_deps.len > 0) {
            try self.norm_paths.ensureTotalCapacity(self.scratch, self.opts.path_deps.len);
            try self.path_index.ensureTotalCapacity(self.scratch, @intCast(self.opts.path_deps.len));
            for (self.opts.path_deps) |pd| {
                const norm = manifest.normalizeRelativePath(self.arena, pd.path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        return .{ .err = try self.makeInvalidPathError(pd.path, &.{.project}) };
                    },
                };
                const gop = try self.path_index.getOrPut(self.scratch, norm);
                if (!gop.found_existing) {
                    const idx: u32 = @intCast(self.norm_paths.items.len);
                    const dup_mahina: ?Version = if (pd.mahina) |m| try self.dupVersion(m) else null;
                    self.norm_paths.appendAssumeCapacity(.{
                        .path = norm,
                        .dependencies = pd.dependencies,
                        .registries = pd.registries,
                        .mahina = dup_mahina,
                    });
                    gop.value_ptr.* = idx;
                }
            }
        }

        // ---- Step 1: Walk (deterministic level-by-level BFS) -----------------
        try self.walk_nodes.append(self.scratch, .{ .kind = .project, .parent = null });

        var cur_level: std.ArrayList(u32) = .empty;
        defer cur_level.deinit(self.scratch);
        var next_level: std.ArrayList(u32) = .empty;
        defer next_level.deinit(self.scratch);
        var dep_order: std.ArrayList(usize) = .empty;
        defer dep_order.deinit(self.scratch);

        try cur_level.append(self.scratch, 0);

        while (cur_level.items.len > 0) {
            next_level.clearRetainingCapacity();

            for (cur_level.items) |node_id| {
                const node_kind = self.walk_nodes.items[node_id].kind;
                switch (node_kind) {
                    .project => {
                        if (try self.walkManifestDeps(node_id, null, self.project.dependencies, self.project.registries, &dep_order, &next_level)) |sel_err| {
                            return .{ .err = sel_err };
                        }
                    },
                    .path => |pidx| {
                        const pd = self.norm_paths.items[pidx];
                        if (try self.walkManifestDeps(node_id, pd.path, pd.dependencies, pd.registries, &dep_order, &next_level)) |sel_err| {
                            return .{ .err = sel_err };
                        }
                    },
                    .reg => |pv| {
                        const lp = self.loaded_pkgs.items[pv.pkg_idx];
                        const v = lp.versions[pv.ver_idx];
                        if (try self.walkIndexDeps(node_id, lp.origin, lp.id, v.deps, &dep_order, &next_level)) |sel_err| {
                            return .{ .err = sel_err };
                        }
                    },
                }
            }

            // Sort next BFS level canonically so discovery order and error
            // reports never depend on input order.
            if (next_level.items.len > 1) {
                std.mem.sort(u32, next_level.items, self, walkNodeLessThan);
            }

            std.mem.swap(std.ArrayList(u32), &cur_level, &next_level);
        }

        // ---- Step 2: Choose (per `(origin, id, line)`, highest version) ------
        var vit = self.visited_reg.keyIterator();
        while (vit.next()) |pv| {
            const lp = self.loaded_pkgs.items[pv.pkg_idx];
            const line = lp.versions[pv.ver_idx].version.line();
            const plk = PkgLineKey.from(pv.pkg_idx, line);
            const gop = try self.chosen_by_line.getOrPut(self.scratch, plk);
            if (!gop.found_existing or pv.ver_idx > gop.value_ptr.*) {
                gop.value_ptr.* = pv.ver_idx;
            }
        }

        // ---- Step 3: Prune (BFS from project through chosen versions) --------
        try self.prune_nodes.append(self.scratch, .{ .kind = .project, .parent = null });
        cur_level.clearRetainingCapacity();
        try cur_level.append(self.scratch, 0);

        while (cur_level.items.len > 0) {
            next_level.clearRetainingCapacity();

            for (cur_level.items) |pnode_id| {
                const kind = self.prune_nodes.items[pnode_id].kind;
                switch (kind) {
                    .project => {
                        _ = try self.pruneManifestDeps(pnode_id, null, self.project.dependencies, self.project.registries, &dep_order, &next_level, false);
                    },
                    .path => |pidx| {
                        const pd = self.norm_paths.items[pidx];
                        const deps = try self.pruneManifestDeps(pnode_id, pd.path, pd.dependencies, pd.registries, &dep_order, &next_level, true);
                        self.prune_nodes.items[pnode_id].deps = deps;
                    },
                    .reg => |plk| {
                        const chosen_ver_idx = self.prune_nodes.items[pnode_id].chosen_ver_idx;
                        const lp = self.loaded_pkgs.items[plk.pkg_idx];
                        const v = lp.versions[chosen_ver_idx];
                        const deps = try self.pruneIndexDeps(pnode_id, lp.origin, v.deps, &dep_order, &next_level);
                        self.prune_nodes.items[pnode_id].deps = deps;
                    },
                }
            }

            if (next_level.items.len > 1) {
                std.mem.sort(u32, next_level.items, self, pruneNodeLessThan);
            }
            std.mem.swap(std.ArrayList(u32), &cur_level, &next_level);
        }

        // ---- Step 3b: Report any surviving package_not_found / no_matching_version (§6.3)
        if (self.surviving_missing.items.len > 0) {
            if (self.surviving_missing.items.len > 1) {
                std.mem.sort(SurvivingMissing, self.surviving_missing.items, self, survivingMissingLessThan);
            }
            const first = self.surviving_missing.items[0];
            const lp = self.loaded_pkgs.items[first.pkg_idx];
            const chain = try self.buildPruneChain(first.parent_pnode);
            if (first.not_found) {
                return .{ .err = try self.makeNotFoundError(lp.origin, lp.id, first.req_ver, chain) };
            }
            const reason = self.diagnoseNoMatch(lp, first.req_ver);
            return .{ .err = try self.makeNoMatchError(lp.origin, lp.id, first.req_ver, reason, chain) };
        }

        // ---- Step 4: Check & emit canonical output ---------------------------
        var reg_pnodes: std.ArrayList(u32) = .empty;
        defer reg_pnodes.deinit(self.scratch);
        var path_pnodes: std.ArrayList(u32) = .empty;
        defer path_pnodes.deinit(self.scratch);

        for (self.prune_nodes.items, 0..) |pn, idx| {
            switch (pn.kind) {
                .project => {},
                .reg => try reg_pnodes.append(self.scratch, @intCast(idx)),
                .path => try path_pnodes.append(self.scratch, @intCast(idx)),
            }
        }

        // Sort surviving registry nodes by `(namespace, name, origin, line)`.
        std.mem.sort(u32, reg_pnodes.items, self, survivingRegLessThan);

        // Adjacent entries with the same `PackageId` are conflicts (two
        // registries or two lines). Because the slice is canonically sorted,
        // the reported conflict is always deterministic.
        if (reg_pnodes.items.len >= 2) {
            for (0..reg_pnodes.items.len - 1) |i| {
                const a_id = reg_pnodes.items[i];
                const b_id = reg_pnodes.items[i + 1];
                const a_pn = self.prune_nodes.items[a_id];
                const b_pn = self.prune_nodes.items[b_id];
                const a_plk = a_pn.kind.reg;
                const b_plk = b_pn.kind.reg;
                const a_lp = self.loaded_pkgs.items[a_plk.pkg_idx];
                const b_lp = self.loaded_pkgs.items[b_plk.pkg_idx];
                if (PackageId.eql(a_lp.id, b_lp.id)) {
                    const a_branch: ConflictBranch = .{
                        .origin = a_lp.origin,
                        .version = a_lp.versions[a_pn.chosen_ver_idx].version,
                        .line = a_plk.toLine(),
                        .chain = try self.buildPruneChain(a_id),
                    };
                    const b_branch: ConflictBranch = .{
                        .origin = b_lp.origin,
                        .version = b_lp.versions[b_pn.chosen_ver_idx].version,
                        .line = b_plk.toLine(),
                        .chain = try self.buildPruneChain(b_id),
                    };
                    if (!std.mem.eql(u8, a_lp.origin, b_lp.origin)) {
                        return .{ .err = try self.makeConflictingRegistriesError(a_lp.id, a_branch, b_branch) };
                    }
                    return .{ .err = try self.makeConflictingLinesError(a_lp.id, a_branch, b_branch) };
                }
            }
        }

        // Sort surviving path nodes by normalized path.
        std.mem.sort(u32, path_pnodes.items, self, survivingPathLessThan);

        const out_pkgs = try self.arena.alloc(SelectedPackage, reg_pnodes.items.len);
        for (reg_pnodes.items, 0..) |pnode_id, i| {
            const pn = self.prune_nodes.items[pnode_id];
            const plk = pn.kind.reg;
            const lp = self.loaded_pkgs.items[plk.pkg_idx];
            const v = lp.versions[pn.chosen_ver_idx];
            out_pkgs[i] = .{
                .id = lp.id,
                .version = v.version,
                .registry = lp.origin,
                .sha256 = v.sha256,
                .size = v.size,
                .mahina = v.mahina,
                .deps = pn.deps,
            };
        }

        const out_paths = try self.arena.alloc(SelectedPathPackage, path_pnodes.items.len);
        for (path_pnodes.items, 0..) |pnode_id, i| {
            const pn = self.prune_nodes.items[pnode_id];
            const pidx = pn.kind.path;
            out_paths[i] = .{
                .path = self.norm_paths.items[pidx].path,
                .mahina = self.norm_paths.items[pidx].mahina,
                .deps = pn.deps,
            };
        }

        const proj_mahina: ?Version = if (self.project.mahina) |m| try self.dupVersion(m) else null;

        self.stats.chosen_packages = out_pkgs.len;
        self.stats.chosen_path_packages = out_paths.len;

        return .{ .ok = .{
            .packages = out_pkgs,
            .path_packages = out_paths,
            .project_mahina = proj_mahina,
        } };
    }

    // ---- Step 1 helpers ------------------------------------------------------

    fn walkManifestDeps(
        self: *Selector,
        parent_id: u32,
        base_rel: ?[]const u8,
        deps: []const manifest.Dependency,
        registries: []const manifest.Registry,
        dep_order: *std.ArrayList(usize),
        next_level: *std.ArrayList(u32),
    ) std.mem.Allocator.Error!?SelectionError {
        if (deps.len == 0) return null;
        try sortManifestDepOrder(self.scratch, deps, dep_order);

        for (dep_order.items) |idx| {
            const d = deps[idx];
            self.stats.edges_walked += 1;
            switch (d.spec) {
                .registry => |r| {
                    const origin = resolveOrigin(registries, r.id.namespace);
                    if (try self.walkRegistryEdge(parent_id, origin, r.id, r.version, next_level)) |e| return e;
                },
                .path => |raw_path| {
                    const norm = (if (base_rel) |b|
                        manifest.rebaseRelativePath(self.arena, b, raw_path)
                    else
                        manifest.normalizeRelativePath(self.arena, raw_path)) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => {
                            const chain = try self.buildWalkChain(parent_id);
                            return try self.makeInvalidPathError(raw_path, chain);
                        },
                    };
                    if (base_rel) |b| {
                        if (std.mem.eql(u8, norm, b)) {
                            const chain = try self.buildWalkChain(parent_id);
                            return try self.makeInvalidPathError(raw_path, chain);
                        }
                    }
                    const pidx = self.path_index.get(norm) orelse {
                        const chain = try self.buildWalkChain(parent_id);
                        return try self.makeMissingPathError(norm, chain);
                    };
                    const gop = try self.visited_path.getOrPut(self.scratch, pidx);
                    if (!gop.found_existing) {
                        const child_id: u32 = @intCast(self.walk_nodes.items.len);
                        try self.walk_nodes.append(self.scratch, .{
                            .kind = .{ .path = pidx },
                            .parent = parent_id,
                        });
                        gop.value_ptr.* = child_id;
                        self.stats.path_deps_visited += 1;
                        try next_level.append(self.scratch, child_id);
                    }
                },
            }
        }
        return null;
    }

    fn walkIndexDeps(
        self: *Selector,
        parent_id: u32,
        parent_origin: []const u8,
        parent_id_pkg: PackageId,
        deps: []const IndexDep,
        dep_order: *std.ArrayList(usize),
        next_level: *std.ArrayList(u32),
    ) std.mem.Allocator.Error!?SelectionError {
        if (deps.len == 0) return null;
        try sortIndexDepOrder(self.scratch, deps, dep_order);

        // Guard against malformed/untrusted index containing duplicate dep keys.
        if (dep_order.items.len >= 2) {
            for (0..dep_order.items.len - 1) |i| {
                if (std.mem.eql(u8, deps[dep_order.items[i]].key, deps[dep_order.items[i + 1]].key)) {
                    const chain = try self.buildWalkChain(parent_id);
                    return try self.makeInvalidIndexError(parent_origin, parent_id_pkg, "duplicate dependency key in index entry", chain);
                }
            }
        }

        for (dep_order.items) |idx| {
            const d = deps[idx];
            self.stats.edges_walked += 1;
            // §6: a package's dependencies come from its own registry, except `std/*`.
            const origin = if (std.mem.eql(u8, d.id.namespace, "std"))
                manifest.default_registry_origin
            else
                parent_origin;
            if (try self.walkRegistryEdge(parent_id, origin, d.id, d.version, next_level)) |e| return e;
        }
        return null;
    }

    fn walkRegistryEdge(
        self: *Selector,
        parent_id: u32,
        origin: []const u8,
        id: PackageId,
        req_ver: Version,
        next_level: *std.ArrayList(u32),
    ) std.mem.Allocator.Error!?SelectionError {
        const pkg_idx = switch (try self.ensurePackageLoaded(parent_id, origin, id)) {
            .ok => |i| i,
            .err => |e| return e,
        };
        const lp = self.loaded_pkgs.items[pkg_idx];
        if (lp.not_found) {
            // Deferred to Step 3 (§6.3): a request made only by a losing version
            // no longer counts.
            return null;
        }
        const ver_idx = self.selectVersionInPackage(lp, req_ver) orelse {
            try self.failed_no_match.put(self.scratch, .{ .pkg_idx = pkg_idx, .version = req_ver }, {});
            return null;
        };

        const pv: PkgVerKey = .{ .pkg_idx = pkg_idx, .ver_idx = ver_idx };
        const gop = try self.visited_reg.getOrPut(self.scratch, pv);
        if (!gop.found_existing) {
            const child_id: u32 = @intCast(self.walk_nodes.items.len);
            try self.walk_nodes.append(self.scratch, .{
                .kind = .{ .reg = pv },
                .parent = parent_id,
            });
            gop.value_ptr.* = child_id;
            self.stats.versions_visited += 1;
            try next_level.append(self.scratch, child_id);
        }
        return null;
    }

    const LoadResult = union(enum) {
        ok: u32,
        err: SelectionError,
    };

    fn ensurePackageLoaded(
        self: *Selector,
        parent_id: u32,
        origin: []const u8,
        id: PackageId,
    ) std.mem.Allocator.Error!LoadResult {
        const key: OriginPkgKey = .{
            .origin = origin,
            .namespace = id.namespace,
            .name = id.name,
        };
        if (self.pkg_index.get(key)) |idx| return .{ .ok = idx };

        self.stats.index_fetches += 1;
        const fetched = try self.provider.fetch(self.provider.ctx, self.arena, origin, id);
        const raw = switch (fetched) {
            .ok => |idx| idx,
            .not_found => {
                // Cache `.not_found` per `(origin, id)` so repeated requests never
                // re-fetch (§12) and Step 3 can report it only if it survives pruning.
                try self.loaded_pkgs.ensureUnusedCapacity(self.scratch, 1);
                try self.pkg_index.ensureUnusedCapacity(self.scratch, 1);
                const dup_origin = try self.arena.dupe(u8, origin);
                const dup_id = try self.dupId(id);
                const pkg_idx: u32 = @intCast(self.loaded_pkgs.items.len);
                self.loaded_pkgs.appendAssumeCapacity(.{
                    .origin = dup_origin,
                    .id = dup_id,
                    .not_found = true,
                    .versions = &.{},
                    .eligible_releases = &.{},
                });
                self.pkg_index.putAssumeCapacity(.{
                    .origin = dup_origin,
                    .namespace = dup_id.namespace,
                    .name = dup_id.name,
                }, pkg_idx);
                return .{ .ok = pkg_idx };
            },
            .err => |detail| {
                const chain = try self.buildWalkChain(parent_id);
                return .{ .err = try self.makeProviderError(origin, id, detail, chain) };
            },
        };

        // Copy versions; verify sortedness in O(V) and sort only if unsorted.
        // Single ownership: `sorted_owned` is cleared before freeing or handing off
        // to `self.loaded_pkgs`, so an allocation failure can never double-free.
        var sorted_owned: ?[]IndexVersion = try self.scratch.dupe(IndexVersion, raw.versions);
        errdefer if (sorted_owned) |s| self.scratch.free(s);
        const sorted = sorted_owned.?;

        var is_sorted = true;
        var has_dup = false;
        if (sorted.len >= 2) {
            for (0..sorted.len - 1) |i| {
                switch (Version.order(sorted[i].version, sorted[i + 1].version)) {
                    .lt => {},
                    .eq => {
                        has_dup = true;
                        break;
                    },
                    .gt => {
                        is_sorted = false;
                        break;
                    },
                }
            }
        }
        if (!is_sorted) {
            std.mem.sort(IndexVersion, sorted, {}, struct {
                fn lt(_: void, a: IndexVersion, b: IndexVersion) bool {
                    return Version.order(a.version, b.version) == .lt;
                }
            }.lt);
            for (0..sorted.len - 1) |i| {
                if (Version.order(sorted[i].version, sorted[i + 1].version) == .eq) {
                    has_dup = true;
                    break;
                }
            }
        }
        if (has_dup) {
            self.scratch.free(sorted_owned.?);
            sorted_owned = null;
            const chain = try self.buildWalkChain(parent_id);
            return .{ .err = try self.makeInvalidIndexError(origin, id, "duplicate version in package index", chain) };
        }

        // Build compact sorted index of eligible non-prerelease versions so
        // every release lookup is pure O(log V) even if 9,999 versions are
        // yanked or pre-releases.
        var elig_list: std.ArrayList(u32) = .empty;
        errdefer elig_list.deinit(self.scratch);
        for (sorted, 0..) |v, i| {
            if (!v.version.isPrerelease() and self.isVersionEligible(origin, id, v)) {
                try elig_list.append(self.scratch, @intCast(i));
            }
        }
        var elig_owned: ?[]u32 = try elig_list.toOwnedSlice(self.scratch);
        errdefer if (elig_owned) |e| self.scratch.free(e);

        // Pre-reserve all fallible storage before transferring ownership.
        try self.loaded_pkgs.ensureUnusedCapacity(self.scratch, 1);
        try self.pkg_index.ensureUnusedCapacity(self.scratch, 1);
        const dup_origin = try self.arena.dupe(u8, origin);
        const dup_id = try self.dupId(id);

        const pkg_idx: u32 = @intCast(self.loaded_pkgs.items.len);
        self.loaded_pkgs.appendAssumeCapacity(.{
            .origin = dup_origin,
            .id = dup_id,
            .versions = sorted_owned.?,
            .eligible_releases = elig_owned.?,
        });
        sorted_owned = null;
        elig_owned = null;
        self.pkg_index.putAssumeCapacity(.{
            .origin = dup_origin,
            .namespace = dup_id.namespace,
            .name = dup_id.name,
        }, pkg_idx);
        return .{ .ok = pkg_idx };
    }

    fn isVersionEligible(self: *const Selector, origin: []const u8, id: PackageId, v: IndexVersion) bool {
        if (!v.yanked) return true;
        return self.locked_set.contains(.{
            .origin = origin,
            .namespace = id.namespace,
            .name = id.name,
            .version = v.version,
        });
    }

    /// O(log V) version selection for one request inside `lp`.
    fn selectVersionInPackage(self: *Selector, lp: LoadedPackage, req: Version) ?u32 {
        if (req.isPrerelease()) {
            // Exact match only (§6: "A pre-release is only taken when a request names it exactly").
            var lo: usize = 0;
            var hi: usize = lp.versions.len;
            while (lo < hi) {
                self.stats.binary_search_steps += 1;
                const mid = lo + (hi - lo) / 2;
                switch (Version.order(lp.versions[mid].version, req)) {
                    .eq => {
                        const v = lp.versions[mid];
                        if (self.isVersionEligible(lp.origin, lp.id, v)) return @intCast(mid);
                        return null;
                    },
                    .lt => lo = mid + 1,
                    .gt => hi = mid,
                }
            }
            return null;
        }

        // Release request: lowest eligible release `>= req` on `req.line()`.
        const elig = lp.eligible_releases;
        var lo: usize = 0;
        var hi: usize = elig.len;
        while (lo < hi) {
            self.stats.binary_search_steps += 1;
            const mid = lo + (hi - lo) / 2;
            const cand = lp.versions[elig[mid]].version;
            if (Version.order(cand, req) == .lt) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        if (lo >= elig.len) return null;
        const ver_idx = elig[lo];
        if (!lp.versions[ver_idx].version.line().eql(req.line())) return null;
        return ver_idx;
    }

    /// Called only on the error path to classify why `selectVersionInPackage` failed.
    fn diagnoseNoMatch(self: *const Selector, lp: LoadedPackage, req: Version) NoMatchReason {
        _ = self;
        if (lp.versions.len == 0) return .empty_index;
        if (req.isPrerelease()) {
            for (lp.versions) |v| {
                if (Version.eql(v.version, req)) {
                    if (v.yanked) return .only_yanked;
                }
            }
            return .none_on_line;
        }
        var saw_yanked = false;
        var saw_pre = false;
        const req_line = req.line();
        for (lp.versions) |v| {
            if (!v.version.line().eql(req_line)) continue;
            if (Version.order(v.version, req) == .lt) continue;
            if (v.version.isPrerelease()) {
                saw_pre = true;
            } else if (v.yanked) {
                saw_yanked = true;
            }
        }
        if (saw_yanked) return .only_yanked;
        if (saw_pre) return .only_prerelease;
        return .none_on_line;
    }

    // ---- Step 3 helpers ------------------------------------------------------

    fn pruneManifestDeps(
        self: *Selector,
        parent_pnode: u32,
        base_rel: ?[]const u8,
        deps: []const manifest.Dependency,
        registries: []const manifest.Registry,
        dep_order: *std.ArrayList(usize),
        next_level: *std.ArrayList(u32),
        collect_deps: bool,
    ) std.mem.Allocator.Error![]const lockfile.Dep {
        if (deps.len == 0) return &.{};
        try sortManifestDepOrder(self.scratch, deps, dep_order);

        const out_deps: []lockfile.Dep = if (collect_deps)
            try self.arena.alloc(lockfile.Dep, dep_order.items.len)
        else
            &.{};

        for (dep_order.items, 0..) |idx, out_i| {
            const d = deps[idx];
            switch (d.spec) {
                .registry => |r| {
                    const origin = resolveOrigin(registries, r.id.namespace);
                    const pkg_idx = self.pkg_index.get(.{
                        .origin = origin,
                        .namespace = r.id.namespace,
                        .name = r.id.name,
                    }).?;
                    const lp = self.loaded_pkgs.items[pkg_idx];
                    if (lp.not_found) {
                        try self.surviving_missing.append(self.scratch, .{
                            .parent_pnode = parent_pnode,
                            .pkg_idx = pkg_idx,
                            .req_ver = r.version,
                            .not_found = true,
                        });
                    } else if (self.failed_no_match.contains(.{ .pkg_idx = pkg_idx, .version = r.version })) {
                        try self.surviving_missing.append(self.scratch, .{
                            .parent_pnode = parent_pnode,
                            .pkg_idx = pkg_idx,
                            .req_ver = r.version,
                            .not_found = false,
                        });
                    } else {
                        const plk = PkgLineKey.from(pkg_idx, r.version.line());
                        try self.visitPruneReg(parent_pnode, plk, next_level);
                    }
                    if (collect_deps) {
                        out_deps[out_i] = .{
                            .key = try self.arena.dupe(u8, d.key),
                            .target = .{ .registry = lp.id },
                        };
                    }
                },
                .path => |raw_path| {
                    const norm = (if (base_rel) |b|
                        manifest.rebaseRelativePath(self.arena, b, raw_path)
                    else
                        manifest.normalizeRelativePath(self.arena, raw_path)) catch unreachable;
                    const pidx = self.path_index.get(norm).?;
                    const gop = try self.pruned_path.getOrPut(self.scratch, pidx);
                    if (!gop.found_existing) {
                        const child_id: u32 = @intCast(self.prune_nodes.items.len);
                        try self.prune_nodes.append(self.scratch, .{
                            .kind = .{ .path = pidx },
                            .parent = parent_pnode,
                        });
                        gop.value_ptr.* = child_id;
                        try next_level.append(self.scratch, child_id);
                    }
                    if (collect_deps) {
                        out_deps[out_i] = .{
                            .key = try self.arena.dupe(u8, d.key),
                            .target = .{ .path = self.norm_paths.items[pidx].path },
                        };
                    }
                },
            }
        }
        return out_deps;
    }

    fn pruneIndexDeps(
        self: *Selector,
        parent_pnode: u32,
        parent_origin: []const u8,
        deps: []const IndexDep,
        dep_order: *std.ArrayList(usize),
        next_level: *std.ArrayList(u32),
    ) std.mem.Allocator.Error![]const lockfile.Dep {
        if (deps.len == 0) return &.{};
        try sortIndexDepOrder(self.scratch, deps, dep_order);

        const out_deps = try self.arena.alloc(lockfile.Dep, dep_order.items.len);
        for (dep_order.items, 0..) |idx, out_i| {
            const d = deps[idx];
            const origin = if (std.mem.eql(u8, d.id.namespace, "std"))
                manifest.default_registry_origin
            else
                parent_origin;
            const pkg_idx = self.pkg_index.get(.{
                .origin = origin,
                .namespace = d.id.namespace,
                .name = d.id.name,
            }).?;
            const lp = self.loaded_pkgs.items[pkg_idx];
            if (lp.not_found) {
                try self.surviving_missing.append(self.scratch, .{
                    .parent_pnode = parent_pnode,
                    .pkg_idx = pkg_idx,
                    .req_ver = d.version,
                    .not_found = true,
                });
            } else if (self.failed_no_match.contains(.{ .pkg_idx = pkg_idx, .version = d.version })) {
                try self.surviving_missing.append(self.scratch, .{
                    .parent_pnode = parent_pnode,
                    .pkg_idx = pkg_idx,
                    .req_ver = d.version,
                    .not_found = false,
                });
            } else {
                const plk = PkgLineKey.from(pkg_idx, d.version.line());
                try self.visitPruneReg(parent_pnode, plk, next_level);
            }
            out_deps[out_i] = .{
                .key = try self.arena.dupe(u8, d.key),
                .target = .{ .registry = lp.id },
            };
        }
        return out_deps;
    }

    fn visitPruneReg(
        self: *Selector,
        parent_pnode: u32,
        plk: PkgLineKey,
        next_level: *std.ArrayList(u32),
    ) std.mem.Allocator.Error!void {
        const gop = try self.pruned_reg.getOrPut(self.scratch, plk);
        if (!gop.found_existing) {
            const chosen_ver_idx = self.chosen_by_line.get(plk).?;
            const child_id: u32 = @intCast(self.prune_nodes.items.len);
            try self.prune_nodes.append(self.scratch, .{
                .kind = .{ .reg = plk },
                .parent = parent_pnode,
                .chosen_ver_idx = chosen_ver_idx,
            });
            gop.value_ptr.* = child_id;
            try next_level.append(self.scratch, child_id);
        }
    }

    // ---- Canonical comparators -----------------------------------------------

    fn walkNodeLessThan(self: *const Selector, a_id: u32, b_id: u32) bool {
        const a = self.walk_nodes.items[a_id].kind;
        const b = self.walk_nodes.items[b_id].kind;
        const ta = @intFromEnum(a);
        const tb = @intFromEnum(b);
        if (ta != tb) return ta < tb;
        return switch (a) {
            .project => false,
            .path => |pa| std.mem.order(u8, self.norm_paths.items[pa].path, self.norm_paths.items[b.path].path) == .lt,
            .reg => |ra| blk: {
                const rb = b.reg;
                const la = self.loaded_pkgs.items[ra.pkg_idx];
                const lb = self.loaded_pkgs.items[rb.pkg_idx];
                const c_ns = std.mem.order(u8, la.id.namespace, lb.id.namespace);
                if (c_ns != .eq) break :blk c_ns == .lt;
                const c_name = std.mem.order(u8, la.id.name, lb.id.name);
                if (c_name != .eq) break :blk c_name == .lt;
                const c_orig = std.mem.order(u8, la.origin, lb.origin);
                if (c_orig != .eq) break :blk c_orig == .lt;
                break :blk Version.order(la.versions[ra.ver_idx].version, lb.versions[rb.ver_idx].version) == .lt;
            },
        };
    }

    fn pruneNodeLessThan(self: *const Selector, a_id: u32, b_id: u32) bool {
        const a = self.prune_nodes.items[a_id].kind;
        const b = self.prune_nodes.items[b_id].kind;
        const ta = @intFromEnum(a);
        const tb = @intFromEnum(b);
        if (ta != tb) return ta < tb;
        return switch (a) {
            .project => false,
            .path => |pa| std.mem.order(u8, self.norm_paths.items[pa].path, self.norm_paths.items[b.path].path) == .lt,
            .reg => survivingRegLessThan(self, a_id, b_id),
        };
    }

    fn survivingRegLessThan(self: *const Selector, a_id: u32, b_id: u32) bool {
        const a_plk = self.prune_nodes.items[a_id].kind.reg;
        const b_plk = self.prune_nodes.items[b_id].kind.reg;
        const la = self.loaded_pkgs.items[a_plk.pkg_idx];
        const lb = self.loaded_pkgs.items[b_plk.pkg_idx];
        const c_ns = std.mem.order(u8, la.id.namespace, lb.id.namespace);
        if (c_ns != .eq) return c_ns == .lt;
        const c_name = std.mem.order(u8, la.id.name, lb.id.name);
        if (c_name != .eq) return c_name == .lt;
        const c_orig = std.mem.order(u8, la.origin, lb.origin);
        if (c_orig != .eq) return c_orig == .lt;
        if (a_plk.major != b_plk.major) return a_plk.major < b_plk.major;
        if (a_plk.has_minor != b_plk.has_minor) return a_plk.has_minor;
        return a_plk.minor < b_plk.minor;
    }

    fn survivingPathLessThan(self: *const Selector, a_id: u32, b_id: u32) bool {
        const pa = self.prune_nodes.items[a_id].kind.path;
        const pb = self.prune_nodes.items[b_id].kind.path;
        return std.mem.order(u8, self.norm_paths.items[pa].path, self.norm_paths.items[pb].path) == .lt;
    }

    fn survivingMissingLessThan(self: *const Selector, a: SurvivingMissing, b: SurvivingMissing) bool {
        const la = self.loaded_pkgs.items[a.pkg_idx];
        const lb = self.loaded_pkgs.items[b.pkg_idx];
        const c_ns = std.mem.order(u8, la.id.namespace, lb.id.namespace);
        if (c_ns != .eq) return c_ns == .lt;
        const c_name = std.mem.order(u8, la.id.name, lb.id.name);
        if (c_name != .eq) return c_name == .lt;
        const c_orig = std.mem.order(u8, la.origin, lb.origin);
        if (c_orig != .eq) return c_orig == .lt;
        const c_ver = Version.order(a.req_ver, b.req_ver);
        if (c_ver != .eq) return c_ver == .lt;
        return a.parent_pnode < b.parent_pnode;
    }

    // ---- Chain reconstruction & error formatting -----------------------------

    fn buildWalkChain(self: *const Selector, leaf_id: u32) std.mem.Allocator.Error![]const ChainStep {
        var rev: std.ArrayList(ChainStep) = .empty;
        defer rev.deinit(self.scratch);

        var cur: ?u32 = leaf_id;
        while (cur) |nid| {
            const node = self.walk_nodes.items[nid];
            try rev.append(self.scratch, switch (node.kind) {
                .project => .project,
                .path => |pidx| .{ .path = self.norm_paths.items[pidx].path },
                .reg => |pv| blk: {
                    const lp = self.loaded_pkgs.items[pv.pkg_idx];
                    break :blk .{ .registry = .{
                        .origin = lp.origin,
                        .id = lp.id,
                        .version = lp.versions[pv.ver_idx].version,
                    } };
                },
            });
            cur = node.parent;
        }
        const out = try self.arena.alloc(ChainStep, rev.items.len);
        for (rev.items, 0..) |step, i| {
            out[rev.items.len - 1 - i] = step;
        }
        return out;
    }

    fn buildPruneChain(self: *const Selector, leaf_id: u32) std.mem.Allocator.Error![]const ChainStep {
        var rev: std.ArrayList(ChainStep) = .empty;
        defer rev.deinit(self.scratch);

        var cur: ?u32 = leaf_id;
        while (cur) |nid| {
            const node = self.prune_nodes.items[nid];
            try rev.append(self.scratch, switch (node.kind) {
                .project => .project,
                .path => |pidx| .{ .path = self.norm_paths.items[pidx].path },
                .reg => |plk| blk: {
                    const lp = self.loaded_pkgs.items[plk.pkg_idx];
                    break :blk .{ .registry = .{
                        .origin = lp.origin,
                        .id = lp.id,
                        .version = lp.versions[node.chosen_ver_idx].version,
                    } };
                },
            });
            cur = node.parent;
        }
        const out = try self.arena.alloc(ChainStep, rev.items.len);
        for (rev.items, 0..) |step, i| {
            out[rev.items.len - 1 - i] = step;
        }
        return out;
    }

    fn appendChain(self: *const Selector, out: *std.ArrayList(u8), chain: []const ChainStep) std.mem.Allocator.Error!void {
        for (chain, 0..) |step, i| {
            if (i > 0) try out.appendSlice(self.arena, " -> ");
            switch (step) {
                .project => try out.appendSlice(self.arena, "project"),
                .path => |p| try out.print(self.arena, "path:{s}", .{p}),
                .registry => |r| {
                    try out.print(self.arena, "{s}/{s}@", .{ r.id.namespace, r.id.name });
                    try r.version.appendCanonical(self.arena, out);
                },
            }
        }
    }

    fn dupId(self: *const Selector, id: PackageId) std.mem.Allocator.Error!PackageId {
        return .{
            .namespace = try self.arena.dupe(u8, id.namespace),
            .name = try self.arena.dupe(u8, id.name),
        };
    }

    fn dupVersion(self: *const Selector, v: Version) std.mem.Allocator.Error!Version {
        return .{
            .major = v.major,
            .minor = v.minor,
            .patch = v.patch,
            .pre = if (v.pre.len > 0) try self.arena.dupe(u8, v.pre) else "",
        };
    }

    fn makeNotFoundError(
        self: *const Selector,
        origin: []const u8,
        id: PackageId,
        requested: Version,
        chain: []const ChainStep,
    ) std.mem.Allocator.Error!SelectionError {
        const d_orig = try self.arena.dupe(u8, origin);
        const d_id = try self.dupId(id);
        const d_req = try self.dupVersion(requested);
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "package '{s}/{s}' not found at {s} (requested ", .{ d_id.namespace, d_id.name, d_orig });
        try d_req.appendCanonical(self.arena, &buf);
        try buf.appendSlice(self.arena, ")\n  required by: ");
        try self.appendChain(&buf, chain);
        return .{
            .kind = .{ .package_not_found = .{
                .origin = d_orig,
                .id = d_id,
                .requested = d_req,
                .chain = chain,
            } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }

    fn makeNoMatchError(
        self: *const Selector,
        origin: []const u8,
        id: PackageId,
        requested: Version,
        reason: NoMatchReason,
        chain: []const ChainStep,
    ) std.mem.Allocator.Error!SelectionError {
        const d_orig = try self.arena.dupe(u8, origin);
        const d_id = try self.dupId(id);
        const d_req = try self.dupVersion(requested);
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "no version of '{s}/{s}' at {s} satisfies ", .{ d_id.namespace, d_id.name, d_orig });
        try d_req.appendCanonical(self.arena, &buf);
        switch (reason) {
            .only_yanked => try buf.appendSlice(self.arena, " (matching versions are withdrawn/yanked)"),
            .only_prerelease => try buf.appendSlice(self.arena, " (only pre-release versions match; name a pre-release explicitly to select it)"),
            .empty_index => try buf.appendSlice(self.arena, " (package has no published versions)"),
            .none_on_line => {},
        }
        try buf.appendSlice(self.arena, "\n  required by: ");
        try self.appendChain(&buf, chain);
        return .{
            .kind = .{ .no_matching_version = .{
                .origin = d_orig,
                .id = d_id,
                .requested = d_req,
                .reason = reason,
                .chain = chain,
            } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }

    fn makeConflictingLinesError(
        self: *const Selector,
        id: PackageId,
        first: ConflictBranch,
        second: ConflictBranch,
    ) std.mem.Allocator.Error!SelectionError {
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "package '{s}/{s}' is required on two incompatible version lines:\n  line ", .{ id.namespace, id.name });
        try appendLine(&buf, self.arena, first.line);
        try buf.appendSlice(self.arena, " (chose ");
        try first.version.appendCanonical(self.arena, &buf);
        try buf.appendSlice(self.arena, "): ");
        try self.appendChain(&buf, first.chain);
        try buf.appendSlice(self.arena, "\n  line ");
        try appendLine(&buf, self.arena, second.line);
        try buf.appendSlice(self.arena, " (chose ");
        try second.version.appendCanonical(self.arena, &buf);
        try buf.appendSlice(self.arena, "): ");
        try self.appendChain(&buf, second.chain);
        return .{
            .kind = .{ .conflicting_lines = .{
                .id = id,
                .first = first,
                .second = second,
            } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }

    fn makeConflictingRegistriesError(
        self: *const Selector,
        id: PackageId,
        first: ConflictBranch,
        second: ConflictBranch,
    ) std.mem.Allocator.Error!SelectionError {
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "package '{s}/{s}' is required from two registries:\n  {s} (chose ", .{ id.namespace, id.name, first.origin });
        try first.version.appendCanonical(self.arena, &buf);
        try buf.appendSlice(self.arena, "): ");
        try self.appendChain(&buf, first.chain);
        try buf.print(self.arena, "\n  {s} (chose ", .{second.origin});
        try second.version.appendCanonical(self.arena, &buf);
        try buf.appendSlice(self.arena, "): ");
        try self.appendChain(&buf, second.chain);
        return .{
            .kind = .{ .conflicting_registries = .{
                .id = id,
                .first = first,
                .second = second,
            } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }

    fn makeMissingPathError(
        self: *const Selector,
        path: []const u8,
        chain: []const ChainStep,
    ) std.mem.Allocator.Error!SelectionError {
        const d_path = try self.arena.dupe(u8, path);
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "path dependency 'path:{s}' is missing\n  required by: ", .{d_path});
        try self.appendChain(&buf, chain);
        return .{
            .kind = .{ .missing_path_dep = .{ .path = d_path, .chain = chain } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }

    fn makeInvalidPathError(
        self: *const Selector,
        path: []const u8,
        chain: []const ChainStep,
    ) std.mem.Allocator.Error!SelectionError {
        const d_path = try self.arena.dupe(u8, path);
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "invalid path dependency 'path:{s}'\n  required by: ", .{d_path});
        try self.appendChain(&buf, chain);
        return .{
            .kind = .{ .invalid_path_dep = .{ .path = d_path, .chain = chain } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }

    fn makeInvalidIndexError(
        self: *const Selector,
        origin: []const u8,
        id: PackageId,
        detail: []const u8,
        chain: []const ChainStep,
    ) std.mem.Allocator.Error!SelectionError {
        const d_orig = try self.arena.dupe(u8, origin);
        const d_id = try self.dupId(id);
        const d_det = try self.arena.dupe(u8, detail);
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "invalid index for '{s}/{s}' at {s}: {s}\n  required by: ", .{ d_id.namespace, d_id.name, d_orig, d_det });
        try self.appendChain(&buf, chain);
        return .{
            .kind = .{ .invalid_index = .{ .origin = d_orig, .id = d_id, .detail = d_det, .chain = chain } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }

    fn makeProviderError(
        self: *const Selector,
        origin: []const u8,
        id: PackageId,
        detail: []const u8,
        chain: []const ChainStep,
    ) std.mem.Allocator.Error!SelectionError {
        const d_orig = try self.arena.dupe(u8, origin);
        const d_id = try self.dupId(id);
        const d_det = try self.arena.dupe(u8, detail);
        var buf: std.ArrayList(u8) = .empty;
        try buf.print(self.arena, "failed to load index for '{s}/{s}' at {s}: {s}\n  required by: ", .{ d_id.namespace, d_id.name, d_orig, d_det });
        try self.appendChain(&buf, chain);
        return .{
            .kind = .{ .provider_error = .{ .origin = d_orig, .id = d_id, .detail = d_det, .chain = chain } },
            .message = try buf.toOwnedSlice(self.arena),
        };
    }
};

fn resolveOrigin(registries: []const manifest.Registry, namespace: []const u8) []const u8 {
    if (std.mem.eql(u8, namespace, "std")) return manifest.default_registry_origin;
    for (registries) |r| {
        if (std.mem.eql(u8, r.namespace, namespace)) return r.origin;
    }
    return manifest.default_registry_origin;
}

fn appendLine(out: *std.ArrayList(u8), a: std.mem.Allocator, line: Version.Line) std.mem.Allocator.Error!void {
    if (line.minor) |m| {
        try out.print(a, "0.{d}", .{m});
    } else {
        try out.print(a, "{d}", .{line.major});
    }
}

fn sortManifestDepOrder(
    a: std.mem.Allocator,
    deps: []const manifest.Dependency,
    out: *std.ArrayList(usize),
) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(a, deps.len);
    for (0..deps.len) |i| out.appendAssumeCapacity(i);
    std.mem.sort(usize, out.items, deps, struct {
        fn lt(items: []const manifest.Dependency, l: usize, r: usize) bool {
            return std.mem.order(u8, items[l].key, items[r].key) == .lt;
        }
    }.lt);
}

fn sortIndexDepOrder(
    a: std.mem.Allocator,
    deps: []const IndexDep,
    out: *std.ArrayList(usize),
) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    try out.ensureTotalCapacity(a, deps.len);
    for (0..deps.len) |i| out.appendAssumeCapacity(i);
    std.mem.sort(usize, out.items, deps, struct {
        fn lt(items: []const IndexDep, l: usize, r: usize) bool {
            return std.mem.order(u8, items[l].key, items[r].key) == .lt;
        }
    }.lt);
}
