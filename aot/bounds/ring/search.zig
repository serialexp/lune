const std = @import("std");
pub const debug = @import("jit_unwind").debug;

// Full rectangular rows, radix 2^k, two-level power table. Charge the
// shared phase constants and an alignment allowance before admitting a plan.
const Plan = struct {
    shift: u5,
    fractional: bool,
    paired: bool,

    fn bytes(p: Plan) usize {
        return 88 * 512 + 4096 + (@as(usize, 4) << p.shift) + 8 * ((@as(usize, 1_000_000) >> p.shift) + 1);
    }
    fn legal(p: Plan) bool {
        return p.shift >= 7 and p.bytes() <= 65536;
    }
    // Four address/phase multiplies, four payload products, two reductions.
    // Constant remainder by reciprocal uses high and low products, versus
    // one high product for an already fractionally scaled operand.
    fn products(p: Plan) u8 {
        return if (p.fractional) 10 else 12;
    }
};

fn search(emit: bool) !void {
    var count: usize = 0;
    var shortest: u8 = 255;
    var witnesses: usize = 0;
    for (0..21) |shift| {
        for (0..4) |flags| {
            const plan = Plan{ .shift = @intCast(shift), .fractional = flags & 1 != 0, .paired = flags & 2 != 0 };
            if (!plan.legal()) continue;
            count += 1;
            if (plan.products() < shortest) {
                shortest = plan.products();
                witnesses = 0;
            }
            if (plan.products() == shortest) witnesses += 1;
            if (emit) std.debug.print("plan {d} {} {} {d} {d}\n", .{ shift, plan.fractional, plan.paired, plan.bytes(), plan.products() });
        }
    }
    if (count != 8 or shortest != 10 or witnesses != 4) return error.UnexpectedGrammar;
}

pub fn main() !void {
    try search(true);
}

test "all radix splits in the finite grammar" {
    try search(false);
    for (0..21) |shift| {
        const p = Plan{ .shift = @intCast(shift), .fractional = true, .paired = false };
        try std.testing.expect(p.legal() == (shift == 10 or shift == 11));
    }
}

test "sparse phase indices and reserved slots across the full range" {
    var seen: [16]bool = @splat(false);
    for (0..1_000_001) |i| {
        const n: u32 = @intCast(i);
        const slot = (n *% 330382100) >> 28;
        try std.testing.expect(slot == (n % 13) * 16 / 13);
        seen[slot] = true;
    }
    for (seen, 0..) |used, i| try std.testing.expect(used == (i != 5 and i != 10 and i != 15));
}

test "one-sided fraction error budget and its failure boundary" {
    const m = 1_000_000_007;
    const radix = 1 << 64;
    try std.testing.expect((2 * (m - 1) + 87 + 2) * m < radix);
    // Exceeding the bound can change the integer answer, not just its cost.
    const encoded = (radix + m - 1) / m;
    const weight = 100 * m;
    try std.testing.expect(((encoded * weight) % radix) * m / radix != weight % m);
}
test "periodic denominators never vanish, including aligned lengths" {
    var stride: u64 = 1;
    for (0..13) |_| stride = stride * 31 % 1_000_000_007;
    var value: u64 = 1;
    for (1..4097) |_| {
        value = value * stride % 1_000_000_007;
        try std.testing.expect(value != 1);
    }
}
