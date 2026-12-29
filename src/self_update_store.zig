//! On-disk boundaries for the CLI updater (doc 97). No process or network I/O.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Path = std.fs.path;
const Allocator = std.mem.Allocator;

pub const executable = if (builtin.os.tag == .windows) "mahina.exe" else "mahina";
pub const backup = if (builtin.os.tag == .windows) "mahina.previous.exe" else "mahina.previous";
pub const private_file: File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
pub const private_dir: Dir.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
pub const executable_mode: File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o755);

pub const Identity = struct {
    inode: File.INode,
    size: u64,
    mtime_ns: i96,

    pub fn from(s: File.Stat) Identity {
        return .{ .inode = s.inode, .size = s.size, .mtime_ns = s.mtime.toNanoseconds() };
    }

    pub fn eql(a: Identity, b: Identity) bool {
        return a.inode == b.inode and a.size == b.size and a.mtime_ns == b.mtime_ns;
    }
};

pub const Consent = enum { unasked, disabled, enabled, prompted };
pub const State = struct {
    schema: u8 = 1,
    installer: ?Identity = null,
    // Written before the rename so power/process loss just after replacement
    // cannot lose the receipt. Both identities name actual files we inspected.
    pending_installer: ?Identity = null,
    consent: Consent = .unasked,
    scheduled_day: ?i64 = null,
    last: ?Last = null,

    pub const Last = struct {
        epoch_seconds: i64,
        result: enum { current, updated, rolled_back, failed },
        detail: []const u8 = "",
    };

    pub fn matchesInstaller(s: State, id: Identity) bool {
        if (s.installer) |saved| if (saved.eql(id)) return true;
        if (s.pending_installer) |saved| if (saved.eql(id)) return true;
        return false;
    }
};

pub const Install = struct {
    gpa: Allocator,
    io: Io,
    path: [:0]const u8,
    folder: []const u8,
    dir: Dir,
    running: Identity,

    pub fn open(gpa: Allocator, io: Io) !Install {
        return openAt(gpa, io, executable);
    }

    pub fn openAt(gpa: Allocator, io: Io, expected: []const u8) !Install {
        const path = try std.process.executablePathAlloc(io, gpa);
        errdefer gpa.free(path);
        if (!std.ascii.eqlIgnoreCase(Path.basename(path), expected)) return error.NotInstalledAtCanonicalName;
        const folder = Path.dirname(path) orelse return error.InvalidExecutablePath;
        try checkDirWritable(gpa, io, folder);
        const dir = try Dir.openDirAbsolute(io, folder, .{});
        errdefer dir.close(io);
        const self_exe = try std.process.openExecutable(io, .{});
        defer self_exe.close(io);
        const running = Identity.from(try self_exe.stat(io));
        const self: Install = .{ .gpa = gpa, .io = io, .path = path, .folder = folder, .dir = dir, .running = running };
        try self.checkName(expected);
        return self;
    }

    pub fn close(self: Install) void {
        self.dir.close(self.io);
        self.gpa.free(self.path);
    }

    pub fn checkCurrent(self: Install) !void {
        return self.checkName(executable);
    }

    pub fn checkName(self: Install, name: []const u8) !void {
        const stat = try self.dir.statFile(self.io, name, .{ .follow_symlinks = false });
        if (stat.kind != .file or !self.running.eql(.from(stat))) return error.InstalledExecutableChanged;
    }

    pub fn lock(self: Install) !File {
        const file = try self.lockRaw();
        errdefer file.close(self.io);
        try self.checkCurrent();
        return file;
    }

    pub fn lockRaw(self: Install) !File {
        return lockDir(self.dir, self.io, ".mahina-update.lock");
    }

    pub fn readState(self: Install, arena: Allocator) !State {
        const state = (try readJson(State, arena, self.io, self.dir, ".mahina-update.json")) orelse State{};
        if (state.schema != 1) return error.UnknownUpdateState;
        return state;
    }

    pub fn writeState(self: Install, state: State) !void {
        try writeJson(self.io, self.dir, ".mahina-update.json", state);
    }
};

