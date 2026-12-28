//! The `proc` library (doc 75, doc 95): run other programs and get what they did.
//!
//! `proc.run({argv..., cwd=, env=, stdin=, stdout=, stderr=, max_bytes=,
//! timeout=, check=})` runs one program; `proc.pipe({{argv...}, {argv...},
//! ...options})` runs a pipeline with the same options for the whole of it.
//! `proc.spawn(...)` and `proc.spawn_pipe(...)` start background jobs managed
//! by `AioHost`'s single lazy multiplexer thread and returned as awaitable job
//! handles (`await job`, Lua `job:wait()`, O(1) `job:poll()`, `job:kill()`,
//! `await aio.any(list [, timeout])`).
//!
//! Record/replay (doc 75 §5, doc 95 §7): `proc.run`/`proc.pipe` log `proc_run`;
//! `proc.spawn`/`proc.spawn_pipe` log `proc_spawn` at start, settle through
//! `aio_complete`/`aio_result` (reusing `proc_run`'s binary encoding), log
//! `proc_kill` on `job:kill()`, and log `aio_poll` on `job:poll()`. Worst-case
//! capture bytes are reserved in `Vm.effect_log_reserved` before spawning and
//! refunded right before logging the actual settlement bytes.

const std = @import("std");
const value = @import("../value.zig");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const system = @import("../system.zig");
const effectlog = @import("../effectlog.zig");
const table = @import("../table.zig");
const io = @import("io.zig");
const base = @import("base.zig");
const stdaio = @import("aio.zig");
const Bytes = @import("../bytes_obj.zig").Bytes;

const Value = value.Value;
const Vm = interp.Vm;
const Table = table.Table;

inline fn asTable(v: Value) ?*Table {
    if (v.isHeap() and v.heapType() == .table) return Table.fromHeader(v.asHeap());
    return null;
}

/// What `max_bytes` is when the call does not say (doc 75 §3.1).
pub const default_max_bytes: usize = 64 * 1024;

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

// ---------------------------------------------------------------------------
// The call's options
// ---------------------------------------------------------------------------

const Options = struct {
    /// The programs in order; each slice is owned (`gpa`).
    stages: std.ArrayList([]const []const u8) = .empty,
    env: std.ArrayList(system.ProcEnvPair) = .empty,
    has_env: bool = false,
    cwd: ?[]const u8 = null,
    stdin: system.ProcStdin = .empty,
    stdout: system.ProcOut = .capture,
    stderr: system.ProcOut = .capture,
    max_bytes: usize = default_max_bytes,
    timeout_s: ?f64 = null,
    check: bool = true,

    fn deinit(self: *Options, gpa: std.mem.Allocator) void {
        for (self.stages.items) |argv| gpa.free(argv);
        self.stages.deinit(gpa);
        self.env.deinit(gpa);
    }

    fn request(self: *const Options) system.ProcRequest {
        return .{
            .stages = self.stages.items,
            .cwd = self.cwd,
            .env = if (self.has_env) self.env.items else null,
            .stdin = self.stdin,
            .stdout = self.stdout,
            .stderr = self.stderr,
            .max_bytes = self.max_bytes,
            .timeout_ns = if (self.timeout_s) |s| secondsToNs(s) else null,
        };
    }

    fn capturesStdout(self: *const Options) bool {
        return self.stdout == .capture;
    }

    fn capturesStderr(self: *const Options) bool {
        return self.stderr == .capture;
    }

    /// Whether a recording could replay this call (doc 75 §5, doc 95 §7):
    /// nothing the programs inherit, which only the terminal could hold.
    fn recordable(self: *const Options) bool {
        if (self.stdin == .inherit or self.stdout == .inherit or self.stderr == .inherit) return false;
        return true;
    }

    /// The program names, for messages; `buf` holds them.
    fn names(self: *const Options, buf: *[max_stages][]const u8) Names {
        for (self.stages.items, 0..) |argv, i| buf[i] = argv[0];
        return .{ .list = buf[0..self.stages.items.len], .timeout_s = self.timeout_s };
    }
};

fn secondsToNs(s: f64) u64 {
    const ns = s * 1e9;
    if (ns >= 18446744073709551615.0) return std.math.maxInt(u64);
    return @intFromFloat(ns);
}

fn optionError(vm: *Vm, comptime fmt: []const u8, args: anytype) anyerror {
    const msg = try std.fmt.allocPrint(vm.gpa, fmt, args);
    defer vm.gpa.free(msg);
    return vm.badArgReason(1, msg);
}

fn stringField(vm: *Vm, v: Value, name: []const u8) anyerror![]const u8 {
    return interp.strBytes(v) orelse optionError(vm, "'{s}' must be a string, got {s}", .{ name, v.typeName() });
}

fn outMode(vm: *Vm, v: Value, name: []const u8, comptime allow_merge: bool, allow_stream: bool, is_pipe: bool) anyerror!system.ProcOut {
    if (interp.strBytes(v)) |s| {
        if (std.mem.eql(u8, s, "capture")) return .capture;
        if (std.mem.eql(u8, s, "null")) return .discard;
        if (std.mem.eql(u8, s, "inherit")) return .inherit;
        if (allow_merge and std.mem.eql(u8, s, "merge")) return .merge;
        if (std.mem.eql(u8, s, "stream")) {
            if (allow_stream) return .stream;
            if (is_pipe and allow_merge) {
                return optionError(vm, "'stderr' = \"stream\" is not supported on pipelines; use stderr = \"merge\" with stdout = \"stream\" or capture per-stage stderr", .{});
            }
            return optionError(vm, "'{s}' = \"stream\" is only supported on proc.spawn{s}", .{
                name, if (!allow_merge) " and proc.spawn_pipe" else "",
            });
        }
        return optionError(vm, "'{s}' must be \"capture\", \"null\", \"inherit\"{s}, or {{file = path}}, got \"{s}\"", .{
            name, if (allow_merge) ", \"merge\"" else "", s,
        });
    }
    if (asTable(v)) |t| {
        var path: ?[]const u8 = null;
        var append = false;
        var ctrl = Value.nil();
        while (base.tableNext(t, ctrl)) |kv| {
            ctrl = kv.key;
            const k = interp.strBytes(kv.key) orelse
                return optionError(vm, "'{s}' table has unexpected key of type {s}", .{ name, kv.key.typeName() });
            if (std.mem.eql(u8, k, "file")) {
                const p = interp.strBytes(kv.val) orelse
                    return optionError(vm, "'{s}.file' must be a string, got {s}", .{ name, kv.val.typeName() });
                if (p.len == 0) return optionError(vm, "'{s}.file' must not be empty", .{name});
                if (std.mem.indexOfScalar(u8, p, 0) != null) return optionError(vm, "'{s}.file' contains a NUL byte", .{name});
                path = p;
            } else if (std.mem.eql(u8, k, "append")) {
                if (!kv.val.isBool()) return optionError(vm, "'{s}.append' must be a boolean, got {s}", .{ name, kv.val.typeName() });
                append = kv.val.asBool();
            } else {
                return optionError(vm, "unknown key '{s}' in '{s}'", .{ k, name });
            }
        }
        const p = path orelse return optionError(vm, "'{s}' table requires a 'file' path", .{name});
        return .{ .file = .{ .path = p, .append = append } };
    }
    return optionError(vm, "'{s}' must be a string or {{file = path}}, got {s}", .{ name, v.typeName() });
}

