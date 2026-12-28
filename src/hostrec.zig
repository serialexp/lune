//! Doc 86 §9.6: the host records of a debug session's effect log. An
//! embedded VM's host works on it between and inside guest calls, and a
//! replay has to repeat that work, so each host operation (`hostops.zig`)
//! that can change the VM is logged as one record, or, when it can run
//! guest code, as a `*_begin`/`*_end` pair around the records the guest
//! code makes. A record sits in the log as one entry of the effect kind
//! `host`, whose result is the bytes this file encodes.
//!
//! A value is written as itself when it is a scalar, and as its object id
//! (`GcHeader.id`) when it is a heap value: everything the host passes in
//! was handed out by the VM, so it exists with the same id in a replay at
//! the same point. A ref is written as the `u64` the host holds (slot and
//! generation).
//!
//! The format is the session's own: a log holding host records is never
//! written to a file (`effectser` refuses the kind), so it carries no
//! version and changes with the tree.

const std = @import("std");
const value = @import("value.zig");

const Value = value.Value;
const Allocator = std.mem.Allocator;

/// The operation a record logs.
pub const Op = enum(u8) {
    /// An idle entry cleared the park.
    park_clear = 1,
    /// `mh_string_new`: bytes interned.
    intern,
    /// `mh_bytes_new`: mutable bytes buffer allocated from host bytes.
    bytes_new,
    /// `mh_table_new`.
    table_new,
    /// `mh_global_get`: the name interned, the global read and parked.
    global_get,
    /// `mh_global_set`.
    global_set,
    /// `mh_table_get`, which can run `__index`.
    index_get_begin,
    index_get_end,
    /// `mh_table_set`, which can run `__newindex`.
    index_set_begin,
    index_set_end,
    /// `mh_table_metatable_get`: the metatable, parked.
    metatable_get,
    /// `mh_table_metatable_set`.
    metatable_set,
    /// A host access deflated a grid table (doc 14).
    deflate,
    /// `mh_table_iter_new`: the key order materialized into a table, and
    /// the two refs that hold it and the table.
    iter_new,
    /// `mh_table_iter_next`: the next live pair, parked.
    iter_next,
    /// `mh_ref_create`.
    ref_create,
    /// `mh_ref_free`.
    ref_free,
    /// `mh_compile`, `mh_eval`: a chunk compiled into `loaded_chunks`.
    compile,
    /// A compiled chunk's closure, to run it.
    closure,
    /// A call into the guest: an entry's, a task function's (which loads
    /// the task library first if need be), a tick's, a settle's.
    call_begin,
    call_end,
    /// `mh_register_fn`.
    register,
    /// `mh_set_wait_fn`.
    set_wait,
    /// `mh_collect`.
    collect,
    /// The guest called an `MH_FN_EFFECT` function, or the host's wait
    /// function, and what it returned.
    host_call,
    host_return,
};

/// How an operation ended.
pub const Status = enum(u8) {
    ok = 0,
    /// A catchable runtime error. The entry's boundary was restored.
    raised,
    /// A pure function's operation reached guest code (`GuestCallRefused`).
    refused,
    /// The program called `os.exit`.
    exit,
    /// The debugger ended the program.
    terminated,
    /// A fault no catcher may see (running out of memory inside guest
    /// code, a replay's integrity check): the VM is unusable afterwards.
    fatal,
    /// An allocation of the operation's own failed (parking a result,
    /// say). Not deterministic: a replay that meets one stops.
    oom,
    /// A write into a frozen table, refused before anything changed.
    readonly,
    /// The source did not compile.
    compile_error,
};

/// What a host function or the wait function ended with (`host_return`),
/// in the order `cHostCall` settles on it.
pub const HostOutcome = enum(u8) {
    /// A nested entry met `os.exit`.
    exit = 0,
    /// The debugger ended the program inside the call.
    terminated,
    /// `MH_OK`, with its results.
    ok,
    /// Any other status, with the message the call raises.
    failed,
    /// `MH_OK`, but a result is not a valid value (`TypeError`).
    bad_result,
    /// A nested entry met an error nothing may catch.
    fatal,
};