pub fn checkDirWritable(gpa: Allocator, io: Io, folder: []const u8) !void {
    if (builtin.os.tag != .windows) return Dir.accessAbsolute(io, folder, .{ .write = true, .execute = true });
    // 0.17's Dir.access on Windows ignores write/execute options. Request
    // FILE_ADD_FILE on the directory itself without creating any probe file.
    const w = std.os.windows;
    const Win = struct {
        extern "kernel32" fn CreateFileW(
            path: [*:0]const u16,
            access: u32,
            share: u32,
            security: ?*anyopaque,
            disposition: u32,
            flags: u32,
            template: ?w.HANDLE,
        ) callconv(.winapi) w.HANDLE;
        const file_add_file = 2;
        const share_all = 7;
        const open_existing = 3;
        const backup_semantics = 0x02000000;
    };
    const path = try std.unicode.wtf8ToWtf16LeAllocZ(gpa, folder);
    defer gpa.free(path);
    const handle = Win.CreateFileW(path, Win.file_add_file, Win.share_all, null, Win.open_existing, Win.backup_semantics, null);
    if (@intFromPtr(handle) == std.math.maxInt(usize)) return error.AccessDenied;
    w.CloseHandle(handle);
}

pub fn lockDir(dir: Dir, io: Io, name: []const u8) !File {
    // Open existing without following symlinks; race a new creation with O_EXCL.
    const flags: Dir.OpenFileOptions = .{
        .mode = .read_write,
        .follow_symlinks = false,
        .allow_directory = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    };
    return dir.openFile(io, name, flags) catch |err| switch (err) {
        error.FileNotFound => dir.createFile(io, name, .{
            .truncate = false,
            .exclusive = true,
            .read = true,
            .permissions = private_file,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |create_err| switch (create_err) {
            error.PathAlreadyExists => dir.openFile(io, name, flags),
            else => |e| return e,
        },
        else => |e| return e,
    };
}

pub fn readJson(comptime T: type, arena: Allocator, io: Io, dir: Dir, name: []const u8) !?T {
    const file = dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > 4096) return error.InvalidUpdateState;
    const bytes = try arena.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InvalidUpdateState;
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidUpdateState,
    };
}

pub fn writeJson(io: Io, dir: Dir, name: []const u8, data: anytype) !void {
    var buf: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);
    try std.json.Stringify.value(data, .{}, &writer);
    var atomic = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = private_file });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, writer.buffered());
    try atomic.file.sync(io);
    try atomic.replace(io);
    try syncDir(io, dir);
}

pub fn syncDir(io: Io, dir: Dir) !void {
    if (builtin.os.tag == .windows) return;
    const fd_dir = try dir.openDir(io, ".", .{ .iterate = true });
    defer fd_dir.close(io);
    const rc = if (builtin.os.tag == .linux)
        std.os.linux.errno(std.os.linux.fsync(fd_dir.handle))
    else
        std.posix.errno(std.c.fsync(fd_dir.handle));
    if (rc != .SUCCESS) return error.DirectorySyncFailed;
}

pub fn seconds(io: Io) i64 {
    return Io.Clock.real.now(io).toSeconds();
}

test "self-update receipt matches only current or pending executable" {
    const id: Identity = .{ .inode = 42, .size = 123, .mtime_ns = 1 };
    const next: Identity = .{ .inode = 43, .size = 124, .mtime_ns = 2 };
    const state: State = .{ .installer = id, .pending_installer = next, .consent = .enabled };
    try std.testing.expect(state.matchesInstaller(id));
    try std.testing.expect(state.matchesInstaller(next));
    try std.testing.expect(!state.matchesInstaller(.{ .inode = 42, .size = 123, .mtime_ns = 2 }));
}

test "self-update serializes consent and locks concurrent mutations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(null, try readJson(State, a, io, tmp.dir, "state.json"));
    const guard = try lockDir(tmp.dir, io, "lock");
    defer guard.close(io);
    try std.testing.expectError(error.WouldBlock, lockDir(tmp.dir, io, "lock"));
    try writeJson(io, tmp.dir, "state.json", State{ .consent = .disabled });
    const state = (try readJson(State, a, io, tmp.dir, "state.json")).?;
    try std.testing.expectEqual(.disabled, state.consent);
}

test "self-update state tolerates future fields and rejects corrupt data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "state.json", .data = "{\"new_field\":true,\"consent\":\"enabled\"}" });
    try std.testing.expectEqual(.enabled, (try readJson(State, a, io, tmp.dir, "state.json")).?.consent);
    try tmp.dir.writeFile(io, .{ .sub_path = "state.json", .data = "{\"consent\":" });
    try std.testing.expectError(error.InvalidUpdateState, readJson(State, a, io, tmp.dir, "state.json"));
}
