//! Package management CLI commands (doc 92 §8):
//!   mahina install [--locked]
//!   mahina add <spec> [--as <name>]
//!   mahina remove <name>
//!   mahina update [name]
//!   mahina show <name>
//!   mahina cache verify | clean
//!   mahina publish [--check]
//!
//! CLI-only module (never imported by `src/root.zig`, `libmahina`, or `wasm`).
//! Network I/O stays confined to `pkg_http.zig` via `pkg_registry.zig` (Rule Z-2).

const std = @import("std");
const builtin = @import("builtin");
const mahina = @import("mahina");
const pkg_http = @import("pkg_http.zig");
const pkg_registry = @import("pkg_registry.zig");
const pkg_pack = @import("pkg_pack.zig");

const pkg = mahina.pkg;
const manifest = pkg.manifest;
const manifest_edit = pkg.manifest_edit;
const lockfile = pkg.lockfile;
const select = pkg.select;
const cache = pkg.cache;
const credentials = pkg.credentials;
const ver = pkg.version;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

/// Maximum manifest / lockfile size read from disk (32 MiB — easily fits 1,000+ packages).
const max_metadata_bytes: usize = 32 * 1024 * 1024;

pub fn isSubcommand(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "install") or
        std.mem.eql(u8, arg, "add") or
        std.mem.eql(u8, arg, "remove") or
        std.mem.eql(u8, arg, "update") or
        std.mem.eql(u8, arg, "show") or
        std.mem.eql(u8, arg, "cache") or
        std.mem.eql(u8, arg, "publish");
}

pub const RunContext = struct {
    gpa: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    /// Working directory (defaults to process cwd when null).
    cwd: ?[]const u8 = null,
    /// Optional ancestor stop directory for `mahina.toml` discovery (tests).
    stop_dir: ?[]const u8 = null,
    /// Shared §7 package cache root (`$XDG_CACHE_HOME/mahina/packages`).
    pkg_cache_root: ?[]const u8 = null,
    /// Registry NDJSON/ETag index cache root (`$XDG_CACHE_HOME/mahina/indexes`).
    index_cache_root: ?[]const u8 = null,
    /// Per-project exclusive lock directory (`$XDG_CACHE_HOME/mahina/locks`).
    lock_dir_root: ?[]const u8 = null,
    /// Override running mahina version for tests (defaults to `mahina.version`).
    current_mahina_override: ?[]const u8 = null,
    /// Override credentials store for tests (defaults to `credentials.Store.load`).
    creds_override: ?*const credentials.Store = null,
    http_opts: pkg_http.InitOptions = .{},
    origin_rewrite: ?pkg_registry.OriginRewrite = null,
    stats: ?*pkg_registry.FetchStats = null,
    timeout_ms: u64 = 30_000,
    max_workers: usize = pkg_registry.max_concurrency,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
};

const install_usage =
    \\usage: mahina install [--locked]
    \\
    \\Make the shared package cache match mahina-packages.lock. If the lockfile is
    \\missing or stale relative to mahina.toml (and path dependencies), resolve
    \\versions and write a fresh lockfile — unless --locked is given.
    \\
;

const add_usage =
    \\usage: mahina add <spec> [--as <name>]
    \\
    \\Add a dependency to mahina.toml, resolve, download, and update the lockfile.
    \\  <spec>  csv | std/csv | namespace/name[@version] | path:../dir
    \\  --as    short name to use in [dependencies] and require()
    \\
;

const remove_usage =
    \\usage: mahina remove <name>
    \\
    \\Remove a dependency from mahina.toml and update mahina-packages.lock.
    \\
;

const update_usage =
    \\usage: mahina update [name]
    \\
    \\Raise the project's direct registry dependencies (or only <name>) to the
    \\newest non-yanked release on their compatibility line, then install.
    \\
;

const show_usage =
    \\usage: mahina show <name>
    \\
    \\Show a package's version, who needs it, and its folder on disk (offline).
    \\
;

const cache_usage =
    \\usage: mahina cache <verify|clean>
    \\
    \\  verify  compare every unpacked package in the cache against its kept archive
    \\  clean   remove packages unused for 90 days and stale temporary staging files
    \\
;

const publish_usage =
    \\usage: mahina publish [--check]
    \\
    \\Validate and pack the current package into a deterministic .tar.gz archive,
    \\and upload it to its registry using a CI job credential (trusted publishing).
    \\
    \\  --check  run all local checks and print what would be packed, without uploading
    \\
;

pub fn run(ctx: *const RunContext, subcmd: []const u8, args: []const []const u8) u8 {
    if (std.mem.eql(u8, subcmd, "install")) return cmdInstall(ctx, args);
    if (std.mem.eql(u8, subcmd, "add")) return cmdAdd(ctx, args);
    if (std.mem.eql(u8, subcmd, "remove")) return cmdRemove(ctx, args);
    if (std.mem.eql(u8, subcmd, "update")) return cmdUpdate(ctx, args);
    if (std.mem.eql(u8, subcmd, "show")) return cmdShow(ctx, args);
    if (std.mem.eql(u8, subcmd, "cache")) return cmdCache(ctx, args);
    if (std.mem.eql(u8, subcmd, "publish")) return cmdPublish(ctx, args);
    eprint(ctx, "mahina: unknown package command '{s}'\n", .{subcmd});
    return 2;
}

// ---------------------------------------------------------------------------
// Output helpers
// ---------------------------------------------------------------------------

fn print(ctx: *const RunContext, comptime fmt: []const u8, args: anytype) void {
    ctx.stdout.print(fmt, args) catch {};
}

fn eprint(ctx: *const RunContext, comptime fmt: []const u8, args: anytype) void {
    ctx.stderr.print(fmt, args) catch {};
}

fn currentMahinaVersion(ctx: *const RunContext) ver.Version {
    const raw = ctx.current_mahina_override orelse mahina.version;
    return ver.parse(raw) orelse .{ .major = 0, .minor = 2, .patch = 0 };
}

fn requirePkgCacheRoot(ctx: *const RunContext, cmd_name: []const u8) ?[]const u8 {
    if (ctx.pkg_cache_root) |p| return p;
    eprint(ctx, "mahina {s}: error: cannot determine cache directory (set XDG_CACHE_HOME or HOME)\n", .{cmd_name});
    return null;
}

fn loadCreds(ctx: *const RunContext, cmd_name: []const u8, owned_out: *?credentials.Store) ?*const credentials.Store {
    if (ctx.creds_override) |c| return c;
    const loaded = credentials.Store.load(ctx.gpa, ctx.io, ctx.environ_map) catch |err| {
        eprint(ctx, "mahina {s}: error loading credentials: {s}\n", .{ cmd_name, @errorName(err) });
        return null;
    };
    owned_out.* = loaded;
    return &owned_out.*.?;
}

// ---------------------------------------------------------------------------
// Project discovery, locking, and atomic file replacement
// ---------------------------------------------------------------------------

const FoundProject = struct {
    root: []u8,
    manifest_path: []u8,
    lock_path: []u8,

    fn deinit(self: *FoundProject, gpa: Allocator) void {
        gpa.free(self.root);
        gpa.free(self.manifest_path);
        gpa.free(self.lock_path);
    }
};

fn discoverProject(ctx: *const RunContext, cmd_name: []const u8) ?FoundProject {
    const gpa = ctx.gpa;
    const owned_cwd: ?[:0]u8 = if (ctx.cwd == null)
        std.process.currentPathAlloc(ctx.io, gpa) catch |err| {
            eprint(ctx, "mahina {s}: error: cannot determine current directory: {s}\n", .{ cmd_name, @errorName(err) });
            return null;
        }
    else
        null;
    defer if (owned_cwd) |c| gpa.free(c);

    const start_dir = ctx.cwd orelse owned_cwd.?;
    const resolved_start = std.fs.path.resolveAlloc(gpa, &.{start_dir}) catch {
        eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
        return null;
    };
    defer gpa.free(resolved_start);

    const stop_resolved: ?[]u8 = if (ctx.stop_dir) |sd|
        std.fs.path.resolveAlloc(gpa, &.{sd}) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            return null;
        }
    else
        null;
    defer if (stop_resolved) |sr| gpa.free(sr);

    var cur: []const u8 = resolved_start;
    while (true) {
        const candidate = std.fs.path.join(gpa, &.{ cur, "mahina.toml" }) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            return null;
        };
        if (Dir.cwd().statFile(ctx.io, candidate, .{})) |st| {
            if (st.kind != .directory) {
                const root = gpa.dupe(u8, cur) catch {
                    gpa.free(candidate);
                    eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                    return null;
                };
                const lock_path = std.fs.path.join(gpa, &.{ cur, lockfile.file_name }) catch {
                    gpa.free(candidate);
                    gpa.free(root);
                    eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                    return null;
                };
                return .{
                    .root = root,
                    .manifest_path = candidate,
                    .lock_path = lock_path,
                };
            }
        } else |_| {}
        gpa.free(candidate);

        if (stop_resolved) |sr| {
            if (std.mem.eql(u8, cur, sr)) break;
        }
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }

    eprint(ctx, "mahina {s}: error: mahina.toml not found in '{s}' or any parent directory\n", .{ cmd_name, resolved_start });
    return null;
}