/// The registration `host_call` names for the host's wait function.
pub const wait_registration: u64 = std.math.maxInt(u64);

/// A value as a record holds it.
pub const Val = struct {
    tag: value.Tag,
    /// A boolean's 0 or 1, an int's or a float's bits, a heap value's
    /// object id; 0 for nil.
    bits: u64 = 0,

    pub fn of(v: Value) Val {
        return switch (v.tag) {
            .nil => .{ .tag = .nil },
            .boolean, .int, .float => .{ .tag = v.tag, .bits = v.payload.bits },
            .heap_ref => .{ .tag = .heap_ref, .bits = v.asHeap().id },
            // Never handed to or taken from the host (doc 59 §3.2).
            .row_view => unreachable,
        };
    }

    pub fn eql(a: Val, b: Val) bool {
        return a.tag == b.tag and a.bits == b.bits;
    }

    /// Whether `v` is the value this records: equal for a scalar, the same
    /// object id for a heap value.
    pub fn matches(self: Val, v: Value) bool {
        if (v.tag == .row_view) return false;
        return self.eql(of(v));
    }
};

/// A run of values: live ones when a record is built, encoded ones when
/// it is decoded.
pub const List = struct {
    live: []const Value = &.{},
    wire: []const u8 = &.{},
    count: u32 = 0,

    pub fn of(vs: []const Value) List {
        return .{ .live = vs, .count = @intCast(vs.len) };
    }

    pub fn iterator(self: List) Iterator {
        return .{ .r = .{ .bytes = self.wire }, .left = self.count };
    }

    pub const Iterator = struct {
        r: Reader,
        left: u32,

        pub fn next(self: *Iterator) DecodeError!?Val {
            if (self.left == 0) return null;
            self.left -= 1;
            return try self.r.val();
        }
    };
};

/// One record, decoded or to encode.
pub const Record = union(Op) {
    park_clear,
    intern: struct { bytes: []const u8, id: u32 },
    bytes_new: struct { bytes: []const u8, id: u32 },
    table_new: struct { id: u32 },
    global_get: struct { name: []const u8, result: Val },
    global_set: struct { name: []const u8, val: Val },
    index_get_begin: struct { table: Val, key: Val },
    index_get_end: struct { status: Status, result: Val },
    index_set_begin: struct { table: Val, key: Val, val: Val },
    index_set_end: struct { status: Status },
    metatable_get: struct { table: Val, result: Val },
    metatable_set: struct { table: Val, metatable: Val },
    deflate: struct { table: Val },
    iter_new: struct { table: Val, tbl_ref: u64, keys_ref: u64, count: u64 },
    /// `idx` is where the walk stood before the step, `next` after it.
    iter_next: struct { tbl_ref: u64, keys_ref: u64, idx: u64, next: u64, done: bool, key: Val, val: Val },
    ref_create: struct { val: Val, ref: u64 },
    ref_free: struct { ref: u64 },
    compile: struct { name: []const u8, source: []const u8, status: Status, chunk: u32 },
    closure: struct { chunk: u32, id: u32 },
    call_begin: struct { target: Target, args: List, want: u32 },
    call_end: struct { status: Status, results: List },
    register: struct { registration: u64, kind: u8, name: []const u8, status: Status },
    set_wait: struct { on: bool },
    collect,
    host_call: struct { registration: u64, args: List },
    host_return: struct { outcome: HostOutcome, results: List, message: []const u8 },
};

/// What a call calls: a value, or one of the task library's functions by
/// index (`Vm.TaskFn`), which the call loads the library to find.
pub const Target = union(enum) {
    value: Val,
    task: u8,
};

pub const DecodeError = error{
    /// The bytes end inside the record, or go on past it.
    Truncated,
    /// A byte that names no operation, status, tag or outcome.
    Malformed,
};

