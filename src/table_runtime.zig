//! Shared non-collecting table helpers for both trace executors.
const std = @import("std");
const arr = @import("array.zig");
const hash_part = @import("hash_part.zig");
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
};

/// The guest error a failure status raises, located at the failing
/// bytecode. Exactly tier-0's error for the same failure: an OOM is
/// uncatchable (doc 45 D5), and a host's `lua_error` leaves its pending value
/// to the VM. `.ok` is not a failure.
pub fn toError(status: Status) error{ OutOfMemory, TypeError, LuaError, StackOverflow } {
    return switch (status) {
        .ok => unreachable,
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
/// the executor exits `.precise_error` and tier-0 propagates the uncatchable
/// OOM (D5: partial heap preserved, no rollback). GC headroom is the
/// caller's problem: `guard_gc` (aux = the trace's alloc bound) already
/// proved the budget at the loop head, so this shim never collects.
pub noinline fn tnew(heap: *Heap, out: **table.Table) callconv(.c) Status {
    const t = heap.newTable() catch return .out_of_memory;
    out.* = t;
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

test "effect-shim status ABI ordinals" {
    // `ExecResult.runtime_error` carries these raw; the future native exit
    // stub bakes the shim's return register verbatim — pin the ABI.
    try std.testing.expectEqual(@as(u32, 0), @intFromEnum(Status.ok));
    try std.testing.expectEqual(@as(u32, 1), @intFromEnum(Status.out_of_memory));
    try std.testing.expectEqual(@as(u32, 2), @intFromEnum(Status.type_error));
    // Doc 63 §5.8: the host-call statuses.
    try std.testing.expectEqual(@as(u32, 3), @intFromEnum(Status.lua_error));
    try std.testing.expectEqual(@as(u32, 4), @intFromEnum(Status.stack_overflow));
    try std.testing.expectEqual(@as(usize, 5), std.enums.values(Status).len);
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
