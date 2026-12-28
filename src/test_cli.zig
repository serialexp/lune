//! `mahina test` (doc 96 §3): process-isolated parallel test runner CLI,
//! worker mode, and standalone `mahina foo_test.mah` sink.
//!
//! - Discovery: recursive sorted walk skipping symlinks, dot-dirs, and
//!   `.git`/`zig-out`/`.zig-cache`/`node_modules`/`target`, matching `*_test.mah`
//!   and `test_*.mah` (explicit files always run).
//! - Isolation: one child `mahina test --worker ...` process per file, in its
//!   own process group (POSIX) or Job Object (Windows).
//! - Event transport: dedicated inherited pipe (`--event-fd` on POSIX,
//!   `--event-handle` on Windows), completely separate from stdout/stderr.
//! - Three-stage `--timeout`: Stage 1 graceful VM interrupt (`SIGTERM` to `-pgid`
//!   or stdin-close cancel on Windows) -> Stage 2 2s grace window -> Stage 3 hard
//!   kill (`SIGKILL` to `-pgid` / `TerminateJobObject`).

const std = @import("std");
const builtin = @import("builtin");
const mahina = @import("mahina");

const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const posix = std.posix;
const stdtesting = mahina.stdlib_testing;
const test_record = mahina.test_record;

const posix_supported = switch (builtin.os.tag) {
    .windows, .wasi, .freestanding => false,
    else => true,
};

const skip_dirs = [_][]const u8{ ".git", "zig-out", ".zig-cache", "node_modules", "target" };

const timeout_grace_ns: u64 = 2 * std.time.ns_per_s;
const drain_after_kill_ns: u64 = 500 * std.time.ns_per_ms;

pub const usage =
    \\usage: mahina test [options] [paths...]
    \\
    \\Discover and run mahina test files in isolated worker processes.
    \\Default path is `.`. Walked directories match `*_test.mah` and `test_*.mah`
    \\(skipping symlinks, hidden dot-dirs, .git, zig-out, .zig-cache, node_modules,
    \\and target). Explicit file paths always run regardless of filename.
    \\
    \\options:
    \\  -f, --filter <substr>    Run cases whose `<file>::<case>` contains <substr> (repeatable = OR)
    \\  -j, --jobs <N>           Max concurrent test files (default: CPU count)
    \\  --timeout <secs>         Per-file timeout in seconds (default: 60, 0 = unlimited)
    \\  -x, --fail-fast          Stop launching new files/cases after first failure
    \\  -v, --verbose            Print every case with duration and captured output even on pass
    \\  --list                   Print matched `<file>::<case>` names without running test bodies
    \\  --format <text|json>     Output format: human text (default) or newline-delimited JSON
    \\  --trace                  Forward `--trace` to worker VMs
    \\  --jit-native             Forward `--jit-native` (implies `--trace`) to worker VMs
    \\  --lua-io-errors          Forward `--lua-io-errors` to worker VMs
    \\  --system <groups>        Forward `--system <groups>` to worker VMs
    \\  --record                 Record effect logs and save failing/timed-out runs
    \\  --record-dir <dir>       Directory for saved recordings (default: .mahina-test-recordings)
    \\  --effect-log-limit <N>   Max bytes for recorded effect log (default: 16777216)
    \\  -h, --help               Show this help
    \\
;

pub const Format = enum { text, json };

pub const CliOpts = struct {
    filters: std.ArrayList([]const u8) = .empty,
    paths: std.ArrayList([]const u8) = .empty,
    jobs: usize = 0, // 0 = auto (CPU count)
    timeout_secs: u64 = 60,
    fail_fast: bool = false,
    verbose: bool = false,
    list_only: bool = false,
    format: Format = .text,
    trace: bool = false,
    jit_native: bool = false,
    lua_io_errors: bool = false,
    system_spec: ?[]const u8 = null,
    system_groups: mahina.system.Groups = .all,
    record: bool = false,
    record_dir: []const u8 = ".mahina-test-recordings",
    effect_log_limit: usize = test_record.default_record_effect_log_limit,
    effect_log_limit_str: ?[]const u8 = null,

    // Internal worker flags
    worker: bool = false,
    event_fd: i32 = -1,
    event_handle: usize = 0,
    worker_file: ?[]const u8 = null,

    pub fn deinit(self: *CliOpts, gpa: Allocator) void {
        self.filters.deinit(gpa);
        self.paths.deinit(gpa);
    }
};

// ---------------------------------------------------------------------------
// Standalone `mahina foo_test.mah` sink (used by main.zig `runSource`)
// ---------------------------------------------------------------------------

pub const StandaloneSink = struct {
    io: Io,
    file: []const u8,
    case_start_ns: i64 = 0,

    pub fn sink(self: *StandaloneSink) stdtesting.EventSink {
        return .{ .ctx = self, .emit = emit };
    }

    fn emit(raw: *anyopaque, ev: stdtesting.TestEvent) void {
        const self: *StandaloneSink = @ptrCast(@alignCast(raw));
        switch (ev.kind) {
            .case_start => {
                self.case_start_ns = mahina.io.monotonicNs();
            },
            .case_pass => {
                const dur_ms = @as(f64, @floatFromInt(@max(0, mahina.io.monotonicNs() - self.case_start_ns))) / 1e6;
                mahina.io.eprint("PASS {s} ({d:.2}ms)\n", .{ ev.name, dur_ms });
            },
            .case_skip => {
                mahina.io.eprint("SKIP {s}", .{ev.name});
                if (ev.message.len > 0 and !std.mem.eql(u8, ev.message, "skipped")) {
                    mahina.io.eprint(" ({s})", .{ev.message});
                }
                mahina.io.eprint("\n", .{});
            },
            .case_list => {
                mahina.io.print("{s}::{s}\n", .{ self.file, ev.name });
            },
            .case_fail => {
                mahina.io.eprint("FAIL {s} :: {s}\n", .{ self.file, ev.name });
                if (ev.location.len > 0) {
                    mahina.io.eprint("  at {s}\n", .{ev.location});
                    printSourceSnippet(self.io, ev.location);
                }
                if (ev.message.len > 0) {
                    printIndentedStderr(ev.message, "  ");
                }
                if (ev.traceback.len > 0) {
                    printIndentedStderr(ev.traceback, "  ");
                }
            },
        }
    }
};

fn printIndentedStderr(text: []const u8, prefix: []const u8) void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        mahina.io.eprint("{s}{s}\n", .{ prefix, line });
    }
}

/// Read the 1-based source line referenced by `loc` (`path:line`) and print it
/// indented to stderr when readable on disk.
fn printSourceSnippet(io: Io, loc: []const u8) void {
    var buf: [512]u8 = undefined;
    if (readSourceLine(io, loc, &buf)) |snippet| {
        mahina.io.eprint("    | {s}\n", .{snippet});
    }
}

fn readSourceLine(io: Io, loc: []const u8, out_buf: []u8) ?[]const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, loc, ':') orelse return null;
    const path = loc[0..colon];
    const line_no = std.fmt.parseUnsigned(usize, loc[colon + 1 ..], 10) catch return null;
    if (path.len == 0 or line_no == 0) return null;
    var f = Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var rbuf: [4096]u8 = undefined;
    var fr = f.reader(io, &rbuf);
    const reader = &fr.interface;
    var cur: usize = 1;
    var n: usize = 0;
    while (true) {
        const b = reader.takeByte() catch |e| switch (e) {
            error.EndOfStream => break,
            else => return null,
        };
        if (cur == line_no) {
            if (b == '\n') break;
            if (b != '\r' and n < out_buf.len) {
                out_buf[n] = b;
                n += 1;
            }
        } else if (b == '\n') {
            cur += 1;
            if (cur > line_no) break;
        }
    }
    if (cur != line_no or n == 0) return null;
    return std.mem.trim(u8, out_buf[0..n], " \t");
}

// ---------------------------------------------------------------------------
// Discovery (doc 96 §3.2)
// ---------------------------------------------------------------------------

pub fn isTestFilename(name: []const u8) bool {
    if (!std.mem.endsWith(u8, name, ".mah")) return false;
    return std.mem.endsWith(u8, name, "_test.mah") or std.mem.startsWith(u8, name, "test_");
}

fn isSkippedDir(name: []const u8) bool {
    if (name.len > 0 and name[0] == '.') return true;
    for (skip_dirs) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

pub fn discoverFiles(
    gpa: Allocator,
    io: Io,
    dir: Dir,
    input_paths: []const []const u8,
    out: *std.ArrayList([]u8),
) !bool {
    const roots = if (input_paths.len == 0) &[_][]const u8{"."} else input_paths;
    var had_bad_explicit = false;
    for (roots) |p| {
        const ok = try visitPath(gpa, io, dir, p, true, out);
        if (!ok) had_bad_explicit = true;
    }
    return !had_bad_explicit;
}

fn visitPath(
    gpa: Allocator,
    io: Io,
    dir: Dir,
    path: []const u8,
    explicit: bool,
    out: *std.ArrayList([]u8),
) !bool {
    const st = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |e| {
        mahina.io.eprint("mahina test: {s}: {s}\n", .{ path, @errorName(e) });
        return false;
    };
    switch (st.kind) {
        .file => {
            if (!explicit) {
                const base = std.fs.path.basename(path);
                if (!isTestFilename(base)) return true;
            }
            const clean = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
            try out.append(gpa, try gpa.dupe(u8, clean));
            return true;
        },
        .directory => {
            try walkDir(gpa, io, dir, path, out);
            return true;
        },
        .sym_link => {
            if (explicit) {
                mahina.io.eprint("mahina test: {s}: skipped (symbolic link)\n", .{path});
            }
            return true;
        },
        else => {
            if (explicit) {
                mahina.io.eprint("mahina test: {s}: not a regular file or directory\n", .{path});
                return false;
            }
            return true;
        },
    }
}

fn walkDir(gpa: Allocator, io: Io, dir: Dir, path: []const u8, out: *std.ArrayList([]u8)) Allocator.Error!void {
    var sub = dir.openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |e| {
        mahina.io.eprint("mahina test: {s}: {s}\n", .{ path, @errorName(e) });
        return;
    };
    defer sub.close(io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var names: std.ArrayList([]const u8) = .empty;
    var it = sub.iterate();
    while (it.next(io) catch |e| {
        mahina.io.eprint("mahina test: {s}: {s}\n", .{ path, @errorName(e) });
        return;
    }) |entry| {
        if (entry.kind == .sym_link) continue;
        if (entry.kind == .directory and isSkippedDir(entry.name)) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }

    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);

    for (names.items) |name| {
        const child = if (std.mem.eql(u8, path, "."))
            name
        else
            try std.fs.path.join(a, &.{ path, name });
        _ = try visitPath(gpa, io, dir, child, false, out);
    }
}

// ---------------------------------------------------------------------------
// JSON escaping & line event protocol (parent <-> worker)
// ---------------------------------------------------------------------------

fn appendJsonStr(gpa: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(gpa, '"');
    for (s) |b| {
        switch (b) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x00...0x08, 0x0B, 0x0C, 0x0E...0x1F => {
                var esc: [6]u8 = undefined;
                const slice = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{b}) catch unreachable;
                try out.appendSlice(gpa, slice);
            },
            else => try out.append(gpa, b),
        }
    }
    try out.append(gpa, '"');
}

