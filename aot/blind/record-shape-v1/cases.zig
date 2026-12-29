const std = @import("std");
const Rng = @import("ring_common").Rng;

pub const Kind = enum(u8) { retained = 0, churn = 1 };

pub const Case = struct {
    kind: Kind,
    n: u64,
    seed: i64,
    factor: f64,
    probe: i64 = 0,
    passes: u32 = 2,
    flags: u32 = 0,
    mode: u32 = 0,
};

pub const modes = 44;

const factors = [_]f64{ 0.125, -0.25, 0.375, 0.0625, -0.5, 0.75, 1.25, -0.125 };

pub fn factorString(f: f64) []const u8 {
    const bits: u64 = @bitCast(f);
    return switch (bits) {
        @as(u64, @bitCast(@as(f64, 0.125))) => "0.125",
        @as(u64, @bitCast(@as(f64, -0.25))) => "-0.25",
        @as(u64, @bitCast(@as(f64, 0.375))) => "0.375",
        @as(u64, @bitCast(@as(f64, 0.0625))) => "0.0625",
        @as(u64, @bitCast(@as(f64, -0.5))) => "-0.5",
        @as(u64, @bitCast(@as(f64, 0.75))) => "0.75",
        @as(u64, @bitCast(@as(f64, 1.25))) => "1.25",
        @as(u64, @bitCast(@as(f64, -0.125))) => "-0.125",
        @as(u64, @bitCast(@as(f64, -0.0))) => "-0.0",
        @as(u64, @bitCast(std.math.floatTrueMin(f64))) => "5e-324",
        @as(u64, @bitCast(@as(f64, 1e308))) => "1e308",
        else => unreachable,
    };
}

pub const RetainedFail = struct {
    n: u64,
    passes: u32,
    flags: u32,
    status: u32,
};

pub const retained_failures = [_]RetainedFail{
    .{ .n = 16, .passes = 0, .flags = 0, .status = 2 },
    .{ .n = 16, .passes = 5, .flags = 0, .status = 2 },
    .{ .n = 16, .passes = 1, .flags = 2, .status = 2 },
    .{ .n = 1 << 58, .passes = 0, .flags = 0, .status = 2 }, // BAD_ARGS precedes OVERFLOW
    .{ .n = 1 << 58, .passes = 1, .flags = 0, .status = 1 },
    .{ .n = 0xffff_ffff_ffff_ffff, .passes = 1, .flags = 0, .status = 1 },
    .{ .n = (1 << 58) - 1, .passes = 1, .flags = 0, .status = 3 },
    .{ .n = 1 << 26, .passes = 1, .flags = 0, .status = 3 },
};

fn pickSeed(rng: *Rng) i64 {
    const lo: u64 = rng.uniform(0, 0x7fff_ffff);
    const hi: u64 = rng.uniform(0, 0x7fff_ffff);
    const bits: u64 = (hi << 31) ^ lo;
    return if (rng.uniform(0, 1) == 1) -@as(i64, @intCast(bits)) else @as(i64, @intCast(bits));
}

fn defaultProbe(n: u64, rng: *Rng) i64 {
    if (n == 0) return 1;
    return @intCast(rng.uniform(1, @intCast(n)));
}

pub fn make(mode: usize, seed: u32) Case {
    var rng = Rng{ .state = (@as(u64, seed) << 32) | @as(u64, mode + 1) };
    const s = pickSeed(&rng);
    const fac = factors[rng.uniform(0, factors.len - 1)];
    return switch (mode) {
        0...9 => blk: {
            const n: u64 = @as(u64, mode) * 262144 / 9;
            break :blk .{ .kind = .retained, .n = n, .seed = s, .factor = fac, .probe = defaultProbe(n, &rng), .passes = 2, .flags = 0 };
        },
        10 => .{ .kind = .retained, .n = 1, .seed = s, .factor = fac, .probe = 1, .passes = 1, .flags = 0 },
        11 => .{ .kind = .retained, .n = 16, .seed = s, .factor = fac, .probe = 9, .passes = 2, .flags = 0 },
        12 => .{ .kind = .retained, .n = 256, .seed = s, .factor = fac, .probe = 131, .passes = 2, .flags = 0 },
        13 => .{ .kind = .retained, .n = 1024, .seed = s, .factor = fac, .probe = 517, .passes = 2, .flags = 0 },
        14 => .{ .kind = .retained, .n = 32768, .seed = s, .factor = fac, .probe = 16385, .passes = 2, .flags = 0 },
        15 => .{ .kind = .retained, .n = 1024, .seed = s, .factor = fac, .probe = 517, .passes = 2, .flags = 1 },
        16 => .{ .kind = .retained, .n = 32768, .seed = s, .factor = fac, .probe = 16385, .passes = 2, .flags = 1 },
        17 => .{ .kind = .retained, .n = 262144, .seed = s, .factor = fac, .probe = 131073, .passes = 2, .flags = 1 },
        18 => .{ .kind = .retained, .n = 4096, .seed = s, .factor = -0.0, .probe = 1, .passes = 2, .flags = 0 },
        19 => .{ .kind = .retained, .n = 4096, .seed = s, .factor = std.math.floatTrueMin(f64), .probe = 2048, .passes = 2, .flags = 1 },
        20 => .{ .kind = .retained, .n = 1024, .seed = s, .factor = 1e308, .probe = 512, .passes = 2, .flags = 0 },
        21 => .{ .kind = .retained, .n = 4096, .seed = s, .factor = fac, .probe = 0, .passes = 2, .flags = 0 },
        22 => blk: {
            const n: u64 = rng.uniform(1, 65536);
            break :blk .{
                .kind = .retained,
                .n = n,
                .seed = s,
                .factor = fac,
                .probe = defaultProbe(n, &rng),
                .passes = rng.uniform(1, 4),
                .flags = rng.uniform(0, 1),
            };
        },
        23 => blk: {
            const n: u64 = rng.uniform(65536, 262144);
            break :blk .{
                .kind = .retained,
                .n = n,
                .seed = s,
                .factor = fac,
                .probe = defaultProbe(n, &rng),
                .passes = rng.uniform(1, 4),
                .flags = rng.uniform(0, 1),
            };
        },
        24 => .{ .kind = .churn, .n = 1, .seed = s, .factor = fac, .mode = 0 },
        25 => .{ .kind = .churn, .n = 4096, .seed = s, .factor = fac, .mode = 0 },
        26 => .{ .kind = .churn, .n = 65536, .seed = s, .factor = fac, .mode = 0 },
        27 => .{ .kind = .churn, .n = 65536, .seed = s, .factor = fac, .mode = 1 },
        28 => .{ .kind = .churn, .n = 524288, .seed = s, .factor = fac, .mode = 1 },
        29 => .{
            .kind = .churn,
            .n = rng.uniform(1, 524288),
            .seed = s,
            .factor = fac,
            .mode = rng.uniform(0, 1),
        },
        30...33 => .{
            .kind = .retained,
            .n = 32768,
            .seed = s,
            .factor = fac,
            .probe = defaultProbe(32768, &rng),
            .passes = @intCast(mode - 29),
            .flags = 0,
        },
        34...43 => .{
            .kind = .churn,
            .n = @as(u64, mode - 34) * 524288 / 9,
            .seed = s,
            .factor = fac,
            .mode = 0,
        },
        else => unreachable,
    };
}
