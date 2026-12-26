//! Lower a private cyclic overwrite feeding a modular affine carry. The
//! table domain and the arithmetic domain are independent of observed inputs.
const std = @import("std");

const layout = @import("ring_layout.zig");
pub const Fold = layout.Fold;
pub const Plan = layout.Plan;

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

    // For each displacement, split the row seed into an affine term
    // multiplied by base^t and an affine remainder. span = t*slope.
    const Phase = struct {
        force: Series,
        start: u32,
        slope: u32,
        rest: u32,
        delta: u32,
    };

    fn phaseTerms(self: *const Basis, plan: *const Plan, d: usize) Phase {
        const f = self.field;
        const p = self.spec.period;
        const g = &self.geometric;
        const o = &self.ordinary;
        const next: u32 = @intCast((d + 1) % p);
        const w = f.add(self.spec.intercept, self.spec.slope);
        var force: Series = @splat(0);
        for (force[0..p], 0..) |*v, i| v.* = f.sub(g.u[(i + 1) * d % p], g.u[i * d % p]);
        return .{
            .force = force,
            .start = f.add(plan.seed, f.sub(self.at(o, 0, next), self.at(o, 0, 1))),
            .slope = o.u[next],
            .rest = f.sub(f.sub(self.at(g, 0, 0), self.at(g, 0, next)), w),
            .delta = f.sub(g.u[d], g.u[next]),
        };
    }

    // Store a power, denominator and prefix product in the unfinished
    // output row. A product is a unit iff every factor is a unit, even
    // over a composite modulus. A=1 has a distinct mean-zero solution.
    fn rows(self: *const Basis, plan: *Plan) !void {
        const s = self.spec;
        const p = s.period;
        const f = self.field;
        var phases: [13]Phase = undefined;
        for (phases[0..p], 0..) |*v, d| v.* = self.phaseTerms(plan, d);
        const stride = f.pow(s.base, p);
        var a: u32 = 1;
        var ap: u32 = 1;
        var product: u32 = 1;
        for (&plan.rows) |*r| {
            a = f.mul(a, s.base);
            ap = f.mul(ap, stride);
            const den = if (a == 1) 1 else f.sub(1, ap);
            r.* = .{ .a = a, .anchors = .{ den, product } };
            product = f.mul(product, den);
        }
        var reciprocal = try f.inverse(product);
        var inv_a = f.pow(self.inv_base, plan.rows.len);
        var t: u32 = plan.rows.len;
        while (t > 0) : (t -= 1) {
            const r = plan.rows[t - 1];
            const inv_den = f.mul(reciprocal, r.anchors[1]);
            reciprocal = f.mul(reciprocal, r.anchors[0]);
            const terms = &phases[t % p];
            const force = &terms.force;
            const h = if (r.a == 1) try self.cycle(1, force.*) else self.solve(force, r.a, inv_den, t <= plan.tiny.len);
            self.row(plan, t, terms, inv_a, &h);
            inv_a = f.mul(inv_a, s.base);
        }
    }

    // Only direct rows need the entire cycle. The other rows consume
    // h[0], h[1] and h[floor(p/2)], so stop the replay at that anchor.
    fn solve(self: *const Basis, force: *const Series, a: u32, inv_den: u32, direct: bool) Series {
        const f = self.field;
        const p = self.spec.period;
        var x: u32 = 0;
        for (force[0..p]) |delta| x = f.add(f.mul(a, x), delta);
        var h: Series = undefined;
        h[0] = f.mul(x, inv_den);
        const end = if (direct) p else p / 2 + 1;
        for (1..end) |i| h[i] = f.add(f.mul(a, h[i - 1]), force[i - 1]);
        return h;
    }

    fn row(self: *const Basis, plan: *Plan, t: u32, terms: *const Phase, inv_a: u32, h: *const Series) void {
        const s = self.spec;
        const f = self.field;
        const p = s.period;
        const d = t % p;
        const mean = f.mul(self.mean, f.add(f.mul(s.intercept, t), f.mul(s.slope, t * (t + 1) / 2)));
        const g = &self.geometric;
        const o = &self.ordinary;
        const span = f.mul(t, s.slope);
        // inv_a cancels the leading power exactly (base is a proved unit).
        const start = f.add(mean, f.add(terms.start, f.mul(span, terms.slope)));
        const rest = f.add(terms.rest, f.mul(span, f.sub(terms.delta, h[1])));
        const homogeneous = f.mul(self.unscale, f.add(start, f.mul(rest, inv_a)));
        const scale = f.mul(self.unscale, s.slope);
        plan.rows[t - 1] = .{ .a = homogeneous, .anchors = .{ f.mul(scale, h[0]), f.mul(scale, h[p / 2]) } };
        if (t > plan.tiny.len) return;
        const w = f.add(s.intercept, s.slope);
        const out = &plan.tiny[t - 1];
        for (0..p) |i| {
            const slot = (@as(u32, @intCast(i)) *% plan.bucket_mul) >> 28;
            const prev = (i + p - d) % p;
            const du = f.sub(f.sub(g.u[i], g.u[prev]), f.sub(o.u[i], o.u[prev]));
            const dv = f.sub(f.sub(g.v[i], g.v[prev]), f.sub(o.v[i], o.v[prev]));
            out[slot] = f.fraction(f.mul(self.unscale, f.mul(span, h[i])));
            out[16 + slot] = f.fraction(f.mul(self.unscale, f.sub(0, f.add(mean, f.mul(span, o.u[i * d % p])))));
            out[32 + slot] = f.fraction(f.mul(self.unscale, f.mul(s.slope, du)));
            out[48 + slot] = f.fraction(f.mul(self.unscale, f.add(f.mul(w, du), dv)));
        }
        out[5] = f.fraction(homogeneous);
        out[15] = ((@as(u64, 1) << 32) + t - 1) / t;
    }

    fn shared(self: *const Basis, plan: *Plan) void {
        const s = self.spec;
        const f = self.field;
        const p = s.period;
        const g = &self.geometric;
        const o = &self.ordinary;
        const w = f.add(s.intercept, s.slope);
        const scale = f.mul(self.unscale, s.slope);
        const half = f.mul(self.mean, (s.modulus + 1) / 2);
        plan.quadratic = f.sub(0, f.mul(scale, half));
        const linear = f.add(f.mul(self.mean, s.intercept), f.mul(half, s.slope));
        plan.seed = f.add(f.add(w, f.mul(s.base - 1, s.initial)), f.sub(self.at(g, 0, 1), self.at(g, 0, 0)));
        plan.offset = f.mul(self.unscale, f.sub(f.sub(self.at(o, 0, 0), self.at(o, 0, 1)), w));
        plan.negative_scale = s.modulus - self.unscale;
        // Whole periods contribute an arithmetic progression. A partial
        // period adds its own total and one weight shift for each full one.
        const shift = s.slope * p;
        var sum: u32 = 0;
        var residues: u32 = 0;
        for (0..p) |i| {
            const r: u32 = @intCast(i);
            sum += (s.intercept + r * s.slope) * r;
            residues += r;
            plan.initial_sum[i] = .{ .slope = shift * residues, .constant = sum };
        }
        plan.prefix_quadratic = shift * residues;
        for (plan.initial_sum[0..p]) |*term| term.slope += sum;
        for (plan.walks[0..p], 0..) |*walk, i| walk.* = route(p, @intCast(i));
        for (0..p) |d| {
            for (0..p) |i| {
                const prev = (i + p - d) % p;
                const du = f.sub(f.sub(g.u[i], g.u[prev]), f.sub(o.u[i], o.u[prev]));
                const dv = f.sub(f.sub(g.v[i], g.v[prev]), f.sub(o.v[i], o.v[prev]));
                plan.lines[d][i] = .{ .slope = f.mul(scale, du), .constant = f.mul(self.unscale, f.add(f.mul(w, du), dv)) };
                const block = &plan.blocks[d][i];
                block.linear = f.sub(0, f.add(f.mul(self.unscale, linear), f.mul(scale, o.u[i * d % p])));
                const walk = plan.walks[i];
                const anchor = walk.index * (p / 2);
                for (&block.force, 0..) |*v, k| {
                    const forward = walk.start >= 0;
                    if (if (forward) k == 0 or k > walk.start else k >= -walk.start) continue;
                    const at_phase = if (forward) anchor + k else anchor + p - k;
                    const delta = f.sub(g.u[at_phase * d % p], g.u[(at_phase + p - 1) * d % p]);
                    v.* = f.mul(scale, if (forward) delta else f.sub(0, delta));
                }
            }
        }
    }
};