const CaseRecord = struct {
    kind: enum { pass, fail, skip, list },
    name: []u8,
    location: []u8,
    message: []u8,
    traceback: []u8,
    duration_ns: u64,
    safepoint: u64,
    timed_out: bool = false,

    fn deinit(self: *CaseRecord, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.location);
        gpa.free(self.message);
        gpa.free(self.traceback);
    }
};

const ParsedEvent = struct {
    event: []u8,
    name: []u8,
    location: []u8,
    message: []u8,
    traceback: []u8,
    duration_ns: u64 = 0,
    safepoint: u64 = 0,
    timed_out: bool = false,

    fn deinit(self: *ParsedEvent, gpa: Allocator) void {
        gpa.free(self.event);
        gpa.free(self.name);
        gpa.free(self.location);
        gpa.free(self.message);
        gpa.free(self.traceback);
    }
};

fn parseEventLine(gpa: Allocator, line: []const u8) !?ParsedEvent {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, trimmed, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const obj = parsed.value.object;

    const ev_str = if (obj.get("event")) |v| (if (v == .string) v.string else "") else "";
    if (ev_str.len == 0) return null;

    var out = ParsedEvent{
        .event = try gpa.dupe(u8, ev_str),
        .name = &.{},
        .location = &.{},
        .message = &.{},
        .traceback = &.{},
    };
    errdefer out.deinit(gpa);

    if (obj.get("name")) |v| if (v == .string) {
        out.name = try gpa.dupe(u8, v.string);
    };
    if (obj.get("location")) |v| if (v == .string) {
        out.location = try gpa.dupe(u8, v.string);
    };
    if (obj.get("message")) |v| if (v == .string) {
        out.message = try gpa.dupe(u8, v.string);
    };
    if (obj.get("traceback")) |v| if (v == .string) {
        out.traceback = try gpa.dupe(u8, v.string);
    };
    if (obj.get("duration_ns")) |v| if (v == .integer and v.integer >= 0) {
        out.duration_ns = @intCast(v.integer);
    };
    if (obj.get("safepoint")) |v| if (v == .integer and v.integer >= 0) {
        out.safepoint = @intCast(v.integer);
    };
    if (obj.get("timed_out")) |v| if (v == .bool) {
        out.timed_out = v.bool;
    };
    return out;
}

// ---------------------------------------------------------------------------
// Worker mode (`mahina test --worker ...`)
// ---------------------------------------------------------------------------

var active_worker_heap: std.atomic.Value(?*mahina.gc.Heap) = .init(null);

fn workerTermHandler(_: if (posix_supported) posix.SIG else u32) callconv(.c) void {
    if (active_worker_heap.load(.acquire)) |h| h.requestInterrupt();
}

const OwnedFailedCase = struct {
    name: []u8,
    start_safepoint: u64,
    fail_safepoint: u64,
    location: []u8,
    message: []u8,

    fn deinit(self: *OwnedFailedCase, gpa: Allocator) void {
        gpa.free(self.name);
        gpa.free(self.location);
        gpa.free(self.message);
    }
};

const WorkerPipeSink = struct {
    gpa: Allocator,
    file: []const u8,
    event_fd: i32,
    event_handle: usize,
    buf: std.ArrayList(u8) = .empty,
    case_start_ns: i64 = 0,
    case_start_safepoint: u64 = 0,
    current_case: []u8 = &.{},
    failed_cases: std.ArrayList(OwnedFailedCase) = .empty,

    fn deinit(self: *WorkerPipeSink) void {
        self.buf.deinit(self.gpa);
        if (self.current_case.len > 0) self.gpa.free(self.current_case);
        for (self.failed_cases.items) |*fc| fc.deinit(self.gpa);
        self.failed_cases.deinit(self.gpa);
    }

    fn recordFailure(self: *WorkerPipeSink, name: []const u8, fail_sp: u64, location: []const u8, message: []const u8) void {
        const n = self.gpa.dupe(u8, name) catch return;
        const l = self.gpa.dupe(u8, location) catch {
            self.gpa.free(n);
            return;
        };
        const m = self.gpa.dupe(u8, message) catch {
            self.gpa.free(n);
            self.gpa.free(l);
            return;
        };
        self.failed_cases.append(self.gpa, .{
            .name = n,
            .start_safepoint = self.case_start_safepoint,
            .fail_safepoint = fail_sp,
            .location = l,
            .message = m,
        }) catch {
            self.gpa.free(n);
            self.gpa.free(l);
            self.gpa.free(m);
        };
    }

    fn sink(self: *WorkerPipeSink) stdtesting.EventSink {
        return .{ .ctx = self, .emit = emit };
    }

    fn emit(raw: *anyopaque, ev: stdtesting.TestEvent) void {
        const self: *WorkerPipeSink = @ptrCast(@alignCast(raw));
        mahina.io.flush();
        const now = mahina.io.monotonicNs();
        var dur_ns: u64 = 0;
        if (ev.kind == .case_start) {
            self.case_start_ns = now;
            self.case_start_safepoint = ev.safepoint;
            if (self.current_case.len > 0) self.gpa.free(self.current_case);
            self.current_case = self.gpa.dupe(u8, ev.name) catch &.{};
        } else {
            dur_ns = @intCast(@max(0, now - self.case_start_ns));
            if (ev.kind == .case_fail) {
                self.recordFailure(ev.name, ev.safepoint, ev.location, ev.message);
            }
            if (ev.kind != .case_list and self.current_case.len > 0) {
                self.gpa.free(self.current_case);
                self.current_case = &.{};
            }
        }
        self.writeJsonEvent(ev.kind.toBytes(), ev.name, ev.location, ev.message, ev.traceback, dur_ns, ev.safepoint, false);
    }

    fn writeJsonEvent(
        self: *WorkerPipeSink,
        event: []const u8,
        name: []const u8,
        location: []const u8,
        message: []const u8,
        traceback: []const u8,
        duration_ns: u64,
        safepoint: u64,
        timed_out: bool,
    ) void {
        self.buf.clearRetainingCapacity();
        self.formatJsonLine(event, name, location, message, traceback, duration_ns, safepoint, timed_out) catch return;
        writeAllToPipe(self.event_fd, self.event_handle, self.buf.items);
    }

    fn formatJsonLine(
        self: *WorkerPipeSink,
        event: []const u8,
        name: []const u8,
        location: []const u8,
        message: []const u8,
        traceback: []const u8,
        duration_ns: u64,
        safepoint: u64,
        timed_out: bool,
    ) !void {
        const g = self.gpa;
        try self.buf.appendSlice(g, "{\"event\":");
        try appendJsonStr(g, &self.buf, event);
        try self.buf.appendSlice(g, ",\"file\":");
        try appendJsonStr(g, &self.buf, self.file);
        try self.buf.appendSlice(g, ",\"name\":");
        try appendJsonStr(g, &self.buf, name);
        try self.buf.appendSlice(g, ",\"location\":");
        try appendJsonStr(g, &self.buf, location);
        try self.buf.appendSlice(g, ",\"message\":");
        try appendJsonStr(g, &self.buf, message);
        try self.buf.appendSlice(g, ",\"traceback\":");
        try appendJsonStr(g, &self.buf, traceback);
        var num_buf: [128]u8 = undefined;
        const tail = std.fmt.bufPrint(&num_buf, ",\"duration_ns\":{d},\"safepoint\":{d},\"timed_out\":{s}}}\n", .{
            duration_ns,
            safepoint,
            if (timed_out) "true" else "false",
        }) catch unreachable;
        try self.buf.appendSlice(g, tail);
    }
};

fn writeAllToPipe(event_fd: i32, event_handle: usize, bytes: []const u8) void {
    if (comptime posix_supported) {
        if (event_fd < 0) return;
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = posix.system.write(@intCast(event_fd), bytes[off..].ptr, bytes.len - off);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    const n: usize = @intCast(rc);
                    if (n == 0) return;
                    off += n;
                },
                .INTR => continue,
                else => return,
            }
        }
    } else if (comptime builtin.os.tag == .windows) {
        if (event_handle == 0) return;
        const h: std.os.windows.HANDLE = @ptrFromInt(event_handle);
        var off: usize = 0;
        while (off < bytes.len) {
            var written: std.os.windows.DWORD = 0;
            const ok = win32.WriteFile(h, bytes[off..].ptr, @intCast(bytes.len - off), &written, null);
            if (ok == .FALSE or written == 0) return;
            off += written;
        }
    }
}

var worker_clock_ctx: u8 = 0;
fn workerClockNs(_: *anyopaque) i64 {
    return mahina.io.monotonicNs();
}
var worker_rng_ctx: u8 = 0;
fn workerRandomSeed(_: *anyopaque) u64 {
    var b: [8]u8 = undefined;
    mahina.io.hostEntropy(&b);
    return std.mem.readInt(u64, &b, .little);
}

fn workerPkgCacheDir(a: Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("XDG_CACHE_HOME")) |x| if (x.len > 0 and x[0] == '/') {
        return std.fs.path.join(a, &.{ x, "mahina", "packages" }) catch null;
    };
    const home = env.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fs.path.join(a, &.{ home, ".cache", "mahina", "packages" }) catch null;
}

