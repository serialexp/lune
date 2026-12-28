# Dense loop v1 — joint Gate 5A and Gate 6 admission

Base f15da359. One frozen compiler with [dense-alloc-v1](../dense-alloc-v1/rule.md).
The loop side owns 324 inventory deltas: dense_loop*, the single dispatch
in compile, the visibility-only cli_print_rt.linux export, and three indexed
SSE2 helpers in src/x64.Assembler (movsdSib, movsdRegMemSib, movsdMemSibReg). Allocation owns
14 disjoint deltas. Sealed jointly with `dense-alloc-v1` on Freeze #9 (`bc671477…`, `candidate.tsv`
`82342cfb…`): independent unseen private scoring passed 90/90 across both
cohorts (`dense-loop-v1`: 67/67 checks, 10 timed + 57 boundaries, 0 JIT
losses, 0 private previous regressions; attestation commit
`eed2360cffc43d34601308bc65111e2e6db96209`, `private.sha256` `798ddd9b…`,
`private.tsv` `0f1af099…`).

## Transfer and recovery

- Use the production bytecode CFG, dominators and live-in rows. Only reachable
  predecessors contribute; prune register block arguments and collapse
  live-through copies for relation queries, not independent unions for swaps.
  Solve tags, literal and exact integer facts, sites, return and element types
  to closure before selection. Direct local calls use bounded clones, matching
  parameters, up to eight results including nil padding and zero-result calls,
  immutable lexical captures and fixed-key scalar records. Clone diagnostics
  carry static traceback spans, not a runtime stack walk. Decline escaping
  repeated allocations, mutable captures, recursion and unknown callees.
  Pin the four pure math constants; `tonumber` on forwarded strings and
  argv reuses cli-number-v1's automatic parser or proven radix 2..36.
- Evaluate numeric bounds in source order. Classify once per entry, checking
  initial, limit and step before zero (including negative zero). Raw strings
  are not tonumber. Flush preceding output and preserve VM diagnostic and
  source line. Use signed integer lanes iff start and step are integers;
  floating limits need directed floor/ceil, range clamp or empty direction.
  Stop on signed overflow. For floating induction preserve ordered addition,
  nonrepresentable integer limits via a strictness bit, NaN and infinity;
  treating every limit as a rounded double fails above 2^53. Ordered mixed
  comparisons check range, truncated integral part and fractional remainder.
- Admit numeric literal lists, exact consecutive points, dense complete fills,
  the initialized prefix of interrupted fills, and guarded conditional appends
  via a unique zero/length-based counter increment that must reach the store.
  Prefix lower bounds survive extensions. Equal-length groups require fresh arrays, complete fills
  with the same SSA limit (possibly separate loops), and revalidation if any
  extension or call may break equality across a backedge. Omitting revalidation
  miscompiled a second outer iteration reading a shorter sibling (`revisit-stale`).
  Pair incoming edges when distinguishing swapped roles. Affine neighbor reads,
  strided/reverse overwrites and boundary writes need a prefix certificate or
  a dominating guard: `n-1` with raw signed n can wrap at MIN. No sparse writes,
  nil deletion, mixed element arrays or general hash fallback. OOB reads produce
  nil; refine only on non-nil truth, not-nil or comparison edges.
- Intersect lower bounds and orderedness on incoming edges, including the
  continuing edge of early returns. For a reloaded length, require a dominating
  single-predecessor guard edge, not a scan window. Never infer positivity
  for an older saved length. Unit induction with a floating limit floors it;
  after a complete contiguous fill, a positive extent occupies <2^56 bytes
  (<2^53 words) on this target. Thus subtracting a small integer gives a
  safe upper endpoint for ascending guarded traversals. Only math.floor's
  nonnegative ordered result can lose its float alternative here: a positive
  out-of-i64 float could not complete the fill. `n // 1` with a float does
  not change its runtime tag. `n=MIN; for i=2,n-1 do a[i]=1 break end`
  terminates with a sparse key; reverse from 10.5−1 writes fractional keys.
  Both remain refusals without a strict pre-store witness. For an initially empty peer, induct on the source
  role: covered entry, invariant extent, complete replacement dominating
  every continuing swap. A partial fill with break cannot justify this.
- Typed leaf regions (≤256 instructions, ≤64 header arguments, ≤4 array roles,
  ≤32 homes subject to register availability, ≤16 deferred probes) hold classified induction, bounds, bases, lengths and scalars in
  GPRs/XMMs. Branches join at fixed homes. Branch-local temporaries use
  (slot,kind) homes; inconsistent joins decline typed selection. Optional
  reads share a missing-bit GPR cleared per iteration, or fuse the next
  nil probe. A dead adjacent integer-index offset can fold into the addressing
  displacement, never eliding the unsigned range test without a certificate.
  General mixed comparisons check NaN, ±2^63 and fractional remainders;
  only exactly representable integer constants use direct FP comparison. Guard variable integer lanes before
  effects; on a miss use the original tagged body without replay. Hoist exact
  capacity on nonempty, nonfaulting fills. Growth has a cold spill/map/reload
  edge. Update logical length on exit. Inline signed floor division and modulo
  with zero and −1 handling, exact mixed promotion, ordered floating arithmetic
  and proved in-range floor. Keep tagged lowering for unproved floor results,
  unsupported branches, calls and excessive pressure.
- Up to two independent wrapping integer live-outs with affine additive deltas may each use four
  independent scalar recurrence streams (bounds grammar, not a closed form).
  Unsigned distance divided by four step magnitudes leaves 1–4 scalar tail
  iterations even at the signed extremes. Dynamic steps use classified nonzero direction and magnitude. Do not
  reassociate FP, reorder effects or replace arbitrary divisors with reciprocals.
- Bounded print effects outside repeating bodies only, including transitive
  local calls. The original wider attempt died on a closed pipe instead of VM
  HostError. The original pipe test stays; streaming SIGPIPE/error handling
  needs a separate native trial. The legacy pass-switch fixture alone now
  uses an equivalent while continuation so it still tests those switches.
  Declining this path is not admission of any pre-existing legacy lowering.

## Freeze #4 proof obligations

- For a unit fill, walk the forward iteration CFG backwards (≤256 body ops)
  with an intersection over successors. Every path reaching the latch must
  write the identical SSA handle and key. A break removes the exact-reserve
  and completion postconditions. Conditional nil copies and strict overwrites
  cannot stand in for a unit fill. Join filled-limit facts by intersection;
  require both completion and an ordered nonnegative guard before stripping
  the floored float alternative, in either order.
- An adjacent same-key read into an equal-length destination can skip an
  absent non-NaN numeric key, never delete a present word. Reject stale
  equalities; preserve nil/NaN key errors. Checked overwrites require dominating
  strict consumers of that same key or (integral induction only) two bracketing
  offsets, no intervening mutations. A pre-effect interval guard certifies
  typed accesses or runs the original tagged body, including MIN−1 wrap and
  fractional reverse faults. No new mapper or sparse path.
