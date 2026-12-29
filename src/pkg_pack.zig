//! Package validator and deterministic `.tar.gz` packer for `mahina publish`
//! (doc 92 §9, gothab `docs/design/mahina-registry.md` "The archive" & "Publishing").
//!
//! CLI-only module (never imported by `src/root.zig`, `libmahina`, or `wasm`).
//!
//! Enforces every refusal in §9 and gothab's archive/manifest rules before
//! returning a canonical, deterministic POSIX.1-1988 ustar `.tar.gz` archive:
//! - Valid `mahina.toml` (`<= 256 KiB`) with `[package]` (`name`, full SemVer
//!   `version`, `mahina`, non-blank `license`), `<= 256` dependencies, no `path:`
//!   dependencies, and no dependencies on registries other than the package's own
//!   registry or `std`.
//! - Files git ignores are left out (via `git check-ignore --stdin -z` inside a
//!   git worktree, with a built-in `.gitignore` fallback outside git).
//! - Regular files only: symlinks and special files matching package paths or
//!   walked directories are refused.
//! - Allowed files only: `mahina.toml`, `*.mah` (anywhere), and at root
//!   `README.md`, `README`, `LICENSE`, `LICENSE.md`, `LICENSE.txt`, `LICENCE`,
//!   `COPYING`. Dot-prefixed entries (`.git`, `.gothab`, `.gitignore`, ...) and
//!   `mahina-packages.lock` are skipped.
//! - Required files: `mahina.toml` and `init.mah`.
//! - Valid archive paths (no Windows reserved names, no bad chars, fits ustar),
//!   no case-insensitive duplicates, no file-vs-directory conflicts, and no
//!   ambiguous module pairs (`x.mah` beside `x/init.mah`).
//! - Every `.mah` file must parse + compile cleanly (with `vararg_root = true`
//!   and `builtin_global_names`, matching `require`) AND be formatted
//!   (`mahina fmt --check`).
//! - Caps: `<= 2,000` files, `<= 32 MiB` unpacked, `<= 4 MiB` packed.
//! - Deterministic bytes: sorted lexicographically by path, fixed ustar headers
//!   (mode `0644`, uid/gid `0`, mtime `0`, empty uname/gname), single-member gzip
//!   with fixed header (`mtime = 0`, `os = Unix`), self-validated through
//!   `archive.validateSlice`.

const std = @import("std");
const mahina = @import("mahina");

const pkg = mahina.pkg;
const archive = pkg.archive;
const cache = pkg.cache;
const manifest = pkg.manifest;
const ver = pkg.version;
const Diagnostics = mahina.diag.Diagnostics;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

pub const PackedFile = struct {
    /// Relative path with `/` separators (e.g. `"init.mah"`, `"sub/helper.mah"`).
    path: []u8,
    /// Uncompressed file size in bytes.
    size: u64,
};

pub const PackedPackage = struct {
    namespace: []u8,
    name: []u8,
    /// Exact full SemVer string from `mahina.toml` (`X.Y.Z` or `X.Y.Z-pre`).
    version: []u8,
    /// Target registry origin (`manifest.originFor(namespace)`).
    origin: []u8,
    /// Sorted list of packed files (matches exact tar entry order).
    files: []PackedFile,
    unpacked_bytes: u64,
    /// Canonical `.tar.gz` bytes (`<= archive.max_packed_bytes`).
    tar_gz: []u8,
    sha256: [64]u8,

    pub fn deinit(self: *PackedPackage, gpa: Allocator) void {
        gpa.free(self.namespace);
        gpa.free(self.name);
        gpa.free(self.version);
        gpa.free(self.origin);
        for (self.files) |f| gpa.free(f.path);
        gpa.free(self.files);
        gpa.free(self.tar_gz);
        self.* = undefined;
    }
};

pub const PackOutcome = union(enum) {
    ok: PackedPackage,
    /// One or more §9/archive checks failed; human-readable diagnostics were
    /// already written to `stderr`.
    refused,
};

/// Validate and deterministically pack the mahina package at `project_root`.
/// Writes clear diagnostics to `stderr` whenever any check fails.
pub const PackOptions = struct {
    /// Process environment map (used to locate default XDG git global ignore
    /// and detect `GIT_DIR` when inside a git repository).
    environ_map: ?*const std.process.Environ.Map = null,
    /// Executable invoked for git ignore checks (overridable in tests to prove
    /// fail-closed behavior when `git` is unavailable inside a git work tree).
    git_executable: []const u8 = "git",
};

pub fn packProject(
    gpa: Allocator,
    io: Io,
    project_root: []const u8,
    stderr: *Io.Writer,
) Allocator.Error!PackOutcome {
    return packProjectWithOptions(gpa, io, project_root, stderr, .{});
}

