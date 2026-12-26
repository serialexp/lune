//! Lower a private cyclic overwrite feeding a modular affine carry. The
//! table domain and the arithmetic domain are independent of observed inputs.
const std = @import("std");

pub const Fold = extern struct {
    period: u32,
    base: u32,
    modulus: u32,
    intercept: u32,
    slope: u32,
    initial: u32,
};

pub const Plan = struct {
    fold: Fold,
    bucket_mul: u32,
    rows: [88][64]u64,
    low: [1024]u32,
    high: [977]u64,
};

const Series = [15]u32;
const Affine = struct { u: Series, v: Series };
const Field = struct {
    m: u32,
    reciprocal: u64,
    tail: u64,

    fn init(m: u32) Field {
        // Strict lower approximation to 1/m. Its 64-bit prefix suffices
        // for products; keep the next limb for exact coefficient rounding.
        const r = ~@as(u128, 0) / m;
        return .{ .m = m, .reciprocal = @intCast(r >> 64), .tail = @truncate(r) };
    }

    fn add(f: Field, x: u32, y: u32) u32 {
        const s = x + y;
        return if (s >= f.m) s - f.m else s;
    }
    fn sub(f: Field, x: u32, y: u32) u32 {
        return if (x >= y) x - y else x + f.m - y;
    }
    fn mul(f: Field, x: u32, y: u32) u32 {
        const product = @as(u64, x) * y;
        const q: u64 = @intCast((@as(u128, product) * f.reciprocal) >> 64);
        const r = product - q * f.m;
        return @intCast(if (r >= f.m) r - f.m else r);
    }
    fn pow(f: Field, base: u32, exponent: u32) u32 {
        var x = base;
        var n = exponent;
        var a: u32 = 1;
        while (n != 0) : (n >>= 1) {
            if (n & 1 != 0) a = f.mul(a, x);
            x = f.mul(x, x);
        }
        return a;
    }
    fn inverse(f: Field, x: u32) !u32 {
        // Extended Euclid works for every unit, not just prime moduli.
        // Signed coefficients alternate and grow at most to m/gcd(x,m).
        var a = f.m;
        var b = x;
        var prev: i64 = 0;
        var curr: i64 = 1;
        while (b != 0) {
            const q = a / b;
            const remainder = a % b;
            const next = prev - q * curr;
            a = b;
            b = remainder;
            prev = curr;
            curr = next;
        }
        if (a != 1) return error.SingularCycle;
        return @intCast(if (prev < 0) prev + f.m else prev);
    }
    fn fraction(f: Field, x: u32) u64 {
        // For x>0 the approximation is strictly below x*2^64/m by
        // at most x/2^64 < 1/m. Thus floor + 1 is the exact ceiling,
        // including integral quotients (even m).
        const hi: u64 = @intCast((@as(u128, x) * f.tail) >> 64);
        return x * f.reciprocal + hi + @as(u64, @intFromBool(x != 0));
    }
};

