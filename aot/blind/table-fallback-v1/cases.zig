const std = @import("std");

pub const Status = enum(u32) { ok, key_nil, key_nan, bad_args, oom };
pub const Tag = enum(u64) { nil, int, float, boolean, string, handle, _ };
pub const Value = extern struct {
    bits: u64 = 0,
    tag: Tag = .nil,

    pub fn int(value: i64) Value {
        return .{ .bits = @bitCast(value), .tag = .int };
    }

    pub fn float(value: f64) Value {
        return .{ .bits = @bitCast(value), .tag = .float };
    }
};
pub const Op = extern struct {
    target: u32 = 0,
    action: u32,
    key: Value,
    value: Value = .{},
};
pub const Observation = extern struct { value: Value = .{}, status: u64 = 0 };
pub const Dynamic = extern struct {
    ops: ?[*]const Op,
    observations: ?[*]Observation,
    count: u32,
    tables: u32,
};
pub const Lifetime = extern struct {
    rounds: u32 = 0,
    width: u32 = 0,
    slots: u32 = 0,
    shared: u32 = 0,
    seed: u32 = 0,
    fault: u32 = 0,
};
pub const Result = extern struct { scratch: u64 = 0, owned: u64 = 0, shared: u64 = 0 };
pub const Header = extern struct { kind: u32, words: [7]u32 };

comptime {
    if (@sizeOf(Op) != 40 or @sizeOf(Observation) != 24 or @sizeOf(Dynamic) != 24 or
        @sizeOf(Lifetime) != 24 or @sizeOf(Result) != 24 or @sizeOf(Header) != 32)
        @compileError("C ABI size mismatch");
}

pub const Stream = struct {
    width: u32,
    waves: u32 = 1,
    tables: u32 = 3,
    pattern: enum { mixed, dense, sparse } = .mixed,
    edges: bool = false,
    full: bool = false,
    trailing: u32 = 0,

    pub fn len(self: Stream) u32 {
        return 7 * self.width * self.waves + self.trailing + (if (self.edges) @as(u32, edge_ops.len) else 0) +
            (if (self.width != 0) @as(u32, 6) else 0);
    }

    pub fn header(self: Stream) Header {
        return .{ .kind = 0, .words = .{ self.tables, self.len(), @intFromBool(self.full), 0, 0, 0, 0 } };
    }
};

pub const Case = union(enum) {
    stream: Stream,
    lifetime: Lifetime,
};

pub const mixed_names = [_][]const u8{
    "edges",         "growth-cross", "dense-cross",  "sparse-cross",   "churn-cross",   "handle-cross",
    "scratch-cross", "owned-cross",  "shared-cross", "lifetime-cross", "scratch-error", "owned-error",
    "shared-error",
};
pub const modes = 70 + mixed_names.len;

fn sample(anchor: usize, high: u32) u32 {
    return @as(u32, @intCast(anchor)) * high / 9;
}

pub fn make(index: usize, seed: u32) Case {
    if (index < 10) return .{ .stream = .{ .width = sample(index, 74897), .trailing = if (index == 9) 3 else 0 } };
    if (index < 10 + mixed_names.len) return switch (index - 10) {
        0 => .{ .stream = .{ .width = 112, .edges = true, .full = true } },
        1 => .{ .stream = .{ .width = 733 + seed % 2048, .waves = 9, .tables = 7 } },
        2 => .{ .stream = .{ .width = 16384, .pattern = .dense } },
        3 => .{ .stream = .{ .width = 16384, .pattern = .sparse } },
        4 => .{ .stream = .{ .width = 96, .waves = 511 } },
        5 => .{ .stream = .{ .width = 8192, .tables = 64 } },
        6 => .{ .lifetime = .{ .rounds = 8191, .width = 128, .seed = seed } },
        7 => .{ .lifetime = .{ .rounds = 29, .width = 33, .slots = 1411, .seed = seed } },
        8 => .{ .lifetime = .{ .shared = 3277 + seed % 2048, .seed = seed } },
        9 => .{ .lifetime = .{ .rounds = 19, .width = 17, .slots = 301, .shared = 1409, .seed = seed } },
        10 => .{ .lifetime = .{ .rounds = 11, .width = 128, .fault = 1, .seed = seed } },
        11 => .{ .lifetime = .{ .rounds = 7, .width = 25, .slots = 983, .fault = 2, .seed = seed } },
        12 => .{ .lifetime = .{ .rounds = 17, .width = 19, .slots = 391, .shared = 8193, .fault = 3, .seed = seed } },
        else => unreachable,
    };
    const i = index - 10 - mixed_names.len;
    return switch (i / 10) {
        0 => .{ .lifetime = .{ .rounds = sample(i % 10, 65536), .width = 16, .seed = seed } },
        1 => .{ .lifetime = .{ .rounds = 4096, .width = sample(i % 10, 128), .seed = seed } },
        2 => .{ .lifetime = .{ .rounds = 24, .width = 16, .slots = sample(i % 10, 2048), .seed = seed } },
        3 => .{ .lifetime = .{ .shared = sample(i % 10, 16384), .seed = seed } },
        4 => .{ .stream = .{ .width = 4096, .tables = 1 + sample(i % 10, 63) } },
        5 => .{ .stream = .{ .width = 96, .waves = 1 + sample(i % 10, 510) } },
        else => unreachable,
    };
}

fn put(target: u32, key: Value, value: Value) Op {
    return .{ .target = target, .action = 1, .key = key, .value = value };
}

fn get(target: u32, key: Value) Op {
    return .{ .target = target, .action = 0, .key = key };
}

fn handle(id: u32) Value {
    return .{ .tag = .handle, .bits = id };
}

