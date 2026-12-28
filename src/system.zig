//! The host system seam (doc 65 §5): the one interface through which a VM
//! reaches files, the standard streams, the environment and the wall clock.
//! The VM core holds no platform access of its own — it compiles to
//! `wasm32-freestanding` — so the host that builds a VM supplies a
//! `HostSystem` (the CLI and libmahina: `host_system.zig`, the real OS; the
//! wasm playground: an in-memory file set; tests: fakes) and says which
//! interface groups to install (`Groups`). A group that is off installs none
//! of its functions (Q5): `io.open` is `nil`, as in a Lua state that never
//! opened the library.
//!
//! Every call here is made only in `off`/`record` mode; `replay` feeds the
//! logged results back and never reaches the host (doc 65 §2). Results that
//! borrow host memory (`readFile`, `fill`, `getenv`, `tmpname`) are valid only
//! until the next call on the same system; the VM copies them at once.
//!
//! Dependency-free on purpose (no `std.Io`): `function.zig` names `Group` in the
//! native registry, and the VM core imports this file on every target.

const std = @import("std");
const datetime = @import("datetime.zig");

/// One interface group (doc 65 §5.2). A native tagged with a group is
/// installed only when the host enables that group.
pub const Group = enum(u3) {
    /// `io.open`/`io.lines`/`io.input`/`io.output`/`io.close`/`io.tmpfile`,
    /// `os.remove`/`os.rename`/`os.tmpname`.
    files,
    /// `io.stdin` and `io.read` (the default input). stdout/stderr are always
    /// present: they write to the VM's output seam (`Vm.out`/`Vm.err`).
    stdio,
    /// `os.getenv`, `os.exit`.
    env,
    /// `os.time`, `os.date` (they read the wall clock and the local zone).
    time,
    /// `os.clock`, `os.nsclock` (the monotonic clock, `Vm.clock`).
    clock,
    /// A host entropy seed for `math.random` (`Vm.random_seed_source`). Off,
    /// `math.random` starts from a fixed seed, so a VM is deterministic.
    random,
    /// `proc.run` (doc 75): running other programs. Not implied by `files` or
    /// `env`, and off for an embedder unless it asks.
    proc,
};

/// The set of enabled groups. The bit order is the C API's `MH_SYSTEM_*`
/// mask (`include/mahina.h`), so the mask converts with one `@bitCast`.
pub const Groups = packed struct(u8) {
    files: bool = false,
    stdio: bool = false,
    env: bool = false,
    time: bool = false,
    clock: bool = false,
    random: bool = false,
    proc: bool = false,
    _pad: u1 = 0,

    pub const none: Groups = .{};
    pub const all: Groups = .{ .files = true, .stdio = true, .env = true, .time = true, .clock = true, .random = true, .proc = true };

    pub fn has(self: Groups, g: Group) bool {
        return switch (g) {
            .files => self.files,
            .stdio => self.stdio,
            .env => self.env,
            .time => self.time,
            .clock => self.clock,
            .random => self.random,
            .proc => self.proc,
        };
    }

    /// Whether the two sets share a group.
    pub fn overlaps(self: Groups, other: Groups) bool {
        return @as(u8, @bitCast(self)) & @as(u8, @bitCast(other)) != 0;
    }

    pub fn unite(self: Groups, other: Groups) Groups {
        return @bitCast(@as(u8, @bitCast(self)) | @as(u8, @bitCast(other)));
    }

    /// From the C mask; bits above `MH_SYSTEM_ALL` are ignored.
    pub fn fromMask(mask: u32) Groups {
        var g: Groups = @bitCast(@as(u8, @truncate(mask)));
        g._pad = 0;
        return g;
    }

    /// The CLI's `--system` value: `all`, `none`, or a comma-separated list
    /// of group names (`clock,random`). Null on an unknown name or an empty
    /// list entry.
    pub fn parse(list: []const u8) ?Groups {
        if (std.mem.eql(u8, list, "all")) return .all;
        if (std.mem.eql(u8, list, "none")) return .none;
        var g: Groups = .none;
        var names = std.mem.splitScalar(u8, list, ',');
        while (names.next()) |name| {
            const group = std.meta.stringToEnum(Group, name) orelse return null;
            switch (group) {
                .files => g.files = true,
                .stdio => g.stdio = true,
                .env => g.env = true,
                .time => g.time = true,
                .clock => g.clock = true,
                .random => g.random = true,
                .proc => g.proc = true,
            }
        }
        return g;
    }
};

test "[REQ-57.1] Groups.parse" {
    try std.testing.expectEqual(Groups.all, Groups.parse("all").?);
    try std.testing.expectEqual(Groups.none, Groups.parse("none").?);
    const g = Groups.parse("clock,random").?;
    try std.testing.expect(g.clock and g.random and !g.files and !g.env and !g.proc);
    try std.testing.expect(Groups.parse("proc").?.proc);
    try std.testing.expect(Groups.parse("clock,") == null);
    try std.testing.expect(Groups.parse("disk") == null);
    try std.testing.expect(Groups.parse("") == null);
}

