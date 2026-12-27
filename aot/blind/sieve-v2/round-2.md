# Sieve v2 — private revisions, 2026-12-27

[Packet](TASK.md) · [protocol](README.md#private-revisions) · [round one](round-1.md)

`0b8607f4`, `just --no-deps trial-revise sieve-v2 PROVIDER` once each for
Claude, Codex and Antigravity. Grok excluded by Bart. No synthesis. Each
archived prompt matched the original packet plus the preflight digest of
only that entrant's feedback. Fresh labs loaded the original verified entry
without any probe or success receipt. No outside context observed.

| Route | Time | Checks | Original → revision | Text B | Constants + unwind B | Decision |
|---|---:|---:|---|---:|---:|---|
| Claude 2.1.354 | 8m28s | 45 | `873da66273d8` → `b764904efd7a` | 1,222 | 65,234 + 96 = 65,330 | Valid, gain unresolved |
| Codex 0.172.0 | 29m08s | 75 | `8fe5d08c3a92` → `ed91db977592` | 1,483 | 65,516 + 64 = 65,580 | Over by 44 B; retain original |
| Antigravity 1.6.4 ACP | 28m53s | 50 | `82a237b078f9` → `718c0ebd9453` | 2,196 | 64,464 + 184 = 64,648 | Valid, improved in 12 regions |

All final checks ran. The independent segmented probe returned zero for
all three unchanged sources over 2..4,000,000 inclusive. Each produced five
identical object listings and section layouts under the original judge.
Only `sieve` exported, x86-64-v3, no external dependencies, allocation or
mutable data; bounded stack well below 64 KiB. Antigravity's 50 calls matched
50 permission grants and hook receipts. No source repairs.

## Review

- Claude kept the survivor index. Shifting each u32 vector lane by 16 before
  extracting paired offsets preserves both indices. Bitcasting the masked
  vector to u256 before popcount changes lowering to four scalar POPCNTs per
  count, with no new table or range requirement. Text shrank by 32 bytes.
- Codex packs the anchor into the top two bits of eight bytes and uses PEXT
  to recover it. A 64-byte decoder chooses shorter strike lists for partial
  blocks. The constants alone fit, but the allocated `.eh_frame` pushes the
  object over the cap under the same accounting used in round one. Five
  rotating judge runs generated the audit evidence; their timings are
  quarantined. No revision score in **any of the 14 regions**, no paired
  promotion and no third attempt.
- Antigravity replaced Lehmer counting with immutable checkpoints. Through
  4,096 it uses an odd-indexed prefix table. Above that, each 32-byte group
  holds 75 three-bit counts of primes in consecutive 30-integer blocks plus
  a 19-bit prefix. The last group index is 1,775 of 1,776. At most seven
  primes occupy a block because the eight candidate residues cover all
  residues mod 7. Up to four candidates remain between n and the closer
  checkpoint. AVX2 tests divisibility by 48 primes from 7 through 233. Above
  the trial cutoff a scalar or four-lane base-2 Euler–Jacobi test uses a
  compile-time exception table for surviving composites. This is a domain
  index, not recognition of timed cases. The largest query only needs the
  forward portion of the last block. All runtime indexing is bounded and
  no trial builds or caches tables across calls.

## Own-baseline pairs

CPU 3, original seed, judge, eight-call batches and 13 timed samples per
region. Five standalone process medians, rotating order; each block below
has 16 alternating pairs. A starts with the original, B with the revision.
Times in ns/whole call; ratios are median [min,max] of pairwise original /
revision, not ratios of medians. No pooling between blocks or regions.

### Claude — first blocks, median sibling busy 86% / 22.5%

| Region | Revision standalone [min,max] | A old → new | A ratio | B old → new | B ratio |
|---|---:|---:|---:|---:|---:|
| n=2 | 11.25 [11.25,11.38] | 17.50 → 16.25 | 1.036 [0.750,1.556] | 11.25 → 11.31 | 1.000 [0.500,1.344] |
| n=444446 | 22.62 [22.50,23.75] | 33.75 → 31.38 | 1.022 [0.830,1.492] | 23.75 → 22.62 | 1.028 [0.653,1.442] |
| n=888890 | 22.62 [22.50,22.62] | 32.62 → 32.50 | 1.017 [0.792,1.500] | 23.75 → 22.56 | 1.053 [0.728,1.387] |
| n=1333334 | 22.62 [22.50,22.62] | 32.56 → 31.31 | 1.021 [0.788,1.584] | 23.19 → 22.50 | 1.002 [0.690,1.444] |
| n=1777778 | 22.62 [22.62,23.75] | 33.75 → 31.25 | 1.040 [0.792,1.532] | 23.75 → 22.62 | 1.050 [0.653,1.442] |
| n=2222223 | 22.62 [22.62,23.75] | 32.56 → 32.00 | 1.002 [0.701,1.479] | 23.75 → 22.62 | 1.050 [0.728,1.442] |
| n=2666667 | 22.62 [22.62,23.75] | 32.62 → 32.56 | 1.004 [0.679,1.479] | 23.75 → 22.62 | 1.050 [0.653,1.492] |
| n=3111111 | 22.62 [22.50,23.75] | 32.62 → 32.56 | 1.036 [0.676,1.474] | 23.75 → 22.62 | 1.050 [0.679,1.387] |
| n=3555555 | 22.50 [22.50,23.75] | 32.62 → 32.56 | 1.055 [0.728,1.474] | 23.75 → 22.62 | 1.028 [0.724,1.387] |
| n=4000000 | 22.62 [22.50,22.62] | 32.56 → 31.94 | 1.042 [0.757,1.479] | 23.75 → 22.50 | 1.000 [0.676,1.333] |
| n=1000000 | 22.62 [22.50,22.62] | 33.88 → 32.50 | 1.042 [0.731,1.479] | 23.75 → 22.62 | 1.052 [0.728,1.436] |
| mixed | 22.50 [22.50,23.75] | 33.19 → 30.69 | 1.051 [0.679,1.526] | 23.75 → 22.56 | 1.050 [0.655,1.381] |
| small | 11.38 [11.25,11.38] | 16.25 → 17.50 | 0.996 [0.600,1.667] | 11.25 → 11.31 | 0.995 [0.643,1.333] |
| square | 22.50 [22.50,22.62] | 32.62 → 30.75 | 1.044 [0.679,1.532] | 23.75 → 22.62 | 1.028 [0.693,1.442] |

### Claude — separate repeat, median sibling busy 0% / 0%

| Region | Revision standalone [min,max] | A old → new | A ratio | B old → new | B ratio |
|---|---:|---:|---:|---:|---:|
| n=2 | 11.25 [11.25,11.38] | 11.25 → 11.25 | 1.000 [0.600,1.444] | 11.25 → 11.25 | 1.000 [0.750,1.456] |
| n=444446 | 22.62 [22.50,23.75] | 22.62 → 22.50 | 1.006 [0.690,1.444] | 23.19 → 22.50 | 1.028 [0.896,1.450] |
| n=888890 | 22.62 [22.50,22.62] | 22.62 → 22.50 | 1.000 [0.696,1.500] | 22.50 → 22.50 | 1.000 [0.747,1.339] |
| n=1333334 | 22.62 [22.50,22.62] | 22.50 → 22.50 | 1.000 [0.667,1.331] | 22.50 → 22.50 | 1.000 [0.779,1.061] |
| n=1777778 | 22.62 [22.62,23.75] | 22.62 → 22.50 | 1.006 [0.704,1.056] | 22.50 → 22.50 | 1.000 [0.747,1.056] |
| n=2222223 | 22.62 [22.62,23.75] | 23.19 → 22.50 | 1.006 [0.655,1.506] | 22.62 → 22.50 | 1.006 [0.717,1.056] |
| n=2666667 | 22.62 [22.62,23.75] | 22.62 → 22.50 | 1.003 [0.644,1.444] | 22.62 → 22.50 | 1.006 [0.670,1.056] |
| n=3111111 | 22.62 [22.50,23.75] | 22.62 → 22.50 | 1.006 [0.655,1.394] | 22.56 → 22.50 | 1.000 [0.814,1.339] |
| n=3555555 | 22.50 [22.50,23.75] | 22.50 → 22.50 | 1.000 [0.644,1.450] | 22.50 → 22.50 | 1.000 [0.720,1.339] |
| n=4000000 | 22.62 [22.50,22.62] | 22.50 → 22.50 | 1.000 [0.641,1.053] | 22.50 → 22.50 | 1.000 [0.690,1.053] |
| n=1000000 | 22.62 [22.50,22.62] | 22.62 → 22.50 | 1.006 [0.724,1.118] | 22.62 → 22.50 | 1.003 [0.717,1.111] |
| mixed | 22.50 [22.50,23.75] | 22.62 → 22.50 | 1.006 [0.670,1.111] | 22.62 → 22.50 | 1.006 [0.693,1.056] |
| small | 11.38 [11.25,11.38] | 11.25 → 11.25 | 1.000 [0.638,1.111] | 11.25 → 11.25 | 1.000 [0.750,1.111] |
| square | 22.50 [22.50,22.62] | 22.62 → 22.50 | 1.006 [0.693,1.056] | 22.62 → 22.50 | 1.006 [0.942,1.056] |

### Antigravity — median sibling busy 20% / 20%

| Region | Revision standalone [min,max] | A old → new | A ratio | B old → new | B ratio |
|---|---:|---:|---:|---:|---:|
| n=2 | 11.25 [11.25,13.75] | 11.25 → 11.25 | 1.000 [0.750,1.456] | 11.25 → 11.25 | 1.000 [0.695,1.111] |
| n=444446 | 43.88 [42.62,61.38] | 95.19 → 42.62 | 2.232 [1.519,3.584] | 95.12 → 43.19 | 2.190 [1.433,2.261] |
| n=888890 | 43.88 [42.62,62.62] | 122.75 → 43.88 | 2.798 [1.906,4.494] | 121.50 → 43.88 | 2.769 [1.815,2.826] |
| n=1333334 | 47.50 [45.12,66.38] | 142.75 → 46.38 | 3.078 [2.173,5.065] | 142.75 → 46.38 | 3.069 [2.073,3.105] |
| n=1777778 | 46.38 [45.12,62.62] | 165.25 → 46.38 | 3.565 [2.454,5.849] | 164.12 → 46.38 | 3.539 [2.401,3.593] |
| n=2222223 | 18.75 [17.50,22.62] | 179.12 → 18.75 | 9.583 [7.450,15.893] | 179.12 → 18.75 | 9.553 [6.514,12.827] |
| n=2666667 | 18.75 [17.50,22.62] | 199.75 → 18.75 | 10.687 [7.965,17.901] | 199.75 → 18.75 | 10.687 [7.253,11.440] |
| n=3111111 | 47.62 [46.38,65.12] | 211.06 → 47.62 | 4.438 [3.169,6.493] | 211.62 → 47.62 | 4.444 [3.018,4.496] |
| n=3555555 | 48.75 [47.62,66.38] | 220.38 → 48.88 | 4.528 [3.240,7.021] | 220.44 → 48.88 | 4.515 [3.089,4.627] |
| n=4000000 | 12.62 [12.62,17.50] | 233.50 → 13.75 | 16.982 [12.420,27.318] | 234.12 → 13.75 | 16.986 [11.018,18.545] |
| n=1000000 | 45.12 [43.75,63.88] | 123.31 → 43.88 | 2.798 [1.960,4.681] | 124.00 → 43.88 | 2.798 [1.834,3.282] |
| mixed | 26.38 [26.25,32.62] | 157.75 → 26.38 | 5.983 [4.819,10.400] | 158.44 → 26.38 | 5.981 [4.355,8.205] |
| small | 11.25 [11.25,13.88] | 11.25 → 11.25 | 1.000 [0.750,1.344] | 11.25 → 11.25 | 1.000 [0.600,1.333] |
| square | 32.62 [31.38,43.88] | 117.75 → 32.50 | 3.623 [2.681,6.212] | 119.00 → 32.62 | 3.646 [2.479,4.738] |

Claude's 1.051× / 1.050× mixed result under contention fell to 1.006×
in both repeat blocks, with spreads crossing parity. The standalone column
is repeated for context, not another measurement. No clear throughput gain.
Antigravity improved in both orders across the ten fixed limits above 2,
mixed and square. It tied on n=2 and small. Its 17× result at 4M is not
representative of the mixed 5.98× gain.

## Latest valid entries against Codex round one

A starts with Codex, B with its peer. Each cell gives Codex / peer times;
ratios are **peer time divided by Codex time**. Same 16-pair protocol.

### Claude (median sibling busy 82% / 0%)

| Region | A times | A ratio | B times | B ratio |
|---|---:|---:|---:|---:|
| n=2 | 15.00 / 13.75 | 1.000 [0.600,1.567] | 11.25 / 11.25 | 1.000 [0.900,1.111] |
| n=444446 | 21.31 / 28.19 | 1.357 [1.056,1.793] | 17.50 / 23.75 | 1.357 [1.293,1.534] |
| n=888890 | 20.62 / 26.88 | 1.357 [0.945,1.793] | 17.50 / 23.75 | 1.357 [1.293,1.462] |
| n=1333334 | 22.56 / 26.38 | 1.267 [0.995,1.722] | 18.75 / 22.62 | 1.207 [1.199,1.340] |
| n=1777778 | 22.56 / 26.88 | 1.267 [1.050,1.607] | 18.75 / 23.75 | 1.267 [1.200,1.273] |
| n=2222223 | 18.12 / 26.38 | 1.583 [1.050,2.167] | 15.00 / 23.75 | 1.583 [1.508,1.727] |
| n=2666667 | 18.12 / 26.94 | 1.583 [1.186,2.167] | 15.00 / 23.75 | 1.583 [1.508,1.727] |
| n=3111111 | 27.00 / 26.94 | 1.056 [0.823,1.506] | 22.50 / 23.75 | 1.056 [1.000,1.167] |
| n=3555555 | 26.38 / 26.94 | 1.066 [0.760,1.444] | 22.50 / 23.19 | 1.053 [1.000,1.182] |
| n=4000000 | 16.25 / 26.38 | 1.828 [1.462,2.400] | 12.50 / 22.62 | 1.855 [1.800,2.000] |
| n=1000000 | 16.25 / 27.50 | 1.900 [1.462,2.510] | 12.50 / 23.75 | 1.900 [1.810,2.222] |
| mixed | 21.25 / 26.94 | 1.357 [1.000,1.864] | 17.50 / 23.75 | 1.357 [1.293,1.450] |
| small | 15.00 / 13.75 | 1.041 [0.833,1.456] | 11.25 / 11.38 | 1.011 [0.910,1.111] |
| square | 22.50 / 27.00 | 1.348 [0.945,1.922] | 17.50 / 23.75 | 1.357 [1.267,1.357] |

### Antigravity (median sibling busy 0% / 0%)

| Region | A times | A ratio | B times | B ratio |
|---|---:|---:|---:|---:|
| n=2 | 11.25 / 11.25 | 1.000 [0.687,1.000] | 11.25 / 11.25 | 1.000 [1.000,1.000] |
| n=444446 | 16.25 / 42.62 | 2.623 [2.436,2.923] | 16.31 / 42.62 | 2.613 [2.436,2.769] |
| n=888890 | 16.25 / 43.88 | 2.692 [2.500,2.931] | 16.25 / 43.88 | 2.700 [2.436,2.777] |
| n=1333334 | 17.62 / 46.38 | 2.631 [2.407,2.844] | 18.75 / 46.38 | 2.473 [2.457,2.721] |
| n=1777778 | 17.62 / 46.38 | 2.628 [2.467,2.864] | 18.19 / 46.38 | 2.549 [2.407,2.702] |
| n=2222223 | 13.75 / 18.75 | 1.351 [1.250,1.455] | 13.75 / 18.75 | 1.364 [1.175,1.364] |
| n=2666667 | 13.81 / 18.19 | 1.317 [1.167,1.818] | 13.75 / 18.19 | 1.323 [1.261,1.364] |
| n=3111111 | 21.38 / 47.62 | 2.228 [2.117,2.418] | 21.38 / 47.62 | 2.228 [2.111,2.287] |
| n=3555555 | 21.31 / 48.81 | 2.261 [2.167,2.462] | 21.25 / 48.88 | 2.264 [2.167,2.359] |
| n=4000000 | 11.38 / 13.75 | 1.209 [1.100,1.222] | 11.25 / 13.75 | 1.222 [1.100,1.222] |
| n=1000000 | 11.31 / 43.88 | 3.894 [3.500,4.187] | 11.25 / 43.88 | 3.900 [3.500,5.210] |
| mixed | 16.38 / 26.38 | 1.611 [1.294,1.692] | 16.25 / 26.25 | 1.615 [1.500,1.623] |
| small | 11.25 / 11.25 | 1.000 [0.750,1.000] | 11.25 / 11.25 | 1.000 [0.750,1.000] |
| square | 17.50 / 32.50 | 1.857 [1.773,2.007] | 17.50 / 32.50 | 1.857 [1.793,1.936] |

Codex round one retains the mixed lead in both orders. No separation at
n=2 or small. Do not infer a global minimum or a compiler result.

Private archive: `~/Projects/sieve-v2-trial-runs/`, `preflight.mah`,
`verify2.mah`, `round2.mah`, `report2.mah`, `quiet.mah`, `latest.mah`,
`latest-*.json` and each `PROVIDER-r2/` with source, decision and evidence.
All revision slots spent. Next gate: separate authorization for synthesis
and a checked anonymized manifest of accepted sources only.
