//! The same binary64 distributions feed two distinct contracts. No mode
//! switch in either candidate ABI; selection here is comptime only.
const std = @import("std");
const shared = @import("ring_common");
const exact = @import("exact");
const shortest_mode = @import("options").shortest_mode;
const modes = if (shortest_mode) 16 else 272;
const calls = 64;
extern fn shortest(bits: u64, out: [*]u8) u32;
extern fn significant(bits: u64, p: u8, out: [*]u8) u32;
const Row = struct { bits: u64, p: u8, text: [32]u8 = undefined, len: usize = 0 };
const Batch = [calls]Row;
fn oracle(row: *Row) !void {
    const x: f64 = @bitCast(row.bits);
    const mag = @abs(x);
    if (shortest_mode) {
        const scientific = mag != 0 and mag < 1e-7 or (mag >= 1e21 and row.bits >> 52 & 2047 != 2047);
        var buf: [64]u8 = undefined;
        const text = try std.fmt.float.render(&buf, x, .{ .mode = if (scientific) .scientific else .decimal });
        for (text, 0..) |c, i| {
            row.text[row.len] = c;
            row.len += 1;
            if (c == 'e' and text[i + 1] != '-') {
                row.text[row.len] = '+';
                row.len += 1;
            }
        }
    } else {
        if (row.bits >> 63 != 0 and x == x) {
            row.text[0] = '-';
            row.len = 1;
        }
        if (row.bits >> 52 & 2047 == 2047) {
            @memcpy(row.text[row.len..][0..3], if (x == x) "inf" else "nan");
            row.len += 3;
            return;
        }
        var buf: [64]u8 = undefined;
        const e = exact.decimalExponent(mag, row.p);
        const text = if (e < -4 or e >= row.p) try exact.scientific(&buf, mag, row.p - 1, 'e') else try exact.fixed(&buf, mag, @intCast(@as(i32, row.p) - 1 - e));
        const suffix = std.mem.findScalar(u8, text, 'e') orelse text.len;
        var n = suffix;
        if (std.mem.findScalar(u8, text[0..n], '.') != null) {
            while (text[n - 1] == '0') n -= 1;
            if (text[n - 1] == '.') n -= 1;
        }
        @memcpy(row.text[row.len..][0..n], text[0..n]);
        row.len += n;
        @memcpy(row.text[row.len..][0 .. text.len - suffix], text[suffix..]);
        row.len += text.len - suffix;
    }
}
fn inputs(mode: usize, seed: u32) !Batch {
    var rows: Batch = undefined;
    const group = mode % 16;
    var rng = shared.Rng{ .state = (@as(u64, seed) << 32) | group };
    const powers = [_]f64{ 1e-300, 1e-99, 1e-8, 1e-7, 1e-4, 1e-3, 1, 10, 1e15, 1e17, 1e21, 1e100, 1e308 };
    const specials = [_]u64{ 0, 1, 0x7ff0000000000000, 0x7ff8000000000000, 0x7ff0000000000001, 0x7fefffffffffffff, 0x0010000000000000, 0x000fffffffffffff };
    for (&rows, 0..) |*row, i| {
        const u = (@as(u64, rng.uniform(0, 0xffffffff)) << 32) | rng.uniform(0, 0xffffffff);
        const sign = u & (1 << 63);
        const bits: u64 = switch (group) {
            10 => u,
            11 => sign | (@as(u64, @bitCast(powers[i % powers.len])) + i % 3 - 1),
            12 => sign | @as(u64, @bitCast(@as(f64, @floatFromInt(i)) + 0.5)),
            13 => sign | (u & 0xfffffffffffff),
            14 => specials[i % specials.len] | (@as(u64, (i / 8) % 2) << 63),
            15 => sign | @as(u64, @bitCast(1.0 + @as(f64, @floatFromInt(u % 9000000)) / 1000000.0)),
            else => sign | ((group * 2047 / 9) << 52) | (u & 0xfffffffffffff),
        };
        row.* = .{ .bits = bits, .p = @intCast(mode / 16 + 1) };
        try oracle(row);
    }
    return rows;
}
fn sample(batch: *const Batch) !u64 {
    var out: [calls][96]u8 = undefined;
    var lengths: [calls]u32 = undefined;
    @memset(std.mem.asBytes(&out), 0xa5);
    shared.Fp.prepare();
    const start = try shared.now();
    for (batch, &out, &lengths, 0..) |row, *slot, *len, i| {
        const ptr = slot[16 + i % 32 ..].ptr;
        len.* = if (shortest_mode) shortest(row.bits, ptr) else significant(row.bits, row.p, ptr);
    }
    const stop = try shared.now();
    if (!shared.Fp.read().valid()) return error.BadFpControls;
    for (batch, &out, lengths, 0..) |row, *slot, n, i| {
        const offset = 16 + i % 32;
        if (n != row.len or !std.mem.eql(u8, slot[offset..][0..n], row.text[0..n])) return error.WrongResult;
        if (!std.mem.allEqual(u8, slot[0..offset], 0xa5) or !std.mem.allEqual(u8, slot[offset + 32 ..], 0xa5)) return error.OutOfBounds;
    }
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}
fn run(seed: u32) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    for (0..16) |i| {
        const batch = try inputs(10 + 16 * (if (shortest_mode) 0 else i), seed +% 1);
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
pub fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2) return 1;
    run(shared.parseSeed(argv[1]) catch return 1) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
pub fn verify() !void {
    for (0..modes) |mode| {
        const batch = try inputs(mode, 123);
        for (batch) |row| {
            if (mode % 16 < 10) try std.testing.expectEqual(mode % 16 * 2047 / 9, row.bits >> 52 & 2047);
            try std.testing.expectEqual(mode / 16 + 1, row.p);
        }
    }
}
