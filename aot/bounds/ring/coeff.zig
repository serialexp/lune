const modulus: u64 = 1_000_000_007;

const Raw = struct {
    a: u64,
    u: [13]u64,
    k: [13]u64,
    slope: [13]u64,
    constant: [13]u64,
};

// For 1 <= t <= 4096 and n = q*t + j >= t, p = n%13 and b = q%13, the checksum is
// 31^n*a + 31^j*u[b] + k[b] + j*slope[p] + constant[p] (mod modulus).
fn raw(t: u32) Raw {
    @setEvalBranchQuota(100_000);
    return RingCoeff.build(t);
}

const RingCoeff = struct {
    const period = 13;
    const prime: i64 = @intCast(modulus);
    const Series = [period]i64;
    const Affine = struct { slope: Series, offset: Series };

    fn residue(x: i64) i64 {
        return @mod(x, prime);
    }

    fn power(base: i64, exponent: u64) i64 {
        var x = base;
        var e = exponent;
        var y: i64 = 1;
        while (e != 0) : (e >>= 1) {
            if (e & 1 != 0) y = residue(y * x);
            x = residue(x * x);
        }
        return y;
    }

    fn inverse(x: i64) i64 {
        if (x == 0) unreachable;
        return power(x, modulus - 2);
    }

    const inv30 = inverse(30);
    const inv31 = inverse(31);

    // For x[p+1] = base*x[p] + force[p], a circuit from zero yields bias.
    // The periodic starting value solves x[0] = base^13*x[0] + bias.
    fn cycle(base: i64, force: Series) Series {
        var bias: i64 = 0;
        for (force) |f| bias = residue(base * bias + f);
        var x = residue(bias * inverse(residue(1 - power(base, period))));
        var result: Series = undefined;
        for (force, &result) |f, *value| {
            value.* = x;
            x = residue(base * x + f);
        }
        return result;
    }

    // H[n] = 30*C[n] + S[n], with S[n] the sum before write n. The frozen
    // operator solves H[n+1] = 31*(H[n] + delta[n]) using a difference of
    // affine potentials G(l,p) = (l+2)*g[p] + v[p], for the two streams
    // p = n%13 and p-t mod 13. The per-stream equations are
    // g[p+1] = 31*(g[p]+p), v[p+1] = 31*v[p]-g[p+1].
    const geometric: Affine = blk: {
        var force: Series = undefined;
        for (&force, 0..) |*f, p| f.* = 31 * @as(i64, @intCast(p));
        const g = cycle(31, force);
        for (&force, 0..) |*f, p| f.* = -g[(p + 1) % period];
        break :blk .{ .slope = g, .offset = cycle(31, force) };
    };

    // For the ordinary sum, center p at 6 and use base 1. Starting the
    // slope at 14 makes its mean zero, so both ordinary series close.
    const ordinary: Affine = blk: {
        var result: Affine = undefined;
        var s: i64 = 14;
        var v: i64 = 0;
        for (0..period) |p| {
            result.slope[p] = s;
            result.offset[p] = v;
            s += @as(i64, @intCast(p)) - 6;
            v -= s;
        }
        break :blk result;
    };

    fn at(series: Affine, l: i64, p: usize) i64 {
        return (l + 2) * series.slope[p] + series.offset[p];
    }

    fn unscale(x: i64) u64 {
        return @intCast(residue(residue(x) * inv30));
    }

    fn build(t: u32) Raw {
        const d = t % period;
        const length: i64 = t;
        const block_power = power(31, t);
        const mean = 3 * length * (length + 3);

        // At block q and offset j the geometric particular solution is
        // P_q(j) = G(j,q*d+j) - G(j,(q-1)*d+j), phases modulo 13. Its
        // endpoint changes affine weight by t when j resets to zero.
        // Thus H[q*t+j] = P_q(j) + 31^j*(t*h[q] + block_power^(q-1)*seed),
        // with periodic h satisfying h[q+1] = block_power*h[q] + g[(q+1)*d] - g[q*d].
        var force: Series = undefined;
        for (&force, 0..) |*f, b|
            f.* = geometric.slope[((b + 1) * d) % period] - geometric.slope[(b * d) % period];
        const h = cycle(block_power, force);

        // Match H[t] using the operator's transient (virtual D[0] = -2,
        // H[0] = S[1]+2, streams p=l and p=l+1). At n=t steady state
        // assumes slot zero is already 0, although it really contains 1.
        // Subtract 2 from H[t] to seed the steady recurrence. S[t] in the
        // steady formula below is also lower by 2, so C[t] is unchanged.
        // Write t removes the discrepancy, so both endpoints agree from t+1.
        const next = (d + 1) % period;
        const initial = mean + at(ordinary, length, next) - at(ordinary, 0, 1);
        const transient = residue(initial + 2 - at(geometric, 0, 0) + at(geometric, 0, 1));
        const corrected = residue(block_power * transient) + at(geometric, length, d) - at(geometric, length, next) - 2;
        const seed = corrected - at(geometric, 0, d) + at(geometric, 0, 0) - length * h[1];

        var result: Raw = undefined;
        // 31^j * block_power^(q-1) = 31^(n-t); absorb 31^-t into a.
        result.a = unscale(residue(seed) * power(inv31, t));
        for (0..period) |b| {
            result.u[b] = unscale(length * h[b]);
            // S[n] = mean + t*ordinary.slope[b*d] + the ordinary
            // affine potential difference, with the same phases as P_b(l).
            result.k[b] = unscale(-mean - length * ordinary.slope[(b * d) % period]);
        }
        for (0..period) |p| {
            const prev = (p + period - d) % period;
            const ds = (geometric.slope[p] - geometric.slope[prev]) - (ordinary.slope[p] - ordinary.slope[prev]);
            const dv = (geometric.offset[p] - geometric.offset[prev]) - (ordinary.offset[p] - ordinary.offset[prev]);
            result.slope[p] = unscale(ds);
            result.constant[p] = unscale(2 * ds + dv);
        }
        return result;
    }
};