const Basis = struct {
    spec: Fold,
    field: Field,
    ordinary: Affine,
    geometric: Affine,
    mean: u32,
    inv_base: u32,
    unscale: u32,

    // Solve x[i+1] = a*x[i]+d[i] around one period. At a=1 the
    // zero-mean force leaves an arbitrary constant; choose mean(x)=0.
    fn cycle(self: *const Basis, a: u32, d: Series) !Series {
        const p = self.spec.period;
        const f = self.field;
        var x: u32 = 0;
        var sum: u32 = 0;
        var result: Series = @splat(0);
        for (d[0..p], 0..) |delta, i| {
            result[i] = x;
            sum = f.add(sum, x);
            x = f.add(f.mul(a, x), delta);
        }
        if (a == 1 and x != 0) return error.SingularCycle;
        var offset = if (a == 1) f.mul(f.sub(0, sum), try f.inverse(p)) else f.mul(x, try f.inverse(f.sub(1, f.pow(a, p))));
        for (result[0..p]) |*v| {
            v.* = f.add(v.*, offset);
            offset = f.mul(a, offset);
        }
        return result;
    }

    fn potential(self: *const Basis, a: u32, center: u32) !Affine {
        const f = self.field;
        const p = self.spec.period;
        var d: Series = @splat(0);
        for (d[0..p], 0..) |*v, i| v.* = f.mul(a, f.sub(@intCast(i), center));
        const u = try self.cycle(a, d);
        for (d[0..p], 0..) |*v, i| v.* = f.sub(0, f.mul(self.spec.slope, u[(i + 1) % p]));
        return .{ .u = u, .v = try self.cycle(a, d) };
    }

    fn init(s: Fold) !Basis {
        const f = Field.init(s.modulus);
        var b = Basis{ .spec = s, .field = f, .ordinary = undefined, .geometric = undefined, .mean = f.mul(s.period - 1, try f.inverse(2)), .inv_base = try f.inverse(s.base), .unscale = try f.inverse(s.base - 1) };
        b.ordinary = try b.potential(1, b.mean);
        b.geometric = try b.potential(s.base, 0);
        return b;
    }

    fn at(self: *const Basis, a: *const Affine, j: u32, phase: u32) u32 {
        const f = self.field;
        const s = self.spec;
        const weight = f.add(s.intercept, f.mul(j + 1, s.slope));
        return f.add(f.mul(weight, a.u[phase]), a.v[phase]);
    }

    fn row(self: *const Basis, t: u32, bucket_mul: u32) ![64]u64 {
        const s = self.spec;
        const f = self.field;
        const p = s.period;
        const d = t % p;
        const a = f.pow(s.base, t);
        const mean = f.mul(self.mean, f.add(f.mul(s.intercept, t), f.mul(s.slope, t * (t + 1) / 2)));
        const g = &self.geometric;
        const o = &self.ordinary;
        var force: Series = @splat(0);
        for (force[0..p], 0..) |*v, i| v.* = f.sub(g.u[((i + 1) * d) % p], g.u[i * d % p]);
        const h = try self.cycle(a, force);
        const next = (d + 1) % p;
        const initial = f.add(mean, f.sub(self.at(o, t, next), self.at(o, 0, 1)));
        const w = f.add(s.intercept, s.slope);
        const start = f.add(f.add(initial, w), f.mul(s.base - 1, s.initial));
        const transient = f.add(start, f.sub(self.at(g, 0, 1), self.at(g, 0, 0)));
        const corrected = f.sub(f.add(f.mul(a, transient), f.sub(self.at(g, t, d), self.at(g, t, next))), w);
        const span = f.mul(t, s.slope);
        const seed = f.sub(f.add(corrected, f.sub(self.at(g, 0, 0), self.at(g, 0, d))), f.mul(span, h[1]));
        var out: [64]u64 = @splat(0);
        for (0..p) |i| {
            const slot = (@as(u32, @intCast(i)) *% bucket_mul) >> 28;
            const prev = (i + p - d) % p;
            const du = f.sub(f.sub(g.u[i], g.u[prev]), f.sub(o.u[i], o.u[prev]));
            const dv = f.sub(f.sub(g.v[i], g.v[prev]), f.sub(o.v[i], o.v[prev]));
            out[slot] = f.fraction(f.mul(self.unscale, f.mul(span, h[i])));
            out[16 + slot] = f.fraction(f.mul(self.unscale, f.sub(0, f.add(mean, f.mul(span, o.u[i * d % p])))));
            out[32 + slot] = f.fraction(f.mul(self.unscale, f.mul(s.slope, du)));
            out[48 + slot] = f.fraction(f.mul(self.unscale, f.add(f.mul(w, du), dv)));
        }
        out[5] = f.fraction(f.mul(self.unscale, f.mul(seed, f.pow(self.inv_base, t))));
        out[15] = ((@as(u64, 1) << 32) + t - 1) / t;
        return out;
    }
};
fn validate(s: Fold) !u32 {
    if (s.period < 2 or s.period > 15 or s.modulus < 1 << 24 or s.modulus > 0x7fffffff or
        s.base < 2 or s.base >= s.modulus or s.initial >= s.modulus or s.slope >= s.modulus or s.intercept >= s.modulus) return error.UnsupportedFold;
    const limit: u128 = 4096;
    const total = (s.period - 1) * (limit * s.intercept + (limit * (limit + 1) / 2) * s.slope);
    if (total + @as(u128, s.base) * (s.modulus - 1) >= 1 << 53) return error.UnsafeIntermediate;
    // Ceil reciprocal gives a nonnegative phase error. Verify the two
    // endpoints of every residue class and protect the two spare slots.
    const scale: u32 = @intCast(((@as(u64, 1) << 32) + s.period - 1) / s.period);
    var seen: u16 = (1 << 5) | (1 << 15);
    for (0..s.period) |i| {
        const x: u32 = @intCast(i);
        const slot: u4 = @intCast((x *% scale) >> 28);
        const mask = @as(u16, 1) << slot;
        const last = x + (1_000_000 - x) / s.period * s.period;
        if (seen & mask != 0 or (last *% scale) >> 28 != slot) return error.PhaseCollision;
        seen |= mask;
    }
    return scale;
}

pub fn prepare(s: Fold) !Plan {
    const scale = try validate(s);
    const b = try Basis.init(s);
    var plan = Plan{ .fold = s, .bucket_mul = scale, .rows = undefined, .low = undefined, .high = undefined };
    var x: u32 = 1;
    for (&plan.low) |*v| {
        v.* = x;
        x = b.field.mul(x, s.base);
    }
    const stride = x;
    x = 1;
    for (&plan.high) |*v| {
        v.* = b.field.fraction(x);
        x = b.field.mul(x, stride);
    }
    for (&plan.rows, 1..) |*r, t| r.* = try b.row(@intCast(t), scale);
    return plan;
}

