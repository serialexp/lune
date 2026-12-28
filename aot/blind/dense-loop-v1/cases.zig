const shared = @import("ring_common");
pub const batch = 16;
pub const regions = 10 + 9 + 4 + 7 * 3 + 10 * 4 + 10 * 4 + 5;
pub const Value = extern struct {
    bits: u64,
    kind: u64,
    pub fn int(x: i64) Value {
        return .{ .bits = @bitCast(x), .kind = 0 };
    }
    pub fn float(x: f64) Value {
        return .{ .bits = @bitCast(x), .kind = 1 };
    }
    pub fn i(self: Value) i64 {
        return @bitCast(self.bits);
    }
    pub fn f(self: Value) f64 {
        return if (self.kind == 0) @floatFromInt(self.i()) else @bitCast(self.bits);
    }
};
pub const Input = extern struct { n: u64, passes: u64, first: Value, limit: Value, step: Value, probe: i64 };
pub const Result = extern struct { status: u64 = 0, count: u64 = 0, fp: u64 = 0, sum: u64 = 0, present: u64 = 0, value: u64 = 0 };
const lo: i64 = -9223372036854775808;
const hi: i64 = 9223372036854775807;
const special = [_]u64{ 0x8000000000000000, 0, 1, 0x8000000000000001, 0x7ff0000000000000, 0xfff0000000000000, 0x7ff8000000000001, 0x43e0000000000000, 0xc3e0000000000000, 0x3fe0000000000000, 0xbfe0000000000000, 0x4340000000000000, 0x7fefffffffffffff, 0xffefffffffffffff, 0x3ff0000000000000, 0xbff0000000000000 };
fn signedAnchor(j: usize) i64 {
    return @intCast(@as(i128, lo) + @divFloor(@as(i128, 18446744073709551615) * j, 9));
}
fn typed(kind: usize, x: i64) Value {
    return .{ .bits = if (kind == 1) @bitCast(@as(f64, @floatFromInt(x))) else @bitCast(x), .kind = kind };
}
pub fn make(mode: usize, j: usize, seed: u32) Input {
    var rng = shared.Rng{ .state = (@as(u64, seed) << 32) | mode << 16 | j };
    const n = if (mode < 10) mode * 65536 / 9 else (j % 10) * 65536 / 9;
    const size: i64 = @intCast(n);
    var x = Input{ .n = n, .passes = 1 + j % 4, .first = Value.int(1), .limit = Value.int(size), .step = Value.int(1), .probe = switch (j % 8) {
        0 => lo,
        1 => -1,
        2 => 0,
        3 => 1,
        4 => size,
        5 => size + 1,
        6 => hi,
        else => @intCast(rng.uniform(0, @intCast(n))),
    } };
    const sign: i64 = if (j % 2 == 0) 1 else -1;
    if (sign < 0) {
        x.first = Value.int(size);
        x.limit = Value.int(1);
        x.step = Value.int(-1);
    }
    switch (mode) {
        0...9 => {
            if (j % 4 == 2) x.limit = Value.float(@as(f64, @floatFromInt(size)) / 2);
            if (j % 4 == 3) x.step = Value.float(-0.5);
        },
        10 => {
            x.first = Value.float(-3.25);
            x.limit = Value.float(4.125);
            x.step = Value.float(0.25);
        },
        11 => {
            x.first = Value.int(10);
            x.limit = Value.int(1);
            x.step = .{ .bits = 0x7ff8000000000000, .kind = 1 };
        },
        12 => {
            x.first = Value.int(3);
            x.limit = Value.int(1);
            x.step = Value.int(1);
        },
        13 => {
            x.step = if (j % 2 == 0) Value.int(0) else Value.float(-0.0);
        },
        14 => {
            x.n = ([_]u64{ 65537, 1 << 60, (1 << 60) - 1, 0xffffffffffffffff })[j % 4];
        },
        15 => {
            x.first = Value.int(if (sign > 0) hi - 1 else lo + 1);
            x.limit = Value.float(if (sign > 0) 0x1p63 else -0x1p63);
            x.step = Value.int(2 * sign);
        },
        16 => {
            x.first = .{ .bits = special[j], .kind = 1 };
            x.limit = Value.int(if (sign > 0) hi else lo);
            x.step = Value.float(@floatFromInt(sign));
        },
        17 => {
            if (j % 2 == 0) x.step = Value.int(0) else x.probe = 1;
        },
        18 => {
            x.n = rng.uniform(0, 65536);
            x.passes = rng.uniform(1, 4);
            x.first = typed(rng.uniform(0, 1), @as(i64, rng.uniform(0, 131072)) - 65536);
            x.limit = typed(rng.uniform(0, 1), @as(i64, rng.uniform(0, 131072)) - 65536);
            x.step = typed(rng.uniform(0, 1), @as(i64, rng.uniform(0, 8)) - 4);
            x.probe = @as(i64, rng.uniform(0, 131072)) - 32768;
        },
        19...22 => x.passes = mode - 18,
        23...29 => x.first = typed(mode - 23, x.first.i()),
        30...36 => x.limit = typed(mode - 30, x.limit.i()),
        37...43 => x.step = typed(mode - 37, x.step.i()),
        44...53 => x.first = typed(j % 2, signedAnchor(mode - 44)),
        54...63 => x.limit = typed(j % 2, signedAnchor(mode - 54)),
        64...73 => x.step = typed(j % 2, signedAnchor(mode - 64)),
        74...83 => x.probe = signedAnchor(mode - 74),
        84...93 => x.n = @intCast(@as(u128, 0xffffffffffffffff) * (mode - 84) / 9),
        94...103, 104...113, 114...123 => {
            // Finite anchors spanning both signs and all exponent bands.
            const rank = (mode - 94) % 10;
            const raw: u64 = @intCast(@as(u128, 0xffdfffffffffffff) * rank / 9);
            const value = Value{ .kind = 1, .bits = if (raw < 0x7ff0000000000000) 0xffefffffffffffff - raw else raw - 0x7ff0000000000000 };
            if (mode < 104) x.first = value else if (mode < 114) x.limit = value else x.step = value;
        },
        124 => x.limit = .{ .kind = 1, .bits = special[j] },
        125 => x.step = .{ .kind = 1, .bits = special[j] },
        126 => {
            const bound = ([_]i64{ 9007199254740993, 9007199254740995, -9007199254740993, -9007199254740995, lo + 1, hi, hi - 1023, lo })[j % 8];
            x.first = Value.float(@floatFromInt(bound));
            x.limit = Value.int(bound);
            x.step = Value.float(if (j < 8) 0x1p12 else -0x1p12);
        },
        127 => {
            x.n = j;
            x.first = Value.int(1);
            x.limit = Value.int(16);
            x.step = Value.int(1);
            x.probe = @intCast(j);
        },
        128 => {
            x.first = typed(2 + j % 5, 1);
            x.limit = typed(2 + (j + 1) % 5, 1);
            x.step = Value.int(0);
        },
        else => unreachable,
    }
    return x;
}
