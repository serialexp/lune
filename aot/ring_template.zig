//! Two-input, self-contained SysV stencil. All parameters are proved and
//! materialized by ring.prepare; no addresses or callbacks in the data.
const Plan = @import("ring_layout.zig").Plan;

const shape = @import("shape").mask;
inline fn modulus(p: *const Plan) u32 {
    return if (shape & 2 != 0) 1_000_000_007 else p.fold.modulus;
}
inline fn period(p: *const Plan) u32 {
    return if (shape & 4 != 0) 13 else p.fold.period;
}
inline fn multiplier(p: *const Plan) u32 {
    return if (shape & 4 != 0) 330382100 else p.bucket_mul;
}
inline fn upper(x: u64, y: u64) u64 {
    return @intCast((@as(u128, x) * y) >> 64);
}
inline fn reduce(p: *const Plan, x: u64) u32 {
    if (shape & 2 != 0) return @intCast(x % modulus(p));
    const r = x - upper(x, p.reciprocal) * modulus(p);
    return @intCast(if (r >= modulus(p)) r - modulus(p) else r);
}
inline fn phase(p: *const Plan, x: u32) u32 {
    return @intCast((@as(u64, x *% multiplier(p)) * period(p)) >> 32);
}
inline fn power(p: *const Plan, e: u32) u64 {
    return upper(p.middle[e >> 10] *% p.low[e & 1023], modulus(p));
}
inline fn longPower(p: *const Plan, n: u32) u64 {
    return upper(p.high[n >> 15] *% power(p, 16384 + (n & 32767)), modulus(p));
}
inline fn tiny(p: *const Plan, n: u32, t: u32) u32 {
    const r = &p.tiny[t - 1];
    const q: u32 = @intCast((n * r[15]) >> 32);
    const j = n - q * t;
    const b = (q *% multiplier(p)) >> 28;
    const z = (n *% multiplier(p)) >> 28;
    const x = r[5] *% longPower(p, n) +% r[b] *% p.low[j] +% r[16 + b] +% r[32 + z] *% j +% r[48 + z];
    return @intCast(upper(x, modulus(p)));
}
inline fn prefix(p: *const Plan, n: u32, t: u32, z: u32) u32 {
    const f = (@as(u64, t) * multiplier(p)) >> 32;
    const term = p.initial_sum[t - f * period(p)];
    const s = ((f * f - f) / 2) * p.prefix_quadratic + f * term.slope + term.constant;
    const line = p.lines[period(p) - 1][z];
    const a = upper(p.prefix[n >> 10] *% p.low[n & 1023], modulus(p));
    return reduce(p, a * (s + p.seed) + s * p.negative_scale + p.offset + @as(u64, n) * line.slope + line.constant);
}
export fn cyclic(n: u32, t: u32) u32 {
    const p = if (shape & 8 != 0) blk: {
        const middle = asm ("leaq cyclic_data+128(%%rip), %[out]"
            : [out] "=r" (-> usize),
        );
        break :blk @as(*const Plan, @ptrFromInt(middle - 128));
    } else asm ("leaq cyclic_data(%%rip), %[out]"
        : [out] "=r" (-> *const Plan),
    );
    if (n == 0) return p.fold.initial;
    if (n <= t) return prefix(p, n, t, phase(p, n));
    if (t <= 8) return tiny(p, n, t);
    return @call(if (shape & 1 != 0) .never_inline else .always_inline, steady, .{ p, n, t });
}
fn steady(p: *const Plan, n: u32, t: u32) u32 {
    const q = n / t;
    const j = n % t;
    const b = phase(p, q);
    const d = phase(p, t);
    const line = p.lines[d][phase(p, n)];
    const block = &p.blocks[d][b];
    const row = &p.rows[t - 1];
    const w = p.walks[b];
    const e = 16384 + j +% (@as(u32, @bitCast(w.start)) *% t);
    const step = @as(u32, @bitCast(w.step)) *% t;
    var sum: u64 = 0;
    inline for (0..4) |i| {
        const weight = @as(u64, block.force[i]) + (if (i == 0) row.anchors[w.index] else 0);
        sum += power(p, e +% step *% @as(u32, i)) * weight;
    }
    const rest = @as(u64, t) * (@as(u64, t) * p.quadratic + block.linear + reduce(p, sum));
    return reduce(p, longPower(p, n) * row.a + rest + @as(u64, j) * line.slope + line.constant);
}
