//! Real-OS filesystem operations for `RealSystem` (doc 93 Phase 2):
//! `stat`, `probeExists`, `probeIsDir`, `listDir`, `walkDir`, `mkdir`,
//! `mkdtemp`, `chmod`, `removeAll`, and `cpuCount`.
//!
//! Confined behind `host_system.zig` (Rule Z-2) and never compiled into the
//! wasm32-freestanding build.
//!
//! Hot-loop discipline (Rule #20): `listDir`, `walkDir`, and `removeAll` use
//! flat reusable scratch arenas instead of per-entry or per-directory heap
//! allocations, and filter (`skip_hidden`, `kinds`, glob `match_fn`) inside the
//! host loop before storing output entries.

const std = @import("std");
const builtin = @import("builtin");
const seam = @import("system.zig");
const mio = @import("io.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Scratch buffers owned by `RealSystem` so borrowed return slices (`encoded`
/// records, `mkdtemp` paths, `removeAll` error paths) live until the next host
/// call and reuse capacity across calls.
pub const Scratch = struct {
    out_buf: std.ArrayList(u8) = .empty,
    err_path: std.ArrayList(u8) = .empty,
    tmp_path: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Scratch, gpa: Allocator) void {
        self.out_buf.deinit(gpa);
        self.err_path.deinit(gpa);
        self.tmp_path.deinit(gpa);
    }
};

/// Map Zig/OS filesystem errors to mahina's portable `ErrorClass`.
pub fn classOf(err: anyerror) seam.ErrorClass {
    return switch (err) {
        error.FileNotFound => .not_found,
        error.NotDir => .not_a_directory,
        error.SymLinkLoop => .symlink_loop,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => .permission_denied,
        error.PathAlreadyExists => .exists,
        error.IsDir => .is_a_directory,
        error.DirNotEmpty => .not_empty,
        error.Unseekable => .not_seekable,
        error.NotOpenForReading => .not_readable,
        error.NotOpenForWriting => .not_writable,
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => .too_many_open_files,
        else => .other,
    };
}

fn kindFromIo(k: Io.File.Kind) seam.FsKind {
    return switch (k) {
        .file => .file,
        .directory => .directory,
        .sym_link => .symlink,
        .named_pipe => .fifo,
        .unix_domain_socket => .socket,
        .character_device => .char_device,
        .block_device => .block_device,
        .whiteout, .door, .event_port, .unknown => .other,
    };
}

// ---------------------------------------------------------------------------
// Platform-specific helpers (directory identity, Windows attributes, chmod)
// ---------------------------------------------------------------------------

const DirId = struct {
    dev: u64,
    ino: u64,

    fn eql(a: DirId, b: DirId) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }
};

const win = struct {
    const DWORD = u32;
    const BOOL = i32;
    const HANDLE = std.os.windows.HANDLE;
    const INVALID_FILE_ATTRIBUTES: DWORD = 0xFFFF_FFFF;
    const FILE_ATTRIBUTE_READONLY: DWORD = 0x0000_0001;
    const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x0000_0010;
    const FILE_ATTRIBUTE_REPARSE_POINT: DWORD = 0x0000_0400;

    const FILETIME = extern struct {
        dwLowDateTime: DWORD,
        dwHighDateTime: DWORD,
    };

    const BY_HANDLE_FILE_INFORMATION = extern struct {
        dwFileAttributes: DWORD,
        ftCreationTime: FILETIME,
        ftLastAccessTime: FILETIME,
        ftLastWriteTime: FILETIME,
        dwVolumeSerialNumber: DWORD,
        nFileSizeHigh: DWORD,
        nFileSizeLow: DWORD,
        nNumberOfLinks: DWORD,
        nFileIndexHigh: DWORD,
        nFileIndexLow: DWORD,
    };

    extern "kernel32" fn GetFileInformationByHandle(
        hFile: HANDLE,
        lpFileInformation: *BY_HANDLE_FILE_INFORMATION,
    ) callconv(.winapi) BOOL;

    extern "kernel32" fn GetFileAttributesW(
        lpFileName: [*:0]const u16,
    ) callconv(.winapi) DWORD;

    extern "kernel32" fn SetFileAttributesW(
        lpFileName: [*:0]const u16,
        dwFileAttributes: DWORD,
    ) callconv(.winapi) BOOL;
};

fn dirId(dir: Io.Dir) ?DirId {
    if (builtin.os.tag == .windows) {
        var info: win.BY_HANDLE_FILE_INFORMATION = undefined;
        if (win.GetFileInformationByHandle(dir.handle, &info) == 0) return null;
        return .{
            .dev = info.dwVolumeSerialNumber,
            .ino = (@as(u64, info.nFileIndexHigh) << 32) | info.nFileIndexLow,
        };
    } else if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx = std.mem.zeroes(linux.Statx);
        const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &stx);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{
            .dev = (@as(u64, stx.dev_major) << 32) | stx.dev_minor,
            .ino = stx.ino,
        };
    } else if (comptime builtin.link_libc) {
        var st = std.mem.zeroes(std.c.Stat);
        if (std.posix.errno(std.c.fstat(dir.handle, &st)) != .SUCCESS) return null;
        return .{
            .dev = @intCast(st.dev),
            .ino = @intCast(st.ino),
        };
    } else {
        return null;
    }
}

fn windowsHandleIsReparsePoint(dir: Io.Dir) bool {
    if (builtin.os.tag != .windows) return false;
    var info: win.BY_HANDLE_FILE_INFORMATION = undefined;
    if (win.GetFileInformationByHandle(dir.handle, &info) == 0) return true; // fail closed
    return (info.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT) != 0;
}

fn windowsGetAttrs(gpa: Allocator, path: []const u8) ?u32 {
    if (builtin.os.tag != .windows) return null;
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, path) catch return null;
    defer gpa.free(wide);
    const attrs = win.GetFileAttributesW(wide);
    if (attrs == win.INVALID_FILE_ATTRIBUTES) return null;
    return attrs;
}

/// Platform path syntax for separator handling and `remove_all` target parsing.
pub const PathFlavor = enum { posix, windows };

const host_path_flavor: PathFlavor = if (builtin.os.tag == .windows) .windows else .posix;

fn isSep(c: u8, flavor: PathFlavor) bool {
    return switch (flavor) {
        .posix => c == '/',
        .windows => c == '/' or c == '\\',
    };
}

fn isPathSep(c: u8) bool {
    return isSep(c, host_path_flavor);
}

/// Split of a `remove_all` target path into a parent directory path to pin and
/// a bare final component name (never empty, never `.` or `..`, never a root).
pub const RemoveTargetPath = struct {
    parent: []const u8,
    name: []const u8,
    had_trailing_sep: bool,
};

fn windowsDotOrSpaceOnly(name: []const u8) bool {
    if (name.len == 0) return true;
    for (name) |c| {
        if (c != '.' and c != ' ') return false;
    }
    return true;
}

/// Pure, cross-platform parser for `fs.remove_all` target paths.
///
/// Rejects (`null` -> `.unsafe_path`):
/// - empty paths,
/// - filesystem/volume/UNC/device roots (`/`, `//`, `C:\`, `C:`, `\\s\sh`, `\\?\C:\`, `\\?\UNC\s\sh`, `\\.\...`),
/// - paths whose final component is `.` or `..` (e.g. `.`, `..`, `dir/.`, `dir/sub/..`, `link/.`, `link/..`),
///   plus non-verbatim Windows names made solely of `.` and spaces (`". "`, `".. "`).
///
/// Crucially, intermediate `..` components are NOT lexically collapsed so `..`
/// after a symlink is resolved faithfully by the OS when opening `parent`.
pub fn parseRemoveTargetPath(path: []const u8, flavor: PathFlavor) ?RemoveTargetPath {
    if (path.len == 0) return null;

    if (flavor == .posix) {
        var end = path.len;
        while (end > 0 and path[end - 1] == '/') end -= 1;
        const had_trailing_sep = end < path.len;
        if (end == 0) return null; // "/", "//", ...

        var last_sep: ?usize = null;
        var i: usize = end;
        while (i > 0) {
            i -= 1;
            if (path[i] == '/') {
                last_sep = i;
                break;
            }
        }
        const name = if (last_sep) |s| path[s + 1 .. end] else path[0..end];
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;

        const parent: []const u8 = if (last_sep) |s| blk: {
            var p_end = s;
            while (p_end > 0 and path[p_end - 1] == '/') p_end -= 1;
            if (p_end == 0) {
                // Preserve leading `/` (or `//` for POSIX implementation-defined double slash).
                break :blk path[0 .. s + 1];
            }
            break :blk path[0..p_end];
        } else ".";

        return .{
            .parent = parent,
            .name = name,
            .had_trailing_sep = had_trailing_sep,
        };
    }

    // Windows path parsing.
    var prefix_len: usize = 0;
    var verbatim = false;

    if (path.len >= 4 and path[0] == '\\' and path[1] == '\\' and (path[2] == '?' or path[2] == '.') and path[3] == '\\') {
        verbatim = (path[2] == '?');
        const p_flavor: PathFlavor = if (verbatim) .posix else .windows;
        _ = p_flavor;
        if (verbatim and path.len >= 8 and std.ascii.eqlIgnoreCase(path[4..7], "UNC") and path[7] == '\\') {
            // `\\?\UNC\server\share\...`
            const srv_start: usize = 8;
            const srv_end = std.mem.indexOfScalarPos(u8, path, srv_start, '\\') orelse return null;
            if (srv_end == srv_start) return null;
            const sh_start = srv_end + 1;
            if (sh_start >= path.len) return null;
            const sh_end = std.mem.indexOfScalarPos(u8, path, sh_start, '\\') orelse return null;
            if (sh_end == sh_start) return null;
            prefix_len = sh_end + 1;
        } else if (path.len >= 6 and std.ascii.isAlphabetic(path[4]) and path[5] == ':') {
            // `\\?\C:\...` or `\\.\C:\...`
            if (path.len == 6) return null;
            const sep_ok = if (verbatim) path[6] == '\\' else isSep(path[6], .windows);
            if (!sep_ok) return null;
            prefix_len = 7;
        } else {
            // `\\?\Volume{...}\...` or `\\.\Device\...`
            var k: usize = 4;
            while (k < path.len and !(if (verbatim) path[k] == '\\' else isSep(path[k], .windows))) : (k += 1) {}
            if (k == 4 or k >= path.len) return null;
            prefix_len = k + 1;
        }
    } else if (path.len >= 2 and isSep(path[0], .windows) and isSep(path[1], .windows)) {
        // UNC path: `\\server\share\...` or `//server/share/...`
        const srv_start: usize = 2;
        if (srv_start >= path.len or isSep(path[srv_start], .windows)) return null;
        var srv_end = srv_start;
        while (srv_end < path.len and !isSep(path[srv_end], .windows)) : (srv_end += 1) {}
        if (srv_end >= path.len) return null;
        var sh_start = srv_end;
        while (sh_start < path.len and isSep(path[sh_start], .windows)) : (sh_start += 1) {}
        if (sh_start >= path.len) return null;
        var sh_end = sh_start;
        while (sh_end < path.len and !isSep(path[sh_end], .windows)) : (sh_end += 1) {}
        if (sh_end >= path.len) return null; // bare `\\server\share`
        prefix_len = sh_end + 1;
    } else if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') {
        if (path.len == 2) return null; // bare `C:` (CWD of drive C)
        if (isSep(path[2], .windows)) {
            prefix_len = 3; // `C:\...` or `C:/...`
        } else {
            prefix_len = 2; // drive-relative `C:foo...`
        }
    } else if (isSep(path[0], .windows)) {
        prefix_len = 1; // `\foo` or `/foo` (root of current drive)
    }

    var end = path.len;
    while (end > prefix_len and (if (verbatim) path[end - 1] == '\\' else isSep(path[end - 1], .windows))) {
        end -= 1;
    }
    const had_trailing_sep = end < path.len;
    if (end <= prefix_len) return null; // root only (e.g. `C:\`, `C:///`, `\`, `\\s\sh\`, `\\?\C:\`)

    var last_sep: ?usize = null;
    var i: usize = end;
    while (i > prefix_len) {
        i -= 1;
        if (if (verbatim) path[i] == '\\' else isSep(path[i], .windows)) {
            last_sep = i;
            break;
        }
    }

    const name = if (last_sep) |s| path[s + 1 .. end] else path[prefix_len..end];
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return null;
    if (!verbatim and windowsDotOrSpaceOnly(name)) return null;

    const parent: []const u8 = if (last_sep) |s| blk: {
        var p_end = s;
        while (p_end > prefix_len and (if (verbatim) path[p_end - 1] == '\\' else isSep(path[p_end - 1], .windows))) {
            p_end -= 1;
        }
        if (p_end <= prefix_len) {
            break :blk if (prefix_len > 0) path[0..prefix_len] else path[0 .. s + 1];
        }
        break :blk path[0..p_end];
    } else if (prefix_len > 0) path[0..prefix_len] else ".";

    return .{
        .parent = parent,
        .name = name,
        .had_trailing_sep = had_trailing_sep,
    };
}