- A dominating single-predecessor non-nil edge can prove a later same-key
  read present, never its payload. Integer zero can share a float join home
  only for FP consumers, not observable tags or integer math. Up to eight
  delayed reads set bits on cold misses; materialize live-out tags at exit.
  Borrow stream registers only after allocation, restoring on normal exit;
  decline borrowing on fault or growth paths.

## Rejected freezes and local sustained verification

The first freeze (rejected-1/, candidate 4bee40b5…) had 53/53 correct
compiled private cases but 37 refusals, 6/7 allocation and 2/3 loop JIT losses.
Zero attestations. Short public cases did not establish sustained parity.
`region-predictions.md` and the original `sustain.zSZJE0nT` comparisons
precede typed selection. The old dynamic loop spent time in tagged calls and
spills; the first region pass (`sustain.m8u76d2Z`) won all 15 cases, but field,
negative and dynamic were only 1.01/1.09/1.11×. No speed claim on unseen code.

Second freeze (`rejected-2/`, f4b49940…) had 68/68 correct compiled cases,
22 refusals (2 allocation and 20 loop), two loop JIT losses, zero attestations.
`third-predictions.md`, `third-bank.log`: mixed branch 2.75×, neighbor 1.93×;
its disassembly showed two throwaway address temporaries crossing XMM both
ways. Folding only dead single-use addresses reached 2.27× in `third-offset.log`.

`./zig-out/bin/mahina ../dense-loop-v1-trial-runs/{sustain,third}.mah 7`
(separately) on CPU 3, `sustain.1KxxobHt` and `sustain.g9mQahcT`.
Alternating fresh-process medians with matching stdout. `freeze3-*-check.mah`
and the per-image disassemblies confirm no calls or stack references in the
selected inner loops (allocation, outer setup, cold growth and fallback excluded).
Two signed hardware divisions limit divmod; it misses the 2× aim. No untrialed
magic division, JIT changes or claim that all tagged fallbacks are call-free.

| Case | JIT µs | AOT µs | JIT/AOT |
|---|---:|---:|---:|
| positive | 68294 | 22333 | 3.06× |
| negative | 57407 | 24958 | 2.30× |
| dynamic | 48717 | 21289 | 2.29× |
| divmod | 46577 | 41315 | 1.13× |
| floor | 54405 | 13166 | 4.13× |
| field | 53362 | 25796 | 2.07× |
| float | 63274 | 4294 | 14.74× |
| clamp | 58786 | 1135 | 51.79× |
| int | 59868 | 17590 | 3.40× |
| floatarray | 70503 | 16149 | 4.37× |
| oob | 50464 | 13851 | 3.64× |
| overwrite | 58745 | 10527 | 5.58× |
| quad | 76549 | 38106 | 2.01× |
| reuse | 86015 | 1328 | 64.77× |
| growth | 60581 | 23630 | 2.56× |
| swap | 56134 | 16117 | 3.48× |
| mixedbranch | 61927 | 23096 | 2.68× |
| neighbor | 61900 | 26725 | 2.32× |
| separate | 63342 | 17184 | 3.69× |
| emptyrole | 75810 | 6178 | 12.27× |
| interiorint | 68462 | 16780 | 4.08× |
| interiorfloat | 68408 | 30312 | 2.26× |
| medium | 61491 | 20403 | 3.01× |
| growpass | 69438 | 3551 | 19.55× |

Third freeze (`rejected-3/`, 85650cd5…) had 68 correct compiled cases,
22 refusals and a 0.58× optional-neighbor JIT loss. `four-predictions.md`
preceded changes. Register-mask experiment: six delayed probes 2.33×
(`sustain.ghhubfhe`) → 3.41×. CPU 3 alternating fresh processes, matching
stdout; `sustain.mah 5` (`sustain.kI40tRn9`), `third` (`sustain.qhsxT12j`)
and `four` (`sustain.eO2reiJ0`), `four-edge-*.mah` and `.dis` in each run.
All 36 JIT medians >40 ms, all beaten. Only divmod <2× (1.13×).
Mixed branch 2.75×, neighbor 3.58×, medium 3.01×, growth 2.52×,
growpass 19.43×, quad 3.03×. No calls or frame traffic in selected inner
loops (mixed 55c–61f, medium 662–67b, growth 561–5a7, six probes 6e5–85d,
eight 70e–91a, raw ad3–af9, reverse 75f–786; hex file offsets).

| New case | JIT µs | AOT µs | JIT/AOT |
|---|---:|---:|---:|
| default int |49700|11600|4.28×|
| explicit int |49700|14886|3.34×|
| repeated int |49211|11844|4.15×|
| default float |74884|18344|4.08×|
| explicit float |71928|17034|4.22×|
| repeated float |77610|19842|3.91×|
| six delayed |53419|15660|3.41×|
| eight float |70769|31565|2.24×|
| branch fill |53541|15210|3.52×|
| late guard |57175|18915|3.02×|
| raw swap |58556|17250|3.39×|
| reverse |83174|13967|5.96×|

## Freeze #5 — rejected

Freeze #4 (`rejected-4/`, 23d0c065…) had 76 correct compiled private cases
and 14 refusals. Allocation beat JIT in all seven timed comparisons, but
loop optional neighbors fell to 0.36× and in-place float to 0.99×. No private
input was used here. `five-predictions.md` records the hypotheses.

- Point arithmetic: intersect strict operands with equal-prefix facts in
  the same scope, across previously proved overwrites only. Stop at a call,
  descriptor creation, potential extension or loop boundary. Match SSA keys
  or equal exact integers; bracketing requires integral keys. Exclude the
  actual unit-fill induction, not unrelated enclosing pass counters. Missing
  reads fault at the original consuming op, before publication. No sparse
  fallback. The extra stream6 trial with only a lower neighbor and unknown
  upper bound was correctly declined; pinned as a refusal, tested #a-bounded
  two-store variant separately. No forwarding on multiple stores.
- Only strict loads and stores enter the interval guard. A deliberately
  optional neighbor keeps its unsigned compare and cold nil edge. Track
  non-nil values at forward joins if **all** incoming edges prove presence;
  do not certify a backedge with its own header. Integer literals can share
  a float home only for FP consumers, never to change observable tags.
  Outline one-op single-predecessor fallback constants or proven reads.
  `five-join.data` and disassembly showed a hot jump over the fallback:
  outlining raised int `or a[i]` 2.04→3.45×; FP sums remained 2.05×.
- Integer induction frees xmm2–4. Cache two exact FP literal payloads;
  use SSE2 indexed loads/stores directly (`src/x64.zig`, including REX
  and displacement byte tests).
  In a branchless body with exactly one same-role overwrite at i, a proven
  earlier load at i−step may consume the last stored double. Seed from
  memory after a nonempty guarded entry. Still publish every store; preserve
  all FP operations and their order. No speculative load on the slow path.
  `five-base.data`: 51.18% at 903 after the load, 0.96×. SSE alone 0.99×
  (`five-sse.data`, 54.15% at 8ff following movsd). Forwarding and hoisting
  reached 2.16×, and a separate interior float traversal improved 2.27→4.06×.

