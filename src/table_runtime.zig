//! Shared non-collecting table helpers for both trace executors.
const std = @import("std");
const arith = @import("arith.zig");
const arr = @import("array.zig");
const hash_part = @import("hash_part.zig");
const string_mod = @import("string.zig");
const table = @import("table.zig");
const object = @import("object.zig");
const Value = @import("value.zig").Value;
const Heap = @import("gc.zig").Heap;

comptime {
    // `tnextStep` returns either `&HashPart.Node` (hash entries) or
    // `&[2]Value` (array entries) so `kvload` reads `[ptr + 0]` (key) and
    // `[ptr + 16]` (val) identically without branching on source.
    std.debug.assert(@sizeOf(hash_part.Node) == @sizeOf([2]Value));
    std.debug.assert(@offsetOf(hash_part.Node, "key_tag") == @offsetOf(Value, "tag"));
    std.debug.assert(@offsetOf(hash_part.Node, "key_payload") == @offsetOf(Value, "payload"));
    std.debug.assert(@offsetOf(hash_part.Node, "value") == @sizeOf(Value));
    std.debug.assert(@sizeOf(hash_part.IterKey) == 24);
    std.debug.assert(@offsetOf(hash_part.IterKey, "slot") == 16);
}

/// C-ABI status for the Doc 45 D5 effect shims and the doc 63 host-call shim.
/// An int enum (not a Zig error union) so native code can branch on a
/// register value. Ordinals are pinned (test below): executors carry them
/// raw in `ExecResult.runtime_error`, and the dispatcher decodes them with
/// `toError`.
pub const Status = enum(u32) {
    ok = 0,
    /// A VM allocation, or the host-call shim's `host_out`, failed.
    out_of_memory = 1,
    /// Reserved for `tset` (metatable/type refusal); `tnew` never returns it.
    /// Doc 63: the host returned a malformed value.
    type_error = 2,
    /// Doc 63: the host failed; the VM already holds the pending error value,
    /// located at the call.
    lua_error = 3,
    /// Doc 63: `host_out` is exhausted.
    stack_overflow = 4,
    /// Doc 63: an entry nested in the host call ended with an error nothing
    /// may catch (`os.exit`, a fatal one), which ends the caller too. The
    /// error itself is in the trace state's `host_error`.
    uncatchable = 5,
};

/// The guest error a failure status raises, located at the failing
/// bytecode. Exactly tier-0's error for the same failure: an OOM is
/// uncatchable (doc 45 D5), and a host's `lua_error` leaves its pending value
/// to the VM. `.ok` is not a failure, and `.uncatchable` is the VM's to
/// decode (`Vm.raisedError`).
pub fn toError(status: Status) error{ OutOfMemory, TypeError, LuaError, StackOverflow } {
    return switch (status) {
        .ok, .uncatchable => unreachable,
        .out_of_memory => error.OutOfMemory,
        .type_error => error.TypeError,
        .lua_error => error.LuaError,
        .stack_overflow => error.StackOverflow,
    };
}

/// Doc 45 D3/D5: the `tnew` effect — allocate one fresh empty table and
/// register it with the heap. EXACTLY one `Heap.newTable` call: on success
/// one GC object is linked and `next_obj_id` advances once; on OOM nothing
/// is linked, nothing advances, and NO collection or retry happens here —
/// the executor exits `.raise` and tier-0 propagates the uncatchable
/// OOM (D5: partial heap preserved, no rollback). GC headroom is the
/// caller's problem: `guard_gc` (aux = the trace's alloc bound) already
/// proved the budget at the loop head, so this shim never collects.
pub noinline fn tnew(heap: *Heap, out: **table.Table) callconv(.c) Status {
    const t = heap.newTable() catch return .out_of_memory;
    out.* = t;
    return .ok;
}