/// Handle-relative Windows check: is `name` inside `parent_dir` a directory
/// reparse point (directory symlink / NTFS junction)? Never resolves from CWD.
fn windowsIsDirReparsePointRelative(gpa: Allocator, parent_dir: Io.Dir, name: []const u8) bool {
    if (builtin.os.tag != .windows) return false;
    const w = std.os.windows;
    const wide = std.unicode.wtf8ToWtf16LeAlloc(gpa, name) catch return false;
    defer gpa.free(wide);
    if (wide.len == 0 or wide.len > std.math.maxInt(u16) / 2) return false;

    var uname: w.UNICODE_STRING = .{
        .Length = @intCast(wide.len * @sizeOf(w.WCHAR)),
        .MaximumLength = @intCast(wide.len * @sizeOf(w.WCHAR)),
        .Buffer = wide.ptr,
    };
    const attr: w.OBJECT.ATTRIBUTES = .{
        .RootDirectory = parent_dir.handle,
        .ObjectName = &uname,
        .Attributes = .{ .CASE_INSENSITIVE = true },
    };
    var handle: w.HANDLE = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    if (w.ntdll.NtCreateFile(
        &handle,
        .{
            .SPECIFIC = .{ .FILE = .{ .READ_ATTRIBUTES = true } },
            .STANDARD = .{ .SYNCHRONIZE = true },
        },
        &attr,
        &iosb,
        null,
        .{},
        .VALID_FLAGS,
        .OPEN,
        .{
            .OPEN_REPARSE_POINT = true,
            .IO = .SYNCHRONOUS_NONALERT,
        },
        null,
        0,
    ) != .SUCCESS) return false;
    defer _ = w.ntdll.NtClose(handle);

    var basic: w.FILE.BASIC_INFORMATION = undefined;
    if (w.ntdll.NtQueryInformationFile(
        handle,
        &iosb,
        &basic,
        @sizeOf(w.FILE.BASIC_INFORMATION),
        .Basic,
    ) != .SUCCESS) return false;
    return basic.FileAttributes.REPARSE_POINT and basic.FileAttributes.DIRECTORY;
}

/// Handle-relative Windows helper: clear `FILE_ATTRIBUTE_READONLY` on a
/// non-reparse regular file `name` inside `parent_dir` via `NtCreateFile` +
/// `NtSetInformationFile(.Basic)`. Never resolves from CWD or follows links.
fn clearWindowsReadonlyRelative(gpa: Allocator, parent_dir: Io.Dir, name: []const u8) bool {
    if (builtin.os.tag != .windows) return false;
    const w = std.os.windows;
    const wide = std.unicode.wtf8ToWtf16LeAlloc(gpa, name) catch return false;
    defer gpa.free(wide);
    if (wide.len == 0 or wide.len > std.math.maxInt(u16) / 2) return false;

    var uname: w.UNICODE_STRING = .{
        .Length = @intCast(wide.len * @sizeOf(w.WCHAR)),
        .MaximumLength = @intCast(wide.len * @sizeOf(w.WCHAR)),
        .Buffer = wide.ptr,
    };
    const attr: w.OBJECT.ATTRIBUTES = .{
        .RootDirectory = parent_dir.handle,
        .ObjectName = &uname,
        .Attributes = .{ .CASE_INSENSITIVE = true },
    };
    var handle: w.HANDLE = undefined;
    var iosb: w.IO_STATUS_BLOCK = undefined;
    if (w.ntdll.NtCreateFile(
        &handle,
        .{
            .SPECIFIC = .{ .FILE = .{
                .READ_ATTRIBUTES = true,
                .WRITE_ATTRIBUTES = true,
            } },
            .STANDARD = .{ .SYNCHRONIZE = true },
        },
        &attr,
        &iosb,
        null,
        .{},
        .VALID_FLAGS,
        .OPEN,
        .{
            .NON_DIRECTORY_FILE = true,
            .OPEN_REPARSE_POINT = true,
            .IO = .SYNCHRONOUS_NONALERT,
        },
        null,
        0,
    ) != .SUCCESS) return false;
    defer _ = w.ntdll.NtClose(handle);

    var basic: w.FILE.BASIC_INFORMATION = undefined;
    if (w.ntdll.NtQueryInformationFile(
        handle,
        &iosb,
        &basic,
        @sizeOf(w.FILE.BASIC_INFORMATION),
        .Basic,
    ) != .SUCCESS) return false;
    if (basic.FileAttributes.REPARSE_POINT or !basic.FileAttributes.READONLY) return false;

    var next_attrs = basic.FileAttributes;
    next_attrs.READONLY = false;
    if (@as(w.ULONG, @bitCast(next_attrs)) == 0) {
        next_attrs.NORMAL = true;
    }
    var update: w.FILE.BASIC_INFORMATION = .{
        .CreationTime = 0,
        .LastAccessTime = 0,
        .LastWriteTime = 0,
        .ChangeTime = 0,
        .FileAttributes = next_attrs,
    };
    return w.ntdll.NtSetInformationFile(
        handle,
        &iosb,
        &update,
        @sizeOf(w.FILE.BASIC_INFORMATION),
        .Basic,
    ) == .SUCCESS;
}

fn deleteFileHandleRetry(gpa: Allocator, io: Io, parent_dir: Io.Dir, name: []const u8) !void {
    parent_dir.deleteFile(io, name) catch |e| {
        if (builtin.os.tag == .windows and e == error.AccessDenied) {
            if (clearWindowsReadonlyRelative(gpa, parent_dir, name)) {
                return parent_dir.deleteFile(io, name);
            }
        }
        return e;
    };
}

fn posixErrnoClass(e: std.posix.E) seam.ErrorClass {
    return switch (e) {
        .NOENT => .not_found,
        .NOTDIR => .not_a_directory,
        .LOOP => .symlink_loop,
        .ACCES, .PERM, .ROFS => .permission_denied,
        .EXIST => .exists,
        .ISDIR => .is_a_directory,
        .NOTEMPTY => .not_empty,
        else => .other,
    };
}

// ---------------------------------------------------------------------------
// cpuCount, stat, probeExists, probeIsDir
// ---------------------------------------------------------------------------

pub fn cpuCount() u32 {
    const n = std.Thread.getCpuCount() catch 1;
    if (n == 0) return 1;
    return @intCast(@min(n, std.math.maxInt(u32)));
}

pub fn stat(gpa: Allocator, io: Io, path: []const u8, follow_symlinks: bool) seam.Result(seam.FsStat) {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = follow_symlinks }) catch |e|
        return .{ .fail = classOf(e) };
    const kind = kindFromIo(st.kind);
    const mtime_ns: i64 = std.math.cast(i64, st.mtime.nanoseconds) orelse 0;
    if (builtin.os.tag == .windows) {
        // Zig 0.17.0 `fileStatWindows` hardcodes `.permissions = .default_file`
        // without reading `FILE_ATTRIBUTE_READONLY`, so inspect attributes directly.
        var ro = false;
        if (windowsGetAttrs(gpa, path)) |attrs| {
            ro = (attrs & win.FILE_ATTRIBUTE_READONLY) != 0;
        }
        const mode: u16 = if (ro) 0o444 else if (kind == .directory) 0o777 else 0o666;
        return .{ .ok = .{
            .kind = kind,
            .size = st.size,
            .mode = mode,
            .mtime_ns = mtime_ns,
            .readonly = ro,
        } };
    }
    const raw_mode: u16 = if (comptime @hasDecl(Io.File.Permissions, "toMode"))
        @intCast(st.permissions.toMode() & 0o7777)
    else
        0o644;
    // Doc 93 §2.2: readonly is true when the owner-write bit (0200) is clear.
    const readonly = (raw_mode & 0o200) == 0;
    return .{ .ok = .{
        .kind = kind,
        .size = st.size,
        .mode = raw_mode,
        .mtime_ns = mtime_ns,
        .readonly = readonly,
    } };
}

pub fn probeExists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true }) catch return false;
    return true;
}

pub fn probeIsDir(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = true }) catch return false;
    return st.kind == .directory;
}

// ---------------------------------------------------------------------------
// mkdir, mkdtemp, chmod
// ---------------------------------------------------------------------------

pub fn mkdir(io: Io, path: []const u8, parents: bool, mode: u16) ?seam.ErrorClass {
    const perms: Io.Dir.Permissions = if (comptime @hasDecl(Io.Dir.Permissions, "fromMode"))
        Io.Dir.Permissions.fromMode(@intCast(mode & 0o7777))
    else
        .default_dir;

    const cwd = Io.Dir.cwd();
    if (!parents) {
        cwd.createDir(io, path, perms) catch |e| return classOf(e);
        return null;
    }

    // `parents = true`: succeed if `path` already exists as a directory
    // (including "." or "/" which `createDirPathStatus` rejects as BadPathName),
    // and fail with `exists` if `path` itself is a non-directory.
    if (cwd.statFile(io, path, .{ .follow_symlinks = true })) |st| {
        return if (st.kind == .directory) null else .exists;
    } else |err| switch (err) {
        error.FileNotFound => {
            // A dangling symlink at `path` fails `follow_symlinks = true` with
            // FileNotFound, yet the path itself already exists as a non-directory.
            if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |_| {
                return .exists;
            } else |_| {}
        },
        error.NotDir => return .not_a_directory,
        else => return classOf(err),
    }

    _ = cwd.createDirPathStatus(io, path, perms) catch |e| return classOf(e);
    return null;
}

pub fn mkdtemp(
    gpa: Allocator,
    io: Io,
    scratch: *Scratch,
    prefix: []const u8,
    base_dir: []const u8,
) seam.Result([]const u8) {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    const perms: Io.Dir.Permissions = if (comptime @hasDecl(Io.Dir.Permissions, "fromMode"))
        Io.Dir.Permissions.fromMode(0o700)
    else
        .default_dir;

    const need_sep = base_dir.len > 0 and !isPathSep(base_dir[base_dir.len - 1]);
    var attempt: usize = 0;
    while (attempt < 100) : (attempt += 1) {
        var rand: [8]u8 = undefined;
        mio.hostEntropy(&rand);
        var suffix: [8]u8 = undefined;
        for (&suffix, rand) |*c, r| c.* = alphabet[r % alphabet.len];

        scratch.tmp_path.clearRetainingCapacity();
        scratch.tmp_path.ensureTotalCapacity(gpa, base_dir.len + 1 + prefix.len + suffix.len) catch
            return .{ .fail = .other };
        scratch.tmp_path.appendSliceAssumeCapacity(base_dir);
        if (need_sep) scratch.tmp_path.appendAssumeCapacity(std.fs.path.sep);
        scratch.tmp_path.appendSliceAssumeCapacity(prefix);
        scratch.tmp_path.appendSliceAssumeCapacity(&suffix);

        Io.Dir.cwd().createDir(io, scratch.tmp_path.items, perms) catch |e| {
            if (e == error.PathAlreadyExists) continue;
            return .{ .fail = classOf(e) };
        };
        return .{ .ok = scratch.tmp_path.items };
    }
    return .{ .fail = .exists };
}

