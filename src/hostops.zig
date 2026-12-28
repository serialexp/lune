//! Doc 86 §9.6: what an embedding host does to a VM, as VM-level
//! operations. `capi.zig`'s entries are built on these: each entry checks
//! its arguments, runs one or more operations, and turns what they return
//! into a status. A debug session's replay performs the same operations
//! from the log (the driver, `debug/travel.zig`), so a scratch VM goes
//! through exactly what the live one did.
//!
//! Every operation takes a `Mode`:
//! - `plain`: run it. The undebugged path, at no cost over what the C
//!   entry did before.
//! - `record`: run it, and log it (`hostrec.zig`). An operation that
//!   cannot run guest code is one record, logged once it is done, with its
//!   result. One that can is a `*_begin` record, logged before it starts,
//!   and a `*_end` with the outcome, after; whatever the guest code logs
//!   in between belongs to it. An outermost call into a closure runs as a
//!   host entry (`Vm.runHostEntry`), which a keyframe can be taken inside.
//! - `replay`: run it as `record` would, logging nothing. The driver has
//!   consumed the record and checks what the operation returns against it.
//!
//! The park (doc 59 §3.3) is part of the operations: each parks its own
//! arguments and results, the same way in every mode, so a replay's park
//! is the live run's without a record of its own. Only the idle clear is
//! logged (`parkClear`).
//!
//! Allocation failure is not deterministic. An operation whose record
//! cannot be logged before it starts does not run (`error.OutOfMemory`,
//! nothing changed). One that fails to allocate, or to log its record,
//! once it has changed the VM tells the session it lost the record
//! (`lost`), which treats it as a history barrier.

const std = @import("std");
const interp = @import("interp.zig");
const value = @import("value.zig");
const table = @import("table.zig");
const function = @import("function.zig");
const compiler = @import("compiler.zig");
const parser = @import("parser.zig");
const diag = @import("diag.zig");
const hostrec = @import("hostrec.zig");

const Vm = interp.Vm;
const Value = value.Value;
const Table = table.Table;
const Error = interp.Error;
const Val = hostrec.Val;
pub const Status = hostrec.Status;

/// What an operation fails with, as opposed to what the guest code it ran
/// did (`Outcome`): its record could not be logged before it started, or
/// it ran out of memory, and nothing changed; or a replay's rewind passed
/// through it on its way to the driver.
pub const OpError = error{ OutOfMemory, EffectLogLimit, DebugRewind };

pub const Mode = enum { plain, record, replay };

/// True when the VM is idle (no guest frames, no native reentry): the only
/// state in which the park may be cleared (doc 59 §3.3), and in which a
/// call is an outermost entry.
pub inline fn idle(vm: *const Vm) bool {
    return vm.depth == 0 and vm.native_reentry_depth == 0;
}

/// Root a value in the park. Appending never collects (the GC runs only at
/// VM allocation sites), so parking a value nothing else roots is safe
/// before anything allocates. The inline slots take the common one to
/// three values of an entry; the list is overflow only.
pub inline fn park(vm: *Vm, v: Value) error{OutOfMemory}!void {
    if (!v.isHeap()) return;
    if (vm.parked_inline_len < vm.parked_inline.len) {
        Value.storeWords(&vm.parked_inline[vm.parked_inline_len], v);
        vm.parked_inline_len += 1;
        return;
    }
    try vm.parked_results.append(vm.gpa, v);
}

/// `t[k] = v`, raw, for a key that is never nil or NaN (a string, an
/// index): only the allocation can fail.
fn rawSet(vm: *Vm, t: *Table, k: Value, v: Value) error{OutOfMemory}!void {
    t.set(vm.gpa, k, v) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TypeError => unreachable,
    };
}

/// The session lost a record of an operation that changed the VM: history
/// cannot reach back across it (a barrier, as an unrecordable native is).
fn lost(vm: *Vm) void {
    @branchHint(.cold);
    const d = vm.debug orelse return;
    const f = d.barrier orelse return;
    f(d.ctx, vm) catch {};
}

/// Log `rec` once its operation is done. A failure loses the record.
inline fn logDone(vm: *Vm, comptime mode: Mode, rec: hostrec.Record) void {
    if (mode != .record) return;
    interp.logHostRecord(vm, rec) catch lost(vm);
}

