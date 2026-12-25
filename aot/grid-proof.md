# Certificate construction: exact parity and a one-sided filter

The [trial](blind/proof/synthesis.md) suggested the algorithms. This is a new
implementation, with a more restrictive, constant error bound. No entrant code
is linked. A is the [ordered solver](grid.zig), B the [exact parity scan](grid_parallel.zig),
C adds [block filtering](grid_filter.zig). All use the same validation, prefix,
bias, event cap and [emitter](grid_native.zig). Only **compiler** arithmetic is
filtered. Every emitted quotient is still an IEEE binary64 division.

## B: prove the range before dropping the sum

Write U = 2^(e−1075) for the spacing of the positive normal prefix binade
(exponent field e), z for its midpoint and R = 2^51 for its radius in U.
The signed increments Y(k) from rounding z + term(k) alternate in sign and
have nonincreasing absolute values: division and rounding are monotone and
round-to-even is symmetric about an even grid point. Check terms 2 and 3
first, requiring the rounded offsets to stay at least two units inside the
binade. The positive step bounds all magnitudes, so the negative probe is also
positive. Both z and z+U probes then round on the same uniform grid throughout.

For every prefix starting at term 2, the cumulative even-probe increments lie
between Y(2)+Y(3) and Y(2), by grouping adjacent terms in the two possible
ways. Add these endpoints to the initial prefix in grid units. Require both to
be at least 258 units from the edges. Inductively the literal sum differs by
at most one unit per correction, hence by at most 257 even on the rejecting
step. Its rounded result on the hypothetical uniform grid is still interior,
so it is also the true binary64 result. On either failed precheck, run A from
the start, preserving its first error rather than rejecting on a weaker fact.

Only an exact half step distinguishes the probes: their bit patterns differ
by 0 or 2 instead of 1. For an odd incoming prefix this yields delta −1 or +1
respectively, and the outgoing prefix is even. For an even prefix apply the
even increment. XOR suffices between ties. Replay flagged groups of 16 in
index order, flushing preceding parity first. Return the same budget error
before appending a 257th event. All spans start even; tails use scalar probes.

## C: error envelope independent of block length

Use e ≥ 128 and denominator m ≥ 2^17 times the stride d. Each of 32 lanes
covers a consecutive run, so its next denominator is m+d, not m+32d. All
integer steps and offsets are exact (the endpoint fits 31 bits). Let
u = 2^−53. With r the lane reciprocal, maintain |1−mr| ≤ 8u. Correctly
rounded division seeds within u. For the next denominator M, the true
residual h = 1−Mr satisfies |h| ≤ 2^−17 + (1+2^−17)8u < 1.001·2^−17.

- Compute H = RN(1−Mr) by FMA and T = RN(H + H²) by FMA. Then
  |H−h| ≤ u|h|, and |T−(h+h²)| < 3u·1.001·2^−17 by the triangle inequality.
- In exact arithmetic 1−Mr(1+h+h²) = h³. Substituting T adds less than
  .001u to the absolute residual. The final FMA RN(r+rT) adds less than
  1.001u after multiplication by M. Thus the next residual is bounded by
  (1.001³·4 + .001 + 1.001)u < 8u. This closes the induction, not just one
  update. Nonzero residuals are normal: r is near 1/m with m ≤ 2^31 and
  M is integral, so a nonzero difference from 1 is at least 2^−84.

Scale the numerator by 1/U, an exact power of two. For admitted plans the
numerator is at least the prefix and at most about 2^31 times the maximum
admitted term (use term 2 and its denominator). Thus scaled values are normal
and far below overflow; e ≥ 128 also keeps all original quotients normal.
Let P = 2^f, where f = min(32,49−floor(log2(RN(a/U/m_first)))). Require
f ≥ 14. Then X = aP/(Um) ≤ 2^50 for every lane, since the rounded first
value is below that power-of-two boundary after scaling. The desired value
is Q = RN(a/m)P/U, so |Q−X| ≤ uX.

The fused add rounds 2^52 + 3P/2 + 2 + (aP/U)r to a binary64 integer in
[2^52,2^53). Subtracting the constant gives an integer N with
|N−Q| ≤ 0.5 + (8u+u)·2^50 = 1.625 < 2. Each true rounding boundary is
(j+1/2)P. Adding 3P/2+2 rotates these to residue 2 modulo P. Reject the
**block** if any packed residue is in [0,4], inclusive. Otherwise Q and N
are strictly in the same rounding cell and the extra offset of 2 did not
cross a boundary. Bit f of the packed integer is the rounded parity (the
extra whole P in 3P/2 flips it once per lane, cancelling across each even
block). Sign does not affect parity. The low-word minima are exact because
f ≤ 32 and every high word is zero. No approximate result is committed on
uncertainty: B rechecks the whole span before the next block. No later tail
or rejected input relies on an approximate sum.

Worst case: one filter visit and one exact visit per term, plus constant
range checks and block setup. Fixed vectors, at most 256 events and no new
heap allocations. The driver’s 50M limit remains a domain/work cap, not a latency
promise. The original scalar proof remains the independent judge oracle.
