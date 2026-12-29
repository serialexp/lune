//! OS append handles for synchronous and asynchronous host filesystem effects.
//! Zig 0.17's Io.Dir open/create options do not expose atomic append.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const windows = std.os.windows;

pub const Access = enum { write, update, one_shot };

/// Open without truncating. Restoring a handle must never create a missing file.
pub fn open(io: Io, path: []const u8, access: Access, create: bool) !Io.File {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
    if (builtin.os.tag == .windows) return openWindows(io, path, access, create);

    var flags: posix.O = .{
        .ACCMODE = if (access == .update) .RDWR else .WRONLY,
        .CREAT = create,
        .APPEND = true,
        .CLOEXEC = true,
    };
    if (@hasField(posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    // std.posix.openat drops EROFS, which the original Io.Dir open mapped
    // to a permission error. Keep that mapping at the host boundary.
    const path_z = try posix.toPosixPath(path);
    const openat = if (posix.lfs64_abi) posix.system.openat64 else posix.system.openat;
    while (true) {
        const rc = openat(posix.AT.FDCWD, &path_z, flags, @as(posix.mode_t, 0o666));
        switch (posix.errno(rc)) {
            .SUCCESS => return .{ .handle = @intCast(rc), .flags = .{ .nonblocking = false } },
            .INTR => continue,
            else => |err| return openError(err),
        }
    }
}

fn openError(err: posix.E) anyerror {
    return switch (err) {
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .ROFS => error.ReadOnlyFileSystem,
        .NOENT, .SRCH => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .INVAL, .ILSEQ => error.BadPathName,
        .NAMETOOLONG => error.NameTooLong,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .NODEV, .NXIO => error.NoDevice,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .BUSY => error.DeviceBusy,
        .AGAIN => error.WouldBlock,
        .TXTBSY => error.FileBusy,
        else => posix.unexpectedErrno(err),
    };
}

fn openWindows(io: Io, path: []const u8, access: Access, create: bool) !Io.File {
    if (std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "..")) return error.IsDir;
    const dir = Io.Dir.cwd();
    const wide = try Io.Threaded.sliceToPrefixedFileW(dir.handle, path, .{});
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    var handle: windows.HANDLE = undefined;
    var attempt: u5 = 0;
    while (true) switch (windows.ntdll.NtCreateFile(
        &handle,
        .{
            .STANDARD = .{ .SYNCHRONIZE = true },
            .SPECIFIC = .{
                .FILE = .{
                    .APPEND_DATA = true,
                    .READ_ATTRIBUTES = true,
                    // FilePositionInformation needs READ_DATA or WRITE_DATA.
                    // The one-shot async operation does not query the position.
                    .READ_DATA = access == .update,
                    .WRITE_DATA = access == .write,
                },
            },
        },
        &.{
            .RootDirectory = if (Io.Dir.path.isAbsoluteWindowsWtf16(wide.span())) null else dir.handle,
            .ObjectName = @constCast(&wide.string()),
        },
        &iosb,
        null,
        .{ .NORMAL = true },
        .VALID_FLAGS,
        if (create) .OPEN_IF else .OPEN,
        .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT },
        null,
        0,
    )) {
        .SUCCESS => return .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .OBJECT_NAME_NOT_FOUND, .OBJECT_PATH_NOT_FOUND => return error.FileNotFound,
        .OBJECT_NAME_INVALID, .OBJECT_PATH_SYNTAX_BAD => return error.BadPathName,
        .FILE_IS_A_DIRECTORY => return error.IsDir,
        .NOT_A_DIRECTORY => return error.NotDir,
        .ACCESS_DENIED, .USER_MAPPED_FILE => return error.AccessDenied,
        .SHARING_VIOLATION, .DELETE_PENDING => {
            // As in Zig's Windows open, retry transient kernel failures with
            // bounded backoff (about four seconds total).
            if (attempt == 13) return error.FileBusy;
            try io.sleep(.fromMilliseconds((@as(u32, 1) << attempt) >> 1), .awake);
            attempt += 1;
        },
        .CANCELLED => return error.Canceled,
        .DISK_FULL => return error.NoSpaceLeft,
        else => |status| return windows.unexpectedStatus(status),
    };
}

/// Each OS write selects the end offset and writes atomically. A partial
/// write may take multiple syscalls, with other appends in between.
pub fn writeAll(io: Io, file: Io.File, bytes: []const u8) !void {
    if (builtin.os.tag != .windows) return file.writeStreamingAll(io, bytes);

    // FILE_WRITE_TO_END_OF_FILE is needed when the handle has WRITE_DATA:
    // FILE_APPEND_DATA alone no longer forces EOF with that right present.
    const end: windows.LARGE_INTEGER = -1;
    var done: usize = 0;
    while (done < bytes.len) {
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        switch (windows.ntdll.NtWriteFile(
            file.handle,
            null,
            null,
            null,
            &iosb,
            bytes.ptr + done,
            @intCast(@min(bytes.len - done, std.math.maxInt(u32))),
            &end,
            null,
        )) {
            .SUCCESS => {
                if (iosb.Information == 0) return error.Unexpected;
                done += iosb.Information;
            },
            .CANCELLED => return error.Canceled,
            .ACCESS_DENIED => return error.AccessDenied,
            .DISK_FULL => return error.NoSpaceLeft,
            .INVALID_HANDLE => return error.NotOpenForWriting,
            else => |status| return windows.unexpectedStatus(status),
        }
    }
}

/// The offset left by a streaming append on this handle, not the current
/// file length, which another writer could already have changed.
pub fn position(file: Io.File) !u64 {
    if (builtin.os.tag == .windows) {
        var iosb: windows.IO_STATUS_BLOCK = undefined;
        var info: windows.FILE.POSITION_INFORMATION = undefined;
        switch (windows.ntdll.NtQueryInformationFile(file.handle, &iosb, &info, @sizeOf(@TypeOf(info)), .Position)) {
            .SUCCESS => return @intCast(info.CurrentByteOffset),
            .ACCESS_DENIED => return error.AccessDenied,
            else => |status| return windows.unexpectedStatus(status),
        }
    }

    if (builtin.os.tag == .linux and !builtin.link_libc and @sizeOf(posix.system.syscall_arg_t) == 4) {
        var offset: i64 = undefined;
        while (true) switch (posix.errno(posix.system.llseek(file.handle, 0, &offset, posix.SEEK.CUR))) {
            .SUCCESS => return @intCast(offset),
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        };
    }

    const lseek = if (posix.lfs64_abi) posix.system.lseek64 else posix.system.lseek;
    while (true) {
        const offset = lseek(file.handle, 0, posix.SEEK.CUR);
        switch (posix.errno(offset)) {
            .SUCCESS => return @intCast(offset),
            .INTR => continue,
            else => |err| return posix.unexpectedErrno(err),
        }
    }
}

test "append: POSIX read-only filesystem maps to a permissions failure" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try std.testing.expectEqual(error.ReadOnlyFileSystem, openError(.ROFS));
}
