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
