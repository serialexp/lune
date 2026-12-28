//! Shared per-user package cache (doc 92 §7).
//!
//! CLI / OS host only (uses `std.Io.Dir`/`std.Io.File`); the VM core never
//! imports this file (Rule Z-2).
//!
//! Layout under `<cache_root>` (`$XDG_CACHE_HOME/mahina/packages` or
//! `~/.cache/mahina/packages`):
//!
//!     <cache_root>/<origin_dir>/<namespace>/<name>/
//!       <version>-<sha256>/          -- unpacked package files (0700 dirs, read-only files)
//!       <version>-<sha256>.tar.gz    -- kept archive (read-only), verified by `cache verify`
//!       <version>-<sha256>.used      -- daily usage stamp, checked by `cache clean`
//!       .tmp-<version>-<sha256>-<nonce>/        -- staging dir during install
//!       .tmp-<version>-<sha256>-<nonce>.tar.gz  -- staging archive during install
//!
//! Atomicity & concurrency:
//! - Downloads/streams into `.tmp-*.tar.gz` while hashing SHA-256 and enforcing
//!   the 4 MiB packed cap.
//! - Unpacks only after the hash matches, streaming via `archive.unpack` into
//!   `.tmp-*/` while checking all archive path/size/conflict rules and
//!   verifying `[package].name` and `[package].version` match the requested key.
//! - Renames `.tar.gz` first, then `<version>-<sha256>/` (the commit marker).
//!   Two concurrent installs racing on the same package both succeed: the loser
//!   sees the winner's directory, removes its own `.tmp-*`, and returns cleanly.

const std = @import("std");
const builtin = @import("builtin");
const archive = @import("archive.zig");
const manifest = @import("manifest.zig");
const pkg_resolve = @import("../pkg_resolve.zig");
const ver = @import("version.zig");

const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

pub const stamp_interval_seconds: i64 = 24 * 60 * 60;
pub const default_clean_max_age_seconds: i64 = 90 * 24 * 60 * 60;
pub const default_stale_temp_age_seconds: i64 = 60 * 60;

pub const PackageKey = struct {
    origin: []const u8,
    namespace: []const u8,
    name: []const u8,
    version: []const u8,
    sha256: [64]u8,
};

pub const InstallStatus = enum {
    installed,
    already_present,
    raced_already_present,
};

pub const InstallResult = struct {
    status: InstallStatus,
    /// Absolute path to `<cache_root>/<origin_dir>/<ns>/<name>/<ver>-<sha256>`.
    pkg_dir: []u8,

    pub fn deinit(self: *InstallResult, gpa: std.mem.Allocator) void {
        gpa.free(self.pkg_dir);
    }
};

pub const InstallError = archive.Error || error{
    InvalidHash,
    InvalidVersion,
    HashMismatch,
    PackageIdentityMismatch,
    CacheIoFailed,
};

pub const DamageReason = enum {
    malformed_entry,
    missing_archive,
    archive_hash_mismatch,
    corrupt_archive,
    missing_file,
    file_mismatch,
    extra_file,
    unexpected_entry_kind,
};

pub const Damage = struct {
    /// Path to the damaged cached package directory (or offending file).
    path: []u8,
    reason: DamageReason,
    detail: []u8,
};

pub const VerifyReport = struct {
    checked: usize = 0,
    ok: usize = 0,
    damaged: std.ArrayList(Damage) = .empty,

    pub fn deinit(self: *VerifyReport, gpa: std.mem.Allocator) void {
        for (self.damaged.items) |d| {
            gpa.free(d.path);
            gpa.free(d.detail);
        }
        self.damaged.deinit(gpa);
    }

    pub fn isClean(self: *const VerifyReport) bool {
        return self.damaged.items.len == 0;
    }
};

pub const CleanOptions = struct {
    max_age_seconds: i64 = default_clean_max_age_seconds,
    stale_temp_age_seconds: i64 = default_stale_temp_age_seconds,
    /// Override current Unix time (seconds) for deterministic testing.
    now_seconds: ?i64 = null,
    /// Test-only hook: simulate a directory deletion failure on this exact leaf name.
    test_fail_delete_entry: ?[]const u8 = null,
};

pub const CleanReport = struct {
    kept_packages: usize = 0,
    removed_packages: usize = 0,
    removed_temps: usize = 0,
    freed_bytes: u64 = 0,
};

// ---------------------------------------------------------------------------
// Portable permissions & timestamps
// ---------------------------------------------------------------------------

pub fn privateDirPerms() File.Permissions {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return .default_dir;
    return File.Permissions.fromMode(0o700);
}

pub fn readOnlyFilePerms() File.Permissions {
    // Zig 0.17.0's `File.Permissions.setReadOnly` references removed
    // `std.os.windows.FILE_ATTRIBUTE_READONLY`; construct the Windows
    // `FILE.ATTRIBUTE` backing DWORD directly (`File.Permissions.toAttributes`
    // bitcasts it into `FILE.BASIC_INFORMATION.FileAttributes`).
    if (builtin.os.tag == .windows) {
        return @enumFromInt(@as(std.os.windows.DWORD, @bitCast(std.os.windows.FILE.ATTRIBUTE{ .READONLY = true })));
    }
    if (builtin.os.tag == .wasi) return .default_file;
    return File.Permissions.fromMode(0o400);
}

pub fn writableFilePerms() File.Permissions {
    // On Windows `NtSetInformationFile(.Basic)` treats `FileAttributes = 0`
    // (`.default_file`) as "leave unchanged"; `.NORMAL` clears `READONLY`.
    if (builtin.os.tag == .windows) {
        return @enumFromInt(@as(std.os.windows.DWORD, @bitCast(std.os.windows.FILE.ATTRIBUTE{ .NORMAL = true })));
    }
    if (builtin.os.tag == .wasi) return .default_file;
    return File.Permissions.fromMode(0o600);
}

const win_attr = struct {
    const DWORD = u32;
    const BOOL = i32;
    const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFF_FFFF;
    const FILE_ATTRIBUTE_READONLY: DWORD = 0x0000_0001;

    extern "kernel32" fn GetFileAttributesW(lpFileName: [*:0]const u16) callconv(.winapi) DWORD;
    extern "kernel32" fn SetFileAttributesW(lpFileName: [*:0]const u16, dwFileAttributes: DWORD) callconv(.winapi) BOOL;
};

