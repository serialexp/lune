//! Adapted from the audited shortest-v1 synthesis e46229ce6dd9. See numbers.md.
const V16 = @Vector(16, u8);

const MIN_P10 = -293;
const MAX_P10 = 324;
const POW_COUNT = MAX_P10 - MIN_P10 + 1;

// g(e) = ceil(10^e * 2^(127 - floor(log2(10^e)))), stored as {hi, lo}.
const pow_table: [POW_COUNT][2]u64 = blk: {
    @setEvalBranchQuota(100000);
    var t: [POW_COUNT][2]u64 = undefined;
    var p: comptime_int = 1;
    var m: i32 = 0;
    while (m <= MAX_P10) : (m += 1) {
        const fl: i32 = (m * 1741647) >> 19;
        if (fl <= 127) {
            const sh: comptime_int = 127 - fl;
            const g: u128 = p << sh;
            t[m - MIN_P10] = .{ @truncate(g >> 64), @truncate(g) };
        } else {
            const sh: comptime_int = fl - 127;
            const g: u128 = (p + (1 << sh) - 1) >> sh;
            t[m - MIN_P10] = .{ @truncate(g >> 64), @truncate(g) };
        }
        if (m > 0 and m <= -MIN_P10) {
            const nfl: i32 = (-m * 1741647) >> 19;
            const sh: comptime_int = 127 - nfl;
            const g: u128 = ((1 << sh) + p - 1) / p;
            t[-m - MIN_P10] = .{ @truncate(g >> 64), @truncate(g) };
        }
        p = p * 10;
    }
    break :blk t;
};

// Per exponent field: floor(2^(q+117) * 10^(-k-1)), so that
// (c << 11) * G / 2^128 is the scaled value divided by ten.
const bin_table: [2047][2]u64 align(64) = blk: {
    @setEvalBranchQuota(200000);
    var t: [2047][2]u64 = undefined;
    var i: i32 = 0;
    while (i < 2047) : (i += 1) {
        const q: i32 = (if (i == 0) 1 else i) - 1075;
        const k: i32 = (q * 1262611) >> 22;
        const m: i32 = -k - 1;
        const fl: i32 = (m * 1741647) >> 19;
        const sh: u7 = @intCast(10 - q - fl); // 11..14
        const e = pow_table[@as(usize, @intCast(m - MIN_P10))];
        const g: u128 = ((@as(u128, e[0]) << 64) | e[1]) >> sh;
        t[@as(usize, @intCast(i))] = .{ @truncate(g >> 64), @truncate(g) };
    }
    break :blk t;
};

// Exponent suffix text in the low bytes, its length in the top byte.
const exp_table: [633]u64 = blk: {
    @setEvalBranchQuota(100000);
    var t: [633]u64 = undefined;
    var i: usize = 0;
    while (i < 633) : (i += 1) {
        const neg = i < 324;
        const a: u64 = if (neg) 324 - i else i - 324;
        var w: u64 = 'e';
        w |= @as(u64, if (neg) '-' else '+') << 8;
        var len: u64 = 0;
        if (a >= 100) {
            w |= ('0' + a / 100) << 16;
            w |= ('0' + a / 10 % 10) << 24;
            w |= ('0' + a % 10) << 32;
            len = 5;
        } else if (a >= 10) {
            w |= ('0' + a / 10) << 16;
            w |= ('0' + a % 10) << 24;
            len = 4;
        } else {
            w |= ('0' + a) << 16;
            len = 3;
        }
        t[i] = w | (len << 56);
    }
    break :blk t;
};

const small_pow: [18]u64 = blk: {
    var t: [18]u64 = undefined;
    var p: u64 = 1;
    var i: usize = 0;
    while (i < 18) : (i += 1) {
        t[i] = p;
        p *= 10;
    }
    break :blk t;
};

// Text in the low 32 bits, length in the high 32 bits: "0", "inf", "nan".
const special_table: [3]u64 = .{
    0x0000000100000030,
    0x0000000300666e69,
    0x00000003006e616e,
};

const Dec = struct { s: u64, k: i32 };

inline fn storeV(p: [*]u8, v: V16) void {
    const d: *align(1) V16 = @ptrCast(p);
    d.* = v;
}
inline fn store64(p: [*]u8, v: u64) void {
    const d: *align(1) u64 = @ptrCast(p);
    d.* = v;
}
inline fn store32(p: [*]u8, v: u32) void {
    const d: *align(1) u32 = @ptrCast(p);
    d.* = v;
}

inline fn roundToOdd(hi: u64, lo: u64, cp: u64) u64 {
    const y: u128 = @as(u128, hi) * cp + ((@as(u128, lo) * cp) >> 64);
    const y1: u64 = @truncate(y >> 64);
    const y0: u64 = @truncate(y);
    return y1 | @intFromBool(y0 > 1);
}

