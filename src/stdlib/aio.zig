//! The `aio` library (doc 73 §7.6, doc 95 §2): operations that run while the
//! program goes on. Each function starts one and returns it at once as a host
//! `pending` task (`stdlib/task.lua`) for the program to `await`:
//!
//! - `aio.sleep(s)`: finishes after `s` seconds and gives nothing.
//! - `aio.read(path [, "b"])`: the whole file, as a string (which must be
//!   valid UTF-8) or, with `"b"`, a byte array.
//! - `aio.write(path, data)`, `aio.append(path, data)`: replace the file
//!   with `data` (a string, a number or a byte array), or add it at the
//!   end; give `true`.
//! - `aio.any(list [, timeout])`: race an array of awaitables (jobs, file
//!   ops, sleeps, stream reads, async tasks) with an optional timeout in
//!   seconds; resolves to the 1-based index of the first settled entry, or
//!   `nil` on timeout. Cancels the internal timer on early win and removes
//!   its waiter entry from all losers without marking them observed.
//!
//! The host runs the operations (`system.AsyncHost`, the CLI's
//! `aio_host.zig`); the VM numbers them with a counter (`Vm.aio_next_id`)
//! and keeps each one's record in `Vm.aio_ops`: `{ pending, kind, slot3 }`.
//! When every task waits and some wait on `aio`, the task library's host
//! wait comes here (`wait`), which takes **one** completion and settles
//! its operation: from the host in `off`/`record` (logged as `aio_complete`
//! then `aio_result`), from the log in `replay`, which never starts
//! anything. `poll` drains already-settled completions non-blockingly for
//! `job:poll()` (`aio_poll` count followed by that many completions).

const std = @import("std");
const value = @import("../value.zig");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const system = @import("../system.zig");
const table = @import("../table.zig");
const stdio = @import("io.zig");
const stdproc = @import("proc.zig");
const Bytes = @import("../bytes_obj.zig").Bytes;

const Value = value.Value;
const Vm = interp.Vm;
const Table = table.Table;

inline fn asTable(v: Value) ?*Table {
    if (v.isHeap() and v.heapType() == .table) return Table.fromHeader(v.asHeap());
    return null;
}
const AsyncHost = system.AsyncHost;
const ErrorClass = system.ErrorClass;

/// An operation's kind, the second entry of its record in `Vm.aio_ops`.
pub const Kind = enum(u8) {
    sleep = 1,
    read = 2,
    read_binary = 3,
    write = 4,
    append = 5,
    proc_job = 6,
    proc_read_out = 7,
    proc_read_err = 8,

    fn verb(k: Kind) []const u8 {
        return switch (k) {
            .sleep => "sleep",
            .read, .read_binary => "read",
            .write, .append => "write",
            .proc_job => "follow",
            .proc_read_out, .proc_read_err => "read",
        };
    }
};

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

/// The operation records, made on the first operation.
fn opsTable(vm: *Vm) anyerror!*Table {
    if (vm.aio_ops) |t| return t;
    const t = try vm.heap.newTable();
    vm.aio_ops = t;
    return t;
}

pub const OpHandle = struct {
    id: u64,
    pending: Value,
    rec: *Table,
};