pub fn chmod(gpa: Allocator, path: []const u8, mode: u16) ?seam.ErrorClass {
    if (builtin.os.tag == .windows) {
        const wide = std.unicode.wtf8ToWtf16LeAllocZ(gpa, path) catch return .other;
        defer gpa.free(wide);
        const cur = win.GetFileAttributesW(wide);
        if (cur == win.INVALID_FILE_ATTRIBUTES) return .not_found;
        const want_ro = (mode & 0x80) == 0;
        const next = if (want_ro) cur | win.FILE_ATTRIBUTE_READONLY else cur & ~win.FILE_ATTRIBUTE_READONLY;
        if (win.SetFileAttributesW(wide, next) == 0) return .permission_denied;
        return null;
    }

    const path_z = gpa.dupeSentinel(u8, path, 0) catch return .other;
    defer gpa.free(path_z);

    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        const rc = linux.fchmodat(linux.AT.FDCWD, path_z.ptr, @intCast(mode & 0o7777));
        const e = linux.errno(rc);
        return if (e == .SUCCESS) null else posixErrnoClass(e);
    } else if (comptime builtin.link_libc) {
        const rc = std.c.fchmodat(std.posix.AT.FDCWD, path_z.ptr, @intCast(mode & 0o7777), 0);
        const e = std.posix.errno(rc);
        return if (e == .SUCCESS) null else posixErrnoClass(e);
    } else {
        return .other;
    }
}

// ---------------------------------------------------------------------------
// Path formatting helpers (zero-alloc into caller buffer)
// ---------------------------------------------------------------------------

/// Append `base` + `'/'` + `rel` (omitting duplicate `'/'`, or just `base` when
/// `rel` is empty) into `dst`.
fn formatDisplayPath(gpa: Allocator, dst: *std.ArrayList(u8), base: []const u8, rel: []const u8) Allocator.Error!void {
    dst.clearRetainingCapacity();
    if (rel.len == 0) {
        try dst.appendSlice(gpa, base);
        return;
    }
    const base_is_dot = std.mem.eql(u8, base, ".");
    if (base_is_dot) {
        try dst.appendSlice(gpa, rel);
        return;
    }
    const has_sep = base.len > 0 and isPathSep(base[base.len - 1]);
    try dst.ensureUnusedCapacity(gpa, base.len + 1 + rel.len);
    dst.appendSliceAssumeCapacity(base);
    if (!has_sep and base.len > 0) dst.appendAssumeCapacity('/');
    dst.appendSliceAssumeCapacity(rel);
}

/// Append `raw` bytes as valid UTF-8, replacing any ill-formed byte with U+FFFD.
fn appendLossyUtf8(gpa: Allocator, dst: *std.ArrayList(u8), raw: []const u8) Allocator.Error!void {
    if (std.unicode.utf8ValidateSlice(raw)) {
        try dst.appendSlice(gpa, raw);
        return;
    }
    var i: usize = 0;
    while (i < raw.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            try dst.appendSlice(gpa, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + seq_len <= raw.len and std.unicode.utf8Decode(raw[i .. i + seq_len]) != error.Utf8InvalidStartByte) {
            if (std.unicode.utf8ValidateSlice(raw[i .. i + seq_len])) {
                try dst.appendSlice(gpa, raw[i .. i + seq_len]);
                i += seq_len;
                continue;
            }
        }
        try dst.appendSlice(gpa, "\u{FFFD}");
        i += 1;
    }
}

fn failEncoded(gpa: Allocator, scratch: *Scratch, class: seam.ErrorClass, path: []const u8) seam.FsListOutcome {
    seam.encodeFsListFail(gpa, &scratch.out_buf, class, path) catch return .out_of_memory;
    return .{ .encoded = scratch.out_buf.items };
}

// ---------------------------------------------------------------------------
// listDir (doc 93 §2.2, §5.2, §8.1)
// ---------------------------------------------------------------------------

const NameRef = struct { off: u32, len: u32 };

pub fn listDir(gpa: Allocator, io: Io, scratch: *Scratch, req: seam.FsListRequest) seam.FsListOutcome {
    const st0 = seam.StopPoll.check(req.stop);
    if (st0 != .none) return .{ .stopped = st0 };

    var dir = Io.Dir.cwd().openDir(io, req.dir, .{ .iterate = true, .follow_symlinks = true }) catch |e| {
        return failEncoded(gpa, scratch, classOf(e), req.dir);
    };
    defer dir.close(io);

    var names_buf: std.ArrayList(u8) = .empty;
    defer names_buf.deinit(gpa);
    var refs: std.ArrayList(NameRef) = .empty;
    defer refs.deinit(gpa);

    var it = dir.iterateAssumeFirstIteration();
    var seen: usize = 0;
    while (true) {
        if ((seen & 4095) == 0) {
            const st = seam.StopPoll.check(req.stop);
            if (st != .none) return .{ .stopped = st };
        }
        const maybe_entry = it.next(io) catch |e| {
            return failEncoded(gpa, scratch, classOf(e), req.dir);
        };
        const entry = maybe_entry orelse break;
        seen += 1;

        if (!std.unicode.utf8ValidateSlice(entry.name)) {
            if (req.skip_non_utf8) continue;
            return failEncoded(gpa, scratch, .not_utf8, req.dir);
        }
        if (req.max_entries != 0 and refs.items.len >= req.max_entries) {
            return failEncoded(gpa, scratch, .limit_exceeded, req.dir);
        }
        const off: u32 = std.math.cast(u32, names_buf.items.len) orelse return .out_of_memory;
        const len: u32 = std.math.cast(u32, entry.name.len) orelse return .out_of_memory;
        names_buf.appendSlice(gpa, entry.name) catch return .out_of_memory;
        refs.append(gpa, .{ .off = off, .len = len }) catch return .out_of_memory;
    }

    const st_sort = seam.StopPoll.check(req.stop);
    if (st_sort != .none) return .{ .stopped = st_sort };

    const SortCtx = struct {
        buf: []const u8,
        fn lessThan(ctx: @This(), a: NameRef, b: NameRef) bool {
            return std.mem.lessThan(u8, ctx.buf[a.off..][0..a.len], ctx.buf[b.off..][0..b.len]);
        }
    };
    std.mem.sortUnstable(NameRef, refs.items, SortCtx{ .buf = names_buf.items }, SortCtx.lessThan);

    // Encode format-0 `fs_list` record: [u8 status=0][u8 fmt=0][u32 count][u32 len, bytes]...
    const total_bytes = 6 + refs.items.len * 4 + names_buf.items.len;
    scratch.out_buf.clearRetainingCapacity();
    scratch.out_buf.ensureTotalCapacity(gpa, total_bytes) catch return .out_of_memory;
    scratch.out_buf.appendAssumeCapacity(0);
    scratch.out_buf.appendAssumeCapacity(0);
    scratch.out_buf.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(refs.items.len))));
    for (refs.items, 0..) |r, idx| {
        if ((idx & 4095) == 0) {
            const st_enc = seam.StopPoll.check(req.stop);
            if (st_enc != .none) return .{ .stopped = st_enc };
        }
        scratch.out_buf.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, r.len)));
        scratch.out_buf.appendSliceAssumeCapacity(names_buf.items[r.off..][0..r.len]);
    }
    return .{ .encoded = scratch.out_buf.items };
}

// ---------------------------------------------------------------------------
// walkDir (doc 93 §2.2, §5.2, §6.1, §6.4, §8.1)
// ---------------------------------------------------------------------------

const WalkKid = struct {
    off: u32,
    len: u32,
    kind: seam.FsKind,
};

const WalkFrame = struct {
    dir: Io.Dir,
    rel_len: usize,
    kids_base: usize,
    kids_end: usize,
    kids_idx: usize,
    names_base: usize,
    depth: u16,
    has_ancestor: bool,
};

