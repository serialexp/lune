//! Doc 86 §9.6: performing an embedded VM's host records on a scratch VM.
//! A replay reaches every position the live run passed through by doing
//! what the live VM's host did, in the same order: each host record
//! (`hostrec.zig`) is performed with the same operation (`hostops.zig`, in
//! `replay` mode), and what the operation returns is checked against what
//! the record says the live one returned. Results that went back to the
//! host are checked, never delivered.
//!
//! - `next` performs the next record of the log: the session's driver
//!   calls it between guest calls (`debug/travel.zig`). An operation that
//!   runs guest code (a `*_begin` record) runs it, which consumes the
//!   guest's own records (system effects, nested host calls) and runs the
//!   prologue checks; its `*_end` record is read once it returns.
//! - `resumeEntry` finishes the host entry a keyframe was taken inside,
//!   before the first `next`.
//! - `hostCall` is the replay of an `MH_FN_EFFECT` function's call, or of
//!   the host's wait: the guest called it, and the records the host made
//!   inside it are performed up to its `host_return`, whose outcome is the
//!   call's. The function itself is never called.
//!
//! Heap values are named by object id, which the scratch VM's id index
//! resolves (`Heap.id_index`, `idindex.zig`). A record that does not match
//! what the scratch VM does is a divergence: the replay stops, and the
//! text says what differed. A divergence is never a crash: a corrupted
//! record, an id the index cannot find, and a record out of place are all
//! reported the same way.

const std = @import("std");
const interp = @import("interp.zig");
const value = @import("value.zig");
const table = @import("table.zig");
const function = @import("function.zig");
const diag = @import("diag.zig");
const hostops = @import("hostops.zig");
const hostrec = @import("hostrec.zig");

const Allocator = std.mem.Allocator;
const Vm = interp.Vm;
const Value = value.Value;
const Table = table.Table;
const Val = hostrec.Val;
const Record = hostrec.Record;

pub const OpError = hostops.OpError;

/// What the host side of a scratch VM provides to a replay (the C API's
/// scratch box).
pub const Host = struct {
    ctx: *anyopaque,
    /// A binding of the live box's registration `registration`, for a
    /// `register` record; null when the replay cannot have one (a pure
    /// registration that was released, or one of another kind).
    bind: *const fn (ctx: *anyopaque, gpa: Allocator, registration: u64, kind: function.HostKind) Allocator.Error!?*function.HostBinding,
    /// The scratch box's wait, which replays the live wait's calls.
    wait: *const fn (ctx: *anyopaque) *interp.HostWait,
};

/// What `next` did.
pub const Step = union(enum) {
    /// A record was performed, and the scratch VM did what the live one did.
    performed,
    /// The log has no record left.
    exhausted,
    /// The scratch VM did something else than the record says: why.
    diverged: []const u8,
};

/// How a replayed host call ended (`hostCall`).
pub const HostReturn = union(enum) {
    returned: struct {
        outcome: hostrec.HostOutcome,
        /// The results written to `out`, for `.ok`.
        n: usize = 0,
        /// The message a `.failed` call raises.
        message: []const u8 = "",
    },
    diverged: []const u8,
};

const corrupted = "a host record is corrupted";
const unknown_id = "a host record names an object the replay does not have";
const out_of_place = "a host record is not the one the replay expected here";
const guest_effect = "the log holds an effect of the guest's where the host's operation was expected";
const log_ends = "the log ends inside a host operation";
const nondeterministic = "the live run ran out of memory in a host operation, which a replay cannot repeat";

/// Read the record at the cursor and move past it.
const Taken = union(enum) { rec: Record, end: Step };

fn take(vm: *Vm) Taken {
    const log = vm.effect_log;
    if (vm.effect_cursor >= log.len()) return .{ .end = .exhausted };
    const e = log.at(vm.effect_cursor);
    if (e.kind != .host) return .{ .end = .{ .diverged = guest_effect } };
    const span = switch (e.result) {
        .bytes => |s| s,
        else => return .{ .end = .{ .diverged = corrupted } },
    };
    const rec = hostrec.decode(log.bytesOf(span)) catch return .{ .end = .{ .diverged = corrupted } };
    vm.effect_cursor += 1;
    return .{ .rec = rec };
}

/// The record that must follow an operation that ran guest code, or why
/// there is none.
fn takeEnd(vm: *Vm, comptime op: hostrec.Op) union(enum) { rec: @FieldType(Record, @tagName(op)), diverged: []const u8 } {
    return switch (take(vm)) {
        .end => |s| .{ .diverged = switch (s) {
            .diverged => |t| t,
            else => log_ends,
        } },
        .rec => |r| if (std.meta.activeTag(r) == op) .{ .rec = @field(r, @tagName(op)) } else .{ .diverged = out_of_place },
    };
}