/// Register an operation in `Vm.aio_ops` and allocate its `pending` task.
/// Caller hands `id` to the host (or leaves it for replay). `reserved_bytes`
/// is refunded from `vm.effect_log_reserved` right before logging settlement.
/// IMPORTANT: `slot3` MUST already be GC-rooted (or `Value.nil()`, then set on
/// the returned `rec` slot 3 afterward), because `callValue(task.pending)`
/// executes Lua bytecode and may trigger a GC cycle.
pub fn registerOp(vm: *Vm, kind: Kind, keep_alive: bool, slot3: Value, reserved_bytes: usize) anyerror!OpHandle {
    const ops = try opsTable(vm);
    var made: [1]Value = undefined;
    std.debug.assert(try vm.callValue(try vm.taskFn(.pending), &.{Value.boolean(keep_alive)}, &made) == 1);
    const pending = made[0];
    // No safepoint from here until the record holds `pending`.
    const id = vm.aio_next_id;
    vm.aio_next_id = std.math.add(u64, id, 1) catch return vm.raiseLocatedError("aio: too many operations", 1);
    const rec = try vm.heap.newTableSized(3);
    try rec.set(vm.gpa, Value.int(1), pending);
    try rec.set(vm.gpa, Value.int(2), Value.int(@intFromEnum(kind)));
    try rec.set(vm.gpa, Value.int(3), slot3);
    if (reserved_bytes > 0) try vm.effect_log.aio_reserved.put(vm.gpa, id, reserved_bytes);
    errdefer if (reserved_bytes > 0) {
        _ = vm.effect_log.aio_reserved.remove(id);
    };
    try ops.set(vm.gpa, Value.int(@intCast(id)), Value.heap(&rec.header));
    if (reserved_bytes > 0) vm.effect_log_reserved +|= reserved_bytes;
    vm.aio_inflight += 1;
    return .{ .id = id, .pending = pending, .rec = rec };
}

/// Roll back an op registered by `registerOp` when the host never accepted it
/// (e.g. `start` returned `false` or `procSpawn` returned `.fail`). Does NOT
/// call `host.vtable.cancel`, so `AioHost.outstanding` is never decremented for
/// an op that never started (L4, M2).
pub fn abortUnstarted(vm: *Vm, id: u64) anyerror!void {
    if (record(vm, id) == null) return;
    refundReservation(vm, id);
    try vm.aio_ops.?.set(vm.gpa, Value.int(@intCast(id)), Value.nil());
    vm.aio_inflight -= 1;
    if (id < vm.aio_live_from) vm.aio_restored -= 1;
    if (id + 1 == vm.aio_next_id) vm.aio_next_id = id;
}

/// Start an operation of `kind` on `path` (nil for a sleep): number it,
/// make its pending task, keep its record and, live, hand it to the host.
fn beginWithId(vm: *Vm, kind: Kind, path: Value, request: AsyncHost.Request) anyerror!OpHandle {
    const replay = vm.effect_mode == .replay;
    const host = vm.aio;
    if (!replay and host == null) return vm.raiseLocatedError("aio: this host runs no asynchronous operations", 1);
    const h = try registerOp(vm, kind, true, path, 0);
    if (!replay and !host.?.vtable.start(host.?.ctx, h.id, request)) {
        // The host could not take it: no completion will ever come, so
        // the operation fails now rather than leaving its waiters waiting.
        try abortUnstarted(vm, h.id);
        const msg = try vm.heap.internValue("aio: out of memory");
        _ = try vm.callValue(try vm.taskFn(.settle), &.{ h.pending, Value.boolean(false), msg }, &.{});
        return error.OutOfMemory;
    }
    return h;
}

fn begin(vm: *Vm, kind: Kind, path: Value, request: AsyncHost.Request) anyerror!Value {
    return (try beginWithId(vm, kind, path, request)).pending;
}

/// Cancel an in-flight operation that the host accepted (e.g. `aio.any` timer
/// on early win, or `job:close_stdout` cancelling a pending read). Logs no
/// effect because a cancelled operation never produces `aio_complete`.
pub fn cancel(vm: *Vm, id: u64) anyerror!void {
    if (record(vm, id) == null) return;
    if (vm.effect_mode == .record) refundReservation(vm, id);
    try vm.aio_ops.?.set(vm.gpa, Value.int(@intCast(id)), Value.nil());
    vm.aio_inflight -= 1;
    if (id < vm.aio_live_from) vm.aio_restored -= 1;
    if (vm.effect_mode != .replay) {
        if (vm.aio) |host| {
            if (host.vtable.cancel) |cancel_fn| cancel_fn(host.ctx, id);
        }
    }
}