fn windowsPathWide(dir: Dir, io: Io, sub_path: []const u8, wide_buf: *[std.os.windows.PATH_MAX_WIDE:0]u16) ![:0]const u16 {
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = try dir.realPathFile(io, sub_path, &real_buf);
    const wlen = std.unicode.wtf8ToWtf16Le(wide_buf, real_buf[0..real_len]) catch return error.BadPathName;
    wide_buf[wlen] = 0;
    return wide_buf[0..wlen :0];
}

/// Query whether `sub_path` under `dir` is marked read-only.
/// On Windows, Zig 0.17.0's `fileStatWindows` hardcodes `.permissions = .default_file`,
/// so we query `GetFileAttributesW` directly.
pub fn isPathReadOnly(dir: Dir, io: Io, sub_path: []const u8) !bool {
    if (builtin.os.tag == .windows) {
        var wide_buf: [std.os.windows.PATH_MAX_WIDE:0]u16 = undefined;
        const wide = try windowsPathWide(dir, io, sub_path, &wide_buf);
        const attrs = win_attr.GetFileAttributesW(wide.ptr);
        if (attrs == win_attr.INVALID_FILE_ATTRIBUTES) return error.FileNotFound;
        return (attrs & win_attr.FILE_ATTRIBUTE_READONLY) != 0;
    }
    const st = try dir.statFile(io, sub_path, .{});
    if (builtin.os.tag == .wasi) return false;
    return st.permissions.readOnly();
}

/// Cross-platform replacement for `dir.setFilePermissions(io, sub_path, perms, .{})`.
///
/// Zig 0.17.0's `std.Io.Threaded.dirSetFilePermissions` (and `dirSetPermissions`)
/// hits `@panic("TODO ...")` on Windows. Moreover, `dir.openFile` cannot clear
/// `FILE_ATTRIBUTE_READONLY` on Windows (`.read_only` lacks `FILE_WRITE_ATTRIBUTES`,
/// while `.write_only`/`.read_write` requests `GENERIC_WRITE` which fails with
/// `ACCESS_DENIED` on an already-read-only file). On Windows we open the target
/// relative to `dir.handle` with `FILE_WRITE_ATTRIBUTES | SYNCHRONIZE` via
/// `NtCreateFile` and delegate to `File.setPermissions`, falling back to
/// `kernel32.SetFileAttributesW` on `ACCESS_DENIED` (needed under Wine, where
/// `NtCreateFile(FILE_WRITE_ATTRIBUTES)` checks Unix write bits on `0444` files).
pub fn setPathPermissions(dir: Dir, io: Io, sub_path: []const u8, permissions: File.Permissions) !void {
    if (builtin.os.tag == .windows) {
        // `privateDirPerms()` is `.default_dir` (0), which `NtSetInformationFile`
        // treats as a no-op anyway; skip opening directories when nothing changes.
        if (@intFromEnum(permissions) == 0) return;

        const w = std.os.windows;
        const sub_path_w = try std.Io.Threaded.sliceToPrefixedFileW(dir.handle, sub_path, .{});
        const root_dir: ?w.HANDLE = if (Dir.path.isAbsoluteWindowsWtf16(sub_path_w.span())) null else dir.handle;
        var io_status_block: w.IO_STATUS_BLOCK = undefined;
        var handle: w.HANDLE = undefined;
        const status = w.ntdll.NtCreateFile(
            &handle,
            .{
                .STANDARD = .{ .SYNCHRONIZE = true },
                .SPECIFIC = .{ .FILE = .{ .WRITE_ATTRIBUTES = true } },
            },
            &.{
                .RootDirectory = root_dir,
                .ObjectName = @constCast(&sub_path_w.string()),
            },
            &io_status_block,
            null,
            .{ .NORMAL = true },
            .VALID_FLAGS,
            .OPEN,
            .{
                .IO = .SYNCHRONOUS_NONALERT,
                .OPEN_FOR_BACKUP_INTENT = true,
                .OPEN_REPARSE_POINT = true,
            },
            null,
            0,
        );
        switch (status) {
            .SUCCESS => {
                const f: File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
                defer f.close(io);
                try f.setPermissions(io, permissions);
                return;
            },
            .ACCESS_DENIED => {
                var wide_buf: [w.PATH_MAX_WIDE:0]u16 = undefined;
                const wide = try windowsPathWide(dir, io, sub_path, &wide_buf);
                if (win_attr.SetFileAttributesW(wide.ptr, @intFromEnum(permissions)) == 0) {
                    return error.AccessDenied;
                }
                return;
            },
            .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
            else => return error.Unexpected,
        }
    }
    try dir.setFilePermissions(io, sub_path, permissions, .{});
}

fn nowUnixSeconds(io: Io) i64 {
    const ts = Io.Timestamp.now(io, .real);
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

fn timestampToSeconds(ts: Io.Timestamp) i64 {
    return @intCast(@divTrunc(ts.nanoseconds, std.time.ns_per_s));
}

fn secondsToTimestamp(secs: i64) Io.Timestamp {
    return .{ .nanoseconds = @as(i96, secs) * std.time.ns_per_s };
}

// ---------------------------------------------------------------------------
// Path & hash helpers
// ---------------------------------------------------------------------------

pub fn packageDir(gpa: std.mem.Allocator, cache_root: []const u8, key: PackageKey) std.mem.Allocator.Error![]u8 {
    return pkg_resolve.packageCacheDir(gpa, cache_root, key.origin, key.namespace, key.name, key.version, &key.sha256);
}

pub fn archiveFilePath(gpa: std.mem.Allocator, pkg_dir: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{s}.tar.gz", .{pkg_dir});
}

pub fn stampFilePath(gpa: std.mem.Allocator, pkg_dir: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{s}.used", .{pkg_dir});
}

pub fn isLowerHex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| {
        if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return false;
    }
    return true;
}

pub fn sha256HexBytes(bytes: []const u8) [64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(bytes);
    const digest = h.finalResult();
    return std.fmt.bytesToHex(digest, .lower);
}