CPU 3, alternating matching output, `five.mah 5`, `sustain.RcDQHweO`,
`final5-edges.log`. No calls or frame references in these inner backedges.
FP relaxation 150000 × 200, fallback sums 150000 × 500; all other rows
150000 × 200. Initial sums used 200 passes (<40 ms); not sustained evidence.

| Case | JIT µs | AOT µs | JIT/AOT | Hot hex offsets |
|---|---:|---:|---:|---|
| inplace_float_relax |96887|44941|2.16×|90e–964|
| oob_and_checked |77137|15399|5.01×|8d7–94f|
| oob_int_or_ai |58164|16841|3.45×|866–890|
| oob_flt_default_int1 |58701|28613|2.05×|892–8bf|
| oob_flt_default_ai |58763|28646|2.05×|892–8bf|
| oob_int_write_if |61614|10744|5.73×|863–8a4|
| point_swap |63478|12087|5.25×|a9f–ac5|
| point_swap_float |76406|20848|3.66×|adf–b35|

The other sustained sets (`sustain`, `third`, `four`, five rotations each:
`sustain.zTJSL47F`, `sustain.ivDXci0k`, `sustain.35wzNEZF`) together with
the above had 44/44 wins over JIT. Only divmod missed 2× (1.13×). CLI
positive 3.04×, dynamic 2.17×, field 2.04×, mixed branch 2.77×, delayed
neighbor 4.03×, medium 3.10×, single 3.40×, growth 2.66×, growpass 18.98×.
Unit ascending loops already use unsigned backedges; unknown signed starts
still need overflow handling. Dynamic growth's cold mapper and remainder are
real work, not grounds for a new syscall or an untrialed division trick.
These results do not explain private margins without those inputs.

Reverse regressed to 2.42× in the first run: `five-reverse.data` showed
tagged accesses. For a strict read only the **integer guarded lane** may check
an offset even where the static proof for fractional recovery must rely on
the same key. This restored reverse to 6.04× (85806/14208 µs, five pairs,
`sustain.cnfPVHMt`). The original unguarded fractional refusal remains.

## Freeze #6 — rejected on two timed programs

Freeze #5 (`rejected-5/gate5-candidate`, 9c707bf4…) passed 23/23 allocation
and 61/67 loop cases without a wrong output. Six helper swaps declined;
no attestation. `six-predictions.md` and `six-baseline.log` precede the
transfer. No private sources, new providers or JIT changes.

- Validate the clone tree only after the root reaches closure. Transfer a
  dominating extent through actual→formal SSA identity, never a PC or a raw
  parent SSA id. Follow forwarded parameters to a single caller's same-edge
  role proof; a site union alone never establishes separation. Propagate
  possible extensions back to callers and repeat validation without groups
  on instability. Overwrites preserve the certificate. Unequal fills, an
  intervening extension and swapped argument order are tested separately.
- Borrow stream GPRs only after entry allocation checks. Restore the entire
  bank before zero-divisor or OOM diagnostics, including a cold growth
  retry's nested saves. `six-oom.lua`, `six-oom.dis`, `six-oom.log`:
  `prlimit --as=1048576 -- <exe> 10000000` preserves the printed prefix,
  exits 1 at line 5. The ordinary 10000 run prints 6667,6667,5,200030000.
- For 3–16 delayed temporary reads of one length in a ≤64-instruction
  body without growth, check width ≤ length and unsigned `i+low-1` ≤
  `length-width` before any effect. The entire offset range is present on
  that edge; otherwise execute the original typed probes for this iteration.
  A spare missing-mask register can carry a spilled integer temporary. Only
  through proven fallthroughs, track literal and self add/sub steps in the
  wrapping ring. Any other control edge stops the proof. Thus division by a
  proved positive power of two uses the existing signed shift or mask;
  arbitrary divisors retain signed division, zero/−1 cases and floor repair.
  In `sustain.fhMZG7zi` the guard alone left integer // at 1.64×; spending
  the register on the last spill reached 1.81× (`sustain.23cTXN71`).
- A nonmutated nullable numeric input requires an integer tag guard after
  first-iteration classification, before effects. On failure run the tagged
  body. Form a wrapping polynomial in index and one invariant coefficient;
  reject products beyond index×invariant or a nonidentity accumulator matrix.
  Independent four-stream passes share `floor((unsignedDistance >> 2) /
  abs(step))`; MIN step goes straight to the scalar tail. Leave 1–4 scalar
  iterations. No division by zero, full-count overflow, FP reassociation,
  closed-form summation, call or memory movement across observable effects.

`final6-six-check.mah.log`, joint-check.x7s1rLdl: 2968 VM comparisons,
20 malformed UTF-8 argv, zero mismatches. Includes aliased inputs, nested
forwarding, stale certificates after child growth, signed endpoints and
large steps, dependent sums, nil and fractional guard misses and fault order.
The first harness attempted a MIN-to-small unit-step range and was stopped;
replace that impractical case with −29 and use a 2^60 stride across MIN→MAX.

Five rotations, CPU 3, JIT/AOT median µs (≥40 ms JIT). `final6-six.mah.log`
`sustain.WqOnslWX` and `final6-cli.log` `sustain.jFL9yVB1`. Four other CLI
fixtures have fixed tiny inputs; not counted as sustained measurements.

| Case | JIT | AOT | Ratio |
|---|---:|---:|---:|
| Helper ping-pong |64460|10498|6.14×|
| Helper points |65783|8545|7.70×|
| Helper fill |50833|7301|6.96×|
| Four-neighbor // |71389|20205|3.53×|
| Integer conditional |60541|16237|3.73×|
| Float conditional |64161|26682|2.40×|
| Float average |64407|26741|2.41×|
| Conditional write |85971|15079|5.70×|
| Four-neighbor % |68196|18608|3.66×|
| Or chain |58518|17946|3.26×|
| CLI invariant |72859|16214|4.49×|
| CLI step |61299|27264|2.25×|
| Two accumulators |96190|45553|2.11×|
| CLI start/limit |46585|21717|2.15×|
| Unchanged numeric_for_tonumber_argv |59635|26593|2.24×|

Earlier 44 (`final6-{sustain,third,four,five}.mah.log`, sustain.c6vQrEOb,
QnUFbEts, ixbExX9M, Gg5Rma8o): all beat JIT; only the unrelated two-idiv
13/31 case is below 2× (1.12×). In-place FP 2.17×; mixed checked/OOB
5.10×; integer or-current 3.47×; float or-one/current 2.06/2.07×;
conditional overwrite 5.65×; point swaps 5.33/3.67×. No reciprocal trial.

## Freeze #7 (`rejected-7/`)

The independent Freeze #6 result was 90/90 parity (23/23 allocation,
67/67 loop), but two modulo updates lost to JIT warm and cold. Archived
`rejected-6/gate5-candidate/` (3b2fb51f…) before rebuilding. No new
private access, paid requests or new math or system-call algorithms.

