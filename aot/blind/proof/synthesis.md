# Grid proof v1 — separate synthesis

After [both rounds](round-2.md), one new Claude session received the public
packet and the five numbered accepted sources, disassemblies and timing
summaries. No provider labels, operator references or judge. All nine requests
consumed. Unmodified source SHA-256 prefix `c0e924488422` passed the isolated
judge. CPU 3, five process medians [min,max], 13 samples each, ns/term:
**.17069 [.16943,.19109] at 5M; .16081 [.15835,.17794] at 50M**. That is
.853 ms and 8.041 ms for the certificate alone. The proposed .1 ns/term
prediction was not reached.

## Matched comparisons

Median of 16 alternating synthesis / comparator ratios per cell. Same private
seed, packet, Zig flags and judge object; 13 timed calls per size per arm.
Each row is its own block. The synthesis was faster in all 16 pairs in each
cell, including against the fastest first-round submission. Shared host, not
isolated calibration; the scalar block in particular has a broad range.

| Comparator | 5M ratio [min,max] | 50M ratio [min,max] | Median SMT busy |
|---|---|---|---:|
| Claude R2 | .695 [.595,.823] | .651 [.531,.768] | 75% |
| Antigravity R2 | .562 [.504,.588] | .592 [.545,.603] | 84% |
| Grok R2 | .114 [.065,.124] | .099 [.060,.116] | 41% |
| Claude R1 | .735 [.700,.822] | .689 [.665,.833] | 16% |
| Operator packed | .401 [.380,.407] | .373 [.283,.385] | 13% |
| Scalar control | .158 [.095,.176] | .129 [.096,.187] | 66% |

Private archive `~/Projects/grid-proof-v1-trial-runs/`: `synthesis/`,
`synthesis-inputs.json`, `*-synth.json`. Recompute from the project root with
`zig-out/bin/mahina ../grid-proof-v1-trial-runs/operator/report.mah synthesis
claude-r1-synth.json control-synth.json` (and other pair filenames).

## Why it is interesting

Keep the exact alternating-range precheck from Claude R1. Outside its proven
interior use literal scalar operations. Inside, only parity and tie positions
matter. Instead of interleaving 32 successive denominators and stepping each
by 32 strides, split the block into 32 contiguous runs. Each lane advances by
**one** stride. The smaller relative change makes a cubic reciprocal update
plausible. Fold a power-of-two scaling and a biased offset into a fused add;
XOR the resulting parity bits. The offset rotates a narrow interval around
each rounding boundary to the low end of the masked word. Packed unsigned
minima (`vpminud` in the object) detect whether any lane could be ambiguous.
If so, discard the block and replay in order with exact divisions. There is
no need to reorder observable events. Linear work and fixed scratch; no runtime
kernel changes or answer tables. The comparison does not isolate any single
optimization or establish a lower bound.

**Before transfer:** independently bound the rounded reciprocal recurrence
across reseeds, scaling, and the wraparound interval at every fractional width.
The submitted `d/m + 2^-48` explanation needs care: its code also inflates
`d/m` by `1 + 2^-20`; the permitted cubic truncation alone can exceed `2^-48`.
Check both sides of every threshold, rare corrections, exponent boundaries,
scalar rejection and full-block replay. Passing this finite judge is not a
proof. Compare a trusted Zig implementation against the saved Safe compiler
using `just aot-profile` at all three sizes, preserving every frozen byte.
The trial measures a ReleaseFast proof ABI, not a source-to-native speedup.
