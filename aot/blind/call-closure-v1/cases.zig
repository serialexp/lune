const std = @import("std");
const Rng = @import("ring_common").Rng;

pub const Kind = enum(u8) { dispatch = 0, recurse = 1 };

pub const Case = struct {
    kind: Kind,
    // dispatch fields:
    steps: u64 = 0,
    m: u64 = 0,
    probe: i64 = 0,
    rounds: u32 = 2,
    flags: u32 = 0,
    // recurse fields:
    tail_steps: u64 = 0,
    n: u64 = 0,
    mode: u32 = 0,
    // shared fields:
    seed: i64,
    factor: f64,
};

pub const modes = 46;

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

pub const DispatchFail = struct {
    steps: u64,
    m: u64,
    rounds: u32,
    flags: u32,
    status: u32,
};

pub const dispatch_failures = [_]DispatchFail{
    .{ .steps = 16, .m = 16, .rounds = 0, .flags = 0, .status = 2 },
    .{ .steps = 16, .m = 16, .rounds = 5, .flags = 0, .status = 2 },
    .{ .steps = 16, .m = 16, .rounds = 1, .flags = 4, .status = 2 },
    .{ .steps = 16, .m = 16, .rounds = 1, .flags = 0xffff_fffc, .status = 2 },
    .{ .steps = 1 << 58, .m = 16, .rounds = 0, .flags = 0, .status = 2 }, // BAD_ARGS precedes OVERFLOW
    .{ .steps = 16, .m = 1 << 58, .rounds = 1, .flags = 4, .status = 2 }, // BAD_ARGS precedes OVERFLOW
    .{ .steps = 1 << 58, .m = 0, .rounds = 1, .flags = 0, .status = 1 },
    .{ .steps = 0xffff_ffff_ffff_ffff, .m = 0, .rounds = 1, .flags = 0, .status = 1 },
    .{ .steps = 0, .m = 1 << 58, .rounds = 1, .flags = 0, .status = 1 },
    .{ .steps = 0, .m = 0xffff_ffff_ffff_ffff, .rounds = 1, .flags = 0, .status = 1 },
    .{ .steps = 0, .m = (1 << 58) - 1, .rounds = 1, .flags = 0, .status = 3 },
    .{ .steps = 0, .m = 1 << 26, .rounds = 1, .flags = 0, .status = 3 },
};

pub const RecurseFail = struct {
    tail_steps: u64,
    n: u64,
    mode: u32,
    pad: u32,
    status: u32,
};

pub const recurse_failures = [_]RecurseFail{
    .{ .tail_steps = 16, .n = 16, .mode = 2, .pad = 0, .status = 2 },
    .{ .tail_steps = 16, .n = 16, .mode = 0, .pad = 1, .status = 2 },
    .{ .tail_steps = 1 << 58, .n = 16, .mode = 2, .pad = 0, .status = 2 }, // BAD_ARGS precedes OVERFLOW
    .{ .tail_steps = 16, .n = (1 << 28) + 1, .mode = 0, .pad = 7, .status = 2 }, // BAD_ARGS precedes OVERFLOW
    .{ .tail_steps = 1 << 58, .n = 0, .mode = 0, .pad = 0, .status = 1 },
    .{ .tail_steps = 0xffff_ffff_ffff_ffff, .n = 0, .mode = 0, .pad = 0, .status = 1 },
    .{ .tail_steps = 0, .n = (1 << 28) + 1, .mode = 0, .pad = 0, .status = 1 },
    .{ .tail_steps = 0, .n = 0xffff_ffff_ffff_ffff, .mode = 0, .pad = 0, .status = 1 },
};

fn pickSeed(rng: *Rng) i64 {
    const lo: u64 = rng.uniform(0, 0x7fff_ffff);
    const hi: u64 = rng.uniform(0, 0x7fff_ffff);
    const bits: u64 = (hi << 31) ^ lo;
    return if (rng.uniform(0, 1) == 1) -@as(i64, @intCast(bits)) else @as(i64, @intCast(bits));
}

fn defaultProbe(m: u64, rng: *Rng) i64 {
    if (m == 0) return 1;
    return @intCast(rng.uniform(1, @intCast(m)));
}

