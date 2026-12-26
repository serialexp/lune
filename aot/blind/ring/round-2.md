# Loop ring — private revisions, 2026-12-26

[First attempts](round-1.md). One new request per provider. No attempts
repeated. Same judge object, private seed, CPU 3, toolchain and two distributions.
Five rotating process medians, ns per complete call [min,max]:

| Revision | t=64 | t=16 |
| --- | ---: | ---: |
| Claude `0e831a8d29d7` | 3.797 [2.625,4.109] | 3.131 [2.445,3.777] |
| Grok `885ae38e44a8` | 573.93 [563.71,585.16] | 461.00 [455.99,682.12] |

Antigravity failed Zig compilation (`comptime` in an already comptime scope).
Codex failed response validation. No repair or third request. Grok passed the
technical contract but again referred to project rules, so retain separately
as a non-blind comparator, not evidence of independent discovery. It sums
geometric contributions per position, uses 13-phase prefix tables and needs
O(t + log n) work. Its 0x8d0-byte stack frame and u64 intermediates fit: even
4096 weighted reduced contributions sum to less than 2^54.

## Paired comparison

The five-run summaries alone suggest a regression. In `claude-revision.json`,
16 alternating pairs instead favor R2 in 14/16 at each length. Median R1 → R2:
**3.229 → 2.582** and **3.023 → 2.387** ns/call. Paired ratios .797 and .787,
ranges .489–1.278 and .450–1.346. Sibling busy median 10.3%, max 81.8%.
Use direct comparisons; the five-run blocks are not matched. No other entrant
had a valid predecessor.

R2 doubles each row to 256 bytes, precomputing quotient-phase and n-phase
coefficients through length 128 rather than 256. Lengths 129–256 now pay
for runtime construction. The multiply by 330382100 is a rounded-up 2^32/13;
over 1M inputs the excess is at most 307693 in the 32-bit fraction, below
the nearest nonzero distance 2^28/13 to a bucket edge. The 13 residues have
distinct upper nibbles and none maps to 15. Scaled coefficients allow a single
Montgomery reduction of the full sum: below 2^90, high limb below M, so the
subtraction needs at most one correction. The listing uses multiply-high and
carry, no wide division helper or imports. No single-change attribution.

All three technically accepted submissions were sealed in neutral order for
separate synthesis, without notes, identities, ranking, operator or private inputs.
