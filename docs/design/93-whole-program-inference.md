# 93 — Whole-program inference before representation selection

Status: draft, not implemented; diagnostic references only, review pending
Owner: Bart + AOT team
Last updated: 2026-12-28

## Implementation status

### Done

- [x] **Diagnosis.** [Six whole processes](../../aot/diagnosis/assembly.md), assembly controls and public differential checks on experiment/aot. Not trial evidence.

### Outstanding

- [ ] **Review.** One design review round before trials. Resolve findings with counterexamples and tests.
- [ ] **Phase 1.** Trial proof transport, dense storage and local entry alternatives; implement only admitted rules.
- [ ] **Phase 2.** Trial shape, alias, lifetime and call specialization, including generic object recovery.
- [ ] **Phase 3.** Trial loop and instruction selection across calls; measure compile time to the same image and document JIT candidates.
- [ ] **Outside validation.** At every phase bind unseen results and non-wins to the candidate manifest; never promote a fixture-specific win.

## Why this exists

The current compiler commits too early. `aot/whole/compile.zig:45–66` attempts
constant execution, lifts mutable registers, plans storage, then solves summaries
and types. `facts.zig:71–89` loses facts at table, field, cell and global reads.
`registers.zig` needs agreement across callers; `summaries.zig` joins unknown
calls globally. A table crossing is not evidence of dynamism.

Route and sensor cost 265.506 and 76.034 ms AOT. Replacing the representation
and using direct scalar code brings them to 8.833 and 8.230, then scalar loop
work to 5.673 and 1.927, then SIMD to 0.816 and 0.405. These are sequential
controls, **not** isolated attribution. Merge's 147342 KiB is four long-lived
arrays, not a temporary-object problem. Counter executes 8192 indirect calls to
two statically distinguishable closures. Even where AOT beats JIT it is far
from the assembly. Optimize representation first, not the fallback allocator.

## Goals and boundaries

AOT owns a closed set of source bodies, not closed input values. Every reachable
operation must have a native implementation, including the locally generic case.
No VM, interpreter, JIT, support library or profile oracle. A missing semantic
implementation remains a precise compile refusal; it is not a reason to drop a
path. Being slower than the JIT on any program is a defect to explain; the target
is the best measured assembly, including startup, memory, code size and calls.
No fixture names, board limits, argument constants or cached answers in proofs.
Compilation is a separately measured product cost. Doc 91 defines observable
objects, order, errors and frames; this replaces its **default representation**,
not its semantics. No live JIT work.

## One semantic graph, then choices

1. Decode production bytecode once into reachable blocks and ordered effects.
   Assign dense IDs in prototype/PC order. Preserve source spans, call/return
   counts (including open tails), close edges, handlers and error precedence.
   Build pruned block arguments for live definitions using sealed-block SSA;
   keep one pending argument per (block, slot), simplify trivial cycles. Model
   globals, cells and storage separately from scalar definitions. Never copy a
   full register or heap map per instruction. Constant execution becomes a
   bounded pure-subgraph fold; effectful calls cannot disappear by running
   them at compile time.
2. Each definition has a finite kind set (bottom = no reached producer, top =
   any), exact constants where equal, signed interval, possible nil, up to four
   allocation or target IDs, and provenance of supporting guards. Distinguish
   integer and float, NaN, negative zero, exact conversion and wrap. Join by
   union/hull; after two growing loop intervals widen to the full kind range;
   recover induction bounds separately via checked inequalities. Fifth target
   widens only that set. A phi never intersects facts from alternative paths.
   Uninitialized **language** values are nil, never lattice bottom.
3. Represent a site by prototype, allocation PC and bounded caller context.
   A repeated site denotes multiple identities, never one object. Track up to
   16 named fields per site, an indexed element union, must-present fields,
   initialized index intervals, length/order observers, metatable state and
   escape class. Only a singleton non-summary object with dominating store and
   no intervening may-alias mutation permits strong update. Otherwise add
   possible types and invalidate must-presence for possible deletes. Merge
   presence by intersection. Unknown keys overlap named and indexed locations
   after exact numeric key normalization. Retain a wildcard component even for
   known fields; unknown reads include all possible matching writes.