fn parseStdin(vm: *Vm, v: Value) anyerror!system.ProcStdin {
    if (interp.strBytes(v)) |s| return .{ .bytes = s };
    if (Bytes.asBytes(v)) |b| return .{ .bytes = b.bytes() };
    const t = asTable(v) orelse return optionError(vm, "'stdin' must be a string, bytes, {{file = path}} or {{inherit = true}}, got {s}", .{v.typeName()});
    const file = t.get(try vm.heap.internValue("file"));
    if (!file.isNil()) return .{ .file = try stringField(vm, file, "stdin.file") };
    const inherit = t.get(try vm.heap.internValue("inherit"));
    if (inherit.isBool() and inherit.asBool()) return .inherit;
    return optionError(vm, "'stdin' must be a string, bytes, {{file = path}} or {{inherit = true}}", .{});
}

fn parseEnv(vm: *Vm, o: *Options, v: Value) anyerror!void {
    const t = asTable(v) orelse return optionError(vm, "'env' must be a table of names to strings, got {s}", .{v.typeName()});
    o.has_env = true;
    var ctrl = Value.nil();
    while (base.tableNext(t, ctrl)) |kv| {
        ctrl = kv.key;
        const name = interp.strBytes(kv.key) orelse return optionError(vm, "'env' has a key that is not a string", .{});
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, '=') != null or std.mem.indexOfScalar(u8, name, 0) != null)
            return optionError(vm, "'env' has an invalid variable name '{s}'", .{name});
        const val = interp.strBytes(kv.val) orelse return optionError(vm, "'env.{s}' must be a string, got {s}", .{ name, kv.val.typeName() });
        if (std.mem.indexOfScalar(u8, val, 0) != null) return optionError(vm, "'env.{s}' contains a NUL byte", .{name});
        try o.env.append(vm.gpa, .{ .name = name, .value = val });
    }
}

/// The strings of `t[1..n]` as one stage's argv. `label` names it in errors.
fn parseArgv(vm: *Vm, o: *Options, t: *Table, label: []const u8, stage: ?i64) anyerror!void {
    const n = t.length();
    if (n < 1) {
        if (stage) |i| return optionError(vm, "stage {d} has no program: it needs the program name at [1]", .{i});
        return vm.badArgReason(1, "no program: the table needs the program name at [1]");
    }
    var ctrl = Value.nil();
    while (base.tableNext(t, ctrl)) |kv| {
        ctrl = kv.key;
        if (kv.key.isInt() and kv.key.asInt() >= 1 and kv.key.asInt() <= n) continue;
        if (stage != null) return optionError(vm, "stage {d} has an unexpected key; a stage is just its argv", .{stage.?});
    }
    const argv = try vm.gpa.alloc([]const u8, @intCast(n));
    errdefer vm.gpa.free(argv);
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        const a = interp.strBytes(t.getInt(i)) orelse return optionError(vm, "{s}[{d}] must be a string, got {s}", .{ label, i, t.getInt(i).typeName() });
        if (std.mem.indexOfScalar(u8, a, 0) != null) return optionError(vm, "{s}[{d}] contains a NUL byte", .{ label, i });
        argv[@intCast(i - 1)] = a;
    }
    try o.stages.append(vm.gpa, argv);
}

/// The options both calls share: every key of `t` outside its array part
/// `1..n`.
fn parseCommon(vm: *Vm, o: *Options, t: *Table, n: i64, is_spawn: bool, is_pipe: bool) anyerror!void {
    var ctrl = Value.nil();
    while (base.tableNext(t, ctrl)) |kv| {
        ctrl = kv.key;
        if (kv.key.isInt() and kv.key.asInt() >= 1 and kv.key.asInt() <= n) continue;
        const key = interp.strBytes(kv.key) orelse return optionError(vm, "unexpected key of type {s}", .{kv.key.typeName()});
        const v = kv.val;
        if (std.mem.eql(u8, key, "cwd")) {
            o.cwd = try stringField(vm, v, "cwd");
        } else if (std.mem.eql(u8, key, "env")) {
            try parseEnv(vm, o, v);
        } else if (std.mem.eql(u8, key, "stdin")) {
            o.stdin = try parseStdin(vm, v);
        } else if (std.mem.eql(u8, key, "stdout")) {
            o.stdout = try outMode(vm, v, "stdout", false, is_spawn, is_pipe);
        } else if (std.mem.eql(u8, key, "stderr")) {
            o.stderr = try outMode(vm, v, "stderr", true, is_spawn and !is_pipe, is_pipe);
        } else if (std.mem.eql(u8, key, "max_bytes")) {
            if (!v.isInt() or v.asInt() < 0) return optionError(vm, "'max_bytes' must be a non-negative integer", .{});
            o.max_bytes = @intCast(v.asInt());
        } else if (std.mem.eql(u8, key, "timeout")) {
            if (v.isBool() and !v.asBool()) {
                o.timeout_s = null;
            } else {
                const s: f64 = if (v.isInt()) @floatFromInt(v.asInt()) else if (v.isFloat()) v.asFloat() else
                    return optionError(vm, "'timeout' must be a number of seconds, or false", .{});
                if (!(s > 0) or !std.math.isFinite(s)) return optionError(vm, "'timeout' must be a positive number of seconds", .{});
                o.timeout_s = s;
            }
        } else if (std.mem.eql(u8, key, "check")) {
            if (!v.isBool()) return optionError(vm, "'check' must be a boolean", .{});
            o.check = v.asBool();
        } else {
            return optionError(vm, "unknown option '{s}'", .{key});
        }
    }
    if (o.stdout == .file and o.stderr == .file and std.mem.eql(u8, o.stdout.file.path, o.stderr.file.path)) {
        return optionError(vm, "stdout and stderr cannot redirect to the same file; use stderr = \"merge\" instead", .{});
    }
}

/// `proc.run` / `proc.spawn`'s table: one program's argv, plus options.
fn parseRun(vm: *Vm, args: []const Value, o: *Options, is_spawn: bool) anyerror!void {
    const t = (if (args.len >= 1) asTable(args[0]) else null) orelse
        return vm.badArg(1, "table", if (args.len >= 1) args[0] else null);
    try parseArgv(vm, o, t, "argv", null);
    try parseCommon(vm, o, t, t.length(), is_spawn, false);
}

/// `proc.pipe` / `proc.spawn_pipe`'s table: the stages' argv tables, plus options for the whole.
fn parsePipe(vm: *Vm, args: []const Value, o: *Options, is_spawn: bool) anyerror!void {
    const t = (if (args.len >= 1) asTable(args[0]) else null) orelse
        return vm.badArg(1, "table", if (args.len >= 1) args[0] else null);
    const n = t.length();
    if (n < 1) return vm.badArgReason(1, "no stages: the table needs a table of argv for each stage at [1]");
    if (n > max_stages) return optionError(vm, "a pipeline has at most {d} stages", .{max_stages});
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        const st = asTable(t.getInt(i)) orelse return optionError(vm, "stage {d} must be a table of strings, got {s}", .{ i, t.getInt(i).typeName() });
        var label_buf: [24]u8 = undefined;
        const label = std.fmt.bufPrint(&label_buf, "stage {d}", .{i}) catch "stage";
        try parseArgv(vm, o, st, label, i);
    }
    try parseCommon(vm, o, t, n, is_spawn, true);
}

// ---------------------------------------------------------------------------
// The log records (`proc_run` and `proc_spawn`)
// ---------------------------------------------------------------------------

const max_stages = system.proc_max_stages;

/// One stage as the record says, with slices into it.
const Stage = struct {
    signaled: bool,
    code: u32,
    signal: []const u8,
    stderr: []const u8,
};