/// Same publication and failure contract, with the interpreter's reservation.
pub noinline fn tnewSized(heap: *Heap, out: **table.Table, nhash: u32) callconv(.c) Status {
    const t = heap.newTableSized(nhash) catch return .out_of_memory;
    out.* = t;
    return .ok;
}

/// Positional constructor store (`set_list`) on a non-grid, writable,
/// metatable-free table. Values `0..n-1` are staged in `heap.fmt_args`. Runs
/// the exact same `Table.storeRun` + tail `Table.set` sequence as tier-0
/// `opSetList`, so the resulting array lane, capacity, `frozen` bit, and OOM
/// point match tier 0 for any runtime values.
pub noinline fn tsetRun(
    heap: *Heap,
    header: *object.GcHeader,
    k0: i64,
    n: u32,
) callconv(.c) Status {
    const Run = struct {
        args: []const Value,
        pub fn get(self: @This(), idx: usize) Value {
            return self.args[idx];
        }
    };
    const gc_mod = @import("gc.zig");
    const t = table.Table.fromHeader(header);
    const count: usize = n;
    std.debug.assert(count >= 1 and count <= gc_mod.stage_max);
    const vals: Run = .{ .args = heap.fmt_args[0..count] };
    const stored = t.storeRun(heap.gpa, k0, vals, count) catch |e| return switch (e) {
        error.OutOfMemory => .out_of_memory,
        error.TypeError => .type_error,
    };
    var i: usize = 0;
    while (i < stored) : (i += 1) heap.writeBarrier(&t.header, vals.get(i));
    while (i < count) : (i += 1) {
        const val = vals.get(i);
        t.set(heap.gpa, Value.int(k0 + @as(i64, @intCast(i))), val) catch |e| return switch (e) {
            error.OutOfMemory => .out_of_memory,
            error.TypeError => .type_error,
        };
        heap.writeBarrier(&t.header, val);
    }
    return .ok;
}

/// Doc 45 D3/D5: general table store `t[k] = v` on a non-grid, writable,
/// metatable-free (or raw) table. Executes `Table.set` + `Heap.writeBarrier`
/// exactly once (matching tier-0 `newindexResolve`). On OOM, preserves the
/// partial heap with no retry; on nil/NaN key, returns `.type_error` with no
/// mutation.
pub noinline fn tset(
    heap: *Heap,
    header: *object.GcHeader,
    key_tag_bits: u64,
    key_payload_bits: u64,
    val_tag_bits: u64,
    val_payload_bits: u64,
) callconv(.c) Status {
    const t = table.Table.fromHeader(header);
    const key = Value{
        .tag = @enumFromInt(@as(u8, @truncate(key_tag_bits))),
        .payload = .{ .bits = key_payload_bits },
    };
    const val = Value{
        .tag = @enumFromInt(@as(u8, @truncate(val_tag_bits))),
        .payload = .{ .bits = val_payload_bits },
    };
    t.set(heap.gpa, key, val) catch |e| return switch (e) {
        error.OutOfMemory => .out_of_memory,
        error.TypeError => .type_error,
    };
    heap.writeBarrier(&t.header, val);
    return .ok;
}

/// Shallow table clone (`table.clone(t)`): allocates one fresh table via
/// `Heap.cloneTable` (budget = 1). Caller proved `src` is a non-grid table
/// without a protected `__metatable`.
pub noinline fn tclone(heap: *Heap, src_hdr: *object.GcHeader, out: **table.Table) callconv(.c) Status {
    const copy = heap.cloneTable(table.Table.fromHeader(src_hdr)) catch return .out_of_memory;
    out.* = copy;
    return .ok;
}

/// Tri-state C-ABI status for precise table mutators (`tinsert`/`tremove`/
/// `tmove`/`tsort`):
/// - `0x000` = `.ok` (mutation succeeded)
/// - `0x001` = `.out_of_memory` (hard OOM → `.raise`, never retried)
/// - `0x100` = `.decline` (pre-mutation validation failed → `.committed`,
///   zero mutation performed; low byte is 0 so native `test ecx, ecx; movzx
///   rcx, cl; jnz exit` maps `.decline` → `runtime_error = 0` and `.out_of_memory`
///   → `runtime_error = 1` in 3 instructions).
pub const MutStatus = enum(u32) {
    ok = 0,
    out_of_memory = 1,
    decline = 0x100,
};