/// Appends a record's bytes to a list, the effect log's byte buffer.
pub const Writer = struct {
    list: *std.ArrayList(u8),
    gpa: Allocator,

    fn put(self: Writer, bytes: []const u8) Allocator.Error!void {
        try self.list.appendSlice(self.gpa, bytes);
    }

    fn byte(self: Writer, b: u8) Allocator.Error!void {
        try self.list.append(self.gpa, b);
    }

    fn word32(self: Writer, x: u32) Allocator.Error!void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, x, .little);
        try self.put(&buf);
    }

    fn word64(self: Writer, x: u64) Allocator.Error!void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, x, .little);
        try self.put(&buf);
    }

    fn str(self: Writer, s: []const u8) Allocator.Error!void {
        try self.word32(@intCast(s.len));
        try self.put(s);
    }

    fn val(self: Writer, v: Val) Allocator.Error!void {
        try self.byte(@intFromEnum(v.tag));
        switch (v.tag) {
            .nil => {},
            .boolean => try self.byte(@intCast(v.bits)),
            .int, .float => try self.word64(v.bits),
            .heap_ref => try self.word32(@intCast(v.bits)),
            .row_view => unreachable,
        }
    }

    fn list_(self: Writer, l: List) Allocator.Error!void {
        try self.word32(l.count);
        if (l.wire.len > 0 or l.live.len == 0) {
            std.debug.assert(l.live.len == 0);
            try self.put(l.wire);
            return;
        }
        for (l.live) |v| try self.val(.of(v));
    }

    fn status(self: Writer, s: Status) Allocator.Error!void {
        try self.byte(@intFromEnum(s));
    }

    /// Append `rec`'s bytes. On an error the list may hold part of them;
    /// the caller cuts it back.
    pub fn record(self: Writer, rec: Record) Allocator.Error!void {
        try self.byte(@intFromEnum(std.meta.activeTag(rec)));
        switch (rec) {
            .park_clear, .collect => {},
            .intern => |r| {
                try self.str(r.bytes);
                try self.word32(r.id);
            },
            .bytes_new => |r| {
                try self.str(r.bytes);
                try self.word32(r.id);
            },
            .table_new => |r| try self.word32(r.id),
            .global_get => |r| {
                try self.str(r.name);
                try self.val(r.result);
            },
            .global_set => |r| {
                try self.str(r.name);
                try self.val(r.val);
            },
            .index_get_begin => |r| {
                try self.val(r.table);
                try self.val(r.key);
            },
            .index_get_end => |r| {
                try self.status(r.status);
                try self.val(r.result);
            },
            .index_set_begin => |r| {
                try self.val(r.table);
                try self.val(r.key);
                try self.val(r.val);
            },
            .index_set_end => |r| try self.status(r.status),
            .metatable_get => |r| {
                try self.val(r.table);
                try self.val(r.result);
            },
            .metatable_set => |r| {
                try self.val(r.table);
                try self.val(r.metatable);
            },
            .deflate => |r| try self.val(r.table),
            .iter_new => |r| {
                try self.val(r.table);
                try self.word64(r.tbl_ref);
                try self.word64(r.keys_ref);
                try self.word64(r.count);
            },
            .iter_next => |r| {
                try self.word64(r.tbl_ref);
                try self.word64(r.keys_ref);
                try self.word64(r.idx);
                try self.word64(r.next);
                try self.byte(@intFromBool(r.done));
                try self.val(r.key);
                try self.val(r.val);
            },
            .ref_create => |r| {
                try self.val(r.val);
                try self.word64(r.ref);
            },
            .ref_free => |r| try self.word64(r.ref),
            .compile => |r| {
                try self.str(r.name);
                try self.str(r.source);
                try self.status(r.status);
                try self.word32(r.chunk);
            },
            .closure => |r| {
                try self.word32(r.chunk);
                try self.word32(r.id);
            },
            .call_begin => |r| {
                switch (r.target) {
                    .value => |v| {
                        try self.byte(0);
                        try self.val(v);
                    },
                    .task => |f| {
                        try self.byte(1);
                        try self.byte(f);
                    },
                }
                try self.list_(r.args);
                try self.word32(r.want);
            },
            .call_end => |r| {
                try self.status(r.status);
                try self.list_(r.results);
            },
            .register => |r| {
                try self.word64(r.registration);
                try self.byte(r.kind);
                try self.str(r.name);
                try self.status(r.status);
            },
            .set_wait => |r| try self.byte(@intFromBool(r.on)),
            .host_call => |r| {
                try self.word64(r.registration);
                try self.list_(r.args);
            },
            .host_return => |r| {
                try self.byte(@intFromEnum(r.outcome));
                switch (r.outcome) {
                    .ok => try self.list_(r.results),
                    .failed => try self.str(r.message),
                    .exit, .terminated, .bad_result, .fatal => {},
                }
            },
        }
    }
};