pub fn sha256HexFile(io: Io, abs_path: []const u8) ![64]u8 {
    const f = try Dir.cwd().openFile(io, abs_path, .{ .mode = .read_only });
    defer f.close(io);
    var rbuf: [8192]u8 = undefined;
    var r = f.reader(io, &rbuf);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = r.interface.readSliceShort(&chunk) catch return error.ReadFailed;
        if (n == 0) break;
        h.update(chunk[0..n]);
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

/// Returns true if `<pkg_dir>` exists as a directory and `<pkg_dir>.tar.gz`
/// exists as a regular file.
pub fn isInstalled(gpa: std.mem.Allocator, io: Io, cache_root: []const u8, key: PackageKey) std.mem.Allocator.Error!bool {
    const pkg_dir = try packageDir(gpa, cache_root, key);
    defer gpa.free(pkg_dir);
    return isPackageDirComplete(gpa, io, pkg_dir);
}

pub fn isPackageDirComplete(gpa: std.mem.Allocator, io: Io, pkg_dir: []const u8) std.mem.Allocator.Error!bool {
    const dir_st = Dir.cwd().statFile(io, pkg_dir, .{}) catch return false;
    if (dir_st.kind != .directory) return false;
    const tar_path = try archiveFilePath(gpa, pkg_dir);
    defer gpa.free(tar_path);
    const tar_st = Dir.cwd().statFile(io, tar_path, .{}) catch return false;
    return tar_st.kind == .file;
}

/// Touch `<pkg_dir>.used` at most once per 24 hours (§7).
/// Returns `true` if the stamp was created or updated, `false` if already fresh.
pub fn touchStampIfStale(
    gpa: std.mem.Allocator,
    io: Io,
    pkg_dir: []const u8,
    now_seconds_opt: ?i64,
) !bool {
    const stamp_path = try stampFilePath(gpa, pkg_dir);
    defer gpa.free(stamp_path);

    const now_s = now_seconds_opt orelse nowUnixSeconds(io);
    if (Dir.cwd().statFile(io, stamp_path, .{})) |st| {
        const mtime_s = timestampToSeconds(st.mtime);
        if (now_s - mtime_s < stamp_interval_seconds and mtime_s <= now_s + 60) {
            return false;
        }
    } else |_| {}

    const f = try Dir.cwd().createFile(io, stamp_path, .{
        .truncate = false,
        .permissions = writableFilePerms(),
    });
    defer f.close(io);
    const ts: File.SetTimestamp = if (now_seconds_opt) |s| .{ .new = secondsToTimestamp(s) } else .now;
    f.setTimestamps(io, .{ .access_timestamp = ts, .modify_timestamp = ts }) catch {};
    return true;
}

/// Best-effort daily stamp touch (swallows non-OOM OS errors so read-only
/// caches never break `mahina` runs).
pub fn touchStampBestEffort(gpa: std.mem.Allocator, io: Io, pkg_dir: []const u8) std.mem.Allocator.Error!void {
    _ = touchStampIfStale(gpa, io, pkg_dir, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    };
}

// ---------------------------------------------------------------------------
// Atomic install into cache
// ---------------------------------------------------------------------------

/// Install a package from an in-memory `.tar.gz` slice into `<cache_root>`.
pub fn installFromBytes(
    gpa: std.mem.Allocator,
    io: Io,
    cache_root: []const u8,
    key: PackageKey,
    bytes: []const u8,
) InstallError!InstallResult {
    var fixed: Io.Reader = .fixed(bytes);
    return installFromReader(gpa, io, cache_root, key, &fixed);
}

/// Stream a `.tar.gz` from `reader`, verify its SHA-256 and archive rules,
/// unpack into a staging directory beside the final slot, and atomically
/// rename into place (§7).
pub fn installFromReader(
    gpa: std.mem.Allocator,
    io: Io,
    cache_root: []const u8,
    key: PackageKey,
    reader: *Io.Reader,
) InstallError!InstallResult {
    if (!isLowerHex64(&key.sha256)) return error.InvalidHash;
    const expected_ver = ver.parse(key.version) orelse return error.InvalidVersion;

    const pkg_dir = try packageDir(gpa, cache_root, key);
    errdefer gpa.free(pkg_dir);

    const parent_path = std.fs.path.dirname(pkg_dir) orelse return error.CacheIoFailed;
    const leaf_name = std.fs.path.basename(pkg_dir);

    // Ensure cache_root and ancestor dirs exist with owner-only 0700 perms.
    ensurePrivateDirHierarchy(gpa, io, cache_root, parent_path) catch return error.CacheIoFailed;

    // Fast path: already completely installed.
    if (try isPackageDirComplete(gpa, io, pkg_dir)) {
        try touchStampBestEffort(gpa, io, pkg_dir);
        return .{ .status = .already_present, .pkg_dir = pkg_dir };
    }

    var parent_dir = Dir.cwd().openDir(io, parent_path, .{}) catch return error.CacheIoFailed;
    defer parent_dir.close(io);

    // Generate unique staging names beside the final slot.
    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const nonce = std.fmt.bytesToHex(rand_bytes, .lower);

    const tmp_dir_name = try std.fmt.allocPrint(gpa, ".tmp-{s}-{s}", .{ leaf_name, &nonce });
    defer gpa.free(tmp_dir_name);
    const tmp_tar_name = try std.fmt.allocPrint(gpa, ".tmp-{s}-{s}.tar.gz", .{ leaf_name, &nonce });
    defer gpa.free(tmp_tar_name);
    const final_tar_name = try std.fmt.allocPrint(gpa, "{s}.tar.gz", .{leaf_name});
    defer gpa.free(final_tar_name);

    // 1. Stream archive bytes into `.tmp-*.tar.gz`, hashing and capping at 4 MiB.
    var tmp_tar_created = false;
    defer if (tmp_tar_created) {
        setPathPermissions(parent_dir, io, tmp_tar_name, writableFilePerms()) catch {};
        parent_dir.deleteFile(io, tmp_tar_name) catch {};
    };
    {
        const tf = parent_dir.createFile(io, tmp_tar_name, .{
            .truncate = true,
            .exclusive = true,
            .permissions = writableFilePerms(),
        }) catch return error.CacheIoFailed;
        tmp_tar_created = true;
        defer tf.close(io);

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var total: usize = 0;
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&buf) catch return error.ReadFailed;
            if (n == 0) break;
            total += n;
            if (total > archive.max_packed_bytes) return error.ArchiveTooLarge;
            hasher.update(buf[0..n]);
            tf.writeStreamingAll(io, buf[0..n]) catch return error.CacheIoFailed;
        }
        const computed_hex = std.fmt.bytesToHex(hasher.finalResult(), .lower);
        if (!std.mem.eql(u8, &computed_hex, &key.sha256)) {
            return error.HashMismatch;
        }
    }

    // 2. Create `.tmp-*/` (0700) and stream-unpack `.tmp-*.tar.gz` into it.
    parent_dir.createDir(io, tmp_dir_name, privateDirPerms()) catch return error.CacheIoFailed;
    var tmp_dir_created = true;
    defer if (tmp_dir_created) {
        deleteTreeReadOnlySafe(gpa, io, parent_dir, tmp_dir_name) catch {};
    };

    setPathPermissions(parent_dir, io, tmp_dir_name, privateDirPerms()) catch {};
    {
        var staging_dir = parent_dir.openDir(io, tmp_dir_name, .{}) catch return error.CacheIoFailed;
        defer staging_dir.close(io);

        const tf = parent_dir.openFile(io, tmp_tar_name, .{ .mode = .read_only }) catch return error.CacheIoFailed;
        defer tf.close(io);
        var fbuf: [8192]u8 = undefined;
        var fr = tf.reader(io, &fbuf);

        var disk_sink: DiskUnpackSink = .{
            .gpa = gpa,
            .io = io,
            .root = staging_dir,
        };
        defer disk_sink.deinit();

        var summary = try archive.unpack(gpa, &fr.interface, disk_sink.sink());
        defer summary.deinit();

        // Confirm the archive's own manifest matches the requested package & version.
        const pkg_info = summary.pkgManifest().package orelse return error.PackageIdentityMismatch;
        const id = pkg_info.name orelse return error.PackageIdentityMismatch;
        const mver = pkg_info.version orelse return error.PackageIdentityMismatch;
        if (!std.mem.eql(u8, id.namespace, key.namespace) or
            !std.mem.eql(u8, id.name, key.name) or
            !mver.eql(expected_ver))
        {
            return error.PackageIdentityMismatch;
        }
    }

    // On POSIX, mark the kept archive read-only before publishing so it appears
    // atomically read-only. On Windows, `Threaded.dirRenameWindowsInner` opens
    // the source file with `GENERIC_WRITE` (which fails with `AccessDenied` on
    // an already-read-only file), so we mark `final_tar_name` read-only right
    // after `rename` succeeds.
    if (builtin.os.tag != .windows) {
        setPathPermissions(parent_dir, io, tmp_tar_name, readOnlyFilePerms()) catch {};
    }

    // 3. Publish kept `.tar.gz` first, then `<ver>-<sha256>/` as the commit marker.
    if (parent_dir.rename(tmp_tar_name, parent_dir, final_tar_name, io)) {
        tmp_tar_created = false;
        if (builtin.os.tag == .windows) {
            setPathPermissions(parent_dir, io, final_tar_name, readOnlyFilePerms()) catch {};
        }
    } else |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => {
            // Accept an existing `.tar.gz` only if its SHA-256 matches `key.sha256`;
            // otherwise replace it with our verified archive.
            const final_tar_full = try archiveFilePath(gpa, pkg_dir);
            defer gpa.free(final_tar_full);
            const existing_ok = blk: {
                const existing_sha = sha256HexFile(io, final_tar_full) catch break :blk false;
                break :blk std.mem.eql(u8, &existing_sha, &key.sha256);
            };
            if (!existing_ok) {
                setPathPermissions(parent_dir, io, final_tar_name, writableFilePerms()) catch {};
                parent_dir.deleteFile(io, final_tar_name) catch {};
                parent_dir.rename(tmp_tar_name, parent_dir, final_tar_name, io) catch return error.CacheIoFailed;
                tmp_tar_created = false;
                if (builtin.os.tag == .windows) {
                    setPathPermissions(parent_dir, io, final_tar_name, readOnlyFilePerms()) catch {};
                }
            }
        },
        else => return error.CacheIoFailed,
    }

    if (parent_dir.rename(tmp_dir_name, parent_dir, leaf_name, io)) {
        tmp_dir_created = false;
        try touchStampBestEffort(gpa, io, pkg_dir);
        return .{ .status = .installed, .pkg_dir = pkg_dir };
    } else |err| switch (err) {
        error.DirNotEmpty, error.AccessDenied, error.PermissionDenied, error.IsDir, error.NotDir => {
            // Accept an existing directory ONLY if it verifies cleanly against the kept
            // hash-verified archive; otherwise move the damaged/planted entry aside and
            // publish our verified staging tree in its place.
            if (parent_dir.statFile(io, leaf_name, .{})) |st| {
                if (st.kind == .directory) {
                    const dmg = verifyOnePackage(gpa, io, parent_dir, leaf_name, pkg_dir) catch return error.CacheIoFailed;
                    if (dmg == null) {
                        try touchStampBestEffort(gpa, io, pkg_dir);
                        return .{ .status = .raced_already_present, .pkg_dir = pkg_dir };
                    }
                    gpa.free(dmg.?.path);
                    gpa.free(dmg.?.detail);
                }
            } else |_| {}

            const bad_name = try std.fmt.allocPrint(gpa, ".tmp-bad-{s}-{s}", .{ leaf_name, &nonce });
            defer gpa.free(bad_name);
            var moved_aside = false;
            if (parent_dir.rename(leaf_name, parent_dir, bad_name, io)) {
                moved_aside = true;
            } else |_| {
                deleteTreeReadOnlySafe(gpa, io, parent_dir, leaf_name) catch {
                    setPathPermissions(parent_dir, io, leaf_name, writableFilePerms()) catch {};
                    parent_dir.deleteFile(io, leaf_name) catch {};
                };
            }
            defer if (moved_aside) {
                deleteTreeReadOnlySafe(gpa, io, parent_dir, bad_name) catch {
                    setPathPermissions(parent_dir, io, bad_name, writableFilePerms()) catch {};
                    parent_dir.deleteFile(io, bad_name) catch {};
                };
            };

            if (parent_dir.rename(tmp_dir_name, parent_dir, leaf_name, io)) {
                tmp_dir_created = false;
                try touchStampBestEffort(gpa, io, pkg_dir);
                return .{ .status = .installed, .pkg_dir = pkg_dir };
            } else |_| {
                // A concurrent installer may have filled the vacated slot; accept it
                // only if it verifies cleanly against the kept archive.
                const dmg2 = verifyOnePackage(gpa, io, parent_dir, leaf_name, pkg_dir) catch return error.CacheIoFailed;
                if (dmg2) |d| {
                    gpa.free(d.path);
                    gpa.free(d.detail);
                    return error.CacheIoFailed;
                }
                try touchStampBestEffort(gpa, io, pkg_dir);
                return .{ .status = .raced_already_present, .pkg_dir = pkg_dir };
            }
        },
        else => return error.CacheIoFailed,
    }
}

