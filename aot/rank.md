# Private mark reduction → ordered factor rank

[Contract](blind/sieve-v2/TASK.md) · [bounds and obligations](blind/sieve-v2/bounds.md) · [unchanged source](../bench/sieve_int.lua)

`just aot-rank bench/sieve_int.lua nsieve 4000000 <fresh-image>` extracts a
**call**, not a chunk. Supply the integer limit *after* conversion and clamping.
The output line is `rank1 count rows bytes allocations peak compile derive
prove emit map run` (times in ns). Only the guarded call belongs to the
specialization; argument evaluation, output and formatting remain host work.
No live VM integration. This contract excludes observable allocation, failures,
GC, debug hooks and replay. A host needing those effects cannot substitute
this kernel. On rejection use the ordinary call with evaluated operands;
there are no partial mutations or effects to unwind. The CLI reports an error
without producing an image, rather than running arbitrary source.

[Extraction](source_rank.zig) validates the chunk with the production parser
and compiler. It tracks the first local function to a direct final use on an
empty literal, through restricted scalar declarations and clamps. It rejects
rebinding, shadowing, captures in the callable, other effects, aliases, stray
returns and non-integer induction. It extracts equal ascending domains, mark
polarity, conditional strided writes and an additive fold; it accepts reversed
polarity, either update order, renamed bindings and equivalent coefficients.
[Certification](rank.zig) requires the least-factor induction and exact unit
count, not a name, file hash or observed output. Indices and final increments
are at most 8,000,000. [Native lowering](rank_native.zig) has one strategy,
not a cost-model selection. Check the audited AVX2/BMI2/POPCNT feature set,
reject n outside 2..4,000,000 before narrowing. No unseen fallback path.

The tool build compiles the [strike stencil](rank_template.zig) with LLVM
and the isolated trial's no-LLD setting. LLD reordered vector constants in
the first experiment. The link script reserves both tables without embedding
placeholder bytes. Each source compile independently rebuilds the tables.
Monotone clears make equal per-block populations at a checkpoint and at
the end sufficient to prove identical masks. The image contains 1,447 bytes
of code, 2,500 bytes of vector constants, alignment and 62,952 directory
bytes. Two disp32 addends at 0x1d and 0x38 are relative to image base zero.
The executable-memory wrapper maps the copy below 2 GiB, applies relocations
before RX and registers it for unwinding. No absolute address enters the file.
Low-address exhaustion rejects mapping. Normal mappings request no low memory.

## Evidence, 2026-12-27

Private root `/home/bart/Projects/sieve-v2-trial-runs/`. `rank-audit.mah`
rebuilt the sealed source in isolation, checked disassembly against its score,
and linked it at zero with the same layout (`rank-audit.ld`, populated data).
`cmp rank-oracle.bin source-rank.bin`: all 66,928 bytes identical, SHA-256
`263c2cdfc4fd994d025d1952cc6425d1e0a9c5b9f9f0793ac1c7a37d330f0568`.
The hand-effects test checks that hash and every result against an independent
full array with writes from 2i. Source tests check the same hash on 14 public
inputs and the inverted variant, plus malformed effects and domain rejection.

`rank-pair.mah` rewrapped the emitted bytes for the original static judge,
replacing only the absolute fields with symbol relocations. The directory is
in rodata and vector constants stay beside code. Same CPU 3, seed and caller,
16 alternating pairs per order, median sibling activity 8.3% / 0%. These are
matched native calls, not CLI time or the cost of dispatching a VM guard.
R1 / source ns per call; paired source/R1 median [min,max]. No consistent
execution difference. Raw `rank-pairs*.json`, replay `rank-report.mah`.

| Region | R1 first | Ratio | Source first | Ratio |
|---|---:|---:|---:|---:|
| n=2 | 11.25 / 11.25 | 1.000 [0.750,1.011] | 11.25 / 11.25 | 1.000 [1.000,1.344] |
| n=444446 | 16.38 / 16.31 | 1.000 [0.819,1.008] | 16.31 / 16.38 | 1.000 [0.929,1.238] |
| n=888890 | 16.31 / 16.25 | 1.000 [0.765,1.069] | 16.25 / 16.38 | 1.000 [0.929,1.221] |
| n=1333334 | 18.75 / 18.75 | 1.000 [0.819,1.064] | 18.75 / 18.75 | 1.000 [0.933,1.267] |
| n=1777778 | 18.75 / 18.75 | 1.000 [0.829,1.071] | 18.75 / 18.75 | 1.000 [0.881,1.273] |
| n=2222223 | 14.44 / 15.00 | 1.000 [0.780,1.091] | 14.44 / 15.00 | 1.000 [0.917,1.250] |
| n=2666667 | 13.88 / 13.88 | 1.000 [0.733,1.091] | 13.88 / 13.75 | 0.991 [0.917,1.364] |
| n=3111111 | 21.38 / 21.94 | 1.000 [0.851,1.059] | 22.50 / 21.94 | 1.000 [0.944,1.167] |
| n=3555555 | 21.38 / 22.50 | 1.000 [0.806,1.059] | 22.50 / 21.38 | 1.000 [0.944,1.172] |
| n=4000000 | 12.50 / 12.50 | 1.000 [0.769,1.300] | 11.94 / 12.50 | 1.006 [0.900,1.310] |
| n=1000000 | 11.94 / 11.38 | 1.000 [0.692,1.111] | 11.38 / 11.38 | 1.000 [0.900,1.310] |
| mixed | 16.94 / 16.38 | 1.000 [0.771,1.077] | 16.38 / 16.38 | 0.996 [0.929,1.527] |
| small | 11.25 / 11.25 | 1.000 [0.750,1.111] | 11.25 / 11.25 | 1.000 [0.900,1.556] |
| square | 17.50 / 17.50 | 1.000 [0.819,1.007] | 17.50 / 17.50 | 1.000 [0.933,1.429] |

