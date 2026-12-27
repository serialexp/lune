# Sieve v2 — separate synthesis, 2026-12-27

[Protocol](README.md#separate-synthesis) · [round one](round-1.md) · [round two](round-2.md)

**No improvement over Codex round one.** Keep `8fe5d08c3a92` as the
reference, not a second independent vote for the same implementation.
The synthesis submission `a88d9562705b` differs only by deleted comments.
All five builds matched the original disassembly and section listing.
No algorithmic change, so there is no new component to credit or isolate.

`f18aba78`, one `just --no-deps trial-synthesize sieve-v2`, fresh Claude
Code 2.1.354 (`claude-opus-5-5`), 08:00:11–08:09:42 UTC. 21 lab calls,
final check ran. The archived 237,492-byte prompt (`13252ac31519`) matched
preflight: original packet and five numbered sources, listings and timing
summaries. No identities, rejected entries, notes, ranking or private inputs.
The researcher reports a slower 16-bit-lane experiment; that probe is not
an independently measured submission. No retries or changes to the source.

The [original audit](round-1.md#codex-source-audit) applies: immutable
64-integer block index and adaptive AVX2 strikes, 1,447 text bytes and
65,524 allocated non-code bytes including unwind. The separate segmented
oracle matched **all 3,999,999 inputs**. Same seed, judge, CPU 3 and caller
as before. Five process medians, each from 13 timed batches of eight calls.

| Region | Synthesis ns/call, median [min,max] |
|---|---:|
| n=2 | 11.25 [11.25,17.50] |
| n=444446 | 16.25 [16.25,22.50] |
| n=888890 | 16.25 [16.25,23.75] |
| n=1333334 | 18.75 [17.50,26.25] |
| n=1777778 | 18.75 [17.50,26.25] |
| n=2222223 | 15.00 [13.75,20.12] |
| n=2666667 | 13.75 [13.75,21.25] |
| n=3111111 | 21.38 [21.25,30.00] |
| n=3555555 | 22.50 [21.25,30.00] |
| n=4000000 | 12.50 [11.25,17.50] |
| n=1000000 | 11.25 [11.25,17.50] |
| mixed | 17.50 [16.25,23.88] |
| small | 11.25 [11.25,17.62] |
| square | 17.50 [16.38,25.12] |
## Paired checks

Each block has 16 alternating pairs; A opens with synthesis, B with the
peer. Times are synthesis / peer in ns/call. Ratios are median [min,max]
of **peer time divided by synthesis time** within each pair. No pooling.

### Codex R1 — same-code control (median sibling busy 0% / 0%)

| Region | A times | A ratio | B times | B ratio |
|---|---:|---:|---:|---:|
| n=2 | 11.25 / 11.25 | 1.000 [0.750,1.000] | 11.25 / 11.25 | 1.000 [1.000,1.333] |
| n=444446 | 16.25 / 16.25 | 1.000 [0.765,1.000] | 16.25 / 16.25 | 1.000 [0.722,1.315] |
| n=888890 | 16.25 / 16.25 | 1.000 [1.000,1.008] | 16.25 / 16.25 | 1.000 [0.765,1.000] |
| n=1333334 | 17.56 / 17.50 | 1.000 [0.933,1.071] | 17.50 / 18.19 | 1.000 [0.829,1.071] |
| n=1777778 | 17.62 / 17.50 | 1.000 [0.933,1.007] | 17.50 / 17.62 | 1.000 [0.819,1.064] |
| n=2222223 | 13.75 / 13.75 | 1.000 [0.917,1.009] | 13.75 / 13.75 | 1.000 [0.786,1.009] |
| n=2666667 | 13.75 / 13.75 | 1.000 [0.917,1.000] | 13.75 / 13.75 | 1.000 [0.733,1.009] |
| n=3111111 | 21.25 / 21.25 | 1.000 [0.994,1.006] | 21.25 / 21.31 | 1.000 [0.810,1.059] |
| n=3555555 | 21.25 / 21.25 | 1.000 [0.944,1.006] | 21.31 / 21.31 | 1.000 [0.736,1.053] |
| n=4000000 | 11.25 / 11.25 | 1.000 [0.900,1.011] | 11.31 / 11.25 | 1.000 [0.600,1.111] |
| n=1000000 | 11.25 / 11.25 | 1.000 [0.900,1.444] | 11.38 / 11.25 | 0.989 [0.643,1.011] |
| mixed | 16.25 / 16.25 | 1.000 [1.000,1.008] | 16.25 / 16.25 | 1.000 [0.765,1.069] |
| small | 11.25 / 11.25 | 1.000 [1.000,1.000] | 11.25 / 11.25 | 1.000 [0.750,1.000] |
| square | 17.50 / 17.50 | 1.000 [0.929,1.069] | 17.50 / 17.50 | 1.000 [0.778,1.069] |

### Claude R2 (0% / 0%)

| Region | A times | A ratio | B times | B ratio |
|---|---:|---:|---:|---:|
| n=2 | 11.25 / 11.25 | 1.000 [0.687,1.556] | 11.25 / 11.25 | 1.000 [1.000,1.111] |
| n=444446 | 16.25 / 22.50 | 1.385 [0.947,2.077] | 16.38 / 22.56 | 1.383 [1.059,1.538] |
| n=888890 | 16.25 / 22.50 | 1.385 [1.059,2.077] | 16.25 / 22.50 | 1.385 [1.125,1.450] |
| n=1333334 | 17.50 / 22.50 | 1.281 [0.900,1.936] | 18.19 / 22.50 | 1.277 [1.000,1.600] |
| n=1777778 | 17.50 / 22.50 | 1.286 [0.947,1.929] | 18.75 / 22.50 | 1.270 [1.000,1.355] |
| n=2222223 | 13.75 / 22.50 | 1.636 [1.118,2.464] | 13.88 / 22.50 | 1.622 [1.200,1.727] |
| n=2666667 | 13.75 / 22.50 | 1.636 [1.118,2.464] | 13.88 / 22.50 | 1.622 [1.207,2.171] |
| n=3111111 | 21.25 / 22.50 | 1.059 [0.818,1.588] | 21.38 / 22.50 | 1.059 [0.945,1.176] |
| n=3555555 | 21.25 / 22.50 | 1.059 [0.783,1.588] | 21.38 / 22.50 | 1.059 [0.905,1.176] |
| n=4000000 | 11.25 / 22.50 | 1.950 [1.286,2.967] | 11.25 / 22.50 | 2.000 [1.488,2.011] |
| n=1000000 | 11.25 / 22.50 | 2.000 [1.385,2.967] | 11.31 / 22.50 | 2.000 [1.496,2.111] |
| mixed | 16.25 / 22.50 | 1.385 [0.947,2.085] | 16.31 / 22.50 | 1.385 [1.124,1.462] |
| small | 11.25 / 11.25 | 1.000 [0.744,1.556] | 11.25 / 11.25 | 1.000 [0.833,1.111] |
| square | 17.50 / 22.50 | 1.286 [0.947,1.936] | 17.50 / 22.50 | 1.286 [1.056,1.357] |

### Antigravity R2 (60% / 0%)

| Region | A times | A ratio | B times | B ratio |
|---|---:|---:|---:|---:|
| n=2 | 11.25 / 11.38 | 1.000 [0.600,1.667] | 11.25 / 11.25 | 1.000 [1.000,1.000] |
| n=444446 | 17.50 / 43.88 | 2.690 [1.939,3.977] | 16.25 / 42.62 | 2.623 [2.436,3.777] |
| n=888890 | 17.50 / 45.12 | 2.733 [1.994,4.162] | 16.25 / 43.88 | 2.700 [2.603,2.700] |
| n=1333334 | 18.75 / 47.62 | 2.540 [1.896,3.873] | 18.19 / 46.38 | 2.517 [2.061,2.650] |
| n=1777778 | 18.75 / 47.62 | 2.540 [1.990,3.873] | 17.62 / 46.38 | 2.569 [2.407,2.650] |
| n=2222223 | 15.00 / 18.81 | 1.250 [0.882,1.925] | 13.75 / 18.19 | 1.282 [1.175,1.373] |
| n=2666667 | 15.00 / 18.75 | 1.250 [0.877,2.000] | 13.75 / 18.19 | 1.277 [1.167,1.373] |
| n=3111111 | 22.50 / 48.88 | 2.172 [1.622,3.228] | 21.38 / 47.62 | 2.182 [2.061,3.105] |
| n=3555555 | 22.50 / 50.12 | 2.172 [1.564,3.283] | 21.38 / 48.19 | 2.235 [2.117,2.300] |
| n=4000000 | 12.50 / 13.75 | 1.100 [0.733,1.710] | 11.25 / 13.75 | 1.222 [1.100,1.222] |
| n=1000000 | 12.50 / 45.12 | 3.605 [2.407,5.610] | 11.31 / 43.88 | 3.857 [3.410,5.505] |
| mixed | 17.50 / 27.50 | 1.571 [1.055,2.221] | 16.25 / 26.25 | 1.615 [1.507,2.008] |
| small | 11.38 / 11.94 | 1.000 [0.600,1.667] | 11.25 / 11.25 | 1.000 [1.000,1.333] |
| square | 17.62 / 32.62 | 1.858 [1.286,2.864] | 17.50 / 31.94 | 1.818 [1.255,2.579] |

The mixed control is 16.25 ns on each side in both orders. The other
comparisons reflect the existing implementation, not a synthesis gain.
Absolute optimality is unknown. Next: challenge the native reference and
bound the work under the same domain, memory, ISA and calling contract
before considering compiler transfer.

Private evidence: `~/Projects/sieve-v2-trial-runs/`, `synthesis-inputs.json`,
`check-synthesis.mah sent`, `verify.mah synthesis`, and `synthesis/` with
`score.mah`, `pairs.mah`, prompt, response, decision and raw measurements.
