//! Adapted from the audited number-v1 synthesis 30361a56fd66. See numbers.md.
// number.h: struct result number(const uint8_t *s);
//
// Read rule: byte i+1 is loaded only after byte i is known to be nonzero,
// either by a branch or by an address that depends on byte i.
// Vector loads only revisit bytes already proven to be inside the string.

const Result = extern struct { bits: i64, kind: u64 };
const Ptr = [*]const u8;
const V = @Vector(32, u8);
const inf_bits: u64 = 0x7ff0000000000000;
const invalid = Result{ .bits = 0, .kind = 0 };

// pow5[q + 342] = floor(5^q * 2^(127 - floor(log2(5^q)))), top bit set.
// Exact for 0 <= q <= 55.
const pow5: [651]u128 = blk: {
    @setEvalBranchQuota(20000);
    var t: [651]u128 = undefined;
    var p: comptime_int = 1;
    var q: comptime_int = 0;
    while (q <= 308) : (q += 1) {
        const b = @divFloor(q * 152170, 65536);
        if (b >= 127) {
            t[q + 342] = p >> (b - 127);
        } else {
            t[q + 342] = p << (127 - b);
        }
        p *= 5;
    }
    p = 1;
    q = 1;
    while (q <= 342) : (q += 1) {
        p *= 5;
        const z = -@divFloor(-q * 152170, 65536);
        t[342 - q] = @divFloor(@as(comptime_int, 1) << (z + 127), p);
    }
    break :blk t;
};

// 0..15: hex digit value, 16: whitespace, 255: anything else.
const classes: [256]u8 = blk: {
    @setEvalBranchQuota(4000);
    var a: [256]u8 = @splat(255);
    for (9..14) |i| a[i] = 16;
    a[32] = 16;
    for (0..10) |i| a['0' + i] = @intCast(i);
    for (0..6) |i| {
        a['a' + i] = @intCast(10 + i);
        a['A' + i] = @intCast(10 + i);
    }
    break :blk a;
};

const low_ws: u8 = 1;
const low_digit: u8 = '0';

// Keeps a loop bound in a register, so compares against memory have no
// immediate operand and can fuse with the following branch.
inline fn hidden(p: *const u8) u8 {
    const q: *const volatile u8 = p;
    return q.*;
}

inline fn splat(x: u8) V {
    return @splat(x);
}

inline fn isDigit(c: u8) bool {
    return (c -% '0') <= 9;
}

inline fn isWs(c: u8) bool {
    return classes[c] == 16;
}

inline fn dist(a: Ptr, b: Ptr) usize {
    return @intFromPtr(b) - @intFromPtr(a);
}

const Run = enum { ws, zero, dec, hex };

inline fn matches(comptime r: Run, c: u8) bool {
    return switch (r) {
        .ws => isWs(c),
        .zero => c == '0',
        .dec => isDigit(c),
        .hex => classes[c] < 16,
    };
}

// Nonzero lanes are bytes outside the class. Except for .ws, all lanes are
// already known to be >= '0'.
inline fn badLanes(comptime r: Run, v: V) V {
    return switch (r) {
        .ws => @min((v -% splat(9)) -| splat(4), v ^ splat(32)),
        .zero => v ^ splat('0'),
        .dec => v -| splat('9'),
        .hex => @min(
            (v -% splat('0')) -| splat(9),
            ((v | splat(0x20)) -% splat('a')) -| splat(5),
        ),
    };
}

// lo >= 1. True only if all 64 bytes are >= lo, hence inside the string.
// Three bytes per two branches: if p[i] fails, the second load rereads p[i]
// and fails too, so p[i+1] is touched only when p[i] is nonzero.
inline fn block64(p: Ptr, lo: u8) bool {
    inline for (0..21) |k| {
        const i: usize = 3 * k;
        const a: usize = @intFromBool(p[i] >= lo);
        if (p[i + a] < lo) return false;
        if (p[i + 2] < lo) return false;
    }
    return p[63] >= lo;
}