const DiskUnpackSink = struct {
    gpa: std.mem.Allocator,
    io: Io,
    root: Dir,
    cur_file: ?File = null,
    cur_path: ?[]u8 = null,

    fn deinit(self: *DiskUnpackSink) void {
        if (self.cur_file) |f| {
            f.close(self.io);
            self.cur_file = null;
        }
        if (self.cur_path) |p| {
            self.gpa.free(p);
            self.cur_path = null;
        }
    }

    fn sink(self: *DiskUnpackSink) archive.Sink {
        return .{
            .ctx = self,
            .onFileBegin = onBegin,
            .onFileChunk = onChunk,
            .onFileEnd = onEnd,
        };
    }

    fn onBegin(ctx: *anyopaque, rel_path: []const u8, _: u64) archive.Sink.SinkError!void {
        const self: *DiskUnpackSink = @ptrCast(@alignCast(ctx));
        if (std.fs.path.dirname(rel_path)) |dir_part| {
            createPrivateSubdirs(self.root, self.io, dir_part) catch return error.SinkFailed;
        }
        const f = self.root.createFile(self.io, rel_path, .{
            .truncate = true,
            .exclusive = true,
            .permissions = writableFilePerms(),
        }) catch return error.SinkFailed;
        self.cur_file = f;
        self.cur_path = try self.gpa.dupe(u8, rel_path);
    }

    fn onChunk(ctx: *anyopaque, chunk: []const u8) archive.Sink.SinkError!void {
        const self: *DiskUnpackSink = @ptrCast(@alignCast(ctx));
        const f = self.cur_file orelse return error.SinkFailed;
        f.writeStreamingAll(self.io, chunk) catch return error.SinkFailed;
    }

    fn onEnd(ctx: *anyopaque) archive.Sink.SinkError!void {
        const self: *DiskUnpackSink = @ptrCast(@alignCast(ctx));
        if (self.cur_file) |f| {
            f.setPermissions(self.io, readOnlyFilePerms()) catch {};
            f.close(self.io);
            self.cur_file = null;
        }
        if (self.cur_path) |p| {
            self.gpa.free(p);
            self.cur_path = null;
        }
    }
};