/// Exclusive per-project lock held across mutating commands (doc 92 §8).
/// Placed in `<lock_dir>/<sha256(realpath(project_root))>.lock` so atomic
/// renames of `mahina.toml` / `mahina-packages.lock` never invalidate it and
/// no untracked file is dropped into the project tree.
const ProjectLock = struct {
    io: Io,
    file: File,

    fn acquire(ctx: *const RunContext, cmd_name: []const u8, project_root: []const u8) ?ProjectLock {
        const gpa = ctx.gpa;
        var owned_lock_dir: ?[]u8 = null;
        defer if (owned_lock_dir) |d| gpa.free(d);

        const lock_dir: []const u8 = if (ctx.lock_dir_root) |ld|
            ld
        else if (ctx.pkg_cache_root) |pc| blk: {
            const parent = std.fs.path.dirname(pc) orelse pc;
            owned_lock_dir = std.fs.path.join(gpa, &.{ parent, "locks" }) catch {
                eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                return null;
            };
            break :blk owned_lock_dir.?;
        } else {
            eprint(ctx, "mahina {s}: error: cannot determine lock directory\n", .{cmd_name});
            return null;
        };

        _ = Dir.cwd().createDirPathStatus(ctx.io, lock_dir, cache.privateDirPerms()) catch |err| {
            eprint(ctx, "mahina {s}: error: cannot create lock directory '{s}': {s}\n", .{ cmd_name, lock_dir, @errorName(err) });
            return null;
        };
        cache.setPathPermissions(Dir.cwd(), ctx.io, lock_dir, cache.privateDirPerms()) catch {};

        const real_root: ?[:0]u8 = Dir.cwd().realPathFileAlloc(ctx.io, project_root, gpa) catch null;
        defer if (real_root) |r| gpa.free(r);
        const key_bytes = if (real_root) |r| r[0..r.len] else project_root;
        const hash = cache.sha256HexBytes(key_bytes);

        const lock_file_path = std.fmt.allocPrint(gpa, "{s}/{s}.lock", .{ lock_dir, &hash }) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            return null;
        };
        defer gpa.free(lock_file_path);

        const f = Dir.cwd().createFile(ctx.io, lock_file_path, .{
            .truncate = false,
            .permissions = cache.writableFilePerms(),
        }) catch |err| {
            eprint(ctx, "mahina {s}: error: cannot open project lock '{s}': {s}\n", .{ cmd_name, lock_file_path, @errorName(err) });
            return null;
        };
        f.lock(ctx.io, .exclusive) catch |err| {
            f.close(ctx.io);
            eprint(ctx, "mahina {s}: error: cannot lock project: {s}\n", .{ cmd_name, @errorName(err) });
            return null;
        };
        return .{ .io = ctx.io, .file = f };
    }

    fn release(self: *ProjectLock) void {
        self.file.unlock(self.io);
        self.file.close(self.io);
        self.* = undefined;
    }
};

/// Atomically replace `target_path` by writing to a sibling temp file, syncing,
/// and renaming over `target_path` (doc 92 §8).
fn writeFileAtomic(gpa: Allocator, io: Io, target_path: []const u8, content: []const u8) !void {
    const dir_path = std.fs.path.dirname(target_path) orelse ".";
    const base_name = std.fs.path.basename(target_path);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const nonce = std.fmt.bytesToHex(rand_bytes, .lower);

    const tmp_path = try std.fmt.allocPrint(gpa, "{s}/.{s}.tmp-{s}", .{ dir_path, base_name, &nonce });
    defer gpa.free(tmp_path);

    var committed = false;
    errdefer if (!committed) Dir.cwd().deleteFile(io, tmp_path) catch {};

    {
        const f = try Dir.cwd().createFile(io, tmp_path, .{
            .truncate = true,
            .exclusive = true,
            .permissions = .default_file,
        });
        defer f.close(io);
        try f.writeStreamingAll(io, content);
        f.sync(io) catch {};
    }

    try Dir.cwd().rename(tmp_path, Dir.cwd(), target_path, io);
    committed = true;
}

// ---------------------------------------------------------------------------
// Path dependency collection (shared by install / add / remove / update / show)
// ---------------------------------------------------------------------------

const CollectedPathDeps = struct {
    gpa: Allocator,
    owned_entries: std.ArrayList(OwnedEntry) = .empty,
    select_inputs: []select.PathDepInput = &.{},
    lock_inputs: []lockfile.PathManifestInputs = &.{},

    const OwnedEntry = struct {
        rel: []u8,
        parsed: ?manifest.OwnedParsed,
    };

    fn deinit(self: *CollectedPathDeps) void {
        if (self.select_inputs.len > 0) self.gpa.free(self.select_inputs);
        if (self.lock_inputs.len > 0) self.gpa.free(self.lock_inputs);
        for (self.owned_entries.items) |*e| {
            self.gpa.free(e.rel);
            if (e.parsed) |*p| p.deinit();
        }
        self.owned_entries.deinit(self.gpa);
    }
};

fn collectPathDeps(
    ctx: *const RunContext,
    cmd_name: []const u8,
    project_root: []const u8,
    proj_manifest: manifest.Manifest,
) ?CollectedPathDeps {
    const gpa = ctx.gpa;
    var out: CollectedPathDeps = .{ .gpa = gpa };
    errdefer out.deinit();

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);

    var queue: std.ArrayList([]u8) = .empty;
    defer {
        for (queue.items) |q| gpa.free(q);
        queue.deinit(gpa);
    }

    for (proj_manifest.dependencies) |dep| {
        switch (dep.spec) {
            .path => |p| {
                const norm = manifest.normalizeRelativePath(gpa, p) catch |err| {
                    eprint(ctx, "mahina {s}: error: invalid path dependency 'path:{s}': {s}\n", .{ cmd_name, p, @errorName(err) });
                    out.deinit();
                    return null;
                };
                if (!seen.contains(norm)) {
                    queue.append(gpa, norm) catch {
                        gpa.free(norm);
                        eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                        out.deinit();
                        return null;
                    };
                    seen.put(gpa, norm, {}) catch {
                        eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                        out.deinit();
                        return null;
                    };
                } else {
                    gpa.free(norm);
                }
            },
            .registry => {},
        }
    }

    var q_idx: usize = 0;
    while (q_idx < queue.items.len) : (q_idx += 1) {
        const rel = queue.items[q_idx];
        const dep_dir = std.fs.path.resolveAlloc(gpa, &.{ project_root, rel }) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            out.deinit();
            return null;
        };
        defer gpa.free(dep_dir);

        const dir_st = Dir.cwd().statFile(ctx.io, dep_dir, .{}) catch {
            eprint(ctx, "mahina {s}: error: path dependency 'path:{s}' not found at '{s}'\n", .{ cmd_name, rel, dep_dir });
            out.deinit();
            return null;
        };
        if (dir_st.kind != .directory) {
            eprint(ctx, "mahina {s}: error: path dependency 'path:{s}' at '{s}' is not a directory\n", .{ cmd_name, rel, dep_dir });
            out.deinit();
            return null;
        }

        const dep_toml = std.fs.path.join(gpa, &.{ dep_dir, "mahina.toml" }) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            out.deinit();
            return null;
        };
        defer gpa.free(dep_toml);

        var dep_parsed: ?manifest.OwnedParsed = null;
        errdefer if (dep_parsed) |*p| p.deinit();

        if (Dir.cwd().readFileAlloc(ctx.io, dep_toml, gpa, .limited(max_metadata_bytes))) |bytes| {
            defer gpa.free(bytes);
            var parsed = manifest.parseOwned(gpa, bytes, .project) catch {
                eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                out.deinit();
                return null;
            };
            switch (parsed.result) {
                .ok => dep_parsed = parsed,
                .failed => |f| {
                    defer parsed.deinit();
                    eprint(ctx, "mahina {s}: {s}:{d}:{d}: {s}\n", .{ cmd_name, dep_toml, f.line, f.column, f.message });
                    out.deinit();
                    return null;
                },
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                eprint(ctx, "mahina {s}: error: cannot read '{s}': {s}\n", .{ cmd_name, dep_toml, @errorName(err) });
                out.deinit();
                return null;
            },
        }

        if (dep_parsed) |dp| {
            for (dp.result.ok.dependencies) |sub_dep| {
                switch (sub_dep.spec) {
                    .path => |sub_p| {
                        const rebased = manifest.rebaseRelativePath(gpa, rel, sub_p) catch |err| {
                            eprint(ctx, "mahina {s}: {s}: invalid path dependency 'path:{s}': {s}\n", .{ cmd_name, dep_toml, sub_p, @errorName(err) });
                            if (dep_parsed) |*p| p.deinit();
                            out.deinit();
                            return null;
                        };
                        if (std.mem.eql(u8, rebased, rel)) {
                            gpa.free(rebased);
                            eprint(ctx, "mahina {s}: {s}: path dependency 'path:{s}' points to itself\n", .{ cmd_name, dep_toml, sub_p });
                            if (dep_parsed) |*p| p.deinit();
                            out.deinit();
                            return null;
                        }
                        if (!seen.contains(rebased)) {
                            queue.append(gpa, rebased) catch {
                                gpa.free(rebased);
                                if (dep_parsed) |*p| p.deinit();
                                eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                                out.deinit();
                                return null;
                            };
                            seen.put(gpa, rebased, {}) catch {
                                if (dep_parsed) |*p| p.deinit();
                                eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                                out.deinit();
                                return null;
                            };
                        } else {
                            gpa.free(rebased);
                        }
                    },
                    .registry => {},
                }
            }
        }

        const rel_dup = gpa.dupe(u8, rel) catch {
            if (dep_parsed) |*p| p.deinit();
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            out.deinit();
            return null;
        };
        out.owned_entries.append(gpa, .{
            .rel = rel_dup,
            .parsed = dep_parsed,
        }) catch {
            gpa.free(rel_dup);
            if (dep_parsed) |*p| p.deinit();
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            out.deinit();
            return null;
        };
        dep_parsed = null;
    }

    const n = out.owned_entries.items.len;
    if (n > 0) {
        out.select_inputs = gpa.alloc(select.PathDepInput, n) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            out.deinit();
            return null;
        };
        out.lock_inputs = gpa.alloc(lockfile.PathManifestInputs, n) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            out.deinit();
            return null;
        };
        for (out.owned_entries.items, 0..) |entry, i| {
            if (entry.parsed) |p| {
                const m = p.result.ok;
                out.select_inputs[i] = .{
                    .path = entry.rel,
                    .dependencies = m.dependencies,
                    .registries = m.registries,
                    .mahina = if (m.package) |pi| pi.mahina else null,
                };
                out.lock_inputs[i] = .{
                    .path = entry.rel,
                    .inputs = .{
                        .dependencies = m.dependencies,
                        .registries = m.registries,
                    },
                };
            } else {
                out.select_inputs[i] = .{ .path = entry.rel };
                out.lock_inputs[i] = .{ .path = entry.rel, .inputs = .{} };
            }
        }
    }

    return out;
}

