//! Adapted from the audited decimal-v1 synthesis e24b3c49385b. See numbers.md.
// Signed 64-bit integer to right-aligned, space-padded decimal.
// No imports and no mutable state. Constant tables total 62,768 bytes.

// Four zero-padded ASCII digits, first digit at the lowest address.
const quads: [10000]u32 align(64) = blk: {
    @setEvalBranchQuota(100000);
    var pairs: [100]u32 = undefined;
    for (0..100) |i| {
        const n: u32 = @intCast(i);
        pairs[i] = 0x3030 + n / 10 + ((n % 10) << 8);
    }

    var table: [10000]u32 = undefined;
    for (0..100) |i| {
        for (0..100) |j| {
            table[i * 100 + j] = pairs[i] | (pairs[j] << 16);
        }
    }
    break :blk table;
};

// Heads for values of at least 1e16. The largest is 922.
// Low half: left-aligned signed head. High half: total natural length,
// including the sixteen digits that follow.
const heads: [2 * 923]u64 align(64) = blk: {
    @setEvalBranchQuota(100000);
    var table: [2 * 923]u64 = undefined;
    for (0..923) |i| {
        const digits: usize = if (i < 10) 1 else if (i < 100) 2 else 3;
        const shift: u5 = @intCast((4 - digits) * 8);
        const raw = quads[i] >> shift;
        table[2 * i] = (@as(u64, 16 + digits) << 32) | raw;
        table[2 * i + 1] = (@as(u64, 17 + digits) << 32) |
            (@as(u64, raw) << 8) | 0x2d;
    }
    break :blk table;
};

// Right-aligned signed values below 1000 with leading spaces.
const short_heads: [2000]u32 align(64) = blk: {
    @setEvalBranchQuota(100000);
    var table: [2000]u32 = undefined;
    for (0..1000) |i| {
        const digits: usize = if (i < 10) 1 else if (i < 100) 2 else 3;
        const shift: u5 = @intCast(digits * 8);
        const sign_shift: u5 = @intCast((3 - digits) * 8);
        const positive = quads[i] ^ (@as(u32, 0x10101010) >> shift);
        table[2 * i] = positive;
        table[2 * i + 1] = positive ^ (@as(u32, 0x0d) << sign_shift);
    }
    break :blk table;
};

inline fn put16(p: [*]u8, v: u16) void {
    @as(*align(1) u16, @ptrCast(p)).* = v;
}

inline fn put32(p: [*]u8, v: u32) void {
    @as(*align(1) u32, @ptrCast(p)).* = v;
}

inline fn put64(p: [*]u8, v: u64) void {
    @as(*align(1) u64, @ptrCast(p)).* = v;
}

// Volatile keeps these as plain stores (no memset idiom formation).
inline fn spaces16(p: [*]u8) void {
    const V = @Vector(16, u8);
    @as(*align(1) volatile V, @ptrCast(p)).* = @splat(0x20);
}

inline fn spaces32(p: [*]u8) void {
    const V = @Vector(32, u8);
    @as(*align(1) volatile V, @ptrCast(p)).* = @splat(0x20);
}

// Requires R < w <= 255 and 8 <= R <= 20. Covers [end-w, end-R) with
// spaces. May also touch [end-R, end), which the caller stores afterwards.
inline fn fill(end: [*]u8, w: usize, comptime R: usize) void {
    const p = end - w;
    if (w >= 32) {
        spaces32(p);
        if (w > R + 32) {
            spaces32(end - (R + 32));
            if (w > R + 64) {
                spaces32(p + 32);
                spaces32(end - (R + 64));
                if (w > R + 128) {
                    spaces32(p + 64);
                    spaces32(p + 96);
                    spaces32(end - (R + 96));
                    spaces32(end - (R + 128));
                }
            }
        }
    } else if (R >= 16 or w >= 16) {
        spaces16(p);
        if (R < 16) {
            if (w > R + 16) spaces16(end - (R + 16));
        }
    } else {
        put64(p, 0x2020202020202020);
    }
}

inline fn low32(x: u64) u32 {
    return @truncate(x);
}

// Four-digit remainder between consecutive quotients.
inline fn group(a: u64, b: u64) u32 {
    return quads[low32(a) -% (low32(b) *% 10000)];
}

// 17 to 19 digits. Quotients are produced one at a time, most significant
// first, so that few values are live at once.
inline fn large(x: u64, end: [*]u8, w: usize, neg: usize) [*]u8 {
    if (w > 17) fill(end, w, 16);

    const q4 = x / 10000000000000000;
    const h = heads[2 * q4 + neg];
    const natural: usize = @intCast(h >> 32);
    // Surplus high bytes of the head are replaced by the first quad.
    put32(end - natural, @truncate(h));
    const result = end - @max(w, natural);

    const q3 = x / 1000000000000;
    put32(end - 16, group(q3, q4));
    const q2 = x / 100000000;
    put32(end - 12, group(q2, q3));
    const q1 = x / 10000;
    put32(end - 8, group(q1, q2));
    put32(end - 4, group(x, q1));

    return result;
}

