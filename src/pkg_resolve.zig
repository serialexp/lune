//! Shared `require` resolver (doc 92 §5.2, §5.6).
//!
//! Single source of truth used by BOTH the runtime (`src/stdlib/package.zig`)
//! and the language server (`src/lsp/modules.zig`, `src/lsp/workspace.zig`,
//! `src/lsp/server.zig`):
//! - Canonical built-in module list (`builtin_modules`, `isBuiltinModule`).
//! - Exact §5.2 rule order (`classify`).
//! - Rule 1, Rule 3, and Rule 4 candidate generation and deduplication
//!   (`packageCandidates`, `projectPathCandidates`, `projectPathCandidatesFromString`).
//! - Ambiguity and invalid-path diagnostics formatting.
//! - Owner lookup for an edited file (`ownerOfFile`) and shared cache path
//!   layout (`originCacheDirName`, `packageCacheDir`).
//! - Full abstract-probe `resolve` function used by the language server and
//!   cross-checked against the runtime in the equivalence table tests.
//!
//! Pure, zero `std.Io` / OS access — wasm32-freestanding clean (Rule Z-2).

const std = @import("std");
const pkg_map = @import("pkg_map.zig");

const Allocator = std.mem.Allocator;

/// The built-in module names pre-seeded into `package.loaded` by the runtime.
/// Single source of truth for runtime seeding, manifest/lockfile validation,
/// and LSP resolution (doc 92 §3, §5.6).
pub const builtin_modules = [_][]const u8{
    "_G",
    "package",
    "coroutine",
    "string",
    "bytes",
    "table",
    "math",
    "os",
    "io",
    "fs",
    "json",
    "regex",
    "debug",
    "proc",
    "aio",
    "testing",
};

/// Whether `name` is one of the runtime's built-in modules.
pub fn isBuiltinModule(name: []const u8) bool {
    for (builtin_modules) |b| {
        if (std.mem.eql(u8, b, name)) return true;
    }
    return false;
}

/// Built-in modules that are pure-mahina and compiled lazily on first `require`
/// rather than pre-populated in `_G` (zero bootstrap cost for programs that do
/// not require them, doc 96 §3.3).
pub fn isLazyBuiltinModule(name: []const u8) bool {
    return std.mem.eql(u8, name, "testing");
}

/// Encode a canonical registry origin (`https://gothab.io`, `http://[::1]:8080`,
/// `https://git.acme.dev:8443`) into a single filesystem-safe, injective
/// directory name for the shared package cache (§7):
///   `https://gothab.io`       -> `https_gothab.io`
///   `https://git.acme.dev:8443` -> `https_git.acme.dev_8443`
///   `http://[::1]:8080`       -> `http_[__1]_8080`
pub fn originCacheDirName(a: Allocator, origin: []const u8) Allocator.Error![]u8 {
    const sep = std.mem.indexOf(u8, origin, "://") orelse return a.dupe(u8, origin);
    const scheme = origin[0..sep];
    const authority = origin[sep + 3 ..];
    var out = try a.alloc(u8, scheme.len + 1 + authority.len);
    @memcpy(out[0..scheme.len], scheme);
    out[scheme.len] = '_';
    for (authority, 0..) |c, i| {
        out[scheme.len + 1 + i] = if (c == ':') '_' else c;
    }
    return out;
}

/// Canonical cache directory for an unpacked registry package (§7):
/// `<cache_root>/<origin_dir>/<namespace>/<name>/<version>-<sha256>`.
pub fn packageCacheDir(
    a: Allocator,
    cache_root: []const u8,
    origin: []const u8,
    namespace: []const u8,
    name: []const u8,
    version_str: []const u8,
    sha256: []const u8,
) Allocator.Error![]u8 {
    const origin_dir = try originCacheDirName(a, origin);
    defer a.free(origin_dir);
    const ver_hash = try std.fmt.allocPrint(a, "{s}-{s}", .{ version_str, sha256 });
    defer a.free(ver_hash);
    return std.fs.path.resolveAllocPosix(a, &.{ cache_root, origin_dir, namespace, name, ver_hash });
}