/// Log `rec` before its operation starts. A failure leaves the VM as it
/// was, and the operation does not run.
inline fn logFirst(vm: *Vm, comptime mode: Mode, rec: hostrec.Record) interp.LogError!void {
    if (mode != .record) return;
    try interp.logHostRecord(vm, rec);
}

/// Clear the park if the VM is idle. Every entry that may allocate or run
/// guest code starts with it (doc 59 §3.3).
pub fn parkClear(vm: *Vm, comptime mode: Mode) interp.LogError!void {
    if (!idle(vm)) return;
    // Doc 86 §9.6: where an idle keyframe goes, before the record.
    if (mode == .record) if (vm.debug) |d| if (d.idle) |f| try f(d.ctx, vm);
    try logFirst(vm, mode, .park_clear);
    clearPark(vm);
}

/// The clear itself, unlogged: the fast paths' (`capi.parkClearIfIdle`),
/// which run only unrecorded.
pub inline fn clearPark(vm: *Vm) void {
    vm.parked_inline_len = 0;
    vm.parked_results.clearRetainingCapacity();
}

/// Intern host bytes as a guest string, parked (`mh_string_new`).
pub fn intern(vm: *Vm, comptime mode: Mode, bytes: []const u8) error{OutOfMemory}!Value {
    const v = try vm.heap.internValue(bytes);
    park(vm, v) catch |e| {
        if (mode == .record) lost(vm);
        return e;
    };
    logDone(vm, mode, .{ .intern = .{ .bytes = bytes, .id = v.asHeap().id } });
    return v;
}

/// Copy host bytes into a new mutable guest `bytes` buffer, parked (`mh_bytes_new`).
pub fn bytesNew(vm: *Vm, comptime mode: Mode, data: []const u8) error{OutOfMemory}!Value {
    const b = try vm.heap.newBytesCopy(data);
    const v = Value.heap(&b.header);
    park(vm, v) catch |e| {
        if (mode == .record) lost(vm);
        return e;
    };
    logDone(vm, mode, .{ .bytes_new = .{ .bytes = data, .id = b.header.id } });
    return v;
}

/// A new empty table, parked (`mh_table_new`).
pub fn tableNew(vm: *Vm, comptime mode: Mode) error{OutOfMemory}!Value {
    const t = try vm.heap.newTable();
    const v = Value.heap(&t.header);
    park(vm, v) catch |e| {
        if (mode == .record) lost(vm);
        return e;
    };
    logDone(vm, mode, .{ .table_new = .{ .id = t.header.id } });
    return v;
}

/// Read the global `name`, parked (`mh_global_get`).
pub fn globalGet(vm: *Vm, comptime mode: Mode, name: []const u8) error{OutOfMemory}!Value {
    errdefer if (mode == .record) lost(vm);
    const key = try vm.heap.internValue(name);
    const v = vm.globals.get(key);
    try park(vm, v);
    logDone(vm, mode, .{ .global_get = .{ .name = name, .result = .of(v) } });
    return v;
}

/// Set the global `name` (`mh_global_set`). The globals table must not be
/// frozen; the caller refuses that before anything changes.
pub fn globalSet(vm: *Vm, comptime mode: Mode, name: []const u8, v: Value) error{OutOfMemory}!void {
    std.debug.assert(!vm.globals.isReadonly());
    errdefer if (mode == .record) lost(vm);
    try park(vm, v);
    const key = try vm.heap.internValue(name);
    try rawSet(vm, vm.globals, key, v);
    logDone(vm, mode, .{ .global_set = .{ .name = name, .val = .of(v) } });
}

/// Turn a grid table into row tables before the host touches it (doc 14:
/// a host access sees real row tables, never row views). Nothing to do,
/// and nothing logged, for any other table.
pub fn deflate(vm: *Vm, comptime mode: Mode, t: *Table) interp.LogError!void {
    if (!t.array.isGrid()) return;
    try logFirst(vm, mode, .{ .deflate = .{ .table = .of(Value.heap(&t.header)) } });
    vm.heap.deflateGrid(t) catch |e| {
        if (mode == .record) lost(vm);
        return e;
    };
}

/// `t`'s metatable or nil, parked (`mh_table_metatable_get`). `t` is
/// deflated already.
pub fn metatableGet(vm: *Vm, comptime mode: Mode, t: *Table) error{OutOfMemory}!Value {
    const v = if (t.metatable) |mt| Value.heap(&mt.header) else Value.nil();
    park(vm, v) catch |e| {
        if (mode == .record) lost(vm);
        return e;
    };
    logDone(vm, mode, .{ .metatable_get = .{ .table = .of(Value.heap(&t.header)), .result = .of(v) } });
    return v;
}