`seven-predictions.md`, `seven-base-cases.mah`, `sustain.bqCFlH1n`:
`%997` in-place 0.68×, `%1024` 0.96×, or-default 0.55×, CLI pair 1.01×.
`seven-base.data` on CPU 3: 28.32% at 0x936 after IDIV, 16.83% at 0x921
and 15.48% at 0x8f5 on the integer spill path. These are sample PCs,
not a measured hardware forwarding penalty. `seven-cases.mah` uses explicit
radix for variable array divisors to constrain the result to integer words;
the original unconstrained mixed-type stores still decline. The variable
fill now uses 26M iterations rather than 12M to exceed 40 ms JIT.

- GP indexed loads and stores for integer words regardless of overflow
  home, SSE2 indexed operations for FP. In bounded branching bodies without
  growth, reuse temporary GP homes by disjoint live-in/write bitsets (two
  positions per instruction, ≤256 instructions, ≤32 slots, no heap). Include
  dead writes; do not include non-emitted handle moves and folded addresses.
  Keep loop-carried slots fixed. On failed coloring retain the original map.
  `sustain.CjXd1qzs` initial whole-instruction coloring 1.08×/1.86×;
  `sustain.4BwUYjuZ` first split 1.60×/4.71× but 0.58× on a second carried
  sum. Disassembly showed remaining XMM spills. Separating reads and writes
  and dropping false interference yielded 1.50× there (`sustain.HzhfPALl`).
- For a nonempty integer unit-step region with two or more nullable
  temporary probes of one stable length, ≤64 body instructions and no break
  or growth, the checked body handles both boundary bands. Inside the full
  offset interval clamp the classified endpoint to length−high ascending
  or 1−low descending. The hot backedge returns to the body, not the guard.
  After the last such iteration restore the original endpoint and length;
  resume checked execution only if an iteration remains. Fold only proved
  non-nil branches; other incoming edges retain their original targets.
  `i-step` and optionally `i-2*step` may be seeded from actual array memory
  at interior entry and shifted after each store, only for same-role reads
  dominating a single unconditional indexed integer overwrite that dominates
  the latch. No speculation past the interval or across a store on another
  path. The original FP register stream preserves operation order.
- A read-only integer divisor home is guarded after loop classification,
  before allocation/effects. Zero and −1 use the original tagged body;
  changing divisors retain checks. Match opposite // and % by SSA inputs
  or identical constant in a straight-line ≤8-instruction window, only
  across moves, integer literals and integer add/sub/mul preserving RDX.
  Correct quotient and remainder together. An overlapping-pair experiment
  failed 25 differential checks (`seven-focus.log`); assign disjoint pairs
  in source order instead, including reversed and repeated uses. Unequal
  divisors still issue two divisions. No reciprocal multiplier.
- Within a contiguous chain of 3–8 integer add/sub instructions beginning
  with add, compute a right subtotal before adding the first operand. Each
  intermediate must be a dead temporary consumed once by the next op, with
  no intervening leader. This is modular ring arithmetic only. Reject FP,
  crossing a load or another effect, reused operands and escaping temps.
  `sustain.sSW0z9Fa` reached 1.85×/7.66× and 1.71× with a second recurrence.

`seven-check.mah`, `joint-check.a2brtLvk`: 4141 comparisons, zero bad,
20 malformed argv. Includes 0–6 and 100 elements in both directions,
nonunit steps, larger checked bands, breaks, live temps, signed extremes,
negative divisors, mutable divisors, zero-trip and conditional faults.

`final7-*.mah.log`, CPU 3, alternating process medians with matching output:
71/72 ≥40 ms JIT comparisons won, 63 at least 2×. Exclude four sub-ms CLI
controls. All ten required cases won: in-place `%997` 1.84×, `%1024` 7.67×,
second recurrence 1.71×, helper 1.84×, swap 3.39×, helper swap 3.40×,
four-neighbor `//` 3.72× and `or` 3.33×, CLI pair 1.9995× and FP relaxation
2.16×. Descending 1.58×, runtime swap/in-place 3.40/1.83×, or-in-place
1.84×, variable pair 2.006×, CLI argv 2.18×, different-divisor pair 1.12×.
The extra 26M-word runtime-divisor fill **lost** 62.455 vs 59.460 ms JIT
(0.952×); the guard enables native execution, not a blanket speed claim.
No reciprocal algorithm, FP reassociation or sparse fallback was introduced.

## Freeze #8 (`rejected-8/`)

The independent Freeze #7 result was 90/90 parity (23/23 allocation, 67/67 loop;
0 allocation JIT losses, 9/10 timed loop workloads beating JIT), with a single
remaining loss (`0.46×` vs JIT) on a helper-function exact-fill swap loop
passing buffers and loop bounds as parameters (`step(src, dst, len)` with OOB
neighbor reads `i±1, i±2`, `== nil` checks, and modulo-reduced `dst[i] = ...`).
Archived `rejected-7/gate5-candidate/` (`bddc2d5f…`/`b2aaa6ec…`/`4a4e9af5…`)
before editing. No holdout access, paid provider requests, new math/syscall
algorithms or reciprocal division.

Root causes fixed generally across `aot/whole/dense_loop_*.zig`:

- **Carried-source induction across cloned helper calls (`dense_loop_roles.zig`,
  `dense_loop_prefix.zig`):** Extend `carriedRead()` to cloned helper functions
  (`carriedHelperRead()`) invoked inside an outer swap loop when the source
  and target roles are proved distinct, the call dominates the swap backedge,
  the fill limit is invariant across the swap (matching parameter, exact value,
  or upvalue), the fill loop dominates every reachable `.ret` with no early
  exits, and the body must-write `dst[i]`. Carry `Prefix.parent` and require
  matching SSA role for `#src` (`g.reps[g.nodes[d].b] == role`) in `inBounds`,
  plus allow proven positive dynamic steps (`minimum() >= 1`). Soundness
  refusals preserved for early `break`, early `return`, conditional helper
  calls, and non-unit empty-target fills.
- **Canonical role matching & exact-fill interior/GP-reuse (`dense_loop_roles.zig`,
  `dense_loop_bank.zig`, `dense_loop_region.zig`, `dense_loop_stream.zig`):**
  Canonicalize `info.distinct_role = g.reps[other.id]` and match swapped entry
  roles via `sameEntryRole()`. Gate `interior()` and `reuseTemps()` on
  `counter != null` (growing append) rather than `arr.store != null`, allowing
  exact-fill swap loops to split interior/boundary bands and reuse GP temps
  across branches (leaving `Stream.seed()` guarded by `!overwrite`). Raise the
  interior body instruction cap from 65 to 128 and support dynamic-step
  interior checks (`cmp rdi, ±1; jne cold`).