pub fn walkDir(gpa: Allocator, io: Io, scratch: *Scratch, req: seam.FsWalkRequest) seam.FsListOutcome {
    const st0 = seam.StopPoll.check(req.stop);
    if (st0 != .none) return .{ .stopped = st0 };

    var root_dir = Io.Dir.cwd().openDir(io, req.dir, .{ .iterate = true, .follow_symlinks = true }) catch |e| {
        return failEncoded(gpa, scratch, classOf(e), req.dir);
    };

    var frames: std.ArrayList(WalkFrame) = .empty;
    defer {
        // Close any directories still open on the stack (in reverse order).
        while (frames.pop()) |f| {
            var d = f.dir;
            d.close(io);
        }
        frames.deinit(gpa);
    }

    var ancestors: std.ArrayList(DirId) = .empty;
    defer ancestors.deinit(gpa);

    if (req.follow_symlinks) {
        if (dirId(root_dir)) |id| {
            ancestors.append(gpa, id) catch {
                root_dir.close(io);
                return .out_of_memory;
            };
        }
    }

    // Shared flat scratch arenas across the entire DFS (zero per-dir/per-entry mallocs).
    var kid_names: std.ArrayList(u8) = .empty;
    defer kid_names.deinit(gpa);
    var kids: std.ArrayList(WalkKid) = .empty;
    defer kids.deinit(gpa);
    var rel_path: std.ArrayList(u8) = .empty;
    defer rel_path.deinit(gpa);
    var candidate_buf: std.ArrayList(u8) = .empty;
    defer candidate_buf.deinit(gpa);
    var disp_buf: std.ArrayList(u8) = .empty;
    defer disp_buf.deinit(gpa);

    // Format 0 (`glob`) collects matched paths and sorts globally at the end.
    var glob_names: std.ArrayList(u8) = .empty;
    defer glob_names.deinit(gpa);
    var glob_refs: std.ArrayList(NameRef) = .empty;
    defer glob_refs.deinit(gpa);

    // Format 1 (`walk`) streams directly into `scratch.out_buf` and patches `count`.
    var emitted_count: u32 = 0;
    if (req.include_meta) {
        scratch.out_buf.clearRetainingCapacity();
        scratch.out_buf.ensureUnusedCapacity(gpa, 6) catch {
            root_dir.close(io);
            return .out_of_memory;
        };
        scratch.out_buf.appendAssumeCapacity(0); // status = ok
        scratch.out_buf.appendAssumeCapacity(1); // format = 1 (walk)
        scratch.out_buf.appendNTimesAssumeCapacity(0, 4); // count placeholder
    }

    const depth_limit: u16 = req.max_depth orelse seam.fs_default_max_depth;
    const caller_supplied_depth = req.max_depth != null;

    if (req.initial_depth >= depth_limit) {
        root_dir.close(io);
        if (caller_supplied_depth) {
            scratch.out_buf.clearRetainingCapacity();
            scratch.out_buf.ensureTotalCapacity(gpa, 6) catch return .out_of_memory;
            scratch.out_buf.appendAssumeCapacity(0);
            scratch.out_buf.appendAssumeCapacity(if (req.include_meta) 1 else 0);
            scratch.out_buf.appendNTimesAssumeCapacity(0, 4);
            return .{ .encoded = scratch.out_buf.items };
        }
        return failEncoded(gpa, scratch, .limit_exceeded, req.dir);
    }

    // Push root frame; `defer` takes ownership of `root_dir` once appended.
    frames.append(gpa, .{
        .dir = root_dir,
        .rel_len = 0,
        .kids_base = 0,
        .kids_end = 0,
        .kids_idx = 0,
        .names_base = 0,
        .depth = req.initial_depth,
        .has_ancestor = req.follow_symlinks and ancestors.items.len > 0,
    }) catch {
        root_dir.close(io);
        return .out_of_memory;
    };

    // Read root's immediate children.
    if (readAndSortChildren(gpa, io, scratch, &frames.items[0], req, &kid_names, &kids, rel_path.items, &disp_buf)) |early| {
        return early;
    }

    while (frames.items.len > 0) {
        const stop_r = seam.StopPoll.check(req.stop);
        if (stop_r != .none) return .{ .stopped = stop_r };

        const top_idx = frames.items.len - 1;
        if (frames.items[top_idx].kids_idx >= frames.items[top_idx].kids_end) {
            // Done with this directory: pop and release its scratch slice + ancestor.
            var finished = frames.pop().?;
            finished.dir.close(io);
            kids.shrinkRetainingCapacity(finished.kids_base);
            kid_names.shrinkRetainingCapacity(finished.names_base);
            rel_path.shrinkRetainingCapacity(finished.rel_len);
            if (finished.has_ancestor) _ = ancestors.pop();
            continue;
        }

        const kid = kids.items[frames.items[top_idx].kids_idx];
        frames.items[top_idx].kids_idx += 1;

        const parent_rel_len = frames.items[top_idx].rel_len;
        const child_depth: u16 = frames.items[top_idx].depth + 1;
        const name = kid_names.items[kid.off..][0..kid.len];

        // Build relative path with '/' separator.
        rel_path.shrinkRetainingCapacity(parent_rel_len);
        if (parent_rel_len > 0) rel_path.append(gpa, '/') catch return .out_of_memory;
        rel_path.appendSlice(gpa, name) catch return .out_of_memory;

        // Build candidate path (with optional `result_prefix` for `fs.glob`).
        const emit_path: []const u8 = if (req.result_prefix.len == 0)
            rel_path.items
        else blk: {
            candidate_buf.clearRetainingCapacity();
            candidate_buf.ensureUnusedCapacity(gpa, req.result_prefix.len + 1 + rel_path.items.len) catch
                return .out_of_memory;
            candidate_buf.appendSliceAssumeCapacity(req.result_prefix);
            if (req.result_prefix[req.result_prefix.len - 1] != '/') candidate_buf.appendAssumeCapacity('/');
            candidate_buf.appendSliceAssumeCapacity(rel_path.items);
            break :blk candidate_buf.items;
        };

        // Resolve kind if `d_type` was `.unknown` (we store `.other` for unknown
        // only after statting in `readAndSortChildren`, so `kid.kind` is final).
        const kind = kid.kind;

        // Filter & emit BEFORE descending (pre-order).
        const kind_ok = (req.kinds & kind.bit()) != 0;
        const match_ok = if (req.match_fn) |mf| mf(req.match_ctx.?, emit_path, kind) else true;
        if (kind_ok and match_ok) {
            if (req.max_entries != 0 and emitted_count >= req.max_entries) {
                formatDisplayPath(gpa, &disp_buf, req.dir, rel_path.items) catch return .out_of_memory;
                return failEncoded(gpa, scratch, .limit_exceeded, disp_buf.items);
            }
            emitted_count += 1;
            if (req.include_meta) {
                const len32: u32 = std.math.cast(u32, emit_path.len) orelse return .out_of_memory;
                scratch.out_buf.ensureUnusedCapacity(gpa, 1 + 2 + 4 + emit_path.len) catch return .out_of_memory;
                scratch.out_buf.appendAssumeCapacity(@intFromEnum(kind));
                scratch.out_buf.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u16, child_depth)));
                scratch.out_buf.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, len32)));
                scratch.out_buf.appendSliceAssumeCapacity(emit_path);
            } else {
                const off: u32 = std.math.cast(u32, glob_names.items.len) orelse return .out_of_memory;
                const len32: u32 = std.math.cast(u32, emit_path.len) orelse return .out_of_memory;
                glob_names.appendSlice(gpa, emit_path) catch return .out_of_memory;
                glob_refs.append(gpa, .{ .off = off, .len = len32 }) catch return .out_of_memory;
            }
        }

        // Decide whether to descend into this entry.
        const want_descend = (kind == .directory) or (kind == .symlink and req.follow_symlinks);
        if (!want_descend) continue;

        if (child_depth >= depth_limit) {
            if (caller_supplied_depth) continue; // quiet cutoff at caller max_depth
            // Built-in ceiling exceeded: raise `limit_exceeded` naming this directory.
            // For a symlink when `follow_symlinks`, only raise if it actually points to a dir.
            if (kind == .symlink) {
                const st = frames.items[top_idx].dir.statFile(io, name, .{ .follow_symlinks = true }) catch continue;
                if (st.kind != .directory) continue;
            }
            formatDisplayPath(gpa, &disp_buf, req.dir, rel_path.items) catch return .out_of_memory;
            return failEncoded(gpa, scratch, .limit_exceeded, disp_buf.items);
        }

        // Open child directory relative to parent handle.
        const parent_dir = frames.items[top_idx].dir;
        var child_dir = parent_dir.openDir(io, name, .{
            .iterate = true,
            .follow_symlinks = req.follow_symlinks,
        }) catch |e| switch (e) {
            error.FileNotFound => continue, // vanished between readdir and openDir
            error.NotDir => continue, // symlink to file, or raced into file
            error.SymLinkLoop => {
                if (!req.follow_symlinks) continue; // raced into symlink
                formatDisplayPath(gpa, &disp_buf, req.dir, rel_path.items) catch return .out_of_memory;
                return failEncoded(gpa, scratch, .symlink_loop, disp_buf.items);
            },
            else => {
                formatDisplayPath(gpa, &disp_buf, req.dir, rel_path.items) catch return .out_of_memory;
                return failEncoded(gpa, scratch, classOf(e), disp_buf.items);
            },
        };

        // On Windows, `OPEN_REPARSE_POINT` succeeds on directory symlinks/junctions;
        // verify it is not a reparse point when `follow_symlinks == false`.
        if (!req.follow_symlinks and windowsHandleIsReparsePoint(child_dir)) {
            child_dir.close(io);
            continue;
        }

        var pushed_ancestor = false;
        if (req.follow_symlinks) {
            if (dirId(child_dir)) |cid| {
                var is_cycle = false;
                for (ancestors.items) |anc| {
                    if (anc.eql(cid)) {
                        is_cycle = true;
                        break;
                    }
                }
                if (is_cycle) {
                    child_dir.close(io);
                    continue;
                }
                ancestors.append(gpa, cid) catch {
                    child_dir.close(io);
                    return .out_of_memory;
                };
                pushed_ancestor = true;
            }
        }

        const child_kids_base = kids.items.len;
        const child_names_base = kid_names.items.len;
        frames.append(gpa, .{
            .dir = child_dir,
            .rel_len = rel_path.items.len,
            .kids_base = child_kids_base,
            .kids_end = child_kids_base,
            .kids_idx = child_kids_base,
            .names_base = child_names_base,
            .depth = child_depth,
            .has_ancestor = pushed_ancestor,
        }) catch {
            child_dir.close(io);
            if (pushed_ancestor) _ = ancestors.pop();
            return .out_of_memory;
        };

        const child_frame = &frames.items[frames.items.len - 1];
        if (readAndSortChildren(gpa, io, scratch, child_frame, req, &kid_names, &kids, rel_path.items, &disp_buf)) |early| {
            return early;
        }
    }

    if (req.include_meta) {
        std.mem.writeInt(u32, scratch.out_buf.items[2..6], emitted_count, .little);
        return .{ .encoded = scratch.out_buf.items };
    }

    const st_sort = seam.StopPoll.check(req.stop);
    if (st_sort != .none) return .{ .stopped = st_sort };

    // Format 0 (`glob`): sort matched paths globally in lexicographical UTF-8 byte order.
    const SortCtx = struct {
        buf: []const u8,
        fn lessThan(ctx: @This(), a: NameRef, b: NameRef) bool {
            return std.mem.lessThan(u8, ctx.buf[a.off..][0..a.len], ctx.buf[b.off..][0..b.len]);
        }
    };
    std.mem.sortUnstable(NameRef, glob_refs.items, SortCtx{ .buf = glob_names.items }, SortCtx.lessThan);

    const total = 6 + glob_refs.items.len * 4 + glob_names.items.len;
    scratch.out_buf.clearRetainingCapacity();
    scratch.out_buf.ensureTotalCapacity(gpa, total) catch return .out_of_memory;
    scratch.out_buf.appendAssumeCapacity(0); // status = ok
    scratch.out_buf.appendAssumeCapacity(0); // format = 0 (paths only)
    scratch.out_buf.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(glob_refs.items.len))));
    for (glob_refs.items, 0..) |r, idx| {
        if ((idx & 4095) == 0) {
            const st_enc = seam.StopPoll.check(req.stop);
            if (st_enc != .none) return .{ .stopped = st_enc };
        }
        scratch.out_buf.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, r.len)));
        scratch.out_buf.appendSliceAssumeCapacity(glob_names.items[r.off..][0..r.len]);
    }
    return .{ .encoded = scratch.out_buf.items };
}