pub const REMOVE_DISCARD_SPEC: i32 = 0xFFFF;

/// `table.insert(t, v)` — append `v` at `#t + 1`.
pub noinline fn tinsertAppend(
    heap: *Heap,
    header: *object.GcHeader,
    val_tag_bits: u64,
    val_payload_bits: u64,
) callconv(.c) MutStatus {
    const t = table.Table.fromHeader(header);
    if (t.isReadonly()) return .decline;
    const val = Value{
        .tag = @enumFromInt(@as(u8, @truncate(val_tag_bits))),
        .payload = .{ .bits = val_payload_bits },
    };
    const n = t.length();
    t.set(heap.gpa, Value.int(n + 1), val) catch return .out_of_memory;
    heap.writeBarrier(&t.header, val);
    return .ok;
}

/// `table.insert(t, pos, v)` — validate `1 <= pos <= #t + 1` and writable
/// BEFORE mutating, shift `t[pos..#t]` up by one, and store `v` at `pos`.
pub noinline fn tinsertAt(
    heap: *Heap,
    header: *object.GcHeader,
    pos: i64,
    val_tag_bits: u64,
    val_payload_bits: u64,
) callconv(.c) MutStatus {
    const t = table.Table.fromHeader(header);
    const n = t.length();
    if (pos < 1 or pos > n + 1 or t.isReadonly()) return .decline;
    const val = Value{
        .tag = @enumFromInt(@as(u8, @truncate(val_tag_bits))),
        .payload = .{ .bits = val_payload_bits },
    };
    var i = n;
    while (i >= pos) : (i -= 1) {
        t.set(heap.gpa, Value.int(i + 1), t.getInt(i)) catch return .out_of_memory;
    }
    t.set(heap.gpa, Value.int(pos), val) catch return .out_of_memory;
    heap.writeBarrier(&t.header, val);
    return .ok;
}

/// `table.remove(t[, pos])` — validate bounds, writable, and expected result
/// tag/heap-type BEFORE mutating. On `.ok` with `expect_spec != REMOVE_DISCARD_SPEC`,
/// writes the removed `Value` into `heap.next_pair[0]`.
pub noinline fn tremove(
    heap: *Heap,
    header: *object.GcHeader,
    has_pos: u64,
    pos_in: i64,
    expect_spec: u64,
) callconv(.c) MutStatus {
    const t = table.Table.fromHeader(header);
    const size = t.length();
    const pos: i64 = if (has_pos != 0) pos_in else size;
    if (pos != size and (pos < 1 or pos > size + 1)) return .decline;
    if (t.isReadonly()) return .decline;
    const removed = t.getInt(pos);
    if (expect_spec != @as(u64, @intCast(REMOVE_DISCARD_SPEC))) {
        const exp_tag: u8 = @truncate(expect_spec);
        if (@intFromEnum(removed.tag) != exp_tag) return .decline;
        if (removed.isHeap()) {
            const exp_ht: u8 = @truncate(expect_spec >> 8);
            if (exp_ht != 0xFF and @intFromEnum(removed.heapType()) != exp_ht) return .decline;
        }
    }
    var i = pos;
    while (i < size) : (i += 1) {
        t.set(heap.gpa, Value.int(i), t.getInt(i + 1)) catch return .out_of_memory;
    }
    t.set(heap.gpa, Value.int(i), Value.nil()) catch return .out_of_memory;
    if (expect_spec != @as(u64, @intCast(REMOVE_DISCARD_SPEC))) {
        heap.next_pair[0] = removed;
    }
    return .ok;
}