/// Reads a record's bytes front to back.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn take(self: *Reader, n: usize) DecodeError![]const u8 {
        if (self.bytes.len - self.pos < n) return error.Truncated;
        defer self.pos += n;
        return self.bytes[self.pos..][0..n];
    }

    fn byte(self: *Reader) DecodeError!u8 {
        return (try self.take(1))[0];
    }

    fn word32(self: *Reader) DecodeError!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    fn word64(self: *Reader) DecodeError!u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }

    fn str(self: *Reader) DecodeError![]const u8 {
        return self.take(try self.word32());
    }

    fn flag(self: *Reader) DecodeError!bool {
        return switch (try self.byte()) {
            0 => false,
            1 => true,
            else => error.Malformed,
        };
    }

    fn val(self: *Reader) DecodeError!Val {
        const tag = std.enums.fromInt(value.Tag, try self.byte()) orelse return error.Malformed;
        return switch (tag) {
            .nil => .{ .tag = .nil },
            .boolean => .{ .tag = .boolean, .bits = @intFromBool(try self.flag()) },
            .int, .float => .{ .tag = tag, .bits = try self.word64() },
            .heap_ref => .{ .tag = .heap_ref, .bits = try self.word32() },
            .row_view => error.Malformed,
        };
    }

    fn list(self: *Reader) DecodeError!List {
        const count = try self.word32();
        const start = self.pos;
        var i: u32 = 0;
        while (i < count) : (i += 1) _ = try self.val();
        return .{ .wire = self.bytes[start..self.pos], .count = count };
    }

    fn status(self: *Reader) DecodeError!Status {
        return std.enums.fromInt(Status, try self.byte()) orelse error.Malformed;
    }
};