pub fn packProjectWithOptions(
    gpa: Allocator,
    io: Io,
    project_root: []const u8,
    stderr: *Io.Writer,
    opts: PackOptions,
) Allocator.Error!PackOutcome {
    // 1. Read and validate `mahina.toml` once (reused verbatim when packing so
    //    there is no TOCTOU drift between validation and archive bytes).
    const manifest_path = try std.fs.path.join(gpa, &.{ project_root, "mahina.toml" });
    defer gpa.free(manifest_path);

    const manifest_bytes = Dir.cwd().readFileAlloc(
        io,
        manifest_path,
        gpa,
        .limited(archive.max_manifest_bytes + 1),
    ) catch |err| {
        if (err == error.StreamTooLong) {
            eprint(stderr, "mahina publish: mahina.toml exceeds the {d}-byte limit\n", .{archive.max_manifest_bytes});
            return .refused;
        }
        eprint(stderr, "mahina publish: error: cannot read '{s}': {s}\n", .{ manifest_path, @errorName(err) });
        return .refused;
    };
    defer gpa.free(manifest_bytes);

    if (manifest_bytes.len > archive.max_manifest_bytes) {
        eprint(stderr, "mahina publish: mahina.toml exceeds the {d}-byte limit\n", .{archive.max_manifest_bytes});
        return .refused;
    }

    var parsed = try manifest.parseOwned(gpa, manifest_bytes, .project);
    defer parsed.deinit();

    const m = switch (parsed.result) {
        .ok => |v| v,
        .failed => |f| {
            eprint(stderr, "mahina publish: mahina.toml:{d}:{d}: {s}\n", .{ f.line, f.column, f.message });
            return .refused;
        },
    };

    var had_errors = false;

    var pkg_ns: []const u8 = "";
    var pkg_name: []const u8 = "";
    var pkg_raw_ver: []const u8 = "";
    var own_origin: []const u8 = manifest.default_registry_origin;

    if (m.package) |p| {
        if (p.name) |id| {
            pkg_ns = id.namespace;
            pkg_name = id.name;
            own_origin = m.originFor(id.namespace);
        } else {
            eprint(stderr, "mahina publish: mahina.toml [package] is missing required field 'name'\n", .{});
            had_errors = true;
        }

        if (p.raw_version) |rv| {
            if (ver.parseFull(rv) == null) {
                eprint(
                    stderr,
                    "mahina publish: mahina.toml [package].version '{s}' must be full SemVer (X.Y.Z or X.Y.Z-pre)\n",
                    .{rv},
                );
                had_errors = true;
            } else {
                pkg_raw_ver = rv;
            }
        } else {
            eprint(stderr, "mahina publish: mahina.toml [package] is missing required field 'version'\n", .{});
            had_errors = true;
        }

        if (p.mahina == null) {
            eprint(stderr, "mahina publish: mahina.toml [package] is missing required field 'mahina'\n", .{});
            had_errors = true;
        }

        if (p.license) |lic| {
            if (std.mem.trim(u8, lic, " \t").len == 0) {
                eprint(stderr, "mahina publish: mahina.toml [package].license must not be empty\n", .{});
                had_errors = true;
            }
        } else {
            eprint(stderr, "mahina publish: mahina.toml [package] is missing required field 'license'\n", .{});
            had_errors = true;
        }
    } else {
        eprint(stderr, "mahina publish: mahina.toml is missing a [package] table\n", .{});
        had_errors = true;
    }

    if (m.dependencies.len > manifest.max_publish_dependencies) {
        eprint(
            stderr,
            "mahina publish: mahina.toml has {d} dependencies (limit is {d})\n",
            .{ m.dependencies.len, manifest.max_publish_dependencies },
        );
        had_errors = true;
    }

    for (m.dependencies) |dep| {
        switch (dep.spec) {
            .path => |rel| {
                eprint(
                    stderr,
                    "mahina publish: dependency '{s}' uses local path '{s}', which cannot be published\n",
                    .{ dep.key, rel },
                );
                had_errors = true;
            },
            .registry => |r| {
                if (!std.mem.eql(u8, r.id.namespace, "std") and pkg_ns.len > 0) {
                    const dep_origin = m.originFor(r.id.namespace);
                    if (!std.mem.eql(u8, dep_origin, own_origin)) {
                        eprint(
                            stderr,
                            "mahina publish: dependency '{s}' ({s}/{s}) uses registry '{s}', which differs from this package's registry '{s}' (only the package's own registry and 'std' are allowed)\n",
                            .{ dep.key, r.id.namespace, r.id.name, dep_origin, own_origin },
                        );
                        had_errors = true;
                    }
                }
            },
        }
    }

    // 2. Discover candidate package files (leaving out dot-entries,
    //    mahina-packages.lock, and anything git ignores).
    var collected: std.ArrayList([]u8) = .empty;
    defer {
        for (collected.items) |p| gpa.free(p);
        collected.deinit(gpa);
    }

    const walk_ok = try collectPackageFiles(gpa, io, project_root, &collected, stderr, opts);
    if (!walk_ok) had_errors = true;

    // Sort lexicographically by exact UTF-8/ASCII bytes so packing order is
    // 100% independent of filesystem directory iteration order.
    std.mem.sort([]u8, collected.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    if (collected.items.len > archive.max_files) {
        eprint(
            stderr,
            "mahina publish: package has {d} files (limit is {d})\n",
            .{ collected.items.len, archive.max_files },
        );
        had_errors = true;
    }

    // 3. Structural path checks: required `init.mah`, valid archive paths,
    //    ustar path-length check, case-insensitive uniqueness, file-vs-dir
    //    conflicts, and ambiguous module pairs (`x.mah` beside `x/init.mah`).
    var has_init_mah = false;
    var has_manifest = false;
    var seen_files: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var it = seen_files.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen_files.deinit(gpa);
    }
    var seen_dirs: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer {
        var it = seen_dirs.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen_dirs.deinit(gpa);
    }

    var lower_buf: [512]u8 = undefined;
    var probe_buf: [528]u8 = undefined;

    for (collected.items) |rel_path| {
        if (std.mem.eql(u8, rel_path, "init.mah")) has_init_mah = true;
        if (std.mem.eql(u8, rel_path, "mahina.toml")) has_manifest = true;

        archive.validateArchivePath(rel_path) catch |err| {
            eprint(stderr, "mahina publish: invalid package file path '{s}': {s}\n", .{ rel_path, describePathError(err) });
            had_errors = true;
            continue;
        };

        // Ensure the path fits in a plain POSIX ustar header (prefix <= 155, name <= 100).
        _ = archive.makeUstarHeader(rel_path, 0, '0') catch {
            eprint(stderr, "mahina publish: path '{s}' is too long for a POSIX ustar header\n", .{rel_path});
            had_errors = true;
            continue;
        };

        if (rel_path.len > lower_buf.len) {
            eprint(stderr, "mahina publish: path '{s}' is too long\n", .{rel_path});
            had_errors = true;
            continue;
        }
        const lower = asciiLowerSlice(rel_path, &lower_buf);

        if (seen_dirs.get(lower)) |other| {
            eprint(stderr, "mahina publish: path '{s}' conflicts with directory of '{s}' (ignoring case)\n", .{ rel_path, other });
            had_errors = true;
        }
        if (seen_files.get(lower)) |other| {
            eprint(stderr, "mahina publish: duplicate path '{s}' and '{s}' (paths must be unique ignoring case)\n", .{ other, rel_path });
            had_errors = true;
        }

        // Check parent directories against seen files.
        var slash_pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, lower, slash_pos, '/')) |idx| {
            const dir_prefix = lower[0..idx];
            if (seen_files.get(dir_prefix)) |other| {
                eprint(stderr, "mahina publish: path '{s}' conflicts with file '{s}' (ignoring case)\n", .{ rel_path, other });
                had_errors = true;
            }
            if (!seen_dirs.contains(dir_prefix)) {
                const dir_copy = try gpa.dupe(u8, dir_prefix);
                errdefer gpa.free(dir_copy);
                try seen_dirs.put(gpa, dir_copy, rel_path);
            }
            slash_pos = idx + 1;
        }

        // Ambiguous module pair: `x.mah` beside `x/init.mah` (case-insensitive,
        // at root or in any subdirectory).
        if (std.mem.endsWith(u8, lower, "/init.mah")) {
            const dir_prefix = lower[0 .. lower.len - "/init.mah".len];
            @memcpy(probe_buf[0..dir_prefix.len], dir_prefix);
            @memcpy(probe_buf[dir_prefix.len .. dir_prefix.len + 4], ".mah");
            if (seen_files.get(probe_buf[0 .. dir_prefix.len + 4])) |other| {
                eprint(stderr, "mahina publish: ambiguous module pair '{s}' and '{s}'\n", .{ other, rel_path });
                had_errors = true;
            }
        }
        if (std.mem.endsWith(u8, lower, ".mah")) {
            const stem = lower[0 .. lower.len - ".mah".len];
            @memcpy(probe_buf[0..stem.len], stem);
            @memcpy(probe_buf[stem.len .. stem.len + 9], "/init.mah");
            if (seen_files.get(probe_buf[0 .. stem.len + 9])) |other| {
                eprint(stderr, "mahina publish: ambiguous module pair '{s}' and '{s}'\n", .{ rel_path, other });
                had_errors = true;
            }
        }

        if (!seen_files.contains(lower)) {
            const lower_copy = try gpa.dupe(u8, lower);
            errdefer gpa.free(lower_copy);
            try seen_files.put(gpa, lower_copy, rel_path);
        }
    }

    if (!has_manifest) {
        eprint(stderr, "mahina publish: missing required 'mahina.toml'\n", .{});
        had_errors = true;
    }
    if (!has_init_mah) {
        eprint(stderr, "mahina publish: missing required entry point 'init.mah'\n", .{});
        had_errors = true;
    }

    // 4. Read every file, enforce the 32 MiB unpacked ceiling, and compile-check
    //    + format-check every `.mah` file.
    var root_dir = Dir.cwd().openDir(io, project_root, .{}) catch |err| {
        eprint(stderr, "mahina publish: error: cannot open '{s}': {s}\n", .{ project_root, @errorName(err) });
        return .refused;
    };
    defer root_dir.close(io);

    const LoadedFile = struct {
        rel_path: []const u8,
        /// Owned unless `is_manifest_alias` is true (reuses `manifest_bytes`).
        bytes: []const u8,
        owned: ?[]u8 = null,
    };

    var loaded: std.ArrayList(LoadedFile) = .empty;
    defer {
        for (loaded.items) |lf| {
            if (lf.owned) |b| gpa.free(b);
        }
        loaded.deinit(gpa);
    }

    var unpacked_bytes: u64 = 0;

    for (collected.items) |rel_path| {
        if (std.mem.eql(u8, rel_path, "mahina.toml")) {
            unpacked_bytes += manifest_bytes.len;
            if (unpacked_bytes > archive.max_unpacked_bytes) {
                eprint(stderr, "mahina publish: package exceeds the 32 MiB unpacked size limit\n", .{});
                return .refused;
            }
            try loaded.append(gpa, .{
                .rel_path = rel_path,
                .bytes = manifest_bytes,
                .owned = null,
            });
            continue;
        }

        const is_mah = std.mem.endsWith(u8, rel_path, ".mah");
        const remaining: usize = @intCast(archive.max_unpacked_bytes - unpacked_bytes);
        const read_cap: usize = @min(remaining +| 1, mahina.io.max_source_bytes);

        if (is_mah) {
            const src_z = root_dir.readFileAllocOptions(
                io,
                rel_path,
                gpa,
                .limited(read_cap),
                .of(u8),
                0,
            ) catch |err| {
                if (err == error.StreamTooLong) {
                    eprint(stderr, "mahina publish: package exceeds the 32 MiB unpacked size limit (reading '{s}')\n", .{rel_path});
                    return .refused;
                }
                eprint(stderr, "mahina publish: error: cannot read '{s}': {s}\n", .{ rel_path, @errorName(err) });
                had_errors = true;
                continue;
            };
            // Free `src_z` through `loaded` (as a raw `[]u8` slice including sentinel?
            // Note: `readFileAllocOptions` with sentinel 0 allocates `len + 1` bytes,
            // so we must free it as `[:0]u8` via `gpa.free(src_z)` — keep a clean
            // copy or free directly after checks? To avoid sentinel mismatch on free,
            // keep `src_z` until after checks, and store a non-sentinel dupe or
            // slice-with-sentinel. Better: free `src_z` right here after copying or
            // allocate `len + 1` and free with `freeSentinel`! Actually `gpa.dupe(u8, src_z)`
            // costs at most 32 MiB; even simpler: store `owned_z: ?[:0]u8`!)
            if (unpacked_bytes + src_z.len > archive.max_unpacked_bytes) {
                gpa.free(src_z);
                eprint(stderr, "mahina publish: package exceeds the 32 MiB unpacked size limit\n", .{});
                return .refused;
            }
            unpacked_bytes += src_z.len;

            // Compile check + format check.
            if (!try checkMahSource(gpa, rel_path, src_z, stderr)) {
                had_errors = true;
            }

            // Dupe plain slice for `loaded` and free the NUL-terminated buffer.
            const plain = try gpa.dupe(u8, src_z);
            gpa.free(src_z);
            errdefer gpa.free(plain);
            try loaded.append(gpa, .{
                .rel_path = rel_path,
                .bytes = plain,
                .owned = plain,
            });
        } else {
            const raw = root_dir.readFileAlloc(io, rel_path, gpa, .limited(read_cap)) catch |err| {
                if (err == error.StreamTooLong) {
                    eprint(stderr, "mahina publish: package exceeds the 32 MiB unpacked size limit (reading '{s}')\n", .{rel_path});
                    return .refused;
                }
                eprint(stderr, "mahina publish: error: cannot read '{s}': {s}\n", .{ rel_path, @errorName(err) });
                had_errors = true;
                continue;
            };
            if (unpacked_bytes + raw.len > archive.max_unpacked_bytes) {
                gpa.free(raw);
                eprint(stderr, "mahina publish: package exceeds the 32 MiB unpacked size limit\n", .{});
                return .refused;
            }
            unpacked_bytes += raw.len;
            try loaded.append(gpa, .{
                .rel_path = rel_path,
                .bytes = raw,
                .owned = raw,
            });
        }
    }

    if (had_errors) return .refused;

    // 5. Pack deterministically as single-member gzipped POSIX.1-1988 ustar.
    const entries = try gpa.alloc(archive.BuildEntry, loaded.items.len);
    defer gpa.free(entries);
    for (loaded.items, 0..) |lf, i| {
        entries[i] = .{ .path = lf.rel_path, .content = lf.bytes };
    }

    const tar_gz = archive.buildTarGzWithOptions(gpa, entries, .default) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidPath => {
            eprint(stderr, "mahina publish: error: archive path rejected while packing\n", .{});
            return .refused;
        },
        error.WriteFailed => {
            eprint(stderr, "mahina publish: error: failed to compress package archive\n", .{});
            return .refused;
        },
    };
    errdefer gpa.free(tar_gz);

    if (tar_gz.len > archive.max_packed_bytes) {
        eprint(
            stderr,
            "mahina publish: packed archive is {d} bytes (exceeds the 4 MiB / {d}-byte limit)\n",
            .{ tar_gz.len, archive.max_packed_bytes },
        );
        gpa.free(tar_gz);
        return .refused;
    }

    // Self-verify against our own archive validator (identical rules to gothab).
    var verified = archive.validateSlice(gpa, tar_gz) catch |err| {
        eprint(stderr, "mahina publish: internal error: packed archive failed self-validation ({s})\n", .{@errorName(err)});
        gpa.free(tar_gz);
        return .refused;
    };
    verified.deinit();

    // Build returned metadata and sorted file summary.
    const out_files = try gpa.alloc(PackedFile, loaded.items.len);
    var built_files: usize = 0;
    errdefer {
        for (out_files[0..built_files]) |f| gpa.free(f.path);
        gpa.free(out_files);
    }
    for (loaded.items, 0..) |lf, i| {
        out_files[i] = .{
            .path = try gpa.dupe(u8, lf.rel_path),
            .size = lf.bytes.len,
        };
        built_files += 1;
    }

    const ns_owned = try gpa.dupe(u8, pkg_ns);
    errdefer gpa.free(ns_owned);
    const name_owned = try gpa.dupe(u8, pkg_name);
    errdefer gpa.free(name_owned);
    const ver_owned = try gpa.dupe(u8, pkg_raw_ver);
    errdefer gpa.free(ver_owned);
    const orig_owned = try gpa.dupe(u8, own_origin);
    errdefer gpa.free(orig_owned);

    return .{ .ok = .{
        .namespace = ns_owned,
        .name = name_owned,
        .version = ver_owned,
        .origin = orig_owned,
        .files = out_files,
        .unpacked_bytes = unpacked_bytes,
        .tar_gz = tar_gz,
        .sha256 = cache.sha256HexBytes(tar_gz),
    } };
}