- **Outer-declared dead scratch locals & multi-assign optional moves
  (`dense_loop_bank.zig`, `dense_loop_region.zig`, `dense_loop_lanes.zig`,
  `dense_loop_probes.zig`, `dense_loop_ops.zig`):** Treat pre-header slots
  `< b.index - 3` that are dead at both loop entry (`h + 1`) and exit
  (`last + 1`) as loop-local scratch (`b.scratch(slot)`), keeping live-out
  outer locals strictly non-scratch. Allow `.move` of a tracked optional read
  into a scratch slot so multi-assignment (`l2, l1, r1, r2 = src[i-2], ...`)
  stays on the typed bank path while preserving nil-probe soundness.
- **Immutable scalar upvalues & upvalue divisors (`dense_loop_bank.zig`,
  `dense_loop_region.zig`, `dense_loop_ops.zig`):** Admit `.get_upval` for
  proved `int`/`float` scalars inside typed regions, recognize exact non-zero
  non-`−1` divisors as non-faulting, and guard runtime integer upvalue
  divisors (`0` / `−1` -> tagged fallback) in the preheader after zero-trip
  checks.

Validation: `seven-check.mah` (`joint-check.dCCoPnxU`): 4141/4141 VM
comparisons + 20/20 malformed argv, 0 bad. `eight-check.mah`
(`eight-check.Iy4Zav0S`): 570/570 additional helper/upvalue/outer-live/dynamic-step
VM comparisons (including `n ∈ {-7,0,1,2,3,4,5,6,7,10.5,100,bogus}`, `m ∈ {-13,-1,0,1,7,997,bogus}`),
0 bad. `just aot-test` 143/143 (with 10 new helper/soundness unit cases),
`zig build test` 38/38, `just fmt-check`, `zig fmt --check aot/whole`,
`joint-images.mah` (only `inventory`/`survey`/`sensors` changed), and direct
`aot/cost/test_source.mah` (with 7 new `many(...)` differential suites +
upvalue zero-div error parity in `aot/whole/test.mah`) all passed.

Sustained CPU 3 medians (5 alternating rounds vs pinned VM `--jit-native`):
- `eight.mah 5` (`sustain8.XlhKAtE0`): all 10 helper exact-fill swap variants
  win **5.57–46.48×** (`helper_empty_b` 39.9 vs 278.0 ms = **6.96×**,
  `helper_empty_b_if` 40.1 ms = **6.97×**, `helper_empty_b_var_m` 40.1 ms =
  **7.10×**, `helper_empty_b_upval` 39.8 ms = **7.21×**,
  `helper_empty_b_upval_var` 40.4 ms = **7.11×**, `helper_inline_2_reads`
  39.6 ms = **5.57×**, `helper_swap_outer_var` 39.9 ms = **6.99×**,
  `helper_empty_b_len_src` 40.0 ms = **6.95×**, `helper_empty_b_checked_c`
  39.8 ms = **6.98×**, `helper_dyn_step_int` 39.8 vs 1848.5 ms = **46.48×**).
- `seven.mah 5` (`sustain.9805nU6F`): 13/13 win (`oob_mod_inplace` 72.6 vs
  134.2 ms = **1.85×**, `oob_mod_p2_inplace` 17.5 ms = **7.63×**,
  `oob_mod_run_rec` 78.3 ms = **1.71×**, `oob_mod_helper_inpl` 73.0 ms =
  **1.84×**, `oob_mod_const_swap` 39.7 ms = **3.37×**, `oob_mod_helper_swap`
  39.7 ms = **3.38×**, `oob_mod_descending` 78.3 ms = **1.58×**,
  `oob_mod_runtime_swap` 40.0 ms = **3.36×**, `oob_mod_runtime_inpl` 73.2 ms =
  **1.84×**, `oob_mod_or_inplace` 72.9 ms = **1.83×**, `cli_divmod` 29.1 ms =
  **1.99×**, `cli_pair_var` 28.7 ms = **2.01×**, `cli_fill_var` 26M runtime-divisor
  fill 52.4 vs 59.8 ms = **1.14×**).

## Freeze #9 — Gate 5A private pass and seal

The independent Freeze #8 result was 90/90 parity (23/23 allocation, 67/67 loop;
0 allocation JIT losses, 9/10 timed loop workloads beating JIT), with a single
remaining loss (`0.46×` vs JIT) on a helper swap loop whose 3-argument
`for i = lo, hi, st do` bounds came from table fields (`cfg = { lo = 1, hi = n,
st = 1 }`), giving `b.step == null` and `info.checked = true` on `dst[i] = ...`.
Archived `rejected-8/gate5-candidate/` (`6854d32c…`/`d48cfa63…`/`855d3420…`)
before editing. No holdout access, paid provider requests, new math/syscall
algorithms or reciprocal division.

Surgical general fixes in `aot/whole/dense_loop_bank.zig` and
`aot/whole/dense_loop_region.zig`:

- **Dynamic-step checked-access preheader guard (`dense_loop_bank.zig`,
  `dense_loop_region.zig`):** Allow `info.checked` (`arr.guard`) when
  `b.step == null` (`b.kind == q.int`). In `region.emit()`, when `b.step == null`,
  derive `min = min(init, limit)` and `max = max(init, limit)` from `for_prep`'s
  direction flag (`[rbp + base + 40]`, using `cmove`), check `min >= 1 - range.low`
  (`jl slow`), and check `max + range.high <= arr.length` (`jo slow` on signed
  overflow in both constant-step and dynamic-step paths, then unsigned `ja slow`).
  On any guard miss, jump to `slow` (original tagged body) before any effect.
- **Loop-invariant nullable float/int preheader guards (`dense_loop_bank.zig`,
  `dense_loop_region.zig`):** Admit `mask == q.float | q.nil` alongside
  `q.int | q.nil` / `q.number | q.nil` for `b.invariant(id)` in `typeOf()`,
  set `s.guard` whenever `v[id].mask != kind` on non-scratch pre-header slots,
  and emit `tag == 1` (`q.int`) or `tag == 2` (`q.float`) preheader guards
  (preceding `s.divisor` `0`/`−1` checks).

Validation: `seven-check.mah` (`joint-check.Pda731qI`): 4141/4141 + 20/20
malformed argv; `eight-check.mah` (`eight-check.sjN8Ezia`): 570/570;
`nine-check.mah` (`nine-check.IpAOh3Yo`): 366/366 (covering all 6 `helper_cfg_*`
shapes, negative/non-unit/float/zero/nil steps, `0`/`−1`/`nil` divisor fields,
float scale fields, and `INT64_MAX` overflow guard edges) — **5077/5077 VM
differential comparisons + 20/20 invalid UTF-8 argv, 0 bad**. `just aot-test`
143/143 (with 2 new table-field helper unit cases), `zig build test` 38/38,
`just fmt-check`, `zig fmt --check aot/whole`, `joint-images.mah`, and direct
`aot/cost/test_source.mah` (with `dense-helper-cfg-fields`,
`dense-helper-cfg-float`, `cfg.mod=0`/`bogus`, `cfg.st=bogus`/`1.5`, and
`INT64_MAX` overflow guard error parity) all passed.