/// A call whose programs ran, as the record says.
const Finished = struct {
    n: usize,
    timed_out: bool,
    truncated: bool,
    stdout_captured: bool,
    stderr_captured: bool,
    stdout: []const u8,
    stages: [max_stages]Stage,

    /// A stage whose exit is not a failure: it succeeded, or a stage that
    /// something downstream stopped reading from (`yes | head`) died of
    /// SIGPIPE.
    fn stageOk(self: *const Finished, i: usize) bool {
        const st = self.stages[i];
        if (!st.signaled) return st.code == 0;
        return i + 1 < self.n and std.mem.eql(u8, st.signal, "SIGPIPE");
    }

    /// The rightmost stage that failed, as `pipefail` reports it.
    fn failing(self: *const Finished) ?usize {
        var i = self.n;
        while (i > 0) {
            i -= 1;
            if (!self.stageOk(i)) return i;
        }
        return null;
    }

    fn ok(self: *const Finished) bool {
        return !self.timed_out and self.failing() == null;
    }
};

/// What a decoded `proc_run` / job-completion record is.
const Decoded = union(enum) {
    done: Finished,
    start_failed: struct { stage: usize, class: system.ErrorClass },
};

/// The most a `proc_run` / job-completion payload can need besides the streams.
fn recordOverhead(stages: usize) usize {
    return 1 + 1 + 1 + 4 + stages * (1 + 4 + 1 + 24 + 4);
}

/// The record's fields, or `EffectKindMismatch` for one this binary did not
/// write, or that is not about `stages` programs.
fn decode(rec: []const u8, stages: usize) !Decoded {
    var pos: usize = 0;
    const Rd = struct {
        rec: []const u8,
        pos: *usize,
        fn bytes(self: @This(), n: usize) ![]const u8 {
            if (self.rec.len - self.pos.* < n) return error.EffectKindMismatch;
            const s = self.rec[self.pos.*..][0..n];
            self.pos.* += n;
            return s;
        }
        fn u8le(self: @This()) !u8 {
            return (try self.bytes(1))[0];
        }
        fn u32le(self: @This()) !u32 {
            return std.mem.readInt(u32, (try self.bytes(4))[0..4], .little);
        }
    };
    const rd: Rd = .{ .rec = rec, .pos = &pos };
    const tag = try rd.u8le();
    if (tag == system.proc_tag_start_failed) {
        const stage = try rd.u8le();
        const class = std.enums.fromInt(system.ErrorClass, try rd.u8le()) orelse return error.EffectKindMismatch;
        if (pos != rec.len or stage >= stages) return error.EffectKindMismatch;
        return .{ .start_failed = .{ .stage = stage, .class = class } };
    }
    if (tag != system.proc_tag_done) return error.EffectKindMismatch;
    const n = try rd.u8le();
    if (n != stages) return error.EffectKindMismatch;
    const flags = try rd.u8le();
    const stdout = try rd.bytes(try rd.u32le());
    var f: Finished = .{
        .n = n,
        .timed_out = flags & system.proc_flag_timed_out != 0,
        .truncated = flags & system.proc_flag_truncated != 0,
        .stdout_captured = flags & system.proc_flag_stdout != 0,
        .stderr_captured = flags & system.proc_flag_stderr != 0,
        .stdout = stdout,
        .stages = undefined,
    };
    for (f.stages[0..n]) |*st| {
        const signaled = try rd.u8le();
        if (signaled > 1) return error.EffectKindMismatch;
        const code = try rd.u32le();
        const signal = try rd.bytes(try rd.u8le());
        const stderr = try rd.bytes(try rd.u32le());
        if ((signaled == 1) != (signal.len > 0)) return error.EffectKindMismatch;
        if (!std.unicode.utf8ValidateSlice(signal)) return error.EffectKindMismatch;
        st.* = .{ .signaled = signaled == 1, .code = code, .signal = signal, .stderr = stderr };
    }
    if (pos != rec.len) return error.EffectKindMismatch;
    return .{ .done = f };
}

/// Encode a `proc_spawn` success record (`tag = 0`, `u8 n`, `n * i32_le pids`).
fn encodeSpawnPids(gpa: std.mem.Allocator, pids: []const i32, list: *std.ArrayList(u8)) !void {
    try list.append(gpa, system.proc_tag_done);
    try list.append(gpa, @intCast(pids.len));
    for (pids) |p| {
        try list.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(i32, p)));
    }
}

const DecodedSpawn = union(enum) {
    pids: struct { buf: [max_stages]i32, n: usize },
    start_failed: struct { stage: usize, class: system.ErrorClass },
    no_async_host,
};

fn decodeSpawn(rec: []const u8, stages: usize) !DecodedSpawn {
    if (rec.len == 0) return error.EffectKindMismatch;
    if (rec[0] == system.proc_tag_no_async_host) {
        if (rec.len != 1) return error.EffectKindMismatch;
        return .no_async_host;
    }
    if (rec.len < 2) return error.EffectKindMismatch;
    if (rec[0] == system.proc_tag_start_failed) {
        if (rec.len != 3) return error.EffectKindMismatch;
        const stage = rec[1];
        const class = std.enums.fromInt(system.ErrorClass, rec[2]) orelse return error.EffectKindMismatch;
        if (stage >= stages) return error.EffectKindMismatch;
        return .{ .start_failed = .{ .stage = stage, .class = class } };
    }
    if (rec[0] != system.proc_tag_done) return error.EffectKindMismatch;
    const n: usize = rec[1];
    if (n != stages or rec.len != 2 + 4 * n) return error.EffectKindMismatch;
    var out: [max_stages]i32 = undefined;
    for (0..n) |i| {
        out[i] = std.mem.readInt(i32, rec[2 + 4 * i ..][0..4], .little);
    }
    return .{ .pids = .{ .buf = out, .n = n } };
}

// ---------------------------------------------------------------------------
// The result
// ---------------------------------------------------------------------------

fn put(vm: *Vm, t: *Table, comptime key: []const u8, v: Value) !void {
    try t.set(vm.gpa, try vm.heap.internValue(key), v);
}

/// How stage `i` ended and what it wrote to stderr, into `t`.
fn putStage(vm: *Vm, t: *Table, f: *const Finished, i: usize) !void {
    const st = f.stages[i];
    if (!st.signaled) try put(vm, t, "code", Value.int(st.code)) else try put(vm, t, "signal", try vm.heap.internValue(st.signal));
    if (f.stderr_captured) try put(vm, t, "stderr", try io.byteArray(vm, st.stderr));
}

/// A call's result. The table speaks for stage `focus` (a returned result:
/// the last stage; a raised failure: the failing one): its `code` or
/// `signal`, and for a single program its `stderr`. A timeout leaves out
/// `code` and `signal`: how the killed program ended is not the point.
/// A pipeline also lists its `stages`.
fn resultTable(vm: *Vm, f: *const Finished, focus: usize, pipeline: bool, root_stderr: bool) anyerror!*Table {
    const t = try vm.heap.newTableSized(8);
    if (!f.timed_out) {
        const st = f.stages[focus];
        if (!st.signaled) try put(vm, t, "code", Value.int(st.code)) else try put(vm, t, "signal", try vm.heap.internValue(st.signal));
    }
    if (f.stdout_captured) try put(vm, t, "stdout", try io.byteArray(vm, f.stdout));
    if (f.stderr_captured and root_stderr) try put(vm, t, "stderr", try io.byteArray(vm, f.stages[focus].stderr));
    try put(vm, t, "ok", Value.boolean(f.ok()));
    try put(vm, t, "truncated", Value.boolean(f.truncated));
    try put(vm, t, "timed_out", Value.boolean(f.timed_out));
    if (pipeline) {
        const list = try vm.heap.newTableSized(@intCast(f.n));
        for (0..f.n) |i| {
            const st = try vm.heap.newTableSized(3);
            try putStage(vm, st, f, i);
            try put(vm, st, "ok", Value.boolean(f.stageOk(i)));
            try list.set(vm.gpa, Value.int(@intCast(i + 1)), Value.heap(&st.header));
        }
        try put(vm, t, "stages", Value.heap(&list.header));
    }
    return t;
}