noinline fn longRun(comptime r: Run, p0: Ptr) Ptr {
    var p = p0;
    const lo = hidden(if (r == .ws) &low_ws else &low_digit);
    while (block64(p, lo)) {
        const a: V = p[0..32].*;
        const b: V = p[32..64].*;
        const bad: V = badLanes(r, a) | badLanes(r, b);
        if (@reduce(.Or, bad != splat(0))) break;
        p += 64;
    }
    while (true) {
        inline for (0..8) |j| {
            if (!matches(r, p[j])) return p + j;
        }
        p += 8;
    }
}

inline fn skip(comptime r: Run, p: Ptr) Ptr {
    inline for (0..8) |j| {
        if (!matches(r, p[j])) return p + j;
    }
    return longRun(r, p + 8);
}

inline fn atEnd(p: Ptr) bool {
    if (p[0] == 0) return true;
    if (!isWs(p[0])) return false;
    return skip(.ws, p + 1)[0] == 0;
}

// [a, b) is a validated run of digits and at most one point.
noinline fn anyNonzero(a: Ptr, b: Ptr) bool {
    var p = a;
    var left = dist(a, b);
    while (left >= 32) {
        const v: V = p[0..32].*;
        if (@reduce(.Or, v > splat('0'))) return true;
        p += 32;
        left -= 32;
    }
    while (left != 0) {
        if (p[0] > '0') return true;
        p += 1;
        left -= 1;
    }
    return false;
}

// neg is 0 or 1 in both helpers.
inline fn intResult(w: u64, neg: u64) Result {
    const v: u64 = (w ^ (0 -% neg)) +% neg;
    return .{ .bits = @bitCast(v), .kind = 1 };
}

inline fn floatResult(b: u64, neg: u64) Result {
    const v: u64 = b | (neg << 63);
    return .{ .bits = @bitCast(v), .kind = 2 };
}

const Exp = struct { p: Ptr, e: i64 };

// Magnitudes stop growing at 10^6, which already exceeds any compensation
// a mantissa of 131071 characters can provide (at most 524284).
inline fn parseExp(p0: Ptr) ?Exp {
    var p = p0;
    const neg = p[0] == '-';
    if (neg or p[0] == '+') p += 1;
    if (!isDigit(p[0])) return null;
    if (p[0] == '0') p = longRun(.zero, p + 1);
    var e: i64 = 0;
    while (true) {
        const d = p[0] -% '0';
        if (d > 9) break;
        e = e * 10 + d;
        p += 1;
        if (e >= 1000000) {
            p = longRun(.dec, p);
            break;
        }
    }
    return .{ .p = p, .e = if (neg) -e else e };
}

// Exact 5^k, k <= 27.
inline fn smallPow5(k: usize) u64 {
    const b = (k * 152170) >> 16;
    const sh: u7 = @intCast(127 - b);
    return @truncate(pow5[342 + k] >> sh);
}

fn mulAdd(a: *[64]u64, n: usize, m: u64, add: u64) usize {
    var carry: u64 = add;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const t: u128 = @as(u128, a[i]) * m + carry;
        a[i] = @truncate(t);
        carry = @truncate(t >> 64);
    }
    if (carry != 0) {
        a[n] = carry;
        return n + 1;
    }
    return n;
}

fn mulPow5(a: *[64]u64, n0: usize, k0: usize) usize {
    var n = n0;
    var k = k0;
    while (k >= 27) {
        n = mulAdd(a, n, 7450580596923828125, 0);
        k -= 27;
    }
    if (k != 0) n = mulAdd(a, n, smallPow5(k), 0);
    return n;
}

// Compare a * 2^s with b.
fn cmpShift(a: *const [64]u64, na: usize, s: usize, b: *const [64]u64, nb: usize) i32 {
    const ws = s >> 6;
    const bs: u7 = @intCast(s & 63);
    var i: usize = @max(na + ws + 1, nb);
    while (i != 0) {
        i -= 1;
        var hi: u64 = 0;
        var lo: u64 = 0;
        if (i >= ws and i - ws < na) hi = a[i - ws];
        if (i > ws and i - ws - 1 < na) lo = a[i - ws - 1];
        const pair: u128 = (@as(u128, hi) << 64) | lo;
        const x: u64 = @truncate((pair << bs) >> 64);
        const y: u64 = if (i < nb) b[i] else 0;
        if (x != y) return if (x < y) -1 else 1;
    }
    return 0;
}

