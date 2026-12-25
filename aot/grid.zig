//! Pure effect: a zero-based alternating quotient fold with a terminal scale.
//! No source identities or machine instructions belong in this proof.
const std = @import("std");

pub const Fold = struct {
    numerator: f64,
    stride: u32,
    intercept: u32,
    scale: f64,

    pub fn denominator(self: Fold, k: u32) f64 {
        return @floatFromInt(@as(u64, self.stride) * k + self.intercept);
    }

    pub fn term(self: Fold, k: u32) f64 {
        @setFloatMode(.strict);
        return (if (k & 1 == 0) self.numerator else -self.numerator) / self.denominator(k);
    }
};

pub const Event = struct { index: u32, delta: i32 };
pub const Plan = struct {
    fold: Fold,
    limit: u32,
    prefix: f64,
    bias: f64,
    events: [256]Event = undefined,
    count: usize = 0,
};

fn bits(x: f64) u64 {
    return @bitCast(x);
}

/// Certify every vectorizable prefix, not a sample. In one positive normal
/// binade, representation differences count ulps. Probe adjacent bias parities
/// to distinguish translation from a halfway rounding requiring correction.
pub fn prove(fold: Fold, limit: u32, budget: u32) !Plan {
    @setFloatMode(.strict);
    if (limit > budget) return error.ProofBudget;
    if (limit < 34 or fold.stride == 0 or fold.intercept == 0 or
        fold.denominator(limit) > 2147483647 or !(fold.numerator > 0) or
        !(fold.scale > 0 and fold.scale <= 0x1p52)) return error.InvalidDomain;
    var sum = fold.term(0) + fold.term(1);
    const exponent = bits(sum) >> 52;
    if (exponent == 0 or exponent >= 2047) return error.InvalidGrid;
    const base = (exponent << 52) | (1 << 51);
    const bias: f64 = @bitCast(base);
    const next: f64 = @bitCast(base + 1);
    var plan: Plan = .{ .fold = fold, .limit = limit, .prefix = sum, .bias = bias };
    for (2..limit) |index| {
        const k: u32 = @intCast(index);
        const term = fold.term(k);
        const before = bits(sum);
        sum += term;
        const translated = bits(bias + term);
        if (bits(sum) >> 52 != exponent or translated >> 52 != exponent) return error.GridCrossing;
        const diff: i64 = @bitCast((bits(sum) -% before) -% (translated -% base));
        if (diff == 0) continue;
        if ((diff != 1 and diff != -1) or bits(next + term) != translated +% 1 +% @as(u64, @bitCast(diff))) return error.NotTranslation;
        if (plan.count == plan.events.len) return error.EventBudget;
        plan.events[plan.count] = .{ .index = k, .delta = @intCast(diff) };
        plan.count += 1;
    }
    return plan;
}

const t = std.testing;
test "grid proof is bounded and rejects a change of exponent" {
    var f: Fold = .{ .numerator = 1, .stride = 2, .intercept = 1, .scale = 4 };
    try t.expectError(error.ProofBudget, prove(f, 100, 99));
    const plan = try prove(f, 100, 100);
    try t.expect(plan.events[0].index == 6 and plan.events[0].delta == 1);
    f.intercept = 3;
    try t.expectError(error.GridCrossing, prove(f, 100, 100));
    f.stride = 0;
    try t.expectError(error.InvalidDomain, prove(f, 100, 100));
}