/// What a message about a call names: its programs, and its timeout.
const Names = struct {
    list: []const []const u8,
    timeout_s: ?f64,

    /// The programs' names, joined as a pipeline reads.
    fn joined(self: Names, vm: *Vm) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(vm.gpa);
        for (self.list, 0..) |name, i| {
            if (i > 0) try buf.appendSlice(vm.gpa, " | ");
            try buf.appendSlice(vm.gpa, name);
        }
        return buf.toOwnedSlice(vm.gpa);
    }
};

/// Build the failure error table (with `__tostring` returning `message`) for a
/// program or pipeline that exited non-zero, was signalled, or timed out.
fn buildFailureTable(vm: *Vm, names: Names, f: *const Finished, pipeline: bool) anyerror!*Table {
    const timed_out = f.timed_out;
    const focus = f.failing() orelse f.n - 1;
    const t = try resultTable(vm, f, focus, pipeline, true);
    const st = f.stages[focus];
    const program: []u8 = if (timed_out) try names.joined(vm) else try vm.gpa.dupe(u8, names.list[focus]);
    defer vm.gpa.free(program);
    const kind: []const u8, const message: []u8 = if (timed_out)
        .{ "timeout", try std.fmt.allocPrint(vm.gpa, "command '{s}' timed out after {d} seconds", .{ program, names.timeout_s orelse 0 }) }
    else if (st.signaled)
        .{ "signal", try std.fmt.allocPrint(vm.gpa, "command '{s}' was killed by {s}", .{ program, st.signal }) }
    else
        .{ "exit", try std.fmt.allocPrint(vm.gpa, "command '{s}' exited with status {d}", .{ program, st.code }) };
    defer vm.gpa.free(message);
    try put(vm, t, "kind", try vm.heap.internValue(kind));
    try put(vm, t, "program", try vm.heap.internValue(program));
    try put(vm, t, "message", try vm.heap.internValue(message));
    const meta = try vm.heap.newTableSized(1);
    const tostring = try vm.heap.newNativeFrom(interp.templateOf("proc.error_tostring"));
    try meta.set(vm.gpa, try vm.heap.internValue("__tostring"), Value.heap(&tostring.header));
    t.metatable = meta;
    return t;
}

/// Raise the failure of programs that ended badly (doc 75 §3.3).
fn raiseFailure(vm: *Vm, names: Names, f: *const Finished, pipeline: bool) anyerror {
    const t = try buildFailureTable(vm, names, f, pipeline);
    vm.pending_error = Value.heap(&t.header);
    return error.LuaError;
}

/// `__tostring` of a failure: its `message`.
fn errorToString(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const t = (if (args.len >= 1) asTable(args[0]) else null) orelse return vm.badArg(1, "table", if (args.len >= 1) args[0] else null);
    return t.get(try vm.heap.internValue("message"));
}

// ---------------------------------------------------------------------------
// proc.run and proc.pipe
// ---------------------------------------------------------------------------

fn worstCasePayload(o: *const Options) usize {
    const n = o.stages.items.len;
    var need: usize = recordOverhead(n);
    if (o.capturesStdout()) need +|= o.max_bytes;
    if (o.capturesStderr()) need +|= o.max_bytes *| n;
    return need;
}

/// Make room in the recording for this call's worst case before the programs
/// run (doc 75 §5.2): a result that would not fit cannot be refused after
/// they have already done their work.
fn reserveLog(vm: *Vm, o: *const Options) !void {
    const need = effectlog.entrySize(.{ .bytes = .{ .start = 0, .len = worstCasePayload(o) } });
    if (vm.effect_log_limit != 0 and vm.effect_log.encoded +| vm.effect_log_reserved +| need > vm.effect_log_limit) return error.EffectLogLimit;
}

/// The one body of both calls: ask the host (or the log), log the answer,
/// build the Lua result from the record.
fn execute(vm: *Vm, o: *const Options, pipeline: bool, out: []Value) anyerror!usize {
    // A recording is a promise to replay: refuse a call it could not, unless
    // a debug session takes it as a history barrier (doc 86 §6.2).
    var barrier: ?interp.Barrier = null;
    defer if (barrier) |b| b.end();
    if (vm.effect_mode != .off and !o.recordable()) barrier = try vm.beginBarrier();
    if (vm.effect_mode == .record) try reserveLog(vm, o);
    if (o.stdout == .inherit or o.stderr == .inherit) io.flushStandardStreams(vm);

    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(vm.gpa);
    const rec: []const u8 = blk: {
        if (vm.effect_mode == .replay) {
            switch (try interp.replayHost(vm, .proc_run)) {
                .bytes => |span| break :blk vm.effect_log.bytesOf(span),
                .fail, .value => return error.EffectKindMismatch,
            }
        }
        const result: system.ProcResult = if (vm.system) |sys|
            if (sys.vtable.proc) |run| run(sys.ctx, o.request()) else .{ .fail = .{ .class = .other } }
        else
            .{ .fail = .{ .class = .other } };
        switch (result) {
            .fail => |fail| try system.encodeProcFailure(vm.gpa, fail, &scratch),
            .done => |done| try system.encodeProcDone(vm.gpa, done, &scratch),
        }
        try interp.recordHostBytes(vm, .proc_run, scratch.items);
        break :blk scratch.items;
    };

    var name_buf: [max_stages][]const u8 = undefined;
    const names = o.names(&name_buf);
    switch (try decode(rec, o.stages.items.len)) {
        .start_failed => |sf| return startFailure(vm, names, sf.stage, sf.class),
        .done => |*f| {
            if (o.check and !f.ok()) return raiseFailure(vm, names, f, pipeline);
            const t = try resultTable(vm, f, f.n - 1, pipeline, !pipeline);
            return io.putResults(out, &.{Value.heap(&t.header)});
        },
    }
}

fn runN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    var o: Options = .{};
    defer o.deinit(vm.gpa);
    try parseRun(vm, args, &o, false);
    return execute(vm, &o, false, out);
}

fn pipeN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    var o: Options = .{};
    defer o.deinit(vm.gpa);
    try parsePipe(vm, args, &o, false);
    return execute(vm, &o, true, out);
}

/// A program that could not be started raises whatever `check` says.
fn startFailure(vm: *Vm, names: Names, stage: usize, class: system.ErrorClass) anyerror {
    if (class == .same_output_file) {
        return vm.raiseLocatedError("stdout and stderr cannot redirect to the same file; use stderr = \"merge\" instead", 1);
    }
    const msg = try std.fmt.allocPrint(vm.gpa, "cannot run '{s}': {s}", .{ names.list[stage], class.text() });
    defer vm.gpa.free(msg);
    return vm.raiseLocatedError(msg, 1);
}

// ---------------------------------------------------------------------------
// proc.spawn & proc.spawn_pipe: async background jobs (doc 95 §2, §3.1, §7)
// ---------------------------------------------------------------------------