Sustained CPU 3 medians (5 alternating rounds vs pinned VM `--jit-native`):
- `nine.mah 5` (`sustain9.gyIa8ZyA`): 6/6 table-field helper swap variants win
  **3.37–3.48×** (`helper_cfg_fields` 40.1 vs 137.8 ms = **3.44×**,
  `helper_cfg_table` 39.9 vs 138.5 ms = **3.48×**, `helper_cfg_cli_st` 40.0 vs
  136.2 ms = **3.41×**, `helper_cfg_mod_field` 40.2 vs 135.5 ms = **3.37×**,
  `helper_cfg_pass_tbl` 40.1 vs 135.4 ms = **3.37×**, `helper_cfg_desc` 40.1 vs
  135.4 ms = **3.37×**; disassembly confirmed zero tagged calls, zero bounds/nil
  checks, and zero XMM spills in the interior loop).
- `eight.mah 5` (`sustain8.ZwOEZ8O1`): 10/10 empty-`b` helper swap variants win
  **5.60–46.39×** (`helper_empty_b` 39.9 ms = **6.95×**, `helper_swap_outer_var`
  40.0 ms = **6.96×**, `helper_dyn_step_int` 39.9 ms = **46.39×**).
- `seven.mah 5` (`sustain.XaAkPsV7`): 13/13 win (`oob_mod_inplace` 72.9 ms =
  **1.84×**, `oob_mod_p2_inplace` 18.0 ms = **7.57×**, `oob_mod_helper_swap`
  39.8 ms = **3.39×**, `cli_divmod` 29.2 ms = **1.98×**, `cli_pair_var` 28.8 ms
  = **2.01×**, `cli_fill_var` 26M 51.0 vs 59.6 ms = **1.17×**).

## Differential and process evidence

Private working directory `../dense-loop-v1-trial-runs/` relative to repository
root. `predictions-joint.md` preceded timings. Run helpers via
`./zig-out/bin/mahina ../dense-loop-v1-trial-runs/<helper>.mah` with
`ZIG_LOCAL_CACHE_DIR=.zig-cache/whole-local`. `five-check` (joint-check.BrslnhvA)
1339 Safe/Fast image + VM stdout/stderr/status checks and 20 malformed UTF-8
argument checks. Covers unchanged numeric_for_tonumber_argv.lua (0, 7,
123.75, −1, bogus), parameter/field/call bounds, descending, NaN, signed zero,
clamping, mixed precision, error order, short circuit, nil probes, different
owners, rewrite, break, concurrent 1M-word arrays and 0–5 role swaps.
`just aot-test` 143/143, `zig build test` 38/38 steps, `just fmt-check`, Zig
format check of aot/whole and `aot/cost/test_source.mah` passed. The whole
`src/x64.zig` Zig format check reports 21 existing enum builtin migrations.
Comparing formatted HEAD to formatted candidate leaves only the indexed-move
helpers and their byte tests. Do not silently rewrite 21 untrialed ledger
entries to satisfy formatting. The three new helper entries **are** counted
in the loop inventory. Full `just aot-source-test` stops at the expected missing dense_alloc.A ledger
entry before admission. `just aot-recheck ../dense-loop-v1-trial-runs/five-before
../dense-loop-v1-trial-runs/five-after 3`: historical witness compiler
d16a2a4f…→0f52804b…, no changed alternatives, counters or images. Timing
inconclusive (e.g. affine execution 1.036 [0.800,1.250]); not standalone evidence.

`joint-fixtures`, `joint-score`, `region-split score5.fqxDVPNQ`: CPU 3, nine
rotations of cold then warm fresh processes and nine alternating compiles,
byte checks, strace -c separately. Previous Safe db22156a…; tier0 and native
JIT f866d193 VM 95d357f2…. No matched hand assembly for these whole scripts.
See TSVs for ns, spreads, RSS, bytes, syscalls and compile medians. All four
score.check calls passed the JIT process gate (0 JIT losses). Per cohort 9
public and 2 unrelated, with three common public scripts and two common
unrelated controls.

| Input | AOT warm/cold µs | JIT warm/cold µs | Peak bytes | ELF | Calls | Compile µs |
|---|---:|---:|---:|---:|---:|---:|
| argv |49/63|309/1120|196608|8580|3|223|
| mixed |73/88|392/1322|196608|8745|3|214|
| i64 |110/125|639/1618|393216|9083|6|274|
| f64 |101/123|736/1716|393216|9548|6|237|
| oob |51/66|412/1364|196608|10607|5|242|
| swap |98/115|942/1951|196608|10060|9|272|
| inventory |988/864|1687/2752|3145728|9173|6|241|
| survey |587/693|1192/2287|1966080|9240|6|249|
| sensors |211/230|1068/2143|196608|9739|3|260|
| interest |65/102|400/1339|196608|143704|4|300|
| random |59/87|407/1306|196608|143552|4|276|

The first tagged transfer (score5.Mql9cRQW) lost warm to JIT on inventory,
survey and sensors: 2328/1387/2269 vs 1708/1195/1056 µs. Inspecting their
inner loops showed stack traffic, redundant checked reads and arithmetic
calls; the general GPR rule above removed those losses. These three unchanged
scripts are the only RESCORE images (`joint-images`); six others match,
images.tsv untouched. Previous refused the first six rows. Against previous,
inventory regressed from 692/740 µs and 393216 bytes; survey improved from
679/731 µs but grew from 196608 bytes. Full words rather than legacy narrowing
and an advice call on each (5→6 calls) cost memory and traffic. Sensors still
runs the scalar loop rather than legacy reduction (125/166 µs previous).
Interest compile 295→301 and random warm 57→59 µs have byte-identical control
ELFs, within spreads. Ten strict increases, not waived.

## Gate 6 — same final code

`region-baseline` pinned joint-profile-region/ before optimizing, including
Safe 96865ae5… and Fast dee55fb3…. First Safe compilation µs for 26, 3851,
30731 and 127110 ops: 432, 2799, 19432, 99943. Profile `region.data` (1141
samples, twelve 1 MiB compiles): liveness effectOf 14.62%, 6.47 points via
dense graph and budgeting. `region-profile-predictions.md` before trying to
avoid reconstructing full effects for straight-line successors. Same images,
12 alternating CPU 3 pairs, profile.YlXndHeQ and profile.kSmKevhz. Safe
p2048 15576 (740)→15273 (1032), largest 92810.5 (1797)→92429.5 (3753);
Fast p2048 14163 (740)→14200.5 (811), largest 83857 (7922)→83536 (2192).
Inconclusive; removed the shortcut (archived `region-successor-trial.zig`).

Freeze #3 proof and register changes, before the compile optimization:
`region-profile` and `region-budget`, profile.C7eYz3yP and profile.lfN5A7ct,
12 alternating pairs vs original baseline. Safe p2048 15598.5→17505.5 µs,
1 MiB 93292.5→100289 µs (+5964 KiB); Fast 14513→16888 and 85707→91728.5 µs.
This is a compile regression, not washed out by subsequent savings. `preopt3.data`
(1255 samples): solve 7.83%, refine 4.78%, build 4.76%. Pinned 121d3150… Safe,
edbe56b6… Fast; `preopt3-predictions.md` before compacting the nonnegative
bound lattice (−1 = unknown), inlining edge refinement and skipping irrelevant
nil and fill checks. Same-image `paired3-region-profile` and `paired3-region-budget`,
profile.RatjtPaM and profile.G6Gz9nWA. CPU 3, 12 alternating pairs, byte compare
every publication, no image on refusal. Median µs (full range), peak KiB.