fn createPrivateSubdirs(root: Dir, io: Io, rel_dir: []const u8) !void {
    var i: usize = 0;
    while (i < rel_dir.len) {
        const next_slash = std.mem.indexOfScalarPos(u8, rel_dir, i, '/') orelse rel_dir.len;
        const prefix = rel_dir[0..next_slash];
        if (prefix.len > 0) {
            root.createDir(io, prefix, privateDirPerms()) catch |err| switch (err) {
                error.PathAlreadyExists => {},
                else => return err,
            };
            setPathPermissions(root, io, prefix, privateDirPerms()) catch {};
        }
        i = next_slash + 1;
    }
}

fn ensurePrivateDirHierarchy(gpa: std.mem.Allocator, io: Io, cache_root: []const u8, target_dir: []const u8) !void {
    _ = try Dir.cwd().createDirPathStatus(io, cache_root, privateDirPerms());
    setPathPermissions(Dir.cwd(), io, cache_root, privateDirPerms()) catch {};

    if (std.mem.eql(u8, cache_root, target_dir)) return;

    // Create each component below cache_root with 0700 permissions.
    const rel = if (std.mem.startsWith(u8, target_dir, cache_root) and
        target_dir.len > cache_root.len and
        (target_dir[cache_root.len] == '/' or target_dir[cache_root.len] == '\\'))
        target_dir[cache_root.len + 1 ..]
    else {
        _ = try Dir.cwd().createDirPathStatus(io, target_dir, privateDirPerms());
        return;
    };

    var root_dir = try Dir.cwd().openDir(io, cache_root, .{});
    defer root_dir.close(io);
    const normalized = try gpa.dupe(u8, rel);
    defer gpa.free(normalized);
    for (normalized) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    try createPrivateSubdirs(root_dir, io, normalized);
}

/// Remove a directory tree even when files inside it are read-only.
pub fn deleteTreeReadOnlySafe(gpa: std.mem.Allocator, io: Io, parent: Dir, sub_path: []const u8) !void {
    // First make directories and files writable so deletion succeeds on
    // Windows and strict POSIX setups.
    setPathPermissions(parent, io, sub_path, privateDirPerms()) catch {};
    if (parent.openDir(io, sub_path, .{ .iterate = true })) |dir| {
        var d = dir;
        defer d.close(io);
        var walker = try d.walk(gpa);
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            switch (entry.kind) {
                .directory => {
                    setPathPermissions(entry.dir, io, entry.basename, privateDirPerms()) catch {};
                },
                .file => {
                    setPathPermissions(entry.dir, io, entry.basename, writableFilePerms()) catch {};
                },
                else => {},
            }
        }
    } else |_| {}
    try parent.deleteTree(io, sub_path);
}

// ---------------------------------------------------------------------------
// `mahina cache verify` (§7)
// ---------------------------------------------------------------------------