/// Pure §5.2 rule classification — zero allocations, zero I/O.
pub const Decision = union(enum) {
    /// Rule 1: `name` ends in `.mah` or `.lua`.
    rule1,
    /// Rule 2: built-in module.
    builtin,
    /// Rule 3: first dot-segment matched a dependency of `owner` (no fall-through).
    dependency: struct {
        target_owner: pkg_map.OwnerId,
        dep_key: []const u8,
        /// Submodule tail after the first `.`, or null for the bare package name (`init.mah`).
        tail: ?[]const u8,
    },
    /// Rule 4 (project): search `package.path` (or `package.searchers` at runtime).
    project_search,
    /// Rule 4 (package): search `owner`'s own root only.
    package_own,
};

/// Classify `require(name)` from `owner` according to doc 92 §5.2.
pub fn classify(map: pkg_map.PackageMap, owner: pkg_map.OwnerId, name: []const u8) Decision {
    if (pkg_map.hasScriptExt(name)) return .rule1;
    if (isBuiltinModule(name)) return .builtin;
    const dot = std.mem.indexOfScalar(u8, name, '.');
    const prefix = if (dot) |d| name[0..d] else name;
    if (map.findDep(owner, prefix)) |target_owner| {
        return .{ .dependency = .{
            .target_owner = target_owner,
            .dep_key = prefix,
            .tail = if (dot) |d| name[d + 1 ..] else null,
        } };
    }
    if (owner == pkg_map.project_owner) return .project_search;
    return .package_own;
}

/// Candidate relative paths within a package root (1 for bare dep `init.mah`,
/// 2 for a submodule or own-package module: `<norm>.mah` and `<norm>/init.mah`).
pub const PackageCandidates = struct {
    count: u8,
    rels: [2][]const u8,
    owned0: ?[]u8 = null,
    owned1: ?[]u8 = null,

    pub fn slice(self: *const PackageCandidates) []const []const u8 {
        return self.rels[0..self.count];
    }

    pub fn deinit(self: *PackageCandidates, a: Allocator) void {
        if (self.owned0) |b| a.free(b);
        if (self.owned1) |b| a.free(b);
        self.owned0 = null;
        self.owned1 = null;
    }
};

/// Build the relative candidate paths inside a package for `tail` (null -> `init.mah`;
/// non-null -> normalized `<mapped>.mah` and `<mapped>/init.mah`, supporting both `.`
/// and `/` separators per L7).
pub fn packageCandidates(a: Allocator, tail: ?[]const u8) pkg_map.PackageModulePathError!PackageCandidates {
    const t = tail orelse return .{
        .count = 1,
        .rels = .{ "init.mah", "" },
    };
    const mapped = try pkg_map.normalizePackageModulePath(a, t);
    defer a.free(mapped);

    const c0 = try std.fmt.allocPrint(a, "{s}.mah", .{mapped});
    errdefer a.free(c0);
    const c1 = try std.fmt.allocPrint(a, "{s}/init.mah", .{mapped});
    return .{
        .count = 2,
        .rels = .{ c0, c1 },
        .owned0 = c0,
        .owned1 = c1,
    };
}

/// One deduplicated `package.path` candidate.
pub const PathCandidate = struct {
    /// Substituted template string (e.g. `./foo/bar.mah`) for runtime "no file" / error messages.
    shown: []u8,
    /// Full path for probing (`resolveAllocPosix(cwd, shown)` when `cwd != null and cwd != "."`, else `shown`).
    path: []u8,
    /// Lexical normalised path (used for deduplication and Rule 1 suggestions).
    norm: []u8,
};

pub fn freePathCandidates(a: Allocator, list: []PathCandidate) void {
    for (list) |c| {
        a.free(c.shown);
        a.free(c.path);
        a.free(c.norm);
    }
    a.free(list);
}