| Input | Safe before→final | KiB | Fast before→final | KiB |
|---|---:|---:|---:|---:|
| 26 ops |346.5 (248)→350 (150)|1684→1688|289 (346)→270 (181)|1648→1648|
| 3851 ops |2250.5 (368)→2255.5 (368)|5140→5144|1998.5 (103)→1980 (246)|4912→4912|
| 30731 ops |18034 (1829)→17548 (1790)|29332→28952|16035 (990)→15955.5 (857)|27568→26992|
| 1 MiB, 127110 ops |102388.5 (7402)→101369 (14528)|147412→145496|92120 (4530)→91534 (4731)|141424→139504|
| 1 MiB late refusal |94097.5 (4508)→93595.5 (5133)|177364→175256|81317.5 (2155)→81546.5 (3067)|168880→166960|
| 100 functions + unsupported tail |549 (214)→550 (141)|2452→2456|473.5 (125)→486.5 (127)|2416→2416|
| clone exhaustion |408.5 (61)→411 (167)|2068→2072|344 (93)→326.5 (98)|2032→2032|

Retain the smaller representation: 1916/1920 KiB saved on 1 MiB, short of
predicted 2 MiB, but also benefits the large refusal and 2048-repeat case.
Timing differences overlap; no compile-speed claim. `opt3-images` recompiled
all 24 sustained sources in both modes and compared pre/post images bytewise
(same3.9NHufQfr). Final `final3.data` (1084 samples, `region5-prime`):
effectOf 13.76%, arena allocation 10.81%, Fact.merge 8.48%, solve 7.08%.
Further shared frontend work needs its own evidence. Keep raw bounded scratch
from the first attempt (512N+64 KiB, ≤64 MiB), 128N visits (≤8M), 16N edges
(≤1M), max(128,N/4) clone ops (≤8192), ≤64 KiB frame and cloned output,
≤2 MiB duplicated literals. The separate budget fixture repeats one helper:
N=942, clones 237 > 235. JIT hypothesis only: reuse local induction and
prefix guards with tag, layout, owner and length checks; recover original PC,
homes and role permutation before any uncommitted store. Whole-graph solve,
cloning and cold compilation are not trace budgets.

### Freeze #4 Gate 6 recheck

`paired4.mah` (`profile.F7AWFTcA`): 12 alternating fresh-process pairs
on CPU 3 against archived #3, same pinned accepted images and same refusals.
Median µs (full range), peak KiB. These fixtures measure the compiler,
not the speed of newly admitted shapes. No compile-speed gain; small increases
within spread. `final4.data` (4623 samples, `region5-prime`): effectOf 13.87%,
Fact.merge 10.95%, arena allocation 9.44%, solve 5.50%. The earlier successor
shortcut did not pay; no new shared liveness or runtime change. JIT use of
an interval or mask would require the original tag, identity and prefix guards
and restoration of missing tags before exit; not trialed in the JIT.

| Input | Safe #3→4 | KiB | Fast #3→4 | KiB |
|---|---:|---:|---:|---:|
| p1 |245.5 (152)→254.5 (155)|1816→1700|227.5 (85)→232.5 (74)|1584→1652|
| p256 |2162.5 (162)→2170 (285)|5272→5156|1972 (102)→2012.5 (246)|4848→4916|
| p2048 |17569.5 (1137)→17777 (906)|29080→28964|16540.5 (1801)→16755 (3509)|26928→26996|
| 1 MiB |99947.5 (3870)→100286.5 (4034)|145432→145508|89973.5 (1486)→90306 (1070)|139440→139508|
| reject |91949.5 (3243)→92283.5 (2608)|175384→175268|80365.5 (3973)→80577 (3828)|166896→166964|
| exhaust |511.5 (113)→522 (180)|2584→2468|474 (101)→475 (139)|2352→2420|

### Freeze #5 Gate 6 — forward facts

`paired5.mah` profile.5E2uwakB against #4 (first candidate before the reverse
repair): Safe p2048 17961→18765.5 µs, 1 MiB 106237.5→108670.5; Fast p2048
16461→16574.5, 1 MiB 95801.5→96855.5. `preopt5-same.data` (4420 samples,
CPU 5) solve 14.36%, effectOf 13.90%, arena 9.91%, validation 2.22%.
A first profile in a different source directory failed image comparison
(embedded diagnostic path), discarded. Keep the exact same source path.
`five-predictions.md`: target ~1% on large inputs by removing both redundant
clears on first verification of the already-zeroed root only. Retry and
clone checks still clear validation facts. Two fewer linear passes (one per
instruction and one per SSA value), same visits, limits and memory budgets.
No attempt to change the shared frontend. `verify5-run` (same5.hgcbgBt7)
shows only reverse changed after the first timings; `opt5-images` on the
repaired baseline preopt5b (021ae7c6…/121d50c6…) compared all 44 programs in
both modes bytewise (same5.MWzYLfsq). JIT hypothesis: forward a stored word
only with stable owner, matching key progression, a definitely initialized
first read, no aliasing writes and recoverable tagged state; do not move a
store across an exit. Not JIT-tested.

`opt5.mah`, profile.bWs6t8ZI: 12 CPU 3 alternating pairs, both modes,
identical image pins, unsupported tail and clone refusal. Median µs (full
range); RSS KiB unchanged per row. Retain the smaller work count. 1 MiB
medians improved 0.98/0.70%, inside the ranges; p2048 and late refusal
went the other way. No compile-speed claim. The earlier profile.xsbcfcsZ
with incidental formatter migrations was excluded from the final comparison.

| Input | Safe before→after | KiB | Fast before→after | KiB |
|---|---:|---:|---:|---:|
| p1 |262.5 (101)→267.5 (98)|1704|227.5 (79)→231.5 (93)|1660|
| p256 |2259.5 (238)→2253.5 (456)|5160|2055.5 (220)→2051 (197)|4924|
| p2048 |18499 (1805)→18562.5 (833)|28968|16617 (2262)→16665 (1262)|27004|
| 1 MiB |107200 (6456)→106150.5 (6305)|145512|95222.5 (8976)→94553.5 (5442)|139516|
| reject |93506 (4187)→94080.5 (6117)|175272|80409 (2522)→80966.5 (1648)|166972|
| exhaust |503.5 (97)→510.5 (278)|2536|475.5 (79)→472 (127)|2428|
### Freeze #6 Gate 6 — group SSA operands per join