/// `table.move(a1, f, e, tpos[, a2])` — reads `(f, e)` from `heap.join_parts[0..2]`
/// (staged by `IrOp.tbounds`), validates overflow + writable BEFORE mutating,
/// and copies `a1[f..e]` into `a2[tpos..]` with write barriers.
pub noinline fn tmove(
    heap: *Heap,
    src_hdr: *object.GcHeader,
    dst_hdr: *object.GcHeader,
    tpos: i64,
) callconv(.c) MutStatus {
    const f: i64 = @bitCast(heap.join_parts[0]);
    const e: i64 = @bitCast(heap.join_parts[1]);
    if (e < f) return .ok;
    if (!(f > 0 or e < std.math.maxInt(i64) + f)) return .decline;
    if (tpos > std.math.maxInt(i64) - (e - f)) return .decline;
    const a1 = table.Table.fromHeader(src_hdr);
    const a2 = table.Table.fromHeader(dst_hdr);
    if (a2.isReadonly()) return .decline;
    if (tpos > e or tpos <= f or a1 != a2) {
        var i: i64 = 0;
        while (i <= e - f) : (i += 1) {
            const v = a1.getInt(f + i);
            a2.set(heap.gpa, Value.int(tpos + i), v) catch return .out_of_memory;
            heap.writeBarrier(&a2.header, v);
        }
    } else {
        var i: i64 = e - f;
        while (i >= 0) : (i -= 1) {
            const v = a1.getInt(f + i);
            a2.set(heap.gpa, Value.int(tpos + i), v) catch return .out_of_memory;
            heap.writeBarrier(&a2.header, v);
        }
    }
    return .ok;
}

/// Exact 1-based heapsort on a dense packed numeric array (`ptr[1..n+1]`),
/// matching `stdlib/table.zig:SortState` comparison and swap order identically.
fn heapsortPacked(comptime T: type, ptr: [*]T, n: usize) void {
    var start: usize = n >> 1;
    while (start >= 1) : (start -= 1) {
        var root = start;
        while (root * 2 <= n) {
            var child = root * 2;
            if (child + 1 <= n and ptr[child] < ptr[child + 1]) child += 1;
            if (!(ptr[root] < ptr[child])) break;
            const tmp = ptr[root];
            ptr[root] = ptr[child];
            ptr[child] = tmp;
            root = child;
        }
    }
    var end: usize = n;
    while (end > 1) : (end -= 1) {
        const tmp0 = ptr[1];
        ptr[1] = ptr[end];
        ptr[end] = tmp0;
        var root: usize = 1;
        const lim = end - 1;
        while (root * 2 <= lim) {
            var child = root * 2;
            if (child + 1 <= lim and ptr[child] < ptr[child + 1]) child += 1;
            if (!(ptr[root] < ptr[child])) break;
            const tmp = ptr[root];
            ptr[root] = ptr[child];
            ptr[child] = tmp;
            root = child;
        }
    }
}