/// What a failed `io`/`os` call does (doc 65 §4.4). The ordinal is the
/// `io_error_mode` effect's logged value, so it is part of the wire format.
pub const IoErrors = enum(u8) {
    /// Raise a catchable error (the default).
    raise = 0,
    /// Return Lua's `nil, msg, code` (`--lua-io-errors`).
    lua = 1,
};

/// Why a host operation failed (doc 65 §4.2). The message a script sees is
/// mahina's own text for the class plus the path or handle, never the OS's
/// `strerror`, so a recording replays with the same text on any machine. The
/// ordinal is the `code` a Lua-compatibility-mode return carries (§4.4) and
/// the byte the effect log stores, so it is part of the wire format: append
/// only.
pub const ErrorClass = enum(u8) {
    not_found = 1,
    permission_denied = 2,
    exists = 3,
    is_a_directory = 4,
    /// A text-mode read that is not valid UTF-8 (raised by the VM, not the host).
    not_utf8 = 5,
    other = 6,
    /// A read from a handle opened only for writing. Decided by the VM from
    /// the handle's mode, so never logged; the ordinal is still the `code`.
    not_readable = 7,
    /// A write to a handle opened only for reading (VM-decided, like
    /// `not_readable`).
    not_writable = 8,
    /// A seek on a stream that has no position: a pipe or terminal (from the
    /// host), or the VM's stdout/stderr seam (VM-decided).
    not_seekable = 9,
    /// Removing a directory that still has entries.
    not_empty = 10,
    /// Treating a non-directory as a directory (`fs.list("file")`, `fs.mkdir("file/sub")`).
    not_a_directory = 11,
    /// Too many levels of symbolic links.
    symlink_loop = 12,
    /// Built-in depth or entry limit reached (`fs.walk`, `fs.list`, `fs.glob`).
    limit_exceeded = 13,
    /// Opening a file, pipe, or process descriptor hit the OS descriptor limit.
    too_many_open_files = 14,
    /// `stdout` and `stderr` redirected to the same underlying file (doc 95 §3.2).
    same_output_file = 15,

    pub fn text(self: ErrorClass) []const u8 {
        return switch (self) {
            .not_found => "not found",
            .permission_denied => "permission denied",
            .exists => "already exists",
            .is_a_directory => "is a directory",
            .not_utf8 => "not valid UTF-8",
            .other => "input/output error",
            .not_readable => "not open for reading",
            .not_writable => "not open for writing",
            .not_seekable => "not seekable",
            .not_empty => "directory not empty",
            .not_a_directory => "not a directory",
            .symlink_loop => "too many levels of symbolic links",
            .limit_exceeded => "limit exceeded",
            .too_many_open_files => "too many open files",
            .same_output_file => "stdout and stderr cannot redirect to the same file; use stderr = \"merge\" instead",
        };
    }
};

/// A file id the VM assigned (a deterministic counter, doc 65 §4.1). Ids 0, 1
/// and 2 are stdin, stdout and stderr.
pub const FileId = u32;
pub const stdin_id: FileId = 0;
pub const stdout_id: FileId = 1;
pub const stderr_id: FileId = 2;

/// An `io.open` mode, parsed by the VM (`r`, `w`, `a`, each optionally with
/// `+`, then optionally `b`).
pub const OpenMode = struct {
    kind: enum(u2) { read, write, append },
    update: bool = false,
    binary: bool = false,

    pub fn readable(self: OpenMode) bool {
        return self.kind == .read or self.update;
    }
    pub fn writable(self: OpenMode) bool {
        return self.kind != .read or self.update;
    }
};

pub const Whence = enum(u2) { set, cur, end };
pub const BufferMode = enum(u2) { no, full, line };

/// A file as it was when a keyframe captured it (doc 65 Q7): reopening after a
/// restore checks the file still matches before seeking to `position`.
pub const Fingerprint = struct {
    size: u64,
    mtime_ns: i64,
    position: u64,
};

/// A host result: a value, or the class of the failure.
pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, fail: ErrorClass };
}

