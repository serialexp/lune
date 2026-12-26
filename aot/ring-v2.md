# Full-range cyclic fold transfer

[Native target](bounds/ring/full.md) · [unchanged program](../bench/loop_ring.lua) · [frontend obligations](ring.md#From-the-witness-to-obligations)

## Pre-measurement contract

The existing frontend proves private dense storage, pure affine scans,
read-before-write order, exact arithmetic and one observable carry. No source
hash, names or board arguments enter lowering. The old 88-row target is
retired. Compile every length before execution, using just two dynamic SysV
arguments. No entrant source or offline-generated table in the compiler.

The backend lowers this semantic operation through a fixed, input-independent
PIC instruction template built once with the tools. Place its plan at 2048,
check the entry and dependencies at link time, copy into registered RX storage.
The template is family code, **not** the LLVM listing of the constant-specialized
witness. Check byte identity against the linked template plus independently
verified data, and disclose instruction differences. The template uses one
RIP-relative base, runtime parameters and reciprocal reduction with a correction
rather than constant-divisor lowering. Predict a positive cost for the extra
loads, especially the zero and prefix paths. Compare 23 separate regions,
16 alternating pairs of 13 samples on CPU 3 with two streams, not a pooled
score. No timing thresholds in tests.

| Replacement | Proof / rejection |
| --- | --- |
| Empty carry | Return the original initial value. Require it below the modulus. |
| Prefix including equality | No previous-cycle replacement is read. Sum complete periods as an arithmetic progression, add the partial period, and use the phase difference against the next stream. At equality both steady endpoints need the first-slot correction. |
| Eight direct rows | Exact upward fractions and reciprocal quotient as in v1. Only entered for n>t. |
| Other lengths | Two anchors of the scaled cyclic solution, at zero and floor(period/2); expansion in either direction uses ≤4 terms for periods 2–13. A missing unit rejects compilation, never an unchecked inverse. |
| Dynamic powers | High digit n>>15 ≤30, middle digit ≤47 including bias; padded walk offsets −4…3 keep all four local exponents in range. Inverse powers use actual units, not a prime-only shortcut. |
| Products | Check five residue products and the unreduced prefix bound before emission. Quadratic and linear tail terms add less than (4096²+3·4096+1)M to a single residue product. A lower reciprocal quotient misses by at most one; subtract M conditionally. |

Cost budget: O(4096·period) coefficient work plus inversion and power costs,
fixed 63,064-byte plan, one image scratch allocation, no per-row allocation,
no per-call recovery or compilation. Out-of-contract input is rejected before
native entry. Compile times exclude file operations and execution.
## Execution and freeze

Source SHA `5b45b9ce11f0`, image `5452c0fabf7e`, 65,112 bytes. `zig build
ring-compare-check -Dcpu=x86_64_v3` checks all 4096 row triples against the
independent generator, all prefixes, phase representatives, power boundaries
and large endpoints. The source test independently pins image SHA-256 across
23 fixtures, including tier-0 and changed-source checks. The linked stencil
has no remaining relocations or calls; its only division is the steady q,j
pair. Its code is not instruction-identical to the reference. The two-seed
comparison below measures that remaining gap. `just aot-ring-compare
<fresh-file> <seed> 3`; raw `~/Projects/ring-v2-trial-runs/source-1-*.txt`,
whole-process sibling busy 2.6% and 0%. W/S are medians in ns per call,
ratios are paired medians [min,max]. The prefix penalty was real; the
predicted zero penalty was not clear on the first seed.

| Region | W / S | S:W | Second W / S | Second S:W |
| --- | ---: | ---: | ---: | ---: |
| t=1 | 2.54 / 2.50 | 0.985 [0.955,1.000] | 2.58 / 2.51 | 0.983 [0.970,1.000] |
| t=456 | 7.04 / 7.67 | 1.089 [1.088,1.095] | 7.12 / 7.98 | 1.121 [1.121,1.132] |
| t=911 | 7.04 / 7.67 | 1.089 [1.089,1.095] | 7.00 / 7.91 | 1.133 [1.123,1.135] |
| t=1366 | 7.00 / 7.61 | 1.087 [1.078,1.090] | 6.93 / 7.95 | 1.147 [1.140,1.153] |
| t=1821 | 7.00 / 7.59 | 1.084 [1.073,1.089] | 7.00 / 7.95 | 1.134 [1.129,1.140] |
| t=2276 | 6.97 / 7.55 | 1.084 [1.073,1.090] | 6.89 / 7.87 | 1.142 [1.136,1.148] |
| t=2731 | 6.89 / 7.55 | 1.096 [1.091,1.102] | 7.01 / 7.91 | 1.128 [1.123,1.129] |
| t=3186 | 6.85 / 7.51 | 1.097 [1.091,1.190] | 6.96 / 7.95 | 1.141 [1.139,1.146] |
| t=3641 | 6.89 / 7.52 | 1.091 [1.061,1.305] | 6.97 / 7.96 | 1.141 [1.134,1.146] |
| t=4096 | 6.89 / 7.55 | 1.096 [1.090,1.103] | 7.12 / 8.06 | 1.132 [1.126,1.138] |
| mixed | 7.24 / 7.98 | 1.103 [1.097,1.318] | 7.28 / 8.22 | 1.129 [1.123,1.135] |
| n<t | 2.43 / 3.09 | 1.274 [1.181,1.292] | 2.43 / 3.05 | 1.259 [1.258,1.296] |
| n near t | 4.03 / 4.70 | 1.165 [0.968,1.352] | 3.99 / 4.93 | 1.235 [1.223,1.236] |
| n=0 | 1.80 / 1.84 | 1.002 [1.000,1.022] | 1.64 / 1.84 | 1.119 [1.098,1.121] |
| n=111111 | 7.09 / 7.79 | 1.094 [0.930,1.100] | 7.12 / 8.08 | 1.138 [1.132,1.144] |
| n=222222 | 6.97 / 7.63 | 1.095 [1.089,1.101] | 7.04 / 8.06 | 1.144 [1.139,1.151] |
| n=333333 | 7.08 / 7.75 | 1.094 [0.811,1.100] | 7.10 / 8.10 | 1.141 [1.137,1.148] |
| n=444444 | 7.01 / 7.67 | 1.095 [1.089,1.239] | 7.03 / 7.98 | 1.134 [1.128,1.139] |
| n=555555 | 7.00 / 7.71 | 1.101 [0.934,1.235] | 7.04 / 8.06 | 1.145 [1.144,1.151] |
| n=666666 | 7.05 / 7.71 | 1.094 [1.088,1.320] | 7.12 / 8.14 | 1.143 [1.143,1.149] |
| n=777777 | 6.97 / 7.63 | 1.095 [1.090,1.101] | 7.20 / 8.10 | 1.125 [1.125,1.131] |
| n=888888 | 7.04 / 7.67 | 1.089 [1.083,1.123] | 7.04 / 7.98 | 1.134 [1.133,1.139] |
| n=1000000 | 7.04 / 7.71 | 1.095 [1.083,1.095] | 7.08 / 8.14 | 1.149 [1.144,1.156] |
## Cold baseline and prediction

`just aot-profile <fresh-directory> 3 '' ring` (Safe compiler, in-memory
source through executable mapping). Private `cold-1`, compiler `9e4795f3b44e`
saved as `compiler-baseline`. 276 cold processes, 23 medians between 1,245
and 1,352 µs, including 1,137–1,236 µs preparing coefficients. Seven tracked
allocations, 65,534-byte tracked peak excluding stack and executable mapping.
Each row computes three powers, solves a period, and runs extended Euclid.

Prediction: rolling powers and a batch inverse over 4096 denominators will
cut median compile cost by at least 30% in each region, with no change to
the image or allocation count. Reuse row storage for prefix products, no
per-length heap scratch. Check composite nonunits and the special base-one
case separately. Reject the optimization on any image or legality change.

## Gate 6 — cold compilation to identical bytes

Against `d0d32a7f`, run `just aot-profile <fresh-directory> 3 ../ring-v2-trial-runs/compiler-baseline ring`. A is the saved compiler above,
B is `febbde7cc74c`. Twelve alternating AB/BA pairs of fresh processes per
public fixture. The fixtures name regions, not execution distributions:
both compilers always build all lengths. All 552 files independently hashed
to `5452c0fabf7e`, with identical answers, seven allocations and 65,534
tracked peak bytes. No cache fill, lazy work or warm reuse. The independent
4096-row and domain check also passed. Compile and preparation medians in µs;
paired ratios are medians [min,max]. Run is one cold invocation, not the
batched execution experiment above. Every run interval includes parity.

| Fixture | A compile | B compile | B prepare | Compile B/A | Run B/A |
| --- | ---: | ---: | ---: | ---: | ---: |
| t=1 | 1205.0 | 562.6 | 465.1 | 0.4663 [0.4487,0.5109] | 1.0000 [0.7407,1.5000] |
| t=456 | 1189.5 | 563.4 | 460.6 | 0.4698 [0.3886,0.6375] | 0.9444 [0.6931,1.2857] |
| t=911 | 1191.3 | 554.4 | 462.7 | 0.4645 [0.4306,0.5064] | 1.1250 [0.6306,1.2857] |
| t=1366 | 1472.6 | 669.2 | 570.5 | 0.4599 [0.4310,0.7218] | 1.0000 [0.8264,1.3000] |
| t=1821 | 1475.4 | 667.8 | 571.7 | 0.4525 [0.4422,0.4821] | 1.0000 [0.7921,1.3100] |
| t=2276 | 1345.9 | 618.1 | 515.6 | 0.4635 [0.4252,0.5789] | 1.0000 [0.7769,1.1000] |
| t=2731 | 1467.6 | 679.3 | 576.7 | 0.4611 [0.4379,0.4973] | 1.1050 [0.8108,1.2500] |
| t=3186 | 1199.3 | 564.3 | 460.9 | 0.4588 [0.4491,0.5289] | 0.9199 [0.7000,1.2500] |
| t=3641 | 1215.6 | 547.9 | 464.2 | 0.4576 [0.4348,0.4701] | 0.9444 [0.7778,1.1571] |
| t=4096 | 1186.7 | 535.8 | 457.1 | 0.4546 [0.4441,0.4668] | 1.0056 [0.7273,1.4429] |
| mixed | 1189.8 | 545.9 | 467.0 | 0.4551 [0.4347,0.4722] | 0.9450 [0.7000,1.1000] |
| n<t | 1472.0 | 670.3 | 571.5 | 0.4558 [0.4192,0.5059] | 1.0000 [0.8182,1.3750] |
| n~t | 1343.9 | 639.3 | 529.3 | 0.4614 [0.3877,0.5552] | 1.0050 [0.8901,1.2857] |
| n=0 | 1221.3 | 575.6 | 461.1 | 0.4664 [0.4504,0.5158] | 1.0572 [0.7778,1.1833] |
| n=111111 | 1178.2 | 536.6 | 458.3 | 0.4550 [0.4361,0.4798] | 1.1111 [0.8750,1.4286] |
| n=222222 | 1258.1 | 575.0 | 475.6 | 0.4551 [0.3604,0.6064] | 1.0050 [0.6667,2.2000] |
| n=333333 | 1196.4 | 558.4 | 462.1 | 0.4679 [0.4258,0.7284] | 1.0556 [0.7273,1.4286] |
| n=444444 | 1199.0 | 553.2 | 462.6 | 0.4623 [0.4439,0.8706] | 1.0050 [0.8889,1.7100] |
| n=555555 | 1190.1 | 544.3 | 461.0 | 0.4562 [0.4408,0.4643] | 1.0495 [0.7778,1.2500] |
| n=666666 | 1451.2 | 658.3 | 568.1 | 0.4541 [0.4333,0.4667] | 1.0000 [0.6923,1.2100] |
| n=777777 | 1479.3 | 668.7 | 572.5 | 0.4486 [0.4381,0.4621] | 1.1111 [0.7000,1.3750] |
| n=888888 | 1482.3 | 678.8 | 571.1 | 0.4576 [0.4361,0.4876] | 0.9959 [0.5687,1.2100] |
| n=1000000 | 1192.8 | 550.6 | 461.4 | 0.4639 [0.4151,0.5402] | 1.0000 [0.8333,1.2625] |

**Keep the change.** Paired median cuts of 53–55% beat the 30% prediction
in every region. Preparation fell from 1,097–1,381 to 457–577 µs. B's
other stage medians: derive 65–98 µs, emit 2.4–3.4 µs, map 10–14 µs.

Roll `a = base^t` and `a^period` forward, and inverse powers backward.
Store each denominator and the product preceding it in the unfinished row.
One inversion of the total suffices: on the reverse pass multiply its
reciprocal by the preceding product to get the row inverse, then by the
current denominator instead to advance the running reciprocal. A product is
a unit iff each factor is a unit, including for composite moduli. Substitute
one for the denominator when `a=1` and retain the separately checked zero-mean
solve there. Tests exercise that path through both direct and reconstructed
rows, and reject a nonunit after basis construction.

The ordinary 4096-row path now uses two power calls and one inverse in
aggregate instead of three powers and one inverse per row. Compute forces
once per residue (780 bytes fixed stack scratch). After finding the cycle
origin, replay only through the second anchor except for the eight direct
rows. The remaining O(length bound × period) work dominates; no optional
search remains. Further reductions would not change the measured execution
ranking or the decision to retain this preparation algorithm.

### Potential JIT use, not measured

The private-array proof, read-before-write ordering and affine carry are
reusable. Guard the argument bounds, numeric representation, invariant
weights, period, base and modulus before effects. Escape, aliasing, an
observable intermediate write or a failed arithmetic/unit proof rules out
this substitution. Resume the original loop from untouched state on entry
failure; a mid-loop transfer would need the live slots, phase and carry,
not just the final checksum. No such transfer was implemented.

At a hypothetical 100 µs budget even preparation alone is too expensive.
Emission and mapping fit in isolation; source derivation can use nearly the
whole budget. Reusing an already proved immutable plan could avoid rebuilding
all rows, but cache ownership, invalidation and replay would need pricing.
A smaller specialized table changes the target and needs a fresh execution
comparison. Neither option permits skipping proofs based on observed inputs.

## Late specialization (supersedes the original image)

[Controls and matched results](bounds/ring/gap.md). Source and ABI unchanged.
Freeze `15b756fd838180d15371b0f5ed52f9f6104c3641bdd9f7ff8ae2ee75737c7dd1`
(65,112 bytes), compiler `3066f22d7f9e` saved in `shared-2/compiler`.
All 276 new ring samples matched; the entire data suffix is unchanged.

The linker records the offset, width and named slot of each immediate in a
separate directory. Validate it at tool build time and unroll stores into the
writable copy before mapping; no scanning, per-source LLVM, external pointers
or edits to executable memory. Bind period, bucket scale, last line, modulus,
reciprocal and shift. The proof in `reciprocal.zig` covers the full unsigned
64-bit range here and the packed emitter's smaller range at shift zero.
For a proved quotient, subtraction modulo 2^32 is exact because the remainder
fits. A failed certificate (e.g. divisor seven) or signed immediate overflow
(period two) selects the old checked stencil **at compile time**. The mapped
entry has no initial saves, three pushes on the tiny arm and six on the
steady arm. It still divides by dynamic t once. No absolute-address change.

Shared check `just aot-recheck .zig-cache/gap-transfer <fresh> 3` before
repinning. `shared-1` had 614/1206 sibling ticks on batches; `shared-2`
47/1133 after the competing workload stopped. All 23 batch medians lower in
the latter; mixed 0.939 and prefix 0.832. The 48 alternatives under both
scorers, other images, answers, work counts and allocations were unchanged.
Packed dependency execution was slower in these processes (1.287 and 1.134,
second range 0.860–1.947); the caller moved but the selected bytes did not.
See [caller controls](cost/README.md#packed-caller-placement), separate from emitted-code speed. Pi 50M compile/run 1.001/1.001.

Gate 6 prediction: preparation still dominates. Hoisting phase-only affine
terms out of the row loop and cancelling a power with its inverse should
reduce median cold compilation by ≥10% with no new allocation or image change.

### Gate 6 after binding

`just aot-recheck .zig-cache/gap-cold ../ring-v2-trial-runs/shared-3 3`.
Twelve alternating process pairs per fixture, cold µs, paired ratio [min,max].
All 552 ring images match the new pin. Phase-only terms now cost at most 13
sets of evaluations rather than 4096. After distributing the inverse of the
proved unit `base^t`, the homogeneous coefficient needs only one remaining
inverse-power product. Fixed stack scratch grows by 13 × 16 bytes, tracked
peak stays 65,534 bytes in seven allocations. No delay to the first call.

| Fixture | Before | After | B/A |
| --- | ---: | ---: | ---: |
| t=1 | 633.1 | 598.2 | 0.826 [0.636,1.093] |
| t=456 | 767.0 | 654.2 | 0.856 [0.699,1.010] |
| t=911 | 787.0 | 601.0 | 0.806 [0.664,0.892] |
| t=1366 | 787.8 | 618.8 | 0.844 [0.331,1.304] |
| t=1821 | 633.8 | 526.7 | 0.840 [0.682,1.005] |
| t=2276 | 654.8 | 583.1 | 0.862 [0.600,1.258] |
| t=2731 | 785.5 | 629.3 | 0.799 [0.630,2.285] |
| t=3186 | 744.0 | 609.5 | 0.798 [0.687,1.370] |
| t=3641 | 635.9 | 532.2 | 0.840 [0.687,0.904] |
| t=4096 | 765.4 | 554.9 | 0.782 [0.674,0.982] |
| mixed | 648.1 | 545.4 | 0.840 [0.666,0.993] |
| n<t | 641.7 | 559.3 | 0.858 [0.774,1.017] |
| n~t | 666.0 | 532.3 | 0.834 [0.677,2.062] |
| n=0 | 758.7 | 564.2 | 0.808 [0.660,0.894] |
| n=111111 | 627.1 | 541.9 | 0.864 [0.746,0.938] |
| n=222222 | 689.0 | 546.6 | 0.819 [0.594,3.177] |
| n=333333 | 622.4 | 531.4 | 0.857 [0.715,0.876] |
| n=444444 | 629.5 | 523.5 | 0.824 [0.662,0.884] |
| n=555555 | 639.6 | 589.8 | 0.848 [0.618,1.168] |
| n=666666 | 633.3 | 522.4 | 0.829 [0.684,0.947] |
| n=777777 | 642.4 | 548.5 | 0.825 [0.662,1.007] |
| n=888888 | 630.8 | 524.9 | 0.849 [0.667,1.026] |
| n=1000000 | 636.3 | 536.3 | 0.844 [0.789,0.954] |

All median cuts exceed 10% (13.6–21.8%). Batch execution ratios 0.988–1.013
with unchanged bytes. No changes to other images or work counters. Phase
solves and table construction remain the limiting work, still too expensive
for the hypothetical 100 µs JIT budget. The operand directory is reusable if
facts can be guarded before effects; its stores cannot replace those guards.