pub fn make(mode: usize, seed: u32) Case {
    var rng = Rng{ .state = (@as(u64, seed) << 32) | @as(u64, mode + 1) };
    const s = pickSeed(&rng);
    const fac = factors[rng.uniform(0, factors.len - 1)];
    return switch (mode) {
        // Axis 1: dispatch-m=0..65536 (0..9)
        0 => .{ .kind = .dispatch, .steps = 0, .m = 0, .seed = s, .factor = fac, .probe = 1, .rounds = 1, .flags = 0 },
        1...9 => blk: {
            const m: u64 = @as(u64, mode) * 65536 / 9;
            break :blk .{ .kind = .dispatch, .steps = 4096, .m = m, .seed = s, .factor = fac, .probe = defaultProbe(m, &rng), .rounds = 2, .flags = 0 };
        },
        // Mixed regimes (10..21)
        10 => .{ .kind = .dispatch, .steps = 1, .m = 1, .seed = s, .factor = fac, .probe = 1, .rounds = 1, .flags = 0 },
        11 => .{ .kind = .dispatch, .steps = 1024, .m = 512, .seed = s, .factor = fac, .probe = 257, .rounds = 2, .flags = 0 },
        12 => .{ .kind = .dispatch, .steps = 4096, .m = 1024, .seed = s, .factor = fac, .probe = 517, .rounds = 2, .flags = 0 },
        13 => .{ .kind = .dispatch, .steps = 262144, .m = 65536, .seed = s, .factor = fac, .probe = 32769, .rounds = 2, .flags = 2 },
        14 => .{ .kind = .dispatch, .steps = 1024, .m = 256, .seed = s, .factor = -0.0, .probe = 1, .rounds = 2, .flags = 0 },
        15 => .{ .kind = .dispatch, .steps = 1024, .m = 256, .seed = s, .factor = std.math.floatTrueMin(f64), .probe = 128, .rounds = 2, .flags = 2 },
        16 => .{ .kind = .dispatch, .steps = 1024, .m = 512, .seed = s, .factor = fac, .probe = 0, .rounds = 2, .flags = 0 },
        17 => blk: {
            const steps: u64 = rng.uniform(1, 65536);
            const m: u64 = rng.uniform(1, 32768);
            const fl: u32 = if (rng.uniform(0, 1) == 1) 2 else 0;
            break :blk .{
                .kind = .dispatch,
                .steps = steps,
                .m = m,
                .seed = s,
                .factor = fac,
                .probe = defaultProbe(m, &rng),
                .rounds = rng.uniform(1, 4),
                .flags = fl,
            };
        },
        18 => .{ .kind = .recurse, .tail_steps = 524288, .n = 1, .seed = s, .factor = fac, .mode = 0 },
        19 => .{ .kind = .recurse, .tail_steps = 131072, .n = 131072, .seed = s, .factor = fac, .mode = 1 },
        20 => .{ .kind = .recurse, .tail_steps = 0, .n = 1, .seed = s, .factor = -0.0, .mode = 0 },
        21 => .{
            .kind = .recurse,
            .tail_steps = rng.uniform(1, 131072),
            .n = rng.uniform(1, 65536),
            .seed = s,
            .factor = fac,
            .mode = rng.uniform(0, 1),
        },
        // Axis 2: dispatch-steps=0..524288 (22..31)
        22...31 => blk: {
            const steps: u64 = @as(u64, mode - 22) * 524288 / 9;
            break :blk .{ .kind = .dispatch, .steps = steps, .m = 256, .seed = s, .factor = fac, .probe = defaultProbe(256, &rng), .rounds = 2, .flags = 0 };
        },
        // Axis 3: rounds=1..4 (32..35)
        32...35 => .{ .kind = .dispatch, .steps = 4096, .m = 8192, .seed = s, .factor = fac, .probe = 4097, .rounds = @intCast(mode - 31), .flags = 0 },
        // Axis 4: recurse-n=0..131072 (36..45)
        36 => .{ .kind = .recurse, .tail_steps = 0, .n = 0, .seed = s, .factor = fac, .mode = 0 },
        37...45 => blk: {
            const n: u64 = @as(u64, mode - 36) * 131072 / 9;
            break :blk .{ .kind = .recurse, .tail_steps = 4096, .n = n, .seed = s, .factor = fac, .mode = 0 };
        },
        else => unreachable,
    };
}