/// The host side of the seam. Every function is optional: a host fills in the
/// groups it enables (the real OS fills all of them; the wasm playground only
/// `readFile`). The VM checks for a missing function where it would call it
/// and reports `other`, so a partial host can never crash the VM.
pub const HostSystem = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        // ---- whole-file read: `loadfile`/`dofile`/`require` (any group) ----
        /// The whole file, or null if it can't be read (any reason).
        readFile: ?*const fn (ctx: *anyopaque, path: []const u8) ?[]const u8 = null,
        /// Whether a readable non-directory file exists at `path`, without reading
        /// its contents. When null, the VM falls back to `readFile(...) != null`.
        fileExists: ?*const fn (ctx: *anyopaque, path: []const u8) bool = null,

        // ---- files and stdin (doc 65 §5.1) ----
        /// Open `path` as file `id`.
        open: ?*const fn (ctx: *anyopaque, id: FileId, path: []const u8, mode: OpenMode) ?ErrorClass = null,
        /// Open an anonymous read-write temporary file as file `id`, removed
        /// when it is closed (or at exit).
        tmpfile: ?*const fn (ctx: *anyopaque, id: FileId) ?ErrorClass = null,
        /// The bytes buffered at the read position, refilling when empty. An
        /// empty slice is end of file. Reading does not advance until `consume`.
        fill: ?*const fn (ctx: *anyopaque, id: FileId) Result([]const u8) = null,
        /// Advance the read position by `n` bytes of the last `fill`.
        consume: ?*const fn (ctx: *anyopaque, id: FileId, n: usize) void = null,
        write: ?*const fn (ctx: *anyopaque, id: FileId, bytes: []const u8) ?ErrorClass = null,
        /// Move the position; returns the new absolute byte offset.
        seek: ?*const fn (ctx: *anyopaque, id: FileId, whence: Whence, offset: i64) Result(u64) = null,
        flush: ?*const fn (ctx: *anyopaque, id: FileId) ?ErrorClass = null,
        setvbuf: ?*const fn (ctx: *anyopaque, id: FileId, mode: BufferMode, size: usize) ?ErrorClass = null,
        close: ?*const fn (ctx: *anyopaque, id: FileId) ?ErrorClass = null,
        /// The file's identity and position, for a keyframe (null: not a
        /// regular file, or unknown).
        fingerprint: ?*const fn (ctx: *anyopaque, id: FileId) ?Fingerprint = null,
        /// Reopen `path` as `id` after a restore, if it still matches `fp`.
        reopen: ?*const fn (ctx: *anyopaque, id: FileId, path: []const u8, mode: OpenMode, fp: Fingerprint) ?ErrorClass = null,
        remove: ?*const fn (ctx: *anyopaque, path: []const u8) ?ErrorClass = null,
        rename: ?*const fn (ctx: *anyopaque, from: []const u8, to: []const u8) ?ErrorClass = null,
        /// A fresh temporary file name.
        tmpname: ?*const fn (ctx: *anyopaque) Result([]const u8) = null,

        // ---- filesystem metadata, traversal & mutations (doc 93) ----
        /// Metadata for `path` (following symlinks when `follow_symlinks`).
        stat: ?*const fn (ctx: *anyopaque, path: []const u8, follow_symlinks: bool) Result(FsStat) = null,
        /// Whether `path` exists (following symlinks; any entry kind).
        probeExists: ?*const fn (ctx: *anyopaque, path: []const u8) bool = null,
        /// Whether `path` exists and is a directory (following symlinks).
        probeIsDir: ?*const fn (ctx: *anyopaque, path: []const u8) bool = null,
        /// Immediate entry names of `req.dir`, returned as a canonical `fs_list`
        /// format-0 (or failure) byte record valid until the next host call.
        listDir: ?*const fn (ctx: *anyopaque, req: FsListRequest) FsListOutcome = null,
        /// Recursive traversal of `req.dir`, returned as a canonical `fs_list`
        /// format-0/1 (or failure) byte record valid until the next host call.
        walkDir: ?*const fn (ctx: *anyopaque, req: FsWalkRequest) FsListOutcome = null,
        /// Create directory `path` (`parents`: create missing ancestors and
        /// succeed if already a directory; `mode`: 12-bit POSIX permission bits).
        mkdir: ?*const fn (ctx: *anyopaque, path: []const u8, parents: bool, mode: u16) ?ErrorClass = null,
        /// Create a uniquely named empty directory with mode 0700 (POSIX) and
        /// return its path (valid until the next host call).
        mkdtemp: ?*const fn (ctx: *anyopaque, prefix: []const u8, dir: ?[]const u8) Result([]const u8) = null,
        /// Change permissions on `path` (12-bit POSIX bits; owner-write bit maps
        /// to `FILE_ATTRIBUTE_READONLY` on Windows).
        chmod: ?*const fn (ctx: *anyopaque, path: []const u8, mode: u16) ?ErrorClass = null,
        /// Recursively delete `path` without following symlinks, refusing CWD,
        /// any ancestor of CWD, or any filesystem root.
        removeAll: ?*const fn (ctx: *anyopaque, path: []const u8, stop: ?StopPoll) FsRemoveAllOutcome = null,

        // ---- environment ----
        /// An environment variable, or null if unset (`""` if set but empty).
        getenv: ?*const fn (ctx: *anyopaque, name: []const u8) ?[]const u8 = null,
        /// Every environment variable, one `visit` call each, in any order.
        /// The slices are valid only during the call to `visit`. A host without
        /// this function has an empty environment as far as `os.environ` goes.
        environ: ?*const fn (ctx: *anyopaque, visit: EnvVisitFn, visit_ctx: *anyopaque) void = null,
        /// Logical CPUs available to the process (always `>= 1`).
        cpuCount: ?*const fn (ctx: *anyopaque) u32 = null,

        // ---- the working directory and the environment (doc 75 §6) ----
        /// Set a variable of the environment `getenv`, `environ` and an
        /// omitted `env` read (`null`: remove it). Null on success.
        setenv: ?*const fn (ctx: *anyopaque, name: []const u8, value: ?[]const u8) ?ErrorClass = null,
        /// Change the working directory every relative path resolves against,
        /// the children's included. Null on success.
        chdir: ?*const fn (ctx: *anyopaque, path: []const u8) ?ErrorClass = null,
        /// The working directory, absolute; valid until the next host call.
        getcwd: ?*const fn (ctx: *anyopaque) Result([]const u8) = null,

        // ---- processes ----
        /// Run a program to completion (doc 75). Blocks. The result's slices
        /// are valid until the next host call.
        proc: ?*const fn (ctx: *anyopaque, req: ProcRequest) ProcResult = null,

        // ---- time ----
        /// Wall-clock seconds since the Unix epoch.
        wallSeconds: ?*const fn (ctx: *anyopaque) i64 = null,
        /// The local zone at `utc` (seconds since the epoch): it varies with
        /// daylight saving. A host without this function is in UTC.
        localZone: ?*const fn (ctx: *anyopaque, utc: i64) LocalZone = null,
    };
};