4. Solve reachable edges, values, effects and call targets together. Store
   def-use and reverse summary dependencies in flat adjacency lists with a
   deduplicated work queue. Memory versions per abstract location carry
   definition and kill edges; use a shared wildcard epoch for unbounded aliases.
   At a new alias or call edge revisit dependent reads, including earlier loop
   visits. Track globals as named root cells, captures by **cell identity**,
   not source name; closing a loop variable makes a fresh instance. Unknown
   calls may mutate reachable arguments, captures, globals and transitively
   exposed aliases, invoke callbacks, collect, throw and observe order. Use
   a single conservative summary for this case, not a Cartesian call graph.
   Recursive SCCs iterate to a fixed point. Only finalize proofs after closure;
   no emitted choice may rely on an in-flight optimistic summary.
5. Record a proof per choice: source IDs, dominating predicates, read versions,
   effect/alias exclusions, lifetime and failure continuation. Verify independently
   over the frozen graph. Materialize abstract descriptions only at representation
   boundaries. Legal alternatives feed doc 90's dependency graph and scorer;
   scoring never grants legality. Stable IDs break ties, never addresses or time.

## Choices and local failure

| Choice | Required proof | Failure or counterexample | Compile work |
|---|---|---|---|
| Unboxed int/float/bool array | all writes agree, size and byte products checked, dense initialization dominates reads, no observable alternate keys/order/identity | hole or nil write needs presence bits or generic site; mixed int/float cannot silently coerce >2^53 | one write/read dependency per access; affine recurrence check per loop |
| Record / array of records | fixed fields, consistent presence, receiver identity and method resolution, no observable interior pointer or escaping row identity | dynamic key, alias between rows, metatable change or iteration exposes order: keep stable headers or generic site | bounded field map and users; layout once per shape |
| Global, parameter, result, capture | every reaching write/return, arity and close accounted for, including implicit nil and ignored/open results | overwritten binding, sibling closure write, unknown tail: widen only affected cell, component or tail | changed summary edges; bounded contexts |
| Direct call / inline | singleton target or guarded small set, argument protocol, environment and effects known | same prototype with different captures still needs correct environment; unknown target goes to native generic entry | at most two specialized contexts per body plus generic, no recursive inline |
| Scalar, stack or region object | no identity observation or address escape for scalar; stack lifetime dominates last use, bounded size and depth; region reclaimed only after every alias dies | store to older region, captured return, backedge retention or unbounded recursion: allocate in longer-lived class from creation | reverse reachability from sinks, monotone escape joins |
| Fused or vector loop | range, no loop-carried conflicting alias, exact rounding/wrap, no reordered visible effects or faults, tail masks safe | callbacks, signed-zero-sensitive reduction, alias or possible early error: retain original order and scalar body | one dependency walk plus capped candidate search |

### Boundaries are explicit code, not deoptimization

Evaluate inputs once in language order. At a numeric loop entry classify start,
limit and step **after** evaluating all three. Use the tier-zero conversion and
error ordering, including invalid and zero step, direction, empty ranges,
integer endpoint overflow, mixed precision, infinities and NaNs. Dispatch once
to integer or float induction or the native fully general path. A type proof is
not a range proof. The public `numeric_for_tonumber_argv.lua` refusal is a test
of this rule, not a special case for argv. Also test field, call, parameter and
mutable capture inputs, descending loops and captured header close on break.

Hoist a guard only if all dependencies are invariant and moving it cannot expose
an otherwise unexecuted fault. Use nonthrowing version tests, preserving the
original error PC on the slow path. For matrix indexing prove nonnegative n,
checked n², total byte size and every row interval; a failed predicate selects
ordinary semantics, not a diagnostic MAX_N rejection. Derive coverage by induction
on all exits, including breaks, exception paths and partially filled rows. An
unproved individual read returns nil or faults as required, not an unchecked load.

Select layouts **before allocation**. If an alias may later require a different
layout, choose a stable handle plus a general layout from the start unless a
non-effectful entry guard covers its entire lifetime. No copying a private row on
one path while another alias retains the old storage. Box scalars at dynamic
edges with exact payload/tag, preserve shared identities and order, and unbox
only after successful checks. Do not restart after writes, calls, IO or allocation;
branch at the current operation with completed operands. For a loop carrying a
mutable object across an unknown callback, use conservative storage and reload
versions at that point. Keep unrelated arrays typed. Conditional materialization
requires an independently checked recipe for **every** live alias, root and cycle;
v1 does not speculate on this. Regions clean up on normal return, break and
error unwind. At safepoints map every live pointer including derived bases,
region-to-heap edges and boxed call spans; no raw interior pointer survives a
relocating operation. Preserve identity allocation order wherever observable.

