//! Adapted from the audited significant-v1 synthesis e91c57f22d84. See numbers.md.
// Correctly rounded C-locale "%.*g" for binary64, precision 1..17.
// Integer arithmetic only; no imports and no mutable globals.

const Pow = extern struct { hi: u64, lo: u64 };
const Ins = extern struct { ctl: [16]u8, orm: [16]u8 };

const V16 = @Vector(16, u8);
const V8 = @Vector(8, u16);
const W8 = @Vector(8, u32);
const V4 = @Vector(4, u32);
const V2 = @Vector(2, u64);

const max64: u64 = 0xffff_ffff_ffff_ffff;
const e8: u64 = 100_000_000;
const e16: u64 = 10_000_000_000_000_000;

// 10^k = (hi:lo) * 2^(floor(log2(10^k)) - 127); k = -324..340.
// Exact for 0 <= k <= 55, rounded up for -22 <= k <= -1 (so that exact
// quotients appear with p1 == 0), otherwise truncated.
const powers: [665]Pow align(64) = blk: {
    @setEvalBranchQuota(200000);
    var t: [665]Pow = undefined;
    var p5: comptime_int = 1;
    var i: comptime_int = 0;
    while (i <= 340) : (i += 1) {
        const f = @divFloor(i * 1741647, 1 << 19) - i;
        const g = if (f <= 127) p5 << (127 - f) else p5 >> (f - 127);
        if ((g >> 127) != 1) @compileError("power normalization");
        t[324 + i] = .{ .hi = g >> 64, .lo = g & 0xffff_ffff_ffff_ffff };
        if (i >= 1 and i <= 324) {
            const fn_ = @divFloor(-i * 1741647, 1 << 19) + i;
            const up = if (i <= 22) 1 else 0;
            const gn = @divFloor(1 << (127 - fn_), p5) + up;
            if ((gn >> 127) != 1) @compileError("power normalization");
            t[324 - i] = .{ .hi = gn >> 64, .lo = gn & 0xffff_ffff_ffff_ffff };
        }
        p5 *= 5;
    }
    break :blk t;
};

// Per binary exponent E = -1074..1023: a normalized significand greater than
// this value is at or above the power of ten lying inside the binade.
const thresholds: [2098]u64 align(64) = blk: {
    @setEvalBranchQuota(200000);
    var t: [2098]u64 = @splat(0xffff_ffff_ffff_ffff);
    var j: comptime_int = -323;
    while (j <= 308) : (j += 1) {
        const e = @divFloor(j * 1741647, 1 << 19);
        if (j != 0) {
            const h: u64 = powers[j + 324].hi;
            t[e + 1074] = if (j > 0 and j <= 27) h - 1 else h;
        }
    }
    break :blk t;
};

// Exponent suffix in the low bytes, its length in the top byte.
const suffixes: [633]u64 align(64) = blk: {
    @setEvalBranchQuota(200000);
    var t: [633]u64 = undefined;
    var x: comptime_int = -324;
    while (x <= 308) : (x += 1) {
        const a: u64 = if (x < 0) -x else x;
        const s: u64 = if (x < 0) '-' else '+';
        const c2: u64 = '0' + a / 100;
        const c1: u64 = '0' + (a / 10) % 10;
        const c0: u64 = '0' + a % 10;
        const head: u64 = @as(u64, 'e') | (s << 8);
        t[x + 324] = if (a >= 100)
            head | (c2 << 16) | (c1 << 24) | (c0 << 32) | (@as(u64, 5) << 56)
        else
            head | (c1 << 16) | (c0 << 24) | (@as(u64, 4) << 56);
    }
    break :blk t;
};

// scales[P] = 10^(9-P) for P <= 9, otherwise 10^(17-P).
const scales: [18]u64 = blk: {
    @setEvalBranchQuota(10000);
    var t: [18]u64 = undefined;
    var i: usize = 0;
    while (i < 18) : (i += 1) {
        var n: usize = if (i <= 9) 9 - i else 17 - i;
        var v: u64 = 1;
        while (n > 0) : (n -= 1) v *= 10;
        t[i] = v;
    }
    break :blk t;
};

// Leading digit followed by '.'; entry 10 is a carry out, printed as 1.
const lead: [11]u16 = blk: {
    var t: [11]u16 = undefined;
    var i: usize = 0;
    while (i < 11) : (i += 1) {
        const c: u16 = if (i == 10) '1' else '0' + i;
        t[i] = c | 0x2e00;
    }
    break :blk t;
};

// Reverse the digits and open a gap for the point after x of them.
const inserts: [17]Ins align(32) = blk: {
    @setEvalBranchQuota(10000);
    var t: [17]Ins = undefined;
    var x: usize = 0;
    while (x < 17) : (x += 1) {
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            t[x].ctl[i] = if (i < x) 15 - i else if (i == x) 0x80 else 16 - i;
            t[x].orm[i] = if (i == x) '.' else '0';
        }
    }
    break :blk t;
};