/// One variable of a child's environment (doc 75 §3.1).
pub const ProcEnvPair = struct { name: []const u8, value: []const u8 };

/// What a child's stdin is fed from.
pub const ProcStdin = union(enum) {
    /// Empty, and closed.
    empty,
    bytes: []const u8,
    /// A file, opened by the host relative to its own working directory.
    file: []const u8,
    /// The parent's stdin (never recordable).
    inherit,
};

/// Output file redirection target (`stdout`/`stderr = { file = path, append = false }`, doc 95 §3.2).
pub const ProcFileOut = struct {
    path: []const u8,
    append: bool = false,
};

/// Where a child's stdout or stderr goes.
pub const ProcOut = union(enum) {
    /// Captured, keeping the latest `max_bytes`.
    capture,
    discard,
    /// The parent's stream (never recordable).
    inherit,
    /// stderr only: into stdout's stream (`2>&1`).
    merge,
    /// Direct kernel file redirection (opened relative to the parent's cwd).
    file: ProcFileOut,
    /// Streaming read via `job:read_stdout` / `job:read_stderr` (background jobs only).
    stream,
};

/// The most stages one `proc.pipe` has.
pub const proc_max_stages: usize = 64;

/// One `proc.run` or `proc.pipe` (doc 75 §3.1, §3.6), resolved: the VM has
/// already checked the options. The slices are valid for the call.
pub const ProcRequest = struct {
    /// The programs, in pipeline order: each stage's stdout feeds the next
    /// one's stdin. `proc.run` is one stage. Never empty.
    stages: []const []const []const u8,
    cwd: ?[]const u8 = null,
    /// The children's whole environment; null: the host's own.
    env: ?[]const ProcEnvPair = null,
    /// The first stage's stdin.
    stdin: ProcStdin = .empty,
    /// The last stage's stdout.
    stdout: ProcOut = .capture,
    /// Every stage's stderr; `merge` sends each stage's into where its own
    /// stdout goes (the next stage's stdin, or the captured stdout).
    stderr: ProcOut = .capture,
    /// Per captured stream.
    max_bytes: usize,
    /// Kill the children's process group after this long; null: never.
    timeout_ns: ?u64 = null,
};

/// How a stage ended. A signal is its name (`"SIGKILL"`), never its number,
/// which differs by platform. A stage the `timeout` killed reads as signalled.
pub const ProcStatus = union(enum) {
    /// The exit status, full width.
    exited: u32,
    signaled: []const u8,
};

pub const ProcStage = struct {
    status: ProcStatus,
    /// The captured bytes (empty when not captured), valid until the next
    /// host call.
    stderr: []const u8,
};

pub const ProcDone = struct {
    /// One per stage, in order.
    stages: []const ProcStage,
    /// The last stage's stdout (empty when not captured).
    stdout: []const u8,
    /// The `timeout` expired and the children were killed.
    timed_out: bool,
    /// A captured stream lost earlier bytes to `max_bytes`.
    truncated: bool,
    /// Which streams were captured: the others are absent from the result.
    stdout_captured: bool = true,
    stderr_captured: bool = true,
};

/// Why a stage could not be started.
pub const ProcFail = struct {
    /// Which stage (0-based).
    stage: u32 = 0,
    class: ErrorClass,
};

/// A background program that started, or why it could not be.
pub const ProcSpawned = union(enum) {
    job: struct {
        pid: i32,
        /// Stage PIDs (length == request.stages.len, borrowed until the next host call).
        pids: []const i32 = &.{},
    },
    fail: ProcFail,
};