// ---------------------------------------------------------------------------
// Compile & format checks for `.mah` source files
// ---------------------------------------------------------------------------

fn checkMahSource(
    gpa: Allocator,
    rel_path: []const u8,
    source: [:0]const u8,
    stderr: *Io.Writer,
) Allocator.Error!bool {
    var ok = true;

    // 1. Parse and compile (matches how `require` compiles a module: vararg root
    //    and standard builtin global names).
    {
        var diags = Diagnostics.init(gpa);
        defer diags.deinit();

        var tree = mahina.parser.parse(gpa, source, &diags) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                reportDiagnostics(stderr, rel_path, &diags, "syntax error");
                return false;
            },
        };
        defer tree.deinit();
        if (diags.hasErrors()) {
            reportDiagnostics(stderr, rel_path, &diags, "syntax error");
            return false;
        }

        var heap = mahina.gc.Heap.init(gpa);
        defer heap.deinit();

        var chunk = mahina.compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
            .known_globals = &mahina.interp.builtin_global_names,
            .chunk_name = rel_path,
            .vararg_root = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CompileError => {
                reportDiagnostics(stderr, rel_path, &diags, "compile error");
                return false;
            },
        };
        defer chunk.deinit();
        if (diags.hasErrors()) {
            reportDiagnostics(stderr, rel_path, &diags, "compile error");
            return false;
        }
    }

    // 2. Format check (`mahina fmt --check`, doc 92 §9).
    {
        var fmt_diags = Diagnostics.init(gpa);
        defer fmt_diags.deinit();

        const formatted = mahina.format.format(gpa, source, &fmt_diags) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => {
                reportDiagnostics(stderr, rel_path, &fmt_diags, "syntax error");
                return false;
            },
            error.UnplacedComment => {
                eprint(stderr, "mahina publish: {s}: formatter refused file (unplaced comment; run 'mahina fmt --check')\n", .{rel_path});
                return false;
            },
        };
        defer gpa.free(formatted);

        if (!std.mem.eql(u8, source, formatted)) {
            eprint(stderr, "mahina publish: {s}: not formatted (run 'mahina fmt')\n", .{rel_path});
            ok = false;
        }
    }

    return ok;
}