// ---------------------------------------------------------------------------
// Shared selection + verification + download helper
// ---------------------------------------------------------------------------

fn reportMahinaMismatch(
    ctx: *const RunContext,
    cmd_name: []const u8,
    mm: select.MahinaMismatch,
    current: ver.Version,
) void {
    const cur_s = current.formatAlloc(ctx.gpa) catch "?";
    defer if (!std.mem.eql(u8, cur_s, "?")) ctx.gpa.free(cur_s);
    const req_s = mm.required_mahina.formatAlloc(ctx.gpa) catch "?";
    defer if (!std.mem.eql(u8, req_s, "?")) ctx.gpa.free(req_s);

    switch (mm.source) {
        .project => eprint(
            ctx,
            "mahina {s}: error: project requires mahina >= {s}, but this is mahina {s}\n",
            .{ cmd_name, req_s, cur_s },
        ),
        .path => |p| eprint(
            ctx,
            "mahina {s}: error: path dependency 'path:{s}' requires mahina >= {s}, but this is mahina {s}\n",
            .{ cmd_name, p, req_s, cur_s },
        ),
        .registry => |r| {
            const v_s = r.version.formatAlloc(ctx.gpa) catch "?";
            defer if (!std.mem.eql(u8, v_s, "?")) ctx.gpa.free(v_s);
            eprint(
                ctx,
                "mahina {s}: error: package '{s}/{s}@{s}' requires mahina >= {s}, but this is mahina {s}\n",
                .{ cmd_name, r.id.namespace, r.id.name, v_s, req_s, cur_s },
            );
        },
    }
}

fn checkLockfileMahinaVersion(
    ctx: *const RunContext,
    cmd_name: []const u8,
    proj_manifest: manifest.Manifest,
    path_deps: []const select.PathDepInput,
    lf: lockfile.Lockfile,
    current: ver.Version,
) bool {
    if (proj_manifest.package) |pi| {
        if (pi.mahina) |req| {
            if (ver.Version.order(current, req) == .lt) {
                reportMahinaMismatch(ctx, cmd_name, .{ .source = .project, .required_mahina = req }, current);
                return false;
            }
        }
    }
    for (lf.entries) |e| {
        switch (e) {
            .registry => |r| {
                if (ver.Version.order(current, r.mahina) == .lt) {
                    reportMahinaMismatch(ctx, cmd_name, .{
                        .source = .{ .registry = .{ .id = r.id, .version = r.version } },
                        .required_mahina = r.mahina,
                    }, current);
                    return false;
                }
            },
            .path => {},
        }
    }
    for (path_deps) |p| {
        if (p.mahina) |req| {
            if (ver.Version.order(current, req) == .lt) {
                reportMahinaMismatch(ctx, cmd_name, .{ .source = .{ .path = p.path }, .required_mahina = req }, current);
                return false;
            }
        }
    }
    return true;
}

/// Resolve `proj_manifest`, check `mahina` version, download every chosen
/// registry package into the §7 cache, and return the serialized canonical
/// `mahina-packages.lock` bytes (caller owns). Returns null on error (already
/// printed to stderr).
fn resolveDownloadAndFormatLock(
    ctx: *const RunContext,
    cmd_name: []const u8,
    project_root: []const u8,
    proj_manifest: manifest.Manifest,
    existing_lock: ?lockfile.Lockfile,
    reg: *pkg_registry.Registry,
) ?[]u8 {
    const gpa = ctx.gpa;
    var path_deps = collectPathDeps(ctx, cmd_name, project_root, proj_manifest) orelse return null;
    defer path_deps.deinit();

    const inputs_hash = lockfile.computeInputsHash(
        gpa,
        .{ .dependencies = proj_manifest.dependencies, .registries = proj_manifest.registries },
        path_deps.lock_inputs,
    ) catch |err| {
        eprint(ctx, "mahina {s}: error computing lockfile inputs hash: {s}\n", .{ cmd_name, @errorName(err) });
        return null;
    };

    var locked_versions: []select.LockedVersion = &.{};
    defer if (locked_versions.len > 0) gpa.free(locked_versions);
    if (existing_lock) |lf| {
        locked_versions = select.lockedFromLockfile(gpa, lf) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            return null;
        };
    }

    var sel = select.selectOwned(
        gpa,
        .{
            .dependencies = proj_manifest.dependencies,
            .registries = proj_manifest.registries,
            .mahina = if (proj_manifest.package) |pi| pi.mahina else null,
        },
        reg.indexProvider(),
        .{
            .path_deps = path_deps.select_inputs,
            .locked = locked_versions,
        },
    ) catch {
        eprint(ctx, "mahina {s}: out of memory during version selection\n", .{cmd_name});
        return null;
    };
    defer sel.deinit();

    const graph = switch (sel.result) {
        .ok => |g| g,
        .err => |se| {
            eprint(ctx, "mahina {s}: error: {s}\n", .{ cmd_name, se.message });
            return null;
        },
    };

    const cur_mahina = currentMahinaVersion(ctx);
    if (select.checkMahinaVersion(graph, cur_mahina)) |mm| {
        reportMahinaMismatch(ctx, cmd_name, mm, cur_mahina);
        return null;
    }

    // Download & install every chosen registry package before touching any project file.
    if (graph.packages.len > 0) {
        var ver_strs: std.ArrayList([]u8) = .empty;
        defer {
            for (ver_strs.items) |s| gpa.free(s);
            ver_strs.deinit(gpa);
        }
        const keys = gpa.alloc(cache.PackageKey, graph.packages.len) catch {
            eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
            return null;
        };
        defer gpa.free(keys);

        for (graph.packages, 0..) |p, i| {
            const vs = p.version.formatAlloc(gpa) catch {
                eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                return null;
            };
            ver_strs.append(gpa, vs) catch {
                gpa.free(vs);
                eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
                return null;
            };
            keys[i] = .{
                .origin = p.registry,
                .namespace = p.id.namespace,
                .name = p.id.name,
                .version = vs,
                .sha256 = p.sha256,
            };
        }

        reg.downloadAndInstallAll(keys) catch |err| {
            eprint(ctx, "mahina {s}: error downloading packages: {s}\n", .{ cmd_name, @errorName(err) });
            return null;
        };
    }

    const entries = graph.toLockfileEntries(gpa) catch {
        eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
        return null;
    };
    defer gpa.free(entries);

    const formatted = lockfile.write(gpa, .{
        .inputs = inputs_hash,
        .entries = entries,
    }) catch {
        eprint(ctx, "mahina {s}: out of memory\n", .{cmd_name});
        return null;
    };
    return formatted;
}

