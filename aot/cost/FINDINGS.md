# Native CPU behaviour — findings by phenomenon

Last updated: 2026-12-26 · AMD Ryzen 9 9900X (Zen 5), Linux x86-64

Start here before designing a probe or assigning a cost. The [experiment
log](README.md) owns methods, archive hashes and commands. [Design 90](../../docs/design/90-native-cost-graph.md)
owns the model and validation gates. This page records what the evidence lets
us conclude, including which shortcuts failed.

| Question | Start here |
|---|---|
| Why did fewer instructions lose? | [Instruction count](#instruction-count) |
| Is a store feeding a wider or displaced load? | [Store-to-load forwarding](#store-to-load-forwarding) |
| What actually carries between iterations? | [Mixed recurrences](#mixed-recurrences) |
| Is the limit latency or throughput? | [Register chains and resources](#register-chains-and-resources) |
| Can placement alone change the result? | [Front-end delivery](#front-end-delivery) |
| Can approximate arithmetic help prove an exact result? | [Filtering exact work](#filtering-exact-work) |
| Can I reuse a measurement or model? | [Evidence boundaries](#evidence-boundaries) |

Unless marked **ns**, numbers below are **core cycles** on the isolated
Ryzen with the SMT sibling idle. A probe trip includes loop control. A trip
is not an instruction latency, a guaranteed minimum or a candidate prediction.

## Instruction count

**Measured.** All ten shortest 26-instruction SmallArray bodies lost all 160
paired comparisons against the 34-instruction reference at one million calls.
For the 8+32 layout, direct reduction took 6.415 **ns/round**; reconstructing
the prefix (29 instructions) took 1.576; reducing early (32) took 1.197 and
1.285 in two blocks. The 32-instruction body was competitive, not a proven
winner. These are earlier thread CPU timings, not isolated PMU cycles.
[Whole-kernel comparisons](../bounds/README.md)

**Implication.** Check the dependency graph before shortening a sequence.
The [instruction-count plus overlap baseline](README.md#measured-ryzen-profile-v1)
had 90.41% median absolute percentage error across 256 public training arms.
Do not reuse its fitted overlap coefficient as a forwarding penalty.

**Whole-loop check.** [16 public replicas](README.md#full-round-trip-transfer-v1)
measured **33.01 → 8.00 → 6.00–6.31 cycles** for 26 → 29 → 32–34 body
instructions including the same ten caller instructions. A frozen maximum
of packed-reader, checksum and delivery proxies picked 65 of 66 resolved
pairs correctly, abstained on the other and on all 54 ties. Fewer instructions
picked the wrong side of all 65 cross-group decisions. The packed path alone
missed the 29→32–34 separation. Keep the carried checksum in the graph.

This is known-case diagnostic evidence only. Ten overlapping cases all cost
~2 cycles more than the proxy. No additive penalty follows. The model does
not pick a winner inside the fast group; the measured register-mask variant
beat the cleanup variant at equal count. No runtime selection or pruning.

## Store-to-load forwarding

**Measured.** Changing the geometry changes the result even when a load is
entirely inside a store. Displacement is load start minus store start, in bytes.

| Store → load | Displacement | Overlap / disjoint cycles per trip | Evidence |
|---|---:|---:|---|
| 8 → 4, contained at start | 0 | ~1 / ~1 | [Public, no filler](README.md#measured-ryzen-profile-v1) |
| 8 → 4, contained off start | +2 | 7.938 / 1.001 | Public context 112 |
| 1 → 8, partial | −2 | 14.014 / 1.001 | Public context 120 |
| 1 → 4, 8, 16 or 32, partial | 0 | 14.004 / ~1.001 | [Mixed, one read](README.md#mixed-path-observations-v1) |
| 1 → 32 then 4, both partial | 0, 0 | 14.004 / 1.001 | Mixed `byte-36`, two adjacent reads |

The public loops feed the load result back into the next store. The mixed
ones store a counter byte; the control moves only the store by 64 bytes.
These are different experiments, not interchangeable lag samples.

**Implication.** Track the youngest writer of each byte, not just equality of
base addresses. Two adjacent readers did **not** cost twice as much. Neither
one tax per overlap nor one tax per store is established.

**Measured with intervening work.** [Separated readers](README.md#separated-readers-v1)
put `movbe` either immediately after the vector read or after the packed
shuffle, stores and checks. With overlap, both orders took **31.008 cycles**
for all three vector widths. With no overlap, adjacent took 4.002 vs 4.502
separated (9 of 12 placement pairs distinguishable). With 17 adds instead
of the packed work, the separated overlap took ~16 cycles. Delaying store
data, store address or the second address separately tied the matched ready
control with overlap. These are paired order and readiness tests, not a
paired comparison between different workloads.

**Implication.** The bare 14-cycle result does not transfer to a busy loop.
Counting intervening instructions or simply bringing the reads together
misses the effect. Program order is not issue time.

**Measured with matched consumers.** In the [8+32 packed path](README.md#packed-consumer-controls-v1),
keep both reads, the stores and the checks, but feed the first shuffle and
its XOR reference from an independent register: **31.008 → 18.005** cycles.
Bypassing only the first comparison result at the vector OR gave **22.006**;
changing only the data of the first two output stores left **31.008**.
All three changes tied their controls without overlap. Replacing all five
output stores with NOPs still took **31.008** with overlap, but reduced the
disjoint loop from **4.502 to 3.526**. Replacing the vector branch alone
left **27.007**; removing the unrelated header branch alone did not help.

**Which read matters?** Redirecting just the first read to a disjoint line
left 14.004 cycles; redirecting just the second left 31.008; redirecting
both left 4.502. The first read and its dependent work matter here. Do not
sum these differences or assume an unused load is free. The diagnostic cuts
change program semantics and are not optimizations to apply to the kernel.

**Measured at fixed work.** [Vector depth sweep](README.md#vector-dependency-depth-v1):
16 register shuffles every trip. With the overlapping qword as source, the
first d shuffles chained into a vector test and the rest independent, the
loop took about **17 + 2d cycles without the branch and 21 + 2d with it**
at d = 0, 1, 2, 4, 8, 16. No threshold visible at these points. The same
chain on an independent register stayed at 16.004 cycles with the overlapping
loads still present. With a disjoint store all 48 source comparisons tied.
The ~4-cycle difference is for a never-taken dependent JE versus a NOP,
not a generic branch penalty. Do not extrapolate this slope to packed code.

**Transfer across operations.** [Four XMM forms](README.md#vector-operation-transfer-v1)
separate count from serialized cost. Add, XOR and shuffle measured ~2 cycles
per operation in register recurrences and ~2 cycles per additional dependent
operation after the overlapping read. Multiply measured ~3 in both. At depth
16 with JE, multiply took 69.019 cycles vs ~53.015 for the other three;
all four took ~16.005 on an independent source. Same instruction count,
lengths and placement. Use operand-specific lags, not a flat per-node tax.
The four-cycle JE difference does **not** generalize: multiply showed ~3
at depths 4 and 8 across all offsets. These are two measured cost classes,
not proof of replay or a general per-load cost.

**Mixed transfer.** [Fixed alternating add/multiply stream](README.md#mixed-vector-composition-v1):
with JE, six adds tied four multiplies and every ordering of three adds and
two multiplies at all four placements (44/44). The frozen 33-cycle estimate
matched 33.009–33.226 observed cycles. Without JE, **11/44** comparisons
favoured the alternative over six adds despite equal predicted cost. Median
absolute percentage error across all tested paths was 0.228% with JE and
3.028% without. Both modes correctly ordered all 32 unequal-cost controls.
Use the sum as a first estimate for these paths, not a universal ranking rule.

**Position within a fixed stream matters.** [Dependent slot placement](README.md#dependent-slot-placement-v1)
kept chain, arithmetic result, opcodes and layout fixed within each pair.
With NOP, moving just the three interior operations of MAMAA (multiply,
add, multiply, add, add) later cut 30.013 to 29.031 cycles, despite unchanged
first and last slots. Moving the first later too took it back to 30.008.
Moving the whole chain in one step tied. Both mixed chains benefited from
the interior move at all four offsets. All 64 JE comparisons tied. A model
using only total lag and endpoint positions misses the NOP split; do not
change per-operation costs to compensate.

**Single-operation moves.** [Interior sweeps](README.md#single-interior-moves-v1)
kept endpoints at 1 and 14. Without JE, moving the penultimate add to 12
from its earliest position saved ~0.9–1 cycle in both chains at all offsets.
But for MAMAA, `1,2,3,12,14` → `1,2,11,12,14` took 29.100 → 30.014 cycles;
then moving the second operation from 2 to 10 brought it back to 29.033.
These are separate paired contrasts. All 24 JE controls tied. Neither the
penultimate position alone nor a rule to move every dependency later suffices.

**Adjacency alone is insufficient.** [Pair spacing](README.md#pair-spacing-v1)
held the internal A→M distance at one. In NOP mode, `1,2,3,12,14` took
~29.10 cycles; translating (2,3) to (4,5), (6,7) or (8,9) took ~30.01.
With the penultimate add at 10 all ten tested layouts took ~30.01. Claude
and Antigravity independently checked the archived evidence. The four
borderline ties still showed the ~0.91-cycle gap; see the paired intervals.

**Not a lower-address advantage.** [Counterbalanced endpoints](README.md#counterbalanced-endpoints-v1)
put each layout in both arms. The two fast layouts tied directly (29.10 vs
29.03 cycles/trip). Moving only the first multiply from 1 to 3/5/7/9 in
`1,10,11,12,14` lost ~0.98 cycles. Moving the penultimate add 10→12 helped
only the `(1,2,3)` prefix of four tested; moving the final add 14→12 at
penultimate 10 helped none. Reversing arms preserved all decisions.

**Nine is not uniquely fast.** Only the two fast 16-op MAMAA layouts can
place a multiply nine slots before its dependent add. In the [18-op sweep](README.md#eighteen-slot-distance-v1),
both nine and eleven gave ~29.06–29.27 cycles/trip, including translated
nine-slot layouts. Seven on the second edge gave 29.09–29.11 for
`1,2,3,10,16` but 30.01–30.03 for `1,2,7,14,16`. These two were each
compared with different nine-slot controls, not directly. All 128 paired
decisions tied at ±3%. The direct comparison follows.

**Placement depends on the consumer.** The [crossed grid and controls](README.md#crossed-placement-and-consumer-controls-v1)
directly paired the seven-slot translations. Moving `(3,10)` to `(7,14)`
cost 0.91–0.94 cycles in two images (13 wins for early, three ties). At
fixed add 10, moving only the multiply 3→5 reproduced ~0.92 cycles; at add
14 that move tied with a small difference in the opposite direction.
Redirecting the scalar read or rotating chain registers preserved the gap.
Redirecting the vector load, making VPTEST independent, or consuming its
flags with JE reduced it below 0.10 cycles. JE raised total cost; it is not
an optimization. These interventions do not identify an internal CPU event.

**Model decision: stop the branchless slot sweep.** No distance or per-slot
penalty. Preserve the load, true dependent work, flag producer and branch
as a connected path. All 15 linked SmallArray callers use VPTEST→JNE, not
the branchless probe. The largest arm-median gap in these two images was
0.993 cycles, inside the existing one-cycle K=1 unresolved margin. Measure
close survivors; do not infer a universal bound or import XMM JE timing
into the YMM JNE paths.

## Mixed recurrences

**Measured.** The same checksum store feeds the next iteration's addition in
all 15 [linked round trips](README.md#mixed-smallarray-dependency-graphs-v1).
The work between that addition and the store differs. [Isolated reduction
probes](README.md#mixed-path-observations-v1) redirect the store in the control:

| Reduction order | Graphs | Linked / control cycles per trip |
|---|---:|---:|
| Add, `imul`, high half of `mul`, store | 6 | 8.003 / 2.010 |
| Add, divide with zero high half, store remainder | 5 | 11.004 / 7.003 |
| Multiply first, then add, conditionally subtract and store | 4 | 3.472 / 2.484 |

**Implication.** Work before the carried addition can overlap the previous
iteration. The 29-instruction body avoids both wire overlaps but retains the
product recurrence. The 32-instruction body moves both multiplies off it.
Look for equivalent rearrangements only after proving the arithmetic ranges
and required effects. The control also changes input magnitudes; subtracting
columns does not isolate a store lag, especially for division.

**Graph checks.** Include the timed caller, return slot, flags, implicit
registers and all observable stores. `mov al,cl` preserves upper bytes; an
`eax` write clears the upper half. `xor edx,edx` breaks the old high-half
dependency. [Byte producer tracking](dependencies.py) distinguishes these;
[the path matcher](mixed.py) checks operands, not candidate names. Architectural
edges alone do not price stack handling, register renaming or issue policy.

## Register chains and resources

**Derived from homogeneous loops.** [Constraint profile](README.md#ryzen-constraint-profile-v1),
64-bit register forms only. The stream column includes loop overhead.

| Form | Tied destination cycles/op | Eight independent chains, cycles/op |
|---|---:|---:|
| `add dst,rcx` | 1.001 | 0.207–0.250 |
| `bswap dst` | 1.001 | 0.2073–0.2074 |
| `imul dst,rcx` | 3.002 | 0.3755 |
| `ror dst,7` | 1.001 | unknown |
| `xor dst,rcx` | unknown | 0.2076 |

**Implication.** At fixed work, 32 multiplies took 96.076 cycles on one
chain and 48.040 on two. Even at eight chains, 3.002 / 8 ≈ 0.375 cycles/op
can explain the observed stream. Peak multiplier throughput remains unknown.
Test more independence before inferring saturation. Combine concurrent
recurrence and demand constraints by **maximum**, not sum. Do not transfer
register timings to memory operands, other widths, flags or untied inputs.

## Ordered binary64 sums

**Measured, shared host.** [Pi v1](../bounds/pi/README.md) admits an exact
packed grid translation with sparse corrections. On the 9900X, at 5M terms
it measured .197–.199 ns/term across four paired blocks, versus .208–.210
for the guarded polynomial revision in the two blocks against it. A scalar
addition recurrence is not inherent in the result contract. No isolated
packed-divider price or general reassociation rule follows. Compare matched
loops with and without online tie detection before assigning its cost.

## Front-end delivery

**Measured.** Moving a 16-add loop start from offset 8 to 15 increased cost
from 3.322 to 4.007 cycles. Moving it from 24 to 31 decreased cost from
4.006 to 3.322. A fixed padding rule cannot explain both. [Placement pairs](README.md#measured-ryzen-profile-v1)

**Check the caller too.** With identical mapped bytes, moving the packed
caller's indirect call from offset 38 to 54 modulo 64 reduced the dependency
case's paired median time by 22.8%; count stayed flat. Buffer alignment alone
was ineffective. [Caller controls](README.md#packed-caller-placement) fix
function alignment across relinks, not internal offsets across code changes.
Do not charge this difference to the generated instructions.

**Model limitation.** On the same 144 supported training arms the chain and
stream model had 0.031% median error versus 64.65% for the count baseline.
But the 32 modeled add-layout arms alone had **13.21%** median error. The
model cannot distinguish placements. Sweep linked function entry and loop
start independently before attributing the effect to a delivery mechanism.
This is not holdout validation. [Coverage audit](README.md#ryzen-constraint-profile-v1)

## Filtering exact work

**Implication.** Use a cheap approximation to decide **when exact work can
be skipped**, not to relax the required answer. First identify the smallest
fact the next step needs. If a proven error interval lies entirely on one
side of a decision boundary, use that decision. If any lane is ambiguous,
replay the block exactly in the original order before committing its effects.

**Measured.** In the [Leibniz certificate trial](../blind/proof/synthesis.md),
a range check lets the compiler track prefix parity rather than the full sum
between rounding ties. Splitting a block into 32 contiguous runs lets each
SIMD lane advance one denominator stride. The synthesis used approximate
reciprocals and a packed minimum to flag blocks near halfway cases. At 50M
terms it took **0.161 ns/term** on the shared Ryzen. Median paired time was
12.9% of the scalar control and 68.9% of the fastest exact packed submission.
[Replacing division alone](../blind/proof/round-2.md) did not reliably help.

**Compiler transfer.** The trial times above are ReleaseFast proof-only.
With an [independently bounded filter](../grid-proof.md), the [Safe compiler](../grid.md#compiler-transfer)
used 7.56% of the saved scalar compiler’s paired cold time at 50M. Against
exact SIMD parity alone it used 64.6%, replaying 1.29% of attempted terms.
At 50k the filter did not engage. All images stayed byte-identical. This
supports the combined filter and lane layout, not a separate attribution to
one instruction, a runtime speedup or a worst-case latency bound.

## Evidence boundaries

- **Replay before rerunning.** From the project root, `just cost-evidence`
  verifies the original archive. `just cost-profile`, `just cost-calibrate`,
  `just cost-graphs`, `just cost-mixed`, `just cost-readers`,
  `just cost-consumers`, `just cost-depth`, `just cost-vector-depth`,
  `just cost-composition`, `just cost-slots`, `just cost-interior`,
  `just cost-spacing`, `just cost-endpoints`, `just cost-distance` and `just cost-roundtrip` each
  take a fresh output path. `just cost-crossed` takes a fresh prefix for two reports.
  The default inputs live in `../codec-trial-runs/`. No reservation or
  private seed is needed for these offline commands.
- **A qualified clock does not qualify every sample.** Only 54/128 contexts
  reached the pair minimum in the [striped interaction run](README.md#v3-striped-archive-128-contexts).
  The [isolated run](README.md#isolated-ryzen-run) admitted at least 23/24
  pairs in every context. Scheduling and interference both changed across
  experiments. Keep the screens; core reservation requires host approval.
- **Check existing diagnostics before building more.** [Interactions](README.md#p1--interaction-diagnostics-v3)
  cover mixed order, shuffles, boundary crossings, calls, fusion, vector
  transitions, readiness, aliasing and fanout. [Operand probes](README.md#p1--operand-diagnostics-v1)
  cover carry, partial writes and division. Verified outputs do not establish
  port assignments, queue sizes or calibrated lags. Diagnostics are not fit inputs.
- **Keep targets separate.** Do not pool Ryzen and [C8a](README.md#manual-amd-runner--separate-c8a-target)
  or use the [local LLVM Zen 4 fallback](README.md#p1--source-audit-2026-12-23)
  as Zen 5 evidence. No full-loop predictor or JIT selection rule is validated.

## Exact modular sums via fixed-point coefficients

On Ryzen 9900X, [ring controls](../bounds/ring/README.md) replaced two
reciprocal remainder sequences with two high products. At fixed table layout
and radix this reduced whole-call medians by 11.7–15.5% across eight cells.
For nonnegative weights, round each coefficient divided by M **up** to a
64-bit fraction. Wrapping sums followed by a high multiply by M recover the
exact residue when total weight times M is below 2^64. Signed weights need a
new proof. Account for the table footprint and fallback range separately;
this is not a general price for multiplication or a JIT policy.

The [source transfer](../ring.md#final-verification-after-review) shows the
other side of the trade: 2% behind the matched witness on the two cached
bands but 2.82× at length 4096. Never extend the cached result to uncached
lengths. One strict lower reciprocal per modulus can produce all the exact
upward fractions; check that the discarded error is smaller than 1/M.

The [23-region rescore](../blind/ring-v2/README.md) reverses the native
comparison. The submitted synthesis (not the compiler witness) took 6088 ns
per mixed call versus 12.33 for the bounded-replay operator. Its 2.19 ns at
t=1 is real but does not price constructing an uncached row. Evaluate table
coverage and the recovery algorithm before comparing local instruction costs.

The [revisions](../blind/ring-v2/revisions.md) replace per-call construction
with two or three anchors per length and bounded phase reconstruction. The
new synthesis takes 7.75 ns mixed but loses at t=1 and near n=t to the
three-anchor variant. The comparison changes several factors at once;
measure controlled variants before attributing differences to anchor count.

The [independent hybrid](../bounds/ring/full.md) trades an extra power digit
for eight direct rows. Compared with its uniform control, t=1 drops to
0.337× but fixed large lengths cost 1.013–1.039×. Equality in the prefix
reduces transition time to 0.733× the strict control. No single ordering
wins every control. Carry the full region vector, not a hot-path score.

The [full-domain lowering](../ring-v2.md) removed per-call recovery. The
original source image cost 1.10–1.13× the fixed-constant witness on mixed
inputs and 1.26–1.27× on prefixes. A position-independent base and dynamic
reciprocal corrections differ from constant specialization. This comparison
does not identify either change as the sole cause.

Batching the independent cyclic denominators and rolling powers cut cold
compilation 53–55% across 23 fixtures at identical bytes. Preparation still
costs 457–577 µs, far more than emission and mapping together. Charge the
full table to compilation even if only one length is used at runtime.

The [controlled swaps](../bounds/ring/gap.md) favor constant arithmetic,
not blanket outlining. The latter alone cost ~1% mixed. Late binding of
certified reciprocal, modulus and phase operands plus a split steady arm
cut mixed by 5.6–5.8% and prefix by 12–17% vs the frozen source image.
The witness still leads on both. Do not conflate a fixed division with
`n / t`: the dynamic quotient and remainder still share one divide.

At the new image, factoring phase-dependent coefficients out of the row
loop saved another 13.6–21.8% cold vs the first bound implementation. This
changes compilation, not the number of emitted runtime operations.

## Updating this record

When a result changes what we know, update the relevant phenomenon here in
the same commit as the experiment log. Give the target, operand shape, units,
control and source link. Separate observations from interpretations and name
the experiment that could distinguish remaining explanations. If evidence
reverses a conclusion, mark the old claim superseded and link its replacement.
Keep raw data, hashes and run chronology in the log, not here.