/// `aio.sleep(s)`.
fn aioSleep(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    if (args.len == 0 or !args[0].isNumber()) return vm.badArg(1, "number", if (args.len > 0) args[0] else null);
    const s: f64 = if (args[0].isInt()) @floatFromInt(args[0].asInt()) else args[0].asFloat();
    if (!(s >= 0)) return vm.badArgReason(1, "negative or NaN duration");
    const ns_f = s * std.time.ns_per_s;
    const ns: u64 = if (ns_f >= 0x1p64) std.math.maxInt(u64) else @intFromFloat(ns_f);
    return begin(vm, .sleep, Value.nil(), .{ .sleep = ns });
}

/// `aio.any(list [, timeout])` (doc 95 §2): returns an awaitable that resolves
/// to the 1-based index of the first settled entry in `list`, or `nil` if
/// `timeout` expires first.
fn aioAny(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const list_v = if (args.len >= 1) args[0] else Value.nil();
    const list = asTable(list_v) orelse return vm.badArg(1, "table", if (args.len >= 1) args[0] else null);

    var timeout_ns: ?u64 = null;
    if (args.len >= 2 and !args[1].isNil()) {
        if (args[1].isBool() and !args[1].asBool()) {
            timeout_ns = null;
        } else if (args[1].isNumber()) {
            const s: f64 = if (args[1].isInt()) @floatFromInt(args[1].asInt()) else args[1].asFloat();
            if (!(s >= 0)) return vm.badArgReason(2, "negative or NaN duration");
            const ns_f = s * std.time.ns_per_s;
            timeout_ns = if (ns_f >= 0x1p64) std.math.maxInt(u64) else @intFromFloat(ns_f);
        } else {
            return vm.badArg(2, "number or false", args[1]);
        }
    }

    const n = list.length();
    if (n == 0 and timeout_ns == null) {
        return vm.badArgReason(1, "empty list with no timeout");
    }

    const task_key = try vm.taskFn(.task_key);
    const tag_key = try vm.taskFn(.tag_key);
    const state_key = try vm.heap.internValue("state");
    var any_settled = false;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        var entry = list.getInt(i);
        if (asTable(entry)) |et| {
            const inner = et.get(task_key);
            if (!inner.isNil()) entry = inner;
        }
        const task_tbl = asTable(entry) orelse {
            const msg = try std.fmt.allocPrint(vm.gpa, "entry #{d} is not an awaitable", .{i});
            defer vm.gpa.free(msg);
            return vm.badArgReason(1, msg);
        };
        if (task_tbl.get(tag_key).isNil()) {
            const msg = try std.fmt.allocPrint(vm.gpa, "entry #{d} is not an awaitable", .{i});
            defer vm.gpa.free(msg);
            return vm.badArgReason(1, msg);
        }
        if (interp.strBytes(task_tbl.get(state_key))) |st| {
            if (std.mem.eql(u8, st, "done") or std.mem.eql(u8, st, "failed")) {
                any_settled = true;
            }
        }
    }

    var timer_id_v = Value.nil();
    var timer_pending_v = Value.nil();
    if (!any_settled) {
        if (timeout_ns) |ns| {
            const th = try beginWithId(vm, .sleep, Value.nil(), .{ .sleep = ns });
            timer_id_v = Value.int(@intCast(th.id));
            timer_pending_v = th.pending;
        }
    }

    var out: [1]Value = undefined;
    std.debug.assert(try vm.callValue(try vm.taskFn(.race), &.{ list_v, Value.int(n), timer_id_v, timer_pending_v }, &out) == 1);
    return out[0];
}

/// Argument 1 as a path: a string.
fn pathArg(vm: *Vm, args: []const Value) anyerror![]const u8 {
    if (args.len == 0) return vm.badArg(1, "string", null);
    return interp.strBytes(args[0]) orelse vm.badArg(1, "string", args[0]);
}