`six-baseline.mah` pinned the new images in `joint-profile-six/`. First
Safe p1/p256/p2048/1 MiB: 399/2584/19034/102503 µs. `six-prime.mah` on
CPU 5, `preopt6b.data`, 1203 samples: solve 15.27%, liveness effectOf
12.85%, arena alloc 12.68%. The first capture lacked executable permission
on the copy and was discarded. The dense plan itself uses fixed scratch,
not the shared frontend arena. `six-predictions.md` targets per-live-input
allocation and solve locality: one contiguous input slice per join, after
the same checked dependency product. Same O(edges) bytes and proof budget;
retain fewer allocation calls, not a speed claim. `opt6-images.mah` compared
58 images bytewise in each mode against ca557191…/2c6a67e5… (`same5.koT92s1B`).

`opt6.mah`, `profile.eTr6hDfi/`, 12 alternating CPU 3 pairs. Median µs
(full range), peak KiB; fixed-path `cmp` on publication, no publication
on either refusal. Larger medians generally worsened inside spread. No
compile-speed improvement established, no narrower contract. A JIT might
use the checked common probe interval with a stable length/base guard,
recovering prior to the iteration's first effect on failure. Clone-wide
alias proof and duplicated bodies may exceed a trace's budget. Not JIT-tested.

| Input | Safe before→after | KiB | Fast before→after | KiB |
|---|---:|---:|---:|---:|
| p1 |300 (49)→303 (93)|1728→1712|368 (468)→353.5 (102)|1456→1732|
| p256 |2424.5 (349)→2511 (944)|5184→5168|2396 (407)→2337 (266)|4720→4996|
| p2048 |19373 (868)→19433 (2904)|28992→28976|17745.5 (1623)→17839 (2796)|26800→27076|
| 1 MiB |107846.5 (7951)→108766.5 (10754)|145344→145520|96228.5 (12317)→98515.5 (8140)|139312→139396|
| reject |96427.5 (6356)→96691.5 (10340)|175296→175280|81886 (5163)→81493 (9922)|166768→167044|
| exhaust |602.5 (88)→603.5 (145)|2496→2480|563 (140)→549.5 (100)|2224→2500|
### Freeze #7 Gate 6 — control-only instructions

`seven-baseline.mah`, `joint-profile-seven/`, first Safe p1/p256/p2048/1 MiB
390/2636/19603/105220 µs. `seven-prime.mah`, `preopt7.data`, CPU 5, 1195
samples: solve 14.42%, arena alloc 14.22%, effectOf 14.05%. The latter two
include shared frontend work. `seven-predictions.md`: skip infer after joins
for control-only instructions and aliases without new definitions; keep
closure validation, visits, budgets, effects, guards and refusal rules.
`opt7-images.mah` (`same7.9L0t5yQf/`): 71 byte-identical outputs per mode.
`opt7.mah`, profile.JxlBBVjM, CPU 3, 12 alternating pairs, pinned bytes,
no publication on refusal. Median µs (full range), unchanged peak KiB.
The branch-heavy prediction did not hold. Retain the removed redundant
work, not a timing claim. A JIT could use a guarded interval and one prior
payload if versioning, aliases and recovery of every completed write are
proved; full clone and interference analysis may cost too much for traces.
No JIT implementation or measurement.

| Input | Safe before→after | KiB | Fast before→after | KiB |
|---|---:|---:|---:|---:|
| p1 |350.5 (75)→358 (367)|1724|299 (306)→311 (344)|1744|
| p256 |2698 (397)→2588 (485)|5180|2158 (566)→2136.5 (315)|5008|
| p2048 |19227 (3869)→19287.5 (4254)|28988|19246 (3230)→19117 (3631)|27088|
| 1 MiB |106467 (28777)→107953 (20244)|145532|109286 (18523)→109945 (24802)|139408|
| reject |111758 (23778)→109889.5 (18273)|175292|91430 (20651)→90533 (19630)|167056|
| exhaust |739.5 (213)→748 (304)|2492|697.5 (234)→773.5 (302)|2512|

### Freeze #8 Gate 6 — Freeze #7 vs Freeze #8 compile profile

`opt8.mah`, `profile8.TDWGg0le/`, CPU 3, 12 alternating pairs per mode
comparing archived Freeze #7 (`rejected-7/gate5-candidate/`) against Freeze #8
(`.zig-cache/aot-compile{,-peer}`) on `joint-profile-seven/`. All four
compiling fixtures (`p1`, `p256`, `p2048`, `largest`) matched their pinned
images byte-for-byte in both Safe and Fast modes; `reject` and `exhaust`
refused with `UnsupportedOperation` and zero published output. Median µs
(full range); peak KiB shown before→after. Compile times remain flat within
noise across all 6 fixtures; no compile-speed claim.

| Input | Safe before→after | KiB | Fast before→after | KiB |
|---|---:|---:|---:|---:|
| p1 |282 (126)→260.5 (366)|1748→1856|251 (93)→249.5 (87)|1616→1748|
| p256 |2333 (455)→2396 (1120)|5204→5312|2058 (120)→2047 (229)|4880→5012|
| p2048 |19024.5 (3326)→19205.5 (3442)|29012→29120|16593 (2836)→16790 (2649)|26960→27092|
| 1 MiB |102310.5 (4683)→102398.5 (4677)|145364→145472|90343 (4945)→91460.5 (41630)|139280→139412|
| reject |93482 (3773)→94026.5 (35083)|175316→175232|80870.5 (7934)→82182 (13431)|166928→167060|
| exhaust |520.5 (326)→505.5 (195)|2516→2432|485 (138)→477 (151)|2384→2516|

### Freeze #9 Gate 6 — Freeze #8 vs Freeze #9 compile profile

`opt9.mah`, `profile9.FBpOw1P5/`, CPU 3, 12 alternating pairs per mode
comparing archived Freeze #8 (`rejected-8/gate5-candidate/`) against Freeze #9
(`.zig-cache/aot-compile{,-peer}`) on `joint-profile-seven/`. All four
compiling fixtures (`p1`, `p256`, `p2048`, `largest`) matched their pinned
images byte-for-byte in both Safe and Fast modes; `reject` and `exhaust`
refused with `UnsupportedOperation` and zero published output. Median µs
(full range); peak KiB shown before→after. Compile times flat within spread;
Fast peak RSS unchanged per row; no compile-speed claim.

| Input | Safe before→after | KiB | Fast before→after | KiB |
|---|---:|---:|---:|---:|
| p1 |235.5 (136)→237.5 (144)|1860→1864|224.5 (100)→230 (97)|1748|
| p256 |2278 (152)→2263.5 (401)|5316→5320|2035.5 (112)→2036.5 (287)|5012|
| p2048 |18466 (1250)→18506.5 (1254)|29124→29128|16336 (886)→16403.5 (1283)|27092|
| 1 MiB |101383 (2321)→101480.5 (4260)|145476→145480|90030.5 (42471)→89848.5 (5165)|139412|
| reject |93039.5 (7686)→93281 (7174)|175236→175240|80501 (2966)→79846.5 (1326)|167060|
| exhaust |501 (90)→509.5 (163)|2436→2440|481 (117)→490.5 (167)|2516|