// Index: sign | (fraction != 0) << 1 | (exponent != 0) << 2.
// Text in the low half, length in the high half.
const specials: [8]u64 align(64) = .{
    0x0000_0001_0000_0030, // 0
    0x0000_0002_0000_302d, // -0
    0,
    0,
    0x0000_0003_0066_6e69, // inf
    0x0000_0004_666e_692d, // -inf
    0x0000_0003_006e_616e, // nan
    0x0000_0003_006e_616e, // nan
};

inline fn put(comptime T: type, p: [*]u8, v: T) void {
    const q: *align(1) T = @ptrCast(p);
    q.* = v;
}

inline fn pshufb(a: V16, m: V16) V16 {
    return asm ("vpshufb %[m], %[a], %[r]"
        : [r] "=x" (-> V16),
        : [a] "x" (a),
          [m] "x" (m),
    );
}

// Is m * 2^(e-63) * 10^k > d0 + 1/2 ?  Only for k > 55 or k < -22.
noinline fn exactAbove(m: u64, e: i32, k: i32, d0: u64) bool {
    @branchHint(.cold);
    var a: [16]u64 = @splat(0);
    var b: [16]u64 = @splat(0);
    const y = 2 * d0 + 1;
    var n: u32 = undefined;
    var sh: u32 = undefined;
    var bv: u64 = undefined;
    if (k > 0) {
        a[0] = m;
        n = @intCast(k);
        sh = @intCast(62 - e - k);
        bv = y;
    } else {
        // Both sides carry an extra factor 2^64, keeping the shift positive.
        a[1] = y;
        n = @intCast(-k);
        sh = @intCast(e + 2 + k);
        bv = m;
    }
    while (n != 0) : (n -= 1) {
        var carry: u64 = 0;
        var i: usize = 0;
        while (i < 16) : (i += 1) {
            const w = @as(u128, a[i]) * 5 + carry;
            a[i] = @truncate(w);
            carry = @truncate(w >> 64);
        }
    }
    const wi: usize = sh >> 6;
    const r: u6 = @truncate(sh);
    const wide = @as(u128, bv) << r;
    b[wi] = @truncate(wide);
    b[wi + 1] = @truncate(wide >> 64);
    var i: usize = 16;
    while (i != 0) {
        i -= 1;
        if (a[i] != b[i]) {
            const a_greater = a[i] > b[i];
            return if (k > 0) a_greater else !a_greater;
        }
    }
    return false; // equality is impossible in this k range
}

// Complete restart for undecided roundings; keeps calls out of the hot path.
noinline fn slowEntry(bits: u64, precision: u8, out: [*]u8) callconv(.c) u32 {
    @branchHint(.cold);
    return core(true, bits, precision, out);
}