fn reportDiagnostics(stderr: *Io.Writer, rel_path: []const u8, diags: *const Diagnostics, fallback: []const u8) void {
    var printed: usize = 0;
    for (diags.list.items) |d| {
        if (d.severity != .@"error") continue;
        eprint(stderr, "mahina publish: {s}:{d}: {s}\n", .{
            rel_path, d.line, d.message,
        });
        printed += 1;
    }
    if (printed == 0) {
        eprint(stderr, "mahina publish: {s}: {s}\n", .{ rel_path, fallback });
    }
}

// ---------------------------------------------------------------------------
// Directory traversal + gitignore exclusion
// ---------------------------------------------------------------------------

const WalkEntry = struct {
    rel_path: []u8,
    name: []const u8, // slice into `rel_path`
    kind: Io.File.Kind,
    is_root: bool,
};

fn collectPackageFiles(
    gpa: Allocator,
    io: Io,
    project_root: []const u8,
    out: *std.ArrayList([]u8),
    stderr: *Io.Writer,
    opts: PackOptions,
) Allocator.Error!bool {
    var root_dir = Dir.cwd().openDir(io, project_root, .{ .iterate = true }) catch |err| {
        eprint(stderr, "mahina publish: error: cannot open '{s}': {s}\n", .{ project_root, @errorName(err) });
        return false;
    };
    defer root_dir.close(io);

    var fallback_ignore = FallbackGitIgnore.init(gpa);
    defer fallback_ignore.deinit();

    var git_mode = try probeGitWorkTree(gpa, io, project_root, &fallback_ignore, stderr, opts);
    defer git_mode.deinit(gpa);
    if (git_mode == .failed) return false;

    var cur_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (cur_dirs.items) |d| gpa.free(d);
        cur_dirs.deinit(gpa);
    }
    try cur_dirs.append(gpa, try gpa.dupe(u8, ""));

    var ok = true;

    while (cur_dirs.items.len > 0) {
        var next_dirs: std.ArrayList([]u8) = .empty;
        errdefer {
            for (next_dirs.items) |d| gpa.free(d);
            next_dirs.deinit(gpa);
        }

        var level_entries: std.ArrayList(WalkEntry) = .empty;
        defer {
            for (level_entries.items) |e| gpa.free(e.rel_path);
            level_entries.deinit(gpa);
        }

        for (cur_dirs.items) |dir_rel| {
            const is_root = dir_rel.len == 0;
            switch (git_mode) {
                .no_git => try fallback_ignore.loadForDir(io, root_dir, dir_rel, dir_rel),
                .git_parent_ignored => |*gpi| {
                    const base = if (is_root)
                        try gpa.dupe(u8, gpi.pkg_prefix)
                    else
                        try std.fmt.allocPrint(gpa, "{s}/{s}", .{ gpi.pkg_prefix, dir_rel });
                    defer gpa.free(base);
                    try fallback_ignore.loadForDir(io, root_dir, dir_rel, base);
                },
                .git_check_ignore, .failed => {},
            }

            var sub = if (is_root)
                root_dir
            else
                root_dir.openDir(io, dir_rel, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                    eprint(stderr, "mahina publish: error: cannot open directory '{s}': {s}\n", .{ dir_rel, @errorName(err) });
                    ok = false;
                    continue;
                };
            defer if (!is_root) sub.close(io);

            var it = sub.iterate();
            while (it.next(io) catch |err| {
                eprint(stderr, "mahina publish: error: reading directory '{s}': {s}\n", .{
                    if (is_root) "." else dir_rel,
                    @errorName(err),
                });
                ok = false;
                break;
            }) |entry| {
                // Skip dot-prefixed entries (`.git`, `.gothab`, `.github`, `.gitignore`, etc.)
                // and root-level `mahina-packages.lock`.
                if (entry.name.len == 0 or entry.name[0] == '.') continue;
                if (is_root and std.mem.eql(u8, entry.name, pkg.lockfile.file_name)) continue;

                const rel = if (is_root)
                    try gpa.dupe(u8, entry.name)
                else
                    try std.fmt.allocPrint(gpa, "{s}/{s}", .{ dir_rel, entry.name });
                errdefer gpa.free(rel);

                const name_slice = if (is_root) rel else rel[dir_rel.len + 1 ..];
                try level_entries.append(gpa, .{
                    .rel_path = rel,
                    .name = name_slice,
                    .kind = entry.kind,
                    .is_root = is_root,
                });
            }
        }

        // Batch-filter gitignored entries for this depth level.
        var ignored_set: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = ignored_set.keyIterator();
            while (it.next()) |k| gpa.free(k.*);
            ignored_set.deinit(gpa);
        }

        if (level_entries.items.len > 0) {
            switch (git_mode) {
                .git_check_ignore => {
                    const git_ok = try runGitCheckIgnore(
                        gpa,
                        io,
                        opts.git_executable,
                        project_root,
                        level_entries.items,
                        &ignored_set,
                        stderr,
                    );
                    if (!git_ok) {
                        for (next_dirs.items) |d| gpa.free(d);
                        next_dirs.deinit(gpa);
                        return false;
                    }
                },
                .git_parent_ignored => |*gpi| {
                    for (level_entries.items) |e| {
                        // Tracked files (and directories containing tracked files)
                        // are never ignored by git.
                        if (e.kind == .directory) {
                            if (gpi.hasTrackedUnder(e.rel_path)) continue;
                        } else {
                            if (gpi.tracked.contains(e.rel_path)) continue;
                        }
                        const full_rel = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ gpi.pkg_prefix, e.rel_path });
                        defer gpa.free(full_rel);
                        if (fallback_ignore.isIgnored(full_rel, e.kind == .directory)) {
                            const k = try gpa.dupe(u8, e.rel_path);
                            errdefer gpa.free(k);
                            try ignored_set.put(gpa, k, {});
                        }
                    }
                },
                .no_git => {
                    for (level_entries.items) |e| {
                        if (fallback_ignore.isIgnored(e.rel_path, e.kind == .directory)) {
                            const k = try gpa.dupe(u8, e.rel_path);
                            errdefer gpa.free(k);
                            try ignored_set.put(gpa, k, {});
                        }
                    }
                },
                .failed => unreachable,
            }
        }

        for (level_entries.items) |e| {
            if (ignored_set.contains(e.rel_path)) continue;

            switch (e.kind) {
                .directory => {
                    try next_dirs.append(gpa, try gpa.dupe(u8, e.rel_path));
                },
                .file => {
                    if (isCandidatePackageFile(e.name, e.is_root)) {
                        try out.append(gpa, try gpa.dupe(u8, e.rel_path));
                    }
                },
                .sym_link => {
                    // Refuse symlinks on package files or directories (if the target is a dir
                    // or a package file, or broken symlink named like a package file/dir).
                    const is_dir_target = blk: {
                        const st = root_dir.statFile(io, e.rel_path, .{ .follow_symlinks = true }) catch break :blk false;
                        break :blk st.kind == .directory;
                    };
                    if (is_dir_target or isCandidatePackageFile(e.name, e.is_root)) {
                        eprint(stderr, "mahina publish: '{s}': symbolic links are not allowed in a package\n", .{e.rel_path});
                        ok = false;
                    }
                },
                else => {
                    if (isCandidatePackageFile(e.name, e.is_root)) {
                        eprint(stderr, "mahina publish: '{s}': only regular files are allowed in a package\n", .{e.rel_path});
                        ok = false;
                    }
                },
            }
        }

        for (cur_dirs.items) |d| gpa.free(d);
        cur_dirs.deinit(gpa);
        cur_dirs = next_dirs;
    }

    return ok;
}