fn substituteQuestion(a: Allocator, templ: []const u8, mapped: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (templ) |c| {
        if (c == '?') {
            try out.appendSlice(a, mapped);
        } else {
            try out.append(a, c);
        }
    }
    return out.toOwnedSlice(a);
}

/// Whether `paths` mixes at least one absolute POSIX path (`/...`) and at
/// least one relative path. Used by the runtime to query `getcwd` lazily only
/// when 2+ `package.path` candidates matched with mixed abs/rel spellings.
pub fn hasMixedAbsAndRel(paths: []const []const u8) bool {
    var has_abs = false;
    var has_rel = false;
    for (paths) |p| {
        if (std.fs.path.isAbsolutePosix(p)) {
            has_abs = true;
        } else {
            has_rel = true;
        }
        if (has_abs and has_rel) return true;
    }
    return false;
}

/// Canonical lexical comparison key for a `package.path` candidate against an
/// optional working directory `cwd`. Symlinks are NOT resolved: two spellings
/// that only coincide through a symlink remain distinct (ambiguous).
/// Shared by both `appendProjectCandidate` (LSP) and `dedupMatchedPathsWithCwd`
/// (runtime lazy cwd deduplication).
pub fn canonicalProjectPath(a: Allocator, cwd: ?[]const u8, shown: []const u8) Allocator.Error![]u8 {
    if (cwd) |dir| {
        if (dir.len > 0 and !std.mem.eql(u8, dir, ".")) {
            return std.fs.path.resolveAllocPosix(a, &.{ dir, shown });
        }
    }
    return pkg_map.normalizeCandidatePath(a, shown);
}

/// Deduplicate parallel `shown` and `norms` slices in place using `cwd` via
/// `canonicalProjectPath`, preserving the first occurrence of each canonical
/// path. Symlinks are not resolved. Does nothing if `cwd` is not absolute.
pub fn dedupMatchedPathsWithCwd(
    a: Allocator,
    cwd: []const u8,
    shown: *std.ArrayList([]const u8),
    norms: *std.ArrayList([]const u8),
) Allocator.Error!void {
    std.debug.assert(shown.items.len == norms.items.len);
    if (shown.items.len < 2) return;
    if (!std.fs.path.isAbsolutePosix(cwd)) return;

    var seen: std.ArrayList([]u8) = .empty;
    defer {
        for (seen.items) |s| a.free(s);
        seen.deinit(a);
    }

    var write_idx: usize = 0;
    for (0..shown.items.len) |i| {
        const key = try canonicalProjectPath(a, cwd, shown.items[i]);
        var dup = false;
        for (seen.items) |prev| {
            if (std.mem.eql(u8, prev, key)) {
                dup = true;
                break;
            }
        }
        if (dup) {
            a.free(key);
            continue;
        }
        try seen.append(a, key);
        shown.items[write_idx] = shown.items[i];
        norms.items[write_idx] = norms.items[i];
        write_idx += 1;
    }
    shown.items.len = write_idx;
    norms.items.len = write_idx;
}

fn appendProjectCandidate(
    a: Allocator,
    out: *std.ArrayList(PathCandidate),
    cwd: ?[]const u8,
    templ: []const u8,
    mapped: []const u8,
) Allocator.Error!void {
    if (templ.len == 0) return;
    const shown = try substituteQuestion(a, templ, mapped);
    errdefer a.free(shown);
    const norm = try pkg_map.normalizeCandidatePath(a, shown);
    errdefer a.free(norm);
    const use_cwd = cwd != null and cwd.?.len > 0 and !std.mem.eql(u8, cwd.?, ".");
    const dedup_key = try canonicalProjectPath(a, cwd, shown);
    errdefer a.free(dedup_key);
    const path = if (use_cwd) dedup_key else try a.dupe(u8, shown);
    errdefer if (!use_cwd) a.free(path);

    for (out.items) |prev| {
        const prev_key = if (use_cwd) prev.path else prev.norm;
        if (std.mem.eql(u8, prev_key, dedup_key)) {
            if (!use_cwd) a.free(dedup_key);
            a.free(path);
            a.free(norm);
            a.free(shown);
            return;
        }
    }
    if (!use_cwd) a.free(dedup_key);
    try out.append(a, .{ .shown = shown, .path = path, .norm = norm });
}

