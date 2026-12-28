# Dense loop v1 — Gate 4 bounds, not compiler admission

## What every implementation must do

For an admitted prefix of length `k`, every one of its `8k` bytes must be
written, plus 48 independent result bytes. The caller supplies disjoint spans
with arbitrary prior contents. It must be possible to distinguish an error
from an empty valid loop, integer from float induction, and an absent probe
from an in-range lookup. No cell before the start, in the suffix, or on error
is available as scratch. A repeated string instruction is not one byte of
traffic: this is a byte bound, not an unrestricted instruction bound. With
ordinary contiguous stores up to 32 bytes and no other memory-writing
mechanism, at least `ceil(k/4)+2` stores are necessary. The memory effects
and result depend on the input, but not necessarily through the source's
order of loads, intermediate allocation, or number of passes. For example,
changing `step` from 1 to −1 can empty an ascending loop, changing its tag
can change `fp` and every element, and changing `passes` changes even the
first cell. Probe presence needs both index and count. Error precedence can
be computed in parallel but the first applicable error must win.

The fixed standalone adapter also reads exactly `8k` bytes back for the
weighted digest, serializes seven fields, and handles 16 input records.
This is a caller cost, not a lower bound on the callable sum. For the
`n=65536` batch, twelve full and four half prefixes average 57344 words,
458752 output bytes/call plus 48 result bytes. Thus at sustained store
bandwidth **B bytes/cycle**, the optimistic callable floor is `458800/B`
cycles (7168.75 at hypothetical B=64), before addressing, issue, validation,
cache misses or ownership traffic. It is not a measured bandwidth or a
conversion from CPU ns to cycles. For `k=0`, work and the 48 result bytes
remain; errors cannot pay for large prefixes or vice versa. The tables retain
all 129 regions and failures separately. No unconditional linear dependency
on the induction length follows: a proved exact grid permits distance division,
while arbitrary floating induction cannot be replaced by real arithmetic.

## Exact minimum under a deliberately finite grammar

[Search](../../../bounds/dense-loop-v1/search.zig): a repeatable tile emits
16 consecutive 64-bit affine values with fixed positive slope. Use only one
width (1, 2 or 4 words), 1–4 independent vector/scalar recurrence streams,
equal-size full iterations dividing 16, one store and one add per stream,
then a pointer advance, decrement and conditional branch. Starting vectors,
stride and count are ready; updated vectors must be live for the next tile.
No peeling, tail, setup, arbitrary mixed instructions, or unrolling beyond
this grammar is counted. This is a dynamic x86 instruction objective, not
µops or latency. For width `w`, streams `s`, cost is `16/(w*s)*(2s+3)`.
Exactly nine legal tilings: s=3 never divides 16, all other combinations do.
The unique minimum is **11 instructions** (w=4, s=4). Four stores and four
adds are forced in this grammar. At most S stores, A vector additions and
D decoded instructions per cycle give the additional optimistic resource
floor `max(4/S, 4/A, 11/D)` cycles/tile, also bounded by the carried vector
add and pointer-update latencies. Rates are parameters, not a Zen 5 fit.

The [assembly witness](../../../bounds/dense-loop-v1/entry.S) is a new
operator experiment, not a replacement for the frozen reference. Public
seed 4294967295 and the private cohort both use the unchanged isolated judge.
Object offsets 0x3c0–0x3ec show the four `vmovdqu`, four `vpaddq`, `add`,
`dec`, `jne`, exactly 11 instructions and 45 bytes. The main tile writes
128 bytes once, with no cell loads. Instruction and output-byte gaps for the
tile are zero; the whole routine includes validation, stores to Result,
counting, first cells and scalar tails. It is not globally shortest or fastest.

The witness keeps the reference's entry classification and exact FP limits.
Integer loops use reflected unsigned distances (including INT_MIN stride),
cap before adding one, and locate the sign split. Float loops really add
and compare each index, counting the initial side including zero only for
reflected descending loops. Each sign run feeds up to five literal scalar
updates through four previous-input slots in the SysV red zone. After p passes
only the current input and p predecessors can influence one output; a
constant-sign run is affine once p predecessors belong to the same run.
Thus the fifth value is settled even for p=4; stopping after four was
falsified by the Zig test. For each skipped element advance tap i's saved
input by `3*2^i` (zero-based), and output by `3*2^passes`. The arithmetic
sum of the skipped ramp is exact; a transition resumes from those saved
values. The short first run and overlapping edge windows require no special
table. All accesses stay within the initialized prefix, all live scratch fits
72 red-zone bytes, and this leaf calls nothing. The [controlled scalar swap](../../../bounds/dense-loop-v1/scalar.mah)
removes just vector setup and the tile, keeping the same counter, taps, sum,
probe, ABI and scalar remainder. Consequently the swap measures the vector
writer including setup, not the benefit of algebra over literal passes.

## Reproduction