/// Set or (null) clear `t`'s metatable (`mh_table_metatable_set`). Both
/// tables are deflated already, and `t` is not frozen.
pub fn metatableSet(vm: *Vm, comptime mode: Mode, t: *Table, mt: ?*Table) interp.LogError!void {
    std.debug.assert(!t.isReadonly());
    try logFirst(vm, mode, .{ .metatable_set = .{
        .table = .of(Value.heap(&t.header)),
        .metatable = .of(if (mt) |m| Value.heap(&m.header) else Value.nil()),
    } });
    t.metatable = mt;
}

/// A ref packed as the host holds it: slot in the low 32 bits, the slot's
/// generation in the high 32.
pub inline fn refPack(idx: u32, gen: u32) u64 {
    return (@as(u64, gen) << 32) | idx;
}

/// The slot `ref` names, if it is still live.
pub fn refSlot(vm: *Vm, ref: u64) ?*Vm.HostRefSlot {
    const idx: usize = @as(u32, @truncate(ref));
    const gen: u32 = @truncate(ref >> 32);
    if (idx >= vm.host_refs.items.len) return null;
    const slot = &vm.host_refs.items[idx];
    if (slot.generation != gen) return null;
    return slot;
}

/// Hold `v` in a ref (`mh_ref_create`): a freed slot first, else a new one.
pub inline fn refCreate(vm: *Vm, comptime mode: Mode, v: Value) error{OutOfMemory}!u64 {
    const ref = try refCreateIn(vm, v);
    logDone(vm, mode, .{ .ref_create = .{ .val = .of(v), .ref = ref } });
    return ref;
}

inline fn refCreateIn(vm: *Vm, v: Value) error{OutOfMemory}!u64 {
    if (vm.host_ref_free_list.pop()) |idx| {
        const slot = &vm.host_refs.items[idx];
        slot.value = v;
        return refPack(idx, slot.generation);
    }
    const idx: u32 = @intCast(vm.host_refs.items.len);
    try vm.host_refs.append(vm.gpa, .{ .value = v, .generation = 0 });
    return refPack(idx, 0);
}

/// Free the live ref `ref`, whose slot is `slot` (`mh_ref_free`): the slot
/// holds nil and moves to the next generation, so the old ref misses from
/// now on.
pub inline fn refFree(vm: *Vm, comptime mode: Mode, slot: *Vm.HostRefSlot, ref: u64) interp.LogError!void {
    if (std.debug.runtime_safety) std.debug.assert(refSlot(vm, ref) == slot);
    try vm.host_ref_free_list.ensureUnusedCapacity(vm.gpa, 1);
    try logFirst(vm, mode, .{ .ref_free = .{ .ref = ref } });
    refFreeIn(vm, slot, ref);
}

fn refFreeIn(vm: *Vm, slot: *Vm.HostRefSlot, ref: u64) void {
    slot.value = Value.nil(); // freed slots hold nil, so no stale marks
    slot.generation +%= 1;
    vm.host_ref_free_list.appendAssumeCapacity(@truncate(ref));
}

/// What `iterNew` made: the refs that hold the table and its key order.
pub const Iter = struct { tbl_ref: u64, keys_ref: u64, count: usize };

/// Materialize `t`'s key order once (`mh_table_iter_new`, doc 59 §3.4):
/// the array part ascending, skipping nil holes, then the hash keys in
/// insertion order, exactly `next`'s order, into a fresh table held by a
/// ref, so one ref keeps the whole order alive. `tv` is the table `t`,
/// parked first, then deflated (the deflate is part of the operation, so it
/// is not logged on its own).
pub fn iterNew(vm: *Vm, comptime mode: Mode, tv: Value, t: *Table) error{OutOfMemory}!Iter {
    const gpa = vm.gpa;
    try park(vm, tv);
    errdefer if (mode == .record) lost(vm);
    if (t.array.isGrid()) try vm.heap.deflateGrid(t);
    const kt = try vm.heap.newTable();
    // The free below needs room in the free list, taken first.
    try vm.host_ref_free_list.ensureUnusedCapacity(gpa, 1);
    const keys_ref = try refCreateIn(vm, Value.heap(&kt.header));
    errdefer refFreeIn(vm, refSlot(vm, keys_ref).?, keys_ref);
    var count: usize = 0;
    {
        var i: usize = 0;
        const n = t.array.asize;
        while (i < n) : (i += 1) {
            if (t.array.get(i).isNil()) continue;
            try rawSet(vm, kt, Value.int(@intCast(count + 1)), Value.int(@intCast(i)));
            count += 1;
        }
    }
    {
        var it = t.hash.ordered();
        while (it.next()) |e| {
            try rawSet(vm, kt, Value.int(@intCast(count + 1)), e.key);
            count += 1;
        }
    }
    const tbl_ref = try refCreateIn(vm, tv);
    logDone(vm, mode, .{ .iter_new = .{ .table = .of(tv), .tbl_ref = tbl_ref, .keys_ref = keys_ref, .count = count } });
    return .{ .tbl_ref = tbl_ref, .keys_ref = keys_ref, .count = count };
}

