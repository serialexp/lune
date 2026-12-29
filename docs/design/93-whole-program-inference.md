# 93 — Whole-program inference before representation selection

Status: implemented — Phases 1, 2 (2A, 2B, 2C) and 3 sealed (93 legacy operations/leaves remain untrialed)
Owner: Bart + AOT team
Last updated: 2026-12-30

## Implementation status

### Done

- [x] **Diagnosis.** [Six whole processes](../../aot/diagnosis/assembly.md), assembly controls and public differential checks on experiment/aot. Not trial evidence.
- [x] **Review.** Round 1 of 1 completed; all 13 findings addressed in the design.
- [x] **Phase 1.** Sealed jointly via `dense-alloc-v1` (14 deltas, 23/23 unseen private) and `dense-loop-v1` (324 deltas, 67/67 unseen private) in `1c6c19c0` (90/90 private pass, 0 JIT losses, 0 private regressions; 93 legacy operations/leaves remain untrialed).
- [x] **Before Phase 2 trials.** Measured retained keyed records (`retained_records`) and short-lived table churn (`churn`, plus stack-struct control `churn_stack`) against handwritten x86-64 whole programs in [assembly.md](../../aot/diagnosis/assembly.md) ([phase2-prereq.tsv](../../aot/diagnosis/phase2-prereq.tsv), [phase2-effects.tsv](../../aot/diagnosis/phase2-effects.tsv)). Not trial evidence.
- [x] **Phase 2A (`record-shape-v1`).** Sealed in `df3caead` (273 covers, 49/49 unseen private pass, 0 JIT losses, 0 private regressions; closed-shape records, AoS + hot/cold retained arrays, scalar replacement).
- [x] **Phase 2B (`call-closure-v1`).** Sealed in `abf9b897` (414 covers, 50/50 unseen private pass, 0 JIT losses, 0 private regressions; lifetime-only capture cells & flat AoS slabs, guarded <=8-target dispatch, register-packed multi-returns, tail-call jumps, bounded inlining with tracebacks, preheader all-int loop versioning, inline tagged `%`/`//` magic-multiply).
- [x] **Phase 2C (`table-fallback-v1`).** Sealed in `644bdd2e` (324 covers, 43/43 unseen private pass, 0 JIT losses, 0 private regressions; `1.25×–4.66×` warm, `1.26×–4.83×` cold, `1.7×–407.7×` smaller RSS, `5–42` vs `59–1,419` syscalls; 100% lifetime-based dynamic tables with zero tracing GC — 64 B stable headers, 9 B/entry split dense integer arrays, 18 B/slot AVX2 SwissTable hash parts with 6-slot inline micro-tables, stack-promoted loop/helper reset-in-place scratch, monotonic TableArena slabs with unique-owner overwrite drop, GP-only LoopRegCache + hoisted dense arrays, integer-specialized loop versioning, branchless exact floor `%`/`//`, and explicit refusal of unproved cycles/lifetimes).

- [x] **Phase 3 (`cross-call-loop-v1`).** Sealed in `c8473d53` (674 covers, 53/53 unseen private pass across all 6 regimes + 43/43 boundary/semantic/error-parity checks including 6/6 `error_traceback_exact`, 0 JIT losses, `1.16×–13.43×` warm, `1.24×–13.45×` cold, `9/10` beating Phase 2C `previous`, Peak RSS `192–1,728 KiB` vs JIT `5,904–15,888 KiB`, 0 `tier0`/`jit` regressions; cross-call effect/alias hoisting, scalar replacement, loop-invariant field/array caching, exact-bit AVX2 IEEE-754 float reductions without FMA/reassociation, branchless exact floor `%`/`//` & selective `cmov`, bounded all-int loop versioning with flat-frame inlining & register caching; Gate 6 adversarial/determinism audit `GATE6_AUDIT_OK`; determinism/replay-safe JIT transfer candidates documented in `aot/trials/records/cross-call-loop-v1/rule.md`).
- [x] **Outside validation.** All 10 cohorts across Phases 1–3 (`cli-startup-v1`, `cli-print-v1`, `cli-number-v1`, `cli-arith-v1`, `dense-alloc-v1`, `dense-loop-v1`, `record-shape-v1`, `call-closure-v1`, `table-fallback-v1`, `cross-call-loop-v1`) independently scored on unseen private holdouts, bound to candidate manifests, and attested in `aot-open-corpus` (latest `d1f4a4cb`).