fn readAndSortChildren(
    gpa: Allocator,
    io: Io,
    scratch: *Scratch,
    frame: *WalkFrame,
    req: seam.FsWalkRequest,
    kid_names: *std.ArrayList(u8),
    kids: *std.ArrayList(WalkKid),
    dir_rel: []const u8,
    disp_buf: *std.ArrayList(u8),
) ?seam.FsListOutcome {
    var it = frame.dir.iterateAssumeFirstIteration();
    var seen: usize = 0;
    while (true) {
        if ((seen & 4095) == 0) {
            const st = seam.StopPoll.check(req.stop);
            if (st != .none) return .{ .stopped = st };
        }
        const maybe_entry = it.next(io) catch |e| {
            formatDisplayPath(gpa, disp_buf, req.dir, dir_rel) catch return .out_of_memory;
            return failEncoded(gpa, scratch, classOf(e), disp_buf.items);
        };
        const entry = maybe_entry orelse break;
        seen += 1;

        if (!std.unicode.utf8ValidateSlice(entry.name)) {
            if (req.skip_non_utf8) continue;
            formatDisplayPath(gpa, disp_buf, req.dir, dir_rel) catch return .out_of_memory;
            return failEncoded(gpa, scratch, .not_utf8, disp_buf.items);
        }
        if (req.skip_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;

        const kind: seam.FsKind = if (entry.kind != .unknown)
            kindFromIo(entry.kind)
        else blk: {
            const st = frame.dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |e| switch (e) {
                error.FileNotFound => continue, // vanished
                else => {
                    formatDisplayPath(gpa, disp_buf, req.dir, dir_rel) catch return .out_of_memory;
                    if (disp_buf.items.len > 0 and disp_buf.items[disp_buf.items.len - 1] != '/') {
                        disp_buf.append(gpa, '/') catch return .out_of_memory;
                    }
                    disp_buf.appendSlice(gpa, entry.name) catch return .out_of_memory;
                    return failEncoded(gpa, scratch, classOf(e), disp_buf.items);
                },
            };
            break :blk kindFromIo(st.kind);
        };

        const off: u32 = std.math.cast(u32, kid_names.items.len) orelse return .out_of_memory;
        const len: u32 = std.math.cast(u32, entry.name.len) orelse return .out_of_memory;
        kid_names.appendSlice(gpa, entry.name) catch return .out_of_memory;
        kids.append(gpa, .{ .off = off, .len = len, .kind = kind }) catch return .out_of_memory;
    }

    frame.kids_end = kids.items.len;
    const st_sort = seam.StopPoll.check(req.stop);
    if (st_sort != .none) return .{ .stopped = st_sort };
    const SortCtx = struct {
        buf: []const u8,
        fn lessThan(ctx: @This(), a: WalkKid, b: WalkKid) bool {
            return std.mem.lessThan(u8, ctx.buf[a.off..][0..a.len], ctx.buf[b.off..][0..b.len]);
        }
    };
    std.mem.sortUnstable(WalkKid, kids.items[frame.kids_base..frame.kids_end], SortCtx{ .buf = kid_names.items }, SortCtx.lessThan);
    return null;
}

// ---------------------------------------------------------------------------
// removeAll (doc 93 §2.2, §6.2, §6.3, §6.4)
// ---------------------------------------------------------------------------

/// Default open directory handle cap during `removeAll` (`root_dir` stays open
/// at slot 0; deeper ancestors are evicted and safely reopened component-by-
/// component from `root_dir` when needed).
pub const default_remove_max_fds: usize = 64;

const TargetSafety = enum { safe, unsafe, access_denied };

/// Check whether `target_dir` (opened no-follow as a child of `parent_dir`) is
/// safe to recursively delete: never CWD, never an ancestor of CWD, never a
/// filesystem root, mount-point root, or bind-mount root.
///
/// Fails CLOSED (`.unsafe`) whenever safety cannot be proven (any `dirId`
/// failure, ancestor `openDir("..")` failure, or exhausting the 4096-step
/// ancestor budget without reaching the filesystem root).
fn checkRemoveTargetSafety(io: Io, parent_dir: Io.Dir, target_dir: Io.Dir) TargetSafety {
    const target_id = dirId(target_dir) orelse return .unsafe;
    const known_parent_id = dirId(parent_dir) orelse return .unsafe;

    // 1. Root / cross-device mount-point root check against pinned parent_dir.
    if (known_parent_id.eql(target_id) or known_parent_id.dev != target_id.dev) {
        return .unsafe;
    }

    // 2. CWD and every ancestor of CWD up to the filesystem root.
    //    Only returns safe from this phase when `nid.eql(cid)` proves we
    //    reached the root without encountering `target_id`.
    var cur = Io.Dir.cwd().openDir(io, ".", .{ .follow_symlinks = false }) catch return .unsafe;
    defer cur.close(io);
    var reached_root = false;
    var steps: usize = 0;
    while (steps < 4096) : (steps += 1) {
        const cid = dirId(cur) orelse return .unsafe;
        if (cid.eql(target_id)) return .unsafe;
        var next = cur.openDir(io, "..", .{ .follow_symlinks = false }) catch return .unsafe;
        const nid = dirId(next) orelse {
            next.close(io);
            return .unsafe;
        };
        if (nid.eql(cid)) {
            next.close(io);
            reached_root = true;
            break;
        }
        cur.close(io);
        cur = next;
    }
    if (!reached_root) return .unsafe;

    // 3. Cross-check `target_dir/..` to catch filesystem roots, mount roots,
    //    and same-device bind mounts where `target_dir/..` != `parent_dir`.
    var dotdot = target_dir.openDir(io, "..", .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.AccessDenied, error.PermissionDenied => return .access_denied,
        else => return .unsafe,
    };
    defer dotdot.close(io);
    const dotdot_id = dirId(dotdot) orelse return .unsafe;
    if (dotdot_id.eql(target_id) or dotdot_id.dev != target_id.dev or !dotdot_id.eql(known_parent_id)) {
        return .unsafe;
    }
    return .safe;
}

const RemoveKid = struct {
    off: u32,
    len: u32,
    is_dir: bool,
};

const RemoveFrame = struct {
    dir: ?Io.Dir,
    comp_off: u32,
    comp_len: u32,
    kids_base: usize,
    kids_end: usize,
    kids_idx: usize,
    names_base: usize,
    /// Set if reopening this frame failed (e.g. symlink swap at reopen boundary).
    aborted: bool = false,
};

pub const BeforeReopenHook = struct {
    ctx: *anyopaque,
    fire: *const fn (ctx: *anyopaque) void,
};

pub const RemoveStats = struct {
    reopen_calls: usize = 0,
    reopen_steps: usize = 0,
};

pub fn removeAll(
    gpa: Allocator,
    io: Io,
    scratch: *Scratch,
    path: []const u8,
    stop: ?seam.StopPoll,
) seam.FsRemoveAllOutcome {
    return removeAllWithMaxFds(gpa, io, scratch, path, stop, default_remove_max_fds, null, null);
}

fn removeFail(gpa: Allocator, scratch: *Scratch, class: seam.ErrorClass, path: []const u8) seam.FsRemoveAllOutcome {
    scratch.err_path.clearRetainingCapacity();
    appendLossyUtf8(gpa, &scratch.err_path, path) catch return .out_of_memory;
    return .{ .fail = .{ .class = class, .path = scratch.err_path.items } };
}

/// Parameterized entry point so tests can exercise bounded FD-stack eviction
/// and component-by-component reopen with a small cap (e.g. `max_fds = 2`),
/// deterministic symlink-swap injection right before reopen (doc 93 §6.2),
/// and countable reopen-step assertions.
pub fn removeAllWithMaxFds(
    gpa: Allocator,
    io: Io,
    scratch: *Scratch,
    path: []const u8,
    stop: ?seam.StopPoll,
    max_fds_arg: usize,
    before_reopen: ?BeforeReopenHook,
    stats: ?*RemoveStats,
) seam.FsRemoveAllOutcome {
    const st0 = seam.StopPoll.check(stop);
    if (st0 != .none) return .{ .stopped = st0 };

    // 1. Parse and validate the target path BEFORE any OS work: reject empty,
    //    roots, and ambiguous `.`/`..` terminal components with `.unsafe_path`.
    const target = parseRemoveTargetPath(path, host_path_flavor) orelse return .unsafe_path;

    const max_fds = @max(max_fds_arg, 2);
    const cwd = Io.Dir.cwd();

    // 2. Pin the parent directory handle; every subsequent stat, open, unlink,
    //    and final rmdir operates strictly on bare `target.name` relative to
    //    `parent_dir` (never following a symlink at the final component and
    //    never re-resolving `path` from CWD).
    var pinned_parent = cwd.openDir(io, target.parent, .{ .iterate = false, .follow_symlinks = true }) catch |e| switch (e) {
        error.FileNotFound => return .missing,
        else => return removeFail(gpa, scratch, classOf(e), path),
    };
    defer pinned_parent.close(io);

    // 3. Inspect `target.name` under `pinned_parent` without following symlinks.
    const root_st = pinned_parent.statFile(io, target.name, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return .missing,
        else => return removeFail(gpa, scratch, classOf(e), path),
    };

    if (root_st.kind != .directory) {
        // Trailing separator (`link/`, `file/`, `dangling/`) on a non-directory
        // or symlink: refuse with `not_a_directory` and delete NOTHING.
        if (target.had_trailing_sep) {
            return removeFail(gpa, scratch, .not_a_directory, path);
        }
        const del_res = if (builtin.os.tag == .windows and windowsIsDirReparsePointRelative(gpa, pinned_parent, target.name))
            pinned_parent.deleteDir(io, target.name)
        else
            deleteFileHandleRetry(gpa, io, pinned_parent, target.name);
        del_res catch |e| switch (e) {
            error.FileNotFound => return .missing,
            else => return removeFail(gpa, scratch, classOf(e), path),
        };
        return .removed;
    }

    // 4. Open root directory strictly no-follow relative to `pinned_parent`.
    var root_dir = pinned_parent.openDir(io, target.name, .{ .iterate = true, .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return .missing,
        error.SymLinkLoop, error.NotDir => {
            if (target.had_trailing_sep) {
                return removeFail(gpa, scratch, .not_a_directory, path);
            }
            // Raced from directory into symlink/file: unlink without following.
            deleteFileHandleRetry(gpa, io, pinned_parent, target.name) catch |ue| switch (ue) {
                error.FileNotFound => return .missing,
                else => return removeFail(gpa, scratch, classOf(ue), path),
            };
            return .removed;
        },
        else => return removeFail(gpa, scratch, classOf(e), path),
    };

    if (windowsHandleIsReparsePoint(root_dir)) {
        root_dir.close(io);
        if (target.had_trailing_sep) {
            return removeFail(gpa, scratch, .not_a_directory, path);
        }
        pinned_parent.deleteDir(io, target.name) catch |e| switch (e) {
            error.FileNotFound => return .missing,
            else => return removeFail(gpa, scratch, classOf(e), path),
        };
        return .removed;
    }

    switch (checkRemoveTargetSafety(io, pinned_parent, root_dir)) {
        .safe => {},
        .unsafe => {
            root_dir.close(io);
            return .unsafe_path;
        },
        .access_denied => {
            root_dir.close(io);
            return removeFail(gpa, scratch, .permission_denied, path);
        },
    }

    // 3. Explicit fd-relative DFS stack with bounded open handles (`max_fds`).
    var frames: std.ArrayList(RemoveFrame) = .empty;
    defer {
        while (frames.pop()) |f| {
            if (f.dir) |d| {
                var md = d;
                md.close(io);
            }
        }
        frames.deinit(gpa);
    }

    var comp_buf: std.ArrayList(u8) = .empty;
    defer comp_buf.deinit(gpa);
    var kid_names: std.ArrayList(u8) = .empty;
    defer kid_names.deinit(gpa);
    var kids: std.ArrayList(RemoveKid) = .empty;
    defer kids.deinit(gpa);

    var first_err: ?seam.ErrorClass = null;
    scratch.err_path.clearRetainingCapacity();

    frames.append(gpa, .{
        .dir = root_dir,
        .comp_off = 0,
        .comp_len = 0,
        .kids_base = 0,
        .kids_end = 0,
        .kids_idx = 0,
        .names_base = 0,
    }) catch {
        root_dir.close(io);
        return .out_of_memory;
    };
    var open_fds: usize = 1;

    // Populate root's immediate children.
    switch (readRemoveChildren(gpa, io, &frames.items[0], stop, &kid_names, &kids)) {
        .ok => {},
        .stopped => |r| return .{ .stopped = r },
        .oom => return .out_of_memory,
        .fail => |c| {
            recordFirstRemoveError(gpa, &first_err, &scratch.err_path, c, path, frames.items, comp_buf.items, null) catch return .out_of_memory;
        },
    }

    while (frames.items.len > 0) {
        const st = seam.StopPoll.check(stop);
        if (st != .none) return .{ .stopped = st };

        const top_idx = frames.items.len - 1;
        if (frames.items[top_idx].aborted or frames.items[top_idx].kids_idx >= frames.items[top_idx].kids_end) {
            const finished = frames.pop().?;
            if (finished.dir) |d| {
                var md = d;
                md.close(io);
                open_fds -= 1;
            }
            kids.shrinkRetainingCapacity(finished.kids_base);
            kid_names.shrinkRetainingCapacity(finished.names_base);

            if (frames.items.len == 0) break; // root popped; delete root outside loop

            const comp_name = comp_buf.items[finished.comp_off..][0..finished.comp_len];
            defer comp_buf.shrinkRetainingCapacity(finished.comp_off);

            // Reopen parent if it was evicted while we were deep in its subtree.
            const parent_idx = frames.items.len - 1;
            if (frames.items[parent_idx].dir == null) {
                if (before_reopen) |hook| hook.fire(hook.ctx);
                switch (reopenFrameFromRoot(io, frames.items, parent_idx, comp_buf.items, &open_fds, max_fds, stop, stats)) {
                    .ok => {},
                    .stopped => |r| return .{ .stopped = r },
                    .fail => |c| {
                        recordFirstRemoveError(gpa, &first_err, &scratch.err_path, c, path, frames.items, comp_buf.items, null) catch return .out_of_memory;
                        frames.items[parent_idx].aborted = true;
                        continue;
                    },
                }
            }
            if (!finished.aborted) {
                const parent_dir = frames.items[parent_idx].dir.?;
                parent_dir.deleteDir(io, comp_name) catch |e| switch (e) {
                    error.FileNotFound => {},
                    else => {
                        recordFirstRemoveError(gpa, &first_err, &scratch.err_path, classOf(e), path, frames.items, comp_buf.items, comp_name) catch return .out_of_memory;
                    },
                };
            }
            continue;
        }

        // Ensure top frame's directory handle is open (reopen from root_dir if evicted).
        if (frames.items[top_idx].dir == null) {
            if (before_reopen) |hook| hook.fire(hook.ctx);
            switch (reopenFrameFromRoot(io, frames.items, top_idx, comp_buf.items, &open_fds, max_fds, stop, stats)) {
                .ok => {},
                .stopped => |r| return .{ .stopped = r },
                .fail => |c| {
                    recordFirstRemoveError(gpa, &first_err, &scratch.err_path, c, path, frames.items, comp_buf.items, null) catch return .out_of_memory;
                    frames.items[top_idx].aborted = true;
                    continue;
                },
            }
        }

        const kid = kids.items[frames.items[top_idx].kids_idx];
        frames.items[top_idx].kids_idx += 1;
        const name = kid_names.items[kid.off..][0..kid.len];
        const parent_dir = frames.items[top_idx].dir.?;

        if (!kid.is_dir) {
            // Unlink file/symlink/fifo/etc. relative to parent_dir (handle-relative).
            deleteFileHandleRetry(gpa, io, parent_dir, name) catch |e| switch (e) {
                error.FileNotFound => {},
                error.IsDir => {
                    // Entry raced from file to directory (or Windows junction):
                    // `deleteDir` removes an empty dir or reparse dir cleanly.
                    parent_dir.deleteDir(io, name) catch |de| switch (de) {
                        error.FileNotFound => {},
                        else => recordFirstRemoveError(gpa, &first_err, &scratch.err_path, classOf(de), path, frames.items, comp_buf.items, name) catch return .out_of_memory,
                    };
                },
                else => recordFirstRemoveError(gpa, &first_err, &scratch.err_path, classOf(e), path, frames.items, comp_buf.items, name) catch return .out_of_memory,
            };
            continue;
        }

        // Child is a directory: open it strictly no-follow relative to parent_dir.
        var child_dir = parent_dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => continue, // vanished
            error.SymLinkLoop, error.NotDir => {
                // Concurrently swapped for a symlink or file! Unlink without crossing.
                parent_dir.deleteFile(io, name) catch |ue| switch (ue) {
                    error.FileNotFound => {},
                    else => recordFirstRemoveError(gpa, &first_err, &scratch.err_path, classOf(ue), path, frames.items, comp_buf.items, name) catch return .out_of_memory,
                };
                continue;
            },
            else => {
                recordFirstRemoveError(gpa, &first_err, &scratch.err_path, classOf(e), path, frames.items, comp_buf.items, name) catch return .out_of_memory;
                continue;
            },
        };

        // Windows: `OPEN_REPARSE_POINT` succeeds on junctions/dir-symlinks;
        // detect and unlink the reparse point without iterating into it.
        if (windowsHandleIsReparsePoint(child_dir)) {
            child_dir.close(io);
            parent_dir.deleteDir(io, name) catch |e| switch (e) {
                error.FileNotFound => {},
                else => recordFirstRemoveError(gpa, &first_err, &scratch.err_path, classOf(e), path, frames.items, comp_buf.items, name) catch return .out_of_memory,
            };
            continue;
        }

        open_fds += 1;
        // Enforce bounded open FD cap: keep frame 0 (`root_dir`) permanently open,
        // and evict the shallowest open intermediate frame (`1..top_idx`) if over cap.
        while (open_fds > max_fds) {
            var evicted = false;
            for (1..frames.items.len) |i| {
                if (frames.items[i].dir) |d| {
                    var md = d;
                    md.close(io);
                    frames.items[i].dir = null;
                    open_fds -= 1;
                    evicted = true;
                    break;
                }
            }
            if (!evicted) break;
        }

        const comp_off: u32 = std.math.cast(u32, comp_buf.items.len) orelse {
            child_dir.close(io);
            return .out_of_memory;
        };
        const comp_len: u32 = std.math.cast(u32, name.len) orelse {
            child_dir.close(io);
            return .out_of_memory;
        };
        comp_buf.appendSlice(gpa, name) catch {
            child_dir.close(io);
            return .out_of_memory;
        };

        const child_kids_base = kids.items.len;
        const child_names_base = kid_names.items.len;
        frames.append(gpa, .{
            .dir = child_dir,
            .comp_off = comp_off,
            .comp_len = comp_len,
            .kids_base = child_kids_base,
            .kids_end = child_kids_base,
            .kids_idx = child_kids_base,
            .names_base = child_names_base,
        }) catch {
            child_dir.close(io);
            comp_buf.shrinkRetainingCapacity(comp_off);
            return .out_of_memory;
        };

        switch (readRemoveChildren(gpa, io, &frames.items[frames.items.len - 1], stop, &kid_names, &kids)) {
            .ok => {},
            .stopped => |r| return .{ .stopped = r },
            .oom => return .out_of_memory,
            .fail => |c| {
                recordFirstRemoveError(gpa, &first_err, &scratch.err_path, c, path, frames.items, comp_buf.items, null) catch return .out_of_memory;
            },
        }
    }

    // Remove the root directory itself via the already-pinned parent handle
    // (never re-resolve `path` from CWD).
    pinned_parent.deleteDir(io, target.name) catch |e| switch (e) {
        error.FileNotFound => {},
        else => {
            if (first_err == null) {
                first_err = classOf(e);
                scratch.err_path.clearRetainingCapacity();
                appendLossyUtf8(gpa, &scratch.err_path, path) catch return .out_of_memory;
            }
        },
    };

    if (first_err) |c| {
        return .{ .fail = .{ .class = c, .path = scratch.err_path.items } };
    }
    return .removed;
}

fn readRemoveChildren(
    gpa: Allocator,
    io: Io,
    frame: *RemoveFrame,
    stop: ?seam.StopPoll,
    kid_names: *std.ArrayList(u8),
    kids: *std.ArrayList(RemoveKid),
) union(enum) { ok, stopped: seam.StopReason, oom, fail: seam.ErrorClass } {
    var it = frame.dir.?.iterateAssumeFirstIteration();
    var seen: usize = 0;
    while (true) {
        if ((seen & 4095) == 0) {
            const st = seam.StopPoll.check(stop);
            if (st != .none) return .{ .stopped = st };
        }
        const maybe_entry = it.next(io) catch |e| return .{ .fail = classOf(e) };
        const entry = maybe_entry orelse break;
        seen += 1;

        const is_dir: bool = switch (entry.kind) {
            .directory => true,
            .unknown => blk: {
                const st = frame.dir.?.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |e| switch (e) {
                    error.FileNotFound => continue,
                    else => break :blk false,
                };
                break :blk st.kind == .directory;
            },
            else => false,
        };

        const off: u32 = std.math.cast(u32, kid_names.items.len) orelse return .oom;
        const len: u32 = std.math.cast(u32, entry.name.len) orelse return .oom;
        kid_names.appendSlice(gpa, entry.name) catch return .oom;
        kids.append(gpa, .{ .off = off, .len = len, .is_dir = is_dir }) catch return .oom;
    }
    frame.kids_end = kids.items.len;
    return .ok;
}

/// Safely reopen `frames[target_idx]` component-by-component starting from the
/// deepest open ancestor (`>= 0`, where `frames[0].dir` is permanently pinned),
/// strictly no-follow at every step and checking `FILE_ATTRIBUTE_REPARSE_POINT`
/// on Windows. Never resolves from CWD.
///
/// Retains both a trailing window immediately below `target_idx` and evenly-
/// spaced checkpoint handles across `(start_idx .. win_start)` within `max_fds`
/// so deep-tree unwind stays O(depth log depth) instead of O(depth^2).
fn reopenFrameFromRoot(
    io: Io,
    frames: []RemoveFrame,
    target_idx: usize,
    comp_buf: []const u8,
    open_fds: *usize,
    max_fds: usize,
    stop: ?seam.StopPoll,
    stats: ?*RemoveStats,
) union(enum) { ok, stopped: seam.StopReason, fail: seam.ErrorClass } {
    std.debug.assert(target_idx > 0 and frames[0].dir != null);
    if (stats) |s| s.reopen_calls += 1;

    // Start from the deepest open ancestor < target_idx (always >= 0 because root stays open).
    var start_idx: usize = 0;
    var j: usize = target_idx;
    while (j > 0) : (j -= 1) {
        if (frames[j].dir != null) {
            start_idx = j;
            break;
        }
    }

    // Ensure at least 1 free FD slot while preserving `frames[0]` and preferring
    // to keep `frames[start_idx]` open.
    while (open_fds.* >= max_fds) {
        var evicted = false;
        for (1..frames.len) |i| {
            if (i == target_idx or i == start_idx) continue;
            if (frames[i].dir) |d| {
                var md = d;
                md.close(io);
                frames[i].dir = null;
                open_fds.* -= 1;
                evicted = true;
                break;
            }
        }
        if (!evicted) {
            if (start_idx > 0) {
                if (frames[start_idx].dir) |d| {
                    var md = d;
                    md.close(io);
                    frames[start_idx].dir = null;
                    open_fds.* -= 1;
                }
                start_idx = 0;
                var k: usize = target_idx;
                while (k > 0) : (k -= 1) {
                    if (frames[k].dir != null) {
                        start_idx = k;
                        break;
                    }
                }
            } else break;
        }
    }

    const free_slots: usize = if (open_fds.* < max_fds) max_fds - open_fds.* else 1;
    const span: usize = target_idx - start_idx;
    const win_size: usize = if (span <= free_slots) span else if (free_slots <= 1) 1 else @max(1, free_slots / 2);
    const win_start: usize = target_idx - win_size + 1;
    const ckpt_slots: usize = if (span <= free_slots or free_slots <= 1) 0 else free_slots - win_size;
    const ckpt_span: usize = if (win_start > start_idx + 1) win_start - (start_idx + 1) else 0;
    const stride: usize = if (ckpt_slots > 0 and ckpt_span > 0)
        @max(@as(usize, 1), (ckpt_span + ckpt_slots) / (ckpt_slots + 1))
    else
        1;

    var cur = frames[start_idx].dir.?;
    var owns_cur = false;
    defer if (owns_cur) cur.close(io);

    var kept_ckpts: usize = 0;
    for (start_idx + 1 .. target_idx + 1) |k| {
        const st = seam.StopPoll.check(stop);
        if (st != .none) return .{ .stopped = st };
        if (stats) |s| s.reopen_steps += 1;

        const comp = comp_buf[frames[k].comp_off..][0..frames[k].comp_len];
        var next = cur.openDir(io, comp, .{ .iterate = false, .follow_symlinks = false }) catch |e| {
            return .{ .fail = classOf(e) };
        };
        if (windowsHandleIsReparsePoint(next)) {
            next.close(io);
            return .{ .fail = .symlink_loop };
        }
        if (owns_cur) {
            cur.close(io);
            owns_cur = false;
        }

        const retain = if (span <= free_slots)
            true
        else if (k >= win_start)
            true
        else if (kept_ckpts < ckpt_slots and ((k - start_idx) % stride == 0)) blk: {
            kept_ckpts += 1;
            break :blk true;
        } else false;

        if (retain) {
            frames[k].dir = next;
            open_fds.* += 1;
            cur = next;
            owns_cur = false;
        } else {
            cur = next;
            owns_cur = true;
        }
    }

    std.debug.assert(frames[target_idx].dir != null and !owns_cur);
    return .ok;
}

fn buildRawPath(
    gpa: Allocator,
    dst: *std.ArrayList(u8),
    root_path: []const u8,
    frames: []const RemoveFrame,
    comp_buf: []const u8,
    extra: ?[]const u8,
) Allocator.Error!void {
    dst.clearRetainingCapacity();
    try dst.appendSlice(gpa, root_path);
    for (frames[1..]) |f| {
        if (dst.items.len > 0 and !isPathSep(dst.items[dst.items.len - 1])) {
            try dst.append(gpa, '/');
        }
        try dst.appendSlice(gpa, comp_buf[f.comp_off..][0..f.comp_len]);
    }
    if (extra) |name| {
        if (dst.items.len > 0 and !isPathSep(dst.items[dst.items.len - 1])) {
            try dst.append(gpa, '/');
        }
        try dst.appendSlice(gpa, name);
    }
}

fn recordFirstRemoveError(
    gpa: Allocator,
    first_err: *?seam.ErrorClass,
    err_path: *std.ArrayList(u8),
    class: seam.ErrorClass,
    root_path: []const u8,
    frames: []const RemoveFrame,
    comp_buf: []const u8,
    extra: ?[]const u8,
) Allocator.Error!void {
    if (first_err.* != null) return;
    first_err.* = class;
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(gpa);
    try buildRawPath(gpa, &raw, root_path, frames, comp_buf, extra);
    err_path.clearRetainingCapacity();
    try appendLossyUtf8(gpa, err_path, raw.items);
}

// ---------------------------------------------------------------------------
// Unit tests (real OS, scratch directories under `.zig-cache/tmp`)
// ---------------------------------------------------------------------------

const testing = std.testing;

fn scratchPath(buf: []u8, tmp: *const testing.TmpDir, rel: []const u8) []const u8 {
    if (rel.len == 0) {
        return std.fmt.bufPrint(buf, ".zig-cache{c}tmp{c}{s}", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path }) catch unreachable;
    }
    return std.fmt.bufPrint(buf, ".zig-cache{c}tmp{c}{s}{c}{s}", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep, rel }) catch unreachable;
}