/// The value a record names, or null when the scratch VM has no object of
/// that id.
fn valueOf(vm: *Vm, v: Val) Allocator.Error!?Value {
    return switch (v.tag) {
        .nil => Value.nil(),
        .boolean => Value.boolean(v.bits != 0),
        .int => Value.int(@bitCast(v.bits)),
        .float => Value.float(@bitCast(v.bits)),
        .heap_ref => blk: {
            const ix = vm.heap.id_index orelse break :blk null;
            const h = (try ix.resolve(vm.heap, @intCast(v.bits))) orelse break :blk null;
            break :blk Value.heap(h);
        },
        .row_view => null,
    };
}

/// The table a value is, if it is one.
fn tableIn(v: Value) ?*Table {
    if (!v.isHeap() or v.heapType() != .table) return null;
    return Table.fromHeader(v.asHeap());
}

fn tableOf(vm: *Vm, v: Val) Allocator.Error!?*Table {
    return tableIn((try valueOf(vm, v)) orelse return null);
}

/// Values a record lists, resolved into `out` (as long as the list).
fn valuesOf(vm: *Vm, list: hostrec.List, out: []Value) Allocator.Error!?[]const u8 {
    std.debug.assert(out.len == list.count);
    var it = list.iterator();
    for (out) |*o| {
        const v = (it.next() catch return corrupted) orelse return corrupted;
        o.* = (try valueOf(vm, v)) orelse return unknown_id;
    }
    return null;
}

/// Whether `vs` are the values a record lists.
fn listMatches(list: hostrec.List, vs: []const Value) bool {
    if (list.count != vs.len) return false;
    var it = list.iterator();
    for (vs) |v| {
        const want = (it.next() catch return false) orelse return false;
        if (!want.matches(v)) return false;
    }
    return true;
}

/// A run of values a replayed operation takes or returns: on the stack
/// for the usual few, else on the heap.
const Values = struct {
    inline_buf: [8]Value = undefined,
    heap: []Value = &.{},
    gpa: Allocator,

    fn get(self: *Values, n: usize) Allocator.Error![]Value {
        if (n <= self.inline_buf.len) return self.inline_buf[0..n];
        self.heap = try self.gpa.alloc(Value, n);
        return self.heap;
    }

    fn deinit(self: *Values) void {
        if (self.heap.len > 0) self.gpa.free(self.heap);
    }
};

/// Perform the next record of the log on `vm`.
pub fn next(vm: *Vm, host: Host) OpError!Step {
    std.debug.assert(vm.effect_mode == .replay);
    const rec = switch (take(vm)) {
        .rec => |r| r,
        .end => |s| return s,
    };
    if (try perform(vm, host, rec)) |why| return .{ .diverged = why };
    return .performed;
}