fn runWorker(
    gpa: Allocator,
    thread_gpa: Allocator,
    io: Io,
    env_map: *std.process.Environ.Map,
    opts: *const CliOpts,
) u8 {
    const file_path = opts.worker_file orelse {
        mahina.io.eprint("mahina test --worker: missing --file\n", .{});
        return 2;
    };

    var pipe_sink = WorkerPipeSink{
        .gpa = gpa,
        .file = file_path,
        .event_fd = opts.event_fd,
        .event_handle = opts.event_handle,
    };
    defer pipe_sink.deinit();

    const source = Dir.cwd().readFileAllocOptions(
        io,
        file_path,
        gpa,
        Io.Limit.limited(mahina.io.max_source_bytes),
        .of(u8),
        0,
    ) catch |err| {
        var msg_buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "could not read '{s}': {s}", .{ file_path, @errorName(err) }) catch "read failed";
        pipe_sink.writeJsonEvent("file_error", "", "", msg, "", 0, 0, false);
        return 1;
    };
    defer gpa.free(source);

    var diags = mahina.diag.Diagnostics.init(gpa);
    defer diags.deinit();

    var tree = mahina.parser.parse(gpa, source, &diags) catch |err| {
        emitDiagError(gpa, &pipe_sink, file_path, &diags, "parse failed", err);
        return 1;
    };
    defer tree.deinit();
    if (diags.hasErrors()) {
        emitDiagError(gpa, &pipe_sink, file_path, &diags, "parse failed", error.ParseError);
        return 1;
    }

    var vm = mahina.interp.Vm.init(gpa) catch |err| {
        pipe_sink.writeJsonEvent("file_error", "", "", @errorName(err), "", 0, 0, false);
        return 1;
    };
    defer vm.deinit();

    var real_sys = mahina.host_system.RealSystem.init(gpa, io, env_map);
    defer real_sys.deinit();
    var aio_host = mahina.aio_host.AioHost.init(thread_gpa, io);
    defer aio_host.deinit();
    aio_host.env_sys = &real_sys;
    aio_host.interrupt_heap = vm.heap;

    vm.trace.config.enabled = opts.trace or opts.jit_native;
    vm.trace.config.execute = opts.trace or opts.jit_native;
    vm.trace.config.optimize = opts.trace or opts.jit_native;
    vm.trace.config.native_codegen = opts.jit_native;
    vm.io_errors = if (opts.lua_io_errors) .lua else .raise;
    vm.system = real_sys.system();
    vm.enableSystem(opts.system_groups) catch |err| {
        pipe_sink.writeJsonEvent("file_error", "", "", @errorName(err), "", 0, 0, false);
        return 1;
    };
    if (opts.system_groups.clock) vm.setClockSource(.{ .ctx = &worker_clock_ctx, .nowNs = &workerClockNs });
    if (opts.system_groups.random) vm.random_seed_source = .{ .ctx = &worker_rng_ctx, .seed = &workerRandomSeed };
    vm.enableAio(aio_host.host()) catch |err| {
        pipe_sink.writeJsonEvent("file_error", "", "", @errorName(err), "", 0, 0, false);
        return 1;
    };
    const argv_slice = [_][]const u8{file_path};
    vm.populateArgs(&argv_slice) catch {};

    const pkg_cache_root = workerPkgCacheDir(gpa, env_map);
    defer if (pkg_cache_root) |p| gpa.free(p);
    var pkg_proj = mahina.pkg.project.loadForScript(gpa, io, file_path, .{ .cache_root = pkg_cache_root }) catch |err| {
        pipe_sink.writeJsonEvent("file_error", "", "", @errorName(err), "", 0, 0, false);
        return 1;
    };
    defer pkg_proj.deinit(gpa);
    switch (pkg_proj) {
        .none => {},
        .loaded => |*p| vm.setPackageMap(p.map, p.reader()) catch |err| {
            pipe_sink.writeJsonEvent("file_error", "", "", @errorName(err), "", 0, 0, false);
            return 1;
        },
        .err => |msg| {
            pipe_sink.writeJsonEvent("file_error", "", "", msg, "", 0, 0, false);
            return 1;
        },
    }

    vm.test_config = .{
        .file = file_path,
        .filters = opts.filters.items,
        .list_only = opts.list_only,
        .fail_fast = opts.fail_fast,
    };
    vm.test_event_sink = pipe_sink.sink();
    if (opts.record) {
        vm.effect_mode = .record;
        vm.effect_log_limit = opts.effect_log_limit;
    }

    var chunk = mahina.compiler.compileWithOptions(gpa, vm.heap, source, tree.root, &diags, .{
        .known_globals = &mahina.interp.builtin_global_names,
        .chunk_name = file_path,
    }) catch |err| {
        emitDiagError(gpa, &pipe_sink, file_path, &diags, "compile failed", err);
        return 1;
    };
    defer chunk.deinit();
    if (diags.hasErrors()) {
        emitDiagError(gpa, &pipe_sink, file_path, &diags, "compile failed", error.CompileError);
        return 1;
    }

    // Install graceful timeout interrupt handler (POSIX SIGTERM or Windows stdin-EOF watcher).
    active_worker_heap.store(vm.heap, .release);
    defer active_worker_heap.store(null, .release);

    var old_term: if (posix_supported) posix.Sigaction else void = undefined;
    if (comptime posix_supported) {
        const act: posix.Sigaction = .{
            .handler = .{ .handler = workerTermHandler },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.TERM, &act, &old_term);
    }
    defer if (comptime posix_supported) {
        posix.sigaction(.TERM, &old_term, null);
    };

    if (comptime builtin.os.tag == .windows) {
        // Detached watcher: blocks on stdin EOF; parent closes stdin write end
        // to trigger graceful VM interrupt before TerminateJobObject.
        _ = std.Thread.spawn(.{}, windowsCancelWatcher, .{}) catch {};
    }

    const outcome = vm.run(chunk.proto);
    mahina.io.flush();

    if (outcome) |_| {
        if (vm.test_summary.failed > 0) {
            if (opts.record) {
                saveWorkerRecording(gpa, io, opts, file_path, source, &vm, &pipe_sink, false);
            }
            return 1;
        }
        return 0;
    } else |err| {
        if (err == error.Exit) {
            const code: u8 = @truncate(@as(u32, @bitCast(vm.exit_status)));
            if (opts.record and (code != 0 or vm.test_summary.failed > 0)) {
                saveWorkerRecording(gpa, io, opts, file_path, source, &vm, &pipe_sink, false);
            }
            return code;
        }
        if (err == error.Interrupted) {
            const cname = if (pipe_sink.current_case.len > 0) pipe_sink.current_case else file_path;
            const dur_ns: u64 = if (pipe_sink.case_start_ns > 0)
                @intCast(@max(0, mahina.io.monotonicNs() - pipe_sink.case_start_ns))
            else
                0;
            pipe_sink.recordFailure(cname, vm.safepoint_seq, "", "test timed out (interrupted)");
            pipe_sink.writeJsonEvent("case_fail", cname, "", "test timed out (interrupted)", "", dur_ns, vm.safepoint_seq, true);
            if (opts.record) {
                saveWorkerRecording(gpa, io, opts, file_path, source, &vm, &pipe_sink, true);
            }
            return 1;
        }
        var fault_arena = std.heap.ArenaAllocator.init(gpa);
        defer fault_arena.deinit();
        var fault_msg: []const u8 = @errorName(err);
        var wbuf: [4096]u8 = undefined;
        if (vm.describeFault(err, fault_arena.allocator())) |fault| {
            var fixed = Io.Writer.fixed(&wbuf);
            mahina.repl.writeFault(&fixed, fault, "") catch {};
            fault_msg = fixed.buffered();
        } else |_| {}
        pipe_sink.recordFailure(if (pipe_sink.current_case.len > 0) pipe_sink.current_case else file_path, vm.safepoint_seq, "", fault_msg);
        pipe_sink.writeJsonEvent("file_error", "", "", fault_msg, "", 0, vm.safepoint_seq, false);
        if (opts.record) {
            saveWorkerRecording(gpa, io, opts, file_path, source, &vm, &pipe_sink, false);
        }
        return 1;
    }
}

fn emitRecordingErrorNoAlloc(pipe_sink: *const WorkerPipeSink, err: anyerror, safepoint: u64, timed_out: bool) void {
    var stack_buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(
        &stack_buf,
        "{{\"event\":\"recording_error\",\"file\":\"\",\"name\":\"\",\"location\":\"\",\"message\":\"{s}\",\"traceback\":\"\",\"duration_ns\":0,\"safepoint\":{d},\"timed_out\":{s}}}\n",
        .{ @errorName(err), safepoint, if (timed_out) "true" else "false" },
    ) catch return;
    writeAllToPipe(pipe_sink.event_fd, pipe_sink.event_handle, line);
}