/// Build deduplicated `package.path` candidates for a slice of templates (LSP).
pub fn projectPathCandidates(
    a: Allocator,
    cwd: ?[]const u8,
    templates: []const []const u8,
    name: []const u8,
) Allocator.Error![]PathCandidate {
    const mapped = try std.mem.replaceOwned(u8, a, name, ".", "/");
    defer a.free(mapped);
    var out: std.ArrayList(PathCandidate) = .empty;
    errdefer {
        for (out.items) |c| {
            a.free(c.shown);
            a.free(c.path);
            a.free(c.norm);
        }
        out.deinit(a);
    }
    for (templates) |t| try appendProjectCandidate(a, &out, cwd, t, mapped);
    return out.toOwnedSlice(a);
}

/// Build deduplicated `package.path` candidates from a `;`-separated `package.path` string (runtime).
pub fn projectPathCandidatesFromString(
    a: Allocator,
    cwd: ?[]const u8,
    path_str: []const u8,
    name: []const u8,
) Allocator.Error![]PathCandidate {
    const mapped = try std.mem.replaceOwned(u8, a, name, ".", "/");
    defer a.free(mapped);
    var out: std.ArrayList(PathCandidate) = .empty;
    errdefer {
        for (out.items) |c| {
            a.free(c.shown);
            a.free(c.path);
            a.free(c.norm);
        }
        out.deinit(a);
    }
    var it = std.mem.splitScalar(u8, path_str, ';');
    while (it.next()) |t| try appendProjectCandidate(a, &out, cwd, t, mapped);
    return out.toOwnedSlice(a);
}

pub fn rule1InvalidReason(err: pkg_map.Rule1Error) []const u8 {
    return switch (err) {
        error.AbsolutePath => "path must be relative",
        error.Backslash => "path must not contain '\\'",
        error.Colon => "path must not contain ':'",
        error.NulByte => "path must not contain NUL",
        error.ParentSegment => "path must not contain '..'",
        error.OutOfMemory => unreachable,
    };
}

pub fn packagePathInvalidReason(err: pkg_map.PackageModulePathError) []const u8 {
    return switch (err) {
        error.AbsolutePath => "path must be relative",
        error.Backslash => "path must not contain '\\'",
        error.Colon => "path must not contain ':'",
        error.NulByte => "path must not contain NUL",
        error.ParentSegment => "path must not contain '..'",
        error.InvalidSegment => "invalid submodule path",
        error.OutOfMemory => unreachable,
    };
}