const nan = Value{ .tag = .float, .bits = 0xfff0000000000001 };
const edge_ops = [_]Op{
    put(0, .{}, .{}),                                                        get(0, .{}),                                                         put(0, nan, .{}),                                       get(0, nan),
    put(0, .{}, Value.int(11)),                                              put(0, nan, Value.int(12)),                                          put(0, Value.float(-0.0), Value.int(13)),               get(0, Value.int(0)),
    put(0, Value.int(3), Value.float(-0.0)),                                 get(0, Value.float(3.0)),                                            put(0, Value.float(0x1p63), handle(0)),                 put(0, Value.float(-0x1p63), Value.int(15)),
    get(0, Value.int(-0x8000000000000000)),                                  get(0, Value.float(0x1p63)),                                         get(0, Value.int(0x7fffffffffffffff)),                  put(0, Value.float(0x1.fffffffffffffp62), Value.int(16)),
    get(0, Value.int(0x7ffffffffffffc00)),                                   put(0, Value.float(-0x1.0000000000001p63), Value.float(-0x1p-1074)), get(0, Value.float(-0x1.0000000000001p63)),             put(0, Value.float(0x1p-1074), Value.float(0x1p1023)),
    get(0, Value.float(0x1p-1074)),                                          put(0, Value.float(-0x1p-1074), Value.int(18)),                      get(0, Value.float(-0x1p-1074)),                        put(0, .{ .tag = .float, .bits = 0x7ff0000000000000 }, Value.int(19)),
    put(0, .{ .tag = .float, .bits = 0xfff0000000000000 }, Value.int(20)),   get(0, .{ .tag = .float, .bits = 0x7ff0000000000000 }),              get(0, .{ .tag = .float, .bits = 0xfff0000000000000 }), put(0, .{ .tag = .boolean, .bits = 0 }, .{ .tag = .boolean, .bits = 0 }),
    put(0, .{ .tag = .boolean, .bits = 1 }, .{ .tag = .string, .bits = 1 }), get(0, .{ .tag = .boolean, .bits = 0 }),                             get(0, .{ .tag = .boolean, .bits = 1 }),                put(0, .{ .tag = .string, .bits = 1 }, Value.int(21)),
    get(0, .{ .tag = .string, .bits = 1 }),                                  put(0, Value.float(3.0), .{}),                                       get(0, Value.int(3)),                                   put(0, Value.float(3.0), Value.int(22)),
    get(0, Value.int(3)),
};

fn streamKey(pattern: @FieldType(Stream, "pattern"), i: u32, seed: u32) Value {
    return switch (pattern) {
        .dense => Value.int(i),
        .sparse => Value.int(-4099 * @as(i64, i) - seed),
        .mixed => switch ((i +% seed) & 3) {
            0 => Value.int(i),
            1 => Value.int(-4099 * @as(i64, i) - seed),
            2 => Value.float(@as(f64, @floatFromInt(i)) + 0.5),
            else => .{ .tag = .string, .bits = i },
        },
    };
}

fn streamValue(i: u32, seed: u32, tables: u32) Value {
    return switch ((i +% (seed >> 16)) % 5) {
        0 => Value.int(@as(i64, i) * -31 - seed),
        1 => Value.float(@as(f64, @floatFromInt(i)) * -0.25 - 0.125),
        2 => .{ .tag = .boolean, .bits = (i >> 2) & 1 },
        3 => .{ .tag = .string, .bits = i ^ seed },
        else => handle(i % tables),
    };
}

pub fn fill(stream: Stream, seed: u32, ops: []Op) void {
    var at: usize = 0;
    if (stream.edges) {
        @memcpy(ops[0..edge_ops.len], &edge_ops);
        at = edge_ops.len;
    }
    if (stream.width == 0) return;
    const first = 1 % stream.tables;
    const second = 2 % stream.tables;
    ops[at..][0..3].* = .{
        put(0, handle(first), handle(second)), put(0, handle(second), handle(first)), get(0, handle(first)),
    };
    at += 3;
    for (0..stream.waves) |wave| {
        const base = @as(u32, @intCast(wave)) * stream.width;
        // Reverse reads catch probe-chain damage left by forward deletion.
        for (0..7) |pass| {
            for (0..stream.width) |j| {
                const forward: u32 = @intCast(j + 1);
                const i = base + if (pass & 1 == 0) forward else stream.width + 1 - forward;
                const key = streamKey(stream.pattern, i, seed);
                const target = switch (stream.tables) {
                    1 => 0,
                    3 => 1,
                    else => 1 + i % (stream.tables - 1),
                };
                ops[at] = switch (pass) {
                    0 => put(target, key, streamValue(i, seed, stream.tables)),
                    2, 6 => put(target, key, .{}),
                    4 => put(target, key, streamValue(i, seed ^ 0x8fa6351d, stream.tables)),
                    else => get(target, key),
                };
                at += 1;
            }
        }
    }
    ops[at..][0..3].* = .{ get(0, handle(first)), get(0, handle(second)), get(first, handle(0)) };
    for (ops[at + 3 ..]) |*op| op.* = get(0, handle(first));
}

test "case schedules fit the contract and leave no operation uninitialized" {
    try std.testing.expectEqual(@as(u32, 524288), make(9, 1).stream.len());
    for (0..modes) |i| switch (make(i, 4294967295)) {
        .stream => |s| {
            try std.testing.expect(s.len() <= 524288);
            const ops = try std.testing.allocator.alloc(Op, s.len());
            defer std.testing.allocator.free(ops);
            fill(s, 4294967295, ops);
            for (ops) |op| try std.testing.expect(op.target < s.tables and op.action <= 1);
        },
        .lifetime => |s| try std.testing.expect(s.rounds * (s.width + s.slots * (s.width + 1)) <= 4194304),
    };
}
