# Mahina — native compilation, working backwards

Status: partial standalone compiler; the five historical kernel experiments are separate witnesses
Owner: Bart
Last updated: 2026-12-26

Start with the machine code we want to run. Measure it. Then work backwards
until we can explain how ordinary Mahina source could produce it. **Do not
start by designing an IR.** The first deliverable is a measured native
reference and a list of the facts that make it legal. Reproducing that code
from unchanged source starts the last stage of **every workload round**:
[reduce time to the same code](#time-to-the-same-code) in AOT, then record what might
transfer to the independently developed JIT.

## Implementation status

### Done

- [x] **Isolate the experiment.** `experiment/aot` starts at `49819f0` in
  `/home/bart/Projects/lune-aot`. The tracing JIT continues independently in `lune`.
- [x] **Pick the first workload.** [SmallArray](../bench/small_array.lua) is
  already on the board and runs unchanged on Mahina, Lua and LuaJIT.
- [x] **0 — Establish the packed reference.** Twelve x86-64 payloads, four
  round-trip layouts and an independent length sweep. See [results](results.md).
- [x] **1 — Explain the winner.** Recorded the instruction sequence, required
  facts, counterexamples and size-dependent results on one Ryzen host.
- [x] **Offline selector.** [Generate and verify 48 alternatives](cost/README.md#offline-native-selection-v1)
  with interchangeable dependency and count scorers.
- [x] **2 — Reproduce the packed round trip from hand-built IR.** [Scalar effects,
  vector selection and allocation](cost/README.md#hand-built-packed-ir) reproduce all
  48 selector entries. The callable ABI helpers remain handwritten.
- [x] **Direct emission.** [Machine IR, allocation and Zig encoding](cost/README.md#direct-native-emission)
  produce the same 48 bodies modulo relocation. Assembly remains a test oracle.
- [x] **3 — Derive that IR from unchanged source.** [Bounded partial evaluation](cost/README.md#source-specialization)
  infers private storage, lowers one symbolic iteration and tests native results
  against the interpreter. Unsupported chunks are diagnosed, not interpreted.

- [x] **4a — Repeat from native code.** [Alternating quotient folds](grid.md)
  reproduce the complete measured grid image from unchanged function source.

- [x] **4b — Pi, AOT compile speed.** [Exact parity and certified filtering](grid-proof.md)
  preserve the frozen images, including all 1,152 bytes at 50M.
- [x] **4c — Pi, tighter budgets and JIT notes.** [Cold comparisons and limits](grid.md#compiler-transfer)
  distinguish typical cost from worst-case work. No JIT implementation or simulation.

- [x] **5 — Changing private arrays.** [Loop ring](ring.md) lowers pure
  reductions and a cyclic overwrite from unchanged source to the measured
  [fractional witness](bounds/ring/README.md), with both arguments dynamic.

- [x] **5b — Ring compilation speed and JIT notes.** [Matched cold runs](ring.md#final-verification-after-review)
  preserve the 57,248-byte image and separate the uncached recovery cost.

- [x] **5c — Ring full-domain trial.** Steps 5/5b describe v1 only.
  [V2 transfer and cold compilation](ring-v2.md) cover 4096 lengths and
  23 regions. Batch inversion cuts cold compilation 53–55% at fixed bytes.

### Outstanding

`just aot-compile path/to/script.lua` builds the tools and invokes
`.zig-cache/aot-compile path/to/script.lua`. It writes `path/to/script`
(exclusive, no overwrite). Linux x86-64 only. No interpreter, dynamic loader,
external compiler, workload selection or source lookup in the emitted ELF.
The [standalone path](whole/README.md) lowers production bytecode, **not** the five witness
analyzers. Unsupported reachable operations are compile errors, not fallback.

Neither the narrow modular recurrence nor the alternating quotient replacement belongs in the standalone compiler.
The experimental driver is now `.zig-cache/aot-witnesses`. Its measurements
are targets, **not standalone coverage**. `aot-recheck` compares this historical
driver; passing it does not establish whole-program compilation or parity.
`just aot-whole-check` compiles renamed copies of all five unchanged scripts,
then requires stdout, stderr and status parity with no source or tools on PATH.
The five-script gate covers 54 invocations. No live JIT changes.

## Shared compiler recheck

For every shared compiler change, on the same x86-64-v3 Linux host:

```sh
just aot-baseline .zig-cache/before-change
# Edit the compiler. Run correctness gates separately from measurements.
just aot-recheck .zig-cache/before-change .zig-cache/after-change 3
```

Use fresh directories and only trusted local snapshots. Both recipes build
first. Each captures a standalone Safe compiler, revision, working-tree status,
toolchain, architecture and fixture contract. A report directory can itself
be the next baseline. Use a durable directory under `~/Projects/` for evidence
that must survive clearing the build cache. No checkout, private seeds,
provider access, or submitted code. Budget ~50 MiB per report for the current
matrix, including images; one process at a time, fixed sample counts, no
per-item heap work inside the native batches.

Read `summary.txt` for paired B/A medians [min,max] (below one is faster),
`details.txt` for absolute timings, stages, sibling activity and deterministic
changes. `samples.txt`, `batch-*.txt`, the two audit trees and images retain
raw evidence. `A` is the saved compiler, `B` the newly built one. Both are
measured now, pinned to the same CPU, alternating AB/BA. Inspect `status.txt`:
a revision alone does not identify an uncommitted build.

- SmallArray: verify and compare all 48 alternatives under both scorers,
  including rank, estimate, bottleneck, instruction count, entry/end and
  emitted bytes. Time both selected programs at 1M rounds plus the 1–16 word
  count-scored variants at 65,536 rounds. The dependency model abstains on
  those variants; the source tests check this explicitly.
- Scalar nested loop: time derivation and 60,000-trip transform evaluation;
  check the transform itself. There is no native image for this path.
- Pi: 50k, 5M and 50M terms, filtered proof including replay counters.
- [Private mark rank](rank.md): 14 cold fixtures, including three public
  representatives (not substitutes for mixed execution). `just aot-profile
  <fresh-directory> 3 "" rank` checks the complete zero-based image.
- Ring v2: 23 cold fixtures and 23 separately timed execution distributions.
  Use the **batch** rows for execution conclusions, not the single cold call.
  The public stream uses the existing independent oracle, warmup, 13 samples
  of 256 calls and 16 process pairs. Its caller is built into the Safe tool;
  compare within this matrix, not against another harness's absolute times.

Each cold fixture uses 12 fresh process pairs, source in memory through mapping
(or scalar derivation), then one run. Never pool rows. Wrong answers, unstable
work within an arm, malformed samples, missing rows and incompatible snapshots
fail the check. Intentional image changes are measurable: `image` flags a
between-arm change, `off-pin` a departure from a frozen Pi/ring reference.
Investigate these and changed selection, allocation or proof counts before
accepting a change. Do not repin automatically. Timings are evidence, not test
thresholds. Keep `just aot-test cost-test test` and workload-specific gates;
this is not a replacement for the full-domain native trial or private holdouts.
Extend [the registry](cost/recheck_cases.mah) and [tests](cost/test_recheck.mah)
when adding a transferred workload. Capture a fresh baseline with the new
contract before changing compiler behavior.

## Offline optimizer

[Design 90](../docs/design/90-native-cost-graph.md) defines the offline
measurement, bounds and selection study. [The compiler](compiler.zig) runs
entirely in Zig. Neither scoring policy requires the calibration archive.

```sh
just aot-run bench/small_array.lua 50000                  # print only the result
just aot-source bench/small_array.lua 50000 <fresh-directory> both
just aot-compile-bench                                   # compilation only
just aot-direct <fresh-directory> both                    # audit hand-built IR
just aot-direct-check <fresh-directory>                   # independent judge
```

From a Zig root in this tree, import `aot/compiler.zig`, call
`var exe = try compiler.compile(gpa, source, .{});`, `defer exe.deinit();`,
then `try exe.run(rounds)` as often as needed. The root supplies `jit_unwind`
as in `build.zig` and installs its `debug`. Provide sentinel-terminated source
and a positive u32 round count. Source and profile need not outlive compilation.
See [compiler boundaries](cost/README.md#in-process-zig-compiler) for the
scorer interface, supported inputs, scratch budget and audit workflow.

Check [CPU findings by phenomenon](cost/FINDINGS.md) for measured effects,
failed assumptions and outstanding questions before planning new experiments.

## What we are trying to learn

The existing [trace compiler](../docs/design/05-native-codegen.md) starts with
observed execution. By the time we see a slow instruction sequence it can be
hard to tell where the opportunity was lost. Did the frontend discard a fact?
Did the optimizer fail to use it? Did the allocator spill the result? Or did
we spend more observing the program than we saved compiling it?

Work backwards through those questions. For each important instruction or
missing instruction, identify the lowering, the required facts, their scope
and the cheapest sound way to obtain them. Keep this explanation alongside
the reference so a regression can be localized without guessing.

## First experiment: SmallArray

The source changes one byte per round, decodes a big-endian count and ten
32-bit words, re-encodes them, checks every byte and accumulates a checksum.
It reuses three dense tables. Keep that workload intact. Also expose the
individual kernels to a harness with runtime inputs and observable outputs.
A fused round trip is not a measurement of an independently callable decoder.

1. Use the existing [x86-64 encoder](../src/x64.zig) from Zig on Linux. Start
   with scalar loads and byte swaps. Compare `movbe`, unrolling and vector
   shuffles where supported. Include dispatch, tails and short inputs in the
   appropriate measurements. Follow the [native code mapping and unwind
   rules](../AGENTS.md) for executable memory.
2. Check results, failure returns and buffer mutations against Mahina, not
   just against another implementation of the same round trip. Include known
   endian vectors, empty and truncated inputs, inconsistent lengths, maximum
   count, and sizes on either side of vector boundaries. Never read past the
   buffer, even if the extra lanes would be discarded.
3. Vary inputs and lengths outside the fixed board case. Hold the observable
   contract constant across contenders. Report a raw packed-buffer kernel
   separately from the cost of obtaining that layout from Mahina tables.
   Count any conversion, guards and dispatch in the end-to-end comparison.
4. Record CPU/features, revisions, build flags, input distribution, raw samples,
   disassembly and results. Interleave repeated runs; report median and spread
   at the board's 50,000 rounds and at one million. Separate cold start,
   compilation, warm execution, code size and allocations. No per-round heap
   allocation in the reference. Timing belongs in benchmarks, not test gates.

The target is **1.00×**: generated time divided by best known native time for
**the same contract, inputs and machine**. Report uncertainty. If generated
code wins, investigate and update the reference. A measured winner is not a
proof of optimality. Rust, LuaJIT and current Mahina are independent comparisons,
not a ceiling or an allowance to be slower.

## From instructions back to facts

For example, replacing four indexed reads and arithmetic with one load and a
byte swap requires more than recognizing multiplications by 256:

| Required fact | Evidence to look for | What would invalidate it? |
| --- | --- | --- |
| Four consecutive bytes exist | Length checks plus induction range | Short input, overflow, a hole |
| Logical reads are raw byte loads | Dense storage, correct physical lane, no observable lookup effects | Repacking, missing keys, metamethods |
| Arithmetic is a byte permutation | Operand ranges and Mahina numeric semantics | Non-byte values or different rounding |
| Stores preserve the result and storage | Output capacity, lane width and presence information | Widening a zero-filled table on its first large write |
| Reordering is legal | Disjoint ranges or a dependence proof | Aliases, intervening calls or visible partial writes |

[Packed arrays](../src/array.zig) already carry useful information. A table
full of zeroes is **not** evidence of a stable 32-bit destination. Establish
representation stability before retaining a pointer across stores. Test both
sides of every condition. No source-name, literal-size or benchmark recognition.

## One optimizer, different budgets

The hypothesis is that static analysis and runtime specialization can feed the
same transformations and direct machine-code emitter. Do not force either to
use today's trace layout. Start with the smallest representation justified by
the measured code. No LLVM, generated Zig or external assembler in the path
from Mahina source to machine code; this does not constrain how Zig itself is built.

- **Proven facts** hold over a documented region. Track which writes, calls or
  control-flow joins kill them. AOT can omit checks only while the proof holds.
- **Guarded facts** require validation before use. Prefer one entry check when
  the region preserves the fact. On failure take a correct generic path;
  after visible effects, resume at the correct state rather than replaying them.
- **Observations** guide profitability, never correctness. Seeing only bytes
  so far does not prove the next argument is a byte array.

Share transformations, not necessarily the schedule. AOT can afford deeper
analysis and variant search. A JIT can skip or bound expensive passes, but
cannot switch off a prerequisite proof or recovery obligation. In the initial
AOT subset, diagnose unsupported cases explicitly rather than silently timing
an interpreter fallback.

### Time to the same code

Use [trial gate 6](../.claude/skills/aot-native-trial/SKILL.md) after the
compiler reproduces the measured target. Pin the baseline revision and image
**before** changing the compiler. Measure cold compilation from unchanged source
in memory to a registered callable image. Report preparation, cache fill and
warm reuse separately.

1. Profile the baseline by stage, from analysis and proof through selection,
   emission and mapping. Identify the dominant work and a countable proxy.
   State the budget, predicted improvement and what would disprove it before
   changing the algorithm. Include the largest supported and rejection cases.
2. Try to remove that work without weakening the proof. Measure matched
   before/after runs on the same host, build settings and inputs. Report
   median and spread, work counts and memory. Show cold costs even if reuse
   helps. Never substitute a precomputed answer or an uncharged offline pass.
3. Recheck the image modulo relocation, observable results, rejection and
   recovery, and matched execution cost. Keep timing out of correctness tests.
   Record the change retained or rejected, remaining bottleneck and why further
   work would or would not change the decision. A measured miss is useful;
   a missing measurement is still open.

If the same target remains too expensive, keep that result visible. Compare
other code shapes separately on total cost and break-even call count, not as
compile-speed wins. A new best execution target goes back through source
reproduction and the AOT compile-speed pass.

### Record potential JIT applications

For each workload, use the measured AOT stage costs and work bounds to say
which transformations could fit tighter budgets, what optional search could
be skipped and which proofs remain mandatory. Record the input facts a JIT
would need, possible guards, recovery obligations and unknown costs. If no
transfer looks plausible, explain the blocker. Do not implement or simulate a
JIT pass here. These notes are for later integration, not performance claims.

### Future JIT evaluation (outside the AOT round)

Before adding a counter, name the decision it changes. Prefer facts already in
object metadata. Otherwise sample during warmup, retire profiling when the
specialization installs, and bound retries for unstable inputs. Keep optional
diagnostics separate from required guards. Aim for **zero profiling updates**
on the stable native path; verify with disassembly and countable tests.

Compare profiling off, observation only, and specialization enabled. Measure
short-lived, stable and alternating inputs. Charge observation, compilation,
guards, exits and recompilation against time saved over the whole run. A faster
inner loop that loses overall is not a reason to enable a pass in the JIT.

## Decisions

Bart, 2026-12-26: candidates cannot narrow the domain. Score both bounds and systematic interior samples for every independent input, not only board cases. Report regions separately.

Bart, 2026-12-25: every workload includes an AOT compile-speed pass and a
record of potential JIT applications. JIT development continues independently.

Bart, 2026-12-22: keep JIT development moving independently; work backwards
from measured native code rather than accepting a multiple of Rust time. Use
this branch to test shared optimization machinery with different budgets.
Whether the results justify changing the JIT is a later decision, not a
prerequisite for the experiment.
## Independent submissions

See the [manual trial operator notes](blind/README.md). Only the exported
two-file packet goes to a fresh participant. Prior results are not blind.

## Running the packed experiment

On Linux x86-64 with the pinned Zig, run `just aot-test`, then `just aot-bench 3`
(replace 3 with an available logical CPU). Build and run on the same host:
`-mcpu=native` selects the supported instruction sets. `just test` remains the
independent VM gate. Neither the reference nor the experiments enter the VM.

- [Kernels](kernels.zig) emit the payload routine by hand. `scalar` is the
  baseline; `movbe` changes only the load/swap. `unroll4`, `ssse3` and `avx2`
  run full blocks then a scalar tail. Names ending in `10` check the count,
  use a straight-line ten-word body and fall back to scalar otherwise.
- [Harness](../aot.zig) uses Zig for validation, call sites, equality, checksum
  and timing. Only the emitted payload instructions are independent of Zig's
  optimizer. The same mapped function runs in both directions. The buffers
  are reused; generation and mapping occur once per variant, not per call.
- `payload` measures independent, cache-hot throughput, not latency. Read at
  offset two from a 64-byte boundary (wire payload), write to an aligned
  destination. Use edge words, then a multiplicative word sequence to make
  block swaps observable. `roundtrip` uses the board mutation and a
  whole-buffer comparison. `split_compare` changes only the comparison to
  2 + 32 + 8 bytes. `wide_store` additionally writes the known first word
  instead of one byte. That's legal only with the board's invariant low bytes;
  it is not a general replacement for a byte store. `matched` keeps the wide
  store and compares 2 + 4 + 4 + 16 + 16 bytes, following `split10`.
- Output goes to stderr. `code` rows contain variant, byte count, one-off
  emission + mapping time (ns), then instruction hex. For disassembly, decode
  the hex with `xxd -r -p` and use `objdump -D -b binary -m i386:x86-64 -Mintel`
  on the resulting file. Timing rows give total nanoseconds per batch, not
  per word. Each group rotates variant order, discards one warmup per variant
  and reports 13 thread CPU time samples. Setup of the three board buffers is once per batch.

## Review — 2026-12-22

Codex and Antigravity both flagged the difference between a byte/word kernel
and a table operation. Adopt separate baselines. The first experiment accepts
**disjoint, dense `u8` and `u32` buffers**; length checks precede all writes.
The two directions share the same byte reversal on little-endian x86. A
materialized round trip must write both destinations and check all 42 bytes.
A fused implementation would need its own measurement, not this denominator.

There is no unsigned 32-bit Mahina table lane: a zero-filled destination can
widen through signed lanes to `i64`. A later table-facing measurement must
include first widening, steady-state `i64` traffic, one-based indexing,
presence, logical length, range and alias guards, and any packing/write-back.
Do not treat out-of-domain numbers as truncating stores. Exercise the original
board functions with holes, non-byte inputs, aliasing and out-of-range words
when adding that adapter. It is deliberately outside this packed experiment.

Adopt the proposed boundary tests, guarded buffers, CPU gating and aligned
shuffle mask. Keep new encodings local to the experiment. Vary layout and
compare strategy to investigate store forwarding, without claiming a cause
from timings alone. Fixed-size sweeps measure predictable dispatch; they do
not estimate mixed-size branch prediction. Report those separately if we
select a dispatch policy. Keep compilation and mapping outside the hot loop.
Post-implementation review: both reviewers identified the alignment difference;
the sweep now uses the wire offset. Codex's repeated-block concern prompted the
word pattern above. Antigravity's checksum concern is handled by explicitly
rejecting uncalibrated round counts. Independent calls and native-only CPU
selection are intentional: this is a throughput test on the build host, not a
portable binary. The materialized board supplies the dependent comparison.