/// Shared ambiguity error message used by both runtime and LSP.
/// - `pkg_shown == null`: project `package.path` ambiguity.
/// - `pkg_shown != null and is_own_package`: ambiguity inside the caller's own package.
/// - `pkg_shown != null and !is_own_package`: ambiguity inside a dependency package.
pub fn formatAmbiguityError(
    a: Allocator,
    name: []const u8,
    shown_matches: []const []const u8,
    norm_matches: []const []const u8,
    pkg_shown: ?[]const u8,
    is_own_package: bool,
) Allocator.Error![]u8 {
    std.debug.assert(shown_matches.len >= 2 and norm_matches.len == shown_matches.len);
    if (pkg_shown) |ps| {
        if (is_own_package) {
            return std.fmt.allocPrint(
                a,
                "ambiguous module '{s}' in package '{s}': matches multiple files:\n\t{s}\n\t{s}\nuse an explicit path such as require(\"{s}\") or require(\"{s}\")",
                .{ name, ps, shown_matches[0], shown_matches[1], norm_matches[0], norm_matches[1] },
            );
        }
        return std.fmt.allocPrint(
            a,
            "ambiguous module '{s}' in package '{s}': package defines both '{s}' and '{s}'",
            .{ name, ps, shown_matches[0], shown_matches[1] },
        );
    }

    var msg: std.ArrayList(u8) = .empty;
    errdefer msg.deinit(a);
    try msg.appendSlice(a, "ambiguous module '");
    try msg.appendSlice(a, name);
    try msg.appendSlice(a, "': matches multiple files:");
    for (shown_matches) |s| {
        try msg.appendSlice(a, "\n\t");
        try msg.appendSlice(a, s);
    }
    const n0_ok = pkg_map.hasScriptExt(norm_matches[0]) and
        (if (pkg_map.validateRule1Path(norm_matches[0])) true else |_| false);
    const n1_ok = pkg_map.hasScriptExt(norm_matches[1]) and
        (if (pkg_map.validateRule1Path(norm_matches[1])) true else |_| false);
    if (n0_ok and n1_ok) {
        try msg.appendSlice(a, "\nuse an explicit path such as require(\"");
        try msg.appendSlice(a, norm_matches[0]);
        try msg.appendSlice(a, "\") or require(\"");
        try msg.appendSlice(a, norm_matches[1]);
        try msg.appendSlice(a, "\")");
    } else {
        try msg.appendSlice(a, "\nuse an explicit path (e.g. require(\"name.mah\")) or disambiguate package.path");
    }
    return msg.toOwnedSlice(a);
}

/// Whether `path` equals `dir` or lies strictly inside `dir` (POSIX `/`-separated).
pub fn dirContains(dir: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (path.len == dir.len) return true;
    return std.mem.endsWith(u8, dir, "/") or path[dir.len] == '/';
}

/// Determine which owner in `owner_roots` owns `file_path`.
/// When roots overlap (e.g. project root `/w`, path dep `/w/deps/util`, nested
/// path dep `/w/deps/util/sub`), the longest (innermost) matching root wins.
/// Returns `null` when `file_path` is not under any root.
pub fn ownerOfFile(file_path: []const u8, owner_roots: []const ?[]const u8) ?pkg_map.OwnerId {
    var best_owner: ?pkg_map.OwnerId = null;
    var best_len: usize = 0;
    for (owner_roots, 0..) |root_opt, idx| {
        const root = root_opt orelse continue;
        if (!dirContains(root, file_path)) continue;
        if (best_owner == null or root.len > best_len) {
            best_owner = @intCast(idx);
            best_len = root.len;
        }
    }
    return best_owner;
}

// ---- Abstract-probe full resolver (used by LSP and equivalence tests) --------

pub const Probe = struct {
    context: *anyopaque,
    /// Whether `path` is an existing file (on disk or as an open document).
    exists: *const fn (context: *anyopaque, path: []const u8) bool,
    /// Optional: whether `path` is an existing directory (for detecting
    /// uninstalled registry packages in the cache). When null, falls back to
    /// checking `<path>/mahina.toml` or `<path>/init.mah`.
    dir_exists: ?*const fn (context: *anyopaque, path: []const u8) bool = null,
};

pub const LockStatus = union(enum) {
    /// No dependencies, or `mahina-packages.lock` is valid and up-to-date.
    ok,
    /// Project has `[dependencies]` but `mahina-packages.lock` is missing.
    missing: []const u8,
    /// `mahina-packages.lock` does not match current manifests.
    stale: []const u8,
    /// `mahina-packages.lock` or a path dependency's `mahina.toml` failed to parse.
    invalid: []const u8,
};