/// Verify every installed package under `cache_root`:
/// 1. Kept `.tar.gz` exists and its SHA-256 matches `<sha256>` in the folder name.
/// 2. Every file in the `.tar.gz` matches the unpacked file on disk byte-for-byte.
/// 3. No extra files, symlinks, or unexpected entries exist inside the unpacked folder.
pub fn verify(gpa: std.mem.Allocator, io: Io, cache_root: []const u8) !VerifyReport {
    var report: VerifyReport = .{};
    errdefer report.deinit(gpa);

    var root = Dir.cwd().openDir(io, cache_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return report,
        else => return err,
    };
    defer root.close(io);

    var orig_it = root.iterate();
    while (try orig_it.next(io)) |orig_ent| {
        if (orig_ent.kind != .directory or std.mem.startsWith(u8, orig_ent.name, ".")) continue;
        var orig_dir = root.openDir(io, orig_ent.name, .{ .iterate = true }) catch continue;
        defer orig_dir.close(io);

        var ns_it = orig_dir.iterate();
        while (try ns_it.next(io)) |ns_ent| {
            if (ns_ent.kind != .directory or std.mem.startsWith(u8, ns_ent.name, ".")) continue;
            var ns_dir = orig_dir.openDir(io, ns_ent.name, .{ .iterate = true }) catch continue;
            defer ns_dir.close(io);

            var name_it = ns_dir.iterate();
            while (try name_it.next(io)) |name_ent| {
                if (name_ent.kind != .directory or std.mem.startsWith(u8, name_ent.name, ".")) continue;
                var pkg_parent = ns_dir.openDir(io, name_ent.name, .{ .iterate = true }) catch continue;
                defer pkg_parent.close(io);

                var leaf_it = pkg_parent.iterate();
                while (try leaf_it.next(io)) |leaf_ent| {
                    if (std.mem.startsWith(u8, leaf_ent.name, ".tmp-")) continue;
                    if (leaf_ent.kind != .directory) continue;

                    const full_pkg_dir = try std.fs.path.join(gpa, &.{
                        cache_root,
                        orig_ent.name,
                        ns_ent.name,
                        name_ent.name,
                        leaf_ent.name,
                    });
                    defer gpa.free(full_pkg_dir);

                    report.checked += 1;
                    const dmg = try verifyOnePackage(gpa, io, pkg_parent, leaf_ent.name, full_pkg_dir);
                    if (dmg) |d| {
                        try report.damaged.append(gpa, d);
                    } else {
                        report.ok += 1;
                    }
                }
            }
        }
    }
    return report;
}

fn verifyOnePackage(
    gpa: std.mem.Allocator,
    io: Io,
    pkg_parent: Dir,
    leaf_name: []const u8,
    full_pkg_dir: []const u8,
) !?Damage {
    // Parse `<version>-<64_hex_sha256>`.
    const expected_sha = parseLeafSha256(leaf_name) orelse {
        return .{
            .path = try gpa.dupe(u8, full_pkg_dir),
            .reason = .malformed_entry,
            .detail = try gpa.dupe(u8, "directory name is not `<version>-<64-hex-sha256>`"),
        };
    };

    const tar_name = try std.fmt.allocPrint(gpa, "{s}.tar.gz", .{leaf_name});
    defer gpa.free(tar_name);
    const tar_full = try archiveFilePath(gpa, full_pkg_dir);
    defer gpa.free(tar_full);

    // 1. Check kept `.tar.gz` exists and matches `<sha256>`.
    const actual_sha = sha256HexFile(io, tar_full) catch |err| switch (err) {
        error.FileNotFound => {
            return .{
                .path = try gpa.dupe(u8, full_pkg_dir),
                .reason = .missing_archive,
                .detail = try gpa.dupe(u8, "kept `.tar.gz` archive is missing"),
            };
        },
        else => {
            return .{
                .path = try gpa.dupe(u8, full_pkg_dir),
                .reason = .corrupt_archive,
                .detail = try std.fmt.allocPrint(gpa, "cannot read kept archive: {s}", .{@errorName(err)}),
            };
        },
    };
    if (!std.mem.eql(u8, &actual_sha, expected_sha)) {
        return .{
            .path = try gpa.dupe(u8, full_pkg_dir),
            .reason = .archive_hash_mismatch,
            .detail = try std.fmt.allocPrint(gpa, "kept archive SHA-256 {s} does not match {s}", .{ &actual_sha, expected_sha }),
        };
    }

    // 2. Stream `.tar.gz` through `archive.unpack` comparing every unpacked file byte-for-byte.
    var pkg_dir = pkg_parent.openDir(io, leaf_name, .{ .iterate = true }) catch |err| {
        return .{
            .path = try gpa.dupe(u8, full_pkg_dir),
            .reason = .missing_file,
            .detail = try std.fmt.allocPrint(gpa, "cannot open unpacked directory: {s}", .{@errorName(err)}),
        };
    };
    defer pkg_dir.close(io);

    const tf = pkg_parent.openFile(io, tar_name, .{ .mode = .read_only }) catch |err| {
        return .{
            .path = try gpa.dupe(u8, full_pkg_dir),
            .reason = .corrupt_archive,
            .detail = try std.fmt.allocPrint(gpa, "cannot reopen kept archive: {s}", .{@errorName(err)}),
        };
    };
    defer tf.close(io);
    var fbuf: [8192]u8 = undefined;
    var fr = tf.reader(io, &fbuf);

    var vsink: VerifySink = .{
        .gpa = gpa,
        .io = io,
        .root = pkg_dir,
    };
    defer vsink.deinit();

    var summary = archive.unpack(gpa, &fr.interface, vsink.sink()) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SinkFailed => {
            const reason = vsink.fail_reason orelse .file_mismatch;
            const detail = if (vsink.fail_detail) |d| try gpa.dupe(u8, d) else try gpa.dupe(u8, "unpacked file does not match archive");
            return .{
                .path = try gpa.dupe(u8, full_pkg_dir),
                .reason = reason,
                .detail = detail,
            };
        },
        else => {
            return .{
                .path = try gpa.dupe(u8, full_pkg_dir),
                .reason = .corrupt_archive,
                .detail = try std.fmt.allocPrint(gpa, "archive failed validation: {s}", .{@errorName(err)}),
            };
        },
    };
    summary.deinit();

    // 3. Walk unpacked dir to verify no extra files or non-regular/non-dir entries exist.
    var walker = try pkg_dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |ent| {
        switch (ent.kind) {
            .directory => {},
            .file => {
                // Normalize separators for Windows compatibility.
                var norm_buf: [260]u8 = undefined;
                const rel: []const u8 = if (ent.path.len <= norm_buf.len) blk: {
                    for (ent.path, 0..) |c, i| norm_buf[i] = if (c == '\\') '/' else c;
                    break :blk norm_buf[0..ent.path.len];
                } else ent.path;
                if (!vsink.seen_files.contains(rel)) {
                    return .{
                        .path = try gpa.dupe(u8, full_pkg_dir),
                        .reason = .extra_file,
                        .detail = try std.fmt.allocPrint(gpa, "unexpected extra file '{s}' in cached package", .{rel}),
                    };
                }
            },
            else => {
                return .{
                    .path = try gpa.dupe(u8, full_pkg_dir),
                    .reason = .unexpected_entry_kind,
                    .detail = try std.fmt.allocPrint(gpa, "unexpected {s} entry '{s}' in cached package", .{ @tagName(ent.kind), ent.path }),
                };
            },
        }
    }

    return null;
}