`before-transfer` → `after-transfer` on the original regression contract:
zero changed alternatives, images, allocations, proofs or selections.
Ring batch ratios 0.992–1.018. Pi 50k compilation 1.113 [0.866,1.414],
including a map-stage increase 9.3→13.8 µs (paired 1.461 [1.003,3.032]);
5M and 50M total ratios 1.003 and 1.008. Width 14 execution 1.061
[0.964,4.025], scalar 1.069 [0.947,1.819], ring 444444 and 777777
compilation 1.094 and 1.080 with ranges crossing one. Inconclusive;
keep visible for the next comparison. The new matrix adds 14 cold fixtures
only after comparing the original 45. `rank-cold/` contains the first
12-process profiles per input: 1.88–2.90 ms median total, 437,528 tracked
peak bytes, 59 allocations. Directory construction dominates.

## Time to the same image

Baseline `b64d52e8`, `rank-before/compiler` (814963d6e2a9), `just aot-profile
<fresh> 3 <saved-compiler> rank`. Prediction: at least 20% lower cold compile
median with the same guards and bytes, under 1 MiB tracked heap. The first
nine odd factors cost 2,066,952 individual clears. Their masks repeat every
product of grouped primes in words (64 integers per word). Generate periods
105, 143, 323 and 667, copy the first, intersect the others, restore the nine
primes. This costs 5,856 mask clears, 250,016 word outputs and nine restores
(`rank-work.zig`); largest temporary 2,668 bytes. No cache, deferred setup or
precomputed directory.

`rank-wheel/`, CPU 3, 12 alternating fresh-process pairs per input, Safe
compiler c89d648b6c7c. Times in ns. Last three rows are public cold examples,
not distributions. All 336 images match; 59 allocations and 437,528 tracked
peak bytes in both arms. See `summary.txt` and `samples.txt` for all stages.

| Region | Compile A | Compile B | B/A median [min,max] | Directory A → B |
|---|---:|---:|---:|---:|
| n=2 | 2554563.0 | 1245764.5 | 0.5242 [0.3437,1.3068] | 2403418.5 → 1097816.0 |
| n=444446 | 2213376.0 | 1042642.0 | 0.5228 [0.3770,0.6025] | 2058008.0 → 914466.0 |
| n=888890 | 2700457.0 | 1397940.5 | 0.5243 [0.3721,0.5773] | 2555113.5 → 1241552.0 |
| n=1333334 | 1882473.0 | 1021216.5 | 0.5414 [0.4218,0.7399] | 1759987.0 → 898466.5 |
| n=1777778 | 2340394.5 | 1008357.0 | 0.5233 [0.3847,0.7460] | 2208536.0 → 887505.0 |
| n=2222223 | 1854906.0 | 991320.5 | 0.5360 [0.4753,0.5783] | 1732741.5 → 876254.5 |
| n=2666667 | 3067753.5 | 1679887.0 | 0.5394 [0.4312,0.6812] | 2815709.5 → 1407003.0 |
| n=3111111 | 3182314.5 | 1781698.0 | 0.5419 [0.3969,0.9416] | 2881628.0 → 1473899.0 |
| n=3555555 | 3093351.5 | 1668295.0 | 0.5467 [0.4753,0.6749] | 2834464.5 → 1412829.0 |
| n=4000000 | 3018165.0 | 1499422.5 | 0.5080 [0.4228,0.7377] | 2835977.0 → 1329096.5 |
| n=1000000 | 2896952.5 | 1521002.5 | 0.5138 [0.3585,0.7750] | 2711398.5 → 1338479.5 |
| mixed | 2843311.0 | 1484503.5 | 0.5226 [0.3858,0.5683] | 2679442.5 → 1315811.0 |
| small | 2808485.0 | 1504731.5 | 0.5339 [0.4862,0.7601] | 2627224.5 → 1305827.0 |
| square | 2977468.5 | 1581596.5 | 0.5282 [0.4705,1.2809] | 2784956.5 → 1397645.5 |
Independent `rank-before` → `rank-after` recheck: all 59 cold and 23 batch
rows, both selection audits, no changed images or counters. Rank compile
ratios 0.512–0.638, all paired ranges below one. Non-rank compile outliers
were widths 8 and 16 (1.072 and 1.075, mostly derivation) and affine (1.052),
all ranges crossing one. Ring batch ratios 0.986–1.005. Pi 50k map ratio
0.835 [0.387,1.120] between these builds; this does not isolate the earlier
mapping change. No run-time gain inferred from single cold calls.

Directory construction still dominates. Further tuning these loops would not
change the choice between millisecond-scale cold preparation and calling an
already built image. No warm compiler cache was measured. For a future JIT,
private allocation, monotone writes and count proofs may transfer; check call
identity and integer bounds before effects, retaining ordinary execution on
failure. Reuse could avoid directory work, but allocation, trace visibility
and replay still need accounting. No claim this fits a tracing budget.