fn isCandidatePackageFile(name: []const u8, is_root: bool) bool {
    if (std.mem.endsWith(u8, name, ".mah")) return true;
    if (!is_root) return false;
    return std.mem.eql(u8, name, "mahina.toml") or archive.isAllowedRootDoc(name);
}

const GitParentIgnored = struct {
    /// Relative path of `project_root` from git `toplevel`, using `/` separators.
    pkg_prefix: []u8,
    /// Tracked paths relative to `project_root` (never ignored by git).
    tracked: std.StringHashMapUnmanaged(void),

    fn deinit(self: *GitParentIgnored, gpa: Allocator) void {
        gpa.free(self.pkg_prefix);
        var it = self.tracked.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        self.tracked.deinit(gpa);
    }

    fn hasTrackedUnder(self: *const GitParentIgnored, dir_rel: []const u8) bool {
        var it = self.tracked.keyIterator();
        while (it.next()) |k| {
            const p = k.*;
            if (p.len > dir_rel.len and std.mem.startsWith(u8, p, dir_rel) and p[dir_rel.len] == '/') {
                return true;
            }
        }
        return false;
    }
};

const GitIgnoreMode = union(enum) {
    no_git,
    git_check_ignore,
    git_parent_ignored: GitParentIgnored,
    failed,

    fn deinit(self: *GitIgnoreMode, gpa: Allocator) void {
        switch (self.*) {
            .git_parent_ignored => |*gpi| gpi.deinit(gpa),
            .no_git, .git_check_ignore, .failed => {},
        }
    }
};

fn hasGitWorkTreeMarker(gpa: Allocator, io: Io, project_root: []const u8, environ_map: ?*const std.process.Environ.Map) Allocator.Error!bool {
    if (environ_map) |env| {
        if (env.get("GIT_DIR")) |gd| {
            if (gd.len > 0) return true;
        }
    }
    const resolved = try realPathOrResolveAlloc(gpa, io, project_root);
    defer gpa.free(resolved);

    var cur: []const u8 = resolved;
    while (true) {
        const candidate = try std.fs.path.join(gpa, &.{ cur, ".git" });
        defer gpa.free(candidate);
        if (Dir.cwd().statFile(io, candidate, .{})) |_| {
            return true;
        } else |_| {}
        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        cur = parent;
    }
    return false;
}

fn realPathOrResolveAlloc(gpa: Allocator, io: Io, path: []const u8) Allocator.Error![]u8 {
    if (Dir.cwd().realPathFileAlloc(io, path, gpa)) |rp| {
        defer gpa.free(rp);
        return gpa.dupe(u8, rp);
    } else |_| {
        return std.fs.path.resolveAlloc(gpa, &.{path});
    }
}

fn normalizeSlashesAlloc(gpa: Allocator, path: []const u8) Allocator.Error![]u8 {
    const out = try gpa.dupe(u8, path);
    for (out) |*b| {
        if (b.* == '\\') b.* = '/';
    }
    return out;
}