Known pure methods on immutable strings can fold only with known library binding,
encoding, pattern and error behavior and bounded output. Otherwise dispatch to
the same native string semantics; ASCII is not assumed for dynamic input. Lift
loop-invariant fields and simplify recurrences through direct calls only after
effect and alias closure. Preserve exact integer wrap and floor division; no
floating reassociation on evidence of typical finite input. No vector instruction
without a target feature contract or guarded scalar alternative.

## Compile budgets and verification

Proposed **work limits, not performance claims**. Let N be reachable instructions
plus CFG edges and explicit operands, including actual call arguments. Use arenas,
flat sparse tables and reused worklists. Baseline decoding, conservative locations
and generic lowering must not depend on optional proof. Charge every extra edge,
phi operand, target visit, interval operation, cloned op and graph comparison.

- Cap optional dependency and phi storage at 16N entries and optional solver
  visits at 128N; up to 32N more operations for layout/loop alternatives. On
  exhaustion discard incomplete proofs for the affected dependency closure;
  if closure cannot be established, invalidate the entire pending optimization
  partition. Never treat a truncated target set as complete. Generic lowering
  uses original mutable slots when even pruned SSA would exceed its allowance.
- Bound additional inline/specialized code to N/4 instructions and 64 KiB of
  incremental text per image, whichever comes first; ensure outlining remains
  available. Bound optional scratch to 512N bytes plus 64 KiB. Saturating charged
  counters, fallible allocation, checked products and deterministic queue order.
  No per-object allocation in the analysis loop; bounded maps spill to top.
- Measure cold source-to-image and per-stage CPU, peak/live allocation and
  output hashes separately from execution, Safe and Fast. Start with a frozen
  prechange compiler, same-output baseline, and predicted improvements. Report
  compile regressions per script; no masking a loss by pooling. Measure large
  adversarial CFG joins, mutually recursive callers, 17+ fields, many aliases,
  and a million straight-line operations. Assert counters, not elapsed time.
  Tune caps only through trials including the compile-time gate.
- Differential tests: compare all exits, errors, line numbers, output and
  iteration order against tier 0. Cross forced generic, specialized, budget-zero
  and guard-failure paths. Inject an effect just before a failing guard to detect
  replay. Include mutated globals, alias writes through callbacks, nil deletion,
  NaNs, signed zero, >2^53 integers, cyclic identity, reentrancy and GC stress.
  Verify disabled transformations, assembly audit, cold/warm/mixed runs, peak
  bytes, syscalls and binary size. Record all cases slower than JIT, including
  compile cost and a concrete next experiment.

## What survives in `aot/whole`

- Keep source and production bytecode entry, spans, diagnostics, ELF packaging,
  code maps, census, parity and process harnesses. Keep x64 encoding and effect
  contracts, **not** automatic admission of any emitted sequence.
- Split `lift`/`ir` into semantic CFG and physical lowering; mutable IDs remain
  a generic backend only. Replace `facts` row joins, `summaries` single indirect
  join as default, early `extent` ownership choices and `registers` global homes
  with sparse proof, context summaries, lifetime/layout selection and live-range
  allocation. Reuse reverse dependencies, checked arithmetic and loop recognizers
  only as verified general predicates. `lower` stops being a second evaluator
  on the mandatory path. `roots` consumes final liveness and layout, not pre-proof
  tags. `emit` consumes selected operations; it does not infer legality.
- `abi`, `calls`, `environment`, `globals`, `iteration`, `heap`, `tables`,
  `table_*`, `storage`, `machine`, `typed`, `math`, numeric/text and output
  machinery are semantic references and candidate generic paths only. Keep
  fallback capability, not the present one-mapping-per-growth policy, universal
  tag traffic or prebuilt text leaves. Untrialed code remains untrialed.

## Phasing and decisions

Bart, 2026-12-28: assembly references, C/assembly entrants, whole programs,
no performance-sensitive landing without complete trials. Steering held the
allocation packet. One review round first. Then phase 1 establishes a proof
boundary and dense array entry alternatives; phase 2 addresses identity, calls,
shapes and fallback allocation together; phase 3 tests cross-call loop choices.
Each independently performance-sensitive rule goes through the full skill in
order, including bounds, outside validation, compile speed and JIT notes. No
provider contact or private scoring follows from this document alone. Compile
budgets, optimal layouts and transfer wins are hypotheses to settle in those
trials, not authorizations to edit the compiler.

## Review

Pending steering review route. No implementation or invitations before review.