const VerifySink = struct {
    gpa: std.mem.Allocator,
    io: Io,
    root: Dir,
    seen_files: std.StringHashMapUnmanaged(void) = .empty,
    cur_file: ?File = null,
    cur_read_buf: [8192]u8 = undefined,
    cur_reader: ?File.Reader = null,
    fail_reason: ?DamageReason = null,
    fail_detail: ?[]u8 = null,

    fn deinit(self: *VerifySink) void {
        if (self.cur_file) |f| {
            f.close(self.io);
            self.cur_file = null;
        }
        self.cur_reader = null;
        var it = self.seen_files.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.seen_files.deinit(self.gpa);
        if (self.fail_detail) |d| self.gpa.free(d);
    }

    fn setFail(self: *VerifySink, reason: DamageReason, comptime fmt: []const u8, args: anytype) archive.Sink.SinkError {
        self.fail_reason = reason;
        if (self.fail_detail) |old| self.gpa.free(old);
        self.fail_detail = std.fmt.allocPrint(self.gpa, fmt, args) catch null;
        return error.SinkFailed;
    }

    fn sink(self: *VerifySink) archive.Sink {
        return .{
            .ctx = self,
            .onFileBegin = onBegin,
            .onFileChunk = onChunk,
            .onFileEnd = onEnd,
        };
    }

    fn onBegin(ctx: *anyopaque, rel_path: []const u8, expected_size: u64) archive.Sink.SinkError!void {
        const self: *VerifySink = @ptrCast(@alignCast(ctx));
        {
            const dup = try self.gpa.dupe(u8, rel_path);
            errdefer self.gpa.free(dup);
            try self.seen_files.put(self.gpa, dup, {});
        }
        const f = self.root.openFile(self.io, rel_path, .{ .mode = .read_only }) catch |err| switch (err) {
            error.FileNotFound => return self.setFail(.missing_file, "missing unpacked file '{s}'", .{rel_path}),
            else => return self.setFail(.file_mismatch, "cannot open '{s}': {s}", .{ rel_path, @errorName(err) }),
        };
        const st = f.stat(self.io) catch |err| {
            f.close(self.io);
            return self.setFail(.file_mismatch, "cannot stat '{s}': {s}", .{ rel_path, @errorName(err) });
        };
        if (st.kind != .file) {
            f.close(self.io);
            return self.setFail(.unexpected_entry_kind, "'{s}' is not a regular file", .{rel_path});
        }
        if (st.size != expected_size) {
            f.close(self.io);
            return self.setFail(.file_mismatch, "file '{s}' size {d} != archive size {d}", .{ rel_path, st.size, expected_size });
        }
        self.cur_file = f;
        self.cur_reader = f.reader(self.io, &self.cur_read_buf);
    }

    fn onChunk(ctx: *anyopaque, chunk: []const u8) archive.Sink.SinkError!void {
        const self: *VerifySink = @ptrCast(@alignCast(ctx));
        const r = &(self.cur_reader orelse return error.SinkFailed);
        var disk_buf: [8192]u8 = undefined;
        var off: usize = 0;
        while (off < chunk.len) {
            const want = @min(chunk.len - off, disk_buf.len);
            const n = r.interface.readSliceShort(disk_buf[0..want]) catch {
                return self.setFail(.file_mismatch, "read error while comparing unpacked file", .{});
            };
            if (n != want or !std.mem.eql(u8, disk_buf[0..n], chunk[off .. off + n])) {
                return self.setFail(.file_mismatch, "unpacked file contents differ from kept archive", .{});
            }
            off += n;
        }
    }

    fn onEnd(ctx: *anyopaque) archive.Sink.SinkError!void {
        const self: *VerifySink = @ptrCast(@alignCast(ctx));
        defer {
            if (self.cur_file) |f| {
                f.close(self.io);
                self.cur_file = null;
            }
            self.cur_reader = null;
        }
        if (self.cur_reader) |*r| {
            var extra: [1]u8 = undefined;
            const n = r.interface.readSliceShort(&extra) catch {
                return self.setFail(.file_mismatch, "read error checking EOF of unpacked file", .{});
            };
            if (n != 0) {
                return self.setFail(.file_mismatch, "unpacked file is longer than archived file", .{});
            }
        }
    }
};

fn parseLeafSha256(leaf_name: []const u8) ?*const [64]u8 {
    if (leaf_name.len < 66) return null;
    const sep = leaf_name.len - 65;
    if (leaf_name[sep] != '-') return null;
    const hex = leaf_name[sep + 1 ..];
    if (!isLowerHex64(hex)) return null;
    return hex[0..64];
}

// ---------------------------------------------------------------------------
// `mahina cache clean` (§7)
// ---------------------------------------------------------------------------

/// Remove cached packages not used for `opts.max_age_seconds` (default 90 days)
/// and stale `.tmp-*` / orphan files left by interrupted installs.
pub fn clean(gpa: std.mem.Allocator, io: Io, cache_root: []const u8, opts: CleanOptions) !CleanReport {
    var report: CleanReport = .{};
    const now_s = opts.now_seconds orelse nowUnixSeconds(io);

    var root = Dir.cwd().openDir(io, cache_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return report,
        else => return err,
    };
    defer root.close(io);

    // Collect top-level names first so deleting empty dirs never disturbs iteration.
    var origins = try listDirNames(gpa, io, root);
    defer freeNameList(gpa, &origins);

    for (origins.items) |orig_name| {
        if (std.mem.startsWith(u8, orig_name, ".")) continue;
        var orig_dir = root.openDir(io, orig_name, .{ .iterate = true }) catch continue;
        var orig_open = true;
        defer if (orig_open) orig_dir.close(io);

        var namespaces = try listDirNames(gpa, io, orig_dir);
        defer freeNameList(gpa, &namespaces);

        for (namespaces.items) |ns_name| {
            if (std.mem.startsWith(u8, ns_name, ".")) continue;
            var ns_dir = orig_dir.openDir(io, ns_name, .{ .iterate = true }) catch continue;
            var ns_open = true;
            defer if (ns_open) ns_dir.close(io);

            var pkg_names = try listDirNames(gpa, io, ns_dir);
            defer freeNameList(gpa, &pkg_names);

            for (pkg_names.items) |pkg_name| {
                if (std.mem.startsWith(u8, pkg_name, ".")) continue;
                var pkg_parent = ns_dir.openDir(io, pkg_name, .{ .iterate = true }) catch continue;
                var parent_open = true;
                defer if (parent_open) pkg_parent.close(io);

                try cleanPackageSlot(gpa, io, pkg_parent, now_s, opts, &report);

                pkg_parent.close(io);
                parent_open = false;
                ns_dir.deleteDir(io, pkg_name) catch {};
            }

            ns_dir.close(io);
            ns_open = false;
            orig_dir.deleteDir(io, ns_name) catch {};
        }

        orig_dir.close(io);
        orig_open = false;
        root.deleteDir(io, orig_name) catch {};
    }

    return report;
}