/// Worst-case future bytes for a background job's `aio_complete` + `aio_result`
/// log entries, reserved at spawn and refunded right before logging settlement.
fn jobReserveBytes(o: *const Options) usize {
    const complete_sz = effectlog.entrySize(.{ .value = Value.int(0) });
    const result_sz = effectlog.entrySize(.{ .bytes = .{ .start = 0, .len = worstCasePayload(o) } });
    return complete_sz +| result_sz;
}

fn noAsyncHostError(vm: *Vm, pipeline: bool) anyerror {
    return vm.raiseLocatedError(
        if (pipeline) "proc.spawn_pipe: this host runs no asynchronous operations" else "proc.spawn: this host runs no asynchronous operations",
        1,
    );
}

/// Peek whether the next recorded effect is a `proc_spawn` "no async host"
/// marker without advancing the cursor, so a `StackOverflow` during
/// `registerOp` on a real host never consumes a later `proc_spawn` entry.
fn nextEffectIsNoAsyncHost(vm: *const Vm) bool {
    if (vm.effect_cursor < vm.effect_log.base or vm.effect_cursor >= vm.effect_log.len()) return false;
    const e = vm.effect_log.at(vm.effect_cursor);
    if (e.kind != .proc_spawn) return false;
    const span = switch (e.result) {
        .bytes => |s| s,
        else => return false,
    };
    const b = vm.effect_log.bytesOf(span);
    return b.len == 1 and b[0] == system.proc_tag_no_async_host;
}

/// Shared body for `proc.spawn` (single stage) and `proc.spawn_pipe` (pipeline).
/// Defaults `stdout` and `stderr` to `"capture"` (Q4b); backed by `AioHost`'s
/// single lazy multiplexer thread and `task.pending(false)` awaitables.
fn spawnCommon(vm: *Vm, args: []const Value, pipeline: bool, out: []Value) anyerror!usize {
    var o: Options = .{ .stdout = .capture, .stderr = .capture };
    defer o.deinit(vm.gpa);
    if (pipeline) try parsePipe(vm, args, &o, true) else try parseRun(vm, args, &o, true);

    var barrier: ?interp.Barrier = null;
    defer if (barrier) |b| b.end();
    if (vm.effect_mode != .off and !o.recordable()) barrier = try vm.beginBarrier();

    const replay = vm.effect_mode == .replay;
    if (replay) {
        if (nextEffectIsNoAsyncHost(vm)) {
            _ = try interp.replayHost(vm, .proc_spawn);
            return noAsyncHostError(vm, pipeline);
        }
    } else if (vm.aio == null or vm.aio.?.vtable.procSpawn == null) {
        try interp.recordHostBytes(vm, .proc_spawn, &.{system.proc_tag_no_async_host});
        return noAsyncHostError(vm, pipeline);
    }

    const n = o.stages.items.len;
    const reserve_need: usize = if (vm.effect_mode == .record) jobReserveBytes(&o) else 0;
    if (vm.effect_mode == .record and vm.effect_log_limit != 0) {
        const spawn_entry_sz = effectlog.entrySize(.{ .bytes = .{ .start = 0, .len = 2 + 4 * n } });
        if (vm.effect_log.encoded +| vm.effect_log_reserved +| spawn_entry_sz +| reserve_need > vm.effect_log_limit) {
            return error.EffectLogLimit;
        }
    }

    if (!replay and (o.stdout == .inherit or o.stderr == .inherit)) io.flushStandardStreams(vm);

    var name_buf: [max_stages][]const u8 = undefined;
    const names = o.names(&name_buf);

    // M2: Register the op and allocate ALL VM/Lua objects BEFORE spawning any
    // OS child. If `task.pending` fails (e.g. StackOverflow) or any allocation
    // OOMs, no OS process is started and no `aio_ops` entry leaks.
    const op_handle = try stdaio.registerOp(vm, .proc_job, false, Value.nil(), reserve_need);
    var committed = false;
    errdefer if (!committed) {
        stdaio.abortUnstarted(vm, op_handle.id) catch {};
    };

    // M3: Immutable private metadata record stored in `Vm.aio_ops[id][3]` and
    // in the protected metatable `t.metatable[JOB_META]` (`__metatable = "job"`).
    // Layout: [1]=id, [2]=pending, [3]=program, [4]=check, [5]=timeout,
    // [6]=pipeline, [7]=meta_progs_t (if pipeline), [8]=st_tbl (if stream).
    const meta_rec = try vm.heap.newTableSized(8);
    try op_handle.rec.set(vm.gpa, Value.int(3), Value.heap(&meta_rec.header));
    const prog0_v = try vm.heap.internValue(names.list[0]);
    try meta_rec.set(vm.gpa, Value.int(1), Value.int(@intCast(op_handle.id)));
    try meta_rec.set(vm.gpa, Value.int(2), op_handle.pending);
    try meta_rec.set(vm.gpa, Value.int(3), prog0_v);
    try meta_rec.set(vm.gpa, Value.int(4), Value.boolean(o.check));
    if (o.timeout_s) |secs| try meta_rec.set(vm.gpa, Value.int(5), Value.float(secs));
    if (pipeline) try meta_rec.set(vm.gpa, Value.int(6), Value.boolean(true));

    // Public job handle table (user-visible; mutating its fields never affects
    // settlement or host methods).
    const t = try vm.heap.newTableSized(if (pipeline) 9 else 6);
    try put(vm, t, "id", Value.int(@intCast(op_handle.id)));
    try put(vm, t, "pid", Value.int(0));
    try put(vm, t, "program", prog0_v);
    try put(vm, t, "check", Value.boolean(o.check));
    if (o.timeout_s) |secs| try put(vm, t, "timeout", Value.float(secs));
    var pids_t_opt: ?*Table = null;
    if (pipeline) {
        try put(vm, t, "pipeline", Value.boolean(true));
        const pids_t = try vm.heap.newTableSized(@intCast(n));
        const progs_t = try vm.heap.newTableSized(@intCast(n));
        const meta_progs_t = try vm.heap.newTableSized(@intCast(n));
        for (names.list, 0..) |prog, i| {
            const pv = try vm.heap.internValue(prog);
            try pids_t.set(vm.gpa, Value.int(@intCast(i + 1)), Value.int(0));
            try progs_t.set(vm.gpa, Value.int(@intCast(i + 1)), pv);
            try meta_progs_t.set(vm.gpa, Value.int(@intCast(i + 1)), pv);
        }
        try meta_rec.set(vm.gpa, Value.int(7), Value.heap(&meta_progs_t.header));
        try put(vm, t, "pids", Value.heap(&pids_t.header));
        try put(vm, t, "programs", Value.heap(&progs_t.header));
        pids_t_opt = pids_t;
    }
    // Private `[TASK]` link so `await job` and `aio.any` unwrap it directly.
    try t.set(vm.gpa, try vm.taskFn(.task_key), op_handle.pending);
    // Private stream state table in `meta_rec[8]` for `stdout`/`stderr = "stream"` (doc 95 §3.3):
    // [1]=out_enabled, [2]=err_enabled, [3]=out_eof, [4]=err_eof,
    // [5]=out_read_id, [6]=out_read_pending, [7]=err_read_id, [8]=err_read_pending.
    if (o.stdout == .stream or o.stderr == .stream) {
        const st_tbl = try vm.heap.newTableSized(8);
        try st_tbl.set(vm.gpa, Value.int(1), Value.boolean(o.stdout == .stream));
        try st_tbl.set(vm.gpa, Value.int(2), Value.boolean(o.stderr == .stream));
        try st_tbl.set(vm.gpa, Value.int(3), Value.boolean(o.stdout != .stream));
        try st_tbl.set(vm.gpa, Value.int(4), Value.boolean(o.stderr != .stream));
        try meta_rec.set(vm.gpa, Value.int(8), Value.heap(&st_tbl.header));
    }

    const methods = try vm.heap.newTableSized(7);
    // `job:wait` is the compiled Lua closure `task.job_wait` (yieldable across
    // plain functions and pcall inside async tasks, doc 95 §2).
    try methods.set(vm.gpa, try vm.heap.internValue("wait"), try vm.taskFn(.job_wait));
    inline for (.{
        .{ "poll", "proc.job_poll" },
        .{ "kill", "proc.job_kill" },
        .{ "read_stdout", "proc.job_read_stdout" },
        .{ "read_stderr", "proc.job_read_stderr" },
        .{ "close_stdout", "proc.job_close_stdout" },
        .{ "close_stderr", "proc.job_close_stderr" },
    }) |m| {
        const f = try vm.heap.newNativeFrom(interp.templateOf(m[1]));
        try methods.set(vm.gpa, try vm.heap.internValue(m[0]), Value.heap(&f.header));
    }
    const meta = try vm.heap.newTableSized(3);
    try meta.set(vm.gpa, try vm.heap.internValue("__index"), Value.heap(&methods.header));
    try meta.set(vm.gpa, try vm.heap.internValue("__metatable"), try vm.heap.internValue("job"));
    try meta.set(vm.gpa, try vm.taskFn(.job_meta_key), Value.heap(&meta_rec.header));
    t.metatable = meta;

    var pid_buf: [max_stages]i32 = undefined;
    if (replay) {
        const rec = switch (try interp.replayHost(vm, .proc_spawn)) {
            .bytes => |span| vm.effect_log.bytesOf(span),
            .fail, .value => return error.EffectKindMismatch,
        };
        switch (try decodeSpawn(rec, n)) {
            .no_async_host => {
                try stdaio.abortUnstarted(vm, op_handle.id);
                committed = true;
                return noAsyncHostError(vm, pipeline);
            },
            .start_failed => |sf| {
                try stdaio.abortUnstarted(vm, op_handle.id);
                committed = true;
                return startFailure(vm, names, sf.stage, sf.class);
            },
            .pids => |ps| {
                pid_buf = ps.buf;
                committed = true;
            },
        }
    } else {
        const host = vm.aio.?;
        const spawn_fn = host.vtable.procSpawn.?;
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(vm.gpa);
        try scratch.ensureTotalCapacity(vm.gpa, 2 + 4 * n);
        switch (spawn_fn(host.ctx, op_handle.id, o.request())) {
            .fail => |f| {
                try stdaio.abortUnstarted(vm, op_handle.id);
                committed = true;
                try system.encodeProcFailure(vm.gpa, f, &scratch);
                try interp.recordHostBytes(vm, .proc_spawn, scratch.items);
                return startFailure(vm, names, f.stage, f.class);
            },
            .job => |j| {
                committed = true;
                for (0..n) |i| {
                    pid_buf[i] = if (i < j.pids.len) j.pids[i] else j.pid + @as(i32, @intCast(i));
                }
                try encodeSpawnPids(vm.gpa, pid_buf[0..n], &scratch);
                try interp.recordHostBytes(vm, .proc_spawn, scratch.items);
            },
        }
    }

    try put(vm, t, "pid", Value.int(pid_buf[0]));
    if (pids_t_opt) |pids_t| {
        for (0..n) |i| {
            try pids_t.set(vm.gpa, Value.int(@intCast(i + 1)), Value.int(pid_buf[i]));
        }
    }
    return io.putResults(out, &.{Value.heap(&t.header)});
}