/// `table.sort(t)` (default `<` comparator) — verifies writable and all
/// elements `1..#t` are raw-comparable (all numbers or all strings) BEFORE
/// mutating; declines to tier-0 for `__lt` metamethods or type errors.
pub noinline fn tsort(heap: *Heap, header: *object.GcHeader) callconv(.c) MutStatus {
    const t = table.Table.fromHeader(header);
    if (t.isReadonly()) return .decline;
    const n = t.length();
    if (n < 2) return .ok;
    const nu: usize = @intCast(n);

    // Fast path: dense packed numeric array with no hash entries and no holes in 1..n.
    if (t.hash.count() == 0 and nu < t.array.asize and t.array.lane.scalarPresenceLane()) {
        const pres = t.array.present.?;
        var all_present = true;
        var k: usize = 1;
        while (k <= nu) : (k += 1) {
            if ((pres[k >> 3] & (@as(u8, 1) << @intCast(k & 7))) == 0) {
                all_present = false;
                break;
            }
        }
        if (all_present) {
            const raw = t.array.data.?;
            switch (t.array.lane) {
                .i8 => heapsortPacked(i8, @ptrCast(raw), nu),
                .u8 => heapsortPacked(u8, raw, nu),
                .i16 => heapsortPacked(i16, @ptrCast(raw), nu),
                .i32 => heapsortPacked(i32, @ptrCast(raw), nu),
                .i64 => heapsortPacked(i64, @ptrCast(raw), nu),
                .f64 => heapsortPacked(f64, @ptrCast(raw), nu),
                else => unreachable,
            }
            return .ok;
        }
        return .decline;
    }

    // General path: verify all 1..n are all-numbers or all-strings before mutating.
    const v1 = t.getInt(1);
    const is_num = v1.isNumber();
    const is_str = v1.isHeap() and v1.heapType() == .string;
    if (!is_num and !is_str) return .decline;
    var k: i64 = 2;
    while (k <= n) : (k += 1) {
        const vk = t.getInt(k);
        if (is_num) {
            if (!vk.isNumber()) return .decline;
        } else {
            if (!(vk.isHeap() and vk.heapType() == .string)) return .decline;
        }
    }

    // Exact `SortState` heapsort over `t[1..n]`.
    var start: i64 = @divTrunc(n, 2);
    while (start >= 1) : (start -= 1) {
        var root = start;
        while (root * 2 <= n) {
            var child = root * 2;
            if (child + 1 <= n) {
                const l = t.getInt(child);
                const r = t.getInt(child + 1);
                if (rawLessChecked(is_num, l, r)) child += 1;
            }
            const vr = t.getInt(root);
            const vc = t.getInt(child);
            if (!rawLessChecked(is_num, vr, vc)) break;
            t.set(heap.gpa, Value.int(root), vc) catch return .out_of_memory;
            t.set(heap.gpa, Value.int(child), vr) catch return .out_of_memory;
            root = child;
        }
    }
    var end: i64 = n;
    while (end > 1) : (end -= 1) {
        const v1s = t.getInt(1);
        const ves = t.getInt(end);
        t.set(heap.gpa, Value.int(1), ves) catch return .out_of_memory;
        t.set(heap.gpa, Value.int(end), v1s) catch return .out_of_memory;
        var root: i64 = 1;
        const lim = end - 1;
        while (root * 2 <= lim) {
            var child = root * 2;
            if (child + 1 <= lim) {
                const l = t.getInt(child);
                const r = t.getInt(child + 1);
                if (rawLessChecked(is_num, l, r)) child += 1;
            }
            const vr = t.getInt(root);
            const vc = t.getInt(child);
            if (!rawLessChecked(is_num, vr, vc)) break;
            t.set(heap.gpa, Value.int(root), vc) catch return .out_of_memory;
            t.set(heap.gpa, Value.int(child), vr) catch return .out_of_memory;
            root = child;
        }
    }
    return .ok;
}

inline fn rawLessChecked(is_num: bool, l: Value, r: Value) bool {
    if (is_num) return arith.lt(l, r) catch unreachable;
    const sl = string_mod.String.fromHeader(l.asHeap()).bytes();
    const sr = string_mod.String.fromHeader(r.asHeap()).bytes();
    return std.mem.order(u8, sl, sr) == .lt;
}

test "effect-shim status ABI ordinals" {
    // `ExecResult.runtime_error` carries these raw; the future native exit
    // stub bakes the shim's return register verbatim — pin the ABI.
    try std.testing.expectEqual(@as(u32, 0), @intFromEnum(Status.ok));
    try std.testing.expectEqual(@as(u32, 1), @intFromEnum(Status.out_of_memory));
    try std.testing.expectEqual(@as(u32, 2), @intFromEnum(Status.type_error));
    // Doc 63 §5.8: the host-call statuses.
    try std.testing.expectEqual(@as(u32, 3), @intFromEnum(Status.lua_error));
    try std.testing.expectEqual(@as(u32, 4), @intFromEnum(Status.stack_overflow));
    try std.testing.expectEqual(@as(u32, 5), @intFromEnum(Status.uncatchable));
    try std.testing.expectEqual(@as(usize, 6), std.enums.values(Status).len);
}

