fn term(a: f64, d: u32, b: u32, k: u32) f64 {
    return (if (k & 1 == 0) a else -a) / @as(f64, @floatFromInt(d * k + b));
}

fn bits(x: f64) u64 {
    return @bitCast(x);
}

/// Certify every vectorizable prefix, not a sample. In one positive normal
/// binade, representation differences count ulps. Probe adjacent bias parities
/// to distinguish translation from a halfway rounding requiring correction.
export fn certify(a: f64, d: u32, b: u32, limit: u32, out: *[256]u64) u32 {
    @setFloatMode(.strict);
    var sum = term(a, d, b, 0) + term(a, d, b, 1);
    const exponent = bits(sum) >> 52;
    if (exponent == 0 or exponent >= 2047) return 0xffffffff;
    const base = (exponent << 52) | (1 << 51);
    const bias: f64 = @bitCast(base);
    const next: f64 = @bitCast(base + 1);
    var count: u32 = 0;
    for (2..limit) |index| {
        const k: u32 = @intCast(index);
        const x = term(a, d, b, k);
        const before = bits(sum);
        sum += x;
        const translated = bits(bias + x);
        if (bits(sum) >> 52 != exponent or translated >> 52 != exponent) return 0xffffffff;
        const diff: i64 = @bitCast((bits(sum) -% before) -% (translated -% base));
        if (diff == 0) continue;
        if ((diff != 1 and diff != -1) or bits(next + x) != translated +% 1 +% @as(u64, @bitCast(diff))) return 0xffffffff;
        if (count == 256) return 0xffffffff;
        out[count] = (@as(u64, @bitCast(diff)) << 32) | k;
        count += 1;
    }
    return count;
}