/// `aio.read(path [, "b"])`.
fn aioRead(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const path = try pathArg(vm, args);
    var kind: Kind = .read;
    if (args.len > 1 and !args[1].isNil()) {
        const m = interp.strBytes(args[1]) orelse return vm.badArg(2, "string", args[1]);
        if (!std.mem.eql(u8, m, "b")) return vm.badArgReason(2, "invalid mode");
        kind = .read_binary;
    }
    try interp.noteIoErrorMode(vm);
    return begin(vm, kind, args[0], .{ .read = path });
}

/// `aio.write`/`aio.append`: `data` is copied by the host at `start` (doc 94 §2.4).
fn writeOp(vm: *Vm, args: []const Value, kind: Kind) anyerror!Value {
    const path = try pathArg(vm, args);
    if (args.len < 2) return vm.badArg(2, "string or bytes", null);
    const d = args[1];
    var buf: [64]u8 = undefined;
    const data: []const u8 = if (d.isNumber() or interp.strBytes(d) != null)
        try interp.coerceConcat(d, &buf)
    else if (Bytes.asBytes(d)) |b|
        b.bytes()
    else
        return vm.badArg(2, "string or bytes", d);
    try interp.noteIoErrorMode(vm);
    return begin(vm, kind, args[0], .{ .write = .{ .path = path, .data = data, .append = kind == .append } });
}

fn aioWrite(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return writeOp(vmOf(ctx), args, .write);
}

fn aioAppend(ctx: *anyopaque, args: []const Value) anyerror!Value {
    return writeOp(vmOf(ctx), args, .append);
}

fn refundReservation(vm: *Vm, id: u64) void {
    if (vm.effect_log.aio_reserved.fetchRemove(id)) |kv| {
        vm.effect_log_reserved -|= kv.value;
    }
}

fn waitReplayOne(vm: *Vm) anyerror!void {
    const idv = switch (try interp.replayHost(vm, .aio_complete)) {
        .value => |v| v,
        else => return error.EffectKindMismatch,
    };
    if (!idv.isInt() or idv.asInt() < 0) return error.EffectKindMismatch;
    const id: u64 = @intCast(idv.asInt());
    // The record first: a log naming an operation this run never
    // started was recorded from another program.
    const rec = record(vm, id) orelse return error.EffectKindMismatch;
    const outcome: AsyncHost.Outcome = switch (try interp.replayHost(vm, .aio_result)) {
        .value => |v| if (v.isNil()) .done else return error.EffectKindMismatch,
        .bytes => |span| .{ .bytes = vm.effect_log.bytesOf(span) },
        .fail => |c| .{ .fail = c },
    };
    try settle(vm, id, rec, outcome);
}

fn recordAndSettleLive(vm: *Vm, c: AsyncHost.Completion, logged_count: ?*usize) anyerror!void {
    if (c.outcome == .interrupted) return error.Interrupted;
    // A completion for no operation in flight is the host's bug.
    const rec = record(vm, c.id) orelse @panic("aio: the host finished an operation the VM never started");
    if (vm.effect_mode == .record) refundReservation(vm, c.id);
    try interp.recordHost(vm, .aio_complete, .{ .value = Value.int(@intCast(c.id)) });
    switch (c.outcome) {
        .done => try interp.recordHost(vm, .aio_result, .{ .value = Value.nil() }),
        .bytes => |b| try interp.recordHostBytes(vm, .aio_result, b),
        .fail => |cl| try interp.recordHost(vm, .aio_result, .{ .fail = cl }),
        .interrupted => unreachable,
    }
    if (logged_count) |cnt| cnt.* += 1;
    try settle(vm, c.id, rec, c.outcome);
}