fn probeGitWorkTree(
    gpa: Allocator,
    io: Io,
    project_root: []const u8,
    fallback_ignore: *FallbackGitIgnore,
    stderr: *Io.Writer,
    opts: PackOptions,
) Allocator.Error!GitIgnoreMode {
    const has_marker = try hasGitWorkTreeMarker(gpa, io, project_root, opts.environ_map);

    const res = std.process.run(gpa, io, .{
        .argv = &.{ opts.git_executable, "rev-parse", "--is-inside-work-tree", "--show-toplevel", "--git-path", "info/exclude" },
        .cwd = .{ .path = project_root },
        .stdout_limit = .limited(8192),
        .stderr_limit = .limited(2048),
    }) catch |err| {
        if (has_marker) {
            eprint(
                stderr,
                "mahina publish: error: package is inside a git repository, but '{s}' could not be executed ({s}); refusing to pack without gitignore checks\n",
                .{ opts.git_executable, @errorName(err) },
            );
            return .failed;
        }
        return .no_git;
    };
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) {
            if (has_marker) {
                eprint(
                    stderr,
                    "mahina publish: error: package is inside a git repository, but 'git rev-parse' failed (exit {d}): {s}\n",
                    .{ code, std.mem.trim(u8, res.stderr, " \r\n\t") },
                );
                return .failed;
            }
            return .no_git;
        },
        else => {
            if (has_marker) {
                eprint(stderr, "mahina publish: error: 'git rev-parse' terminated abnormally\n", .{});
                return .failed;
            }
            return .no_git;
        },
    }

    var lines = std.mem.splitScalar(u8, res.stdout, '\n');
    const inside_line = std.mem.trim(u8, lines.next() orelse "", " \r\n\t");
    if (!std.mem.eql(u8, inside_line, "true")) return .no_git;

    const toplevel_raw = std.mem.trim(u8, lines.next() orelse "", " \r\n\t");
    const info_excl_raw = std.mem.trim(u8, lines.next() orelse "", " \r\n\t");
    if (toplevel_raw.len == 0) {
        eprint(stderr, "mahina publish: error: 'git rev-parse --show-toplevel' returned empty output\n", .{});
        return .failed;
    }

    // Check whether `project_root` itself is ignored by a parent rule.
    // Exit 1 = not ignored (normal git check-ignore mode);
    // Exit 0 = ignored by parent rule (preserve all other git ignore rules);
    // Any other exit or spawn error = fail closed.
    const ign = std.process.run(gpa, io, .{
        .argv = &.{ opts.git_executable, "check-ignore", "--no-index", "--quiet", "." },
        .cwd = .{ .path = project_root },
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(2048),
    }) catch |err| {
        eprint(stderr, "mahina publish: error: failed to execute 'git check-ignore': {s}\n", .{@errorName(err)});
        return .failed;
    };
    defer gpa.free(ign.stdout);
    defer gpa.free(ign.stderr);

    const dot_ignored = switch (ign.term) {
        .exited => |code| switch (code) {
            1 => false,
            0 => true,
            else => {
                eprint(
                    stderr,
                    "mahina publish: error: 'git check-ignore --quiet .' failed (exit {d}): {s}\n",
                    .{ code, std.mem.trim(u8, ign.stderr, " \r\n\t") },
                );
                return .failed;
            },
        },
        else => {
            eprint(stderr, "mahina publish: error: 'git check-ignore --quiet .' terminated abnormally\n", .{});
            return .failed;
        },
    };

    if (!dot_ignored) return .git_check_ignore;

    // `project_root` itself is matched by an enclosing rule (e.g. parent
    // `.gitignore` lists `pkg/` alongside `*.secret.mah`). Delegating directly
    // to `git check-ignore` would short-circuit on the parent `pkg/` rule for
    // every file inside `project_root`, while dropping back to only
    // `project_root/.gitignore` would lose parent, `.git/info/exclude`, and
    // global ignore rules. Instead, load all of git's ignore sources in exact
    // precedence order (global -> info/exclude -> ancestor .gitignore files ->
    // local/nested .gitignore files) and evaluate paths relative to `toplevel`
    // without re-applying the ancestor directory rule to `project_root` itself.
    const real_top = try realPathOrResolveAlloc(gpa, io, toplevel_raw);
    defer gpa.free(real_top);
    const real_proj = try realPathOrResolveAlloc(gpa, io, project_root);
    defer gpa.free(real_proj);

    const top_norm = try normalizeSlashesAlloc(gpa, real_top);
    defer gpa.free(top_norm);
    const proj_norm = try normalizeSlashesAlloc(gpa, real_proj);
    defer gpa.free(proj_norm);

    const top_trimmed = std.mem.trimEnd(u8, top_norm, "/");
    const proj_trimmed = std.mem.trimEnd(u8, proj_norm, "/");
    if (!std.mem.startsWith(u8, proj_trimmed, top_trimmed) or
        proj_trimmed.len <= top_trimmed.len or
        proj_trimmed[top_trimmed.len] != '/')
    {
        eprint(stderr, "mahina publish: error: package directory '{s}' is not inside git toplevel '{s}'\n", .{ proj_trimmed, top_trimmed });
        return .failed;
    }
    const pkg_prefix = try gpa.dupe(u8, proj_trimmed[top_trimmed.len + 1 ..]);
    errdefer gpa.free(pkg_prefix);

    // 1. Global excludes (`core.excludesFile`, or default XDG/HOME `git/ignore`).
    const cfg = std.process.run(gpa, io, .{
        .argv = &.{ opts.git_executable, "config", "--path", "--get", "core.excludesFile" },
        .cwd = .{ .path = project_root },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(2048),
    }) catch |err| {
        eprint(stderr, "mahina publish: error: failed to run 'git config core.excludesFile': {s}\n", .{@errorName(err)});
        return .failed;
    };
    defer gpa.free(cfg.stdout);
    defer gpa.free(cfg.stderr);

    switch (cfg.term) {
        .exited => |code| switch (code) {
            0 => {
                const excl_path = std.mem.trim(u8, cfg.stdout, " \r\n\t");
                if (excl_path.len > 0) {
                    try fallback_ignore.loadAbsFile(io, excl_path, "");
                }
            },
            1 => {
                if (opts.environ_map) |env| {
                    if (env.get("XDG_CONFIG_HOME")) |xdg| {
                        if (xdg.len > 0) {
                            const p = try std.fs.path.join(gpa, &.{ xdg, "git", "ignore" });
                            defer gpa.free(p);
                            try fallback_ignore.loadAbsFile(io, p, "");
                        }
                    } else if (env.get("HOME")) |home| {
                        if (home.len > 0) {
                            const p = try std.fs.path.join(gpa, &.{ home, ".config", "git", "ignore" });
                            defer gpa.free(p);
                            try fallback_ignore.loadAbsFile(io, p, "");
                        }
                    }
                }
            },
            else => {
                eprint(
                    stderr,
                    "mahina publish: error: 'git config --get core.excludesFile' failed (exit {d}): {s}\n",
                    .{ code, std.mem.trim(u8, cfg.stderr, " \r\n\t") },
                );
                return .failed;
            },
        },
        else => {
            eprint(stderr, "mahina publish: error: 'git config --get core.excludesFile' terminated abnormally\n", .{});
            return .failed;
        },
    }

    // 2. Repository-local `<git-dir>/info/exclude`.
    if (info_excl_raw.len > 0) {
        const info_excl_abs = try std.fs.path.resolveAlloc(gpa, &.{ project_root, info_excl_raw });
        defer gpa.free(info_excl_abs);
        try fallback_ignore.loadAbsFile(io, info_excl_abs, "");
    }

    // 3. Ancestor `.gitignore` files from `toplevel` down to the parent of
    //    `project_root` (BFS loads `project_root/.gitignore` and nested ones).
    {
        const top_gi = try std.fs.path.join(gpa, &.{ real_top, ".gitignore" });
        defer gpa.free(top_gi);
        try fallback_ignore.loadAbsFile(io, top_gi, "");
    }
    {
        var scan_idx: usize = 0;
        while (std.mem.indexOfScalarPos(u8, pkg_prefix, scan_idx, '/')) |slash| {
            const anc_rel = pkg_prefix[0..slash];
            const anc_gi = try std.fs.path.join(gpa, &.{ real_top, anc_rel, ".gitignore" });
            defer gpa.free(anc_gi);
            try fallback_ignore.loadAbsFile(io, anc_gi, anc_rel);
            scan_idx = slash + 1;
        }
    }

    // 4. Tracked files under `project_root` (git never ignores tracked files).
    var tracked: std.StringHashMapUnmanaged(void) = .empty;
    errdefer {
        var it = tracked.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        tracked.deinit(gpa);
    }
    const lsf = std.process.run(gpa, io, .{
        .argv = &.{ opts.git_executable, "ls-files", "-z" },
        .cwd = .{ .path = project_root },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(2048),
    }) catch |err| {
        eprint(stderr, "mahina publish: error: failed to run 'git ls-files': {s}\n", .{@errorName(err)});
        return .failed;
    };
    defer gpa.free(lsf.stdout);
    defer gpa.free(lsf.stderr);
    switch (lsf.term) {
        .exited => |code| if (code != 0) {
            eprint(
                stderr,
                "mahina publish: error: 'git ls-files -z' failed (exit {d}): {s}\n",
                .{ code, std.mem.trim(u8, lsf.stderr, " \r\n\t") },
            );
            return .failed;
        },
        else => {
            eprint(stderr, "mahina publish: error: 'git ls-files -z' terminated abnormally\n", .{});
            return .failed;
        },
    }
    var tr_it = std.mem.splitScalar(u8, lsf.stdout, 0);
    while (tr_it.next()) |raw| {
        if (raw.len == 0) continue;
        const norm = try normalizeSlashesAlloc(gpa, raw);
        if (tracked.contains(norm)) {
            gpa.free(norm);
        } else {
            try tracked.put(gpa, norm, {});
        }
    }

    return .{ .git_parent_ignored = .{
        .pkg_prefix = pkg_prefix,
        .tracked = tracked,
    } };
}