// Exact comparison of the decimal numeral with (2m+1) * 2^eh.
noinline fn bigCompare(first: Ptr, dend: Ptr, n: usize, q: i64, m: u64, eh: i64) i32 {
    var a: [64]u64 = undefined;
    var b: [64]u64 = undefined;
    var na: usize = 0;
    var cnt: usize = 0;
    var p = first;
    const end = @intFromPtr(dend);
    while (cnt < 800 and @intFromPtr(p) < end) {
        var chunk: u64 = 0;
        var mul: u64 = 1;
        var k: usize = 0;
        while (k < 19 and @intFromPtr(p) < end) : (p += 1) {
            const ch = p[0];
            if (ch == '.') continue;
            chunk = chunk *% 10 +% (ch -% '0');
            mul *%= 10;
            k += 1;
        }
        na = mulAdd(&a, na, mul, chunk);
        cnt += k;
    }
    const cnt_i: i64 = @intCast(cnt);
    const n_i: i64 = @intCast(n);
    const x: i64 = q - (cnt_i - n_i);
    b[0] = 2 * m + 1;
    var nb: usize = 1;
    if (x >= 0) {
        na = mulPow5(&a, na, @intCast(x));
    } else {
        nb = mulPow5(&b, nb, @intCast(-x));
    }
    const s: i64 = x - eh;
    var r: i32 = 0;
    if (s >= 0) {
        r = cmpShift(&a, na, @intCast(s), &b, nb);
    } else {
        r = -cmpShift(&b, nb, @intCast(-s), &a, na);
    }
    if (r == 0 and @intFromPtr(p) < end and anyNonzero(p, dend)) r = 1;
    return r;
}

// Called only when w * 10^q is extremely close to (2m+1) * 2^eh; -27 <= q < 0.
fn smallCompare(w: u64, q: i64, m: u64, eh: i64) i32 {
    const k: usize = @intCast(-q);
    var r: u128 = @as(u128, 2 * m + 1) * smallPow5(k);
    var l: u128 = w;
    const s: i64 = q - eh;
    if (s >= 0) {
        const sh: u7 = @intCast(s);
        l = l << sh;
    } else {
        const sh: u7 = @intCast(-s);
        r = r << sh;
    }
    if (l < r) return -1;
    if (l > r) return 1;
    return 0;
}

// Complete conversion: subnormals, overflow, underflow and near-ties.
// w holds the first n (<= 19) significant digits, w != 0.
noinline fn decimalBits(w: u64, n: usize, q: i64, trunc: bool, first: Ptr, dend: Ptr) u64 {
    if (q < -342) return 0;
    if (q > 308) return inf_bits;
    const lz: u6 = @intCast(@clz(w));
    const lzi: i64 = lz;
    const wn: u64 = w << lz;
    const idx: usize = @intCast(q + 342);
    const t: u128 = pow5[idx];
    const thi: u64 = @truncate(t >> 64);
    const tlo: u64 = @truncate(t);
    const a: u128 = @as(u128, wn) * tlo;
    const c: u128 = @as(u128, wn) * thi + (a >> 64);
    const low: u64 = @truncate(a);
    const u: i64 = @intCast(c >> 127);
    const ex: i64 = ((q * 217706) >> 16) + 63 - lzi + u;
    if (ex >= 1024) return inf_bits;
    if (ex < -1076) return 0;
    const en: i64 = @max(ex, -1022);
    const eh: i64 = en - 53;

    if (ex <= -1075) {
        const r = bigCompare(first, dend, n, q, 0, eh);
        return if (r > 0) 1 else 0;
    }

    const d: u7 = @intCast(74 + u + (en - ex));
    const m: u64 = @truncate(c >> d);
    const rem: u128 = c & ((@as(u128, 1) << d) - 1);
    const half: u128 = @as(u128, 1) << (d - 1);
    const odd = (m & 1) != 0;
    const exact = !trunc and q >= 0 and q <= 55;
    var slack: u128 = 2;
    if (exact) slack = 1;
    if (trunc) slack = ((@as(u128, thi) + 1) << lz) + 2;

    var up = false;
    if (rem > half or (rem == half and low != 0)) {
        up = true;
    } else if (rem < half and half - rem >= slack) {
        up = false;
    } else if (exact) {
        up = odd;
    } else {
        var r: i32 = 0;
        if (!trunc and q < 0 and q >= -27) {
            r = smallCompare(w, q, m, eh);
        } else {
            r = bigCompare(first, dend, n, q, m, eh);
        }
        up = r > 0 or (r == 0 and odd);
    }
    const eb: u64 = @intCast(en + 1022);
    return (eb << 52) + m + @intFromBool(up);
}