pub const Request = struct {
    map: pkg_map.PackageMap = .{},
    /// Per-owner root directories indexed by `OwnerId` (POSIX `/`-separated).
    owner_roots: []const ?[]const u8 = &.{},
    /// Project lockfile status (for missing/stale lockfile diagnostics).
    lock_status: LockStatus = .ok,
    /// Project `[dependencies]` keys declared in `mahina.toml`, consulted when
    /// `lock_status != .ok` so declared dependencies get a lockfile diagnostic
    /// instead of `unresolved-require`.
    declared_deps: []const []const u8 = &.{},
    /// Caller owner (`0` = project, `>= 1` = package).
    owner: pkg_map.OwnerId = pkg_map.project_owner,
    /// Module name string passed to `require(...)`.
    name: []const u8,
    /// Working directory for project Rule 4 (`package.path`) and Rule 1 without `mahina.toml`.
    cwd: []const u8,
    /// `package.path` templates (for project Rule 4).
    package_path: []const []const u8,
    probe: Probe,
};

pub const ResolvedFile = struct {
    /// Disk / overlay path (POSIX `/`-separated).
    path: []const u8,
    /// Shown name matching runtime (`<shown_prefix>/<rel>` for packages, or candidate path).
    shown: []const u8,
    /// Owner of the resolved module.
    owner: pkg_map.OwnerId,
};

pub const Ambiguous = struct {
    matches: []const []const u8,
    norms: []const []const u8,
    pkg_shown: ?[]const u8,
    is_own_package: bool,
};

pub const UninstalledDep = struct {
    dep_key: []const u8,
    pkg_shown: []const u8,
};

pub const LockfileProblem = struct {
    dep_key: []const u8,
    kind: enum { missing, stale, invalid },
    detail: []const u8,
};

pub const Missing = struct {
    tried: []const []const u8,
    pkg_shown: ?[]const u8,
};

pub const Resolution = union(enum) {
    builtin,
    file: ResolvedFile,
    ambiguous: Ambiguous,
    invalid_path: []const u8,
    uninstalled_dep: UninstalledDep,
    lockfile_problem: LockfileProblem,
    missing: Missing,
};

fn joinPosix(a: Allocator, base: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, base, ".")) return a.dupe(u8, rel);
    return std.fs.path.resolveAllocPosix(a, &.{ base, rel });
}

fn rootExists(a: Allocator, probe: Probe, root: []const u8) Allocator.Error!bool {
    if (probe.dir_exists) |f| return f(probe.context, root);
    const p_toml = try joinPosix(a, root, "mahina.toml");
    if (probe.exists(probe.context, p_toml)) return true;
    const p_init = try joinPosix(a, root, "init.mah");
    return probe.exists(probe.context, p_init);
}