inline fn core(comptime slow: bool, bits: u64, precision: u8, out: [*]u8) u32 {
    const p: i64 = precision;
    const be: u64 = (bits >> 52) & 0x7ff;
    var m: u64 = (bits << 11) | (@as(u64, 1) << 63);
    var e: i64 = @as(i64, @intCast(be)) - 1023;
    if (be -% 1 >= 2046) {
        @branchHint(.unlikely);
        const frac = bits & 0x000f_ffff_ffff_ffff;
        if ((bits << 1) -% 1 >= (@as(u64, 1) << 53) - 1) {
            // Here be is 0 or 2047, so bit 2 says whether it is nonzero.
            const idx: usize = (bits >> 63) |
                (@as(u64, @intFromBool(frac != 0)) << 1) |
                (be & 4);
            const s = specials[idx];
            put(u32, out, @truncate(s));
            return @intCast(s >> 32);
        }
        const z: u32 = @clz(frac);
        m = frac << @as(u6, @truncate(z));
        e = -1011 - @as(i64, z);
    }

    // Exact decimal exponent of the unrounded value.
    const ti: usize = @intCast(e + 1074);
    var x: i64 = (e * 315653) >> 20;
    x += @intFromBool(m > thresholds[ti]);

    const k: i64 = p - 1 - x;
    const gi: usize = @intCast(k + 324);
    const g = powers[gi];
    const e10: i64 = (k * 1741647) >> 19;

    // Upper 128 bits p2:p1 of the 192-bit product; integer part p2 >> (hs+1).
    const lo_hi: u64 = @truncate((@as(u128, m) * g.lo) >> 64);
    const mid = @as(u128, m) * g.hi + lo_hi;
    const p2: u64 = @truncate(mid >> 64);
    const p1: u64 = @truncate(mid);
    const hs: u6 = @truncate(@as(u64, @bitCast(61 - e - e10)));
    const q = p2 >> hs;
    var d: u64 = (q + 1) >> 1;

    if (p1 +% 1 <= 1) {
        @branchHint(.unlikely);
        if (@as(u64, @bitCast(k + 22)) > 49) {
            if (slow) {
                const lowmask = (@as(u64, 1) << hs) - 1;
                if ((k > 55 or k < -22) and p1 == max64 and
                    (q & 1) == 0 and (p2 & lowmask) == lowmask)
                {
                    const d0 = q >> 1;
                    d = d0 + @intFromBool(exactAbove(m, @intCast(e), @intCast(k), d0));
                }
            } else {
                return slowEntry(bits, precision, out);
            }
        } else if (p1 == 0 and (q << hs) == p2) {
            // 2v is exactly the integer q: ties go to even.
            d = (q + ((q >> 1) & 1)) >> 1;
        }
    }

    // Split into a leading digit and sixteen more. Up to nine digits need
    // only one 8-digit group. A rounding carry shows up as first == 10 with
    // every other digit zero.
    const sd = d * scales[@as(usize, precision)];
    var first: u64 = undefined;
    var h8: u64 = undefined;
    var l8: u64 = undefined;
    if (precision <= 9) {
        first = (sd * 1441151881) >> 57; // sd / 10^8, sd <= 10^9
        h8 = sd - first * e8;
        l8 = 0;
    } else {
        const h9 = sd / e8;
        first = sd / e16; // independent of h9, shortening the chain
        l8 = sd - h9 * e8;
        h8 = h9 - first * e8;
    }
    x += @intFromBool(first > 9);
    const c0: u16 = lead[@as(usize, @intCast(first))];

    // Sixteen digits, least significant in byte 0.
    const xv: V2 = .{ l8, h8 };
    const q4: V2 = ((xv & @as(V2, @splat(0xffff_ffff))) *
        @as(V2, @splat(0xd1b71759))) >> @as(@Vector(2, u6), @splat(45));
    const y: V2 = xv +% q4 *% @as(V2, @splat((1 << 32) - 10000));
    const y4: V4 = @bitCast(y);
    const q2: V4 = (y4 *% @as(V4, @splat(5243))) >> @as(@Vector(4, u5), @splat(19));
    const z4: V4 = y4 +% q2 *% @as(V4, @splat(65536 - 100));
    const y8: V8 = @bitCast(z4);
    const w8: W8 = @intCast(y8);
    const q1: V8 = @truncate((w8 *% @as(W8, @splat(6554))) >>
        @as(@Vector(8, u5), @splat(16)));
    const z8: V8 = y8 +% q1 *% @as(V8, @splat(256 - 10));
    const digits: V16 = @bitCast(z8);

    // Bits 0..15: digit nonzero; bit 16 clear, bit 17 set. If all sixteen
    // are zero the count is 17, so 18 - count is 1 and the point vanishes.
    const zeros: u16 = @bitCast(digits == @as(V16, @splat(0)));
    const nz: u32 = @as(u32, zeros) ^ 0xfffe_ffff;
    const len: u32 = 18 - @as(u32, @ctz(nz));

    const rev_idx: @Vector(16, i32) = .{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 };
    const rev: V16 = @shuffle(u8, digits, @as(V16, @splat(0)), rev_idx);
    const ascii: V16 = rev | @as(V16, @splat('0'));

    const neg: u32 = @intCast(bits >> 63);
    out[0] = '-';
    const o = out + @as(usize, neg);

    if (@as(u64, @bitCast(x + 4)) >= @as(u64, @bitCast(p + 4))) {
        put(u16, o, c0);
        put(V16, o + 2, ascii);
        const si: usize = @intCast(x + 324);
        const s = suffixes[si];
        put(u64, o + @as(usize, len), s);
        return neg + len + @as(u32, @intCast(s >> 56));
    }

    if (x >= 0) {
        const ux: usize = @intCast(x);
        const ctl: V16 = inserts[ux].ctl;
        const orm: V16 = inserts[ux].orm;
        const body: V16 = pshufb(digits, ctl) | orm;
        put(u16, o, c0);
        put(V16, o + 2, ascii); // supplies the final digit at o[17]
        put(V16, o + 1, body);
        const xu: u32 = @intCast(ux);
        return neg + (if (len > xu + 2) len else xu + 1);
    }

    const z: usize = @intCast(-x); // 1..4
    put(u64, o, 0x3030_3030_3030_2e30); // "0.000000"
    put(u16, o + 1 + z, c0);
    put(V16, o + 2 + z, ascii); // also replaces the '.' of c0
    const tz: u32 = @ctz(nz | 0x1_0000); // capped at 16 here
    return neg + @as(u32, @intCast(z)) + 18 - tz;
}

export fn significant(bits: u64, precision: u8, out: [*]u8) linksection(".entry") callconv(.c) u32 {
    return core(false, bits, precision, out);
}