// One 64x64 multiply. With hi the top word of the product, the true value
// lies in [hi, hi + slack): 2 for the truncated table and low word, plus at
// most 16 for dropped digits (w >= 10^18 then, so lz <= 4).
// Anything undecided or outside the normal range takes decimalBits.
inline fn convert(w: u64, n: usize, q: i64, trunc: bool, first: Ptr, dend: Ptr) u64 {
    const idx: u64 = @bitCast(q +% 342);
    if (idx <= 650) {
        const lz: u6 = @intCast(@clz(w));
        const lzi: i64 = lz;
        const thi: u64 = @truncate(pow5[idx] >> 64);
        const prod: u128 = @as(u128, w << lz) * thi;
        const hi: u64 = @truncate(prod >> 64);
        const u: u64 = hi >> 63;
        const ui: i64 = @intCast(u);
        const be: u64 = @bitCast(((q * 217706) >> 16) + 63 - lzi + ui + 1022);
        if (be < 2046) {
            const sh: u6 = @intCast(10 + u);
            const m: u64 = hi >> sh;
            const half: u64 = @as(u64, 512) << @as(u6, @intCast(u));
            const rem: u64 = hi & (2 * half - 1);
            const slack: u64 = if (trunc) 18 else 2;
            const up = rem > half;
            if (up or rem + slack <= half) {
                return (be << 52) + m + @intFromBool(up);
            }
        }
    }
    return decimalBits(w, n, q, trunc, first, dend);
}

// w holds the first (<= 16) significant hex digits, w != 0.
fn hexBits(w: u64, e: i64, rest: Ptr, dend: Ptr) u64 {
    const lz: u6 = @intCast(@clz(w));
    const lzi: i64 = lz;
    const wn: u128 = w << lz;
    const ex: i64 = 63 - lzi + e;
    if (ex >= 1024) return inf_bits;
    if (ex < -1075) return 0;
    const en: i64 = @max(ex, -1022);
    const d: u7 = @intCast(11 + (en - ex));
    const m: u64 = @truncate(wn >> d);
    const rem: u128 = wn & ((@as(u128, 1) << d) - 1);
    const half: u128 = @as(u128, 1) << (d - 1);
    const up = rem > half or
        (rem == half and ((m & 1) != 0 or anyNonzero(rest, dend)));
    const eb: u64 = @intCast(en + 1022);
    return (eb << 52) + m + @intFromBool(up);
}

// p0: just past "0x". p1: just past the n (<= 16) significant digits in w.
noinline fn hexRest(p0: Ptr, p1: Ptr, w0: u64, n0: usize, neg: u64) callconv(.c) Result {
    var p = p1;
    var w = w0;
    var n = n0;
    var rest = p;
    var dropped = false;
    var e: i64 = 0;
    if (n == 16 and classes[p[0]] < 16) {
        p = skip(.hex, p + 1);
        const k: i64 = @intCast(dist(rest, p));
        e = 4 * k;
        dropped = true;
    }
    if (p[0] != '.' and (p[0] | 0x20) != 'p') {
        if (dist(p0, p) == 0) return invalid;
        if (!atEnd(p)) return invalid;
        if (dropped) {
            var t = p - 16;
            var k: usize = 0;
            w = 0;
            while (k < 16) : (k += 1) {
                w = (w << 4) | classes[t[0]];
                t += 1;
            }
        }
        return intResult(w, neg);
    }

    var ndig: usize = dist(p0, p);
    var dend = p;
    if (p[0] == '.') {
        p += 1;
        const fs = p;
        if (n == 0 and p[0] == '0') p = skip(.zero, p + 1);
        while (n < 16) {
            const d = classes[p[0]];
            if (d > 15) break;
            w = (w << 4) | d;
            p += 1;
            n += 1;
        }
        const used: i64 = @intCast(dist(fs, p));
        e -= 4 * used;
        if (!dropped) rest = p;
        if (classes[p[0]] < 16) p = skip(.hex, p + 1);
        ndig += dist(fs, p);
        dend = p;
    }
    if (ndig == 0) return invalid;
    if ((p[0] | 0x20) == 'p') {
        const x = parseExp(p + 1) orelse return invalid;
        p = x.p;
        e += x.e;
    }
    if (!atEnd(p)) return invalid;
    if (w == 0) return floatResult(0, neg);
    return floatResult(hexBits(w, e, rest, dend), neg);
}

