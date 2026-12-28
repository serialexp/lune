//! JSON encoding over raw table entries. No metamethods or guest calls.
const std = @import("std");
const interp = @import("../interp.zig");
const io = @import("../io.zig");
const Value = @import("../value.zig").Value;
const Table = @import("../table.zig").Table;
const String = @import("../string.zig").String;

const max_depth = 64;
const max_bytes = 16 * 1024 * 1024;

pub const EncodeOpts = struct {
    indent: ?[]const u8 = null,
    sort_keys: bool = false,
};

pub fn encode(
    vm: *interp.Vm,
    input: Value,
    null_value: Value,
    empty_array_marker: Value,
    opts: EncodeOpts,
) anyerror!Value {
    var enc: Encoder = .{
        .vm = vm,
        .null_table = Table.fromHeader(null_value.asHeap()),
        .empty_array = Table.fromHeader(empty_array_marker.asHeap()),
        .opts = opts,
    };
    defer enc.out.deinit(vm.gpa);
    defer enc.sparse.deinit(vm.gpa);
    _ = try enc.writeValue(input, 0);
    return vm.heap.internValue(enc.out.items);
}

const ObjEntry = struct {
    key: *const String,
    val: Value,

    fn lessThan(_: void, a: ObjEntry, b: ObjEntry) bool {
        return std.mem.order(u8, a.key.bytes(), b.key.bytes()) == .lt;
    }
};

