//! One-sided filter: null always means redo this block by exact division.
//! Proof of the two-unit bound and modular test in grid-proof.md.
const grid = @import("grid.zig");
const V = @Vector(4, f64);
const U = @Vector(4, u64);
const D = @Vector(8, u32);
const lanes = 32;

fn power(field: u64) f64 {
    return @bitCast(field << 52);
}

pub const Block = struct {
    first: f64,
    stride: f64,
    scaled: f64,
    fraction: u6,
    steps: u32,

    pub fn init(p: *const grid.Plan, k: u32) ?Block {
        @setFloatMode(.strict);
        const e = @as(u64, @bitCast(p.bias)) >> 52;
        const f = p.fold;
        const first = f.denominator(k);
        const stride: f64 = @floatFromInt(f.stride);
        if (e < 128 or first < 0x1p17 * stride) return null;
        const units = f.numerator * power(2098 - e);
        const top = units / first;
        const field = @as(u64, @bitCast(top)) >> 52;
        if (field > 1023 + 35) return null;
        const fraction: u6 = @intCast(@min(32, 1023 + 49 - field));
        const target = @as(u32, 1) << @as(u5, @intCast((fraction - 7) / 2));
        const steps = @min(target, (p.limit - k) / lanes);
        if (steps < 4) return null;
        return .{ .first = first, .stride = stride, .scaled = units * power(1023 + @as(u64, fraction)), .fraction = fraction, .steps = steps };
    }

    pub fn length(self: Block) u32 {
        return self.steps * lanes;
    }

    pub fn parity(self: Block) ?u64 {
        @setFloatMode(.strict);
        const unit = @as(u64, 1) << self.fraction;
        const offset: f64 = @bitCast(@as(u64, 0x4330000000000000) + 3 * (unit / 2) + 2);
        const mask: U = @splat(unit - 1);
        const gap = self.stride * @as(f64, @floatFromInt(self.steps));
        var base: V = @as(V, @splat(self.first)) + V{ 0, 1, 2, 3 } * @as(V, @splat(gap));
        var offsets: [lanes / 4]V = undefined;
        var inverse: [lanes / 4]V = undefined;
        inline for (0..lanes / 4) |i| {
            offsets[i] = @splat(@as(f64, @floatFromInt(4 * i)) * gap);
            inverse[i] = @as(V, @splat(1)) / (base + offsets[i]);
        }
        var min: D = @splat(0xffffffff);
        var acc: U = @splat(0);
        for (0..self.steps) |_| {
            inline for (0..lanes / 4) |i| {
                const packed_bits: U = @bitCast(@mulAdd(V, @splat(self.scaled), inverse[i], @splat(offset)));
                acc ^= packed_bits;
                min = @min(min, @as(D, @bitCast(packed_bits & mask)));
            }
            base += @as(V, @splat(self.stride));
            inline for (0..lanes / 4) |i| {
                const m = if (i == 0) base else base + offsets[i];
                const residual = @mulAdd(V, -m, inverse[i], @as(V, @splat(1)));
                const correction = @mulAdd(V, residual, residual, residual);
                inverse[i] = @mulAdd(V, inverse[i], correction, inverse[i]);
            }
        }
        // The high halves are all zero because fraction <= 32.
        if (@reduce(.Min, @as(U, @bitCast(min))) <= 4) return null;
        return (@reduce(.Xor, acc) >> self.fraction) & 1;
    }
};
// Construct a reciprocal walk whose first scaled value is exactly at, or
// just to either side of, a rounding boundary. A single tie forces replay.
test "rotated residue rejects ties across fractional widths and lane positions" {
    const t = @import("std").testing;
    for (14..33) |width| {
        const f: u6 = @intCast(width);
        const unit = @as(u64, 1) << f;
        for ([_]u32{ 0, 3, 4, 63, 127 }) |index| {
            const m: f64 = @floatFromInt(131072 + index);
            const block: Block = .{ .first = 131072, .stride = 1, .fraction = f, .steps = 4, .scaled = m * @as(f64, @floatFromInt(3 * unit / 2)) };
            try t.expect(block.parity() == null);
        }
        // A constant synthetic denominator isolates both edges of the mask.
        for (0..7) |i| {
            const rounded = 3 * unit / 2 + i - 3;
            const block: Block = .{ .first = 1, .stride = 0, .fraction = f, .steps = 4, .scaled = @floatFromInt(rounded) };
            try t.expect((block.parity() == null) == (i >= 1 and i <= 5));
        }
    }
}
test "accepted walks match the XOR of independently rounded divisions" {
    @setFloatMode(.strict);
    const t = @import("std").testing;
    const z: f64 = 0x1.8p52;
    for ([_]u32{ 4, 4096 }) |steps| {
        var seen: u8 = 0;
        for (0..32) |i| {
            const first: f64 = @floatFromInt(131072 + 9973 * i);
            const block: Block = .{ .first = first, .stride = 1, .fraction = 32, .steps = steps, .scaled = 0x1.01p66 };
            const actual = block.parity() orelse continue;
            var expected: u64 = 0;
            for (0..block.length()) |j| {
                const x = 0x1.01p34 / (first + @as(f64, @floatFromInt(j)));
                const even: u64 = @bitCast(z + x);
                const odd: u64 = @bitCast((z + 1) + x);
                try t.expectEqual(even + 1, odd);
                expected ^= even & 1;
            }
            try t.expectEqual(expected, actual);
            seen |= @as(u8, 1) << @intCast(actual);
            if (seen == 3) break;
        }
        try t.expectEqual(3, seen);
    }
}