pub const ProcKill = enum {
    sent,
    /// Every program had already ended: nothing was signalled, since a
    /// finished program's pid may belong to someone else by now.
    finished,
    gone,
    bad_signal,
};

/// The programs ran, or one could not be started (the others were ended).
pub const ProcResult = union(enum) {
    done: ProcDone,
    fail: ProcFail,
};

/// Wire-record tags and flags for `proc_run` and background-job `aio_result`
/// completions (doc 75 §4, doc 95 §7), shared between `stdlib/proc.zig` and
/// `aio_host.zig`.
pub const proc_tag_done: u8 = 0;
pub const proc_tag_start_failed: u8 = 1;
pub const proc_tag_no_async_host: u8 = 2;

/// Portable POSIX.1-2008 signal names accepted by `job:kill([signal])` on both
/// live hosts and deterministic replay (with or without a `"SIG"` prefix).
pub fn isValidSignalName(name: []const u8) bool {
    const bare = if (std.mem.startsWith(u8, name, "SIG")) name[3..] else name;
    const valid = [_][]const u8{
        "HUP",  "INT",  "QUIT", "ILL",  "TRAP", "ABRT", "BUS",  "FPE",
        "KILL", "USR1", "SEGV", "USR2", "PIPE", "ALRM", "TERM", "CHLD",
        "CONT", "STOP", "TSTP", "TTIN", "TTOU", "URG",  "XCPU", "XFSZ",
        "VTALRM", "PROF", "WINCH", "IO", "SYS",
    };
    for (valid) |v| {
        if (std.mem.eql(u8, bare, v)) return true;
    }
    return false;
}
pub const proc_flag_truncated: u8 = 1;
pub const proc_flag_stdout: u8 = 2;
pub const proc_flag_stderr: u8 = 4;
pub const proc_flag_timed_out: u8 = 8;

fn appendProcU32(gpa: std.mem.Allocator, list: *std.ArrayList(u8), v: u32) std.mem.Allocator.Error!void {
    try list.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
}

pub fn encodeProcFailure(gpa: std.mem.Allocator, fail: ProcFail, list: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    try list.append(gpa, proc_tag_start_failed);
    try list.append(gpa, @intCast(fail.stage));
    try list.append(gpa, @intFromEnum(fail.class));
}

pub fn encodeProcDone(gpa: std.mem.Allocator, done: ProcDone, list: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    var flags: u8 = 0;
    if (done.truncated) flags |= proc_flag_truncated;
    if (done.stdout_captured) flags |= proc_flag_stdout;
    if (done.stderr_captured) flags |= proc_flag_stderr;
    if (done.timed_out) flags |= proc_flag_timed_out;
    try list.append(gpa, proc_tag_done);
    try list.append(gpa, @intCast(done.stages.len));
    try list.append(gpa, flags);
    try appendProcU32(gpa, list, @intCast(done.stdout.len));
    try list.appendSlice(gpa, done.stdout);
    for (done.stages) |st| {
        const signaled: u8, const code: u32, const sig: []const u8 = switch (st.status) {
            .exited => |c| .{ 0, c, "" },
            .signaled => |name| .{ 1, 0, name },
        };
        try list.append(gpa, signaled);
        try appendProcU32(gpa, list, code);
        try list.append(gpa, @intCast(sig.len));
        try list.appendSlice(gpa, sig);
        try appendProcU32(gpa, list, @intCast(st.stderr.len));
        try list.appendSlice(gpa, st.stderr);
    }
}

/// Called once per variable by `HostSystem.VTable.environ`.
pub const EnvVisitFn = *const fn (visit_ctx: *anyopaque, name: []const u8, value: []const u8) void;