/// Perform one record the cursor has passed. Null when the scratch VM did
/// what the record says, else why not.
fn perform(vm: *Vm, host: Host, rec: Record) OpError!?[]const u8 {
    switch (rec) {
        .park_clear => {
            if (!hostops.idle(vm)) return out_of_place;
            try hostops.parkClear(vm, .replay);
        },
        .intern => |r| {
            const v = try hostops.intern(vm, .replay, r.bytes);
            if (v.asHeap().id != r.id) return "a string the host made has another id in the replay";
        },
        .bytes_new => |r| {
            const v = try hostops.bytesNew(vm, .replay, r.bytes);
            if (v.asHeap().id != r.id) return "a bytes buffer the host made has another id in the replay";
        },
        .table_new => |r| {
            const v = try hostops.tableNew(vm, .replay);
            if (v.asHeap().id != r.id) return "a table the host made has another id in the replay";
        },
        .global_get => |r| {
            const v = try hostops.globalGet(vm, .replay, r.name);
            if (!r.result.matches(v)) return "a global the host read holds something else in the replay";
        },
        .global_set => |r| {
            const v = (try valueOf(vm, r.val)) orelse return unknown_id;
            if (vm.globals.isReadonly()) return "the host set a global, but the replay's globals are frozen";
            try hostops.globalSet(vm, .replay, r.name, v);
        },
        .index_get_begin => |r| {
            const t = (try valueOf(vm, r.table)) orelse return unknown_id;
            const k = (try valueOf(vm, r.key)) orelse return unknown_id;
            const out, const v = try hostops.indexGet(vm, .replay, t, k, null);
            const end = switch (takeEnd(vm, .index_get_end)) {
                .rec => |e| e,
                .diverged => |why| return why,
            };
            if (end.status != out.status) return "a table read by the host ended otherwise in the replay";
            if (!end.result.matches(v)) return "a table read by the host gave something else in the replay";
        },
        .index_set_begin => |r| {
            const t = (try valueOf(vm, r.table)) orelse return unknown_id;
            const k = (try valueOf(vm, r.key)) orelse return unknown_id;
            const v = (try valueOf(vm, r.val)) orelse return unknown_id;
            const out = try hostops.indexSet(vm, .replay, t, k, v, null);
            const end = switch (takeEnd(vm, .index_set_end)) {
                .rec => |e| e,
                .diverged => |why| return why,
            };
            if (end.status != out.status) return "a table write by the host ended otherwise in the replay";
        },
        .metatable_get => |r| {
            const t = (try tableOf(vm, r.table)) orelse return unknown_id;
            const v = try hostops.metatableGet(vm, .replay, t);
            if (!r.result.matches(v)) return "a metatable the host read is another in the replay";
        },
        .metatable_set => |r| {
            const t = (try tableOf(vm, r.table)) orelse return unknown_id;
            const mv = (try valueOf(vm, r.metatable)) orelse return unknown_id;
            const mt: ?*Table = if (mv.isNil()) null else tableIn(mv) orelse return unknown_id;
            if (t.isReadonly()) return "the host set a metatable, but the replay's table is frozen";
            try hostops.metatableSet(vm, .replay, t, mt);
        },
        .deflate => |r| {
            const t = (try tableOf(vm, r.table)) orelse return unknown_id;
            if (!t.array.isGrid()) return "the host's access deflated a grid, but the replay's table is not one";
            try hostops.deflate(vm, .replay, t);
        },
        .iter_new => |r| {
            const tv = (try valueOf(vm, r.table)) orelse return unknown_id;
            const t = tableIn(tv) orelse return unknown_id;
            const it = try hostops.iterNew(vm, .replay, tv, t);
            if (it.tbl_ref != r.tbl_ref or it.keys_ref != r.keys_ref or it.count != r.count)
                return "a table iterator the host made differs in the replay";
        },
        .iter_next => |r| {
            const ts = hostops.refSlot(vm, r.tbl_ref) orelse return unknown_id;
            const ks = hostops.refSlot(vm, r.keys_ref) orelse return unknown_id;
            const t = tableIn(ts.value) orelse return unknown_id;
            const kt = tableIn(ks.value) orelse return unknown_id;
            // The live walk stopped at `next`: at the pair it found, or at
            // the end of the keys. Bounded there, the replay's walk takes
            // the same steps when the tables are the same.
            var idx: usize = std.math.cast(usize, r.idx) orelse return corrupted;
            const count = std.math.cast(usize, r.next) orelse return corrupted;
            const out = try hostops.iterNext(vm, .replay, .{ .tbl_ref = r.tbl_ref, .keys_ref = r.keys_ref, .count = count }, t, kt, &idx);
            if (idx != count or (out == null) != r.done) return "a step of the host's table iterator differs in the replay";
            if (out) |pair| if (!r.key.matches(pair[0]) or !r.val.matches(pair[1]))
                return "a step of the host's table iterator differs in the replay";
        },
        .ref_create => |r| {
            const v = (try valueOf(vm, r.val)) orelse return unknown_id;
            const ref = try hostops.refCreate(vm, .replay, v);
            if (ref != r.ref) return "a ref the host made is another in the replay";
        },
        .ref_free => |r| {
            const slot = hostops.refSlot(vm, r.ref) orelse return "the host freed a ref the replay does not hold";
            try hostops.refFree(vm, .replay, slot, r.ref);
        },
        .compile => |r| {
            var diags = diag.Diagnostics.init(vm.gpa);
            defer diags.deinit();
            const out = try hostops.compile(vm, .replay, r.source, r.name, &diags);
            const status: hostrec.Status = if (out == null) .compile_error else .ok;
            if (status != r.status or (out != null and out.?.index != r.chunk))
                return "a chunk the host compiled compiled otherwise in the replay";
        },
        .closure => |r| {
            if (r.chunk >= vm.loaded_chunks.items.len) return unknown_id;
            const v = try hostops.closure(vm, .replay, r.chunk);
            if (v.asHeap().id != r.id) return "a closure the host made has another id in the replay";
        },
        .call_begin => |r| return performCall(vm, r),
        .register => |r| {
            const kind = std.enums.fromInt(function.HostKind, r.kind) orelse return corrupted;
            const b = (try host.bind(host.ctx, vm.gpa, r.registration, kind)) orelse
                return "the host registered a function the history no longer holds";
            const out = try hostops.register(vm, .replay, b, r.name);
            switch (out) {
                // Nothing owns the binding yet.
                .no_native => {
                    if (b.destroy) |d| d(b.ctx);
                    vm.gpa.free(b.name);
                    vm.gpa.destroy(b);
                    return error.OutOfMemory;
                },
                .ok, .readonly => {},
            }
            const status: hostrec.Status = if (out == .readonly) .readonly else .ok;
            if (status != r.status) return "a function the host registered was installed otherwise in the replay";
        },
        .set_wait => |r| try hostops.setWait(vm, .replay, if (r.on) host.wait(host.ctx) else null),
        .collect => try hostops.collect(vm, .replay),
        // These follow their operation's own records, which read them.
        .index_get_end, .index_set_end, .call_end, .host_call, .host_return => return out_of_place,
    }
    return null;
}