fn saveWorkerRecordingInner(
    a: Allocator,
    io: Io,
    opts: *const CliOpts,
    file_path: []const u8,
    entry_source: []const u8,
    vm: *mahina.interp.Vm,
    pipe_sink: *WorkerPipeSink,
    timed_out: bool,
) ![]const u8 {
    const sanitized = try test_record.sanitizeFileName(a, file_path);
    const rec_dir = try std.fs.path.join(a, &.{ opts.record_dir, sanitized });
    try Dir.cwd().createDirPath(io, rec_dir);

    // 1. Write effects.mahinaeff
    const eff_bytes = try mahina.effectser.encodeFile(a, vm.effect_log);
    const eff_path = try std.fs.path.join(a, &.{ rec_dir, "effects.mahinaeff" });
    try Dir.cwd().writeFile(io, .{ .sub_path = eff_path, .data = eff_bytes });

    // 2. Collect SHA-256 hashes of entry file + all loaded filesystem chunks
    var sources: std.ArrayList(test_record.SourceHash) = .empty;
    const entry_hex = try a.dupe(u8, &test_record.sha256Hex(entry_source));
    try sources.append(a, .{ .path = file_path, .sha256 = entry_hex });

    for (vm.loaded_chunks.items) |lc| {
        const cname = lc.chunk.proto.chunk;
        if (cname.len == 0 or cname[0] == '=' or std.mem.eql(u8, cname, "?")) continue;
        var dup = false;
        for (sources.items) |existing| {
            if (std.mem.eql(u8, existing.path, cname)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        const hex = try a.dupe(u8, &test_record.sha256Hex(lc.source));
        try sources.append(a, .{ .path = cname, .sha256 = hex });
    }

    // 3. Collect failed cases
    var failed_cases: std.ArrayList(test_record.FailedCase) = .empty;
    for (pipe_sink.failed_cases.items) |fc| {
        try failed_cases.append(a, .{
            .name = fc.name,
            .start_safepoint = fc.start_safepoint,
            .fail_safepoint = fc.fail_safepoint,
            .location = fc.location,
            .message = fc.message,
        });
    }
    if (timed_out and failed_cases.items.len == 0) {
        try failed_cases.append(a, .{
            .name = "(timed out)",
            .start_safepoint = pipe_sink.case_start_safepoint,
            .fail_safepoint = vm.safepoint_seq,
            .location = "",
            .message = "timed out",
        });
    }

    const cwd_abs = Dir.cwd().realPathFileAlloc(io, ".", a) catch "";
    const argv_slice = [_][]const u8{file_path};
    const manifest = test_record.RunManifest{
        .mahina_version = mahina.version,
        .mahina_commit = mahina.version_commit orelse "",
        .file = file_path,
        .cwd = cwd_abs,
        .argv = &argv_slice,
        .system_groups = opts.system_groups,
        .engine_flags = .{
            .lua_io_errors = opts.lua_io_errors,
            .trace = opts.trace,
            .jit_native = opts.jit_native,
            .effect_log_limit = opts.effect_log_limit,
        },
        .test_config = vm.test_config,
        .package_map = vm.pkg_map,
        .sources = sources.items,
        .timed_out = timed_out,
        .failed_cases = failed_cases.items,
    };

    const run_json = try test_record.writeRunManifestJson(a, manifest);
    const run_path = try std.fs.path.join(a, &.{ rec_dir, "run.json" });
    try Dir.cwd().writeFile(io, .{ .sub_path = run_path, .data = run_json });
    return rec_dir;
}

fn saveWorkerRecording(
    gpa: Allocator,
    io: Io,
    opts: *const CliOpts,
    file_path: []const u8,
    entry_source: []const u8,
    vm: *mahina.interp.Vm,
    pipe_sink: *WorkerPipeSink,
    timed_out: bool,
) void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const rec_dir = saveWorkerRecordingInner(a, io, opts, file_path, entry_source, vm, pipe_sink, timed_out) catch |err| {
        emitRecordingErrorNoAlloc(pipe_sink, err, vm.safepoint_seq, timed_out);
        return;
    };
    pipe_sink.writeJsonEvent("recording", "", rec_dir, "", "", 0, vm.safepoint_seq, timed_out);
}

fn windowsCancelWatcher() void {
    if (comptime builtin.os.tag != .windows) return;
    const h = win32.GetStdHandle(win32.STD_INPUT_HANDLE);
    if (h == null or h == std.os.windows.INVALID_HANDLE_VALUE) return;
    var b: [1]u8 = undefined;
    var nread: std.os.windows.DWORD = 0;
    _ = win32.ReadFile(h.?, &b, 1, &nread, null);
    if (active_worker_heap.load(.acquire)) |heap| heap.requestInterrupt();
}

fn emitDiagError(
    gpa: Allocator,
    pipe_sink: *WorkerPipeSink,
    file_path: []const u8,
    diags: *const mahina.diag.Diagnostics,
    fallback: []const u8,
    err: anyerror,
) void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (diags.list.items) |d| {
        if (buf.items.len > 0) buf.append(gpa, '\n') catch break;
        const line = std.fmt.allocPrint(gpa, "{s}:{d}: {s}: {s}", .{
            file_path, d.line, @tagName(d.severity), d.message,
        }) catch break;
        defer gpa.free(line);
        buf.appendSlice(gpa, line) catch break;
    }
    if (buf.items.len == 0) {
        const line = std.fmt.allocPrint(gpa, "{s}: {s}", .{ fallback, @errorName(err) }) catch fallback;
        defer if (line.ptr != fallback.ptr) gpa.free(line);
        pipe_sink.writeJsonEvent("file_error", "", "", line, "", 0, 0, false);
    } else {
        pipe_sink.writeJsonEvent("file_error", "", "", buf.items, "", 0, 0, false);
    }
}

// ---------------------------------------------------------------------------
// Per-file buffered results & atomic rendering (text / json)
// ---------------------------------------------------------------------------

const FileResult = struct {
    file: []const u8,
    start_ns: i64 = 0,
    end_ns: i64 = 0,
    cases: std.ArrayList(CaseRecord) = .empty,
    stdout_buf: std.ArrayList(u8) = .empty,
    stderr_buf: std.ArrayList(u8) = .empty,
    ev_line_buf: std.ArrayList(u8) = .empty,
    file_error: ?[]u8 = null,
    recording_dir: ?[]u8 = null,
    recording_error: ?[]u8 = null,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    listed: usize = 0,
    timed_out: bool = false,
    hard_killed: bool = false,
    exit_code: ?u32 = null,
    exit_signal: ?u32 = null,

    fn deinit(self: *FileResult, gpa: Allocator) void {
        for (self.cases.items) |*c| c.deinit(gpa);
        self.cases.deinit(gpa);
        self.stdout_buf.deinit(gpa);
        self.stderr_buf.deinit(gpa);
        self.ev_line_buf.deinit(gpa);
        if (self.file_error) |e| gpa.free(e);
        if (self.recording_dir) |r| gpa.free(r);
        if (self.recording_error) |e| gpa.free(e);
    }

    fn ingestEventBytes(self: *FileResult, gpa: Allocator, bytes: []const u8) !void {
        try self.ev_line_buf.appendSlice(gpa, bytes);
        while (std.mem.indexOfScalar(u8, self.ev_line_buf.items, '\n')) |nl| {
            const line = self.ev_line_buf.items[0..nl];
            if (try parseEventLine(gpa, line)) |ev_const| {
                var ev = ev_const;
                self.applyEvent(gpa, &ev) catch {
                    ev.deinit(gpa);
                    return error.OutOfMemory;
                };
            }
            const rest = self.ev_line_buf.items[nl + 1 ..];
            std.mem.copyForwards(u8, self.ev_line_buf.items[0..rest.len], rest);
            self.ev_line_buf.shrinkRetainingCapacity(rest.len);
        }
    }

    fn applyEvent(self: *FileResult, gpa: Allocator, ev: *ParsedEvent) !void {
        defer gpa.free(ev.event);
        if (std.mem.eql(u8, ev.event, "case_pass")) {
            self.passed += 1;
            try self.cases.append(gpa, .{
                .kind = .pass,
                .name = ev.name,
                .location = ev.location,
                .message = ev.message,
                .traceback = ev.traceback,
                .duration_ns = ev.duration_ns,
                .safepoint = ev.safepoint,
            });
            ev.name = &.{};
            ev.location = &.{};
            ev.message = &.{};
            ev.traceback = &.{};
        } else if (std.mem.eql(u8, ev.event, "case_fail")) {
            self.failed += 1;
            if (ev.timed_out) self.timed_out = true;
            try self.cases.append(gpa, .{
                .kind = .fail,
                .name = ev.name,
                .location = ev.location,
                .message = ev.message,
                .traceback = ev.traceback,
                .duration_ns = ev.duration_ns,
                .safepoint = ev.safepoint,
                .timed_out = ev.timed_out,
            });
            ev.name = &.{};
            ev.location = &.{};
            ev.message = &.{};
            ev.traceback = &.{};
        } else if (std.mem.eql(u8, ev.event, "case_skip")) {
            self.skipped += 1;
            try self.cases.append(gpa, .{
                .kind = .skip,
                .name = ev.name,
                .location = ev.location,
                .message = ev.message,
                .traceback = ev.traceback,
                .duration_ns = ev.duration_ns,
                .safepoint = ev.safepoint,
            });
            ev.name = &.{};
            ev.location = &.{};
            ev.message = &.{};
            ev.traceback = &.{};
        } else if (std.mem.eql(u8, ev.event, "case_list")) {
            self.listed += 1;
            try self.cases.append(gpa, .{
                .kind = .list,
                .name = ev.name,
                .location = ev.location,
                .message = ev.message,
                .traceback = ev.traceback,
                .duration_ns = 0,
                .safepoint = ev.safepoint,
            });
            ev.name = &.{};
            ev.location = &.{};
            ev.message = &.{};
            ev.traceback = &.{};
        } else if (std.mem.eql(u8, ev.event, "file_error")) {
            if (self.file_error) |old| gpa.free(old);
            self.file_error = ev.message;
            ev.message = &.{};
            gpa.free(ev.name);
            gpa.free(ev.location);
            gpa.free(ev.traceback);
        } else if (std.mem.eql(u8, ev.event, "recording")) {
            if (self.recording_dir) |old| gpa.free(old);
            self.recording_dir = ev.location;
            ev.location = &.{};
            gpa.free(ev.name);
            gpa.free(ev.message);
            gpa.free(ev.traceback);
        } else if (std.mem.eql(u8, ev.event, "recording_error")) {
            if (self.recording_error) |old| gpa.free(old);
            self.recording_error = ev.message;
            ev.message = &.{};
            gpa.free(ev.name);
            gpa.free(ev.location);
            gpa.free(ev.traceback);
        } else {
            gpa.free(ev.name);
            gpa.free(ev.location);
            gpa.free(ev.message);
            gpa.free(ev.traceback);
        }
    }

    fn isFileFailure(self: *const FileResult) bool {
        if (self.failed > 0 or self.file_error != null or self.timed_out or self.hard_killed) return true;
        if (self.exit_signal != null) return true;
        if (self.exit_code) |c| if (c != 0) return true;
        return false;
    }
};

const Totals = struct {
    files: usize = 0,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    listed: usize = 0,
    crashed_files: usize = 0,
};