### Outstanding

None for Doc 93 Phases 1–3 (93 legacy operations/leaves remain untrialed in `aot/trials/ledger.tsv`; 3 pre-existing sealed-module follow-up bugs are tracked in `TODO.md`).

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

AOT owns a closed set of source bodies, not closed input values. No VM,
interpreter, JIT, support library or profile oracle. **Trial-gated refusal**
applies to every alternative below, including cold edges and budget recovery.
Emit neither specialized nor generic code unless the exact implementation and
its required dependencies are `trialed` at their current digests in
`aot/trials/ledger.tsv`. A source seal is necessary, not proof that an arbitrary
arm is covered. Check every reachable edge before publication. An unadmitted
specialization can be omitted; a needed generic path must itself be trialed or
compilation refuses with **op + line + `untrialed generic fallback`**. Never
drop the edge or silently enable `g.general=true`, mmap-per-growth or boxed-tag
machinery. Unimplemented semantics also refuse at their source location.

On **any** accepted program, losing to native JIT in either `warm_ns` or
`cold_ns` is a **blocking PROCESS FAILURE**. Neither averaging other wins nor a
ledger `reason` waives it. Only Bart can override. The target is the best
measured assembly, including startup, memory, code size and calls.
No fixture names, board limits, argument constants or cached answers in proofs.
Compilation is a separately measured product cost. Doc 91 defines observable
objects, order, errors and frames; this replaces its **default representation**,
not its semantics. No live JIT work.

### Memory model and explicitness policy (Bart, 2026-12-29)

1. **Lifetime-based memory everywhere in AOT — no tracing GC.** Every AOT value
   and container lives in a statically proven lifetime class: registers / scalar
   replacement, caller stack frame, per-loop or per-call bump/reset region,
   unique ownership with deterministic drop on overwrite and scope/error unwind,
   or an enclosing-scope region for bounded shared aliases. Never introduce or
   fall back to a tracing garbage collector. When a program constructs unbounded
   cyclic dynamic sharing that static lifetimes cannot prove, refuse cleanly
   with the exact proof gap rather than pulling in a collector.
