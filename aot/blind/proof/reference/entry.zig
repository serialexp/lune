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
    // Each prefix moves by at most 16 * (largest magnitude + one ulp).
    // Stay far enough from both binade edges, otherwise take one literal step.
    const V = @Vector(4, f64);
    const U = @Vector(4, u64);
    const lo: f64 = @bitCast(exponent << 52);
    const hi: f64 = @bitCast((exponent + 1) << 52);
    const ulp = next - bias;
    var k: u32 = 2;
    while (k < limit) {
        if (limit - k >= 16 and exponent < 2046) {
            const margin = 32 * @max(ulp, @abs(term(a, d, b, k)));
            if (@min(sum - lo, hi - sum) > margin and bias - lo > margin) {
                const signs: V = if (k & 1 == 0) .{ a, -a, a, -a } else .{ -a, a, -a, a };
                var changes: U = @splat(0);
                var ties: U = @splat(0);
                inline for (0..4) |group| {
                    const first = (k + @as(u32, 4 * group)) * d + b;
                    const den: @Vector(4, u32) = .{ first, first + d, first + 2 * d, first + 3 * d };
                    const terms = signs / @as(V, @floatFromInt(den));
                    const even: U = @bitCast(@as(V, @splat(bias)) + terms);
                    const odd: U = @bitCast(@as(V, @splat(next)) + terms);
                    ties |= odd ^ (even +% @as(U, @splat(1)));
                    changes +%= even -% @as(U, @splat(base));
                }
                if (@reduce(.Or, ties) == 0) {
                    const total = changes[0] +% changes[1] +% changes[2] +% changes[3];
                    sum = @bitCast(bits(sum) +% total);
                    k += 16;
                    continue;
                }
            }
        }
        defer k += 1;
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