/// Decode one record. Its strings and lists point into `bytes`.
pub fn decode(bytes: []const u8) DecodeError!Record {
    var r: Reader = .{ .bytes = bytes };
    const op = std.enums.fromInt(Op, try r.byte()) orelse return error.Malformed;
    const rec: Record = switch (op) {
        .park_clear => .park_clear,
        .collect => .collect,
        .intern => .{ .intern = .{ .bytes = try r.str(), .id = try r.word32() } },
        .bytes_new => .{ .bytes_new = .{ .bytes = try r.str(), .id = try r.word32() } },
        .table_new => .{ .table_new = .{ .id = try r.word32() } },
        .global_get => .{ .global_get = .{ .name = try r.str(), .result = try r.val() } },
        .global_set => .{ .global_set = .{ .name = try r.str(), .val = try r.val() } },
        .index_get_begin => .{ .index_get_begin = .{ .table = try r.val(), .key = try r.val() } },
        .index_get_end => .{ .index_get_end = .{ .status = try r.status(), .result = try r.val() } },
        .index_set_begin => .{ .index_set_begin = .{ .table = try r.val(), .key = try r.val(), .val = try r.val() } },
        .index_set_end => .{ .index_set_end = .{ .status = try r.status() } },
        .metatable_get => .{ .metatable_get = .{ .table = try r.val(), .result = try r.val() } },
        .metatable_set => .{ .metatable_set = .{ .table = try r.val(), .metatable = try r.val() } },
        .deflate => .{ .deflate = .{ .table = try r.val() } },
        .iter_new => .{ .iter_new = .{ .table = try r.val(), .tbl_ref = try r.word64(), .keys_ref = try r.word64(), .count = try r.word64() } },
        .iter_next => .{ .iter_next = .{
            .tbl_ref = try r.word64(),
            .keys_ref = try r.word64(),
            .idx = try r.word64(),
            .next = try r.word64(),
            .done = try r.flag(),
            .key = try r.val(),
            .val = try r.val(),
        } },
        .ref_create => .{ .ref_create = .{ .val = try r.val(), .ref = try r.word64() } },
        .ref_free => .{ .ref_free = .{ .ref = try r.word64() } },
        .compile => .{ .compile = .{ .name = try r.str(), .source = try r.str(), .status = try r.status(), .chunk = try r.word32() } },
        .closure => .{ .closure = .{ .chunk = try r.word32(), .id = try r.word32() } },
        .call_begin => blk: {
            const target: Target = switch (try r.byte()) {
                0 => .{ .value = try r.val() },
                1 => .{ .task = try r.byte() },
                else => return error.Malformed,
            };
            break :blk .{ .call_begin = .{ .target = target, .args = try r.list(), .want = try r.word32() } };
        },
        .call_end => .{ .call_end = .{ .status = try r.status(), .results = try r.list() } },
        .register => .{ .register = .{ .registration = try r.word64(), .kind = try r.byte(), .name = try r.str(), .status = try r.status() } },
        .set_wait => .{ .set_wait = .{ .on = try r.flag() } },
        .host_call => .{ .host_call = .{ .registration = try r.word64(), .args = try r.list() } },
        .host_return => blk: {
            const outcome = std.enums.fromInt(HostOutcome, try r.byte()) orelse return error.Malformed;
            break :blk .{ .host_return = switch (outcome) {
                .ok => .{ .outcome = .ok, .results = try r.list(), .message = "" },
                .failed => .{ .outcome = .failed, .results = .{}, .message = try r.str() },
                .exit, .terminated, .bad_result, .fatal => .{ .outcome = outcome, .results = .{}, .message = "" },
            } };
        },
    };
    if (r.pos != bytes.len) return error.Truncated;
    return rec;
}

const testing = std.testing;

fn roundTrip(rec: Record) !void {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    const w: Writer = .{ .list = &list, .gpa = testing.allocator };
    try w.record(rec);
    const back = try decode(list.items);
    // Encoding the decoded record again gives the same bytes: every field
    // survived, lists as their encoded form.
    var again: std.ArrayList(u8) = .empty;
    defer again.deinit(testing.allocator);
    try (Writer{ .list = &again, .gpa = testing.allocator }).record(back);
    try testing.expectEqualSlices(u8, list.items, again.items);
    try testing.expectEqual(std.meta.activeTag(rec), std.meta.activeTag(back));
    // Every proper prefix is refused, never read past.
    var n: usize = 0;
    while (n < list.items.len) : (n += 1) {
        if (decode(list.items[0..n])) |_| return error.TestUnexpectedResult else |_| {}
    }
}