fn runGitCheckIgnore(
    gpa: Allocator,
    io: Io,
    git_executable: []const u8,
    project_root: []const u8,
    entries: []const WalkEntry,
    ignored_set: *std.StringHashMapUnmanaged(void),
    stderr: *Io.Writer,
) Allocator.Error!bool {
    // Prefix every path with `./` so filenames starting with `:` (such as
    // `:(exclude)notes.txt`) can never trigger git pathspec magic (note:
    // `GIT_LITERAL_PATHSPECS=1` / `--literal-pathspecs` is rejected by
    // `git check-ignore` itself with exit 128). Append `/` to directories so
    // directory-only `.gitignore` rules (like `build/`) match reliably.
    var stdin_buf: std.ArrayList(u8) = .empty;
    defer stdin_buf.deinit(gpa);
    for (entries) |e| {
        try stdin_buf.appendSlice(gpa, "./");
        try stdin_buf.appendSlice(gpa, e.rel_path);
        if (e.kind == .directory) try stdin_buf.append(gpa, '/');
        try stdin_buf.append(gpa, 0);
    }

    var child = std.process.spawn(io, .{
        .argv = &.{ git_executable, "check-ignore", "--stdin", "-z" },
        .cwd = .{ .path = project_root },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| {
        eprint(stderr, "mahina publish: error: failed to spawn '{s} check-ignore': {s}\n", .{ git_executable, @errorName(err) });
        return false;
    };
    errdefer child.kill(io);

    // Feed stdin and drain stderr concurrently while draining stdout so large
    // directory batches can never deadlock on OS pipe buffers.
    const WriterCtx = struct {
        io: Io,
        file: Io.File,
        data: []const u8,

        fn run(ctx: @This()) void {
            ctx.file.writeStreamingAll(ctx.io, ctx.data) catch {};
            ctx.file.close(ctx.io);
        }
    };
    const ErrReaderCtx = struct {
        io: Io,
        file: Io.File,
        buf: [2048]u8 = undefined,
        len: usize = 0,

        fn run(ctx: *@This()) void {
            var rbuf: [1024]u8 = undefined;
            var r = ctx.file.reader(ctx.io, &rbuf);
            var chunk: [512]u8 = undefined;
            while (true) {
                const n = r.interface.readSliceShort(&chunk) catch break;
                if (n == 0) break;
                const avail = ctx.buf.len - ctx.len;
                if (avail > 0) {
                    const take = @min(n, avail);
                    @memcpy(ctx.buf[ctx.len .. ctx.len + take], chunk[0..take]);
                    ctx.len += take;
                }
            }
        }
    };

    var writer_thread: ?std.Thread = null;
    if (child.stdin) |sin| {
        child.stdin = null;
        writer_thread = std.Thread.spawn(.{}, WriterCtx.run, .{WriterCtx{
            .io = io,
            .file = sin,
            .data = stdin_buf.items,
        }}) catch blk: {
            sin.writeStreamingAll(io, stdin_buf.items) catch {};
            sin.close(io);
            break :blk null;
        };
    }

    var err_ctx: ErrReaderCtx = .{
        .io = io,
        .file = undefined,
    };
    var err_thread: ?std.Thread = null;
    if (child.stderr) |serr| {
        err_ctx.file = serr;
        err_thread = std.Thread.spawn(.{}, ErrReaderCtx.run, .{&err_ctx}) catch null;
    }

    var stdout_bytes: std.ArrayList(u8) = .empty;
    defer stdout_bytes.deinit(gpa);
    if (child.stdout) |sout| {
        var rbuf: [4096]u8 = undefined;
        var r = sout.reader(io, &rbuf);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = r.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try stdout_bytes.appendSlice(gpa, chunk[0..n]);
        }
    }

    if (writer_thread) |t| t.join();
    if (err_thread) |t| t.join();
    const term = child.wait(io) catch |err| {
        eprint(stderr, "mahina publish: error: waiting for 'git check-ignore' failed: {s}\n", .{@errorName(err)});
        return false;
    };

    // git check-ignore exits 0 when one or more paths are ignored, 1 when none are.
    // Any other exit code or abnormal termination fails closed.
    switch (term) {
        .exited => |code| switch (code) {
            0 => {},
            1 => return true,
            else => {
                const err_msg = std.mem.trim(u8, err_ctx.buf[0..err_ctx.len], " \r\n\t");
                if (err_msg.len > 0) {
                    eprint(stderr, "mahina publish: error: 'git check-ignore' failed (exit {d}): {s}\n", .{ code, err_msg });
                } else {
                    eprint(stderr, "mahina publish: error: 'git check-ignore' failed (exit {d})\n", .{code});
                }
                return false;
            },
        },
        else => {
            eprint(stderr, "mahina publish: error: 'git check-ignore' terminated abnormally\n", .{});
            return false;
        },
    }

    var it = std.mem.splitScalar(u8, stdout_bytes.items, 0);
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        const without_prefix = if (std.mem.startsWith(u8, raw, "./")) raw[2..] else raw;
        const clean = std.mem.trimEnd(u8, without_prefix, "/");
        if (clean.len == 0) continue;
        if (!ignored_set.contains(clean)) {
            const dup = try gpa.dupe(u8, clean);
            errdefer gpa.free(dup);
            try ignored_set.put(gpa, dup, {});
        }
    }
    return true;
}