/// Non-blocking drain of all already-settled host completions for `job:poll()`
/// (doc 95 §2, §7). Logs `aio_poll(k)` followed by those `k` completions in
/// `record` mode; replays exactly `k` completions in `replay` mode.
pub fn poll(vm: *Vm) anyerror!void {
    switch (vm.effect_mode) {
        .replay => {
            const kv = switch (try interp.replayHost(vm, .aio_poll)) {
                .value => |v| v,
                else => return error.EffectKindMismatch,
            };
            if (!kv.isInt() or kv.asInt() < 0) return error.EffectKindMismatch;
            const k: usize = @intCast(kv.asInt());
            for (0..k) |_| try waitReplayOne(vm);
        },
        .off => {
            const host = vm.aio orelse return;
            const try_next = host.vtable.tryNext orelse return;
            while (try_next(host.ctx)) |c| {
                try recordAndSettleLive(vm, c, null);
            }
        },
        .record => {
            try interp.recordHost(vm, .aio_poll, .{ .value = Value.int(0) });
            const poll_idx = vm.effect_log.entries.items.len - 1;
            var count: usize = 0;
            // Patch the logged poll count even if a completion later raises
            // (e.g. `.interrupted` or settlement error, L2).
            defer vm.effect_log.entries.items[poll_idx].result = .{ .value = Value.int(@intCast(count)) };
            const host = vm.aio orelse return;
            const try_next = host.vtable.tryNext orelse return;
            while (try_next(host.ctx)) |c| {
                try recordAndSettleLive(vm, c, &count);
            }
        },
    }
}

/// Take one completion and settle its operation (see the file comment).
/// The task library calls this, through `task.host_wait`, only while
/// operations are in flight (`Vm.aio_inflight`).
pub fn wait(vm: *Vm) anyerror!void {
    std.debug.assert(vm.aio_inflight > 0);
    switch (vm.effect_mode) {
        .replay => try waitReplayOne(vm),
        .off, .record => {
            if (vm.aio_restored > 0)
                return vm.raiseLocatedError("aio: an operation in flight at the keyframe cannot continue live", 1);
            const host = vm.aio orelse return vm.raiseLocatedError("aio: this host runs no asynchronous operations", 1);
            const c = host.vtable.next(host.ctx);
            try recordAndSettleLive(vm, c, null);
        },
    }
}

/// Operation `id`'s record, if it is in flight.
fn record(vm: *Vm, id: u64) ?*Table {
    const ops = vm.aio_ops orelse return null;
    if (id > std.math.maxInt(i64)) return null;
    const v = ops.getInt(@intCast(id));
    if (!v.isHeap() or v.heapType() != .table) return null;
    return Table.fromHeader(v.asHeap());
}

/// Finish operation `id` with `outcome`: drop its record and settle its
/// pending task, so the tasks awaiting it are ready.
fn settle(vm: *Vm, id: u64, rec: *Table, outcome: AsyncHost.Outcome) anyerror!void {
    const pending = rec.getInt(1);
    const kv = rec.getInt(2);
    const kind = std.enums.fromInt(Kind, if (kv.isInt()) kv.asInt() else 0) orelse return error.EffectKindMismatch;
    const slot3 = rec.getInt(3);
    // No safepoint from here until `callValue` has the values in its window.
    try vm.aio_ops.?.set(vm.gpa, Value.int(@intCast(id)), Value.nil());
    vm.aio_inflight -= 1;
    if (id < vm.aio_live_from) vm.aio_restored -= 1;

    if (kind == .proc_job) {
        const job_tbl = asTable(slot3) orelse return error.EffectKindMismatch;
        return stdproc.settleJob(vm, pending, job_tbl, outcome);
    }
    if (kind == .proc_read_out or kind == .proc_read_err) {
        return stdproc.settleStreamRead(vm, pending, slot3, kind == .proc_read_err, outcome);
    }

    var args: [5]Value = .{ pending, Value.boolean(true), Value.nil(), Value.nil(), Value.nil() };
    var n: usize = 2;
    const failed: ?ErrorClass = switch (outcome) {
        .done => switch (kind) {
            .sleep => null,
            .write, .append => blk: {
                args[2] = Value.boolean(true);
                n = 3;
                break :blk null;
            },
            .read, .read_binary => return error.EffectKindMismatch,
            .proc_job, .proc_read_out, .proc_read_err => unreachable,
        },
        .bytes => |b| switch (kind) {
            .read => if (std.unicode.utf8ValidateSlice(b)) blk: {
                args[2] = try vm.heap.internValue(b);
                n = 3;
                break :blk null;
            } else .not_utf8,
            .read_binary => blk: {
                args[2] = try stdio.byteArray(vm, b);
                n = 3;
                break :blk null;
            },
            .sleep, .write, .append => return error.EffectKindMismatch,
            .proc_job, .proc_read_out, .proc_read_err => unreachable,
        },
        .fail => |c| if (kind == .sleep) return error.EffectKindMismatch else c,
        .interrupted => unreachable,
    };
    if (failed) |c| {
        const p = interp.strBytes(slot3) orelse return error.EffectKindMismatch;
        const text = try std.fmt.allocPrint(vm.gpa, "cannot {s} '{s}': {s}", .{ kind.verb(), p, c.text() });
        defer vm.gpa.free(text);
        const msg = try vm.heap.internValue(text);
        if (vm.io_errors == .raise) {
            args[1] = Value.boolean(false);
            args[2] = msg;
            n = 3;
        } else {
            args[3] = msg;
            args[4] = Value.int(@intFromEnum(c));
            n = 5;
        }
    }
    _ = try vm.callValue(try vm.taskFn(.settle), args[0..n], &.{});
}