test "fs_host: cpuCount is >= 1" {
    try testing.expect(cpuCount() >= 1);
}

test "fs_host: stat, probeExists, probeIsDir, mkdir, mkdtemp, chmod" {
    const gpa = testing.allocator;
    const io = mio.hostIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);

    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const nested = scratchPath(&b1, &tmp, "a/b/c");
    const file_p = scratchPath(&b2, &tmp, "a/b/c/f.txt");

    // mkdir parents=false fails on missing parent, parents=true succeeds & is idempotent.
    try testing.expectEqual(@as(?seam.ErrorClass, .not_found), mkdir(io, nested, false, 0o755));
    try testing.expectEqual(@as(?seam.ErrorClass, null), mkdir(io, nested, true, 0o755));
    try testing.expectEqual(@as(?seam.ErrorClass, null), mkdir(io, nested, true, 0o755));
    try testing.expectEqual(@as(?seam.ErrorClass, .exists), mkdir(io, nested, false, 0o755));
    try testing.expect(probeExists(io, nested));
    try testing.expect(probeIsDir(io, nested));

    // Create file inside nested dir.
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/c/f.txt", .data = "hello" });
    try testing.expect(probeExists(io, file_p));
    try testing.expect(!probeIsDir(io, file_p));
    try testing.expectEqual(@as(?seam.ErrorClass, .exists), mkdir(io, file_p, true, 0o755));

    // stat & chmod round-trip.
    const st = switch (stat(gpa, io, file_p, true)) {
        .ok => |s| s,
        .fail => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(seam.FsKind.file, st.kind);
    try testing.expectEqual(@as(u64, 5), st.size);
    try testing.expect(!st.readonly);

    if (builtin.os.tag != .windows) {
        try testing.expectEqual(@as(?seam.ErrorClass, null), chmod(gpa, file_p, 0o750));
        const st2 = stat(gpa, io, file_p, true).ok;
        try testing.expectEqual(@as(u16, 0o750), st2.mode);
        try testing.expect(!st2.readonly);
        try testing.expectEqual(@as(?seam.ErrorClass, null), chmod(gpa, file_p, 0o444));
        const st3 = stat(gpa, io, file_p, true).ok;
        try testing.expectEqual(@as(u16, 0o444), st3.mode);
        try testing.expect(st3.readonly);
        _ = chmod(gpa, file_p, 0o644);
    }

    // mkdtemp inside tmp dir.
    var root_buf: [256]u8 = undefined;
    const root_p = scratchPath(&root_buf, &tmp, "");
    const td = switch (mkdtemp(gpa, io, &scratch, "pref_", root_p)) {
        .ok => |p| try gpa.dupe(u8, p),
        .fail => return error.TestUnexpectedResult,
    };
    defer gpa.free(td);
    try testing.expect(std.mem.indexOf(u8, td, "pref_") != null);
    try testing.expect(probeIsDir(io, td));
    if (builtin.os.tag != .windows) {
        const td_st = stat(gpa, io, td, true).ok;
        try testing.expectEqual(@as(u16, 0o700), td_st.mode);
    }
}