fn renderFileResult(gpa: Allocator, io: Io, opts: *const CliOpts, res: *const FileResult, totals: *Totals) !void {
    totals.files += 1;
    totals.passed += res.passed;
    totals.failed += res.failed;
    totals.skipped += res.skipped;
    totals.listed += res.listed;
    const crashed = res.isFileFailure() and res.failed == 0;
    if (crashed) totals.crashed_files += 1;

    const dur_ns: u64 = @intCast(@max(0, res.end_ns - res.start_ns));
    const dur_s: f64 = @as(f64, @floatFromInt(dur_ns)) / 1e9;

    if (opts.format == .json) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        for (res.cases.items) |c| {
            const ev_name = switch (c.kind) {
                .pass => "case_pass",
                .fail => "case_fail",
                .skip => "case_skip",
                .list => "case_list",
            };
            try out.appendSlice(gpa, "{\"event\":");
            try appendJsonStr(gpa, &out, ev_name);
            try out.appendSlice(gpa, ",\"file\":");
            try appendJsonStr(gpa, &out, res.file);
            try out.appendSlice(gpa, ",\"name\":");
            try appendJsonStr(gpa, &out, c.name);
            if (c.location.len > 0) {
                try out.appendSlice(gpa, ",\"location\":");
                try appendJsonStr(gpa, &out, c.location);
            }
            if (c.message.len > 0) {
                try out.appendSlice(gpa, ",\"message\":");
                try appendJsonStr(gpa, &out, c.message);
            }
            if (c.traceback.len > 0) {
                try out.appendSlice(gpa, ",\"traceback\":");
                try appendJsonStr(gpa, &out, c.traceback);
            }
            var nbuf: [96]u8 = undefined;
            const nstr = std.fmt.bufPrint(&nbuf, ",\"duration_ns\":{d},\"timed_out\":{s}}}\n", .{
                c.duration_ns,
                if (c.timed_out) "true" else "false",
            }) catch unreachable;
            try out.appendSlice(gpa, nstr);
        }
        try out.appendSlice(gpa, "{\"event\":\"file_done\",\"file\":");
        try appendJsonStr(gpa, &out, res.file);
        if (res.file_error) |fe| {
            try out.appendSlice(gpa, ",\"error\":");
            try appendJsonStr(gpa, &out, fe);
        }
        if (res.recording_dir) |rd| {
            try out.appendSlice(gpa, ",\"recording_dir\":");
            try appendJsonStr(gpa, &out, rd);
        }
        if (res.recording_error) |re| {
            try out.appendSlice(gpa, ",\"recording_error\":");
            try appendJsonStr(gpa, &out, re);
        }
        var fbuf: [160]u8 = undefined;
        const fstr = std.fmt.bufPrint(&fbuf, ",\"ok\":{s},\"passed\":{d},\"failed\":{d},\"skipped\":{d},\"timed_out\":{s},\"duration_ns\":{d}}}\n", .{
            if (!res.isFileFailure()) "true" else "false",
            res.passed,
            res.failed,
            res.skipped,
            if (res.timed_out or res.hard_killed) "true" else "false",
            dur_ns,
        }) catch unreachable;
        try out.appendSlice(gpa, fstr);
        mahina.io.print("{s}", .{out.items});
        mahina.io.flush();
        return;
    }

    // Text format: build atomically in memory, then emit in one print call.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    if (opts.list_only) {
        for (res.cases.items) |c| {
            if (c.kind == .list) {
                try out.appendSlice(gpa, res.file);
                try out.appendSlice(gpa, "::");
                try out.appendSlice(gpa, c.name);
                try out.append(gpa, '\n');
            }
        }
        if (res.file_error) |fe| {
            const l = try std.fmt.allocPrint(gpa, "FAIL {s}\n  {s}\n", .{ res.file, fe });
            defer gpa.free(l);
            try out.appendSlice(gpa, l);
        }
        if (out.items.len > 0) {
            mahina.io.print("{s}", .{out.items});
            mahina.io.flush();
        }
        return;
    }

    if (!res.isFileFailure()) {
        if (res.passed == 0 and res.skipped == 0 and opts.filters.items.len > 0) {
            // File had no matching cases under --filter; keep output quiet unless verbose.
            if (!opts.verbose) return;
        }
        const hdr = try std.fmt.allocPrint(gpa, "PASS {s} ({d} {s}", .{
            res.file,
            res.passed + res.skipped,
            if (res.passed + res.skipped == 1) "test" else "tests",
        });
        defer gpa.free(hdr);
        try out.appendSlice(gpa, hdr);
        if (res.skipped > 0) {
            const sk = try std.fmt.allocPrint(gpa, ", {d} skipped", .{res.skipped});
            defer gpa.free(sk);
            try out.appendSlice(gpa, sk);
        }
        const tail = try std.fmt.allocPrint(gpa, ", {d:.2}s)\n", .{dur_s});
        defer gpa.free(tail);
        try out.appendSlice(gpa, tail);

        if (opts.verbose) {
            for (res.cases.items) |c| {
                const cms = @as(f64, @floatFromInt(c.duration_ns)) / 1e6;
                const tag = switch (c.kind) {
                    .pass => "  PASS",
                    .skip => "  SKIP",
                    .fail => "  FAIL",
                    .list => "  LIST",
                };
                const cl = try std.fmt.allocPrint(gpa, "{s} {s} ({d:.2}ms)\n", .{ tag, c.name, cms });
                defer gpa.free(cl);
                try out.appendSlice(gpa, cl);
            }
            try appendCapturedOutput(gpa, &out, res);
        }
    } else {
        // Failed / crashed / timed-out file
        for (res.cases.items) |c| {
            if (c.kind == .fail) {
                const fl = try std.fmt.allocPrint(gpa, "FAIL {s} :: {s}\n", .{ res.file, c.name });
                defer gpa.free(fl);
                try out.appendSlice(gpa, fl);
                if (c.location.len > 0) {
                    const ll = try std.fmt.allocPrint(gpa, "  at {s}\n", .{c.location});
                    defer gpa.free(ll);
                    try out.appendSlice(gpa, ll);
                    var sbuf: [512]u8 = undefined;
                    if (readSourceLine(io, c.location, &sbuf)) |snippet| {
                        const sl = try std.fmt.allocPrint(gpa, "    | {s}\n", .{snippet});
                        defer gpa.free(sl);
                        try out.appendSlice(gpa, sl);
                    }
                }
                if (c.message.len > 0) try appendIndented(gpa, &out, c.message, "  ");
                if (c.traceback.len > 0) try appendIndented(gpa, &out, c.traceback, "  ");
            } else if (opts.verbose) {
                const cms = @as(f64, @floatFromInt(c.duration_ns)) / 1e6;
                const tag = if (c.kind == .pass) "  PASS" else "  SKIP";
                const cl = try std.fmt.allocPrint(gpa, "{s} {s} ({d:.2}ms)\n", .{ tag, c.name, cms });
                defer gpa.free(cl);
                try out.appendSlice(gpa, cl);
            }
        }
        if (res.file_error) |fe| {
            const fl = try std.fmt.allocPrint(gpa, "FAIL {s}\n", .{res.file});
            defer gpa.free(fl);
            try out.appendSlice(gpa, fl);
            try appendIndented(gpa, &out, fe, "  ");
        } else if (res.hard_killed and res.failed == 0) {
            const fl = try std.fmt.allocPrint(gpa, "FAIL {s}\n  test timed out (hard killed after {d}s)\n", .{ res.file, opts.timeout_secs });
            defer gpa.free(fl);
            try out.appendSlice(gpa, fl);
        } else if (crashed) {
            if (res.exit_signal) |sig| {
                const fl = try std.fmt.allocPrint(gpa, "FAIL {s}\n  worker terminated by signal {d}\n", .{ res.file, sig });
                defer gpa.free(fl);
                try out.appendSlice(gpa, fl);
            } else if (res.exit_code) |code| {
                const fl = try std.fmt.allocPrint(gpa, "FAIL {s}\n  worker exited with code {d}\n", .{ res.file, code });
                defer gpa.free(fl);
                try out.appendSlice(gpa, fl);
            }
        }
        try appendCapturedOutput(gpa, &out, res);
        if (res.recording_dir) |rd| {
            const rl = try std.fmt.allocPrint(
                gpa,
                "  recording: {s}/\n  replay in viz: mahina viz --replay {s}\n  debug in DAP:  set \"effectsFile\": \"{s}/effects.mahinaeff\"\n",
                .{ rd, rd, rd },
            );
            defer gpa.free(rl);
            try out.appendSlice(gpa, rl);
        } else if (res.recording_error) |re| {
            const rl = try std.fmt.allocPrint(gpa, "  recording not saved: {s}\n", .{re});
            defer gpa.free(rl);
            try out.appendSlice(gpa, rl);
        } else if (opts.record and res.hard_killed) {
            try out.appendSlice(gpa, "  recording not saved: worker required hard kill\n");
        }
    }

    if (out.items.len > 0) {
        mahina.io.print("{s}", .{out.items});
        mahina.io.flush();
    }
}

fn appendIndented(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8, prefix: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try out.appendSlice(gpa, prefix);
        try out.appendSlice(gpa, line);
        try out.append(gpa, '\n');
    }
}

fn appendCapturedOutput(gpa: Allocator, out: *std.ArrayList(u8), res: *const FileResult) !void {
    if (res.stdout_buf.items.len > 0) {
        try out.appendSlice(gpa, "  --- stdout ---\n");
        try appendIndented(gpa, out, std.mem.trimEnd(u8, res.stdout_buf.items, "\n"), "  ");
    }
    if (res.stderr_buf.items.len > 0) {
        try out.appendSlice(gpa, "  --- stderr ---\n");
        try appendIndented(gpa, out, std.mem.trimEnd(u8, res.stderr_buf.items, "\n"), "  ");
    }
}

// ---------------------------------------------------------------------------
// Parent runner — POSIX (Linux & macOS)
// ---------------------------------------------------------------------------

var parent_interrupted: std.atomic.Value(bool) = .init(false);

fn parentSigHandler(_: if (posix_supported) posix.SIG else u32) callconv(.c) void {
    parent_interrupted.store(true, .release);
}

fn closeFd(fd: posix.fd_t) void {
    if (comptime !posix_supported) return;
    _ = posix.system.close(fd);
}

fn setNonblocking(fd: posix.fd_t) void {
    if (comptime !posix_supported) return;
    const got = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    const flags: u32 = @intCast(@max(0, @as(isize, @intCast(got))));
    const nb: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    _ = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, flags | nb));
}

fn tryReapPosix(pid: posix.pid_t) ?union(enum) { exited: u32, signaled: u32 } {
    while (true) {
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        const rc = posix.system.wait4(pid, &status, @intCast(posix.W.NOHANG), null);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                const s: u32 = @bitCast(@as(i32, status));
                if (posix.W.IFEXITED(s)) return .{ .exited = posix.W.EXITSTATUS(s) };
                if (posix.W.IFSIGNALED(s)) return .{ .signaled = @intFromEnum(posix.W.TERMSIG(s)) };
                return .{ .exited = 1 };
            },
            .INTR => continue,
            else => return .{ .exited = 1 },
        }
    }
}