test "every failure status decodes to tier-0's error" {
    try std.testing.expectEqual(error.OutOfMemory, toError(.out_of_memory));
    try std.testing.expectEqual(error.TypeError, toError(.type_error));
    try std.testing.expectEqual(error.LuaError, toError(.lua_error));
    try std.testing.expectEqual(error.StackOverflow, toError(.stack_overflow));
}

/// Absence is a full lookup, not an array-bounds predicate: an out-of-array
/// integer may be hash-resident. A raw lookup: whether the table may carry a
/// metatable is the dominating `guard_table`'s to decide (doc 77 §4.1), and
/// a `guard_absent` on a metatable itself (`mt.__index`, doc 77 §5.3) asks
/// exactly the raw question. No allocation, mutation or collection.
pub fn isAbsent(header: *object.GcHeader, key: Value) bool {
    if (header.type != .table) return false;
    return table.Table.fromHeader(header).get(key).isNil();
}

pub noinline fn absentInt(header: *object.GcHeader, key: i64) callconv(.c) u64 {
    return @intFromBool(isAbsent(header, Value.int(key)));
}

pub noinline fn absentString(header: *object.GcHeader, key: *object.GcHeader) callconv(.c) u64 {
    return @intFromBool(isAbsent(header, Value.heap(key)));
}

/// Non-allocating `next(t, ctrl)` step for `IrOp.tnext` (shared by tier-1a
/// `irinterp` and tier-1b native fallback).
///
/// Return value:
/// - `0`: decline / must side-exit (non-table, grid to deflate, or hash view
///        needs building or freeing: `live != 0 and !iter_valid`, or
///        `live == 0 and iter_keys != null`).
/// - `1`: clean EOF (no next entry, no allocation/free needed).
/// - `>= 2`: aligned pointer (`*const [2]Value` / `*const HashPart.Node`) where
///        `[0]` is key and `[1]` is value. Hash entries return `&nodes[slot]`
///        directly (zero copy); array entries populate `pair_buf`.
pub fn tnextStep(pair_buf: *[2]Value, header: *object.GcHeader, ctrl: Value) usize {
    if (header.type != .table) return 0;
    const t = table.Table.fromHeader(header);
    if (t.array.isGrid()) return 0;

    const n: i64 = @intCast(t.array.asize);
    const nctrl = table.normalizeKey(ctrl);

    var start: i64 = undefined;
    var in_array = true;
    if (nctrl.isNil()) {
        start = 0;
    } else if (nctrl.isInt() and arr.ArrayPart.inArray(nctrl.asInt(), t.array.asize)) {
        start = nctrl.asInt() + 1;
    } else {
        in_array = false;
    }

    if (in_array) {
        var i = start;
        while (i < n) : (i += 1) {
            const v = t.array.get(@intCast(i));
            if (!v.isNil()) {
                pair_buf[0] = Value.int(i);
                pair_buf[1] = v;
                return @intFromPtr(pair_buf);
            }
        }
        return hashNextBuilt(t, null);
    }
    return hashNextBuilt(t, nctrl);
}

inline fn hashNextBuilt(t: *table.Table, ctrl: ?Value) usize {
    if (t.hash.live == 0) {
        return if (t.hash.iter_keys == null) 1 else 0;
    }
    if (!t.hash.iter_valid) return 0;
    const node = t.hash.nextLiveBuilt(ctrl) orelse return 1;
    return @intFromPtr(node);
}

