// Concatenated with coeff.zig. No submission code or precomputed answers.
const C = RingCoeff;
const power_bias = 4 * 4096;
const small_limit = 8;
const m = modulus;

fn frac(x: u64) u64 {
    return @intCast(((@as(u128, x) << 64) + m - 1) / m);
}
fn unfrac(x: u64) u64 {
    return @intCast((@as(u128, x) * m) >> 64);
}
fn phase(x: u32) u32 {
    return @intCast((@as(u64, x *% 330382100) * 13) >> 32);
}
fn bucket(x: u32) u32 {
    return (x *% 330382100) >> 28;
}
const lo = blk: {
    @setEvalBranchQuota(5000);
    var a: [1024]u32 = undefined;
    var x: u64 = 1;
    for (&a) |*v| {
        v.* = @intCast(x);
        x = x * 31 % m;
    }
    break :blk a;
};
// The shifted local exponent is in [0,32767]. Reuse the middle
// digit for n by indexing from power_bias / 1024, then add the high digit.
const mid = blk: {
    @setEvalBranchQuota(10000);
    var a: [48]u64 = undefined;
    for (&a, 0..) |*v, i| v.* = frac(@intCast(C.power(31, m - 1 + i * 1024 - power_bias)));
    break :blk a;
};
const hi = blk: {
    @setEvalBranchQuota(10000);
    var a: [31]u64 = undefined;
    for (&a, 0..) |*v, i| v.* = frac(@intCast(C.power(31, i * 32768)));
    break :blk a;
};
fn localPower(x: u32) u64 {
    return unfrac(mid[x >> 10] *% lo[x & 1023]);
}
fn longPower(n: u32) u64 {
    return unfrac(hi[n >> 15] *% localPower(power_bias + (n & 32767)));
}

