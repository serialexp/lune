const Rng = @import("ring_common").Rng;
pub const Session = struct { n: usize, buffers: usize = 1, cycles: usize = 1, grow: bool = false };
const extra = [_]usize{ 1, 16, 256, 511, 512, 513, 4096, 16384, 65536, 262144 };
pub const modes = 49;
pub const failures = [_]struct { n: usize, status: u32 }{
    .{ .n = 1 << 61, .status = 1 },       .{ .n = 0xffffffffffffffff, .status = 1 },
    .{ .n = (1 << 61) - 1, .status = 2 }, .{ .n = 1 << 26, .status = 2 },
};
pub fn make(mode: usize, seed: u32) Session {
    var rng = Rng{ .state = (@as(u64, seed) << 32) | mode };
    return switch (mode) {
        0...9 => .{ .n = mode * 1048576 / 9 },
        10...19 => .{ .n = extra[mode - 10] },
        20 => .{ .n = 65536, .buffers = 2 },
        21 => .{ .n = 1048576, .buffers = 4 },
        22 => .{ .n = 65536, .cycles = 16 },
        23 => .{ .n = rng.uniform(1, 65536), .cycles = rng.uniform(2, 5), .buffers = rng.uniform(1, 4) },
        24 => .{ .n = rng.uniform(256, 131072), .buffers = rng.uniform(2, 4), .grow = true },
        25...34 => .{ .n = 256 + (mode - 25) * (262144 - 256) / 9, .grow = true },
        35...44 => .{ .n = 65536, .cycles = 1 + (mode - 35) * 31 / 9 },
        45...48 => .{ .n = 262144, .buffers = mode - 44 },
        else => unreachable,
    };
}
