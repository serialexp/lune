# Sieve v1 — local reference, 2026-12-26

[Packet](TASK.md) · [ABI](sieve.h) · [Judge](judge.zig) · [Reference](reference/entry.zig)

The unchanged [script](../../../bench/sieve_int.lua) passes a fresh table
that never escapes; only the returned count reaches formatting. Measure the
whole count after argument parsing and clamping, before formatting. Integer
limits 2 through the default 4,000,000 include the board's 1,000,000. This
is a trial domain, not a claim about all inputs accepted by the script.
Anything outside it would require fallback before effects. A caller retaining
the table would be a different contract. [Round one](round-1.md) is sealed.

## Why this reference works

For r = floor(sqrt(n)), retain counts at x = 1..r and x = floor(n/i),
i = 1..r. Initially count odd numbers in [3,x]. Before odd prime p, the
survivors are earlier odd primes and numbers with no smaller prime factor.
At x = p the count exceeds the number of earlier odd primes iff p is prime.
For x >= p² subtract the survivors at floor(x/p) less the earlier primes:
these are exactly the cofactors >= p of products whose least prime factor
is p. Process x descending so the right side still has its previous value.
The quotient of a quotient is floor(n/(i*p)); once i*p exceeds r it is
in the low array. If both arrays represent r they are updated independently
from smaller arguments. Add back 2. No prime list or answer cache.

Binary64 represents every input exactly; non-squares here are at least
1/4001 away from the nearest integer after square root, and integral roots
are exact. The largest square is 2000²; even the denominator after the last
iteration is at most 2001 × 2000. Counts never exceed n. Two 2001-element
u32 arrays, no allocation. Space O(√N) for domain ceiling N, work bounded by
O(√n + ∑ odd primes p≤√n [min(√n,n/p²) + max(0,√n−p²+1)]), hence O(n^¾)
even summing over integers and splitting at n^¼. Object audit: leaf with
`vsqrtsd`, integer divisions and stack scratch; no undefined symbols.

## Independent checks and timing

The trusted oracle marks multiples from p² then prefix-sums a 16,000,004-byte
workspace once per process, O(N log log N) time and O(N) space. All validation
is outside timing. Cross-check tier 0 including 78,498 and 283,146 at the board
and maximum. Exercise every n=2..257, square neighbors, private draws, all
warmups and timed answers. The n=2 row includes appreciable clock overhead.
The mock workflow tests the exported prompt and missing-region rejection;
the sandbox checks bad symbols, wrong answers and changed FP controls.

Private `~/Projects/sieve-v1-trial-runs/`, CPU 3, `measure.mah` drives
`just --no-deps trial-score sieve-v1` after building the trusted tools.
Five fresh processes per block; same private seed, 13 samples per region,
eight calls per sample. Reference SHA-256 `99541f261d80…`, judge object
`7677bfe5bbc7…`. No alternative is ranked by these standalone scores.
Both blocks loaded: `operator` sibling busy 663/685 ticks; `repeat` 446/547.
Keep separately, not as isolated estimates. Compare future candidates in
alternating pairs. Median [min,max] of process medians, ns/call:

| Region | operator | repeat |
|---|---:|---:|
| n=2 | 15.00 [11.38,17.62] | 15.00 [15.00,17.50] |
| n=444446 | 16129.00 [16047.50,16320.50] | 15628.00 [15177.12,15740.75] |
| n=888890 | 26419.50 [25689.38,26958.00] | 25103.25 [24508.38,26653.75] |
| n=1333334 | 35119.50 [33328.75,35818.38] | 33571.62 [32979.38,35531.62] |
| n=1777778 | 43431.38 [42046.25,43844.62] | 41411.38 [40718.75,42379.38] |
| n=2222223 | 51140.75 [49164.62,52867.75] | 49128.25 [48063.75,49333.62] |
| n=2666667 | 57541.62 [56072.50,58718.75] | 55624.12 [55010.50,56409.38] |
| n=3111111 | 64723.75 [63018.12,65800.75] | 62115.12 [60477.00,63124.50] |
| n=3555555 | 70808.88 [69245.88,72549.62] | 68292.88 [67243.38,71924.75] |
| n=4000000 | 77875.88 [75091.88,79225.88] | 73234.62 [71854.62,75421.25] |
| n=1000000 | 29466.50 [27981.12,29526.50] | 27788.38 [26821.50,29261.00] |
| mixed | 45903.50 [43495.25,46395.62] | 41918.50 [41604.25,45350.00] |
| small | 354.50 [331.88,361.88] | 309.38 [306.88,375.62] |
| square | 31675.62 [30692.38,32850.25] | 29267.38 [29072.00,31175.88] |