test "fs_host: listDir, walkDir (cycles, depth limits, non-UTF-8, stop poll)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = mio.hostIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);

    try tmp.dir.createDirPath(io, "sub/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".hidden", .data = "h" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/deep/leaf.txt", .data = "l" });
    // Symlink cycle: sub/loop -> ..
    try tmp.dir.symLink(io, "..", "sub/loop", .{ .is_directory = true });

    var root_buf: [256]u8 = undefined;
    const root_p = scratchPath(&root_buf, &tmp, "");

    // listDir returns sorted bare names.
    const lr = listDir(gpa, io, &scratch, .{ .dir = root_p });
    const enc = lr.encoded;
    try testing.expectEqual(@as(u8, 0), enc[0]); // status ok
    try testing.expectEqual(@as(u8, 0), enc[1]); // format 0
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, enc[2..6], .little));

    // listDir on regular file fails with not_a_directory.
    var f_buf: [256]u8 = undefined;
    const lr_file = listDir(gpa, io, &scratch, .{ .dir = scratchPath(&f_buf, &tmp, "a.txt") });
    try testing.expectEqual(@as(u8, 1), lr_file.encoded[0]);
    try testing.expectEqual(@intFromEnum(seam.ErrorClass.not_a_directory), lr_file.encoded[1]);

    // walkDir with follow_symlinks=true terminates despite cycle `sub/loop -> ..`.
    const wr_cyc = walkDir(gpa, io, &scratch, .{
        .dir = root_p,
        .follow_symlinks = true,
        .skip_hidden = true,
        .include_meta = true,
    });
    try testing.expectEqual(@as(u8, 0), wr_cyc.encoded[0]);
    try testing.expectEqual(@as(u8, 1), wr_cyc.encoded[1]);
    // Entries: a.txt, b.txt, sub, sub/deep, sub/deep/leaf.txt, sub/loop (6 total; loop not descended).
    try testing.expectEqual(@as(u32, 6), std.mem.readInt(u32, wr_cyc.encoded[2..6], .little));

    // Caller max_depth=1 stops quietly (returns immediate children only).
    const wr_d1 = walkDir(gpa, io, &scratch, .{
        .dir = root_p,
        .max_depth = 1,
        .skip_hidden = true,
    });
    try testing.expectEqual(@as(u8, 0), wr_d1.encoded[0]);
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, wr_d1.encoded[2..6], .little));

    // StopPoll cancels cleanly before encoding.
    const Stopper = struct {
        fn poll(_: *anyopaque) seam.StopReason {
            return .interrupted;
        }
    };
    var dummy: u8 = 0;
    const stopped = walkDir(gpa, io, &scratch, .{
        .dir = root_p,
        .stop = .{ .ctx = &dummy, .poll = &Stopper.poll },
    });
    try testing.expectEqual(seam.StopReason.interrupted, stopped.stopped);

    // Non-UTF-8 entry fails with not_utf8 naming directory unless skip_non_utf8=true.
    const bad_name = "bad_\xff_file";
    try tmp.dir.writeFile(io, .{ .sub_path = bad_name, .data = "x" });
    const lr_bad = listDir(gpa, io, &scratch, .{ .dir = root_p, .skip_non_utf8 = false });
    try testing.expectEqual(@as(u8, 1), lr_bad.encoded[0]);
    try testing.expectEqual(@intFromEnum(seam.ErrorClass.not_utf8), lr_bad.encoded[1]);
    const err_len = std.mem.readInt(u32, lr_bad.encoded[2..6], .little);
    try testing.expectEqualStrings(root_p, lr_bad.encoded[6..][0..err_len]);

    const lr_skip = listDir(gpa, io, &scratch, .{ .dir = root_p, .skip_non_utf8 = true });
    try testing.expectEqual(@as(u8, 0), lr_skip.encoded[0]);
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, lr_skip.encoded[2..6], .little));
}

test "fs_host: removeAll CWD/ancestor/root guard, symlink safety, non-UTF-8, bounded FD reopen" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = mio.hostIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);

    // 1. Refuse empty, ".", "..", "/", and absolute path to CWD.
    try testing.expectEqual(seam.FsRemoveAllOutcome.unsafe_path, removeAll(gpa, io, &scratch, "", null));
    try testing.expectEqual(seam.FsRemoveAllOutcome.unsafe_path, removeAll(gpa, io, &scratch, ".", null));
    try testing.expectEqual(seam.FsRemoveAllOutcome.unsafe_path, removeAll(gpa, io, &scratch, "..", null));
    try testing.expectEqual(seam.FsRemoveAllOutcome.unsafe_path, removeAll(gpa, io, &scratch, "/", null));
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io, &cwd_buf);
    try testing.expectEqual(seam.FsRemoveAllOutcome.unsafe_path, removeAll(gpa, io, &scratch, cwd_buf[0..cwd_len], null));

    // 2. Missing path returns `.missing`.
    var miss_buf: [256]u8 = undefined;
    try testing.expectEqual(seam.FsRemoveAllOutcome.missing, removeAll(gpa, io, &scratch, scratchPath(&miss_buf, &tmp, "does_not_exist"), null));

    // 3. Symlink safety: root symlink AND nested subdir symlink never delete target.
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/precious.txt", .data = "keep" });
    var out_buf: [256]u8 = undefined;
    const out_p = scratchPath(&out_buf, &tmp, "outside");

    try tmp.dir.symLink(io, "outside", "root_link", .{ .is_directory = true });
    var rl_buf: [256]u8 = undefined;
    try testing.expectEqual(seam.FsRemoveAllOutcome.removed, removeAll(gpa, io, &scratch, scratchPath(&rl_buf, &tmp, "root_link"), null));
    try testing.expect(probeExists(io, out_p));

    // Deep tree (depth 6) with non-UTF-8 file and nested dir symlink, deleted with max_fds=2!
    try tmp.dir.createDirPath(io, "tree/d1/d2/d3/d4/d5");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/d1/d2/d3/d4/d5/leaf.txt", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/d1/raw_\xff_byte", .data = "y" });
    try tmp.dir.symLink(io, "../outside", "tree/link_to_out", .{ .is_directory = true });

    var tree_buf: [256]u8 = undefined;
    const tree_p = scratchPath(&tree_buf, &tmp, "tree");
    try testing.expectEqual(seam.FsRemoveAllOutcome.removed, removeAllWithMaxFds(gpa, io, &scratch, tree_p, null, 2, null, null));
    try testing.expect(!probeExists(io, tree_p));
    // Outside target and its precious file are untouched!
    var prec_buf: [256]u8 = undefined;
    try testing.expect(probeExists(io, scratchPath(&prec_buf, &tmp, "outside/precious.txt")));
}

test "doc 93: removeAll bounded FD-stack reopen refuses symlink swap (TOCTOU)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = mio.hostIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);

    // Build `tree/d1/d2/d3/leaf.txt`, plus `tree/d1/d2/victim.txt` and `outside/{precious.txt,victim.txt}`.
    // With `max_fds = 2`, descending into `d3` evicts `d1` and `d2`. When `d3`
    // finishes and `removeAll` goes to reopen `d2`, our hook swaps `tree/d1/d2`
    // for a symlink pointing to `outside`. `reopenFrameFromRoot` must refuse to
    // cross the symlink and leave BOTH `outside/precious.txt` and `outside/victim.txt` untouched!
    try tmp.dir.createDirPath(io, "tree/d1/d2/d3");
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/d1/d2/d3/leaf.txt", .data = "leaf" });
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/d1/d2/victim.txt", .data = "tree-victim" });
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/precious.txt", .data = "keep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/victim.txt", .data = "outside-victim" });

    var tree_buf: [256]u8 = undefined;
    const tree_p = scratchPath(&tree_buf, &tmp, "tree");
    var d2_buf: [256]u8 = undefined;
    const d2_p = scratchPath(&d2_buf, &tmp, "tree/d1/d2");
    var aside_buf: [256]u8 = undefined;
    const aside_p = scratchPath(&aside_buf, &tmp, "aside_d2");
    var out_buf: [256]u8 = undefined;
    const out_p = scratchPath(&out_buf, &tmp, "outside");
    var abs_out_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_out_len = try Io.Dir.cwd().realPathFile(io, out_p, &abs_out_buf);
    const abs_out = abs_out_buf[0..abs_out_len];

    const SwapCtx = struct {
        io: Io,
        d2_path: []const u8,
        aside_path: []const u8,
        target_path: []const u8,
        fired: bool = false,

        fn fire(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fired) return;
            self.fired = true;
            const cwd = Io.Dir.cwd();
            cwd.rename(self.d2_path, cwd, self.aside_path, self.io) catch return;
            cwd.symLink(self.io, self.target_path, self.d2_path, .{ .is_directory = true }) catch {};
        }
    };

    var swap_ctx: SwapCtx = .{
        .io = io,
        .d2_path = d2_p,
        .aside_path = aside_p,
        .target_path = abs_out,
    };

    const outcome = removeAllWithMaxFds(gpa, io, &scratch, tree_p, null, 2, .{
        .ctx = @ptrCast(&swap_ctx),
        .fire = &SwapCtx.fire,
    }, null);
    try testing.expect(swap_ctx.fired);
    // Linux returns `ENOTDIR` (`not_a_directory`) when `O_DIRECTORY | O_NOFOLLOW`
    // hits a symlink; macOS/BSD and Windows reparse checks return `symlink_loop`.
    switch (outcome) {
        .fail => |f| try testing.expect(f.class == .symlink_loop or f.class == .not_a_directory),
        else => return error.TestUnexpectedResult,
    }

    // Outside directory and BOTH files inside it must be completely untouched!
    var prec_buf: [256]u8 = undefined;
    var vic_buf: [256]u8 = undefined;
    try testing.expect(probeExists(io, scratchPath(&prec_buf, &tmp, "outside/precious.txt")));
    try testing.expect(probeExists(io, scratchPath(&vic_buf, &tmp, "outside/victim.txt")));
}