const Encoder = struct {
    vm: *interp.Vm,
    null_table: *const Table,
    empty_array: *const Table,
    opts: EncodeOpts = .{},
    out: std.ArrayList(u8) = .empty,
    path: [max_depth]*const Table = undefined,
    // A large, mostly deleted backing store can encode to just a few bytes.
    // For those tables only, reuse the already emitted bytes on a DAG revisit
    // rather than repeating a scan of all the dead slots. Store offsets (not
    // slices into the growing buffer) and the relative depth of the result.
    // In indent mode, output depends on nesting depth (< max_depth = 64), so
    // key by (table, depth); in compact mode depth is normalized to 0.
    sparse: std.AutoHashMapUnmanaged(SparseKey, Rendered) = .empty,

    const SparseKey = struct { table: *const Table, depth: u8 };
    const Rendered = struct { first: usize, len: usize, height: usize };
    const Shape = union(enum) { empty, array: usize, object };
    const Error = interp.Error;

    fn fail(self: *const Encoder, message: []const u8) Error {
        return self.vm.raiseLocatedError(message, 1);
    }

    inline fn checkInterrupt(self: *const Encoder) Error!void {
        if (self.vm.heap.interruptPending()) return error.Interrupted;
    }

    fn remaining(self: *const Encoder) usize {
        return max_bytes - self.out.items.len;
    }

    fn noSpace(self: *const Encoder) Error {
        return self.fail("json.encode: output exceeds 16 MiB");
    }

    fn reserve(self: *Encoder, len: usize) Error!void {
        if (len > self.remaining()) return self.noSpace();
        const want = self.out.items.len + len;
        if (want > self.out.capacity) {
            const grown = @max(128, self.out.capacity + self.out.capacity / 2);
            try self.out.ensureTotalCapacityPrecise(self.vm.gpa, @min(max_bytes, @max(want, grown)));
        }
    }

    fn emit(self: *Encoder, bytes: []const u8) Error!void {
        try self.reserve(bytes.len);
        self.out.appendSliceAssumeCapacity(bytes);
    }

    fn emitIndent(self: *Encoder, level: usize) Error!void {
        const unit = self.opts.indent orelse return;
        if (unit.len == 0 or level == 0) return;
        const total = std.math.mul(usize, unit.len, level) catch return self.noSpace();
        try self.reserve(total);
        for (0..level) |_| self.out.appendSliceAssumeCapacity(unit);
    }

    fn writeString(self: *Encoder, s: *const String) Error!void {
        const bytes = s.bytes();
        const budget = self.remaining();
        if (budget < 2 or bytes.len > budget - 2) return self.noSpace();
        if (!s.isAscii() and !std.unicode.utf8ValidateSlice(bytes))
            return self.fail("json.encode: string is not valid UTF-8");
        try self.emit("\"");
        const hex = "0123456789abcdef";
        var start: usize = 0;
        for (bytes, 0..) |byte, i| {
            if (i != 0 and (i & 4095) == 0) try self.checkInterrupt();
            var control = [6]u8{ '\\', 'u', '0', '0', undefined, undefined };
            const escaped: []const u8 = switch (byte) {
                '"' => "\\\"",
                '\\' => "\\\\",
                0x08 => "\\b",
                0x0c => "\\f",
                '\n' => "\\n",
                '\r' => "\\r",
                '\t' => "\\t",
                0...7, 0x0b, 0x0e...0x1f => blk: {
                    control[4] = hex[byte >> 4];
                    control[5] = hex[byte & 15];
                    break :blk &control;
                },
                else => continue,
            };
            try self.emit(bytes[start..i]);
            try self.emit(escaped);
            start = i + 1;
        }
        try self.emit(bytes[start..]);
        try self.emit("\"");
    }

    /// Returns the number of JSON container levels used below this edge.
    fn writeValue(self: *Encoder, value: Value, depth: usize) Error!usize {
        const v = if (value.isRowView()) blk: {
            const parent = Table.fromHeader(value.rowViewParent());
            const row: usize = value.rowViewRow();
            if (parent.array.isGrid()) {
                if (row >= parent.array.gridRows()) return self.fail("json.encode: invalid grid row");
                try self.vm.heap.deflateGrid(parent);
            }
            const resolved = parent.getInt(@as(i64, value.rowViewRow()) + 1);
            if (!resolved.isHeap() or resolved.heapType() != .table)
                return self.fail("json.encode: invalid grid row");
            break :blk resolved;
        } else value;
        switch (v.tag) {
            .nil => try self.emit("null"),
            .boolean => try self.emit(if (v.asBool()) "true" else "false"),
            .int => {
                var buf: [20]u8 = undefined;
                try self.emit(std.mem.print(&buf, "{d}", .{v.asInt()}) catch unreachable);
            },
            .float => {
                const f = v.asFloat();
                if (f == 0) {
                    const sign: u64 = @bitCast(f);
                    try self.emit(if (sign >> 63 != 0) "-0.0" else "0.0");
                    return 0;
                }
                if (!std.math.isFinite(f)) return self.fail("json.encode: non-finite number");
                var buf: [io.float_text_max]u8 = undefined;
                const rendered = io.formatFloat(&buf, f);
                // Force the decoder's float path for integral-looking floats.
                try self.emit(rendered);
                for (rendered) |byte| {
                    if (byte == '.' or byte == 'e') break;
                } else try self.emit(".0");
            },
            .heap_ref => switch (v.heapType()) {
                .table => return self.writeTable(Table.fromHeader(v.asHeap()), depth),
                .string => try self.writeString(String.fromHeader(v.asHeap())),
                else => return self.fail("json.encode: unsupported value type"),
            },
            .row_view => unreachable,
        }
        return 0;
    }

    /// Contiguity is logical, not tied to the dense backing: `1..n` may
    /// straddle both parts. In the hash part, positive integer keys are unique,
    /// so max key == live count proves there are no holes without sorting.
    fn classify(self: *Encoder, t: *const Table) Error!Shape {
        var dense: usize = 0;
        if (t.array.asize != 0) {
            if (!t.array.get(0).isNil()) return self.fail("json.encode: array indices must be positive integers");
            for (1..t.array.asize) |i| {
                if ((i & 4095) == 0) try self.checkInterrupt();
                if (t.array.get(i).isNil()) continue;
                if (i != dense + 1) return self.fail("json.encode: array has holes");
                dense = i;
                if (dense > self.remaining() / 2) return self.noSpace();
            }
        }

        const hash_count = t.hash.count();
        if (hash_count == 0) return if (dense == 0) .empty else .{ .array = dense };
        const count: u64 = @as(u64, dense) + hash_count;
        if (count > self.remaining() / 2) return self.noSpace();
        var integers = dense != 0;
        var strings = false;
        var invalid_key = false;
        var max: i64 = @intCast(dense);
        var it = t.hash.iterator();
        var left = hash_count;
        while (left != 0) : (left -= 1) {
            if ((left & 4095) == 0) try self.checkInterrupt();
            const key = it.next().?.key;
            if (key.isInt() and key.asInt() > 0) {
                integers = true;
                max = @max(max, key.asInt());
            } else if (key.isHeap() and key.heapType() == .string) {
                strings = true;
            } else {
                invalid_key = true;
            }
        }
        if (invalid_key) return self.fail("json.encode: unsupported table key (expected string or positive integer)");
        if (integers and strings) return self.fail("json.encode: mixed array and object keys");
        if (strings) return .object;
        if (@as(u64, @intCast(max)) != count) return self.fail("json.encode: array has holes");
        return .{ .array = @intCast(count) };
    }

    fn writeTable(self: *Encoder, t: *Table, depth: usize) Error!usize {
        try self.checkInterrupt();
        if (t == self.null_table) {
            try self.emit("null");
            return 0;
        }
        if (depth >= max_depth) return self.fail("json.encode: nesting exceeds 64 levels");
        if (t == self.empty_array) {
            try self.emit("[]");
            return 1;
        }
        for (self.path[0..depth]) |ancestor| {
            if (ancestor == t) return self.fail("json.encode: cyclic table");
        }
        const pretty = self.opts.indent != null;
        const sparse_key: SparseKey = .{ .table = t, .depth = if (pretty) @intCast(depth) else 0 };
        if (self.sparse.get(sparse_key)) |cached| {
            // On a budget failure, walk normally to preserve error precedence
            // regardless of whether the backing layout triggered memoization.
            if (cached.height <= max_depth - depth and cached.len <= self.remaining()) {
                try self.reserve(cached.len);
                const dest = self.out.addManyAsSliceAssumeCapacity(cached.len);
                @memcpy(dest, self.out.items[cached.first..][0..cached.len]);
                return cached.height;
            }
        }
        self.path[depth] = t;
        if (t.array.isGrid()) {
            // Each row is itself a container, even when all its cells are nil.
            const rows = t.array.gridRows();
            if (rows != 0 and depth + 1 == max_depth)
                return self.fail("json.encode: nesting exceeds 64 levels");
            if (rows > self.remaining() / 3) return self.noSpace();
            try self.vm.heap.deflateGrid(t);
        }

        const first = self.out.items.len;
        const shape = try self.classify(t);
        var height: usize = 1;
        switch (shape) {
            .empty => try self.emit(if (t.metatable == self.empty_array) "[]" else "{}"),
            .array => |n| {
                if (pretty) {
                    try self.emit("[\n");
                    for (1..n + 1) |i| {
                        if ((i & 4095) == 0) try self.checkInterrupt();
                        if (i != 1) try self.emit(",\n");
                        try self.emitIndent(depth + 1);
                        height = @max(height, 1 + try self.writeValue(t.getInt(@intCast(i)), depth + 1));
                    }
                    try self.emit("\n");
                    try self.emitIndent(depth);
                    try self.emit("]");
                } else {
                    try self.emit("[");
                    for (1..n + 1) |i| {
                        if ((i & 4095) == 0) try self.checkInterrupt();
                        if (i != 1) try self.emit(",");
                        height = @max(height, 1 + try self.writeValue(t.getInt(@intCast(i)), depth + 1));
                    }
                    try self.emit("]");
                }
            },
            .object => {
                if (self.opts.sort_keys) {
                    const hash_live = t.hash.count();
                    const entries = try self.vm.gpa.alloc(ObjEntry, hash_live);
                    defer self.vm.gpa.free(entries);
                    var it = t.hash.iterator();
                    for (entries, 0..) |*slot, idx| {
                        if ((idx & 4095) == 0) try self.checkInterrupt();
                        const e = it.next().?;
                        slot.* = .{ .key = String.fromHeader(e.key.asHeap()), .val = e.value_ptr.* };
                    }
                    std.mem.sortUnstable(ObjEntry, entries, {}, ObjEntry.lessThan);
                    if (pretty) {
                        try self.emit("{\n");
                        for (entries, 0..) |entry, idx| {
                            if ((idx & 4095) == 0) try self.checkInterrupt();
                            if (idx != 0) try self.emit(",\n");
                            try self.emitIndent(depth + 1);
                            try self.writeString(entry.key);
                            try self.emit(": ");
                            height = @max(height, 1 + try self.writeValue(entry.val, depth + 1));
                        }
                        try self.emit("\n");
                        try self.emitIndent(depth);
                        try self.emit("}");
                    } else {
                        try self.emit("{");
                        for (entries, 0..) |entry, idx| {
                            if ((idx & 4095) == 0) try self.checkInterrupt();
                            if (idx != 0) try self.emit(",");
                            try self.writeString(entry.key);
                            try self.emit(":");
                            height = @max(height, 1 + try self.writeValue(entry.val, depth + 1));
                        }
                        try self.emit("}");
                    }
                } else if (pretty) {
                    try self.emit("{\n");
                    var previous: ?Value = null;
                    var idx: usize = 0;
                    while (t.hash.nextLive(previous)) |entry| : (idx += 1) {
                        if ((idx & 4095) == 0) try self.checkInterrupt();
                        if (previous != null) try self.emit(",\n");
                        try self.emitIndent(depth + 1);
                        try self.writeString(String.fromHeader(entry.key.asHeap()));
                        try self.emit(": ");
                        height = @max(height, 1 + try self.writeValue(entry.value_ptr.*, depth + 1));
                        previous = entry.key;
                    }
                    try self.emit("\n");
                    try self.emitIndent(depth);
                    try self.emit("}");
                } else {
                    try self.emit("{");
                    // Object fields use exactly the same insertion order as `next`.
                    var previous: ?Value = null;
                    var idx: usize = 0;
                    while (t.hash.nextLive(previous)) |entry| : (idx += 1) {
                        if ((idx & 4095) == 0) try self.checkInterrupt();
                        if (previous != null) try self.emit(",");
                        try self.writeString(String.fromHeader(entry.key.asHeap()));
                        try self.emit(":");
                        height = @max(height, 1 + try self.writeValue(entry.value_ptr.*, depth + 1));
                        previous = entry.key;
                    }
                    try self.emit("}");
                }
            },
        }
        const array_live = switch (shape) {
            .array => |n| n - t.hash.count(),
            else => 0,
        };
        const hash_live = t.hash.count();
        if (t.array.asize -| array_live > @max(64, array_live) or
            (hash_live != 0 and t.hash.capacity() / 4 > @max(16, hash_live)))
        {
            try self.sparse.put(self.vm.gpa, sparse_key, .{ .first = first, .len = self.out.items.len - first, .height = height });
        }
        return height;
    }
};