// Exact Schubfach: power-of-two spacing and near-equal comparisons.
inline fn exact(c: u64, q: i32, closer: bool) Dec {
    const odd: u64 = c & 1;
    const k: i32 = (q * 1262611 - @as(i32, if (closer) 524031 else 0)) >> 22;
    const h: i32 = q + ((-k * 1741647) >> 19) + 1;
    const sh: u6 = @intCast(h);
    const g = &pow_table[@as(usize, @intCast(-k - MIN_P10))];
    const cb = 4 * c;
    const cbl = cb - 2 + @intFromBool(closer);
    const lower = roundToOdd(g[0], g[1], cbl << sh) + odd;
    const vb = roundToOdd(g[0], g[1], cb << sh);
    const upper = roundToOdd(g[0], g[1], (cb + 2) << sh) - odd;
    const s = vb / 4;
    if (s >= 10) {
        const sp = s / 10;
        const up_in = lower <= 40 * sp;
        const wp_in = 40 * sp + 40 <= upper;
        if (up_in != wp_in)
            return .{ .s = 10 * (sp + @intFromBool(wp_in)), .k = k };
    }
    const u_in = lower <= 4 * s;
    const w_in = 4 * s + 4 <= upper;
    if (u_in != w_in) return .{ .s = s + @intFromBool(w_in), .k = k };
    const mid = 4 * s + 2;
    const up = vb > mid or (vb == mid and (s & 1) != 0);
    return .{ .s = s + @intFromBool(up), .k = k };
}

// Value is (10 * tn_in + d_in) * 10^k_in; long means d_in != 0.
inline fn finish(
    comptime normalize: bool,
    tn_in: u64,
    d_in: u64,
    long_in: bool,
    k_in: i32,
    sign: usize,
    p: [*]u8,
) u32 {
    var tn = tn_in;
    var d = d_in;
    var long = long_in;
    var k = k_in;
    if (normalize) {
        if (tn < 100000000000000) {
            @branchHint(.unlikely);
            const s = tn * 10 + d;
            const nb: u32 = 64 - @as(u32, @clz(s));
            const t: u32 = (nb * 1233) >> 12;
            const nd: u32 = t + @intFromBool(s >= small_pow[t]);
            const add: u32 = 17 - nd; // at least 2
            tn = s * small_pow[add - 1];
            d = 0;
            long = false;
            k -= @as(i32, @intCast(add));
        }
    }

    // tn has 15 or 16 digits; lz skips the leading zero of the block.
    // The borrow form keeps one materialized 0/1 value.
    const lz: usize = @intCast((tn -% 1000000000000000) >> 63);
    const block = p + (lz ^ 1);
    const last: usize = lz ^ 17;
    const e10: i32 = k + 16 - @as(i32, @intCast(lz));

    const hi8: u32 = @truncate(tn / 100000000);
    const lo8: u32 = @as(u32, @truncate(tn)) -% hi8 *% 100000000;

    const V2 = @Vector(2, u64);
    const V4 = @Vector(4, u32);
    const V8 = @Vector(8, u16);
    const W8 = @Vector(8, u32);
    const x: V2 = .{ @as(u64, lo8), @as(u64, hi8) };
    const q1 = (x *% @as(V2, @splat(109951163))) >> @as(@Vector(2, u6), @splat(40));
    const y4: V4 = @bitCast(x +% q1 *% @as(V2, @splat(4294957296)));
    const q2 = (y4 *% @as(V4, @splat(5243))) >> @as(@Vector(4, u5), @splat(19));
    const z8: V8 = @bitCast(y4 +% q2 *% @as(V4, @splat(65436)));
    const wide: W8 = z8;
    const q3: V8 = @truncate((wide *% @as(W8, @splat(6554))) >> @as(@Vector(8, u5), @splat(16)));
    const rev: V16 = @bitCast(z8 +% q3 *% @as(V8, @splat(246)));

    const srev: @Vector(16, i8) = @bitCast(rev);
    const nz: u16 = @bitCast(srev > @as(@Vector(16, i8), @splat(0)));
    const marks: u32 = (@as(u32, nz) << 1) | @intFromBool(long);
    const ndig: usize = last -% @as(usize, @ctz(marks));

    const fwd: V16 = @shuffle(u8, rev, undefined, @Vector(16, i32){
        15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0,
    });
    const r: V16 = fwd | @as(V16, @splat('0'));
    const dch: u8 = @truncate(d + '0');

    if (@as(u32, @bitCast(e10 + 7)) >= 28) {
        const low: u64 = @as(V2, @bitCast(r))[0];
        storeV(block, r);
        p[last] = dch;
        p[0] = @truncate(low >> @as(u6, @intCast(8 * lz)));
        p[1] = '.';
        const len = ndig + @intFromBool(ndig > 1);
        const w = exp_table[@as(usize, @intCast(e10 + 324))];
        store64(p + len, w);
        return @intCast((sign + @as(usize, @intCast(w >> 56))) + len);
    }

    if (e10 == 0) {
        const low: u64 = @as(V2, @bitCast(r))[0];
        storeV(block, r);
        p[last] = dch;
        p[0] = @truncate(low >> @as(u6, @intCast(8 * lz)));
        p[1] = '.';
        return @intCast(sign + ndig + @intFromBool(ndig > 1));
    }

    if (e10 < 0) {
        store64(p, 0x3030303030302e30); // "0.000000"
        const off: usize = @intCast(1 - e10);
        const b = p + (off - lz);
        storeV(b, r);
        b[16] = dch;
        p[1] = '.'; // the block's leading zero may have covered it
        return @intCast(sign + off + ndig);
    }

    // 1 <= e <= 20
    const e: usize = @intCast(e10);
    const r1: V16 = @shuffle(u8, r, undefined, @Vector(16, i32){
        1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 15,
    });
    const lm: V16 = @splat(@as(u8, @truncate(0 -% lz)));
    const head: V16 = (r1 & lm) | (r & ~lm);
    const shifted: V16 = @shuffle(u8, head, undefined, @Vector(16, i32){
        0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14,
    });
    const iota: @Vector(16, i8) = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const lim: @Vector(16, i8) = @splat(@as(i8, @intCast(e)));
    const joined: V16 = @select(u8, iota <= lim, head, shifted);
    storeV(block, r);
    p[last] = dch;
    storeV(p, joined);
    if (e + lz >= 16) {
        store64(p + (16 - lz), 0x3030303030303000 | @as(u64, dch));
        return @intCast(sign + e + 1);
    }
    p[e + 1] = '.';
    return @intCast(sign + (if (ndig > e + 1) ndig + 1 else e + 1));
}