pub noinline fn tnextRuntime(
    heap: *Heap,
    header: *object.GcHeader,
    ctrl_tag_bits: u64,
    ctrl_payload_bits: u64,
) callconv(.c) usize {
    const ctrl = Value{
        .tag = @enumFromInt(@as(u8, @truncate(ctrl_tag_bits))),
        .payload = .{ .bits = ctrl_payload_bits },
    };
    return tnextStep(&heap.next_pair, header, ctrl);
}

test "tsetRun: chooses exact lane, cap, and frozen at runtime for mixed, narrow, and nil-hole runs" {
    const testing = std.testing;
    const mem = @import("mem.zig");
    var tracker = mem.TrackingAllocator.init(testing.allocator);
    var heap = Heap.init(tracker.allocator());
    defer heap.deinit();

    var child: *table.Table = undefined;
    try testing.expectEqual(Status.ok, tnew(&heap, &child));

    // Mixed int + table + table: one Table alloc + one ArrayPart alloc (.value, cap=4, frozen=true).
    const allocs_before = tracker.stats.alloc_count;
    var node: *table.Table = undefined;
    try testing.expectEqual(Status.ok, tnew(&heap, &node));
    try testing.expectEqual(@as(usize, 0), node.array.cap);
    heap.fmt_args[0] = Value.int(42);
    heap.fmt_args[1] = Value.heap(&child.header);
    heap.fmt_args[2] = Value.heap(&child.header);
    try testing.expectEqual(Status.ok, tsetRun(&heap, &node.header, 1, 3));
    try testing.expectEqual(allocs_before + 2, tracker.stats.alloc_count);
    try testing.expectEqual(arr.Lane.value, node.array.lane);
    try testing.expectEqual(@as(usize, 4), node.array.cap);
    try testing.expect(node.array.frozen);

    // Varying integer widths on fresh tables: narrowest fitting lane per runtime values.
    var small: *table.Table = undefined;
    try testing.expectEqual(Status.ok, tnew(&heap, &small));
    heap.fmt_args[0] = Value.int(1);
    heap.fmt_args[1] = Value.int(200);
    try testing.expectEqual(Status.ok, tsetRun(&heap, &small.header, 1, 2));
    try testing.expectEqual(arr.Lane.u8, small.array.lane);
    try testing.expect(small.array.frozen);

    var wide: *table.Table = undefined;
    try testing.expectEqual(Status.ok, tnew(&heap, &wide));
    heap.fmt_args[0] = Value.int(1);
    heap.fmt_args[1] = Value.int(100000);
    try testing.expectEqual(Status.ok, tsetRun(&heap, &wide.header, 1, 2));
    try testing.expectEqual(arr.Lane.i32, wide.array.lane);
    try testing.expect(wide.array.frozen);

    // Leading nil followed by value: falls through to tail t.set cleanly.
    var hole: *table.Table = undefined;
    try testing.expectEqual(Status.ok, tnew(&heap, &hole));
    heap.fmt_args[0] = Value.nil();
    heap.fmt_args[1] = Value.int(7);
    try testing.expectEqual(Status.ok, tsetRun(&heap, &hole.header, 1, 2));
    try testing.expect(hole.getInt(1).isNil());
    try testing.expectEqual(@as(i64, 7), hole.getInt(2).asInt());
}

test "tnew: a sized constructor avoids reallocation through the final field" {
    const testing = std.testing;
    const mem = @import("mem.zig");
    var tracker = mem.TrackingAllocator.init(testing.allocator);
    var heap = Heap.init(tracker.allocator());
    defer heap.deinit();
    var t: *table.Table = undefined;
    try testing.expectEqual(Status.ok, tnewSized(&heap, &t, 50));
    const allocated = tracker.stats.alloc_count;
    for (0..50) |i| try t.hash.put(heap.gpa, Value.int(-1 - @as(i64, @intCast(i))), Value.int(1));
    try testing.expectEqual(allocated, tracker.stats.alloc_count);
    try testing.expectEqual(@as(u32, 50), t.hash.count());
}
