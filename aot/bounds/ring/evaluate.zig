// Appended to coeff.zig and a selected Plan by witnesses.mah.
const cutoff = 88;
const radix = 1 << shift;
const top = (1_000_000 >> shift) + 1;

fn encodeResidue(x: u64) u64 {
    if (!fractional) return x;
    return @intCast(((@as(u128, x) << 64) + modulus - 1) / modulus);
}

fn reduceResidue(x: u64) u32 {
    return if (fractional) @intCast((@as(u128, x) * modulus) >> 64) else @intCast(x % modulus);
}

fn phaseIndex(x: u32) usize {
    return (x *% 330382100) >> 28;
}

const powersLow = blk: {
    @setEvalBranchQuota(10000);
    var a: [radix]u32 = undefined;
    var v: u64 = 1;
    for (&a) |*p| {
        p.* = @intCast(v);
        v = v * 31 % modulus;
    }
    break :blk a;
};
const powersHigh = blk: {
    @setEvalBranchQuota(20000);
    var a: [top]u64 = undefined;
    var v: u64 = 1;
    for (&a) |*p| {
        p.* = encodeResidue(v);
        v = v * (31 * @as(u64, powersLow[radix - 1]) % modulus) % modulus;
    }
    break :blk a;
};

fn radixPower(n: u32) u64 {
    return reduceResidue(powersHigh[n >> shift] *% powersLow[n & (radix - 1)]);
}

const Row = [64]u64;
fn offset(comptime column: usize, index: usize) usize {
    return if (paired) 32 * (column / 2) + 2 * index + column % 2 else column * 16 + index;
}
const lookup = blk: {
    @setEvalBranchQuota(5_000_000);
    var rows: [cutoff]Row = undefined;
    for (&rows, 1..) |*row, t| {
        const c = raw(@intCast(t));
        row.* = @splat(0);
        for (0..13) |p| {
            const i = phaseIndex(@intCast(p));
            row[offset(0, i)] = encodeResidue(c.u[p]);
            row[offset(1, i)] = encodeResidue(c.k[p]);
            row[offset(2, i)] = encodeResidue(c.slope[p]);
            row[offset(3, i)] = encodeResidue(c.constant[p]);
        }
        row[offset(0, 5)] = encodeResidue(c.a);
        row[offset(0, 15)] = ((@as(u64, 1) << 32) + t - 1) / t;
    }
    break :blk rows;
};

noinline fn initialRounds(n: u32, t: u32) u32 {
    var x: u64 = 0;
    var i: u32 = 1;
    while (i <= t) : (i += 1) x += (i + 1) * (i % 13);
    var a: u64 = 0;
    i = 1;
    while (i <= n) : (i += 1) {
        a = (31 * a + x) % modulus;
        x = x - (i + 2) * ((i + 1) % 13) + (i + 2) * (i % 13);
    }
    return @intCast(a);
}

noinline fn uncached(n: u32, t: u32) u32 {
    if (n < t) return initialRounds(n, t);
    const c = raw(t);
    const p = n % 13;
    const b = (n / t) % 13;
    const j = n % t;
    return @intCast((radixPower(n) * c.a + radixPower(j) * c.u[b] + j * c.slope[p] + c.constant[p] + c.k[b]) % modulus);
}

export fn ring(n: u32, t: u32) u32 {
    if (t > cutoff) return uncached(n, t);
    const row = &lookup[t - 1];
    const q: u32 = @intCast((row[offset(0, 15)] * n) >> 32);
    if (q == 0) return initialRounds(n, t);
    const j = n - q * t;
    const b = phaseIndex(q);
    const p = phaseIndex(n);
    const tail = row[offset(1, b)] +% row[offset(3, p)] +% row[offset(2, p)] *% j;
    const block = row[offset(0, b)] *% powersLow[j];
    return reduceResidue(tail +% block +% row[offset(0, 5)] *% radixPower(n));
}
