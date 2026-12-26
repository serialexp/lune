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