/// The host side of `aio` (doc 73 §7.6, doc 95 §4): operations that run while
/// the program goes on, each awaited as a `pending` task. The VM numbers them
/// (`OpId`, a deterministic counter) and hands each to `start` / `procSpawn`;
/// `next` (blocking) and `tryNext` (O(1) non-blocking) return finished ones
/// in whatever order they finished. Called only in `off`/`record`: a replay
/// takes the completions from the log and never starts anything. Only the CLI
/// has one (`aio_host.zig`); an embedder makes its own operations with
/// `mh_pending_new`.
pub const AsyncHost = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const OpId = u64;

    /// What to do. The host copies what it keeps: the slices are the VM's
    /// and valid only during `start`.
    pub const Request = union(enum) {
        /// Finish after this many nanoseconds.
        sleep: u64,
        /// The whole file at the path.
        read: []const u8,
        /// Write `data` to `path`, replacing the file or (`append`) at its end.
        write: struct { path: []const u8, data: []const u8, append: bool },
        /// Read up to `max_len` bytes from a background job's `"stream"` pipe (doc 95 §3.3).
        proc_read: struct { job_op_id: OpId, is_stderr: bool, max_len: usize },
    };

    /// How an operation ended: a sleep or a write finished, a read/job's
    /// contents (borrowed until the next `next`/`tryNext`), a failure, or CLI
    /// Ctrl-C interruption (doc 95 §8 Q3a).
    pub const Outcome = union(enum) {
        done,
        bytes: []const u8,
        fail: ErrorClass,
        interrupted,
    };

    pub const Completion = struct { id: OpId, outcome: Outcome };

    pub const VTable = struct {
        /// Begin operation `id` and return at once. False when the host
        /// could not take it (out of memory).
        start: *const fn (ctx: *anyopaque, id: OpId, request: Request) bool,
        /// Block until an operation has finished and return it. The VM
        /// calls it only with operations in flight.
        next: *const fn (ctx: *anyopaque) Completion,
        /// Non-blocking pop of an already-finished operation (O(1), zero syscalls).
        tryNext: ?*const fn (ctx: *anyopaque) ?Completion = null,
        /// Cancel an in-flight timer (`aio.any` early win, doc 95 §2).
        cancel: ?*const fn (ctx: *anyopaque, id: OpId) void = null,
        /// Spawn a background process job under `id` (`proc.spawn`/`proc.spawn_pipe`).
        procSpawn: ?*const fn (ctx: *anyopaque, id: OpId, req: ProcRequest) ProcSpawned = null,
        /// Signal a background job's process group by its `OpId`.
        procKill: ?*const fn (ctx: *anyopaque, id: OpId, signal: []const u8) ProcKill = null,
        /// Close a `"stream"` pipe early (doc 95 §3.3).
        procCloseStream: ?*const fn (ctx: *anyopaque, id: OpId, is_stderr: bool) void = null,
        /// Clear any pending CLI `SIGINT` interruption flag (REPL line reset).
        clearInterrupt: ?*const fn (ctx: *anyopaque) void = null,
    };
};

/// The local zone at one instant (doc 65 §8): what `os.date` needs beyond
/// the instant itself. The abbreviation borrows host memory like the other
/// borrowed results (valid until the next call), and is at most
/// `max_abbr_len` bytes of UTF-8; a host truncates a longer one.
pub const LocalZone = datetime.Zone;

/// The `local_zone` effect's byte record: the offset (`i32`, little-endian),
/// daylight saving (one byte), then the abbreviation.
pub const local_zone_fixed_len = 5;
pub const max_abbr_len = 64;
pub const max_local_zone_len = local_zone_fixed_len + max_abbr_len;

/// Encode `zone` into `buf` as the `local_zone` record (the abbreviation cut
/// to `max_abbr_len`).
pub fn encodeLocalZone(zone: LocalZone, buf: *[max_local_zone_len]u8) []const u8 {
    std.mem.writeInt(i32, buf[0..4], zone.offset, .little);
    buf[4] = @intFromBool(zone.dst);
    const n = @min(zone.abbr.len, max_abbr_len);
    @memcpy(buf[local_zone_fixed_len..][0..n], zone.abbr[0..n]);
    return buf[0 .. local_zone_fixed_len + n];
}

/// Decode a `local_zone` record; the abbreviation borrows `rec`. The effect
/// decoder has checked it is at least `local_zone_fixed_len` bytes.
pub fn decodeLocalZone(rec: []const u8) LocalZone {
    return .{ .offset = std.mem.readInt(i32, rec[0..4], .little), .dst = rec[4] != 0, .abbr = rec[local_zone_fixed_len..] };
}

// ---------------------------------------------------------------------------
// Filesystem metadata, traversal & recursive removal (doc 93)
// ---------------------------------------------------------------------------

/// Entry kind reported by `fs.stat` and `fs.walk`. Ordinals are part of the
/// `fs_stat` and `fs_list` wire records (append-only).
pub const FsKind = enum(u8) {
    file = 0,
    directory = 1,
    symlink = 2,
    fifo = 3,
    socket = 4,
    char_device = 5,
    block_device = 6,
    other = 7,

    pub fn name(self: FsKind) []const u8 {
        return switch (self) {
            .file => "file",
            .directory => "directory",
            .symlink => "symlink",
            .fifo => "fifo",
            .socket => "socket",
            .char_device => "char_device",
            .block_device => "block_device",
            .other => "other",
        };
    }

    pub fn fromName(s: []const u8) ?FsKind {
        if (std.mem.eql(u8, s, "file")) return .file;
        if (std.mem.eql(u8, s, "directory")) return .directory;
        if (std.mem.eql(u8, s, "symlink")) return .symlink;
        if (std.mem.eql(u8, s, "fifo")) return .fifo;
        if (std.mem.eql(u8, s, "socket")) return .socket;
        if (std.mem.eql(u8, s, "char_device")) return .char_device;
        if (std.mem.eql(u8, s, "block_device")) return .block_device;
        if (std.mem.eql(u8, s, "other")) return .other;
        return null;
    }

    pub fn bit(self: FsKind) u8 {
        return @as(u8, 1) << @intCast(@intFromEnum(self));
    }
};

