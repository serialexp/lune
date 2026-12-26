//! A sufficient certificate for unsigned division by an invariant divisor.
//! With R = ceil(2^(64+s)/d), the excess in x*R/2^(64+s) over x/d
//! must be strictly below 1/d, the smallest distance to the next integer.
const std = @import("std");

pub const Quotient = struct { multiplier: u64, shift: u6 };

pub fn certify(d: u32, limit: u64, shift: u6) ?Quotient {
    if (d < 2) return null;
    const unit = @as(u128, 1) << (64 + @as(u7, shift));
    const r = (unit - 1) / d + 1;
    if (r > 0xffffffffffffffff or limit * (r * d - unit) >= unit) return null;
    return .{ .multiplier = @intCast(r), .shift = shift };
}

pub fn fullRange(d: u32) ?Quotient {
    if (d < 2) return null;
    return certify(d, 0xffffffffffffffff, 31 - @clz(d - 1));
}

test "reciprocal requires a fitting multiplier and a strict error bound" {
    const t = std.testing;
    try t.expect(fullRange(0) == null and fullRange(1) == null);
    try t.expect(fullRange(7) == null);
    try t.expect(certify(7, 0xffffffff, 0) != null);
    try t.expect(certify(3, 1 << 63, 0) == null);
    try t.expect(certify(3, (1 << 63) - 1, 0) != null);
    for ([_]u32{ 2, 3, 5, 8, 13, 1_000_000_007, 0xffffffff }) |d| {
        const q = fullRange(d).?;
        for ([_]u64{ 0, 1, d - 1, d, @as(u64, d) + 1, 0xfffffffffffffffe, 0xffffffffffffffff }) |x| {
            const high: u64 = @intCast((@as(u128, x) * q.multiplier) >> 64);
            try t.expectEqual(x / d, high >> q.shift);
        }
    }
}
