//! Finite storage and sink-call bounds, not a minimum instruction count.
const std = @import("std");
const expect = std.testing.expect;
const block = 4096;

// One 192-bit anchor per quotient; exact 64-bit fine factors and step.
fn bytes(width: i32) i32 {
    const anchors = @divFloor(324, width) - @divFloor(-292, width) + 1;
    return anchors * 24 + width * 8;
}

test "all admissible single-limb radix steps and the minimum payload" {
    var step: u128 = 1;
    var width: i32 = 0;
    var best: i32 = 9872;
    var winner: i32 = 0;
    while (step * 5 < 1 << 64) {
        step *= 5;
        width += 1;
        if (bytes(width) < best) {
            best = bytes(width);
            winner = width;
        }
    }
    try expect(width == 27 and winner == 27 and best == 792);
}

// Independently reconstruct the upward-rounded 192-bit anchors and compare
// all 617 recombinations with exact wide-integer division, not sample floats.
fn exact(k: i32) u128 {
    var power: u1024 = 1;
    for (0..@abs(k)) |_| power *= 5;
    const b = 1023 - @clz(power);
    if (k < 0) return @intCast((@as(u1024, 1) << @intCast(128 + b)) / power + 1);
    const norm = if (b < 127) power << @intCast(127 - b) else power >> @intCast(b - 127);
    return @intCast(norm + 1);
}

test "compact and direct normalized factors equal floor plus one" {
    const step: u256 = 7450580596923828125;
    var anchors: [24]u256 = undefined;
    anchors[11] = 1 << 191;
    for (12..24) |i| {
        const product = anchors[i - 1] * step;
        const shift: u8 = if (product >= 1 << 254) 63 else 62;
        anchors[i] = ((product - 1) >> shift) + 1;
    }
    for (0..11) |i| {
        const prev = anchors[11 - i];
        const shift: u8 = if ((prev >> 128) < 2 * step) 63 else 62;
        anchors[10 - i] = ((prev << shift) - 1) / step + 1;
    }
    for (5..622) |u| {
        const q = (u * 2428) >> 16;
        try expect(q == u / 27 and q < anchors.len);
        var fine: u64 = 1;
        for (0..u % 27) |_| fine *= 5;
        fine <<= @intCast(@clz(fine));
        const product = anchors[q] * fine;
        const shift: u8 = if (product >= 1 << 255) 128 else 127;
        try expect((product >> shift) + 1 == exact(@as(i32, @intCast(u)) - 297));
    }
}

// Stream = one arbitrary immutable span and one distinct LF. The grammar
// partitions a prefix into full buffered blocks, optionally sends the rest
// directly, and buffers any remaining suffix together with LF.
fn writes(len: usize, blocks: usize) usize {
    const remaining = len - blocks * block;
    return blocks + @as(usize, @intFromBool(remaining >= block)) + 1;
}

test "minimal successful calls for every span through one MiB plus LF" {
    for (0..1048577) |len| {
        const minimum: usize = if (len < block) 1 else 2;
        try expect(writes(len, 0) == minimum);
        try expect(len / block + 1 >= minimum);
    }
    // All internal choices are invariant within each quotient class.
    for (0..257) |q| {
        for (0..q + 1) |prefix| try expect(writes(q * block, prefix) >= writes(q * block, 0));
    }
}