/// One step of an iterator (`mh_table_iter_next`): the next pair whose
/// value is not nil, both parked, from position `idx.*` of `count`; keys
/// deleted since `iterNew` are skipped. `t` and `kt` are the tables the
/// two refs hold, deflated already. Null at the end.
pub fn iterNext(vm: *Vm, comptime mode: Mode, refs: Iter, t: *Table, kt: *Table, idx: *usize) error{OutOfMemory}!?[2]Value {
    const from = idx.*;
    var out: ?[2]Value = null;
    while (idx.* < refs.count) {
        idx.* += 1;
        const k = kt.get(Value.int(@intCast(idx.*)));
        const v = t.get(k);
        if (v.isNil()) continue;
        out = .{ k, v };
        break;
    }
    if (out) |pair| {
        errdefer if (mode == .record) lost(vm);
        try park(vm, pair[0]);
        try park(vm, pair[1]);
    }
    const pair = out orelse .{ Value.nil(), Value.nil() };
    logDone(vm, mode, .{ .iter_next = .{
        .tbl_ref = refs.tbl_ref,
        .keys_ref = refs.keys_ref,
        .idx = from,
        .next = idx.*,
        .done = out == null,
        .key = .of(pair[0]),
        .val = .of(pair[1]),
    } });
    return out;
}

/// A compiled chunk (`compile`): its index in `loaded_chunks`.
pub const Chunk = struct { index: u32, uses_tasks: bool };

/// Parse and compile `src` into a VM-owned chunk (`mh_compile`,
/// `mh_eval`; the `load()` recipe: VM-unique proto ids, the chunk and a
/// copy of the source owned by the VM until it is freed). Null when it
/// does not compile, with the diagnostics in `diags`. A failed compile
/// is logged too: the compiler interns the chunk's constants as it goes,
/// so it changes the heap even then.
pub fn compile(vm: *Vm, comptime mode: Mode, src: []const u8, name: []const u8, diags: *diag.Diagnostics) error{OutOfMemory}!?Chunk {
    errdefer if (mode == .record) lost(vm);
    const out = try compileIn(vm, src, name, diags);
    logDone(vm, mode, .{ .compile = .{
        .name = name,
        .source = src,
        .status = if (out == null) .compile_error else .ok,
        .chunk = if (out) |c| c.index else 0,
    } });
    return out;
}