// Leading zeros are not significant digits: skip them and gather again.
noinline fn hexZeros(p0: Ptr, neg: u64) callconv(.c) Result {
    var p = skip(.zero, p0);
    var w: u64 = 0;
    var n: usize = 0;
    while (n < 16) {
        const d = classes[p[0]];
        if (d > 15) break;
        w = (w << 4) | d;
        p += 1;
        n += 1;
    }
    return hexRest(p0, p, w, n, neg);
}

inline fn hexadecimal(p0: Ptr, neg: u64) Result {
    var p = p0;
    var w: u64 = 0;
    var n: usize = 0;
    while (n < 16) {
        const d = classes[p[0]];
        if (d > 15) break;
        w = (w << 4) | d;
        p += 1;
        n += 1;
    }
    if (p[0] == 0) {
        if (n == 0) return invalid;
        return intResult(w, neg);
    }
    if (p0[0] == '0') return hexZeros(p0, neg);
    return hexRest(p0, p, w, n, neg);
}

inline fn parse(s: Ptr) Result {
    var p = s;
    if (isWs(p[0])) p = skip(.ws, p + 1);
    const sign = p[0];
    const neg: u64 = @intFromBool(sign == '-');
    if (sign == '-' or sign == '+') p += 1;

    const begin = p;
    if (p[0] == '0') {
        if ((p[1] | 0x20) == 'x') return hexadecimal(p + 2, neg);
        p = skip(.zero, p + 1);
    }

    var first = p;
    var w: u64 = 0;
    var n: usize = 0;
    while (n < 19) {
        const d = p[0] -% '0';
        if (d > 9) break;
        w = w *% 10 +% d;
        p += 1;
        n += 1;
    }

    const limit: u64 = @as(u64, 0x7fffffffffffffff) + neg;
    const t = p[0];
    if (t == 0) {
        if (dist(begin, p) == 0) return invalid;
        if (w <= limit) return intResult(w, neg);
    } else if (t > '9' and (t | 0x20) != 'e') {
        return invalid;
    }

    var q: i64 = 0;
    var trunc = false;
    if (isDigit(t)) {
        // Only possible with n == 19.
        const a = p;
        p = skip(.dec, p + 1);
        q = @intCast(dist(a, p));
        trunc = true;
    }

    const whole = dist(begin, p) != 0;
    var is_float = trunc;
    var dend = p;
    if (p[0] == '.') {
        is_float = true;
        p += 1;
        const fs = p;
        if (n == 0) {
            if (p[0] == '0') p = skip(.zero, p + 1);
            first = p;
        }
        while (n < 19) {
            const d = p[0] -% '0';
            if (d > 9) break;
            w = w *% 10 +% d;
            p += 1;
            n += 1;
        }
        const used: i64 = @intCast(dist(fs, p));
        q -= used;
        if (isDigit(p[0])) {
            p = skip(.dec, p + 1);
            trunc = true;
        }
        if (!whole and dist(fs, p) == 0) return invalid;
        dend = p;
    } else if (!whole) {
        return invalid;
    }

    if ((p[0] | 0x20) == 'e') {
        const x = parseExp(p + 1) orelse return invalid;
        p = x.p;
        q += x.e;
        is_float = true;
    }
    if (!atEnd(p)) return invalid;
    if (!is_float and w <= limit) return intResult(w, neg);
    if (w == 0) return floatResult(0, neg);
    return floatResult(convert(w, n, q, trunc, first, dend), neg);
}

export fn number(s: [*]const u8) linksection(".entry") callconv(.c) Result {
    if (s[0] == 0) return invalid;
    return parse(s);
}