pub const fs_all_kinds_mask: u8 = 0xFF;

/// Metadata returned by `HostSystem.VTable.stat` (doc 93 §2.2).
pub const FsStat = struct {
    kind: FsKind,
    size: u64,
    mode: u16,
    mtime_ns: i64,
    readonly: bool,
};

/// Fixed binary length of an `fs_stat` effect byte record (doc 93 §5.1):
/// `u8 kind`, `u8 flags` (bit 0 = readonly), `u64 size`, `u64 mode`, `i64 mtime_ns`.
pub const fs_stat_record_len: usize = 26;

pub fn encodeFsStat(st: FsStat, buf: *[fs_stat_record_len]u8) []const u8 {
    buf[0] = @intFromEnum(st.kind);
    buf[1] = @intFromBool(st.readonly);
    std.mem.writeInt(u64, buf[2..10], st.size, .little);
    std.mem.writeInt(u64, buf[10..18], @as(u64, st.mode), .little);
    std.mem.writeInt(i64, buf[18..26], st.mtime_ns, .little);
    return buf[0..fs_stat_record_len];
}

pub fn decodeFsStat(rec: []const u8) ?FsStat {
    if (rec.len != fs_stat_record_len) return null;
    const kind = std.enums.fromInt(FsKind, rec[0]) orelse return null;
    if (rec[1] > 1) return null;
    const mode64 = std.mem.readInt(u64, rec[10..18], .little);
    if (mode64 > 0x0FFF) return null;
    return .{
        .kind = kind,
        .readonly = rec[1] != 0,
        .size = std.mem.readInt(u64, rec[2..10], .little),
        .mode = @intCast(mode64),
        .mtime_ns = std.mem.readInt(i64, rec[18..26], .little),
    };
}

/// Why a long host traversal (`list`/`walk`/`glob`/`remove_all`) was cut short
/// by the VM (doc 93 §6.4).
pub const StopReason = enum(u8) {
    none = 0,
    interrupted = 1,
    terminated = 2,
};

/// Lightweight poll callback passed into host traversal loops so Ctrl-C
/// (`Heap.interruptPending`) and debugger terminate (`DebugHooks.flag_terminate`)
/// unwind promptly without logging partial effects.
pub const StopPoll = struct {
    ctx: *anyopaque,
    poll: *const fn (ctx: *anyopaque) StopReason,

    pub fn check(self: ?StopPoll) StopReason {
        const p = self orelse return .none;
        return p.poll(p.ctx);
    }
};

/// Built-in default depth ceiling when `opts.max_depth` is omitted (doc 93 §6.4).
pub const fs_default_max_depth: u16 = 256;
/// Hard ceiling for caller-supplied `opts.max_depth`.
pub const fs_hard_max_depth: u16 = 4096;
/// Default maximum kept entries for `list`/`walk`/`glob` (`0` = unlimited).
pub const fs_default_max_entries: usize = 1_000_000;

/// Optional host-side filter callback (used by `fs.glob`) evaluated before an
/// entry is copied into the output scratch arena.
pub const FsWalkMatchFn = *const fn (ctx: *anyopaque, rel_path: []const u8, kind: FsKind) bool;

pub const FsListRequest = struct {
    dir: []const u8,
    max_entries: usize = fs_default_max_entries,
    skip_non_utf8: bool = false,
    stop: ?StopPoll = null,
};

pub const FsWalkRequest = struct {
    dir: []const u8,
    follow_symlinks: bool = false,
    skip_hidden: bool = false,
    skip_non_utf8: bool = false,
    kinds: u8 = fs_all_kinds_mask,
    /// When non-null, stops descending quietly at that depth (`1..4096`).
    /// When null, uses `fs_default_max_depth` and fails with `limit_exceeded`
    /// naming the directory if exceeded.
    max_depth: ?u16 = null,
    max_entries: usize = fs_default_max_entries,
    match_ctx: ?*anyopaque = null,
    match_fn: ?FsWalkMatchFn = null,
    /// Optional prefix prepended to emitted `rel_path` (used by `fs.glob` when
    /// walking a literal subdirectory prefix).
    result_prefix: []const u8 = "",
    /// Starting depth offset when `dir` is already a literal subdirectory prefix
    /// beneath the caller's root (`fs.glob`), so both built-in and caller depth
    /// ceilings are measured from the true root.
    initial_depth: u16 = 0,
    /// `true` = format 1 (walk entries `{path, kind, depth}` in DFS pre-order
    /// with sorted siblings); `false` = format 0 (paths only, globally sorted).
    include_meta: bool = true,
    stop: ?StopPoll = null,
};