// Fewer than 5 digits.
inline fn short(x: u64, end: [*]u8, w: usize, neg: usize) [*]u8 {
    if (x >= 1000) {
        const raw = quads[x];

        if (w <= 4) {
            const p = end - (4 + neg);
            // For a positive value the quad replaces this byte.
            p[0] = '-';
            put32(end - 4, raw);
            return p;
        }

        const p = end - w;
        const prefix: u32 = if (neg != 0) 0x2d202020 else 0x20202020;

        if (w >= 8) {
            if (w > 8) fill(end, w, 8);
            put64(end - 8, (@as(u64, raw) << 32) | prefix);
        } else {
            put32(p, 0x20202020);
            (end - 5)[0] = @truncate(prefix >> 24);
            put32(end - 4, raw);
        }
        return p;
    }

    const raw = short_heads[2 * x + neg];

    if (w >= 8) {
        if (w > 8) fill(end, w, 8);
        put64(end - 8, (@as(u64, raw) << 32) | 0x20202020);
        return end - w;
    }

    if (w >= 4) {
        const p = end - w;
        if (w > 4) put32(p, 0x20202020);
        put32(end - 4, raw);
        return p;
    }

    const digits = @as(usize, 1) +
        @as(usize, @intFromBool(x >= 10)) +
        @as(usize, @intFromBool(x >= 100));
    const n = @max(w, digits + neg);
    const p = end - n;

    if (n == 1) {
        p[0] = @truncate(raw >> 24);
    } else if (n == 4) {
        put32(p, raw);
    } else {
        const shift: u5 = @intCast((4 - n) * 8);
        p[0] = @truncate(raw >> shift);
        put16(end - 2, @truncate(raw >> 16));
    }
    return p;
}

// 5 to 16 digits: a head of 1 to 4 digits, then `tail` further digits.
inline fn medium(
    comptime tail: usize,
    x: u64,
    end: [*]u8,
    w: usize,
    neg: usize,
) [*]u8 {
    const q1 = x / 10000;
    const q2 = if (tail >= 8) x / 100000000 else 0;
    const q3 = if (tail >= 12) x / 1000000000000 else 0;

    const top: usize = @intCast(switch (tail) {
        4 => q1,
        8 => q2,
        12 => q3,
        else => unreachable,
    });

    // top is nonzero, so the first nonzero byte gives the digit count.
    const quad = quads[top];
    const zero_bits: u32 = @as(u32, @ctz(quad ^ 0x30303030)) & 24;
    const digit_bits: u32 = 32 - zero_bits;
    const digits: usize = digit_bits >> 3;

    // Turn leading zeros into spaces, with a sign just before the digits.
    const raw = (@as(u64, quad) << 32) | 0x30303030;
    const mask: u64 = if (neg != 0)
        0x1d10101010101010
    else
        0x1010101010101010;
    const digit_shift: u6 = @intCast(digit_bits);
    const word = raw ^ (mask >> digit_shift);

    const boundary = end - tail;
    const total = @max(w, tail + digits + neg);
    const p = end - total;
    const n = total - tail;

    if (n >= 8) {
        if (n > 8) fill(end, total, tail + 8);
        put64(boundary - 8, word);
    } else {
        const shift: u6 = @intCast((8 - n) * 8);
        if (tail >= 8) {
            // Surplus bytes land in the tail, which is stored below.
            put64(p, word >> shift);
        } else {
            put32(p, @truncate(word >> shift));
            if (n > 4) put32(boundary - 4, @truncate(word >> 32));
        }
    }

    if (tail >= 12) put32(end - 12, group(q2, q3));
    if (tail >= 8) put32(end - 8, group(q1, q2));
    put32(end - 4, group(x, q1));

    return p;
}

export fn decimal(value: i64, end: [*]u8, width: u8) linksection(".entry") [*]u8 {
    const x: u64 = @abs(value);
    const neg: usize = @intFromBool(value < 0);
    const w: usize = width;

    if (x >= 10000000000000000) {
        @branchHint(.likely);
        return large(x, end, w, neg);
    }
    if (x < 10000) {
        return short(x, end, w, neg);
    }
    if (x < 100000000) {
        return medium(4, x, end, w, neg);
    }
    if (x < 1000000000000) {
        return medium(8, x, end, w, neg);
    }
    return medium(12, x, end, w, neg);
}