Run `zig test aot/bounds/dense-loop-v1/search.zig`, then generate the scalar
control with `zig-out/bin/mahina aot/bounds/dense-loop-v1/scalar.mah DIR/entry.S`
in a fresh directory. For each variant use `just trial-score dense-loop-v1`
with model `operator`, provenance `control`, CPU 3 and matching private seed;
use native-only replay as in the [operator notes](../../../blind/dense-loop-v1/README.md).
`just trial-pair dense-loop-v1 OLD NEW REPORT SEED 3 16` uses fresh sandboxes,
a single compile per side and alternating orders; NEW is always the witness.
Private records in `../dense-loop-v1-trial-runs/{scalar,witness}/` and
`witness-vs-*.json`. Same summary definitions as [first](first.md) and
[revision](revision.md); no speed thresholds in tests.

## Measurements and remaining gap

All five-run scores and whole processes: [witness](witness-regions.tsv),
[scalar swap](scalar-regions.tsv). At n=65536 the new assembly measured
60034.3125 ns/call versus 66510.8125 for the original and 69498.25 for
the scalar control. Whole-process warm/cold medians 927000/968000 ns,
393216 peak bytes, 2336 ELF bytes and four syscalls. The original uses
2072 ELF bytes but 983040 peak bytes here. The witness beat frozen JIT
warm and cold everywhere; versus replayed original it lost 30 warm and
32 cold regions. Claude r2 had the lowest unpaired maximum-size median
among the accepted C entries (19790.1875 ns/call, 363000/397000 ns process).
No implementation dominates across regions, costs and pairing orders.

| Old (link to all 129 rows) | Witness lower/higher/split | SMT busy median | n=65536 paired Δ ns | Holdout Δ ns | Four passes Δ ns |
|---|---:|---:|---:|---:|---:|
| [Scalar](witness-vs-scalar.tsv) | 117/3/9 | 77.07% | −6726.03 | −864.09 | −4289.59 |
| [Claude r2](witness-vs-claude-r2.tsv) | 48/44/37 | 46.17% | +13706.91 | +4336.56 | −418.94 |
| [Synthesis](witness-vs-synthesis.tsv) | 17/57/55 | 19.50% | +11260.16 | +3838.75 | +450.88 |

Maximum-size vector vs scalar: 12/16 faster, order medians −6311.53 and
−7801.16 ns. That block had high sibling activity; even n=0 (no ramp)
shifted −3.72 ns. Do not credit small differences to SIMD, use this as an
isolated throughput estimate, or pool blocks. The witness lost 15/16 at
the maximum and 16/16 on holdout to each of Claude r2 and synthesis. Its
literal floating count still has a loop-carried addition; those C entries
skip runs. The blocks do not isolate the cost of that choice. There is no
measured gap to a calibrated resource limit, no global optimality proof,
and no basis to carry the workload's algebra into the compiler.

## Transfer boundary for steering review — no implementation

- **Entry classification** (all four accepted C submissions and operator).
  Evaluate start, limit and step exactly once, preserve diagnostic order and
  dispatch on start/step after validation. Directed comparisons must preserve
  NaN, infinities, −0, limits beyond 2^53 and empty directions. Stop integer
  induction on overflow; do not convert arbitrary float induction to a trip
  count. Only use distance arithmetic with a proof of exactness and matching
  exit effects. Never import the packet's cap as a language limit.
- **Dense layout and ownership** (operator plus required output span). A
  nonescaping, homogeneous, fully initialized prefix can use checked contiguous
  storage and an unsigned one-based probe only when absent keys really mean
  nil. Prove byte products, bounds, no holes or alternate keys, metatable and
  identity constraints. Select representation before allocation; otherwise
  retain generic semantics or refuse the untrialed path. Physical buffer roles
  can swap only with simultaneous joins and a proof of no live conflicting
  alias, including captures. The frozen assembly exercises two roles; the
  C entries remove intermediate arrays, so they do **not** measure the general
  cost of ping-pong storage or prove a general allocator.
- **Vectorization** (all accepted entries and controlled assembly swap).
  Prove full lanes, dependencies, non-aliasing or exact overlap equivalence,
  scalar tails, alignment and arithmetic semantics. Unaligned instructions
  do not justify over-aligned C casts. A store-only tile is not evidence for
  arbitrary reductions, scatter or reassociated FP. Keep code-size and cold
  costs separate from throughput.
- **Not transferable as recognizers.** Codex r1's correction tables, r2's
  packed heads, Claude r2's binomial prefix weights, synthesis's combined
  head/writer, and the witness's settled tap ramps all use this problem's
  special linear recurrence, bounded pass count and single sign transition.
  Do not emit a formula for these scripts. Their gains cannot be credited to
  representation or SIMD alone. Even the same-binade shortcuts need separate
  general proof and trials before consideration.

Per design 93, a future proposal would isolate decoding/CFG/SSA, numeric
entry proofs, extent and prefix/alias proofs, lifetime/layout choice and
vector legality from selection and emission. Only a narrow separately
inventoried entry point could consume those proofs. No existing compiler
operation, transfer to unseen programs, compile-time or JIT gain is certified.