fn readOptionalExistingLock(gpa: Allocator, io: Io, lock_path: []const u8) ?lockfile.OwnedParsed {
    const bytes = Dir.cwd().readFileAlloc(io, lock_path, gpa, .limited(max_metadata_bytes)) catch return null;
    defer gpa.free(bytes);
    var parsed = lockfile.parseOwned(gpa, bytes) catch return null;
    if (parsed.result == .failed) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

// ---------------------------------------------------------------------------
// 1. mahina install [--locked]
// ---------------------------------------------------------------------------

fn cmdInstall(ctx: *const RunContext, args: []const []const u8) u8 {
    var locked = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            print(ctx, "{s}", .{install_usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--locked")) {
            locked = true;
        } else {
            eprint(ctx, "mahina install: error: unknown argument '{s}'\n{s}", .{ arg, install_usage });
            return 2;
        }
    }

    const pkg_cache_root = requirePkgCacheRoot(ctx, "install") orelse return 1;
    var proj = discoverProject(ctx, "install") orelse return 1;
    defer proj.deinit(ctx.gpa);

    var plock = ProjectLock.acquire(ctx, "install", proj.root) orelse return 1;
    defer plock.release();

    const gpa = ctx.gpa;
    const m_bytes = Dir.cwd().readFileAlloc(ctx.io, proj.manifest_path, gpa, .limited(max_metadata_bytes)) catch |err| {
        eprint(ctx, "mahina install: error reading '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
        return 1;
    };
    defer gpa.free(m_bytes);

    var m_parsed = manifest.parseOwned(gpa, m_bytes, .project) catch {
        eprint(ctx, "mahina install: out of memory\n", .{});
        return 1;
    };
    defer m_parsed.deinit();
    const proj_manifest = switch (m_parsed.result) {
        .ok => |m| m,
        .failed => |f| {
            eprint(ctx, "mahina install: {s}:{d}:{d}: {s}\n", .{ proj.manifest_path, f.line, f.column, f.message });
            return 1;
        },
    };

    // 0-dependency project needs no lockfile (doc 92 §4).
    if (proj_manifest.dependencies.len == 0) {
        if (Dir.cwd().readFileAlloc(ctx.io, proj.lock_path, gpa, .limited(max_metadata_bytes))) |lf_bytes| {
            defer gpa.free(lf_bytes);
            if (locked) {
                var lf_parsed = lockfile.parseOwned(gpa, lf_bytes) catch {
                    eprint(ctx, "mahina install: out of memory\n", .{});
                    return 1;
                };
                defer lf_parsed.deinit();
                const expected = lockfile.computeInputsHash(
                    gpa,
                    .{ .dependencies = proj_manifest.dependencies, .registries = proj_manifest.registries },
                    &.{},
                ) catch {
                    eprint(ctx, "mahina install: out of memory\n", .{});
                    return 1;
                };
                if (lf_parsed.result != .ok or lf_parsed.result.ok.entries.len != 0 or !std.mem.eql(u8, &lf_parsed.result.ok.inputs, &expected)) {
                    eprint(ctx, "mahina install --locked: error: {s} is out of date; run `mahina install` to update it\n", .{proj.lock_path});
                    return 1;
                }
            } else {
                Dir.cwd().deleteFile(ctx.io, proj.lock_path) catch {};
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => {
                eprint(ctx, "mahina install: error reading '{s}': {s}\n", .{ proj.lock_path, @errorName(err) });
                return 1;
            },
        }
        print(ctx, "mahina install: no dependencies\n", .{});
        return 0;
    }

    var owned_creds: ?credentials.Store = null;
    defer if (owned_creds) |*c| c.deinit();
    const creds = loadCreds(ctx, "install", &owned_creds) orelse return 1;

    var reg = pkg_registry.Registry.init(gpa, ctx.io, .{
        .pkg_cache_root = pkg_cache_root,
        .index_cache_root = ctx.index_cache_root,
        .http_opts = ctx.http_opts,
        .creds = creds,
        .stats = ctx.stats,
        .origin_rewrite = ctx.origin_rewrite,
        .timeout_ms = ctx.timeout_ms,
        .max_workers = ctx.max_workers,
    });
    defer reg.deinit();

    var path_deps = collectPathDeps(ctx, "install", proj.root, proj_manifest) orelse return 1;
    defer path_deps.deinit();

    const inputs_hash = lockfile.computeInputsHash(
        gpa,
        .{ .dependencies = proj_manifest.dependencies, .registries = proj_manifest.registries },
        path_deps.lock_inputs,
    ) catch |err| {
        eprint(ctx, "mahina install: error computing inputs hash: {s}\n", .{@errorName(err)});
        return 1;
    };

    // Check whether existing lockfile matches current manifest inputs.
    var existing_lock_parsed: ?lockfile.OwnedParsed = null;
    defer if (existing_lock_parsed) |*p| p.deinit();

    var lock_is_fresh = false;
    var lock_exists = false;
    if (Dir.cwd().readFileAlloc(ctx.io, proj.lock_path, gpa, .limited(max_metadata_bytes))) |lf_bytes| {
        defer gpa.free(lf_bytes);
        lock_exists = true;
        var parsed = lockfile.parseOwned(gpa, lf_bytes) catch {
            eprint(ctx, "mahina install: out of memory\n", .{});
            return 1;
        };
        switch (parsed.result) {
            .ok => |lf| {
                existing_lock_parsed = parsed;
                if (std.mem.eql(u8, &lf.inputs, &inputs_hash)) {
                    lock_is_fresh = true;
                }
            },
            .failed => |f| {
                defer parsed.deinit();
                if (locked) {
                    eprint(ctx, "mahina install --locked: {s}:{d}:{d}: {s}\n", .{ proj.lock_path, f.line, f.column, f.message });
                    return 1;
                }
            },
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => {
            eprint(ctx, "mahina install: error reading '{s}': {s}\n", .{ proj.lock_path, @errorName(err) });
            return 1;
        },
    }

    if (lock_is_fresh) {
        const lf = existing_lock_parsed.?.result.ok;
        const cur_mahina = currentMahinaVersion(ctx);
        if (!checkLockfileMahinaVersion(ctx, "install", proj_manifest, path_deps.select_inputs, lf, cur_mahina)) {
            return 1;
        }

        // Fast path: download only missing cached packages with ZERO index fetches.
        var ver_strs: std.ArrayList([]u8) = .empty;
        defer {
            for (ver_strs.items) |s| gpa.free(s);
            ver_strs.deinit(gpa);
        }
        var keys: std.ArrayList(cache.PackageKey) = .empty;
        defer keys.deinit(gpa);

        for (lf.entries) |e| {
            switch (e) {
                .registry => |r| {
                    const vs = r.version.formatAlloc(gpa) catch {
                        eprint(ctx, "mahina install: out of memory\n", .{});
                        return 1;
                    };
                    ver_strs.append(gpa, vs) catch {
                        gpa.free(vs);
                        eprint(ctx, "mahina install: out of memory\n", .{});
                        return 1;
                    };
                    keys.append(gpa, .{
                        .origin = r.registry,
                        .namespace = r.id.namespace,
                        .name = r.id.name,
                        .version = vs,
                        .sha256 = r.sha256,
                    }) catch {
                        eprint(ctx, "mahina install: out of memory\n", .{});
                        return 1;
                    };
                },
                .path => {},
            }
        }

        reg.downloadAndInstallAll(keys.items) catch |err| {
            eprint(ctx, "mahina install: error downloading packages: {s}\n", .{@errorName(err)});
            return 1;
        };

        print(ctx, "mahina install: {d} package(s) up to date\n", .{keys.items.len});
        return 0;
    }

    if (locked) {
        if (!lock_exists) {
            eprint(ctx, "mahina install --locked: error: {s} is missing; run `mahina install` first\n", .{proj.lock_path});
        } else {
            eprint(ctx, "mahina install --locked: error: {s} is out of date with mahina.toml; run `mahina install` to update it\n", .{proj.lock_path});
        }
        return 1;
    }

    const existing_lf: ?lockfile.Lockfile = if (existing_lock_parsed) |p| p.result.ok else null;
    const lock_bytes = resolveDownloadAndFormatLock(ctx, "install", proj.root, proj_manifest, existing_lf, &reg) orelse return 1;
    defer gpa.free(lock_bytes);

    writeFileAtomic(gpa, ctx.io, proj.lock_path, lock_bytes) catch |err| {
        eprint(ctx, "mahina install: error writing '{s}': {s}\n", .{ proj.lock_path, @errorName(err) });
        return 1;
    };
    print(ctx, "mahina install: updated {s}\n", .{lockfile.file_name});
    return 0;
}

// ---------------------------------------------------------------------------
// 2. mahina add <spec> [--as <name>]
// ---------------------------------------------------------------------------

const ParsedAddSpec = union(enum) {
    path: []const u8,
    registry: struct {
        id: manifest.PackageId,
        version_text: ?[]const u8,
    },
};

fn parseAddSpec(raw: []const u8) ?ParsedAddSpec {
    if (std.mem.startsWith(u8, raw, "path:")) {
        const rel = raw["path:".len..];
        if (!manifest.isValidRelativePath(rel)) return null;
        return .{ .path = rel };
    }
    const at = std.mem.indexOfScalar(u8, raw, '@');
    const id_part = if (at) |i| raw[0..i] else raw;
    const ver_part: ?[]const u8 = if (at) |i| raw[i + 1 ..] else null;
    if (ver_part) |vp| {
        if (vp.len == 0 or ver.parse(vp) == null) return null;
    }

    if (std.mem.indexOfScalar(u8, id_part, '/')) |_| {
        const id = manifest.parsePackageId(id_part) orelse return null;
        return .{ .registry = .{ .id = id, .version_text = ver_part } };
    } else {
        // Bare name like `csv` means `std/csv` (doc 92 §8).
        if (!manifest.isValidIdent(id_part)) return null;
        return .{ .registry = .{
            .id = .{ .namespace = "std", .name = id_part },
            .version_text = ver_part,
        } };
    }
}

fn cmdAdd(ctx: *const RunContext, args: []const []const u8) u8 {
    var spec_arg: ?[]const u8 = null;
    var alias_arg: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            print(ctx, "{s}", .{add_usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--as")) {
            i += 1;
            if (i >= args.len) {
                eprint(ctx, "mahina add: error: --as requires a name\n{s}", .{add_usage});
                return 2;
            }
            if (alias_arg != null) {
                eprint(ctx, "mahina add: error: --as given more than once\n{s}", .{add_usage});
                return 2;
            }
            alias_arg = args[i];
        } else if (std.mem.startsWith(u8, arg, "-")) {
            eprint(ctx, "mahina add: error: unknown option '{s}'\n{s}", .{ arg, add_usage });
            return 2;
        } else if (spec_arg == null) {
            spec_arg = arg;
        } else {
            eprint(ctx, "mahina add: error: unexpected argument '{s}'\n{s}", .{ arg, add_usage });
            return 2;
        }
    }

    const raw_spec = spec_arg orelse {
        eprint(ctx, "mahina add: error: missing package specification\n{s}", .{add_usage});
        return 2;
    };

    const parsed_spec = parseAddSpec(raw_spec) orelse {
        eprint(ctx, "mahina add: error: invalid package specification '{s}'\n{s}", .{ raw_spec, add_usage });
        return 2;
    };

    const pkg_cache_root = requirePkgCacheRoot(ctx, "add") orelse return 1;
    var proj = discoverProject(ctx, "add") orelse return 1;
    defer proj.deinit(ctx.gpa);

    var plock = ProjectLock.acquire(ctx, "add", proj.root) orelse return 1;
    defer plock.release();

    const gpa = ctx.gpa;
    const orig_manifest_bytes = Dir.cwd().readFileAlloc(ctx.io, proj.manifest_path, gpa, .limited(max_metadata_bytes)) catch |err| {
        eprint(ctx, "mahina add: error reading '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
        return 1;
    };
    defer gpa.free(orig_manifest_bytes);

    var orig_parsed = manifest.parseOwned(gpa, orig_manifest_bytes, .project) catch {
        eprint(ctx, "mahina add: out of memory\n", .{});
        return 1;
    };
    defer orig_parsed.deinit();
    const orig_manifest = switch (orig_parsed.result) {
        .ok => |m| m,
        .failed => |f| {
            eprint(ctx, "mahina add: {s}:{d}:{d}: {s}\n", .{ proj.manifest_path, f.line, f.column, f.message });
            return 1;
        },
    };

    var owned_creds: ?credentials.Store = null;
    defer if (owned_creds) |*c| c.deinit();
    const creds = loadCreds(ctx, "add", &owned_creds) orelse return 1;

    var reg = pkg_registry.Registry.init(gpa, ctx.io, .{
        .pkg_cache_root = pkg_cache_root,
        .index_cache_root = ctx.index_cache_root,
        .http_opts = ctx.http_opts,
        .creds = creds,
        .stats = ctx.stats,
        .origin_rewrite = ctx.origin_rewrite,
        .timeout_ms = ctx.timeout_ms,
        .max_workers = ctx.max_workers,
    });
    defer reg.deinit();

    // Determine short dependency key + formatted manifest value.
    var dep_key: []const u8 = undefined;
    var owned_norm_path: ?[]u8 = null;
    defer if (owned_norm_path) |p| gpa.free(p);
    var dep_value_owned: []u8 = undefined;

    switch (parsed_spec) {
        .path => |rel| {
            const norm = manifest.normalizeRelativePath(gpa, rel) catch |err| {
                eprint(ctx, "mahina add: error: invalid path '{s}': {s}\n", .{ rel, @errorName(err) });
                return 1;
            };
            owned_norm_path = norm;
            dep_key = alias_arg orelse blk: {
                const base = std.fs.path.basename(norm);
                if (!manifest.isValidIdent(base)) {
                    eprint(ctx, "mahina add: error: cannot derive a short name from 'path:{s}'; pass --as <name>\n", .{norm});
                    return 1;
                }
                break :blk base;
            };
            dep_value_owned = std.fmt.allocPrint(gpa, "path:{s}", .{norm}) catch {
                eprint(ctx, "mahina add: out of memory\n", .{});
                return 1;
            };
        },
        .registry => |r| {
            dep_key = alias_arg orelse r.id.name;
            if (!manifest.isValidIdent(dep_key)) {
                eprint(ctx, "mahina add: error: invalid dependency name '{s}'\n", .{dep_key});
                return 2;
            }
            if (manifest.isBuiltinModule(dep_key)) {
                eprint(ctx, "mahina add: error: '{s}' is a built-in module name; pass --as <other> to choose a different name\n", .{dep_key});
                return 1;
            }

            if (r.version_text) |vt| {
                dep_value_owned = std.fmt.allocPrint(gpa, "{s}/{s}@{s}", .{ r.id.namespace, r.id.name, vt }) catch {
                    eprint(ctx, "mahina add: out of memory\n", .{});
                    return 1;
                };
            } else {
                // Without a version, write the newest non-yanked release in full (X.Y.Z) (doc 92 §8).
                const origin = orig_manifest.originFor(r.id.namespace);
                const idx = reg.getOrFetchIndex(origin, r.id) catch |err| {
                    eprint(ctx, "mahina add: error fetching index for '{s}/{s}' from {s}: {s}\n", .{
                        r.id.namespace, r.id.name, origin, @errorName(err),
                    });
                    return 1;
                };
                var best: ?ver.Version = null;
                for (idx.versions) |iv| {
                    if (iv.yanked or iv.version.isPrerelease()) continue;
                    if (best == null or ver.Version.order(iv.version, best.?) == .gt) {
                        best = iv.version;
                    }
                }
                const chosen = best orelse {
                    eprint(ctx, "mahina add: error: no non-yanked release found for '{s}/{s}' at {s}\n", .{
                        r.id.namespace, r.id.name, origin,
                    });
                    return 1;
                };
                const v_str = chosen.formatAlloc(gpa) catch {
                    eprint(ctx, "mahina add: out of memory\n", .{});
                    return 1;
                };
                defer gpa.free(v_str);
                dep_value_owned = std.fmt.allocPrint(gpa, "{s}/{s}@{s}", .{ r.id.namespace, r.id.name, v_str }) catch {
                    eprint(ctx, "mahina add: out of memory\n", .{});
                    return 1;
                };
            }
        },
    }
    defer gpa.free(dep_value_owned);

    if (!manifest.isValidIdent(dep_key)) {
        eprint(ctx, "mahina add: error: invalid dependency name '{s}'\n", .{dep_key});
        return 2;
    }
    if (manifest.isBuiltinModule(dep_key)) {
        eprint(ctx, "mahina add: error: '{s}' is a built-in module name; pass --as <other> to choose a different name\n", .{dep_key});
        return 1;
    }

    // Check short-name collision against existing `[dependencies]` (doc 92 §8).
    var replace_existing = false;
    for (orig_manifest.dependencies) |existing| {
        if (!std.mem.eql(u8, existing.key, dep_key)) continue;
        switch (parsed_spec) {
            .path => {
                const target_path = owned_norm_path.?;
                switch (existing.spec) {
                    .path => |ep| {
                        const norm_ep = manifest.normalizeRelativePath(gpa, ep) catch ep;
                        defer if (norm_ep.ptr != ep.ptr) gpa.free(norm_ep);
                        if (std.mem.eql(u8, norm_ep, target_path)) {
                            replace_existing = true;
                        } else {
                            eprint(ctx, "mahina add: error: name '{s}' is already used by 'path:{s}'; pass --as <other>\n", .{ dep_key, ep });
                            return 1;
                        }
                    },
                    .registry => |er| {
                        eprint(ctx, "mahina add: error: name '{s}' is already used by '{s}/{s}'; pass --as <other>\n", .{ dep_key, er.id.namespace, er.id.name });
                        return 1;
                    },
                }
            },
            .registry => |r| {
                switch (existing.spec) {
                    .registry => |er| {
                        if (er.id.eql(r.id)) {
                            replace_existing = true;
                        } else {
                            eprint(ctx, "mahina add: error: name '{s}' is already used by '{s}/{s}'; pass --as <other>\n", .{ dep_key, er.id.namespace, er.id.name });
                            return 1;
                        }
                    },
                    .path => |ep| {
                        eprint(ctx, "mahina add: error: name '{s}' is already used by 'path:{s}'; pass --as <other>\n", .{ dep_key, ep });
                        return 1;
                    },
                }
            },
        }
    }

    const updated_manifest_bytes = (if (replace_existing)
        manifest_edit.changeDependency(gpa, orig_manifest_bytes, dep_key, dep_value_owned)
    else
        manifest_edit.addDependency(gpa, orig_manifest_bytes, dep_key, dep_value_owned)) catch |err| {
        eprint(ctx, "mahina add: error updating mahina.toml: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer gpa.free(updated_manifest_bytes);

    var updated_parsed = manifest.parseOwned(gpa, updated_manifest_bytes, .project) catch {
        eprint(ctx, "mahina add: out of memory\n", .{});
        return 1;
    };
    defer updated_parsed.deinit();
    const updated_manifest = switch (updated_parsed.result) {
        .ok => |m| m,
        .failed => |f| {
            eprint(ctx, "mahina add: updated mahina.toml invalid at {d}:{d}: {s}\n", .{ f.line, f.column, f.message });
            return 1;
        },
    };

    var existing_lock_parsed = readOptionalExistingLock(gpa, ctx.io, proj.lock_path);
    defer if (existing_lock_parsed) |*p| p.deinit();
    const existing_lf: ?lockfile.Lockfile = if (existing_lock_parsed) |p| p.result.ok else null;

    // Resolve, verify mahina version, and download ALL packages BEFORE writing any file (§8).
    const lock_bytes = resolveDownloadAndFormatLock(ctx, "add", proj.root, updated_manifest, existing_lf, &reg) orelse return 1;
    defer gpa.free(lock_bytes);

    // Replace mahina.toml first, then mahina-packages.lock, each by atomic rename (§8).
    writeFileAtomic(gpa, ctx.io, proj.manifest_path, updated_manifest_bytes) catch |err| {
        eprint(ctx, "mahina add: error writing '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
        return 1;
    };
    writeFileAtomic(gpa, ctx.io, proj.lock_path, lock_bytes) catch |err| {
        eprint(ctx, "mahina add: error writing '{s}': {s}\n", .{ proj.lock_path, @errorName(err) });
        return 1;
    };

    print(ctx, "mahina add: {s} = \"{s}\"\n", .{ dep_key, dep_value_owned });
    return 0;
}

// ---------------------------------------------------------------------------
// 3. mahina remove <name>
// ---------------------------------------------------------------------------

fn cmdRemove(ctx: *const RunContext, args: []const []const u8) u8 {
    var name_arg: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            print(ctx, "{s}", .{remove_usage});
            return 0;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            eprint(ctx, "mahina remove: error: unknown option '{s}'\n{s}", .{ arg, remove_usage });
            return 2;
        } else if (name_arg == null) {
            name_arg = arg;
        } else {
            eprint(ctx, "mahina remove: error: unexpected argument '{s}'\n{s}", .{ arg, remove_usage });
            return 2;
        }
    }
    const dep_name = name_arg orelse {
        eprint(ctx, "mahina remove: error: missing dependency name\n{s}", .{remove_usage});
        return 2;
    };

    const pkg_cache_root = requirePkgCacheRoot(ctx, "remove") orelse return 1;
    var proj = discoverProject(ctx, "remove") orelse return 1;
    defer proj.deinit(ctx.gpa);

    var plock = ProjectLock.acquire(ctx, "remove", proj.root) orelse return 1;
    defer plock.release();

    const gpa = ctx.gpa;
    const orig_manifest_bytes = Dir.cwd().readFileAlloc(ctx.io, proj.manifest_path, gpa, .limited(max_metadata_bytes)) catch |err| {
        eprint(ctx, "mahina remove: error reading '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
        return 1;
    };
    defer gpa.free(orig_manifest_bytes);

    const updated_manifest_bytes = manifest_edit.removeDependency(gpa, orig_manifest_bytes, dep_name) catch |err| switch (err) {
        error.NotFound => {
            eprint(ctx, "mahina remove: error: dependency '{s}' not found in mahina.toml\n", .{dep_name});
            return 1;
        },
        else => {
            eprint(ctx, "mahina remove: error updating mahina.toml: {s}\n", .{@errorName(err)});
            return 1;
        },
    };
    defer gpa.free(updated_manifest_bytes);

    var updated_parsed = manifest.parseOwned(gpa, updated_manifest_bytes, .project) catch {
        eprint(ctx, "mahina remove: out of memory\n", .{});
        return 1;
    };
    defer updated_parsed.deinit();
    const updated_manifest = switch (updated_parsed.result) {
        .ok => |m| m,
        .failed => |f| {
            eprint(ctx, "mahina remove: updated mahina.toml invalid at {d}:{d}: {s}\n", .{ f.line, f.column, f.message });
            return 1;
        },
    };

    // If no dependencies remain, replace mahina.toml and delete mahina-packages.lock (§4).
    if (updated_manifest.dependencies.len == 0) {
        writeFileAtomic(gpa, ctx.io, proj.manifest_path, updated_manifest_bytes) catch |err| {
            eprint(ctx, "mahina remove: error writing '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
            return 1;
        };
        Dir.cwd().deleteFile(ctx.io, proj.lock_path) catch {};
        print(ctx, "mahina remove: removed '{s}'\n", .{dep_name});
        return 0;
    }

    var owned_creds: ?credentials.Store = null;
    defer if (owned_creds) |*c| c.deinit();
    const creds = loadCreds(ctx, "remove", &owned_creds) orelse return 1;

    var reg = pkg_registry.Registry.init(gpa, ctx.io, .{
        .pkg_cache_root = pkg_cache_root,
        .index_cache_root = ctx.index_cache_root,
        .http_opts = ctx.http_opts,
        .creds = creds,
        .stats = ctx.stats,
        .origin_rewrite = ctx.origin_rewrite,
        .timeout_ms = ctx.timeout_ms,
        .max_workers = ctx.max_workers,
    });
    defer reg.deinit();

    var existing_lock_parsed = readOptionalExistingLock(gpa, ctx.io, proj.lock_path);
    defer if (existing_lock_parsed) |*p| p.deinit();
    const existing_lf: ?lockfile.Lockfile = if (existing_lock_parsed) |p| p.result.ok else null;

    const lock_bytes = resolveDownloadAndFormatLock(ctx, "remove", proj.root, updated_manifest, existing_lf, &reg) orelse return 1;
    defer gpa.free(lock_bytes);

    writeFileAtomic(gpa, ctx.io, proj.manifest_path, updated_manifest_bytes) catch |err| {
        eprint(ctx, "mahina remove: error writing '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
        return 1;
    };
    writeFileAtomic(gpa, ctx.io, proj.lock_path, lock_bytes) catch |err| {
        eprint(ctx, "mahina remove: error writing '{s}': {s}\n", .{ proj.lock_path, @errorName(err) });
        return 1;
    };

    print(ctx, "mahina remove: removed '{s}'\n", .{dep_name});
    return 0;
}

// ---------------------------------------------------------------------------
// 4. mahina update [name]
// ---------------------------------------------------------------------------

fn cmdUpdate(ctx: *const RunContext, args: []const []const u8) u8 {
    var target_name: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            print(ctx, "{s}", .{update_usage});
            return 0;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            eprint(ctx, "mahina update: error: unknown option '{s}'\n{s}", .{ arg, update_usage });
            return 2;
        } else if (target_name == null) {
            target_name = arg;
        } else {
            eprint(ctx, "mahina update: error: unexpected argument '{s}'\n{s}", .{ arg, update_usage });
            return 2;
        }
    }

    const pkg_cache_root = requirePkgCacheRoot(ctx, "update") orelse return 1;
    var proj = discoverProject(ctx, "update") orelse return 1;
    defer proj.deinit(ctx.gpa);

    var plock = ProjectLock.acquire(ctx, "update", proj.root) orelse return 1;
    defer plock.release();

    const gpa = ctx.gpa;
    const orig_manifest_bytes = Dir.cwd().readFileAlloc(ctx.io, proj.manifest_path, gpa, .limited(max_metadata_bytes)) catch |err| {
        eprint(ctx, "mahina update: error reading '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
        return 1;
    };
    defer gpa.free(orig_manifest_bytes);

    var orig_parsed = manifest.parseOwned(gpa, orig_manifest_bytes, .project) catch {
        eprint(ctx, "mahina update: out of memory\n", .{});
        return 1;
    };
    defer orig_parsed.deinit();
    const orig_manifest = switch (orig_parsed.result) {
        .ok => |m| m,
        .failed => |f| {
            eprint(ctx, "mahina update: {s}:{d}:{d}: {s}\n", .{ proj.manifest_path, f.line, f.column, f.message });
            return 1;
        },
    };

    if (target_name) |tname| {
        var found: ?manifest.Dependency = null;
        for (orig_manifest.dependencies) |d| {
            if (std.mem.eql(u8, d.key, tname)) {
                found = d;
                break;
            }
        }
        const dep = found orelse {
            eprint(
                ctx,
                "mahina update: error: '{s}' is not in mahina.toml [dependencies] (update changes the project's own dependencies only; add it to mahina.toml to raise a transitive dependency)\n",
                .{tname},
            );
            return 1;
        };
        if (dep.spec == .path) {
            eprint(ctx, "mahina update: error: '{s}' is a path dependency and cannot be updated from a registry\n", .{tname});
            return 1;
        }
    }

    if (orig_manifest.dependencies.len == 0) {
        print(ctx, "mahina update: no dependencies\n", .{});
        return 0;
    }

    var owned_creds: ?credentials.Store = null;
    defer if (owned_creds) |*c| c.deinit();
    const creds = loadCreds(ctx, "update", &owned_creds) orelse return 1;

    var reg = pkg_registry.Registry.init(gpa, ctx.io, .{
        .pkg_cache_root = pkg_cache_root,
        .index_cache_root = ctx.index_cache_root,
        .http_opts = ctx.http_opts,
        .creds = creds,
        .stats = ctx.stats,
        .origin_rewrite = ctx.origin_rewrite,
        .timeout_ms = ctx.timeout_ms,
        .max_workers = ctx.max_workers,
    });
    defer reg.deinit();

    var cur_manifest_bytes = gpa.dupe(u8, orig_manifest_bytes) catch {
        eprint(ctx, "mahina update: out of memory\n", .{});
        return 1;
    };
    defer gpa.free(cur_manifest_bytes);

    var changed_count: usize = 0;

    for (orig_manifest.dependencies) |dep| {
        if (target_name) |tname| {
            if (!std.mem.eql(u8, dep.key, tname)) continue;
        }
        const r = switch (dep.spec) {
            .registry => |reg_dep| reg_dep,
            .path => continue,
        };
        const origin = orig_manifest.originFor(r.id.namespace);
        const idx = reg.getOrFetchIndex(origin, r.id) catch |err| {
            eprint(ctx, "mahina update: error fetching index for '{s}/{s}' from {s}: {s}\n", .{
                r.id.namespace, r.id.name, origin, @errorName(err),
            });
            return 1;
        };

        const target_line = r.version.line();
        const allow_pre = r.version.isPrerelease();
        var best: ?ver.Version = null;
        for (idx.versions) |iv| {
            if (iv.yanked) continue;
            if (!iv.version.line().eql(target_line)) continue;
            if (iv.version.isPrerelease() and !allow_pre) continue;
            if (ver.Version.order(iv.version, r.version) == .lt) continue;
            if (best == null or ver.Version.order(iv.version, best.?) == .gt) {
                best = iv.version;
            }
        }

        if (best) |chosen| {
            if (ver.Version.order(chosen, r.version) == .gt) {
                const v_str = chosen.formatAlloc(gpa) catch {
                    eprint(ctx, "mahina update: out of memory\n", .{});
                    return 1;
                };
                defer gpa.free(v_str);
                const new_val = std.fmt.allocPrint(gpa, "{s}/{s}@{s}", .{ r.id.namespace, r.id.name, v_str }) catch {
                    eprint(ctx, "mahina update: out of memory\n", .{});
                    return 1;
                };
                defer gpa.free(new_val);

                const next_bytes = manifest_edit.changeDependency(gpa, cur_manifest_bytes, dep.key, new_val) catch |err| {
                    eprint(ctx, "mahina update: error updating mahina.toml: {s}\n", .{@errorName(err)});
                    return 1;
                };
                gpa.free(cur_manifest_bytes);
                cur_manifest_bytes = next_bytes;
                changed_count += 1;
            }
        }
    }

    var updated_parsed = manifest.parseOwned(gpa, cur_manifest_bytes, .project) catch {
        eprint(ctx, "mahina update: out of memory\n", .{});
        return 1;
    };
    defer updated_parsed.deinit();
    const updated_manifest = switch (updated_parsed.result) {
        .ok => |m| m,
        .failed => |f| {
            eprint(ctx, "mahina update: updated mahina.toml invalid at {d}:{d}: {s}\n", .{ f.line, f.column, f.message });
            return 1;
        },
    };

    var existing_lock_parsed = readOptionalExistingLock(gpa, ctx.io, proj.lock_path);
    defer if (existing_lock_parsed) |*p| p.deinit();
    const existing_lf: ?lockfile.Lockfile = if (existing_lock_parsed) |p| p.result.ok else null;

    const lock_bytes = resolveDownloadAndFormatLock(ctx, "update", proj.root, updated_manifest, existing_lf, &reg) orelse return 1;
    defer gpa.free(lock_bytes);

    if (changed_count > 0) {
        writeFileAtomic(gpa, ctx.io, proj.manifest_path, cur_manifest_bytes) catch |err| {
            eprint(ctx, "mahina update: error writing '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
            return 1;
        };
    }
    writeFileAtomic(gpa, ctx.io, proj.lock_path, lock_bytes) catch |err| {
        eprint(ctx, "mahina update: error writing '{s}': {s}\n", .{ proj.lock_path, @errorName(err) });
        return 1;
    };

    if (changed_count == 0) {
        print(ctx, "mahina update: already up to date\n", .{});
    } else {
        print(ctx, "mahina update: raised {d} dependency(ies)\n", .{changed_count});
    }
    return 0;
}

// ---------------------------------------------------------------------------
// 5. mahina show <name> (offline)
// ---------------------------------------------------------------------------

fn cmdShow(ctx: *const RunContext, args: []const []const u8) u8 {
    var name_arg: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            print(ctx, "{s}", .{show_usage});
            return 0;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            eprint(ctx, "mahina show: error: unknown option '{s}'\n{s}", .{ arg, show_usage });
            return 2;
        } else if (name_arg == null) {
            name_arg = arg;
        } else {
            eprint(ctx, "mahina show: error: unexpected argument '{s}'\n{s}", .{ arg, show_usage });
            return 2;
        }
    }
    const query = name_arg orelse {
        eprint(ctx, "mahina show: error: missing package name\n{s}", .{show_usage});
        return 2;
    };

    var proj = discoverProject(ctx, "show") orelse return 1;
    defer proj.deinit(ctx.gpa);

    const gpa = ctx.gpa;
    const m_bytes = Dir.cwd().readFileAlloc(ctx.io, proj.manifest_path, gpa, .limited(max_metadata_bytes)) catch |err| {
        eprint(ctx, "mahina show: error reading '{s}': {s}\n", .{ proj.manifest_path, @errorName(err) });
        return 1;
    };
    defer gpa.free(m_bytes);

    var m_parsed = manifest.parseOwned(gpa, m_bytes, .project) catch {
        eprint(ctx, "mahina show: out of memory\n", .{});
        return 1;
    };
    defer m_parsed.deinit();
    const proj_manifest = switch (m_parsed.result) {
        .ok => |m| m,
        .failed => |f| {
            eprint(ctx, "mahina show: {s}:{d}:{d}: {s}\n", .{ proj.manifest_path, f.line, f.column, f.message });
            return 1;
        },
    };

    const lf_bytes = Dir.cwd().readFileAlloc(ctx.io, proj.lock_path, gpa, .limited(max_metadata_bytes)) catch |err| switch (err) {
        error.FileNotFound => {
            eprint(ctx, "mahina show: error: {s} not found (run `mahina install`)\n", .{proj.lock_path});
            return 1;
        },
        else => {
            eprint(ctx, "mahina show: error reading '{s}': {s}\n", .{ proj.lock_path, @errorName(err) });
            return 1;
        },
    };
    defer gpa.free(lf_bytes);

    var lf_parsed = lockfile.parseOwned(gpa, lf_bytes) catch {
        eprint(ctx, "mahina show: out of memory\n", .{});
        return 1;
    };
    defer lf_parsed.deinit();
    const lf = switch (lf_parsed.result) {
        .ok => |l| l,
        .failed => |f| {
            eprint(ctx, "mahina show: {s}:{d}:{d}: {s}\n", .{ proj.lock_path, f.line, f.column, f.message });
            return 1;
        },
    };

    // Match query against direct dep keys, exact `ns/name`, exact path, or unique short name.
    var matched_idx: ?usize = null;

    // 1. Direct dependency key in mahina.toml
    for (proj_manifest.dependencies) |dep| {
        if (!std.mem.eql(u8, dep.key, query)) continue;
        switch (dep.spec) {
            .registry => |r| {
                for (lf.entries, 0..) |e, idx| {
                    if (e == .registry and e.registry.id.eql(r.id)) {
                        matched_idx = idx;
                        break;
                    }
                }
            },
            .path => |p| {
                const norm = manifest.normalizeRelativePath(gpa, p) catch p;
                defer if (norm.ptr != p.ptr) gpa.free(norm);
                for (lf.entries, 0..) |e, idx| {
                    if (e == .path and std.mem.eql(u8, e.path.path, norm)) {
                        matched_idx = idx;
                        break;
                    }
                }
            },
        }
        break;
    }

    // 2. Exact `namespace/name`
    if (matched_idx == null) {
        if (manifest.parsePackageId(query)) |qid| {
            for (lf.entries, 0..) |e, idx| {
                if (e == .registry and e.registry.id.eql(qid)) {
                    matched_idx = idx;
                    break;
                }
            }
        }
    }

    // 3. Exact `path:<p>` or `<p>`
    if (matched_idx == null) {
        const raw_p = if (std.mem.startsWith(u8, query, "path:")) query["path:".len..] else query;
        const norm = manifest.normalizeRelativePath(gpa, raw_p) catch raw_p;
        defer if (norm.ptr != raw_p.ptr) gpa.free(norm);
        for (lf.entries, 0..) |e, idx| {
            if (e == .path and std.mem.eql(u8, e.path.path, norm)) {
                matched_idx = idx;
                break;
            }
        }
    }

    // 4. Unique short package name in lockfile
    if (matched_idx == null) {
        var hits: usize = 0;
        var hit_idx: usize = 0;
        for (lf.entries, 0..) |e, idx| {
            if (e == .registry and std.mem.eql(u8, e.registry.id.name, query)) {
                hits += 1;
                hit_idx = idx;
            }
        }
        if (hits == 1) {
            matched_idx = hit_idx;
        } else if (hits > 1) {
            eprint(ctx, "mahina show: error: '{s}' matches multiple packages; specify namespace/name:\n", .{query});
            for (lf.entries) |e| {
                if (e == .registry and std.mem.eql(u8, e.registry.id.name, query)) {
                    eprint(ctx, "  {s}/{s}\n", .{ e.registry.id.namespace, e.registry.id.name });
                }
            }
            return 1;
        }
    }

    const idx = matched_idx orelse {
        eprint(ctx, "mahina show: error: package '{s}' not found in {s}\n", .{ query, lockfile.file_name });
        return 1;
    };

    const entry = lf.entries[idx];
    switch (entry) {
        .registry => |r| {
            const vs = r.version.formatAlloc(gpa) catch {
                eprint(ctx, "mahina show: out of memory\n", .{});
                return 1;
            };
            defer gpa.free(vs);
            const ms = r.mahina.formatAlloc(gpa) catch {
                eprint(ctx, "mahina show: out of memory\n", .{});
                return 1;
            };
            defer gpa.free(ms);

            print(ctx, "package: {s}/{s}\n", .{ r.id.namespace, r.id.name });
            print(ctx, "version: {s}\n", .{vs});
            print(ctx, "registry: {s}\n", .{r.registry});
            print(ctx, "mahina: {s}\n", .{ms});
            print(ctx, "sha256: {s}\n", .{&r.sha256});

            if (ctx.pkg_cache_root) |cache_root| {
                const pkg_dir = cache.packageDir(gpa, cache_root, .{
                    .origin = r.registry,
                    .namespace = r.id.namespace,
                    .name = r.id.name,
                    .version = vs,
                    .sha256 = r.sha256,
                }) catch {
                    eprint(ctx, "mahina show: out of memory\n", .{});
                    return 1;
                };
                defer gpa.free(pkg_dir);
                const installed = cache.isPackageDirComplete(gpa, ctx.io, pkg_dir) catch false;
                if (installed) {
                    print(ctx, "folder: {s}\n", .{pkg_dir});
                } else {
                    print(ctx, "folder: {s} (not installed; run `mahina install`)\n", .{pkg_dir});
                }
            } else {
                print(ctx, "folder: (unknown cache root)\n", .{});
            }

            print(ctx, "needed by:\n", .{});
            var printed_any = false;
            for (proj_manifest.dependencies) |dep| {
                if (dep.spec == .registry and dep.spec.registry.id.eql(r.id)) {
                    print(ctx, "  project (as {s})\n", .{dep.key});
                    printed_any = true;
                }
            }
            for (lf.entries) |other| {
                const deps = switch (other) {
                    .registry => |or_| or_.deps,
                    .path => |op| op.deps,
                };
                for (deps) |d| {
                    if (d.target == .registry and d.target.registry.eql(r.id)) {
                        switch (other) {
                            .registry => |or_| {
                                const ovs = or_.version.formatAlloc(gpa) catch "?";
                                defer if (!std.mem.eql(u8, ovs, "?")) gpa.free(ovs);
                                print(ctx, "  {s}/{s}@{s} (as {s})\n", .{ or_.id.namespace, or_.id.name, ovs, d.key });
                            },
                            .path => |op| print(ctx, "  path:{s} (as {s})\n", .{ op.path, d.key }),
                        }
                        printed_any = true;
                    }
                }
            }
            if (!printed_any) print(ctx, "  (none)\n", .{});
        },
        .path => |p| {
            const abs_dir = std.fs.path.resolveAlloc(gpa, &.{ proj.root, p.path }) catch {
                eprint(ctx, "mahina show: out of memory\n", .{});
                return 1;
            };
            defer gpa.free(abs_dir);

            print(ctx, "package: path:{s}\n", .{p.path});
            print(ctx, "folder: {s}\n", .{abs_dir});
            print(ctx, "needed by:\n", .{});
            var printed_any = false;
            for (proj_manifest.dependencies) |dep| {
                if (dep.spec == .path) {
                    const norm = manifest.normalizeRelativePath(gpa, dep.spec.path) catch dep.spec.path;
                    defer if (norm.ptr != dep.spec.path.ptr) gpa.free(norm);
                    if (std.mem.eql(u8, norm, p.path)) {
                        print(ctx, "  project (as {s})\n", .{dep.key});
                        printed_any = true;
                    }
                }
            }
            for (lf.entries) |other| {
                if (other != .path) continue;
                for (other.path.deps) |d| {
                    if (d.target == .path and std.mem.eql(u8, d.target.path, p.path)) {
                        print(ctx, "  path:{s} (as {s})\n", .{ other.path.path, d.key });
                        printed_any = true;
                    }
                }
            }
            if (!printed_any) print(ctx, "  (none)\n", .{});
        },
    }
    return 0;
}

// ---------------------------------------------------------------------------
// 6. mahina cache verify | clean
// ---------------------------------------------------------------------------

fn cmdCache(ctx: *const RunContext, args: []const []const u8) u8 {
    if (args.len == 0) {
        eprint(ctx, "mahina cache: error: missing subcommand (verify or clean)\n{s}", .{cache_usage});
        return 2;
    }
    if (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
        print(ctx, "{s}", .{cache_usage});
        return 0;
    }
    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
            print(ctx, "{s}", .{cache_usage});
            return 0;
        }
        eprint(ctx, "mahina cache: error: unexpected argument '{s}'\n{s}", .{ args[1], cache_usage });
        return 2;
    }

    const pkg_cache_root = requirePkgCacheRoot(ctx, "cache") orelse return 1;

    if (std.mem.eql(u8, args[0], "verify")) {
        var report = cache.verify(ctx.gpa, ctx.io, pkg_cache_root) catch |err| {
            eprint(ctx, "mahina cache verify: error: {s}\n", .{@errorName(err)});
            return 1;
        };
        defer report.deinit(ctx.gpa);

        for (report.damaged.items) |d| {
            eprint(ctx, "mahina cache verify: {s}: {s}: {s}\n", .{ @tagName(d.reason), d.path, d.detail });
        }
        print(ctx, "mahina cache verify: checked {d}, ok {d}, damaged {d}\n", .{
            report.checked, report.ok, report.damaged.items.len,
        });
        return if (report.isClean()) 0 else 1;
    }

    if (std.mem.eql(u8, args[0], "clean")) {
        const report = cache.clean(ctx.gpa, ctx.io, pkg_cache_root, .{}) catch |err| {
            eprint(ctx, "mahina cache clean: error: {s}\n", .{@errorName(err)});
            return 1;
        };
        print(ctx, "mahina cache clean: kept {d}, removed {d} package(s), removed {d} temp(s), freed {d} bytes\n", .{
            report.kept_packages, report.removed_packages, report.removed_temps, report.freed_bytes,
        });
        return 0;
    }

    eprint(ctx, "mahina cache: error: unknown subcommand '{s}'\n{s}", .{ args[0], cache_usage });
    return 2;
}

// ---------------------------------------------------------------------------
// 7. mahina publish [--check]
// ---------------------------------------------------------------------------

fn tokenSourceEnvName(src: credentials.PublishTokenSource) []const u8 {
    return switch (src) {
        .mahina_token => "MAHINA_TOKEN",
        .gothab_token => "GOTHAB_TOKEN",
        .github_token => "GITHUB_TOKEN",
    };
}

fn cmdPublish(ctx: *const RunContext, args: []const []const u8) u8 {
    var check_only = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            print(ctx, "{s}", .{publish_usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check_only = true;
        } else {
            eprint(ctx, "mahina publish: error: unknown argument '{s}'\n{s}", .{ arg, publish_usage });
            return 2;
        }
    }

    var proj = discoverProject(ctx, "publish") orelse return 1;
    defer proj.deinit(ctx.gpa);

    const outcome = pkg_pack.packProjectWithOptions(ctx.gpa, ctx.io, proj.root, ctx.stderr, .{
        .environ_map = ctx.environ_map,
    }) catch |err| {
        eprint(ctx, "mahina publish: error packing package: {s}\n", .{@errorName(err)});
        return 1;
    };
    var pkg_arc = switch (outcome) {
        .ok => |p| p,
        .refused => return 1,
    };
    defer pkg_arc.deinit(ctx.gpa);

    if (check_only) {
        print(ctx, "mahina publish --check: ok: {s}/{s}@{s}\n", .{
            pkg_arc.namespace, pkg_arc.name, pkg_arc.version,
        });
        print(ctx, "  registry: {s}\n", .{pkg_arc.origin});
        print(ctx, "  files:    {d}\n", .{pkg_arc.files.len});
        print(ctx, "  unpacked: {d} bytes\n", .{pkg_arc.unpacked_bytes});
        print(ctx, "  packed:   {d} bytes\n", .{pkg_arc.tar_gz.len});
        print(ctx, "  sha256:   {s}\n", .{pkg_arc.sha256});
        for (pkg_arc.files) |f| {
            print(ctx, "  {s} ({d} bytes)\n", .{ f.path, f.size });
        }
        return 0;
    }

    var tok_res = credentials.resolvePublishToken(ctx.gpa, ctx.environ_map, pkg_arc.origin) catch {
        eprint(ctx, "mahina publish: out of memory\n", .{});
        return 1;
    };
    defer tok_res.deinit(ctx.gpa);

    const auth_bearer: []const u8 = switch (tok_res) {
        .ok => |v| v.token,
        .missing => {
            eprint(
                ctx,
                "mahina publish: error: no CI publish credential found; publishing requires a CI job token " ++
                    "(GOTHAB_TOKEN / GITHUB_TOKEN with GOTHAB_HOST or GITHUB_SERVER_URL, or MAHINA_TOKEN) and " ++
                    "does not use personal access tokens from credentials.toml " ++
                    "(run `mahina publish --check` to validate locally)\n",
                .{},
            );
            return 1;
        },
        .non_https_target => {
            eprint(ctx, "mahina publish: error: refusing to publish to non-https registry '{s}'\n", .{pkg_arc.origin});
            return 1;
        },
        .missing_ci_origin => |src| {
            eprint(
                ctx,
                "mahina publish: error: {s} is set, but neither GOTHAB_HOST nor GITHUB_SERVER_URL identifies its origin; " ++
                    "refusing to send it to '{s}'\n",
                .{ tokenSourceEnvName(src), pkg_arc.origin },
            );
            return 1;
        },
        .invalid_origin => |bad| {
            eprint(ctx, "mahina publish: error: invalid credential origin '{s}'\n", .{bad});
            return 1;
        },
        .non_https_token_origin => |bad| {
            eprint(ctx, "mahina publish: error: refusing to send publish credential bound to non-https origin '{s}'\n", .{bad});
            return 1;
        },
        .origin_mismatch => |m| {
            eprint(
                ctx,
                "mahina publish: error: refusing to send {s} (bound to '{s}') to registry '{s}'\n",
                .{ tokenSourceEnvName(m.source), m.token_origin, pkg_arc.origin },
            );
            return 1;
        },
    };

    var resp = pkg_registry.publishArchive(ctx.gpa, ctx.io, .{
        .origin = pkg_arc.origin,
        .namespace = pkg_arc.namespace,
        .name = pkg_arc.name,
        .version = pkg_arc.version,
        .archive_bytes = pkg_arc.tar_gz,
        .auth_bearer = auth_bearer,
        .http_opts = ctx.http_opts,
        .origin_rewrite = ctx.origin_rewrite,
        .timeout_ms = ctx.timeout_ms,
    }) catch {
        eprint(ctx, "mahina publish: out of memory\n", .{});
        return 1;
    };
    defer resp.deinit(ctx.gpa);

    switch (resp) {
        .ok => |ok| {
            switch (ok.outcome) {
                .created => print(ctx, "published {s}/{s}@{s} to {s} ({d} bytes, sha256:{s})\n", .{
                    pkg_arc.namespace, pkg_arc.name, pkg_arc.version, pkg_arc.origin, pkg_arc.tar_gz.len, pkg_arc.sha256,
                }),
                .unchanged => print(ctx, "{s}/{s}@{s} is already published on {s} with identical archive (sha256:{s})\n", .{
                    pkg_arc.namespace, pkg_arc.name, pkg_arc.version, pkg_arc.origin, pkg_arc.sha256,
                }),
            }
            return 0;
        },
        .err => |e| {
            switch (e.kind) {
                .bad_request => eprint(ctx, "mahina publish: error (HTTP 400): registry rejected package: {s}\n", .{e.detail}),
                .unauthorized => eprint(ctx, "mahina publish: error (HTTP 401): unauthorized: {s}\n", .{e.detail}),
                .forbidden => eprint(
                    ctx,
                    "mahina publish: error (HTTP 403): forbidden (check trusted publisher registration, workflow path, ref/tag policy, and `publishes: registry: mahina`): {s}\n",
                    .{e.detail},
                ),
                .not_found => eprint(ctx, "mahina publish: error (HTTP 404): namespace '{s}' not found on {s}: {s}\n", .{
                    pkg_arc.namespace, pkg_arc.origin, e.detail,
                }),
                .conflict => eprint(ctx, "mahina publish: error (HTTP 409): {s}/{s}@{s} conflict (already published with different bytes or deleted): {s}\n", .{
                    pkg_arc.namespace, pkg_arc.name, pkg_arc.version, e.detail,
                }),
                .payload_too_large => eprint(ctx, "mahina publish: error (HTTP 413): payload too large or namespace storage quota exceeded: {s}\n", .{e.detail}),
                .unprocessable_entity => eprint(ctx, "mahina publish: error (HTTP 422): provenance rejected: {s}\n", .{e.detail}),
                .service_unavailable => eprint(ctx, "mahina publish: error (HTTP 503): registry signing service unavailable (retry later): {s}\n", .{e.detail}),
                .redirect_refused, .auth_origin_mismatch, .insecure_origin, .timed_out, .http_error => eprint(ctx, "mahina publish: error: {s}\n", .{e.detail}),
                .unexpected_status => eprint(ctx, "mahina publish: error (HTTP {d}): {s}\n", .{ e.status_code, e.detail }),
            }
            return 1;
        },
    }
}
