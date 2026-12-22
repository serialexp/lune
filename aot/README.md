# Mahina — native compilation, working backwards

Status: experiment proposed; no compiler or native reference implemented here yet
Owner: Bart
Last updated: 2026-12-22

Start with the machine code we want to run. Measure it. Then work backwards
until we can explain how ordinary Mahina source could produce it. **Do not
start by designing an IR.** The first deliverable is a measured native
reference and a list of the facts that make it legal.

## Implementation status

### Done

- [x] **Isolate the experiment.** `experiment/aot` starts at `49819f0` in
  `/home/bart/Projects/lune-aot`. The tracing JIT continues independently in `lune`.
- [x] **Pick the first workload.** [SmallArray](../bench/small_array.lua) is
  already on the board and runs unchanged on Mahina, Lua and LuaJIT.

### Outstanding

- [ ] **0 — Establish the reference.** Validate and measure competing hand-written
  x86-64 implementations, both as kernels and as complete round trips.
- [ ] **1 — Explain the winner.** Record its disassembly, required facts, costs
  and counterexamples. Identify what changes with input size and CPU features.
- [ ] **2 — Reproduce it from hand-built IR.** Isolate instruction selection,
  register allocation and emission from frontend analysis. Account for each gap.
- [ ] **3 — Derive that IR from unchanged source.** Test against the interpreter,
  including inputs that invalidate each specialization.
- [ ] **4 — Test generality.** Repeat from the native reference on an unrelated
  workload. Measure which optimizations pay for themselves under a JIT budget.
- [ ] **Defer integration.** No changes to the live JIT path, new syntax, profile
  persistence, standalone ELF writer or replacement compiler CLI in this study.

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

### Charge discovery to the optimization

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

Bart, 2026-12-22: keep JIT development moving independently; work backwards
from measured native code rather than accepting a multiple of Rust time. Use
this branch to test shared optimization machinery with different budgets.
Whether the results justify changing the JIT is a later decision, not a
prerequisite for the experiment.