fn route(p: u32, b: u32) layout.Walk {
    var best: u32 = 17;
    var answer: layout.Walk = undefined;
    for ([_]u32{ 0, 1 }) |index| {
        const distance = (b + p - index * (p / 2)) % p;
        if (distance + 1 < best) {
            best = distance + 1;
            answer = .{ .index = index, .start = @intCast(distance), .step = -1 };
        }
        if (p - distance < best) {
            best = p - distance;
            answer = .{ .index = index, .start = -@as(i32, @intCast(best)), .step = 1 };
        }
    }
    return answer;
}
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
    // Four terms per block, one can include both the anchor and force.
    // The prefix's ordinary sum is formed in integers, before reduction.
    if (s.period > 13 or 5 * @as(u128, s.modulus) * s.modulus >= 1 << 64 or total > 0xffffffff or
        (2 * total + s.modulus + 4098) * s.modulus >= 1 << 64) return error.UnsupportedFold;
    return scale;
}

pub fn prepare(s: Fold) !Plan {
    const scale = try validate(s);
    const b = try Basis.init(s);
    var plan = std.mem.zeroes(Plan);
    plan.fold = s;
    plan.bucket_mul = scale;
    plan.reciprocal = b.field.reciprocal;
    b.shared(&plan);
    var x: u32 = 1;
    for (&plan.low) |*v| {
        v.* = x;
        x = b.field.mul(x, s.base);
    }
    const stride = x;
    x = b.field.pow(b.inv_base, 16384);
    for (&plan.middle) |*v| {
        v.* = b.field.fraction(x);
        x = b.field.mul(x, stride);
    }
    const wide = x;
    x = 1;
    for (&plan.high) |*v| {
        v.* = b.field.fraction(x);
        x = b.field.mul(x, wide);
    }
    x = b.unscale;
    for (&plan.prefix) |*v| {
        v.* = b.field.fraction(x);
        x = b.field.mul(x, stride);
    }
    try b.rows(&plan);
    return plan;
}