/// After a keyframe restore (`keyframeser`): check `Vm.aio_ops` holds only
/// what `begin`/`registerOp` makes — operation ids below `next_id`, each with
/// a valid record — and count them in flight. No host is running them
/// (`Vm.aio_restored`).
pub fn restoreOps(vm: *Vm, next_id: u64) error{InvalidAioOps}!void {
    if (next_id == 0) return error.InvalidAioOps;
    vm.aio_next_id = next_id;
    vm.aio_live_from = next_id;
    const ops = vm.aio_ops orelse return;
    var n: u32 = 0;
    for (0..ops.array.asize) |i| {
        const v = ops.array.get(i);
        if (v.isNil()) continue;
        try checkRestored(Value.int(@intCast(i)), v, next_id);
        n += 1;
    }
    var it = ops.hash.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.isNil()) continue;
        try checkRestored(e.key, e.value_ptr.*, next_id);
        n = std.math.add(u32, n, 1) catch return error.InvalidAioOps;
    }
    vm.aio_inflight = n;
    vm.aio_restored = n;
}

fn checkRestored(key: Value, rec: Value, next_id: u64) error{InvalidAioOps}!void {
    if (!key.isInt() or key.asInt() < 1 or @as(u64, @intCast(key.asInt())) >= next_id) return error.InvalidAioOps;
    if (!rec.isHeap() or rec.heapType() != .table) return error.InvalidAioOps;
    const r = Table.fromHeader(rec.asHeap());
    const kv = r.getInt(2);
    if (!kv.isInt() or std.enums.fromInt(Kind, kv.asInt()) == null) return error.InvalidAioOps;
}

const clock: system.Groups = .{ .clock = true };
const files: system.Groups = .{ .files = true };
const any_groups: system.Groups = .{ .clock = true, .files = true, .proc = true };

pub const natives = [_]function.BaseNative{
    .{ .name = "aio.sleep", .func = &aioSleep, .module = "aio", .field = "sleep", .groups = clock, .aio = true },
    .{ .name = "aio.read", .func = &aioRead, .module = "aio", .field = "read", .groups = files, .aio = true },
    .{ .name = "aio.write", .func = &aioWrite, .module = "aio", .field = "write", .groups = files, .aio = true },
    .{ .name = "aio.append", .func = &aioAppend, .module = "aio", .field = "append", .groups = files, .aio = true },
    .{ .name = "aio.any", .func = &aioAny, .module = "aio", .field = "any", .groups = any_groups, .aio = true },
};