test "doc 93: parseRemoveTargetPath POSIX and Windows root, trailing-sep, dot, and symlink-parent spellings" {
    // POSIX rejected (unsafe roots & ambiguous dot/dotdot terminal components).
    const posix_reject = [_][]const u8{
        "",      "/",        "//",         "///",     ".",      "..",
        "./",    "../",      "a/.",        "a/./",    "a/..",   "a/../",
        "link/.", "dir/sub/..", "/.",      "/..",     "a//.",   "a//..///",
    };
    for (posix_reject) |p| {
        try testing.expectEqual(@as(?RemoveTargetPath, null), parseRemoveTargetPath(p, .posix));
    }

    // POSIX accepted.
    const PCase = struct { in: []const u8, parent: []const u8, name: []const u8, trailing: bool };
    const posix_ok = [_]PCase{
        .{ .in = "foo", .parent = ".", .name = "foo", .trailing = false },
        .{ .in = "foo/", .parent = ".", .name = "foo", .trailing = true },
        .{ .in = "foo//", .parent = ".", .name = "foo", .trailing = true },
        .{ .in = "/foo", .parent = "/", .name = "foo", .trailing = false },
        .{ .in = "//foo", .parent = "//", .name = "foo", .trailing = false },
        .{ .in = "a/b/c", .parent = "a/b", .name = "c", .trailing = false },
        .{ .in = "a//b//c//", .parent = "a//b", .name = "c", .trailing = true },
        // Intermediate `..` must NOT be lexically collapsed (symlink-safe).
        .{ .in = "link/../victim", .parent = "link/..", .name = "victim", .trailing = false },
        .{ .in = "link/../victim/", .parent = "link/..", .name = "victim", .trailing = true },
        // Backslash is a literal filename character on POSIX.
        .{ .in = "backslash\\", .parent = ".", .name = "backslash\\", .trailing = false },
    };
    for (posix_ok) |c| {
        const got = parseRemoveTargetPath(c.in, .posix) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(c.parent, got.parent);
        try testing.expectEqualStrings(c.name, got.name);
        try testing.expectEqual(c.trailing, got.had_trailing_sep);
    }

    // Windows rejected.
    const win_reject = [_][]const u8{
        "",                "\\",               "/",                 "\\\\",
        "C:",              "C:\\",             "C:/",               "C:\\\\",
        "\\\\srv\\share",  "\\\\srv\\share\\", "//srv/share",       "//srv/share/",
        "\\\\?\\C:",       "\\\\?\\C:\\",      "\\\\?\\UNC\\s\\sh", "\\\\?\\UNC\\s\\sh\\",
        "\\\\.\\C:\\",     "\\\\?\\Vol\\",     ".",                 "..",
        "dir\\.",          "dir\\..",          "dir\\. ",           "dir\\.. ",
        "dir\\...",        "C:\\.",            "C:\\..",            "C:.",
        "C:..",            "C:\\dir\\sub\\..", "link/.",            "link\\..",
    };
    for (win_reject) |p| {
        try testing.expectEqual(@as(?RemoveTargetPath, null), parseRemoveTargetPath(p, .windows));
    }

    // Windows accepted.
    const win_ok = [_]PCase{
        .{ .in = "foo", .parent = ".", .name = "foo", .trailing = false },
        .{ .in = "foo\\", .parent = ".", .name = "foo", .trailing = true },
        .{ .in = "foo/", .parent = ".", .name = "foo", .trailing = true },
        .{ .in = "C:\\foo", .parent = "C:\\", .name = "foo", .trailing = false },
        .{ .in = "C:\\foo\\", .parent = "C:\\", .name = "foo", .trailing = true },
        .{ .in = "C:\\a\\b\\", .parent = "C:\\a", .name = "b", .trailing = true },
        .{ .in = "C:foo", .parent = "C:", .name = "foo", .trailing = false },
        .{ .in = "\\\\srv\\share\\dir\\", .parent = "\\\\srv\\share\\", .name = "dir", .trailing = true },
        .{ .in = "\\\\?\\C:\\dir\\", .parent = "\\\\?\\C:\\", .name = "dir", .trailing = true },
        .{ .in = "\\\\?\\UNC\\srv\\sh\\dir", .parent = "\\\\?\\UNC\\srv\\sh\\", .name = "dir", .trailing = false },
        .{ .in = "link\\..\\victim", .parent = "link\\..", .name = "victim", .trailing = false },
    };
    for (win_ok) |c| {
        const got = parseRemoveTargetPath(c.in, .windows) orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(c.parent, got.parent);
        try testing.expectEqualStrings(c.name, got.name);
        try testing.expectEqual(c.trailing, got.had_trailing_sep);
    }
}

test "doc 93: removeAll refuses link/, link//, link/., link/.., dir/., dir/sub/.., file/, dangling/ without deleting anything" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = mio.hostIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);

    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/keep.txt", .data = "precious" });
    try tmp.dir.symLink(io, "outside", "link", .{ .is_directory = true });
    try tmp.dir.symLink(io, "does_not_exist", "dangling", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "hello" });
    try tmp.dir.createDirPath(io, "dir/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/inside.txt", .data = "stay" });
    try tmp.dir.writeFile(io, .{ .sub_path = "dir/sub/x.txt", .data = "stay2" });

    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const keep_p = scratchPath(&b1, &tmp, "outside/keep.txt");
    const link_p = scratchPath(&b2, &tmp, "link");

    // Trailing slash on symlink MUST fail with not_a_directory and delete NOTHING.
    for ([_][]const u8{ "link/", "link//" }) |rel| {
        var pb: [256]u8 = undefined;
        switch (removeAll(gpa, io, &scratch, scratchPath(&pb, &tmp, rel), null)) {
            .fail => |f| try testing.expectEqual(seam.ErrorClass.not_a_directory, f.class),
            else => return error.TestUnexpectedResult,
        }
        try testing.expect(probeExists(io, keep_p));
        try testing.expectEqual(seam.FsKind.symlink, stat(gpa, io, link_p, false).ok.kind);
    }

    // Trailing slash on file or dangling symlink MUST fail with not_a_directory and delete NOTHING.
    {
        var fb: [256]u8 = undefined;
        var fsl: [256]u8 = undefined;
        switch (removeAll(gpa, io, &scratch, scratchPath(&fsl, &tmp, "file.txt/"), null)) {
            .fail => |f| try testing.expectEqual(seam.ErrorClass.not_a_directory, f.class),
            else => return error.TestUnexpectedResult,
        }
        try testing.expect(probeExists(io, scratchPath(&fb, &tmp, "file.txt")));

        var db: [256]u8 = undefined;
        var dsl: [256]u8 = undefined;
        switch (removeAll(gpa, io, &scratch, scratchPath(&dsl, &tmp, "dangling/"), null)) {
            .fail => |f| try testing.expectEqual(seam.ErrorClass.not_a_directory, f.class),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(seam.FsKind.symlink, stat(gpa, io, scratchPath(&db, &tmp, "dangling"), false).ok.kind);
        // mkdir(parents=true) on a dangling symlink must return .exists (not .not_found).
        try testing.expectEqual(@as(?seam.ErrorClass, .exists), mkdir(io, scratchPath(&db, &tmp, "dangling"), true, 0o755));
    }

    // Dot/dotdot terminal components MUST return .unsafe_path and delete NOTHING.
    for ([_][]const u8{ "link/.", "link/..", "dir/.", "dir/sub/.." }) |rel| {
        var pb: [256]u8 = undefined;
        try testing.expectEqual(seam.FsRemoveAllOutcome.unsafe_path, removeAll(gpa, io, &scratch, scratchPath(&pb, &tmp, rel), null));
    }
    try testing.expect(probeExists(io, keep_p));
    var in_b: [256]u8 = undefined;
    var sub_b: [256]u8 = undefined;
    try testing.expect(probeExists(io, scratchPath(&in_b, &tmp, "dir/inside.txt")));
    try testing.expect(probeExists(io, scratchPath(&sub_b, &tmp, "dir/sub/x.txt")));

    // Real directory with trailing slash removes cleanly via pinned parent.
    var dir_sl: [256]u8 = undefined;
    var dir_b: [256]u8 = undefined;
    try testing.expectEqual(seam.FsRemoveAllOutcome.removed, removeAll(gpa, io, &scratch, scratchPath(&dir_sl, &tmp, "dir/"), null));
    try testing.expect(!probeExists(io, scratchPath(&dir_b, &tmp, "dir")));

    // Bare symlink removes ONLY the symlink; target stays intact.
    try testing.expectEqual(seam.FsRemoveAllOutcome.removed, removeAll(gpa, io, &scratch, link_p, null));
    try testing.expect(probeExists(io, keep_p));
}

test "doc 93: POSIX directory with literal trailing backslash in mkdtemp, listDir, walkDir, removeAll" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = mio.hostIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);

    try tmp.dir.createDir(io, "backslash\\", .default_dir);
    var base_buf: [256]u8 = undefined;
    const base_p = scratchPath(&base_buf, &tmp, "backslash\\");

    const mk = mkdtemp(gpa, io, &scratch, "p_", base_p);
    const created = switch (mk) {
        .ok => |p| try gpa.dupe(u8, p),
        .fail => return error.TestUnexpectedResult,
    };
    defer gpa.free(created);

    // Must have inserted '/' after the literal trailing '\'.
    const expected_prefix = try std.fmt.allocPrint(gpa, "{s}/p_", .{base_p});
    defer gpa.free(expected_prefix);
    try testing.expect(std.mem.startsWith(u8, created, expected_prefix));
    try testing.expect(probeIsDir(io, created));

    // listDir, walkDir, and removeAll all handle the literal backslash directory cleanly.
    const listed = listDir(gpa, io, &scratch, .{ .dir = base_p });
    try testing.expect(listed == .encoded and listed.encoded[0] == 0);
    const walked = walkDir(gpa, io, &scratch, .{ .dir = base_p, .include_meta = true });
    try testing.expect(walked == .encoded and walked.encoded[0] == 0);
    try testing.expectEqual(seam.FsRemoveAllOutcome.removed, removeAll(gpa, io, &scratch, base_p, null));
    try testing.expect(!probeExists(io, base_p));
}

test "doc 93: removeAll deep-chain reopen is sub-quadratic and honors mid-traversal stop polling" {
    const gpa = testing.allocator;
    const io = mio.hostIo();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var scratch: Scratch = .{};
    defer scratch.deinit(gpa);

    // 1. 260-level chain with max_fds=16: checkpoint+window caching keeps
    //    reopen steps sub-quadratic (< 1500 vs ~30,000 quadratic).
    try tmp.dir.createDir(io, "deep", .default_dir);
    {
        var cur = try tmp.dir.openDir(io, "deep", .{});
        defer cur.close(io);
        var i: usize = 0;
        while (i < 260) : (i += 1) {
            try cur.createDir(io, "d", .default_dir);
            const next = try cur.openDir(io, "d", .{});
            cur.close(io);
            cur = next;
        }
    }
    var deep_buf: [256]u8 = undefined;
    const deep_p = scratchPath(&deep_buf, &tmp, "deep");
    var stats: RemoveStats = .{};
    try testing.expectEqual(
        seam.FsRemoveAllOutcome.removed,
        removeAllWithMaxFds(gpa, io, &scratch, deep_p, null, 16, null, &stats),
    );
    try testing.expect(!probeExists(io, deep_p));
    try testing.expect(stats.reopen_calls > 0);
    try testing.expect(stats.reopen_steps < 1500);

    // 2. Mid-traversal cancellation (triggers after N polls) in listDir, walkDir, and removeAll reopen.
    const CountdownStop = struct {
        remaining: usize,
        fn poll(raw: *anyopaque) seam.StopReason {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.remaining == 0) return .terminated;
            self.remaining -= 1;
            return .none;
        }
    };

    try tmp.dir.createDir(io, "stop_tree", .default_dir);
    {
        var cur = try tmp.dir.openDir(io, "stop_tree", .{});
        defer cur.close(io);
        var i: usize = 0;
        while (i < 30) : (i += 1) {
            try cur.createDir(io, "d", .default_dir);
            const next = try cur.openDir(io, "d", .{});
            cur.close(io);
            cur = next;
        }
    }
    var st_buf: [256]u8 = undefined;
    const st_p = scratchPath(&st_buf, &tmp, "stop_tree");

    // listDir: fires after initial entry poll (on sort/encode poll).
    var c_list: CountdownStop = .{ .remaining = 2 };
    const lr = listDir(gpa, io, &scratch, .{ .dir = st_p, .stop = .{ .ctx = @ptrCast(&c_list), .poll = &CountdownStop.poll } });
    try testing.expectEqual(seam.FsListOutcome{ .stopped = .terminated }, lr);

    // walkDir: fires mid-descent after 5 polls.
    var c_walk: CountdownStop = .{ .remaining = 5 };
    const wr = walkDir(gpa, io, &scratch, .{ .dir = st_p, .include_meta = true, .stop = .{ .ctx = @ptrCast(&c_walk), .poll = &CountdownStop.poll } });
    try testing.expectEqual(seam.FsListOutcome{ .stopped = .terminated }, wr);

    // removeAll: fires mid-reopen with max_fds=2.
    var c_rm: CountdownStop = .{ .remaining = 70 };
    const rr = removeAllWithMaxFds(gpa, io, &scratch, st_p, .{ .ctx = @ptrCast(&c_rm), .poll = &CountdownStop.poll }, 2, null, null);
    try testing.expectEqual(seam.FsRemoveAllOutcome{ .stopped = .terminated }, rr);
}
