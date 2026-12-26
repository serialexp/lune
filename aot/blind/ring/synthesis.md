# Ring synthesis — 2026-12-26

A separate fresh Claude request with the original packet and three numbered
technical submissions (two Claude, one Grok), disassembly and reduced timings.
No identities, rankings, notes, operator or seed. This is **not** independent
evidence. All nine authorized requests consumed. The unchanged `1c5650e85d5e`
passed the same judge; five medians 2.270 [2.270,3.484] and 2.113 [2.074,2.232]
ns/call. `~/Projects/ring-v1-trial-runs/*-synthesis.json`, CPU 3, 16 AB/BA
pairs per comparator (old → synthesis, median paired ratio, synthesis wins):

| comparator | t=64 | t=16 |
| --- | --- | --- |
| Claude R2 | 2.543 → 2.230, .877, 14 | 2.387 → 2.045, .856, 16 |
| Grok R2 (non-blind) | 559.348 → 2.230, .00397, 16 | 448.125 → 2.045, .00459, 16 |
| Claude R1 | 3.172 → 2.230, .704, 15 | 2.994 → 2.064, .688, 15 |

Sibling busy medians 5.6%, 5.3%, 10.5%; peaks 15.8%, 35%, 50%. These are
throughput figures including the independent caller and output stores. The
synthesis beat R2 by 12.3% and 14.4% on paired medians, not on every pair.

## Exact residues via one-sided fractions

Keep [the five-term decomposition](round-1.md), but store coefficient v as
`ceil(v*2^64/M)`. For nonnegative multipliers summing to B, wrapping products
and sums introduce less than B units of **upward** error (zero when B=0).
If `B*M < 2^64`, scaling by M and taking the high half recovers the exact
residue, even at M−1. Here B ≤ `2*(M−1)+87+2`; the separate radix-1024
power calculation has B ≤ M−1. Signed factors or an unbounded dot product
would invalidate this argument. The listing has two MULX high halves, no
correction branch. It also changes table width, layout and power radix, so
this comparison does not attribute the whole difference to reduction.

The fast path covers `t<=88 && n>=t`, with 89 rows of 512 bytes, not R2's
128 lengths. Other inputs still take O(t) work. At 0x3bc0 plus 89 rows the
read-only layout reaches 60,864 bytes. Quotient rounding is safe since
`n*(t−1)<2^32` on this path. The same sparse phase index proof applies.
The larger-length fallback and coefficient preparation are not priced by
these two distributions. No global minimum, AOT speedup or JIT claim.