fn spawnN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return spawnCommon(vmOf(ctx), args, false, out);
}

fn spawnPipeN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return spawnCommon(vmOf(ctx), args, true, out);
}

/// The immutable job metadata extracted from `meta_rec`.
const JobRef = struct {
    id: system.AsyncHost.OpId,
    meta: *Table,
    pending: *Table,
    program: []const u8,
    programs: [max_stages][]const u8 = undefined,
    stage_count: usize = 1,
    pipeline: bool = false,
    check: bool,
    timeout_s: ?f64,
};

fn jobRefFromMeta(vm: *Vm, meta_rec: *Table) anyerror!JobRef {
    const id = meta_rec.getInt(1);
    const pending = asTable(meta_rec.getInt(2));
    const program = interp.strBytes(meta_rec.getInt(3));
    const check = meta_rec.getInt(4);
    if (!id.isInt() or id.asInt() < 0 or program == null or pending == null)
        return vm.badArgReason(1, "not a job (use job:method())");
    const timeout = meta_rec.getInt(5);
    const pipe_v = meta_rec.getInt(6);
    const is_pipe = pipe_v.isBool() and pipe_v.asBool();
    var ref: JobRef = .{
        .id = @intCast(id.asInt()),
        .meta = meta_rec,
        .pending = pending.?,
        .program = program.?,
        .pipeline = is_pipe,
        .check = !(check.isBool() and !check.asBool()),
        .timeout_s = if (timeout.isFloat()) timeout.asFloat() else if (timeout.isInt()) @as(f64, @floatFromInt(timeout.asInt())) else null,
    };
    ref.programs[0] = program.?;
    if (is_pipe) {
        const pt = asTable(meta_rec.getInt(7)) orelse return vm.badArgReason(1, "not a job (use job:method())");
        const n = pt.length();
        if (n < 1 or n > max_stages) return vm.badArgReason(1, "not a job (use job:method())");
        var i: i64 = 1;
        while (i <= n) : (i += 1) {
            ref.programs[@intCast(i - 1)] = interp.strBytes(pt.getInt(i)) orelse return vm.badArgReason(1, "not a job (use job:method())");
        }
        ref.stage_count = @intCast(n);
    }
    return ref;
}

fn jobRef(vm: *Vm, args: []const Value) anyerror!JobRef {
    const t = (if (args.len >= 1) asTable(args[0]) else null) orelse
        return vm.badArg(1, "job", if (args.len >= 1) args[0] else null);
    const mt = t.metatable orelse return vm.badArgReason(1, "not a job (use job:method())");
    const meta_rec = asTable(mt.get(try vm.taskFn(.job_meta_key))) orelse
        return vm.badArgReason(1, "not a job (use job:method())");
    return jobRefFromMeta(vm, meta_rec);
}

/// Called by `stdlib/aio.zig` when a background job (`Kind.proc_job`) settles.
/// `meta_tbl` is the private `meta_rec` stored in `Vm.aio_ops[id][3]`, never
/// the user-mutable job handle table (M3).
pub fn settleJob(vm: *Vm, pending: Value, meta_tbl: *Table, outcome: system.AsyncHost.Outcome) anyerror!void {
    const ref = jobRefFromMeta(vm, meta_tbl) catch return error.EffectKindMismatch;
    const names: Names = .{ .list = ref.programs[0..ref.stage_count], .timeout_s = ref.timeout_s };
    switch (outcome) {
        .fail => |c| {
            const msg_str = try std.fmt.allocPrint(vm.gpa, "cannot follow '{s}': {s}", .{ ref.program, c.text() });
            defer vm.gpa.free(msg_str);
            const msg = try vm.heap.internValue(msg_str);
            _ = try vm.callValue(try vm.taskFn(.settle), &.{ pending, Value.boolean(false), msg }, &.{});
        },
        .bytes => |rec| {
            const decoded = try decode(rec, ref.stage_count);
            switch (decoded) {
                .start_failed => return error.EffectKindMismatch,
                .done => |*f| {
                    if (ref.check and !f.ok()) {
                        const err_t = try buildFailureTable(vm, names, f, ref.pipeline);
                        _ = try vm.callValue(try vm.taskFn(.settle), &.{ pending, Value.boolean(false), Value.heap(&err_t.header) }, &.{});
                    } else {
                        const res_t = try resultTable(vm, f, f.n - 1, ref.pipeline, !ref.pipeline);
                        _ = try vm.callValue(try vm.taskFn(.settle), &.{ pending, Value.boolean(true), Value.heap(&res_t.header) }, &.{});
                    }
                },
            }
        },
        .done, .interrupted => return error.EffectKindMismatch,
    }
}