test "doc 86 §9.6: every host record round-trips, and every prefix of one is refused" {
    const i = Val{ .tag = .int, .bits = @bitCast(@as(i64, -7)) };
    const h = Val{ .tag = .heap_ref, .bits = 41 };
    const t = Val{ .tag = .boolean, .bits = 1 };
    const nil = Val{ .tag = .nil };
    const f = Val.of(Value.float(2.5));
    const vals = [_]Value{ Value.int(3), Value.nil(), Value.boolean(false), Value.float(-0.0) };
    const cases = [_]Record{
        .park_clear,
        .collect,
        .{ .intern = .{ .bytes = "a\x00b", .id = 9 } },
        .{ .bytes_new = .{ .bytes = "\x00\xff", .id = 10 } },
        .{ .table_new = .{ .id = 12 } },
        .{ .global_get = .{ .name = "x", .result = h } },
        .{ .global_set = .{ .name = "", .val = f } },
        .{ .index_get_begin = .{ .table = h, .key = i } },
        .{ .index_get_end = .{ .status = .raised, .result = nil } },
        .{ .index_set_begin = .{ .table = h, .key = t, .val = f } },
        .{ .index_set_end = .{ .status = .ok } },
        .{ .metatable_get = .{ .table = h, .result = nil } },
        .{ .metatable_set = .{ .table = h, .metatable = h } },
        .{ .deflate = .{ .table = h } },
        .{ .iter_new = .{ .table = h, .tbl_ref = 1 << 32 | 3, .keys_ref = 4, .count = 5 } },
        .{ .iter_next = .{ .tbl_ref = 1, .keys_ref = 2, .idx = 3, .next = 5, .done = false, .key = i, .val = h } },
        .{ .ref_create = .{ .val = h, .ref = 7 } },
        .{ .ref_free = .{ .ref = 7 } },
        .{ .compile = .{ .name = "chunk", .source = "return 1", .status = .compile_error, .chunk = 0 } },
        .{ .closure = .{ .chunk = 2, .id = 77 } },
        .{ .call_begin = .{ .target = .{ .value = h }, .args = .of(&vals), .want = 3 } },
        .{ .call_begin = .{ .target = .{ .task = 8 }, .args = .{}, .want = 0 } },
        .{ .call_end = .{ .status = .ok, .results = .of(vals[0..2]) } },
        .{ .register = .{ .registration = 1 << 32, .kind = 2, .name = "m.f", .status = .ok } },
        .{ .set_wait = .{ .on = true } },
        .{ .host_call = .{ .registration = wait_registration, .args = .of(&vals) } },
        .{ .host_return = .{ .outcome = .ok, .results = .of(vals[1..]), .message = "" } },
        .{ .host_return = .{ .outcome = .failed, .results = .{}, .message = "boom" } },
        .{ .host_return = .{ .outcome = .exit, .results = .{}, .message = "" } },
    };
    for (cases) |c| try roundTrip(c);
}

test "doc 86 §9.6: a list's values decode in order, a heap value as its id" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(testing.allocator);
    const vals = [_]Value{ Value.int(1), Value.float(0.5), Value.boolean(true), Value.nil() };
    try (Writer{ .list = &list, .gpa = testing.allocator }).record(.{ .call_end = .{ .status = .ok, .results = .of(&vals) } });
    const rec = try decode(list.items);
    var it = rec.call_end.results.iterator();
    for (vals) |v| try testing.expect((try it.next()).?.matches(v));
    try testing.expectEqual(@as(?Val, null), try it.next());
}

test "doc 86 §9.6: a byte that names nothing is refused" {
    try testing.expectError(error.Malformed, decode(&.{0}));
    try testing.expectError(error.Malformed, decode(&.{255}));
    // An index_set_end with an unknown status.
    try testing.expectError(error.Malformed, decode(&.{ @intFromEnum(Op.index_set_end), 200 }));
    // A boolean that is neither 0 nor 1.
    try testing.expectError(error.Malformed, decode(&.{ @intFromEnum(Op.deflate), @intFromEnum(value.Tag.boolean), 2 }));
    // A row view.
    try testing.expectError(error.Malformed, decode(&.{ @intFromEnum(Op.deflate), @intFromEnum(value.Tag.row_view) }));
    // Trailing bytes.
    try testing.expectError(error.Truncated, decode(&.{ @intFromEnum(Op.collect), 0 }));
}
