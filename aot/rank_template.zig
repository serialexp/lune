//! Ordered odd-factor strike stencil, adapted from the audited sieve-v2
//! Codex R1 witness. The compiler supplies both directories, not LLVM.
const primes = blk: {
    @setEvalBranchQuota(100000);
    var flags: [2001]bool = @splat(true);
    var list: [302]u16 = undefined;
    var k: usize = 0;
    for (3..2001) |i| {
        if (i % 2 == 0 or !flags[i]) continue;
        list[k] = i;
        k += 1;
        var m = i * i;
        while (m <= 2000) : (m += 2 * i) flags[m] = false;
    }
    break :blk list;
};

// Repeating strike mask for one odd prime.
const B = 512;
const Big = @Int(.unsigned, B);
fn pattern(comptime p: usize) Big {
    var mask: Big = 1;
    var s: usize = p;
    while (s < B) : (s *= 2) mask |= mask << s;
    return mask;
}
const limits = [3]usize{ 64, 128, 192 };
// Distinct local arrays keep LLVM's direct disp32 addressing. The linker
// reserves the slots but no placeholder data enters the shipped stencil.
fn slots(comptime len: usize) [len]u64 {
    var data: [len]u64 = @splat(0);
    data[0] = len;
    return data;
}
const small linksection(".small") = slots(64);
const counts linksection(".counts") = slots(7805);

const V = @Vector(8, u32);

// In block b the first odd multiple of p has index
// t = ((p-1)/2 - 32*b) mod p. The ideal fraction is (t+1/2)/p.
// Round the reciprocal slope to an integer congruent to 8 mod 16,
// so multiplying by b+2^28 supplies exactly the half-turn bias.
// The error after keeping the high 16 bits, in index units, is
// <= 1999*(62500*8/2^32 + 1/2^16) < 1/2. Thus mulhi recovers t.
// VPSLLVD zeroes lanes for t >= 32. Duplicate padding primes are harmless.
inline fn strikes(comptime idx: usize, x: V) V {
    const ps: V = comptime blk: {
        var v: V = undefined;
        for (0..8) |j| v[j] = primes[@min(idx * 8 + j, 301)];
        break :blk v;
    };
    const factor: V = comptime blk: {
        var v: V = undefined;
        for (0..8) |j| {
            const p: u64 = ps[j];
            v[j] = @truncate(((p - 32 % p) * 268435456 / p) * 16 + 8);
        }
        break :blk v;
    };
    const pat: V = comptime blk: {
        var v: V = undefined;
        for (0..8) |j| v[j] = @truncate(pattern(ps[j]));
        break :blk v;
    };
    const t = (x *% factor) >> @splat(16);
    const offset = asm ("vpmulhuw %[p], %[t], %[ret]"
        : [ret] "=x" (-> V),
        : [t] "x" (t),
          [p] "xm" (ps),
    );
    return asm ("vpsllvd %[count], %[pat], %[ret]"
        : [ret] "=x" (-> V),
        : [count] "x" (offset),
          [pat] "x" (pat),
    );
}

inline fn batch(comptime begin: usize, comptime end: usize, x: V) V {
    var hits: V = @splat(0);
    inline for (begin..end) |i| hits |= strikes(i, x);
    return hits;
}

inline fn partial(bits: u32, len: u32) u32 {
    return @popCount(asm ("bzhi %[len], %[bits], %[out]"
        : [out] "=r" (-> u32),
        : [bits] "r" (bits),
          [len] "r" (len),
        : .{ .cc = true }));
}

// q is the number of odd slots through n. Complete blocks come from
// the prefix. Only the first m slots of the last block contribute.
export fn sieve(n: u32) u32 {
    @setEvalBranchQuota(10000);
    const q = (n + 1) / 2;
    const b = q / 32;
    const m = q & 31;
    if (b < 64) {
        const v = small[b];
        return @as(u32, @truncate(v >> 32)) + partial(@truncate(v), m);
    }
    const flat: *const [7805]u64 = @ptrCast(&counts);
    const v = flat[b / 8 - 8];
    const code = @as(u32, @truncate(v >> @intCast(16 + (b % 8) * 6))) & 63;
    var base = (b * 4) + @as(u32, @truncate(v & 65535)) + code;
    if (m == 0) return base - @as(u32, @min(code / 12, 3)) * 12;
    const x: V = @splat(b + 268435456);
    var hits = batch(0, limits[0] / 8, x);
    if (code >= 12) {
        base -= 12;
        hits |= batch(limits[0] / 8, limits[1] / 8, x);
        if (code >= 24) {
            base -= 12;
            hits |= batch(limits[1] / 8, limits[2] / 8, x);
            if (code >= 36) {
                base -= 12;
                hits |= batch(limits[2] / 8, 30, x);
                // No remaining smallest prime factor below its square.
                const p: usize = primes[240];
                if (b >= p * p / 64) hits |= batch(30, 38, x);
            }
        }
    }
    return base + partial(~@reduce(.Or, hits), m);
}