fn performCall(vm: *Vm, r: @FieldType(Record, "call_begin")) OpError!?[]const u8 {
    const target: hostops.Target = switch (r.target) {
        .value => |tv| .{ .value = (try valueOf(vm, tv)) orelse return unknown_id },
        .task => |f| .{ .task = std.enums.fromInt(Vm.TaskFn, f) orelse return corrupted },
    };
    var args_buf: Values = .{ .gpa = vm.gpa };
    defer args_buf.deinit();
    const args = try args_buf.get(r.args.count);
    if (try valuesOf(vm, r.args, args)) |why| return why;
    var results_buf: Values = .{ .gpa = vm.gpa };
    defer results_buf.deinit();
    const results = try results_buf.get(r.want);
    return checkCallEnd(vm, try hostops.call(vm, .replay, target, args, results, null), results);
}

/// The `call_end` record that must follow a call into the guest, checked
/// against what the replay's call did.
fn checkCallEnd(vm: *Vm, co: hostops.CallOutcome, results: []const Value) ?[]const u8 {
    const end = switch (takeEnd(vm, .call_end)) {
        .rec => |e| e,
        .diverged => |why| return why,
    };
    if (end.status == .oom) return nondeterministic;
    if (end.status != co.outcome.status) return "a call into the guest ended otherwise in the replay";
    if (!listMatches(end.results, results[0..co.produced])) return "a call into the guest returned something else in the replay";
    return null;
}

/// Finish the host entry a keyframe was taken inside (`Vm.host_entry`):
/// run it to its boundary and check its `call_end`, as `next` does for a
/// call it began. Null when it ended as the live one did, else why not.
pub fn resumeEntry(vm: *Vm) OpError!?[]const u8 {
    std.debug.assert(vm.effect_mode == .replay);
    var results_buf: Values = .{ .gpa = vm.gpa };
    defer results_buf.deinit();
    const results = try results_buf.get(vm.host_entry.?.want);
    return checkCallEnd(vm, try hostops.resumeEntry(vm, results), results);
}

/// Replay the guest's call of host function `registration` (an
/// `MH_FN_EFFECT` one, or the wait, `hostrec.wait_registration`) with
/// `args`: perform what the host did inside it, and give back what it
/// returned, its results resolved into `out`.
pub fn hostCall(vm: *Vm, host: Host, registration: u64, args: []const Value, out: []Value) OpError!HostReturn {
    const call = switch (take(vm)) {
        .rec => |rec| switch (rec) {
            .host_call => |c| c,
            else => return .{ .diverged = out_of_place },
        },
        .end => |s| return .{ .diverged = switch (s) {
            .diverged => |t| t,
            else => log_ends,
        } },
    };
    if (call.registration != registration) return .{ .diverged = "the guest called another host function in the replay" };
    if (!listMatches(call.args, args)) return .{ .diverged = "the guest called a host function with other arguments in the replay" };
    while (true) {
        const rec = switch (take(vm)) {
            .rec => |rec| rec,
            .end => |s| return .{ .diverged = switch (s) {
                .diverged => |t| t,
                else => log_ends,
            } },
        };
        const ret = switch (rec) {
            .host_return => |hr| hr,
            else => {
                if (try perform(vm, host, rec)) |why| return .{ .diverged = why };
                continue;
            },
        };
        if (ret.outcome != .ok) return .{ .returned = .{ .outcome = ret.outcome, .message = ret.message } };
        if (ret.results.count > out.len) return .{ .diverged = corrupted };
        const n: usize = ret.results.count;
        if (try valuesOf(vm, ret.results, out[0..n])) |why| return .{ .diverged = why };
        return .{ .returned = .{ .outcome = .ok, .n = n } };
    }
}