// Exact recovery for short prefixes and noninvertible uncached cycles.
// Updating after each checksum preserves the read-before-write dependency.
fn literal(s: Fold, n: u32, t: u32) u32 {
    var sum: u64 = 0;
    for (1..t + 1) |i| sum += (s.intercept + i * s.slope) * (i % s.period);
    var check: u64 = s.initial;
    for (1..n + 1) |i| {
        check = (s.base * check + sum) % s.modulus;
        const slot = i % t + 1;
        const old = if (i > t) (i - t) % s.period else slot % s.period;
        const w = s.intercept + slot * s.slope;
        sum = sum - w * old + w * (i % s.period);
    }
    return @intCast(check);
}

pub fn fallback(fold: *const Fold, n: u32, t: u32) callconv(.c) u32 {
    const s = fold.*;
    if (n < t) return literal(s, n, t);
    const b = Basis.init(s) catch return literal(s, n, t);
    const scale = validate(s) catch return literal(s, n, t);
    const row = b.row(t, scale) catch return literal(s, n, t);
    return evaluate(s, scale, &row, n, t);
}

fn evaluate(s: Fold, scale: u32, row: *const [64]u64, n: u32, t: u32) u32 {
    const f = Field.init(s.modulus);
    const j = n % t;
    const p = (n *% scale) >> 28;
    const q = ((n / t) *% scale) >> 28;
    const x = row[5] *% f.pow(s.base, n) +% row[q] *% f.pow(s.base, j) +% row[16 + q] +% row[32 + p] *% j +% row[48 + p];
    return @intCast((@as(u128, x) * s.modulus) >> 64);
}

const example = Fold{ .base = 31, .period = 13, .modulus = 1_000_000_007, .intercept = 1, .slope = 1, .initial = 0 };

test "private overwrite: coefficients preserve different reductions and wrap phases" {
    for ([_]Fold{ example, .{ .base = 17, .period = 7, .modulus = 998244353, .intercept = 3, .slope = 2, .initial = 91 }, .{ .base = 5, .period = 4, .modulus = 1_000_000_007, .intercept = 2, .slope = 0, .initial = 42 } }) |s| {
        const plan = try prepare(s);
        for (1..89) |i| {
            const t: u32 = @intCast(i);
            for ([_]u32{ t, t + 1, 2 * t, 13 * t + 3, 2001 }) |n| try std.testing.expectEqual(literal(s, n, t), evaluate(s, plan.bucket_mul, &plan.rows[i - 1], n, t));
        }
        for ([_]u32{ 89, 256, 4096 }) |t| {
            for ([_]u32{ 0, t - 1, t, t + 1, 19001, 1_000_000 }) |n| try std.testing.expectEqual(literal(s, n, t), fallback(&s, n, t));
        }
    }
}

test "private overwrite: fail closed on invalid phase, range and inverse" {
    var s = example;
    s.period = 15;
    try std.testing.expectError(error.PhaseCollision, prepare(s));
    s = example;
    s.base = s.modulus - 1;
    try std.testing.expectError(error.UnsafeIntermediate, prepare(s));
    s = example;
    s.modulus = 1 << 25;
    try std.testing.expectError(error.SingularCycle, prepare(s));
}
test "reciprocal products and upward fractions match full-width division" {
    for ([_]u32{ 1 << 24, (1 << 24) + 1, 998244353, 1_000_000_007, 0x7ffffffe, 0x7fffffff }) |m| {
        const f = Field.init(m);
        var state: u32 = 1;
        for (0..4096) |i| {
            state = state *% 1664525 +% 1013904223;
            const x: u32 = switch (i) {
                0 => 0,
                1 => 1,
                2 => m - 1,
                3 => m / 2,
                else => state % m,
            };
            const y = m - 1 - x;
            try std.testing.expectEqual((@as(u64, x) * y) % m, f.mul(x, y));
            try std.testing.expectEqual((@as(u64, x) * x) % m, f.mul(x, x));
            try std.testing.expectEqual(((@as(u128, x) << 64) + m - 1) / m, f.fraction(x));
        }
    }
}
test "invertible block recurrences over a composite modulus" {
    var s = example;
    s.modulus = 100160063;
    const plan = try prepare(s);
    for (1..89) |i| {
        const t: u32 = @intCast(i);
        try std.testing.expectEqual(literal(s, 1201, t), evaluate(s, plan.bucket_mul, &plan.rows[i - 1], 1201, t));
    }
}