const PosixSlot = struct {
    pid: posix.pid_t,
    stdout_fd: ?posix.fd_t,
    stderr_fd: ?posix.fd_t,
    ev_fd: ?posix.fd_t,
    deadline_ns: ?u64,
    term_sent_ns: ?u64 = null,
    kill_sent_ns: ?u64 = null,
    reaped: bool = false,
    res: FileResult,

    fn pipesOpen(self: *const PosixSlot) bool {
        return self.stdout_fd != null or self.stderr_fd != null or self.ev_fd != null;
    }

    fn closePipes(self: *PosixSlot) void {
        if (self.stdout_fd) |fd| closeFd(fd);
        if (self.stderr_fd) |fd| closeFd(fd);
        if (self.ev_fd) |fd| closeFd(fd);
        self.stdout_fd = null;
        self.stderr_fd = null;
        self.ev_fd = null;
    }
};

fn buildWorkerArgv(
    gpa: Allocator,
    self_exe: []const u8,
    file: []const u8,
    opts: *const CliOpts,
    ev_flag_name: []const u8,
    ev_flag_val: []const u8,
) !std.ArrayList([]const u8) {
    var argv: std.ArrayList([]const u8) = .empty;
    errdefer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ self_exe, "test", "--worker", "--file", file, ev_flag_name, ev_flag_val });
    for (opts.filters.items) |f| {
        try argv.appendSlice(gpa, &.{ "--filter", f });
    }
    if (opts.fail_fast) try argv.append(gpa, "--fail-fast");
    if (opts.list_only) try argv.append(gpa, "--list");
    if (opts.trace) try argv.append(gpa, "--trace");
    if (opts.jit_native) try argv.append(gpa, "--jit-native");
    if (opts.lua_io_errors) try argv.append(gpa, "--lua-io-errors");
    if (opts.system_spec) |sys| try argv.appendSlice(gpa, &.{ "--system", sys });
    if (opts.record) {
        try argv.append(gpa, "--record");
        try argv.appendSlice(gpa, &.{ "--record-dir", opts.record_dir });
        if (opts.effect_log_limit_str) |lim| {
            try argv.appendSlice(gpa, &.{ "--effect-log-limit", lim });
        }
    }
    return argv;
}

fn pollSlotReapAndTimeout(s: *PosixSlot, now_u64: u64) void {
    // Always reap BEFORE judging timeout so a worker that already exited
    // before the deadline is never misclassified as timed out.
    if (!s.reaped) {
        if (tryReapPosix(s.pid)) |st| {
            s.reaped = true;
            switch (st) {
                .exited => |c| s.res.exit_code = c,
                .signaled => |sig| s.res.exit_signal = sig,
            }
        }
    }

    // Three-stage timeout escalation (only while worker is still alive):
    if (!s.reaped) {
        if (s.deadline_ns) |dl| {
            if (now_u64 >= dl) {
                if (s.term_sent_ns == null) {
                    // Stage 1: graceful SIGTERM to process group -> VM requestInterrupt()
                    const rc = posix.system.kill(-s.pid, .TERM);
                    if (posix.errno(rc) == .SRCH) {
                        // Exited between tryReapPosix and kill; reap if ready.
                        if (tryReapPosix(s.pid)) |st| {
                            s.reaped = true;
                            switch (st) {
                                .exited => |c| s.res.exit_code = c,
                                .signaled => |sig| s.res.exit_signal = sig,
                            }
                        }
                    } else {
                        s.term_sent_ns = now_u64;
                        s.res.timed_out = true;
                    }
                } else if (s.kill_sent_ns == null and now_u64 >= s.term_sent_ns.? + timeout_grace_ns) {
                    // Stage 3: hard SIGKILL after 2s grace window
                    _ = posix.system.kill(-s.pid, .KILL);
                    s.kill_sent_ns = now_u64;
                    s.res.hard_killed = true;
                }
            }
        }
    }
    if (s.kill_sent_ns) |kt| {
        if (now_u64 >= kt + drain_after_kill_ns) {
            s.closePipes();
        }
    }
}