fn cleanPackageSlot(
    gpa: std.mem.Allocator,
    io: Io,
    pkg_parent: Dir,
    now_s: i64,
    opts: CleanOptions,
    report: *CleanReport,
) !void {
    var names = try listDirNames(gpa, io, pkg_parent);
    defer freeNameList(gpa, &names);

    // Track surviving package leaf dirs so we can sweep orphan `.tar.gz`/`.used`.
    var live_dirs: std.StringHashMapUnmanaged(void) = .empty;
    defer live_dirs.deinit(gpa);

    for (names.items) |entry_name| {
        if (std.mem.startsWith(u8, entry_name, ".tmp-")) {
            const st = pkg_parent.statFile(io, entry_name, .{}) catch continue;
            const age = now_s - timestampToSeconds(st.mtime);
            if (age >= opts.stale_temp_age_seconds) {
                if (st.kind == .directory) {
                    const tmp_bytes = dirTreeBytes(gpa, io, pkg_parent, entry_name);
                    deleteTreeReadOnlySafe(gpa, io, pkg_parent, entry_name) catch continue;
                    report.freed_bytes += tmp_bytes;
                } else {
                    setPathPermissions(pkg_parent, io, entry_name, writableFilePerms()) catch {};
                    pkg_parent.deleteFile(io, entry_name) catch continue;
                    report.freed_bytes += st.size;
                }
                report.removed_temps += 1;
            }
            continue;
        }

        const st = pkg_parent.statFile(io, entry_name, .{}) catch continue;
        if (st.kind != .directory) continue;

        // Check `.used` stamp mtime; fall back to directory mtime.
        const stamp_name = try std.fmt.allocPrint(gpa, "{s}.used", .{entry_name});
        defer gpa.free(stamp_name);
        const last_used_s = if (pkg_parent.statFile(io, stamp_name, .{})) |sst|
            timestampToSeconds(sst.mtime)
        else |_|
            timestampToSeconds(st.mtime);

        if (now_s - last_used_s >= opts.max_age_seconds) {
            const dir_bytes = dirTreeBytes(gpa, io, pkg_parent, entry_name);
            const deleted = blk: {
                if (builtin.is_test) {
                    if (opts.test_fail_delete_entry) |fail_name| {
                        if (std.mem.eql(u8, entry_name, fail_name)) break :blk false;
                    }
                }
                deleteTreeReadOnlySafe(gpa, io, pkg_parent, entry_name) catch break :blk false;
                break :blk true;
            };
            if (!deleted) {
                // Keep the directory in `live_dirs` so the orphan sweep below never
                // removes its sibling `.tar.gz`/`.used` and leaves a broken package.
                try live_dirs.put(gpa, entry_name, {});
                report.kept_packages += 1;
                continue;
            }
            report.freed_bytes += dir_bytes;

            const tar_name = try std.fmt.allocPrint(gpa, "{s}.tar.gz", .{entry_name});
            defer gpa.free(tar_name);
            if (pkg_parent.statFile(io, tar_name, .{})) |tst| {
                setPathPermissions(pkg_parent, io, tar_name, writableFilePerms()) catch {};
                if (pkg_parent.deleteFile(io, tar_name)) {
                    report.freed_bytes += tst.size;
                } else |_| {}
            } else |_| {}

            if (pkg_parent.statFile(io, stamp_name, .{})) |sst| {
                if (pkg_parent.deleteFile(io, stamp_name)) {
                    report.freed_bytes += sst.size;
                } else |_| {}
            } else |_| {}

            report.removed_packages += 1;
        } else {
            try live_dirs.put(gpa, entry_name, {});
            report.kept_packages += 1;
        }
    }

    // Sweep orphan `.tar.gz` and `.used` files whose sibling dir does not exist.
    for (names.items) |entry_name| {
        if (std.mem.startsWith(u8, entry_name, ".tmp-")) continue;
        const base: []const u8 = if (std.mem.endsWith(u8, entry_name, ".tar.gz"))
            entry_name[0 .. entry_name.len - ".tar.gz".len]
        else if (std.mem.endsWith(u8, entry_name, ".used"))
            entry_name[0 .. entry_name.len - ".used".len]
        else
            continue;
        if (live_dirs.contains(base)) continue;
        // Skip if already deleted above.
        const st = pkg_parent.statFile(io, entry_name, .{}) catch continue;
        if (now_s - timestampToSeconds(st.mtime) >= opts.stale_temp_age_seconds) {
            setPathPermissions(pkg_parent, io, entry_name, writableFilePerms()) catch {};
            if (pkg_parent.deleteFile(io, entry_name)) {
                report.freed_bytes += st.size;
                report.removed_temps += 1;
            } else |_| {}
        }
    }
}

fn dirTreeBytes(gpa: std.mem.Allocator, io: Io, parent: Dir, sub_path: []const u8) u64 {
    var total: u64 = 0;
    var d = parent.openDir(io, sub_path, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var walker = d.walk(gpa) catch return 0;
    defer walker.deinit();
    while (walker.next(io) catch null) |ent| {
        if (ent.kind == .file) {
            if (ent.dir.statFile(io, ent.basename, .{})) |st| {
                total += st.size;
            } else |_| {}
        }
    }
    return total;
}

fn listDirNames(gpa: std.mem.Allocator, io: Io, dir: Dir) !std.ArrayList([]u8) {
    var out: std.ArrayList([]u8) = .empty;
    errdefer freeNameList(gpa, &out);
    var it = dir.iterate();
    while (try it.next(io)) |ent| {
        const dup = try gpa.dupe(u8, ent.name);
        errdefer gpa.free(dup);
        try out.append(gpa, dup);
    }
    return out;
}

fn freeNameList(gpa: std.mem.Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |s| gpa.free(s);
    list.deinit(gpa);
}