// Independent incremental oracle for tests.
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
        for (1..9) |i| {
            const t: u32 = @intCast(i);
            for ([_]u32{ t, t + 1, 2 * t, 13 * t + 3, 2001 }) |n| try std.testing.expectEqual(literal(s, n, t), evaluate(s, plan.bucket_mul, &plan.tiny[i - 1], n, t));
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
    for (1..9) |i| {
        const t: u32 = @intCast(i);
        try std.testing.expectEqual(literal(s, 1201, t), evaluate(s, plan.bucket_mul, &plan.tiny[i - 1], 1201, t));
    }
}
test "four-term walks never exceed the biased exponent domain" {
    for (2..14) |period| {
        const p: u32 = @intCast(period);
        for (0..period) |i| {
            const w = route(p, @intCast(i));
            try std.testing.expect(w.index <= 1);
            try std.testing.expect(w.start >= -4 and w.start <= 3);
            try std.testing.expect(w.start + 3 * w.step >= -4 and w.start + 3 * w.step <= 3);
            try std.testing.expectEqual(@as(i32, @intCast(i)), @mod(@as(i32, @intCast(w.index * (p / 2))) + w.start, @as(i32, @intCast(p))));
        }
    }
}

test "full hybrid rejects unproved sums and five-product overflow" {
    var s = example;
    s.slope = 100;
    try std.testing.expectError(error.UnsupportedFold, prepare(s));
    s = example;
    s.modulus = 0x7fffffff;
    try std.testing.expectError(error.UnsupportedFold, prepare(s));
}
test "batch inversion preserves mean-zero cycles and rejects nonunits" {
    var s = example;
    // -1 has order two. For odd period the geometric cycle is a unit,
    // and even lengths require the separate mean-zero solve.
    s.modulus = 16777259;
    s.base = s.modulus - 1;
    const plan = try prepare(s);
    for (1..9) |i| {
        const t: u32 = @intCast(i);
        try std.testing.expectEqual(literal(s, 123, t), evaluate(s, plan.bucket_mul, &plan.tiny[i - 1], 123, t));
    }
    s = example;
    // 2 has order two modulo 3: 1-2^13 is a unit, 1-2^26 is not.
    s.base = 2;
    s.modulus = 3 * 10000019;
    _ = try Basis.init(s);
    try std.testing.expectError(error.SingularCycle, prepare(s));
}
test "phase terms preserve the unscaled row seed across all displacement classes" {
    var spec = example;
    spec.intercept = 7;
    spec.slope = 3;
    spec.initial = 91;
    const plan = try prepare(spec);
    const b = try Basis.init(spec);
    const f = b.field;
    const p = spec.period;
    const g = &b.geometric;
    const o = &b.ordinary;
    for (0..p) |i| {
        const d: u32 = @intCast(i);
        const next = (d + 1) % p;
        const terms = b.phaseTerms(&plan, d);
        for ([_]u32{ p + d, 314 * p + d }) |t| {
            const span = f.mul(t, spec.slope);
            const w = f.add(spec.intercept, spec.slope);
            const original = f.add(f.sub(b.at(o, t, next), b.at(o, 0, 1)), plan.seed);
            try std.testing.expectEqual(original, f.add(terms.start, f.mul(span, terms.slope)));
            const delta = f.sub(b.at(g, t, d), b.at(g, t, next));
            const correction = f.sub(f.add(delta, f.sub(b.at(g, 0, 0), b.at(g, 0, d))), w);
            try std.testing.expectEqual(correction, f.add(terms.rest, f.mul(span, terms.delta)));
        }
    }
}