fn runParentPosix(
    gpa: Allocator,
    io: Io,
    self_exe: []const u8,
    worker_env: *const std.process.Environ.Map,
    files: []const []u8,
    opts: *const CliOpts,
    totals: *Totals,
) !void {
    if (comptime !posix_supported) unreachable;

    parent_interrupted.store(false, .release);
    const sig_act: posix.Sigaction = .{
        .handler = .{ .handler = parentSigHandler },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var old_int: posix.Sigaction = undefined;
    var old_term: posix.Sigaction = undefined;
    posix.sigaction(.INT, &sig_act, &old_int);
    posix.sigaction(.TERM, &sig_act, &old_term);
    defer {
        posix.sigaction(.INT, &old_int, null);
        posix.sigaction(.TERM, &old_term, null);
    }

    const max_jobs = @max(1, @min(opts.jobs, files.len));
    var active: std.ArrayList(*PosixSlot) = .empty;
    defer {
        for (active.items) |s| {
            _ = posix.system.kill(-s.pid, .KILL);
            s.closePipes();
            s.res.deinit(gpa);
            gpa.destroy(s);
        }
        active.deinit(gpa);
    }

    var next_file: usize = 0;
    var stop_launching = false;
    var pfds: std.ArrayList(posix.pollfd) = .empty;
    defer pfds.deinit(gpa);
    const FdMap = struct { slot_idx: usize, kind: u8 };
    var fd_map: std.ArrayList(FdMap) = .empty;
    defer fd_map.deinit(gpa);
    var rbuf: [16 * 1024]u8 = undefined;

    while (next_file < files.len or active.items.len > 0) {
        if (parent_interrupted.load(.acquire)) {
            stop_launching = true;
            for (active.items) |s| {
                if (s.term_sent_ns == null) {
                    _ = posix.system.kill(-s.pid, .TERM);
                    s.term_sent_ns = @intCast(mahina.io.monotonicNs());
                }
            }
        }

        // Fill worker slots up to `max_jobs`.
        while (!stop_launching and next_file < files.len and active.items.len < max_jobs) {
            const file = files[next_file];
            next_file += 1;

            const ev_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |e| {
                var fr = FileResult{ .file = file };
                defer fr.deinit(gpa);
                fr.file_error = try std.fmt.allocPrint(gpa, "pipe2 failed: {s}", .{@errorName(e)});
                try renderFileResult(gpa, io, opts, &fr, totals);
                if (opts.fail_fast) stop_launching = true;
                continue;
            };
            // Allow ONLY the child's write end to cross execve.
            _ = posix.system.fcntl(ev_pipe[1], posix.F.SETFD, @as(usize, 0));
            setNonblocking(ev_pipe[0]);

            var fd_str_buf: [24]u8 = undefined;
            const fd_str = std.fmt.bufPrint(&fd_str_buf, "{d}", .{ev_pipe[1]}) catch unreachable;
            var argv = try buildWorkerArgv(gpa, self_exe, file, opts, "--event-fd", fd_str);
            defer argv.deinit(gpa);

            const spawn_res = std.process.spawn(io, .{
                .argv = argv.items,
                .exe = .{ .explicit = .{ .dir = Dir.cwd(), .path = self_exe } },
                .environ_map = worker_env,
                .stdin = .ignore,
                .stdout = .pipe,
                .stderr = .pipe,
                .pgid = 0,
            });
            closeFd(ev_pipe[1]);

            const child = spawn_res catch |e| {
                closeFd(ev_pipe[0]);
                var fr = FileResult{ .file = file };
                defer fr.deinit(gpa);
                fr.file_error = try std.fmt.allocPrint(gpa, "spawn failed: {s}", .{@errorName(e)});
                try renderFileResult(gpa, io, opts, &fr, totals);
                if (opts.fail_fast) stop_launching = true;
                continue;
            };

            const out_fd: ?posix.fd_t = if (child.stdout) |f| f.handle else null;
            const err_fd: ?posix.fd_t = if (child.stderr) |f| f.handle else null;
            if (out_fd) |fd| setNonblocking(fd);
            if (err_fd) |fd| setNonblocking(fd);

            const now_ns = mahina.io.monotonicNs();
            const dl: ?u64 = if (opts.timeout_secs > 0)
                @as(u64, @intCast(now_ns)) +| (opts.timeout_secs * std.time.ns_per_s)
            else
                null;

            const slot = try gpa.create(PosixSlot);
            slot.* = .{
                .pid = child.id.?,
                .stdout_fd = out_fd,
                .stderr_fd = err_fd,
                .ev_fd = ev_pipe[0],
                .deadline_ns = dl,
                .res = .{
                    .file = file,
                    .start_ns = now_ns,
                },
            };
            try active.append(gpa, slot);
        }

        if (active.items.len == 0) break;

        // Build pollfd array across all active workers.
        pfds.clearRetainingCapacity();
        fd_map.clearRetainingCapacity();
        for (active.items, 0..) |s, si| {
            if (s.ev_fd) |fd| {
                try pfds.append(gpa, .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 });
                try fd_map.append(gpa, .{ .slot_idx = si, .kind = 0 });
            }
            if (s.stdout_fd) |fd| {
                try pfds.append(gpa, .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 });
                try fd_map.append(gpa, .{ .slot_idx = si, .kind = 1 });
            }
            if (s.stderr_fd) |fd| {
                try pfds.append(gpa, .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 });
                try fd_map.append(gpa, .{ .slot_idx = si, .kind = 2 });
            }
        }

        const poll_ms: i32 = 25;
        if (pfds.items.len > 0) {
            _ = posix.poll(pfds.items, poll_ms) catch {};
        } else {
            _ = posix.poll(&.{}, 10) catch {};
        }

        // Drain readable pipes.
        for (pfds.items, fd_map.items) |pf, m| {
            if (pf.revents == 0) continue;
            const s = active.items[m.slot_idx];
            const fd_slot: *?posix.fd_t = switch (m.kind) {
                0 => &s.ev_fd,
                1 => &s.stdout_fd,
                else => &s.stderr_fd,
            };
            const fd = fd_slot.* orelse continue;
            while (true) {
                const rc = posix.system.read(fd, &rbuf, rbuf.len);
                switch (posix.errno(rc)) {
                    .SUCCESS => {
                        const got: usize = @intCast(rc);
                        if (got == 0) {
                            closeFd(fd);
                            fd_slot.* = null;
                            break;
                        }
                        switch (m.kind) {
                            0 => try s.res.ingestEventBytes(gpa, rbuf[0..got]),
                            1 => try s.res.stdout_buf.appendSlice(gpa, rbuf[0..got]),
                            else => try s.res.stderr_buf.appendSlice(gpa, rbuf[0..got]),
                        }
                    },
                    .AGAIN => break,
                    .INTR => continue,
                    else => {
                        closeFd(fd);
                        fd_slot.* = null;
                        break;
                    },
                }
            }
        }

        // Check deadlines (3-stage timeout) and reap finished workers.
        const now_u64: u64 = @intCast(mahina.io.monotonicNs());
        var idx: usize = 0;
        while (idx < active.items.len) {
            const s = active.items[idx];

            pollSlotReapAndTimeout(s, now_u64);

            if (s.reaped and !s.pipesOpen()) {
                s.res.end_ns = mahina.io.monotonicNs();
                try renderFileResult(gpa, io, opts, &s.res, totals);
                if (opts.fail_fast and s.res.isFileFailure()) {
                    stop_launching = true;
                }
                s.res.deinit(gpa);
                gpa.destroy(s);
                _ = active.orderedRemove(idx);
            } else {
                idx += 1;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Parent runner — Windows (Job Object + cancel pipe + event handle)
// ---------------------------------------------------------------------------

const win32 = if (builtin.os.tag == .windows) struct {
    const w = std.os.windows;
    const HANDLE = w.HANDLE;
    const DWORD = w.DWORD;
    const BOOL = w.BOOL;
    const ULONG = u32;
    const SIZE_T = usize;
    const STD_INPUT_HANDLE: DWORD = @bitCast(@as(i32, -10));
    const HANDLE_FLAG_INHERIT: DWORD = 0x00000001;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x00002000;
    const JobObjectExtendedLimitInformation: c_int = 9;

    const SECURITY_ATTRIBUTES = extern struct {
        nLength: DWORD,
        lpSecurityDescriptor: ?*anyopaque,
        bInheritHandle: BOOL,
    };

    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: DWORD = 0,
        MinimumWorkingSetSize: SIZE_T = 0,
        MaximumWorkingSetSize: SIZE_T = 0,
        ActiveProcessLimit: DWORD = 0,
        Affinity: usize = 0,
        PriorityClass: DWORD = 0,
        SchedulingClass: DWORD = 0,
    };

    const IO_COUNTERS = extern struct {
        ReadOperationCount: u64 = 0,
        WriteOperationCount: u64 = 0,
        OtherOperationCount: u64 = 0,
        ReadTransferCount: u64 = 0,
        WriteTransferCount: u64 = 0,
        OtherTransferCount: u64 = 0,
    };

    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
        IoInfo: IO_COUNTERS = .{},
        ProcessMemoryLimit: SIZE_T = 0,
        JobMemoryLimit: SIZE_T = 0,
        PeakProcessMemoryUsed: SIZE_T = 0,
        PeakJobMemoryUsed: SIZE_T = 0,
    };

    extern "kernel32" fn CreatePipe(
        hReadPipe: *HANDLE,
        hWritePipe: *HANDLE,
        lpPipeAttributes: ?*SECURITY_ATTRIBUTES,
        nSize: DWORD,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn SetHandleInformation(hObject: HANDLE, dwMask: DWORD, dwFlags: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadFile(hFile: HANDLE, lpBuffer: [*]u8, nNumberOfBytesToRead: DWORD, lpNumberOfBytesRead: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(hFile: HANDLE, lpBuffer: [*]const u8, nNumberOfBytesToWrite: DWORD, lpNumberOfBytesWritten: *DWORD, lpOverlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn GetStdHandle(nStdHandle: DWORD) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*SECURITY_ATTRIBUTES, lpName: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(hJob: HANDLE, JobObjectInformationClass: c_int, lpJobObjectInformation: *const anyopaque, cbJobObjectInformationLength: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateJobObject(hJob: HANDLE, uExitCode: u32) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *DWORD) callconv(.winapi) BOOL;
} else struct {};

fn runParentWindows(
    gpa: Allocator,
    io: Io,
    self_exe: []const u8,
    worker_env: *const std.process.Environ.Map,
    files: []const []u8,
    opts: *const CliOpts,
    totals: *Totals,
) !void {
    if (comptime builtin.os.tag != .windows) unreachable;

    const DrainArg = struct {
        gpa: Allocator,
        handle: win32.HANDLE,
        buf: *std.ArrayList(u8),
        fn run(arg: @This()) void {
            var tmp: [8192]u8 = undefined;
            while (true) {
                var got: win32.DWORD = 0;
                const ok = win32.ReadFile(arg.handle, &tmp, tmp.len, &got, null);
                if (ok == .FALSE or got == 0) break;
                arg.buf.appendSlice(arg.gpa, tmp[0..got]) catch break;
            }
            _ = win32.CloseHandle(arg.handle);
        }
    };

    for (files) |file| {
        var res = FileResult{ .file = file, .start_ns = mahina.io.monotonicNs() };
        defer res.deinit(gpa);

        var sa: win32.SECURITY_ATTRIBUTES = .{
            .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
            .lpSecurityDescriptor = null,
            .bInheritHandle = .TRUE,
        };
        var ev_r: win32.HANDLE = undefined;
        var ev_w: win32.HANDLE = undefined;
        if (win32.CreatePipe(&ev_r, &ev_w, &sa, 0) == .FALSE) {
            res.file_error = try gpa.dupe(u8, "CreatePipe failed");
            res.end_ns = mahina.io.monotonicNs();
            try renderFileResult(gpa, io, opts, &res, totals);
            if (opts.fail_fast) break;
            continue;
        }
        _ = win32.SetHandleInformation(ev_r, win32.HANDLE_FLAG_INHERIT, 0);

        var hbuf: [32]u8 = undefined;
        const hstr = std.fmt.bufPrint(&hbuf, "{d}", .{@intFromPtr(ev_w)}) catch unreachable;
        var argv = try buildWorkerArgv(gpa, self_exe, file, opts, "--event-handle", hstr);
        defer argv.deinit(gpa);

        var child = std.process.spawn(io, .{
            .argv = argv.items,
            .exe = .{ .explicit = .{ .dir = Dir.cwd(), .path = self_exe } },
            .environ_map = worker_env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |e| {
            _ = win32.CloseHandle(ev_r);
            _ = win32.CloseHandle(ev_w);
            res.file_error = try std.fmt.allocPrint(gpa, "spawn failed: {s}", .{@errorName(e)});
            res.end_ns = mahina.io.monotonicNs();
            try renderFileResult(gpa, io, opts, &res, totals);
            if (opts.fail_fast) break;
            continue;
        };
        _ = win32.CloseHandle(ev_w);

        const job = win32.CreateJobObjectW(null, null);
        if (job) |jh| {
            var info: win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
            info.BasicLimitInformation.LimitFlags = win32.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            _ = win32.SetInformationJobObject(jh, win32.JobObjectExtendedLimitInformation, &info, @sizeOf(win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
            if (child.id) |ph| _ = win32.AssignProcessToJobObject(jh, ph);
        }
        defer if (job) |jh| {
            _ = win32.CloseHandle(jh);
        };

        var ev_raw: std.ArrayList(u8) = .empty;
        defer ev_raw.deinit(gpa);
        const t_ev = try std.Thread.spawn(.{}, DrainArg.run, .{DrainArg{ .gpa = gpa, .handle = ev_r, .buf = &ev_raw }});
        const t_out = if (child.stdout) |f| try std.Thread.spawn(.{}, DrainArg.run, .{DrainArg{ .gpa = gpa, .handle = f.handle, .buf = &res.stdout_buf }}) else null;
        const t_err = if (child.stderr) |f| try std.Thread.spawn(.{}, DrainArg.run, .{DrainArg{ .gpa = gpa, .handle = f.handle, .buf = &res.stderr_buf }}) else null;

        // Wait with three-stage timeout: close stdin (cancel) -> 2s grace -> TerminateJobObject.
        const proc_h = child.id.?;
        const wait_ms: win32.DWORD = if (opts.timeout_secs > 0)
            @intCast(@min(opts.timeout_secs * 1000, std.math.maxInt(win32.DWORD) - 1))
        else
            0xFFFF_FFFF;
        const wres = win32.WaitForSingleObject(proc_h, wait_ms);
        if (wres != 0) {
            // Stage 1: close stdin pipe -> wakes worker's cancel watcher -> requestInterrupt()
            if (child.stdin) |f| {
                _ = win32.CloseHandle(f.handle);
                child.stdin = null;
            }
            res.timed_out = true;
            // Stage 2: 2s grace window
            if (win32.WaitForSingleObject(proc_h, 2000) != 0) {
                // Stage 3: hard kill Job Object
                res.hard_killed = true;
                if (job) |jh| _ = win32.TerminateJobObject(jh, 1);
                _ = win32.WaitForSingleObject(proc_h, 1000);
            }
        }
        if (child.stdin) |f| _ = win32.CloseHandle(f.handle);

        var code: win32.DWORD = 1;
        _ = win32.GetExitCodeProcess(proc_h, &code);
        res.exit_code = code;
        _ = win32.CloseHandle(proc_h);

        t_ev.join();
        if (t_out) |t| t.join();
        if (t_err) |t| t.join();

        try res.ingestEventBytes(gpa, ev_raw.items);
        res.end_ns = mahina.io.monotonicNs();
        try renderFileResult(gpa, io, opts, &res, totals);
        if (opts.fail_fast and res.isFileFailure()) break;
    }
}

// ---------------------------------------------------------------------------
// CLI entry point (`mahina test ...`)
// ---------------------------------------------------------------------------

pub fn main(
    gpa: Allocator,
    thread_gpa: Allocator,
    io: Io,
    env_map: *std.process.Environ.Map,
    it: anytype,
) u8 {
    var opts = CliOpts{};
    defer opts.deinit(gpa);

    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            mahina.io.print("{s}", .{usage});
            return 0;
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--filter")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina test: error: {s} requires a substring\n", .{arg});
                return 2;
            };
            opts.filters.append(gpa, val) catch return 1;
        } else if (std.mem.eql(u8, arg, "-j") or std.mem.eql(u8, arg, "--jobs")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina test: error: {s} requires a positive integer\n", .{arg});
                return 2;
            };
            const n = std.fmt.parseUnsigned(usize, val, 10) catch {
                mahina.io.eprint("mahina test: error: invalid --jobs '{s}'\n", .{val});
                return 2;
            };
            if (n == 0) {
                mahina.io.eprint("mahina test: error: --jobs must be >= 1\n", .{});
                return 2;
            }
            opts.jobs = n;
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina test: error: --timeout requires seconds (integer >= 0)\n", .{});
                return 2;
            };
            opts.timeout_secs = std.fmt.parseUnsigned(u64, val, 10) catch {
                mahina.io.eprint("mahina test: error: invalid --timeout '{s}'\n", .{val});
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "-x") or std.mem.eql(u8, arg, "--fail-fast")) {
            opts.fail_fast = true;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--list")) {
            opts.list_only = true;
        } else if (std.mem.eql(u8, arg, "--format")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina test: error: --format requires 'text' or 'json'\n", .{});
                return 2;
            };
            if (std.mem.eql(u8, val, "text")) {
                opts.format = .text;
            } else if (std.mem.eql(u8, val, "json")) {
                opts.format = .json;
            } else {
                mahina.io.eprint("mahina test: error: unknown --format '{s}' (expected 'text' or 'json')\n", .{val});
                return 2;
            }
        } else if (std.mem.eql(u8, arg, "--trace")) {
            opts.trace = true;
        } else if (std.mem.eql(u8, arg, "--jit-native")) {
            opts.jit_native = true;
            opts.trace = true;
        } else if (std.mem.eql(u8, arg, "--lua-io-errors")) {
            opts.lua_io_errors = true;
        } else if (std.mem.eql(u8, arg, "--system")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina test: error: --system requires a group list\n", .{});
                return 2;
            };
            opts.system_groups = mahina.system.Groups.parse(val) orelse {
                mahina.io.eprint("mahina test: error: invalid --system '{s}'\n", .{val});
                return 2;
            };
            opts.system_spec = val;
        } else if (std.mem.eql(u8, arg, "--record")) {
            opts.record = true;
        } else if (std.mem.eql(u8, arg, "--record-dir")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina test: error: --record-dir requires a path\n", .{});
                return 2;
            };
            opts.record_dir = val;
        } else if (std.mem.eql(u8, arg, "--effect-log-limit")) {
            const val = it.next() orelse {
                mahina.io.eprint("mahina test: error: --effect-log-limit requires a byte count\n", .{});
                return 2;
            };
            opts.effect_log_limit = std.fmt.parseUnsigned(usize, val, 10) catch {
                mahina.io.eprint("mahina test: error: invalid --effect-log-limit '{s}'\n", .{val});
                return 2;
            };
            opts.effect_log_limit_str = val;
        } else if (std.mem.eql(u8, arg, "--worker")) {
            opts.worker = true;
        } else if (std.mem.eql(u8, arg, "--event-fd")) {
            const val = it.next() orelse return 2;
            opts.event_fd = std.fmt.parseInt(i32, val, 10) catch return 2;
        } else if (std.mem.eql(u8, arg, "--event-handle")) {
            const val = it.next() orelse return 2;
            opts.event_handle = std.fmt.parseUnsigned(usize, val, 10) catch return 2;
        } else if (std.mem.eql(u8, arg, "--file")) {
            opts.worker_file = it.next() orelse return 2;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            mahina.io.eprint("mahina test: error: unknown option '{s}'\n{s}", .{ arg, usage });
            return 2;
        } else {
            opts.paths.append(gpa, arg) catch return 1;
        }
    }

    if (opts.worker) {
        return runWorker(gpa, thread_gpa, io, env_map, &opts);
    }

    if (opts.jobs == 0) {
        opts.jobs = @max(1, std.Thread.getCpuCount() catch 1);
    }

    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }

    const ok_disc = discoverFiles(gpa, io, Dir.cwd(), opts.paths.items, &files) catch |err| {
        mahina.io.eprint("mahina test: error: discovery failed: {s}\n", .{@errorName(err)});
        return 1;
    };
    if (!ok_disc) return 2;

    if (files.items.len == 0) {
        mahina.io.eprint("mahina test: no test files found\n", .{});
        return 1;
    }

    const self_exe = std.process.executablePathAlloc(io, gpa) catch |err| {
        mahina.io.eprint("mahina test: error: cannot locate mahina binary: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer gpa.free(self_exe);

    // Strip package registry tokens before spawning any worker child (doc 92 §8).
    // Fail closed on OOM rather than spawning with the unstripped environment.
    var worker_env = env_map.clone(gpa) catch |err| {
        mahina.io.eprint("mahina test: error: failed to prepare worker environment: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer worker_env.deinit();
    mahina.proc_host.stripHiddenPackageEnv(&worker_env);

    const wall_start = mahina.io.monotonicNs();
    var totals = Totals{};

    if (comptime posix_supported) {
        runParentPosix(gpa, io, self_exe, &worker_env, files.items, &opts, &totals) catch |err| {
            mahina.io.eprint("mahina test: error: runner failed: {s}\n", .{@errorName(err)});
            return 1;
        };
    } else if (comptime builtin.os.tag == .windows) {
        runParentWindows(gpa, io, self_exe, &worker_env, files.items, &opts, &totals) catch |err| {
            mahina.io.eprint("mahina test: error: runner failed: {s}\n", .{@errorName(err)});
            return 1;
        };
    } else {
        mahina.io.eprint("mahina test: unsupported platform\n", .{});
        return 1;
    }

    const wall_ns: u64 = @intCast(@max(0, mahina.io.monotonicNs() - wall_start));
    const wall_s = @as(f64, @floatFromInt(wall_ns)) / 1e9;

    if (opts.format == .json) {
        mahina.io.print(
            "{{\"event\":\"summary\",\"passed\":{d},\"failed\":{d},\"skipped\":{d},\"listed\":{d},\"files\":{d},\"crashed_files\":{d},\"duration_ns\":{d}}}\n",
            .{ totals.passed, totals.failed, totals.skipped, totals.listed, totals.files, totals.crashed_files, wall_ns },
        );
    } else if (!opts.list_only) {
        mahina.io.print(
            "\n{d} passed, {d} failed, {d} skipped ({d} {s} in {d:.2}s)\n",
            .{
                totals.passed,
                totals.failed + totals.crashed_files,
                totals.skipped,
                totals.files,
                if (totals.files == 1) "file" else "files",
                wall_s,
            },
        );
    }
    mahina.io.flush();

    if (totals.failed > 0 or totals.crashed_files > 0) return 1;
    if (opts.list_only) {
        return if (totals.listed > 0) 0 else 1;
    }
    if (totals.passed + totals.skipped == 0) {
        if (opts.format == .text) mahina.io.eprint("mahina test: 0 tests matched\n", .{});
        return 1;
    }
    return 0;
}

test "test_cli: filename discovery convention" {
    const testing = std.testing;
    try testing.expect(isTestFilename("foo_test.mah"));
    try testing.expect(isTestFilename("test_foo.mah"));
    try testing.expect(isTestFilename("test_hashgate.mah"));
    try testing.expect(!isTestFilename("foo.mah"));
    try testing.expect(!isTestFilename("foo_test.lua"));
    try testing.expect(!isTestFilename("test_foo.lua"));
    try testing.expect(!isTestFilename("test.mah"));
}

test "test_cli: saveWorkerRecording reports OOM via recording_error without dropping it" {
    if (comptime !posix_supported) return error.SkipZigTest;
    const testing = std.testing;
    const gpa = testing.allocator;

    const pipe_fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeFd(pipe_fds[0]);

    var vm = try mahina.interp.Vm.init(gpa);
    defer vm.deinit();

    var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    var pipe_sink = WorkerPipeSink{
        .gpa = failing.allocator(),
        .file = "oom_test.mah",
        .event_fd = pipe_fds[1],
        .event_handle = 0,
    };
    defer pipe_sink.deinit();

    const opts = CliOpts{ .record = true, .record_dir = ".mahina-test-recordings" };
    saveWorkerRecording(failing.allocator(), testing.io, &opts, "oom_test.mah", "print(1)\n", &vm, &pipe_sink, false);
    closeFd(pipe_fds[1]);

    var buf: [1024]u8 = undefined;
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(gpa);
    while (true) {
        const rc = posix.system.read(pipe_fds[0], &buf, buf.len);
        if (posix.errno(rc) != .SUCCESS or rc == 0) break;
        try acc.appendSlice(gpa, buf[0..@intCast(rc)]);
    }

    var res = FileResult{ .file = "oom_test.mah" };
    defer res.deinit(gpa);
    try res.ingestEventBytes(gpa, acc.items);
    try testing.expect(res.recording_dir == null);
    try testing.expect(res.recording_error != null);
    try testing.expectEqualStrings("OutOfMemory", res.recording_error.?);
}

test "test_cli: reap-before-timeout does not mark an already-exited worker as timed out" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const linux = std.os.linux;

    const pid_rc = linux.fork();
    try testing.expect(linux.errno(pid_rc) == .SUCCESS);
    if (pid_rc == 0) {
        linux.exit(0);
    }
    const child_pid: posix.pid_t = @intCast(pid_rc);

    // Wait until the child has transitioned to zombie without reaping it (WNOWAIT),
    // so we deterministically reproduce "exited 0, not yet reaped, deadline passed".
    var siginfo: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    const P_PID: u32 = 1;
    const WEXITED: u32 = 4;
    const WNOWAIT: u32 = 0x01000000;
    const wait_rc = linux.syscall5(
        .waitid,
        P_PID,
        @as(usize, @intCast(child_pid)),
        @intFromPtr(&siginfo),
        WEXITED | WNOWAIT,
        0,
    );
    try testing.expect(linux.errno(wait_rc) == .SUCCESS);

    var slot = PosixSlot{
        .pid = child_pid,
        .ev_fd = null,
        .stdout_fd = null,
        .stderr_fd = null,
        .deadline_ns = 1, // already expired relative to now_u64
        .res = .{ .file = "fast_test.mah" },
    };
    defer slot.res.deinit(testing.allocator);

    pollSlotReapAndTimeout(&slot, 1_000_000);
    try testing.expect(slot.reaped);
    try testing.expectEqual(@as(?u32, 0), slot.res.exit_code);
    try testing.expect(!slot.res.timed_out);
    try testing.expect(!slot.res.hard_killed);
    try testing.expect(!slot.res.isFileFailure());
}