// ---------------------------------------------------------------------------
// Built-in `.gitignore` matcher (used when the package is not in a git repo)
// ---------------------------------------------------------------------------

const IgnoreRule = struct {
    /// Directory prefix where the `.gitignore` lived (`""` for root, `"sub"` for `sub/.gitignore`).
    base_dir: []u8,
    pattern: []u8,
    negated: bool,
    dir_only: bool,
    anchored: bool,
};

const FallbackGitIgnore = struct {
    gpa: Allocator,
    rules: std.ArrayList(IgnoreRule) = .empty,

    fn init(gpa: Allocator) FallbackGitIgnore {
        return .{ .gpa = gpa };
    }

    fn deinit(self: *FallbackGitIgnore) void {
        for (self.rules.items) |r| {
            self.gpa.free(r.base_dir);
            self.gpa.free(r.pattern);
        }
        self.rules.deinit(self.gpa);
    }

    fn loadForDir(self: *FallbackGitIgnore, io: Io, root_dir: Dir, dir_rel: []const u8, base_dir: []const u8) Allocator.Error!void {
        const gi_path = if (dir_rel.len == 0)
            try self.gpa.dupe(u8, ".gitignore")
        else
            try std.fmt.allocPrint(self.gpa, "{s}/.gitignore", .{dir_rel});
        defer self.gpa.free(gi_path);

        const data = root_dir.readFileAlloc(io, gi_path, self.gpa, .limited(256 * 1024)) catch return;
        defer self.gpa.free(data);
        try self.loadBytes(base_dir, data);
    }

    fn loadAbsFile(self: *FallbackGitIgnore, io: Io, abs_path: []const u8, base_dir: []const u8) Allocator.Error!void {
        const data = Dir.cwd().readFileAlloc(io, abs_path, self.gpa, .limited(256 * 1024)) catch return;
        defer self.gpa.free(data);
        try self.loadBytes(base_dir, data);
    }

    fn loadBytes(self: *FallbackGitIgnore, base_dir: []const u8, data: []const u8) Allocator.Error!void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            var line = std.mem.trimEnd(u8, raw_line, "\r");
            // Trim unescaped trailing spaces.
            while (line.len > 0 and line[line.len - 1] == ' ') {
                if (line.len >= 2 and line[line.len - 2] == '\\') break;
                line = line[0 .. line.len - 1];
            }
            if (line.len == 0 or line[0] == '#') continue;

            var negated = false;
            if (line[0] == '!') {
                negated = true;
                line = line[1..];
            } else if (line.len >= 2 and line[0] == '\\' and (line[1] == '#' or line[1] == '!')) {
                line = line[1..];
            }
            if (line.len == 0) continue;

            var dir_only = false;
            if (line[line.len - 1] == '/') {
                dir_only = true;
                line = line[0 .. line.len - 1];
            }
            if (line.len == 0) continue;

            var anchored = false;
            if (line[0] == '/') {
                anchored = true;
                line = line[1..];
            } else if (std.mem.indexOfScalar(u8, line, '/') != null) {
                anchored = true;
            }
            if (line.len == 0) continue;

            const base_copy = try self.gpa.dupe(u8, base_dir);
            errdefer self.gpa.free(base_copy);
            const pat_copy = try self.gpa.dupe(u8, line);
            errdefer self.gpa.free(pat_copy);

            try self.rules.append(self.gpa, .{
                .base_dir = base_copy,
                .pattern = pat_copy,
                .negated = negated,
                .dir_only = dir_only,
                .anchored = anchored,
            });
        }
    }

    fn isIgnored(self: *const FallbackGitIgnore, rel_path: []const u8, is_dir: bool) bool {
        var ignored = false;
        for (self.rules.items) |rule| {
            if (rule.dir_only and !is_dir) continue;
            const sub_path: []const u8 = if (rule.base_dir.len == 0)
                rel_path
            else blk: {
                if (!std.mem.startsWith(u8, rel_path, rule.base_dir)) continue;
                if (rel_path.len <= rule.base_dir.len or rel_path[rule.base_dir.len] != '/') continue;
                break :blk rel_path[rule.base_dir.len + 1 ..];
            };

            const matched = if (rule.anchored)
                globMatch(rule.pattern, sub_path)
            else blk: {
                // Unanchored patterns match against the basename.
                const base = if (std.mem.lastIndexOfScalar(u8, sub_path, '/')) |idx|
                    sub_path[idx + 1 ..]
                else
                    sub_path;
                break :blk globMatch(rule.pattern, base);
            };
            if (matched) ignored = !rule.negated;
        }
        return ignored;
    }
};

/// Minimal gitignore glob matcher supporting `*` (no `/`), `**` (crosses `/`),
/// and `?` (single non-`/` byte).
fn globMatch(pat: []const u8, str: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    while (pi < pat.len) {
        if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
            pi += 2;
            const had_slash = pi < pat.len and pat[pi] == '/';
            if (had_slash) pi += 1;
            if (pi == pat.len) return true;
            var k = si;
            while (k <= str.len) : (k += 1) {
                if (had_slash and k > si and str[k - 1] != '/') continue;
                if (globMatch(pat[pi..], str[k..])) return true;
            }
            return false;
        }
        if (pat[pi] == '*') {
            pi += 1;
            var k = si;
            while (k <= str.len) : (k += 1) {
                if (globMatch(pat[pi..], str[k..])) return true;
                if (k < str.len and str[k] == '/') break;
            }
            return false;
        }
        if (si >= str.len) return false;
        if (pat[pi] == '?') {
            if (str[si] == '/') return false;
            pi += 1;
            si += 1;
        } else {
            if (pat[pi] != str[si]) return false;
            pi += 1;
            si += 1;
        }
    }
    return si == str.len;
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn asciiLowerSlice(src: []const u8, buf: []u8) []const u8 {
    for (src, 0..) |b, i| buf[i] = std.ascii.toLower(b);
    return buf[0..src.len];
}

fn describePathError(err: archive.Error) []const u8 {
    return switch (err) {
        error.InvalidPath => "invalid path segment (must match [A-Za-z0-9_-][A-Za-z0-9._-]*, no trailing dot, no Windows reserved names)",
        error.DisallowedFile => "file type not allowed in a package",
        else => @errorName(err),
    };
}

fn eprint(w: *Io.Writer, comptime fmt: []const u8, args: anytype) void {
    w.print(fmt, args) catch {};
}