const default_stream_chunk: usize = 64 * 1024;

fn streamReadReserveBytes(n: usize) usize {
    const chunk_max = @min(n, default_stream_chunk);
    const complete_sz = effectlog.entrySize(.{ .value = Value.int(0) });
    const result_sz = effectlog.entrySize(.{ .bytes = .{ .start = 0, .len = chunk_max } });
    return complete_sz +| result_sz;
}

fn streamStateTable(meta_rec: *Table) ?*Table {
    return asTable(meta_rec.getInt(8));
}

/// Called by `stdlib/aio.zig` when a streaming read (`proc_read_out` /
/// `proc_read_err`, doc 95 §3.3) settles. `meta_val` is the private `meta_rec`.
pub fn settleStreamRead(vm: *Vm, pending: Value, meta_val: Value, is_stderr: bool, outcome: system.AsyncHost.Outcome) anyerror!void {
    const eof_slot: i64 = if (is_stderr) 4 else 3;
    const id_slot: i64 = if (is_stderr) 7 else 5;
    const pend_slot: i64 = if (is_stderr) 8 else 6;
    if (asTable(meta_val)) |meta_rec| {
        if (streamStateTable(meta_rec)) |st| {
            try st.set(vm.gpa, Value.int(id_slot), Value.nil());
            try st.set(vm.gpa, Value.int(pend_slot), Value.nil());
            if (outcome == .done or outcome == .fail) {
                try st.set(vm.gpa, Value.int(eof_slot), Value.boolean(true));
            }
        }
    }
    switch (outcome) {
        .done => {
            _ = try vm.callValue(try vm.taskFn(.settle), &.{ pending, Value.boolean(true), Value.nil() }, &.{});
        },
        .bytes => |b| {
            const arr = try io.byteArray(vm, b);
            _ = try vm.callValue(try vm.taskFn(.settle), &.{ pending, Value.boolean(true), arr }, &.{});
        },
        .fail => |c| {
            const msg_str = try std.fmt.allocPrint(vm.gpa, "cannot read stream: {s}", .{c.text()});
            defer vm.gpa.free(msg_str);
            const msg = try vm.heap.internValue(msg_str);
            _ = try vm.callValue(try vm.taskFn(.settle), &.{ pending, Value.boolean(false), msg }, &.{});
        },
        .interrupted => return error.EffectKindMismatch,
    }
}

/// `job:read_stdout([n])` / `job:read_stderr([n])` (doc 95 §3.3).
fn jobReadStream(vm: *Vm, args: []const Value, comptime is_stderr: bool, out: []Value) anyerror!usize {
    const ref = try jobRef(vm, args);
    const sname = if (is_stderr) "stderr" else "stdout";
    var want_n: usize = default_stream_chunk;
    if (args.len >= 2 and !args[1].isNil()) {
        if (!args[1].isInt() or args[1].asInt() < 1) {
            return vm.badArgReason(2, "chunk size must be an integer >= 1");
        }
        want_n = @intCast(args[1].asInt());
    }

    const enabled_slot: i64 = if (is_stderr) 2 else 1;
    const eof_slot: i64 = if (is_stderr) 4 else 3;
    const id_slot: i64 = if (is_stderr) 7 else 5;
    const pend_slot: i64 = if (is_stderr) 8 else 6;

    const st = streamStateTable(ref.meta) orelse {
        const msg = try std.fmt.allocPrint(vm.gpa, "{s} was not opened with {s} = \"stream\"", .{ sname, sname });
        defer vm.gpa.free(msg);
        return vm.raiseLocatedError(msg, 1);
    };
    const enabled = st.getInt(enabled_slot);
    if (!enabled.isBool() or !enabled.asBool()) {
        const msg = try std.fmt.allocPrint(vm.gpa, "{s} was not opened with {s} = \"stream\"", .{ sname, sname });
        defer vm.gpa.free(msg);
        return vm.raiseLocatedError(msg, 1);
    }
    if (!st.getInt(id_slot).isNil()) {
        const msg = try std.fmt.allocPrint(vm.gpa, "a read is already in flight on {s}", .{sname});
        defer vm.gpa.free(msg);
        return vm.raiseLocatedError(msg, 1);
    }
    const eof_v = st.getInt(eof_slot);
    if (eof_v.isBool() and eof_v.asBool()) {
        var made: [1]Value = undefined;
        std.debug.assert(try vm.callValue(try vm.taskFn(.resolved_nil), &.{}, &made) == 1);
        return io.putResults(out, &.{made[0]});
    }

    const replay = vm.effect_mode == .replay;
    if (!replay and ref.id < vm.aio_live_from) {
        return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1);
    }
    if (!replay and vm.aio == null) {
        return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1);
    }

    const reserve_need: usize = if (vm.effect_mode == .record) streamReadReserveBytes(want_n) else 0;
    if (vm.effect_mode == .record and vm.effect_log_limit != 0) {
        if (vm.effect_log.encoded +| vm.effect_log_reserved +| reserve_need > vm.effect_log_limit) {
            return error.EffectLogLimit;
        }
    }

    const op_handle = try stdaio.registerOp(
        vm,
        if (is_stderr) .proc_read_err else .proc_read_out,
        true,
        Value.heap(&ref.meta.header),
        reserve_need,
    );
    try st.set(vm.gpa, Value.int(id_slot), Value.int(@intCast(op_handle.id)));
    try st.set(vm.gpa, Value.int(pend_slot), op_handle.pending);

    if (!replay) {
        const host = vm.aio.?;
        if (!host.vtable.start(host.ctx, op_handle.id, .{ .proc_read = .{
            .job_op_id = ref.id,
            .is_stderr = is_stderr,
            .max_len = want_n,
        } })) {
            try st.set(vm.gpa, Value.int(id_slot), Value.nil());
            try st.set(vm.gpa, Value.int(pend_slot), Value.nil());
            try stdaio.abortUnstarted(vm, op_handle.id);
            const msg = try vm.heap.internValue("aio: out of memory");
            _ = try vm.callValue(try vm.taskFn(.settle), &.{ op_handle.pending, Value.boolean(false), msg }, &.{});
            return error.OutOfMemory;
        }
    }
    return io.putResults(out, &.{op_handle.pending});
}

fn jobReadStdoutN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return jobReadStream(vmOf(ctx), args, false, out);
}

fn jobReadStderrN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    return jobReadStream(vmOf(ctx), args, true, out);
}