pub const FsListOutcome = union(enum) {
    /// Canonical `fs_list` byte record (doc 93 §5.2), valid until next host call.
    encoded: []const u8,
    /// Cancelled mid-traversal by VM interrupt or debugger terminate.
    stopped: StopReason,
    /// Host out of memory.
    out_of_memory,
};

pub const FsRemoveAllOutcome = union(enum) {
    removed,
    missing,
    /// Target refused as CWD, ancestor of CWD, or filesystem root.
    unsafe_path,
    /// Mid-tree or root host failure; `path` is valid UTF-8 and valid until next host call.
    fail: struct { class: ErrorClass, path: []const u8 },
    stopped: StopReason,
    out_of_memory,
};

/// Encode an `fs_list` failure record into `out` (`[1, class, u32 path_len, path]`).
pub fn encodeFsListFail(gpa: std.mem.Allocator, out: *std.ArrayList(u8), class: ErrorClass, path: []const u8) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    try out.ensureUnusedCapacity(gpa, 6 + path.len);
    out.appendAssumeCapacity(1);
    out.appendAssumeCapacity(@intFromEnum(class));
    out.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(path.len))));
    out.appendSliceAssumeCapacity(path);
}

/// Pure, zero-allocation validator for an `fs_list` byte record (doc 93 §5.2).
/// Used on replay BEFORE advancing `effect_cursor` or allocating Lua tables.
pub fn validateFsList(rec: []const u8, expected_format: u8) bool {
    if (rec.len < 6) return false;
    const status = rec[0];
    if (status == 1) {
        _ = std.enums.fromInt(ErrorClass, rec[1]) orelse return false;
        const path_len = std.mem.readInt(u32, rec[2..6], .little);
        if (rec.len - 6 != path_len) return false;
        return std.unicode.utf8ValidateSlice(rec[6..]);
    }
    if (status != 0) return false;
    const fmt = rec[1];
    if (fmt != expected_format) return false;
    const count = std.mem.readInt(u32, rec[2..6], .little);
    var pos: usize = 6;
    if (fmt == 0) {
        if (count > (rec.len - 6) / 4) return false;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            if (rec.len - pos < 4) return false;
            const len = std.mem.readInt(u32, rec[pos..][0..4], .little);
            pos += 4;
            if (rec.len - pos < len) return false;
            if (!std.unicode.utf8ValidateSlice(rec[pos..][0..len])) return false;
            pos += len;
        }
    } else if (fmt == 1) {
        if (count > (rec.len - 6) / 7) return false;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            if (rec.len - pos < 7) return false;
            _ = std.enums.fromInt(FsKind, rec[pos]) orelse return false;
            const len = std.mem.readInt(u32, rec[pos + 3 ..][0..4], .little);
            pos += 7;
            if (rec.len - pos < len) return false;
            if (!std.unicode.utf8ValidateSlice(rec[pos..][0..len])) return false;
            pos += len;
        }
    } else {
        return false;
    }
    return pos == rec.len;
}

/// Encode an `fs_remove_all` effect byte record into `out` (doc 93 §5.1):
/// `0` = removed, `1` = missing, `2` = failed `[u8 class][u32 path_len][path]`,
/// `3` = unsafe_path (host-dependent refusal, replayed as a catchable error).
pub fn encodeFsRemoveAll(gpa: std.mem.Allocator, out: *std.ArrayList(u8), status: union(enum) { removed, missing, unsafe_path, fail: struct { class: ErrorClass, path: []const u8 } }) std.mem.Allocator.Error!void {
    out.clearRetainingCapacity();
    switch (status) {
        .removed => try out.append(gpa, 0),
        .missing => try out.append(gpa, 1),
        .unsafe_path => try out.append(gpa, 3),
        .fail => |f| {
            try out.ensureUnusedCapacity(gpa, 6 + f.path.len);
            out.appendAssumeCapacity(2);
            out.appendAssumeCapacity(@intFromEnum(f.class));
            out.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(f.path.len))));
            out.appendSliceAssumeCapacity(f.path);
        },
    }
}

pub const DecodedRemoveAll = union(enum) {
    removed,
    missing,
    unsafe_path,
    fail: struct { class: ErrorClass, path: []const u8 },
};

pub fn decodeFsRemoveAll(rec: []const u8) ?DecodedRemoveAll {
    if (rec.len == 0) return null;
    return switch (rec[0]) {
        0 => if (rec.len == 1) .removed else null,
        1 => if (rec.len == 1) .missing else null,
        2 => blk: {
            if (rec.len < 6) break :blk null;
            const class = std.enums.fromInt(ErrorClass, rec[1]) orelse break :blk null;
            const len = std.mem.readInt(u32, rec[2..6], .little);
            if (rec.len - 6 != len) break :blk null;
            const path = rec[6..];
            if (!std.unicode.utf8ValidateSlice(path)) break :blk null;
            break :blk .{ .fail = .{ .class = class, .path = path } };
        },
        3 => if (rec.len == 1) .unsafe_path else null,
        else => null,
    };
}
