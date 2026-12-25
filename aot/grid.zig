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
    return certify(fold, limit, budget, .scalar, null);
}

pub const Strategy = enum { scalar, exact, filtered };
pub const Stats = struct {
    scalar: u32 = 0,
    exact: u32 = 0,
    tie_blocks: u32 = 0,
    attempted: u32 = 0,
    replayed: u32 = 0,
};

/// Requires binary64 nearest-even rounding with gradual underflow. The native
/// boundary checks MXCSR. Supply fresh counters; they count terms evaluated,
/// including the full SIMD group when ordered replay rejects within a group.
pub fn certify(fold: Fold, limit: u32, budget: u32, strategy: Strategy, stats: ?*Stats) !Plan {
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
    const parallel = @import("grid_parallel.zig");
    if (strategy != .scalar and parallel.interior(&plan)) {
        try parallel.scan(&plan, strategy == .filtered, stats);
        return plan;
    }
    for (2..limit) |index| {
        if (stats) |s| s.scalar += 1;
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
fn compare(f: Fold, n: u32) !void {
    const oracle = prove(f, n, n);
    for ([_]Strategy{ .exact, .filtered }) |mode| {
        var counts: Stats = .{};
        const candidate = certify(f, n, n, mode, &counts);
        if (oracle) |a| {
            const b = try candidate;
            try t.expectEqual(bits(a.prefix), bits(b.prefix));
            try t.expectEqual(bits(a.bias), bits(b.bias));
            try t.expectEqual(a.count, b.count);
            for (a.events[0..a.count], b.events[0..b.count]) |x, y| try t.expectEqual(x, y);
            try t.expectEqual(n - 2, counts.scalar + counts.exact + counts.attempted - counts.replayed);
        } else |err| try t.expectError(err, candidate);
    }
}

test "parity and filter preserve exact corrections, tails and rejection reasons" {
    var f: Fold = .{ .numerator = 1, .stride = 2, .intercept = 1, .scale = 4 };
    for (34..99) |n| try compare(f, @intCast(n));
    for ([_]u32{ 131071, 131072, 131199, 131200, 131201, 524287, 1000003 }) |n| try compare(f, n);
    var counts: Stats = .{};
    _ = try certify(f, 1000003, 1000003, .filtered, &counts);
    try t.expect(counts.attempted > counts.replayed and counts.replayed > 0 and counts.tie_blocks > 0);
    for ([_]f64{ 0x1p-1074, 0x1p-1021, 0x1p-895, 0x1p-894, 1.5, 0x1.fffffffffffffp1023 }) |a| {
        f.numerator = a;
        try compare(f, 160001);
    }
    f.numerator = 1;
    f.intercept = 3;
    try compare(f, 50000000);
    f.stride = 0;
    try compare(f, 34);
    try t.expectError(error.ProofBudget, certify(f, 50000001, 50000000, .filtered, null));
}

test "varied alternating affine quotients agree with literal solver" {
    var seed: u32 = 721;
    for (0..96) |i| {
        seed = seed *% 1664525 +% 1013904223;
        const d = 1 + seed % 4000;
        const b = 1 + (seed >> 13) % d;
        const a: f64 = @bitCast((@as(u64, 1 + seed % 2046) << 52) | (@as(u64, seed) << 20));
        try compare(.{ .numerator = a, .stride = d, .intercept = b, .scale = 1 }, if (i % 4 == 0) 270000 + seed % 50000 else 1000 + seed % 1024);
    }
}
test "large invalid inputs stop at the first crossing without scanning to the cap" {
    const f: Fold = .{ .numerator = 1, .stride = 2, .intercept = 3, .scale = 4 };
    for ([_]Strategy{ .scalar, .exact, .filtered }) |mode| {
        var stats: Stats = .{};
        try t.expectError(error.GridCrossing, certify(f, 50_000_000, 50_000_000, mode, &stats));
        try t.expect(stats.scalar == 1 and stats.exact == 0 and stats.attempted == 0);
    }
}
test "a valid boundary fold takes the literal path rather than rejecting" {
    const f: Fold = .{ .numerator = 2 - 0x1p-50, .stride = 3, .intercept = 2, .scale = 1 };
    try compare(f, 1024);
    var stats: Stats = .{};
    _ = try certify(f, 1024, 1024, .filtered, &stats);
    try t.expectEqual(1022, stats.scalar);
}