/// `job:close_stdout()` / `job:close_stderr()` (doc 95 §3.3, §7).
/// Logs no effect; closes stream state locally, settles any in-flight read
/// with `nil` (cancelling its host op), and closes the host read fd so a
/// child still writing receives SIGPIPE/EPIPE.
fn jobCloseStream(vm: *Vm, args: []const Value, comptime is_stderr: bool) anyerror!usize {
    const ref = try jobRef(vm, args);
    const sname = if (is_stderr) "stderr" else "stdout";
    const enabled_slot: i64 = if (is_stderr) 2 else 1;
    const eof_slot: i64 = if (is_stderr) 4 else 3;
    const id_slot: i64 = if (is_stderr) 7 else 5;
    const pend_slot: i64 = if (is_stderr) 8 else 6;

    const st = streamStateTable(ref.meta) orelse {
        const msg = try std.fmt.allocPrint(vm.gpa, "{s} was not opened with {s} = \"stream\"", .{ sname, sname });
        defer vm.gpa.free(msg);
        return vm.raiseLocatedError(msg, 1);
    };
    const enabled = st.getInt(enabled_slot);
    if (!enabled.isBool() or !enabled.asBool()) {
        const msg = try std.fmt.allocPrint(vm.gpa, "{s} was not opened with {s} = \"stream\"", .{ sname, sname });
        defer vm.gpa.free(msg);
        return vm.raiseLocatedError(msg, 1);
    }
    const replay = vm.effect_mode == .replay;
    if (!replay and ref.id < vm.aio_live_from) {
        return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1);
    }

    const eof_v = st.getInt(eof_slot);
    if (eof_v.isBool() and eof_v.asBool()) return 0;
    try st.set(vm.gpa, Value.int(eof_slot), Value.boolean(true));

    const rid_v = st.getInt(id_slot);
    const pend_v = st.getInt(pend_slot);
    if (rid_v.isInt() and rid_v.asInt() > 0) {
        try st.set(vm.gpa, Value.int(id_slot), Value.nil());
        try st.set(vm.gpa, Value.int(pend_slot), Value.nil());
        try stdaio.cancel(vm, @intCast(rid_v.asInt()));
        if (!pend_v.isNil()) {
            _ = try vm.callValue(try vm.taskFn(.settle), &.{ pend_v, Value.boolean(true), Value.nil() }, &.{});
        }
    }
    if (!replay) {
        if (vm.aio) |host| {
            if (host.vtable.procCloseStream) |close_fn| {
                close_fn(host.ctx, ref.id, is_stderr);
            }
        }
    }
    return 0;
}

fn jobCloseStdoutN(ctx: *anyopaque, args: []const Value, _: []Value) anyerror!usize {
    return jobCloseStream(vmOf(ctx), args, false);
}

fn jobCloseStderrN(ctx: *anyopaque, args: []const Value, _: []Value) anyerror!usize {
    return jobCloseStream(vmOf(ctx), args, true);
}

/// `job:poll()`: O(1) non-blocking check (drains already-settled completions
/// from `AioHost.tryNext`, zero pipe I/O); returns `nil` while running, else
/// the result table (or raises the failure table when `check = true`).
fn jobPollN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const ref = try jobRef(vm, args);
    const state_key = try vm.heap.internValue("state");
    var st = interp.strBytes(ref.pending.get(state_key)) orelse "";
    if (std.mem.eql(u8, st, "waiting")) {
        if (vm.effect_mode != .replay and ref.id < vm.aio_live_from) {
            return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1);
        }
        try stdaio.poll(vm);
        st = interp.strBytes(ref.pending.get(state_key)) orelse "";
    }
    if (std.mem.eql(u8, st, "waiting")) {
        return io.putResults(out, &.{Value.nil()});
    }
    if (std.mem.eql(u8, st, "done")) {
        const results_v = ref.pending.get(try vm.heap.internValue("results"));
        const rt = asTable(results_v) orelse return io.putResults(out, &.{Value.nil()});
        return io.putResults(out, &.{rt.getInt(2)});
    }
    if (std.mem.eql(u8, st, "failed")) {
        try ref.pending.set(vm.gpa, try vm.heap.internValue("observed"), Value.boolean(true));
        vm.pending_error = ref.pending.get(try vm.heap.internValue("err"));
        return error.LuaError;
    }
    return io.putResults(out, &.{Value.nil()});
}

/// `job:kill([signal])`: signal the job's whole process group (default
/// `"TERM"`; `"INT"`, `"SIGKILL"`...). True when a signal was sent, false
/// when the job had already ended. Recordable/replayable via `proc_kill`.
fn jobKillN(ctx: *anyopaque, args: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const ref = try jobRef(vm, args);
    const sig: []const u8 = if (args.len >= 2 and !args[1].isNil())
        interp.strBytes(args[1]) orelse return vm.badArg(2, "string", args[1])
    else
        "TERM";
    if (!system.isValidSignalName(sig)) {
        const msg = try std.fmt.allocPrint(vm.gpa, "unknown signal '{s}'", .{sig});
        defer vm.gpa.free(msg);
        return vm.badArgReason(2, msg);
    }
    if (vm.effect_mode == .replay) {
        const v = switch (try interp.replayHost(vm, .proc_kill)) {
            .value => |val| val,
            .fail, .bytes => return error.EffectKindMismatch,
        };
        if (!v.isBool()) return error.EffectKindMismatch;
        return io.putResults(out, &.{v});
    }
    if (ref.id < vm.aio_live_from) {
        return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1);
    }
    const host = vm.aio orelse return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1);
    const kill = host.vtable.procKill orelse return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1);
    switch (kill(host.ctx, ref.id, sig)) {
        .sent => {
            try interp.recordHost(vm, .proc_kill, .{ .value = Value.boolean(true) });
            return io.putResults(out, &.{Value.boolean(true)});
        },
        .finished => {
            try interp.recordHost(vm, .proc_kill, .{ .value = Value.boolean(false) });
            return io.putResults(out, &.{Value.boolean(false)});
        },
        .gone => return vm.raiseLocatedError("the job is gone: the host does not know it (a restored VM cannot follow one)", 1),
        .bad_signal => {
            const msg = try std.fmt.allocPrint(vm.gpa, "unknown signal '{s}'", .{sig});
            defer vm.gpa.free(msg);
            return vm.badArgReason(2, msg);
        },
    }
}

pub const natives = [_]function.BaseNative{
    .{ .name = "proc.run", .func = io.single(&runN), .multi = &runN, .module = "proc", .field = "run", .groups = .{ .proc = true } },
    .{ .name = "proc.pipe", .func = io.single(&pipeN), .multi = &pipeN, .module = "proc", .field = "pipe", .groups = .{ .proc = true } },
    .{ .name = "proc.spawn", .func = io.single(&spawnN), .multi = &spawnN, .module = "proc", .field = "spawn", .groups = .{ .proc = true } },
    .{ .name = "proc.spawn_pipe", .func = io.single(&spawnPipeN), .multi = &spawnPipeN, .module = "proc", .field = "spawn_pipe", .groups = .{ .proc = true } },
    // The methods of a job and the `__tostring` of a failure; made by
    // `spawnCommon` and `buildFailureTable`, not installed.
    .{ .name = "proc.job_poll", .func = io.single(&jobPollN), .multi = &jobPollN, .manual = true },
    .{ .name = "proc.job_kill", .func = io.single(&jobKillN), .multi = &jobKillN, .manual = true },
    .{ .name = "proc.job_read_stdout", .func = io.single(&jobReadStdoutN), .multi = &jobReadStdoutN, .manual = true },
    .{ .name = "proc.job_read_stderr", .func = io.single(&jobReadStderrN), .multi = &jobReadStderrN, .manual = true },
    .{ .name = "proc.job_close_stdout", .func = io.single(&jobCloseStdoutN), .multi = &jobCloseStdoutN, .manual = true },
    .{ .name = "proc.job_close_stderr", .func = io.single(&jobCloseStderrN), .multi = &jobCloseStderrN, .manual = true },
    .{ .name = "proc.error_tostring", .func = &errorToString, .manual = true },
};
