# Ring v2 — full-domain revisions

[Packet](TASK.md) · [historical trial](../ring/README.md). Same ABI, observable,
input domain and resource limits. V1 timed just two lengths. Its conclusions
about the winning implementation do not extend to the whole domain. In
particular the compiler took 853.2 ns at 4096 vs 302.7 for the witness.

## Frozen procedure

Use CPU 3, one private score seed, five rotating processes per version, 13
samples after warmup. Keep a second private seed for validation after sealing.
Report all 23 regions separately, never average away slow recovery. Compare
valid revisions against their own predecessor (or the operator if none) in
16 alternating AB/BA pairs, recording SMT activity. Retain conflicting results.
The operator reference is the unchanged independent v1 reference. No new
blind-discovery claims; Grok and synthesis remain separate comparators.

In `~/Projects/ring-v2-trial-runs/baseline-LANE/` place the unchanged pinned
`entry.zig` and five new `score-1.json` … `score-5.json` reports (`trial-score`
with actual provider key and `historical`). Never copy v1 scores. After review,
`just trial-revise ring-v2 LANE` reserves `revision-LANE` exclusively. Exactly
one authorized request per lane: `claude-r1`, `claude-r2`, `grok-r2`,
`synthesis` (Claude), `agy-r2` (build failure), `codex-r2` (response failure).
No other provider, retry, new blind round or subsequent synthesis authorized.
## Rescored before invitations, 2026-12-26

Five process medians, ns/call (median of medians). Judge object `763372bd2671`.
The operator leads on mixed inputs and large lengths; the old synthesis wins
at t=1. These are separate results. The v1 compiler comparison used an
independent witness, **not** the original submission's fallback.

| Region | Operator | Claude R1 | Claude R2 | Grok R2 | Synthesis |
| --- | ---: | ---: | ---: | ---: | ---: |
| t=1 | 9.16 | 3.13 | 2.66 | 377.50 | 2.19 |
| t=456 | 12.13 | 1423.41 | 1475.34 | 1406.11 | 1459.73 |
| t=911 | 11.27 | 2666.67 | 2704.60 | 2420.47 | 2709.33 |
| t=1366 | 11.70 | 3867.36 | 4024.21 | 3425.20 | 3952.83 |
| t=1821 | 12.37 | 5077.98 | 5268.97 | 4429.04 | 5189.37 |
| t=2276 | 11.70 | 6266.58 | 6456.82 | 5447.74 | 6396.55 |
| t=2731 | 11.62 | 7484.25 | 7658.64 | 6435.18 | 7550.08 |
| t=3186 | 9.78 | 8774.13 | 8986.29 | 7437.56 | 8947.07 |
| t=3641 | 11.11 | 10097.27 | 10209.90 | 8449.69 | 10131.43 |
| t=4096 | 11.78 | 11331.70 | 11359.09 | 9460.18 | 11307.39 |
| mixed | 12.33 | 5846.77 | 6089.88 | 5231.09 | 6087.73 |
| n<t | 5.17 | 3028.84 | 3013.38 | 3220.13 | 3041.09 |
| n near t | 7.12 | 5867.36 | 5964.77 | 5142.33 | 5959.29 |
| n=0 | 1.13 | 1101.91 | 1087.62 | 1.29 | 1085.47 |
| n=111111 | 10.53 | 5503.94 | 5782.51 | 4949.39 | 5725.68 |
| n=222222 | 11.98 | 6003.27 | 6207.25 | 5354.01 | 6157.59 |
| n=333333 | 11.74 | 6099.66 | 6395.07 | 5485.08 | 6283.72 |
| n=444444 | 11.86 | 6211.29 | 6491.57 | 5561.98 | 6349.94 |
| n=555555 | 12.05 | 6806.11 | 7148.55 | 6134.46 | 6984.57 |
| n=666666 | 13.19 | 5186.28 | 5371.93 | 4598.77 | 5253.82 |
| n=777777 | 12.29 | 5344.11 | 5541.12 | 4779.66 | 5494.35 |
| n=888888 | 11.89 | 6433.11 | 6625.89 | 5649.02 | 6557.63 |
| n=1000000 | 10.72 | 5772.06 | 5856.59 | 5029.14 | 5848.85 |

[Six revision outcomes, paired comparisons and second seed](revisions.md).