fn containsSlice(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Resolve `req.name` for `req.owner` using the exact §5.2 rule order and
/// ambiguity semantics. Allocations live in `a` (typically a per-request arena).
pub fn resolve(a: Allocator, req: Request) Allocator.Error!Resolution {
    // When the lockfile is missing/stale/invalid, `req.map` has no dependency
    // edges for owner 0; check declared project dependencies right where Rule 3
    // sits (after Rule 1 and Rule 2, before Rule 4).
    const decision = classify(req.map, req.owner, req.name);
    switch (decision) {
        .rule1 => {
            pkg_map.validateRule1Path(req.name) catch |e| {
                return .{ .invalid_path = rule1InvalidReason(e) };
            };
            if (req.owner == pkg_map.project_owner) {
                const use_proj_root = req.map.has_project_root and
                    req.owner_roots.len > 0 and req.owner_roots[0] != null;
                const rel = if (use_proj_root)
                    pkg_map.validateAndNormalizeRule1Path(a, req.name) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return .{ .invalid_path = rule1InvalidReason(e) },
                    }
                else
                    req.name;
                const base = if (use_proj_root) req.owner_roots[0].? else req.cwd;
                const full = try joinPosix(a, base, rel);
                if (req.probe.exists(req.probe.context, full)) {
                    return .{ .file = .{ .path = full, .shown = try a.dupe(u8, req.name), .owner = pkg_map.project_owner } };
                }
                const tried = try a.alloc([]const u8, 1);
                tried[0] = try a.dupe(u8, req.name);
                return .{ .missing = .{ .tried = tried, .pkg_shown = null } };
            }

            const o = req.map.getOwner(req.owner) orelse return .{ .invalid_path = "invalid package owner" };
            const norm_rel = pkg_map.validateAndNormalizeRule1Path(a, req.name) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .invalid_path = rule1InvalidReason(e) },
            };
            const shown = try std.fmt.allocPrint(a, "{s}/{s}", .{ o.shown_prefix, norm_rel });
            const root = if (req.owner < req.owner_roots.len) req.owner_roots[req.owner] else null;
            if (root) |r| {
                const full = try joinPosix(a, r, norm_rel);
                if (req.probe.exists(req.probe.context, full)) {
                    return .{ .file = .{ .path = full, .shown = shown, .owner = req.owner } };
                }
            }
            const tried = try a.alloc([]const u8, 1);
            tried[0] = shown;
            return .{ .missing = .{ .tried = tried, .pkg_shown = o.shown_prefix } };
        },
        .builtin => return .builtin,
        .dependency => |dep| {
            return resolveInPackage(a, req, dep.target_owner, dep.dep_key, dep.tail, false);
        },
        .project_search => {
            if (req.lock_status != .ok and req.declared_deps.len > 0) {
                const dot = std.mem.indexOfScalar(u8, req.name, '.');
                const prefix = if (dot) |d| req.name[0..d] else req.name;
                if (containsSlice(req.declared_deps, prefix)) {
                    return switch (req.lock_status) {
                        .ok => unreachable,
                        .missing => |d| .{ .lockfile_problem = .{ .dep_key = prefix, .kind = .missing, .detail = d } },
                        .stale => |d| .{ .lockfile_problem = .{ .dep_key = prefix, .kind = .stale, .detail = d } },
                        .invalid => |d| .{ .lockfile_problem = .{ .dep_key = prefix, .kind = .invalid, .detail = d } },
                    };
                }
            }
            const cands = try projectPathCandidates(a, req.cwd, req.package_path, req.name);
            var matched_paths: std.ArrayList([]const u8) = .empty;
            var matched_shown: std.ArrayList([]const u8) = .empty;
            var matched_norms: std.ArrayList([]const u8) = .empty;
            var tried: std.ArrayList([]const u8) = .empty;
            for (cands) |c| {
                try tried.append(a, c.path);
                if (req.probe.exists(req.probe.context, c.path)) {
                    try matched_paths.append(a, c.path);
                    try matched_shown.append(a, c.shown);
                    try matched_norms.append(a, c.norm);
                }
            }
            if (matched_paths.items.len == 0) {
                return .{ .missing = .{ .tried = tried.items, .pkg_shown = null } };
            }
            if (matched_paths.items.len == 1) {
                return .{ .file = .{
                    .path = matched_paths.items[0],
                    .shown = matched_shown.items[0],
                    .owner = pkg_map.project_owner,
                } };
            }
            return .{ .ambiguous = .{
                .matches = matched_paths.items,
                .norms = matched_norms.items,
                .pkg_shown = null,
                .is_own_package = false,
            } };
        },
        .package_own => {
            return resolveInPackage(a, req, req.owner, "", req.name, true);
        },
    }
}