noinline fn slow(bits: u64, out: [*]u8) callconv(.c) u32 {
    const sign: usize = @intCast(bits >> 63);
    const ef: u32 = @intCast((bits >> 52) & 0x7ff);
    const frac: u64 = bits & ((1 << 52) - 1);
    const c: u64 = if (ef == 0) frac else frac | (1 << 52);
    const q: i32 = if (ef == 0) -1074 else @as(i32, @intCast(ef)) - 1075;
    const r = exact(c, q, frac == 0 and ef > 1);
    const tn = r.s / 10;
    const d = r.s - tn * 10;
    return finish(true, tn, d, d != 0, r.k, sign, out + sign);
}

inline fn convert(comptime sub: bool, bits: u64, ef: u32, out: [*]u8) u32 {
    const mid: u64 = 1 << 63;
    const sign: usize = @intCast(bits >> 63);
    const cp: u64 = if (sub) bits << 11 else (bits << 11) | mid;
    const q: i32 = if (sub) -1074 else @as(i32, @intCast(ef)) - 1075;
    const k: i32 = (q * 1262611) >> 22;

    const g = &bin_table[@as(usize, ef)];
    const ghi = g[0];
    const y: u128 = @as(u128, ghi) * cp + ((@as(u128, g[1]) * cp) >> 64);
    const t0: u64 = @truncate(y >> 64);
    const f: u64 = @truncate(y);

    // Half the rounding interval, in the same units as f (error < 1024).
    // It is below 2^63, so folding f to its distance from the nearest
    // integer (within one unit) merges the lower and upper tests.
    const half = ghi << 10;
    const neg: u64 = f >> 63;
    const dist = f ^ (0 -% neg);

    const prod: u128 = @as(u128, f) * 10;
    const dg: u64 = @truncate(prod >> 64);
    const rest: u64 = @truncate(prod);

    // Products are exact for multipliers 10^0..10^24; ties are safe there.
    const inexact = @as(u32, @bitCast(k + 25)) >= 25;
    const near = @intFromBool(dist -% half +% 2048 <= 4096) |
        (@intFromBool(rest -% mid +% 32 <= 64) & @intFromBool(inexact)) |
        @intFromBool(cp == mid);
    if (near != 0) {
        @branchHint(.unlikely);
        return slow(bits, out);
    }

    const short = dist < half;
    const tn = t0 + (neg & @as(u64, @intFromBool(short)));
    const rounded = dg + @intFromBool(rest > mid - (dg & 1));
    const d: u64 = if (short) 0 else rounded;
    return finish(sub, tn, d, !short, k, sign, out + sign);
}

noinline fn subnormal(bits: u64, out: [*]u8) callconv(.c) u32 {
    return convert(true, bits, 0, out);
}

noinline fn normal(bits: u64, out: [*]u8, ef: u32) callconv(.c) u32 {
    return convert(false, bits, ef, out);
}

export fn shortest(bits: u64, out: [*]u8) linksection(".entry") callconv(.c) u32 {
    const ef: u32 = @intCast((bits >> 52) & 0x7ff);
    out[0] = '-';
    if (ef -% 1 < 2046) {
        @branchHint(.likely);
        return normal(bits, out, ef);
    }

    const a: u64 = bits << 1;
    if (a -% 1 < (1 << 53) - 1) return subnormal(bits, out);

    // Zero, infinity or NaN, selected without further branches.
    const sign: usize = @intCast(bits >> 63);
    const idx: usize = @as(usize, @intFromBool(a != 0)) +
        @as(usize, @intFromBool(a > 0xffe0000000000000));
    const w = special_table[idx];
    store32(out + sign, @truncate(w));
    return @intCast(sign + @as(usize, @intCast(w >> 32)));
}
