const std = @import("std");
const shared = @import("ring_common");
const numeral = @import("numeral");
pub const debug = @import("jit_unwind").debug;
const Result = extern struct { bits: i64, kind: u64 };
extern fn number(s: [*:0]const u8) Result;
comptime {
    if (!@import("builtin").is_test) @export(&runMain, .{ .name = "main" });
}
const calls = 32;
const modes = 18;
const Row = struct { text: [:0]const u8, want: Result };
const Batch = [calls]Row;
var storage: [calls][131104]u8 = undefined;
fn oracle(text: []const u8) Result {
    const n = numeral.parse(std.mem.trim(u8, text, numeral.space)) orelse return .{ .bits = 0, .kind = 0 };
    return switch (n) {
        .int => |x| .{ .kind = 1, .bits = x },
        .float => |x| .{ .kind = 2, .bits = @bitCast(x) },
    };
}
const signed = [_][]const u8{ "0", "-0", "9223372036854775807", "9223372036854775808", "-9223372036854775808", "-9223372036854775809", "+0000000000000000000001", "\r\n-42\x0b\x0c" };
const edges = [_][]const u8{ "5e-324", "-1e-400", "1.7976931348623157e308", "1.7976931348623159e308", "1.00000000000000011102230246251565404236316680908203125", "-0x1p-1075", "0x1.00000000000008p0", "0x1.fffffffffffffp1023" };
const invalid = [_][]const u8{ "", "+", "0x", "--1", "\xff", "NaN", "inf", "1.1e+", "-x", "1_2", "  . ", "0xp2", "0b01", "1e2.", "0x1p 2", "9 8" };
fn make(buf: []u8, mode: usize, i: usize, rng: *shared.Rng) ![]const u8 {
    const x = rng.uniform(0, 99999999);
    switch (mode) {
        10 => return std.mem.print(buf, "{d}", .{x % 1000000}),
        11 => return signed[i % signed.len],
        12 => return switch (i % 3) {
            0 => std.mem.print(buf, "0x{x}", .{x}),
            1 => std.mem.print(buf, "-0X{x}.{x}p{d}", .{ x, x, i }),
            else => std.mem.print(buf, "0xFFFFFFFFFFFFFFFF{x}", .{x}),
        },
        13 => return std.mem.print(buf, " {d}.{d} ", .{ x % 10000, x }),
        14 => return std.mem.print(buf, "-{d}e{d}", .{ x, @as(i64, rng.uniform(0, 700)) - 350 }),
        15 => return edges[i % edges.len],
        16 => return invalid[i % invalid.len],
        else => {},
    }
    const n = if (mode == 17) rng.uniform(0, 131071) else mode * 131071 / 9;
    const t = buf[0..n];
    if (n < 4) {
        @memset(t, '0');
        return t;
    }
    @memset(t, " 900"[i % 4]);
    t[n - 1] = @intCast('0' + x % 10);
    if (i % 4 == 2) {
        t[0] = '.';
        t[1] = '1';
    }
    if (i % 4 == 3) t[n - 1] = 'z';
    return t;
}
fn inputs(mode: usize, seed: u32) !Batch {
    var batch: Batch = undefined;
    var rng: shared.Rng = .{ .state = (@as(u64, seed) << 32) | mode };
    for (&storage, &batch, 0..) |*s, *row, i| {
        const buf = s[i..];
        const text = try make(buf, mode, i, &rng);
        if (buf.ptr != text.ptr) @memcpy(buf[0..text.len], text);
        buf[text.len] = 0;
        row.* = .{ .text = buf[0..text.len :0], .want = oracle(text) };
    }
    return batch;
}
fn sample(batch: *const Batch) !u64 {
    var results: [calls]Result = undefined;
    shared.Fp.prepare();
    const start = try shared.now();
    for (batch, &results) |row, *r| r.* = number(row.text.ptr);
    const stop = try shared.now();
    if (!shared.Fp.read().valid()) return error.BadFpControls;
    for (batch, results) |row, r| if (r.kind != row.want.kind or r.bits != row.want.bits) return error.WrongResult;
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}
fn run(seed: u32) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    for (0..8) |i| {
        const batch = try inputs(10 + i, seed +% 1);
        _ = try sample(&batch);
    }
    var buf: [modes * shared.samples * 28]u8 = undefined;
    var used: usize = 0;
    for (0..modes) |mode| {
        const batch = try inputs(mode, seed);
        _ = try sample(&batch);
        for (0..shared.samples) |_| {
            const ns = try sample(&batch);
            const line = try std.mem.print(buf[used..], "{d} {d} {d}\n", .{ batch.len, mode, ns });
            used += line.len;
        }
    }
    try shared.writeAll(1, buf[0..used]);
}
fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2) return 1;
    run(shared.parseSeed(argv[1]) catch return 1) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
test "length anchors, nil, signed and exact float dispositions" {
    for (0..10) |mode| {
        const batch = try inputs(mode, 1);
        for (batch) |r| try std.testing.expectEqual(mode * 131071 / 9, r.text.len);
    }
    for (invalid) |s| try std.testing.expectEqual(0, oracle(s).kind);
    for (edges) |s| try std.testing.expectEqual(2, oracle(s).kind);
    try std.testing.expectEqual(-1, oracle("0xffffffffffffffff").bits);
}