// H[b+1] = 31^t H[b] + F[b+1], where H = h/30 in coeff.zig.
// Forward k steps use k+1 powers; backward k steps use k, since
// the first subtraction shares the anchor's exponent.
const Walk = struct { index: u32, start: i32, stride: i32 };
fn walk(b: usize, second: usize) Walk {
    var best: usize = 14;
    var result: Walk = undefined;
    for ([_]usize{ 0, second }, 0..) |a, i| {
        const f = (13 + b - a) % 13;
        const r = 13 - f;
        if (f + 1 < best) {
            best = f + 1;
            result = .{ .index = @intCast(i), .start = @intCast(f), .stride = -1 };
        }
        if (r < best) {
            best = r;
            result = .{ .index = @intCast(i), .start = -@as(i32, @intCast(r)), .stride = 1 };
        }
    }
    return result;
}
const walks = blk: {
    var a: [13]Walk = undefined;
    for (&a, 0..) |*w, i| w.* = walk(i, 6);
    break :blk a;
};
const Block = struct { force: [4]u32, linear: u32 };
const blocks = blk: {
    @setEvalBranchQuota(50000);
    var a: [13][13]Block = undefined;
    for (&a, 0..) |*row, d| {
        for (row, walks, 0..) |*block, w, b| {
            const anchor = w.index * 6;
            block.linear = @intCast(C.unscale(-9 - C.ordinary.slope[b * d % 13]));
            for (&block.force, 0..) |*v, i| {
                const forward = w.stride < 0;
                const k = if (forward) anchor + i else anchor + 13 - i;
                const delta = C.geometric.slope[k * d % 13] - C.geometric.slope[(k + 12) * d % 13];
                const active = if (forward) i > 0 and i <= w.start else i < -w.start;
                v.* = if (!active) 0 else @intCast(C.unscale(if (forward) delta else -delta));
            }
        }
    }
    break :blk a;
};
const Line = struct { slope: u32, intercept: u32 };
const lines = blk: {
    @setEvalBranchQuota(100000);
    var a: [13][13]Line = undefined;
    for (&a, 0..) |*row, d| {
        const c = raw(@intCast(d + 13));
        for (row, 0..) |*v, p| v.* = .{ .slope = @intCast(c.slope[p]), .intercept = @intCast(c.constant[p]) };
    }
    break :blk a;
};
// Split t into complete periods and a tail. A period contributes
// sum i(i+1)=728 plus 13*78 per preceding period.
const Initial = struct { linear: u32, constant: u32 };
const prefix_terms = blk: {
    var a: [13]Initial = undefined;
    for (&a, 0..) |*v, d| {
        v.* = .{ .linear = @intCast(221 + 13 * d * (d + 1) / 2), .constant = @intCast(d * (d + 1) * (d + 2) / 3) };
    }
    break :blk a;
};
const prefix_digit = blk: {
    var a: [5]u64 = undefined;
    for (&a, 0..) |*v, i| v.* = frac(C.unscale(C.power(31, i * 1024)));
    break :blk a;
};
fn prefix(n: u32, t: u32, p: u32) u32 {
    const f = t / 13;
    const v = prefix_terms[t - 13 * f];
    const s: u64 = f * (507 * f + v.linear) + v.constant;
    const g = C.geometric;
    const o = C.ordinary;
    const seed: u64 = @intCast(C.residue(2 - C.at(g, 0, 0) + C.at(g, 0, 1)));
    const offset = C.unscale(-2 + C.at(o, 0, 0) - C.at(o, 0, 1));
    const line = lines[12][p]; // d=12: previous phase p+1
    const scaled = unfrac(prefix_digit[n >> 10] *% lo[n & 1023]);
    return @intCast((scaled * (s + seed) + s * (m - @as(u64, C.inv30)) + offset + @as(u64, n) * line.slope + line.intercept) % m);
}
const Tiny = [64]u64;
const tiny = blk: {
    @setEvalBranchQuota(100000);
    var a: [small_limit]Tiny = undefined;
    for (&a, 1..) |*row, t| {
        const c = raw(@intCast(t));
        row.* = @splat(0);
        for (0..13) |i| {
            const j = bucket(@intCast(i));
            row[j] = frac(c.u[i]);
            row[16 + j] = frac(c.k[i]);
            row[32 + j] = frac(c.slope[i]);
            row[48 + j] = frac(c.constant[i]);
        }
        row[5] = frac(c.a);
        row[15] = ((@as(u64, 1) << 32) + t - 1) / t;
    }
    break :blk a;
};
fn short(n: u32, t: u32) u32 {
    const row = &tiny[t - 1];
    const q: u32 = @intCast((n * row[15]) >> 32);
    const j = n - q * t;
    const b = bucket(q);
    const p = bucket(n);
    return @intCast(unfrac(row[5] *% longPower(n) +% row[b] *% lo[j] +% row[16 + b] +% row[32 + p] *% j +% row[48 + p]));
}
const Row = struct { a: u32, anchors: [2]u32 };
fn evaluate(comptime use_tiny: bool, comptime inclusive: bool, n: u32, t: u32) u32 {
    if (n == 0) return 0;
    if (if (inclusive) n <= t else n < t) return prefix(n, t, phase(n));
    if (use_tiny and t <= small_limit) return short(n, t);
    const d = phase(t);
    const p = phase(n);
    const q = n / t;
    const j = n - q * t;
    const b = phase(q);
    const w = walks[b];
    const block = &blocks[d][b];
    const row = &rows[t - 1];
    const line = lines[d][p];
    const step = @as(u32, @bitCast(w.stride)) *% t;
    const e = power_bias + j +% (@as(u32, @bitCast(w.start)) *% t);
    var sum: u64 = 0;
    inline for (0..4) |i| {
        const weight = @as(u64, block.force[i]) + (if (i == 0) row.anchors[w.index] else 0);
        sum += localPower(e +% step *% @as(u32, i)) * weight;
    }
    const rest = @as(u64, t) * (t * @as(u64, C.unscale(-3)) + block.linear + sum % m);
    return @intCast((longPower(n) * row.a + rest + @as(u64, j) * line.slope + line.intercept) % m);
}