2. **Language additions are fair game for compile-time proofs.** Mahina is
   Lua-shaped, not Lua-compatible. Where static inference hits a real wall, we
   may add small, clean constructs to the language (for example explicit return
   or parameter types, ownership/move or non-escape attributes alongside
   `<const>`/`<close>`, explicit region scopes, or sealed record shapes) to make
   lifetime, shape, and type proofs straightforward (each syntax/semantic
   addition gated on Bart's sign-off).
3. **Prefer explicit annotations over costly inference.** Keep compilation fast,
   local, and bounded. When implicit interprocedural inference would become
   expensive or brittle, lean toward requiring explicit annotations (such as an
   explicit return type or lifetime/shape marker) with clear diagnostics instead
   of burning compile time trying to infer everything implicitly.

## One semantic graph, then choices

1. Decode production bytecode once into reachable blocks and ordered effects.
   Assign dense IDs in prototype/PC order. Preserve source spans, call/return
   counts (including open tails), close edges, handlers and error precedence.
   **Before SSA**, promote `in_stack` captured registers to explicit cell
   creation, reads and writes. Sibling closures share the live cell. Model
   `close_upvalues` at block and loop exits as detaching that cell, retaining
   its last value for existing closures; register reuse creates a new binding.
   Generic-for locals close starting at `a+3` (97e46b71), including on break
   and return. Distinguish `<close>`: model `__close` calls in reverse scope
   order with effects, active error, exceptional successors and unwind edges.
   Represent `...` and `all_results` by open-span tuple nodes (base, dynamic
   length, ordered tail and lifetime), joining whole spans at merges; project
   or nil-pad only at fixed-arity consumers. Do not turn tails into slot phis.
   Build pruned block arguments for live scalar definitions using sealed-block
   SSA; keep one pending argument per (block, slot), simplify trivial cycles. Model
   globals, cells and storage separately from scalar definitions. Never copy a
   full register or heap map per instruction. Constant execution becomes a
   bounded pure-subgraph fold; effectful calls cannot disappear by running
   them at compile time.
2. Each definition has a finite kind set (bottom = no reached producer, top =
   any), exact constants where equal, signed interval, possible nil, up to four
   allocation or target IDs, and provenance of supporting guards. Distinguish
   integer and float, NaN, negative zero, exact conversion and wrap. Join by
   union/hull; after two growing loop intervals widen to the full kind range;
   recover induction bounds separately via checked inequalities. A fifth distinct
   target widens that set to `top_sites` (any compatible site, not the first
   four); retain unrelated facts. Union may-facts, intersect must-facts.
   Uninitialized **language** values are nil, never lattice bottom.
3. Represent a site by prototype, allocation PC and bounded caller context.
   A repeated site denotes multiple identities, never one object. Track up to
   16 named fields per site, an indexed element union, must-present fields,
   initialized index intervals, length/order observers, metatable state and
   escape class. Strong update requires a proven single dynamic instance:
   non-loop, non-reentrant allocation dominating the store, the store dominating
   the read and no intervening may-alias mutation. Recursive and callback-
   reentrant functions have summary sites even outside lexical loops. Otherwise add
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

### Parallel joins preserve roles, not just sets

In `delivery_merge_sort.lua:29–30`, both `keys` and `next_keys` can point to
{S1,S3}. Independent unions lose distinctness; intersecting initialized ranges
by site loses the first pass. Track demanded **must-not-alias pairs** across
parallel phis: zip operands by predecessor and retain a pair only if distinct
on every feasible incoming edge. Transfer a swap simultaneously from the old
bindings, never by sequential assignment. Prove the relation at entry and
inductively on all backedges. Peel the first pass in analysis: the input is
full, the other buffer may be empty; prove complete destination writes before
swapping. Carry full coverage on the new input role, and preserve the zero-pass
exit separately. A break, overlapping pair, missing write or exhausted pair
budget drops that proof after closure; pre-closure exhaustion discards all
optimistic facts. Charge demanded pairs and predecessor checks; never
construct all pairs.

## Choices and local failure

| Choice | Required proof | Failure or counterexample | Compile work |
|---|---|---|---|
| Unboxed int/float/bool array | all writes agree, size and byte products checked, dense initialization dominates reads, no observable alternate keys/order/identity | hole or nil write needs presence bits or generic site; mixed int/float cannot silently coerce >2^53 | one write/read dependency per access; affine recurrence check per loop |
| Record / array of records | fixed fields, consistent presence, receiver identity and method resolution, no observable interior pointer or escaping row identity | dynamic key, alias between rows, metatable change or iteration exposes order: keep stable headers or generic site | bounded field map and users; layout once per shape |
| Global, parameter, result, capture | every reaching write/return, arity and close accounted for, including implicit nil and ignored/open results | overwritten binding, sibling closure write, unknown tail: widen only affected cell, component or tail | changed summary edges; bounded contexts |
| Direct call / inline | singleton target or guarded small set, argument protocol, environment and effects known | same prototype with different captures still needs correct environment; unknown target needs trialed generic entry or refusal | at most two specialized contexts per body plus generic, no recursive inline |
| Scalar, stack or region object | no identity observation or address escape for scalar; stack lifetime dominates last use, bounded size and depth; region reclaimed only after every alias dies | store to older region, captured return, backedge retention or unbounded recursion: allocate in longer-lived class from creation | reverse reachability from sinks, monotone escape joins |
| Fused or vector loop | range, no loop-carried conflicting alias, exact rounding/wrap, no reordered visible effects or faults, tail masks safe | callbacks, signed-zero-sensitive reduction, alias or possible early error: retain original order and scalar body | one dependency walk plus capped candidate search |

### Table semantics that constrain layout

- Mixed int/float storage as f64 requires exact integers (conservatively
  `|i| <= 2^53`) **and** no downstream subtype observer, including through
  calls: `print`, `tostring`, `math.type`, `//`, bitwise operations and `%d`.
  Prove identical arithmetic, rounding and errors too; otherwise keep subtypes.
- For plain tables, `t[nil]` and `t[NaN]` read nil; either key on write raises
  `TypeError` even when the value is nil. Preserve metamethod dispatch where
  applicable. Normalize integral floats in `[-2^63, 2^63)` to integers, both
  signed zeros to integer 0; `+2^63` remains float. Key 0 is outside the dense
  one-based span: prove it absent or keep it separately. `#t` ignores it;
  `pairs()` visits it first when present.
- Out-of-bounds reads on a proved plain dense array with no matching side
  keys need only a bounds check yielding `T | nil`; keep the array unboxed.
  Presence bits can represent holes for reads but do not reproduce tier 0's
  `findTrailingNilBorder`. Require hole-free coverage at each observed `#t`
  for a dense length shortcut; otherwise preserve tier-zero border semantics.
- A fixed record layout does not imply a fixed traversal. For `pairs()` retain
  actual insertion order (06f2d89d), including path-dependent order and a
  deleted then reinserted key moving to the end. Elide order metadata only
  when unobserved or when the complete order is proved at every observation.

### Boundaries are explicit code, not deoptimization

Evaluate inputs once in language order. At a numeric loop entry classify start,
limit and step **after** evaluating all three. Follow `src/interp.zig`'s
`opForPrep`, `forLoopLanes` and `src/arith.zig:249–280`. Reject nonnumbers
(including numeric strings) in initial/limit/step diagnostic order before
rejecting a zero step, including −0.0. Dispatch once: integer induction iff
start and step are integers, so `for i = 1, n/2` stays integer. Compare mixed
limits exactly or equivalently floor ascending / ceil descending and clamp to
i64 **after** handling NaN and out-of-range empty directions. Integer addition
overflow terminates. Otherwise use strict float induction and exact limit tests.
Only `step > 0` ascends; `for i = 10, 1, 0/0` executes once with 10 before an
unordered sum ends it. Test infinities and empty loops. A type proof is not a
range proof. The public `capability/language/numeric_for_tonumber_argv.lua` refusal is a test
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
v1 does not speculate on this. Regions and uniquely owned containers clean up deterministically on normal
return, break, overwrite, and error unwind — **never** via tracing-GC safepoint
root maps. Owned pointer-bearing containers run deterministic recursive drop on
overwrite and scope/error unwind; shared aliases live inside an enclosing region
whose proven lifetime dominates every alias, or compilation refuses cleanly with
the exact proof gap. Table headers stay stable; backing growth or reshape can
invalidate interior pointers. Retain the rooted base and rederive after any
such effect, including calls that may cause it.

Preserve object identity for `==`/`~=`, table keys and conversions. Per 5eab9a42,
assign display IDs at **first conversion**, not allocation, in observable
`tostring`/`print`/`%p` order. Aliases share an ID; reset it on slot reuse.
Neither comparison nor key use consumes a display number. Test reverse conversion
order, repeated aliases, discarded conversions and collected-slot reuse.

Known pure methods on immutable strings can fold only with known library binding,
encoding, pattern and error behavior and bounded output. Otherwise dispatch to
the same native string semantics; ASCII is not assumed for dynamic input. Lift
loop-invariant fields and simplify recurrences through direct calls only after
effect and alias closure. Preserve exact integer wrap and floor division; no
floating reassociation on evidence of typical finite input. No vector instruction
without a target feature contract or guarded scalar alternative.

### General rules versus diagnostic-only sequences (Rule Z-6)

Doc 90's floor is **x86-64-v3**. These assembly choices illustrate ceilings,
not source patterns, proof shortcuts or trial admission.

| Diagnostic only (`aot/diagnosis/asm/`) | General rule eligible for a trial |
|---|---|
| `process.inc` simplified decimal parser, `MAX_N` exit(1) | Preserve full conversion, range and error behavior; guard specialization, never narrow inputs. |
| Unguarded AVX-512 `zmm` and k-masks | Prove independent lanes and legal tails; AVX-512 only by explicit target feature contract or guarded scalar alternative. |
| Sensor 16-lane modular-phase FIR and reciprocal `49933/2^20` | Derive recurrences, lane dependencies and exact division over proved ranges, including negative floor. |
| Merge 64-bit key:tag packing and hoisted `%999983` | Prove field widths, stable ordering and absence of overflow before packing or moving a reduction. |
| Rollup sentinel thresholds 0/36199 and `shr edi,1` | Prove predicate equivalence over the reachable range and signed rounding before strength reduction. |
| Labels pre-tabulation over dynamically indexed literals | Prove finite immutable inputs, pure binding, bounded output and no skipped errors or effects; never hardcode the table. |

## Compile budgets and verification

Proposed **work limits, not performance claims**. Fix N **before inlining**, counting
reachable instructions, CFG edges and explicit operands (including call
arguments) once per original body, never clones. Use arenas,
flat sparse tables and reused worklists. Baseline decoding, conservative locations
and generic lowering must not depend on optional proof. Charge every extra edge,
phi operand, target visit, interval operation, cloned op and graph comparison.

- Cap optional dependency/phi entries at `min(16N, 1,048,576)`, solver visits
  at `min(128N, 8,388,608)`, post-closure refinement operations at
  `min(32N, 2,097,152)` and **all** optional scratch, including edges, at
  `min(512N + 64 KiB, 64 MiB)`. First limit wins, including on million-op
  inputs. Use saturating counters, checked sizes and fallible allocation.
- **Before global closure**, exhaustion discards **all** optimistic facts and
  provisional decisions. A bottom-starting solver may not yet have visited a
  writer, so even reverse dependencies can be missing. Restart from original
  decoding with unknowns at top and original mutable slots; use only trialed
  paths or refuse. Test exhaustion immediately before discovering a writer.
- **Only after closure**, on the frozen graph, may the refinement budget fall
  back by dependency closure. Discard affected refinements and their consumers,
  retaining the verified base solution. If dependencies are uncertain discard
  every refinement. No refinement may introduce an unaccounted writer or edge.
- Limit extra specialized/inline operations to `min(max(128, floor(N/4)), 8192)`
  and added text to 64 KiB, whichever binds first. The floor keeps small bodies
  such as `bounded_counter` (N about 150) eligible. Outlining means retaining a
  shared out-of-line body and explicit calls rather than cloning it at callers.
  Never use a truncated target set as complete. Reuse worklist storage.
- Ban hash-map iteration order in all order-sensitive passes. Schedule by stable
  source IDs, sort any unordered candidates before budgeting and break equal
  scores deterministically. Require byte-identical Safe/Fast ELFs for the same
  source, options and target, including data, layout and diagnostics.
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
  NaNs, signed zero, >2^53 integers, cyclic identity, reentrancy and lifetime/reclaim stress.
  Verify disabled transformations, assembly audit, cold/warm/mixed runs, peak
  bytes, syscalls and binary size. Block on any warm or cold JIT loss; record
  compile cost and a concrete next experiment, not a waiver.

## What survives in `aot/whole`

- Keep source and production bytecode entry, spans, diagnostics, ELF packaging,
  code maps, census, parity and process harnesses. Keep x64 encoding and effect
  contracts, **not** automatic admission of any emitted sequence.
- Replace `lift.Builder.frame` with a pure CFG decoder. It currently fuses
  decoding, typing and eager inlining, treats `close_upvalues` as a no-op and
  can force `g.general=true` across unrelated values. Separate semantic IR from
  physical lowering. Supersede `order_flow.zig` with the graph's alias-aware
  order observations. Replace `facts` row joins, `summaries` single indirect
  join as default, early `extent` ownership choices and `registers` global homes
  with sparse proof, context summaries, lifetime/layout selection and live-range
  allocation. Reuse reverse dependencies, checked arithmetic and loop recognizers
  only as verified general predicates. Retiring `lower.zig` requires updating
  `aot/trials/images.tsv` through the sealed gate, not silently refreshing pins.
  `roots` consumes final liveness and layout, not pre-proof
  tags. `emit` consumes selected operations; it does not infer legality.
- `abi`, `calls`, `environment`, `globals`, `iteration`, `heap`, `tables`,
  `table_*`, `storage`, `machine`, `typed`, `math`, numeric/text and output
  machinery are semantic references and candidate generic paths only. Keep
  fallback capability, not the present one-mapping-per-growth policy, universal
  tag traffic or prebuilt text leaves. Untrialed code remains untrialed.

## Phasing and decisions

Bart, 2026-12-28: assembly references, C/assembly entrants, whole programs,
no performance-sensitive landing without complete trials. Steering held the
allocation packet. Round 1 addressed the design, not trial approval.

Bart, 2026-12-29: stick to provable lifetime-based memory everywhere in AOT (no
tracing GC; accept refusing plain-Lua patterns that cannot be statically proven),
allow adding constructs to Mahina's Lua shape when they make compile-time proofs
straightforward, and lean toward requiring explicit annotations (e.g. return
types) whenever implicit inference is costly.

**Phase 1 cohort: dense unboxed arrays and entry-classified numeric loops.**
Include `capability/language/numeric_for_tonumber_argv.lua`, dense-array workloads,
entry failures and mixed/empty boundaries. Require the public suite, the private
suite independently held by @snowy-wombat and transfer to at least two unrelated
programs. Our reference is handwritten x86-64 `entry.S`; entrants submit
`entry.c` or `entry.S`. Complete Gate 6 compile-time profiling to the same image
and record JIT opportunities. Neither the six diagnostics nor proof-only tests
substitute for these gates.

**Structural isolation.** `aot/trials/inventory.zig` inventories declarations
under `aot/whole/`; `ledger.mah` rejects new or changed untrialed rows. Put the
new decoder, CFG/SSA, proof and emission code in isolated modules there. The
Phase 1 `seal.tsv` `covers` only their exercised, measured declarations and a
narrow dispatch hook. Do not edit or certify `emit.Code.op`, `lift.Builder.frame`
or `compile.compile` wholesale to admit an arm. Route through a separately
inventoried entry point; if integration requires changing a sealed monolith,
stop and establish independently covered separation first. No unsealed side
channel. Proof infrastructure lands with the first cohort exercising and
measuring it. Verify the exact inventory delta against coverage before admission.

**Phase 2 prerequisite.** `delivery_merge_sort` and `reporting_tree_rollup` use
parallel arrays, not `{k=v}` records or churn. Before Phase 2 trials, write and
measure two additional handwritten x86-64 whole-program diagnostic references:
a retained array of keyed records (like `repro-retained-records.lua`) and
short-lived table churn. Compare time, memory, image and syscalls including
startup and output; neither reference admits code. Then trial identity, shapes,
lifetime, calls and fallback allocation. Phase 3 trials cover cross-call loops.

Each independently performance-sensitive rule goes through the full skill in
order, including bounds, outside validation, compile speed and JIT notes. No
provider contact or private scoring follows from this document alone. Compile
budgets, optimal layouts and transfer wins are hypotheses to settle in those
trials, not authorizations to edit the compiler.

## Review

Round 1 of 1, Antigravity Neon on 1d01aa94, 2026-12-28. All 13 findings
accepted and addressed in this revision. No confirmation pass.

- **C1–C2:** refuse untrialed paths, block JIT losses and isolate coverage by
  declaration; a whole-function digest cannot certify unrelated arms.
- **C3–C4:** parallel joins, capture/close and open-span semantics, non-reentrant
  singleton proof and global invalidation prevent optimistic miscompilation.
- **H1–H5:** constrain keys, subtypes, order and length; require missing record
  and churn evidence; separate diagnostic tricks from rules; correct display
  identity, roots, pointer invalidation and replacement scope.
- **M1–M3, L1:** pin numeric-for semantics to tier 0, bound absolute work and
  cloning, require deterministic images and clarify paths and terminology.

The counterexamples above are implementation test obligations. No compiler
support, ledger change, packet freeze or provider authorization follows.