fn resolveInPackage(
    a: Allocator,
    req: Request,
    target_owner: pkg_map.OwnerId,
    dep_key: []const u8,
    tail: ?[]const u8,
    is_own_package: bool,
) Allocator.Error!Resolution {
    const target = req.map.getOwner(target_owner) orelse return .{ .invalid_path = "invalid package owner" };
    const root_opt = if (target_owner < req.owner_roots.len) req.owner_roots[target_owner] else null;

    if (!is_own_package and target.kind == .registry) {
        if (root_opt == null or !try rootExists(a, req.probe, root_opt.?)) {
            return .{ .uninstalled_dep = .{ .dep_key = dep_key, .pkg_shown = target.shown_prefix } };
        }
    }

    const cands = packageCandidates(a, tail) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid_path = packagePathInvalidReason(e) },
    };
    const rels = cands.slice();

    var tried = try a.alloc([]const u8, rels.len);
    var matched_paths: [2][]const u8 = undefined;
    var matched_shown: [2][]const u8 = undefined;
    var matched_rels: [2][]const u8 = undefined;
    var n_matched: usize = 0;

    for (rels, 0..) |rel, i| {
        const shown = try std.fmt.allocPrint(a, "{s}/{s}", .{ target.shown_prefix, rel });
        tried[i] = shown;
        if (root_opt) |r| {
            const full = try joinPosix(a, r, rel);
            if (req.probe.exists(req.probe.context, full)) {
                matched_paths[n_matched] = full;
                matched_shown[n_matched] = shown;
                matched_rels[n_matched] = rel;
                n_matched += 1;
            }
        }
    }

    if (n_matched == 0) {
        return .{ .missing = .{ .tried = tried, .pkg_shown = target.shown_prefix } };
    }
    if (n_matched == 1) {
        return .{ .file = .{
            .path = matched_paths[0],
            .shown = matched_shown[0],
            .owner = target_owner,
        } };
    }
    const ms = try a.alloc([]const u8, n_matched);
    const ns = try a.alloc([]const u8, n_matched);
    @memcpy(ms, matched_shown[0..n_matched]);
    @memcpy(ns, matched_rels[0..n_matched]);
    return .{ .ambiguous = .{
        .matches = ms,
        .norms = ns,
        .pkg_shown = target.shown_prefix,
        .is_own_package = is_own_package,
    } };
}

// ---- Tests -------------------------------------------------------------------

const testing = std.testing;

test "pkg_resolve: originCacheDirName and packageCacheDir" {
    const gpa = testing.allocator;
    const d1 = try originCacheDirName(gpa, "https://gothab.io");
    defer gpa.free(d1);
    try testing.expectEqualStrings("https_gothab.io", d1);

    const d2 = try originCacheDirName(gpa, "https://git.acme.dev:8443");
    defer gpa.free(d2);
    try testing.expectEqualStrings("https_git.acme.dev_8443", d2);

    const d3 = try originCacheDirName(gpa, "http://[::1]:8080");
    defer gpa.free(d3);
    try testing.expectEqualStrings("http_[__1]_8080", d3);

    const p = try packageCacheDir(gpa, "/home/u/.cache/mahina/packages", "https://gothab.io", "serialexp", "csv", "2.1.0", "abcd");
    defer gpa.free(p);
    try testing.expectEqualStrings("/home/u/.cache/mahina/packages/https_gothab.io/serialexp/csv/2.1.0-abcd", p);
}

test "pkg_resolve: ownerOfFile picks innermost root across overlapping path deps and cache" {
    const roots = [_]?[]const u8{
        "/proj",
        "/util",
        "/util/sub",
        "/cache/https_gothab.io/acme/csv/1.0.0-abc",
    };
    try testing.expectEqual(@as(?pkg_map.OwnerId, 0), ownerOfFile("/proj/main.mah", &roots));
    try testing.expectEqual(@as(?pkg_map.OwnerId, 1), ownerOfFile("/util/init.mah", &roots));
    try testing.expectEqual(@as(?pkg_map.OwnerId, 2), ownerOfFile("/util/sub/init.mah", &roots));
    try testing.expectEqual(@as(?pkg_map.OwnerId, 3), ownerOfFile("/cache/https_gothab.io/acme/csv/1.0.0-abc/write.mah", &roots));
    // Sibling prefix "/proj2/a.mah" must not match "/proj".
    try testing.expectEqual(@as(?pkg_map.OwnerId, null), ownerOfFile("/proj2/a.mah", &roots));
}
