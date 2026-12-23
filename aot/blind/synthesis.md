# Codec v1 — Claude synthesis, 2026-12-23

One fresh Claude Opus 5.6 session received the packet, all seven accepted
sources from rounds one and two, object disassemblies and timing summaries.
The inputs used numeric labels, no identities, rankings, judge source or seed.
No tools, retries or repairs. This is a synthesis result, not a blind entrant.

The returned `entry.S` (`6e1e5516e6ab`) passed the unchanged judge. The private
archive `~/Projects/codec-trial-runs/synthesis-claude-01/` holds the exact
prompt, candidate manifest, response, source, checks and raw paired reports.

## Does combining the ideas help?

Ryzen 9 9900X, logical CPU 3, GCC 13.3.0, x86-64-v3, original cohort seed.
Each row compares one provider's latest accepted source against the same
synthesis. Each cell is old → synthesis, thread CPU ns per call, median of
16 process medians (13 samples, alternating order). Callable sums separate
encode and decode medians. No samples excluded.

| Paired source | 50k callable | 50k round | 1M callable | 1M round | Synthesis faster, 1M round |
| --- | ---: | ---: | ---: | ---: | ---: |
| Codex R2 | 1.579 → 1.576 | 1.382 → 1.181 | 1.615 → 1.606 | 1.430 → 1.203 | 15/16 |
| Antigravity R2 | 1.574 → 1.567 | 1.599 → 1.175 | 1.633 → 1.666 | 1.701 → 1.246 | 13/16 |
| Grok R1 | 1.630 → 1.573 | 1.778 → 1.179 | 1.645 → 1.732 | 1.851 → 1.326 | 12/16 |
| Claude R2 | 1.981 → 1.578 | 1.617 → 1.182 | 2.037 → 1.682 | 1.663 → 1.272 | 13/16 |

The round trip improved against every comparator, but the callable codec did
not consistently beat the fastest entries. Sibling activity varied across
blocks; use within-row comparisons. Against Codex R2 the median paired time
ratio was 0.854 at 1M. This is not a bound or a causal test of one change.

## What changed

The assembly keeps Codex R2's 8+32-byte payload split and register comparison.
The two callable hot paths fit in 63 and 61 bytes respectively. The successful
round trip takes 34 instructions including `ret` (146 bytes), versus 37 for
Codex R2. The new checksum uses two memory-source multiplies to obtain the
remainder directly; both constants share the mask's cache line. This trades
some instruction work for loads. Timing alone does not isolate that trade.

For a 32-bit word `x`, let `B = 2^64`, `p = 1000000007`, `M = 18446743945`.
The first multiply keeps `t = (x*M) mod B`; the second takes `floor(t*p/B)`.
Since `M*p = B + 417655999` and `x*417655999 < B`, this equals
`x - floor(x*M/B)*p`. It lies in `[0,p)` because `0 <= t < B`, so it is the
exact remainder. The prior checksum is also below `p`; one conditional
subtraction therefore suffices. This establishes arithmetic correctness,
not instruction-count optimality.