fn compileIn(vm: *Vm, src: []const u8, name: []const u8, diags: *diag.Diagnostics) error{OutOfMemory}!?Chunk {
    const owned = try vm.gpa.allocSentinel(u8, src.len, 0);
    var owned_kept = false;
    defer if (!owned_kept) vm.gpa.free(owned);
    @memcpy(owned, src);

    var tree = parser.parse(vm.gpa, owned, diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer tree.deinit();
    if (diags.hasErrors()) return null;

    var chunk = compiler.compileWithOptions(vm.gpa, vm.heap, owned, tree.root, diags, .{
        .known_globals = &interp.builtin_global_names,
        .id_base = vm.next_proto_id,
        // Embedder chunks are vararg like `load()`ed ones (top-level `...`).
        .vararg_root = true,
        .chunk_name = name,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var chunk_kept = false;
    defer if (!chunk_kept) chunk.deinit();
    if (diags.hasErrors()) return null;

    // Name the top-level proto after the chunk, as `load()` does.
    chunk.proto.name = try chunk.arena.allocator().dupe(u8, name);
    // Append first, as `load()` does: on a failure neither is the VM's yet.
    try vm.appendLoadedChunk(.{ .chunk = chunk, .source = owned });
    owned_kept = true;
    chunk_kept = true;
    vm.next_proto_id += chunk.proto_count;
    return .{ .index = @intCast(vm.loaded_chunks.items.len - 1), .uses_tasks = chunk.uses_tasks };
}

/// A fresh closure of loaded chunk `index`'s root proto, to run it. Not
/// parked: the call that follows parks it before anything allocates.
pub fn closure(vm: *Vm, comptime mode: Mode, index: u32) error{OutOfMemory}!Value {
    const cl = try vm.heap.newClosure(vm.loaded_chunks.items[index].chunk.proto, 0);
    logDone(vm, mode, .{ .closure = .{ .chunk = index, .id = cl.header.id } });
    return Value.heap(&cl.header);
}

/// What a guest-running operation is told before a fault unwinds: the
/// faulting frames are still live, so the C entry renders its message
/// here. A replay passes none.
pub const FaultSink = struct {
    ctx: *anyopaque,
    fault: *const fn (ctx: *anyopaque, vm: *Vm, err: Error) void,
};

/// A guest-running operation's outcome: its status, and for `fatal` the
/// error, which the C entry reports.
pub const Outcome = struct {
    status: Status,
    err: ?Error = null,
};

/// Settle a fault from guest code run at `entry_depth`/`entry_top`: run the
/// guest code it has left to run (`Vm.escapeHostEntry`), tell the sink
/// while the frames are live, then restore the boundary, also for a fault
/// that leaves the VM unusable (it can still be freed). A replay's rewind is
/// not a fault: it goes on up to the driver (C3).
fn settle(vm: *Vm, raised: Error, entry_depth: u32, entry_top: usize, sink: ?FaultSink) OpError!Outcome {
    const prev_fault = vm.swapUncaughtFault(null);
    defer vm.restoreUncaughtFault(prev_fault);
    const err = vm.escapeHostEntry(entry_depth, raised);
    if (err == error.DebugRewind) return error.DebugRewind;
    if (sink) |s| s.fault(s.ctx, vm, err);
    const status: Status = switch (err) {
        // Doc 65 §7 (Q6): `os.exit` ends the program, never the host.
        error.Exit => .exit,
        // Doc 86 §9.6: refused before any frame was pushed.
        error.GuestCallRefused => .refused,
        // Doc 86 §9.4: not a fault; the entry's boundary is restored.
        error.DebugTerminated => .terminated,
        else => if (interp.catchable(err)) .raised else .fatal,
    };
    vm.pending_error = null;
    // Doc 61 §4.2: a host entry at depth > 0 runs inside a host function,
    // whose frame was in flight at entry; an error only leaves flags set.
    std.debug.assert(status != .raised or entry_depth == 0 or vm.frames[entry_depth - 1].in_flight);
    vm.unwindTo(entry_depth, entry_top);
    return .{ .status = status, .err = if (status == .fatal) err else null };
}

/// `t[k]`, metamethods included (`mh_table_get`), parked.
pub fn indexGet(vm: *Vm, comptime mode: Mode, t: Value, k: Value, sink: ?FaultSink) OpError!struct { Outcome, Value } {
    try logFirst(vm, mode, .{ .index_get_begin = .{ .table = .of(t), .key = .of(k) } });
    var out: Outcome = .{ .status = .ok };
    var v = Value.nil();
    run: {
        park(vm, t) catch {
            out.status = .oom;
            break :run;
        };
        park(vm, k) catch {
            out.status = .oom;
            break :run;
        };
        const ed = vm.depth;
        const et = vm.stack_top;
        v = vm.indexGet(t, k) catch |e| {
            out = try settle(vm, e, ed, et, sink);
            v = Value.nil();
            break :run;
        };
        park(vm, v) catch {
            out.status = .oom;
            v = Value.nil();
        };
    }
    if (out.status == .oom and mode == .record) lost(vm);
    logDone(vm, mode, .{ .index_get_end = .{ .status = out.status, .result = .of(v) } });
    return .{ out, v };
}

/// `t[k] = v`, metamethods included (`mh_table_set`).
pub fn indexSet(vm: *Vm, comptime mode: Mode, t: Value, k: Value, v: Value, sink: ?FaultSink) OpError!Outcome {
    try logFirst(vm, mode, .{ .index_set_begin = .{ .table = .of(t), .key = .of(k), .val = .of(v) } });
    var out: Outcome = .{ .status = .ok };
    run: {
        for ([_]Value{ t, k, v }) |x| park(vm, x) catch {
            out.status = .oom;
            break :run;
        };
        const ed = vm.depth;
        const et = vm.stack_top;
        vm.indexSet(t, k, v) catch |e| {
            out = try settle(vm, e, ed, et, sink);
        };
    }
    if (out.status == .oom and mode == .record) lost(vm);
    logDone(vm, mode, .{ .index_set_end = .{ .status = out.status } });
    return out;
}

/// What a call calls: a value, or the task library's function `f`, which
/// the call loads the library to find.
pub const Target = union(enum) {
    value: Value,
    task: Vm.TaskFn,
};

/// A call's outcome and how many results it wrote.
pub const CallOutcome = struct {
    outcome: Outcome,
    produced: usize = 0,
};

/// Call `target(args...)` protected (an entry's call, a tick, a task
/// function, a settle), writing up to `results.len` results, each parked.
/// The callee and the arguments are parked first, so the task library's
/// load cannot collect them. Recorded and replayed, an outermost call into
/// a closure runs as a host entry (`Vm.runHostEntry`), so a keyframe can
/// be taken inside it; its `begin` is the call's `call_begin`, which in a
/// replay the driver has just consumed (the cursor is past it).
pub fn call(vm: *Vm, comptime mode: Mode, target: Target, args: []const Value, results: []Value, sink: ?FaultSink) OpError!CallOutcome {
    const begin = switch (mode) {
        .record => vm.effect_log.len(),
        .replay => vm.effect_cursor - 1,
        .plain => 0,
    };
    try logFirst(vm, mode, .{ .call_begin = .{
        .target = switch (target) {
            .value => |v| .{ .value = .of(v) },
            .task => |f| .{ .task = @intFromEnum(f) },
        },
        .args = .of(args),
        .want = @intCast(results.len),
    } });
    const out = try callIn(vm, mode, target, args, results, sink, begin);
    if (out.outcome.status == .oom and mode == .record) lost(vm);
    logDone(vm, mode, .{ .call_end = .{
        .status = out.outcome.status,
        .results = .of(results[0..out.produced]),
    } });
    return out;
}

inline fn callIn(vm: *Vm, comptime mode: Mode, target: Target, args: []const Value, results: []Value, sink: ?FaultSink, begin: usize) OpError!CallOutcome {
    switch (target) {
        .value => |v| park(vm, v) catch return .{ .outcome = .{ .status = .oom } },
        .task => {},
    }
    for (args) |a| park(vm, a) catch return .{ .outcome = .{ .status = .oom } };
    const entry_depth = vm.depth;
    const entry_top = vm.stack_top;
    const callee = switch (target) {
        .value => |v| v,
        .task => |f| vm.taskFn(f) catch |e| return .{ .outcome = try settle(vm, e, entry_depth, entry_top, sink) },
    };
    var produced: usize = 0;
    if (mode != .plain and idle(vm) and vm.current == null and callee.isHeap() and callee.heapType() == .function) {
        const cl = function.Closure.fromHeader(callee.asHeap());
        const base = vm.pushHostCall(cl, args) catch |e| return .{ .outcome = try settle(vm, e, entry_depth, entry_top, sink) };
        const fr = vm.runHostEntry(.{ .entry_top = entry_top, .base = base, .want = results.len, .begin = begin }) catch |e|
            return .{ .outcome = try settle(vm, e, entry_depth, entry_top, sink) };
        produced = entryResults(vm, fr, base, entry_top, results);
    } else {
        const raises_before = if (vm.debug) |d| d.raises else 0;
        produced = vm.callValue(callee, args, results) catch |e| {
            // Doc 86 §9.4: a native the call ran raised out of itself, past
            // no dispatch, so the session hears of it here, before the
            // frames a stop would show unwind (`onNativeRaise`).
            if (e != error.DebugRewind) if (vm.debug) |d| d.onNativeRaise(vm, callee, raises_before, e, vm.pending_error);
            return .{ .outcome = try settle(vm, e, entry_depth, entry_top, sink) };
        };
        std.debug.assert(vm.pending_error == null);
    }
    return parkResults(vm, results[0..produced]);
}

/// A call's results, parked as the call returns them.
fn parkResults(vm: *Vm, results: []Value) CallOutcome {
    for (results) |*r| park(vm, Value.loadWords(r)) catch return .{ .outcome = .{ .status = .oom } };
    return .{ .outcome = .{ .status = .ok }, .produced = results.len };
}

/// The results of an outermost host entry that returned `fr`, copied into
/// `results`, and the stack given back to the host. The boundary frame is
/// popped but `stack_top` still covers its window, so the result registers
/// are live: copy out, then shrink.
fn entryResults(vm: *Vm, fr: interp.FrameResult, base: usize, entry_top: usize, results: []Value) usize {
    std.debug.assert(vm.pending_error == null);
    const produced = @min(@as(usize, fr.count), results.len);
    const w = vm.frameWindow(base + fr.reg, produced);
    for (results[0..produced], 0..) |*r, k| Value.storeWords(r, w.get(k));
    vm.stack_top = entry_top;
    return produced;
}

/// Doc 86 §9.6: finish the outermost host entry a VM restored from a
/// keyframe was taken inside (`Vm.host_entry`), as the live `call` did
/// after its run: the restored stack runs to the entry's boundary
/// (`Vm.resumeHostEntry`), and the results are parked. `results` holds the
/// entry's `want`. A replay only: its `call_end` follows in the log.
pub fn resumeEntry(vm: *Vm, results: []Value) OpError!CallOutcome {
    const entry = vm.host_entry.?;
    std.debug.assert(results.len == entry.want);
    const fr = vm.resumeHostEntry() catch |e| return .{ .outcome = try settle(vm, e, 0, entry.entry_top, null) };
    return parkResults(vm, results[0..entryResults(vm, fr, entry.base, entry.entry_top, results)]);
}

/// How `register` ended.
pub const Registered = enum {
    ok,
    /// The Native could not be allocated: nothing changed, and the caller
    /// still owns the binding.
    no_native,
    /// The global or module table is frozen (doc 76 §5). The Native was
    /// made, and its sweep releases the binding.
    readonly,
};

/// Make the Native of host function `binding` and install it as `name`
/// (`mh_register_fn`): a global, or `module.field` of a module table. The
/// caller has checked the name.
pub fn register(vm: *Vm, comptime mode: Mode, binding: *function.HostBinding, name: []const u8) error{OutOfMemory}!Registered {
    const native = vm.heap.newHostNative(binding) catch return .no_native;
    errdefer if (mode == .record) lost(vm);
    const nv = Value.heap(&native.header);
    const out: Registered = blk: {
        if (std.mem.indexOfScalar(u8, name, '.')) |dot| {
            const tbl = vm.getOrCreateModuleTable(name[0..dot]) catch return error.OutOfMemory;
            if (tbl.isReadonly()) break :blk .readonly;
            const fkey = try vm.heap.internValue(name[dot + 1 ..]);
            try rawSet(vm, tbl, fkey, nv);
        } else {
            if (vm.globals.isReadonly()) break :blk .readonly;
            const key = try vm.heap.internValue(name);
            try rawSet(vm, vm.globals, key, nv);
        }
        break :blk .ok;
    };
    logDone(vm, mode, .{ .register = .{
        .registration = binding.registration,
        .kind = @intFromEnum(binding.kind),
        .name = name,
        .status = if (out == .readonly) .readonly else .ok,
    } });
    return out;
}

/// Set (or, null, clear) the host's wait (`mh_set_wait_fn`).
pub fn setWait(vm: *Vm, comptime mode: Mode, hw: ?*interp.HostWait) interp.LogError!void {
    try logFirst(vm, mode, .{ .set_wait = .{ .on = hw != null } });
    vm.host_wait = hw;
}

/// A full collection (`mh_collect`).
pub fn collect(vm: *Vm, comptime mode: Mode) interp.LogError!void {
    try logFirst(vm, mode, .collect);
    vm.collect();
}

/// The guest called host function `registration` (an `MH_FN_EFFECT` one,
/// or the wait function, `hostrec.wait_registration`) with `args`. Logged
/// only: the call is the host's.
pub fn hostCall(vm: *Vm, registration: u64, args: []const Value) interp.LogError!void {
    try logFirst(vm, .record, .{ .host_call = .{ .registration = registration, .args = .of(args) } });
}

/// What the host call `hostCall` logged ended with.
pub fn hostReturn(vm: *Vm, outcome: hostrec.HostOutcome, results: []const Value, message: []const u8) void {
    logDone(vm, .record, .{ .host_return = .{ .outcome = outcome, .results = .of(results), .message = message } });
}
