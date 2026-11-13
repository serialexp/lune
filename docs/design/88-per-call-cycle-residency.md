# Promoted cycles that outlive the call — Design

Status: draft, not yet implemented
Owner: Bart + agents
Last updated: 2026-11-13

## Implementation status

Tracking the gap between this design and what's on the main branch.
Tick items as they land; move whole sections to "done" once everything
inside them is checked.

### Done

_(nothing yet)_

### Outstanding

- [ ] **Phase 0 — evidence across activations.** The promotion candidate
  is keyed by `RegionId`, survives a clean region close, and is not reset
  by a short ledger consistent with it (§3.1). Nothing new is published;
  the existing activation-scoped promotion fires on the streak.
- [ ] **Phase 1 — a primary region's set goes resident.** A streak that
  spans activations publishes a resident set (doc 52's sentinel key) and
  quiets the region (§3.2, §3.3). Demotion of the set wakes it.
- [ ] **Phase 2 — more than one resident set.** `RESIDENT_SET_CAP`,
  provenance capacity, the demotion notice as a list (§3.4).
- [ ] **Phase 3 — fallback regions take the same path.** Parked-proof
  re-promotion per activation replaced by residency (§3.5).
- [ ] **Phase 4 — measurement.** records_script, nsieve-bit-fp, the
  scimark rows and grid_matmul before/after, and the adversarial benches
  (§5); string `==` (TODO.md) lands on top.
- [ ] **Q1 — what a quiet region still counts** (§6).
- [ ] **Q2 — `RESIDENT_SET_CAP`** (§6).
- [ ] **Q3 — disuse eviction now or as a contingency** (§6).
- [ ] **Q4 — candidate identity: exact set or growing union** (§6).

## 1. Why this exists

Silent promotion (doc 17 §B3/B4) turns an armed cycle's transitions from
ledger rows into native jumps with a summary cell. The promoted set is
keyed by `RegionKey{region_id, activation}`: `closeRegion` demotes it, and
the candidate streak that earns it resets at every close
(`trace_regionops.zig` `closeRegionBecause`) and at every ledger that is
not a full-cap forced yield (`trace_link.zig` `considerSilentPromotion`).
A cycle inside a function that is called again and again (a per-call loop)
gets a fresh activation per call, so it either never promotes or promotes
and demotes once per call.

Doc 52 made this argument for dormant fallback regions ("Per-activation
promotion is structurally unable to pay on per-call regions; only
residency across activations can", gate 4) and built residency for them
alone: one resident set globally, owned by a dormant fallback region that
earned it through short recurring ledgers. Its open question 1 left a
region that still opens activations out of scope.

### 1.1 What the board shows (2026-11-13, jit-debug ReleaseFast at 7247328 plus string `==`)

`silent:` summary and region closes per row (rows with any candidate or
promotion):

| row | closes | candidates | promotions | parked reuses |
|---|---|---|---|---|
| records_script | 59,981 | 39,990 | 0 | 0 |
| nsieve-bit-fp | 81,536 | 15,084 | 2,452 | 0 |
| scimark-lu | 7,921 | 11 | 6,640 | 6,638 |
| scimark-sparse | 3,000 | 22 | 3,001 | 2,996 |
| scimark-fft | 2,028 | 4,039 | 2,008 | 999 |
| scimark-sor | 1,001 | 11 | 1,000 | 998 |
| grid_matmul | 802 | 14 | 203 | 200 |
| grid_matmul_f64 | 802 | 12 | 204 | 201 |
| meta_fields | 1 | 31 | 0 | 0 |

Three shapes of one problem:

- **Never promotes** (records_script): primary-tier regions, one per
  per-call loop (`carried`, `configured`, `count`, `refine`). A call to
  `count` is 64 iterations and ~23 hops, 46 ledger rows: one full-cap
  ledger and one short one, then the region closes. The streak needs four
  full-cap ledgers in a row in one activation.
- **Promotes only in long activations** (nsieve-bit-fp): 2,452 promotions
  over 81,536 activations; primary tier, so no parked proof.
- **Re-promotes every activation** (the scimark rows, grid_matmul):
  fallback regions whose parked proof is re-validated and re-published at
  each activation's first full-cap ledger. Doc 52 put that cycle at
  ~20.5k cycles.

### 1.2 The threshold is not the blocker

Shadow build, string `==` with `promote_after = 1` (the most any streak
change can buy): records_script 9,690 M instructions against 9,665 M at
the default 4 (base without string `==`: 8,879 M). With the threshold at
1, `count`'s set promotes on the first full ledger of every call and is
demoted at the call's end (39,990 promotions, 39,990 `region-close`
demotions) and covers ~8.5 silent transitions per call. The first ledger,
32 rows and a ~3,400-cycle walk, is still paid every call. Only a set
that is already published when the call starts removes it.

String `==` (TODO.md) is waiting on this: it lets `count`'s loop record,
which moves it from tier 0 (122 cycles an iteration) to a seam that never
goes silent (237 cycles an iteration, 120 of them seam), +8.86% on
records_script. Bart (2026-11-13): "B1 first, then land", then "Set
outlives the call".

## 2. Goals

- A promoted set whose evidence recurs across activations of one region
  stays published across them, primary and fallback regions alike.
- Steady state for a resident region: no ledger rows for member
  transitions, no per-activation promote/demote, no window strikes from
  work the region no longer reports.
- Correctness stays with the existing funnels: every demotion path doc 52
  audited for resident sets (region invalidation, defs mutation, slot and
  trace demotes, retirement, teardown) applies unchanged.
- Determinism: every input to promotion and residency is a function of
  the ledger stream, `RegionDef` counters and the armed registry, as in
  doc 52.

## 3. Design

### 3.1 Evidence across activations (Phase 0)

Today `observePromotionCandidate` compares the full `RegionKey`, and three
things reset the candidate between observations: a different key, any
ledger that is not a full-cap `.yielded` one, and `closeRegionBecause`.

Change:

1. **Keyed by `RegionId`.** `promotion_candidate_region` holds the region
   id; the activation of each observation is remembered separately as
   `first_activation` and `last_activation`, so the promotion knows
   whether its streak spans activations.
2. **A lifecycle close keeps the candidate.** `closeRegionBecause` keeps
   the candidate when the closing region is the candidate's and the reason
   (`trace_region.zig` `CloseReason`) is one an activation ends with in
   the normal course: `.loop_exit`, `.activation_drop`, `.departure`,
   `.source_outside`, `.destination_outside`. `.invalidated`,
   `.non_armable`, `.collision`, `.source_not_armable` and `.direct` reset
   it as today. Every safety reset stays: invalidation,
   slot/trace mutation and retirement reset it inside the registry
   (`resetPromotionCandidate` call sites in `trace_native_registry.zig`),
   because the candidate holds trace pointers.
3. **A consistent short ledger keeps the candidate.** A ledger shorter
   than `LEDGER_CAP` whose rows before the terminal are all edges of the
   candidate (kind-exact, parent and exit equal) and whose terminal is a
   natural one in doc 52's strict class (`deopt`/`.normal`/`.normal`)
   neither counts nor resets. Any other short ledger resets, as today.
   The check is a scan of at most 31 rows against at most
   `PROMOTED_SET_CAP` edges, no allocation.

The streak still counts full-cap ledgers only, so the volume proof stays
doc 17's: each counted observation is a burst that hit the cap.

### 3.2 Publication as resident (Phase 1)

At the threshold, a candidate whose observations lie in one activation
publishes as today (activation-scoped, frozen accumulator). A candidate
whose observations span two or more activations publishes as a resident
set through `promoteResidentSet` with a widened authorization: the region
is armable and not tombstoned, every edge is a member of it, and
link identity validates; fallback-and-dormant is no longer required. The
storage invariants stay: per-`RegionId` uniqueness across keyings, and a
resident cap (§3.4).

### 3.3 A resident region is quiet

A resident set fires inside the region's later activations without
reporting work to them (doc 52 drain rules: resident sets skip
`creditRegionWork`). A `.loop_exit` close neither strikes nor recovers,
so `count`'s shape would survive that; but any other close with a
remainder `0 < work < min_useful` is a strike (`applyWindowDecision`),
and at `max_penalty` the owner is gated and the region's links disarmed,
which demotes the set through the slot funnel. A region whose transitions
went silent reports little work by construction, so it would drift toward
that. Every receipt it still takes also costs the classify/credit walk
the set was promoted to avoid. So while a region owns a resident set it
opens no activations: a new
`RegionDef.resident` flag, set at resident publication and cleared by the
resident-demotion notice, excludes the region from the receipt maps the
way `dormant` does (`trace_region_topology_build.zig`, the two
`armable and !dormant` filters) and survives a topology rebuild. Its
non-member rows (the reporting suffix, the loop-done terminal) are
accounted per trace as for any row outside a region. When the set is
demoted, the notice clears the flag, the maps are rebuilt, the region
opens activations again and its evidence is earned again.

This is doc 52's dormant-resident model extended to a region that was
not born dormant. Q1 asks whether to keep activations open and credit
resident firings to them instead.

### 3.4 More than one resident set (Phase 2)

records_script has four per-call regions; one resident set would serve
one of them. `RESIDENT_SET_CAP` (Q2) replaces "at most one":

- `PROVENANCE_VERDICT_CAP = (RESIDENT_SET_CAP + 1) × PROMOTED_SET_CAP +
  LEDGER_CAP`, with the component-sum comment updated. 985110b's lesson
  applies: `NativeCallProvenance` stays `undefined`-initialized with an
  explicit `len = 0`, so its size costs stack and nothing per walk; the
  test at `trace_provenance_test.zig` follows the formula.
- The resident-demotion notice becomes a fixed list of `RESIDENT_SET_CAP`
  region ids.
- A region whose streak reaches the threshold while the cap is full holds
  its streak saturated, as doc 52 does with one slot.

### 3.5 Fallback regions (Phase 3)

A fallback region that re-promotes from a parked proof at every
activation (the scimark rows, grid_matmul) satisfies §3.2's spanning
condition by its second activation; it publishes resident and stops the
per-activation promote/demote. The parked-proof path stays for regions
that never get there. Doc 52's recurrence path is unchanged.

### 3.6 Tenancy

A resident set has no economic eviction (doc 52 "Resident lifetime"). With
several resident sets and primary regions this matters more: a phase that
ends leaves its sets published and its regions quiet. Doc 52's named
contingency, disuse eviction (a per-set count of observed dispatcher
ledgers in which the set fired nothing, demoting at a threshold), is Q3.

## 4. Determinism

Unchanged from doc 52: the inputs are ledger rows, `RegionDef` counters,
the armed registry and config thresholds. Activations are `call_seq`
values, deterministic per run. The candidate allocation keeps the
existing OOM caveat.

## 5. Measurement (Phase 4)

- Instruction counts (`perf stat -e instructions:u`), interleaved A/B,
  base = the commit before Phase 0: records_script (expected: `count`,
  `carried`, `configured`, `refine` lose their per-call ledger walks; the
  bound is the seam share of `--jit-stats`, ~120 cycles an iteration on
  `count`), nsieve-bit-fp, scimark-lu/-sor/-sparse/-fft, grid_matmul,
  grid_matmul_f64, and the full board.
- `--jit-stats` per anchor for records_script (`count:5` cycles an
  iteration against tier 0).
- Adversarial benches per Rule #20: (a) a program with more per-call
  cycles than `RESIDENT_SET_CAP` (held streaks, no churn); (b) a
  resident set followed by an unrelated phase (entry tax, the case for
  disuse eviction); (c) a per-call cycle whose shape alternates between
  calls (no promotion, bounded probe cost).
- What this does not fix: `count`'s native body costs ~131 cycles an
  iteration against tier 0's 122, so with the seam gone that loop is near
  parity, not faster. The hop itself (exit-side child, seed prologue)
  is a separate item.

## 6. Open questions for review

1. **Q1 — what a quiet region still counts.** (a) §3.3: no activations
   while resident; its windows stop. (b) Activations stay open and the
   drain credits a resident set's firings to the open activation of its
   own region as window work, so windows recover instead of striking.
2. **Q2 — `RESIDENT_SET_CAP`.** 4 covers records_script; 8 leaves room.
   Each step adds `PROMOTED_SET_CAP` verdicts of stack to a native call's
   provenance.
3. **Q3 — disuse eviction.** Build it with Phase 2, or keep it doc 52's
   contingency and build it only if adversarial bench (b) fails.
4. **Q4 — candidate identity.** The streak needs the same edge set each
   time. A random branch can leave one edge out of one full ledger and
   reset the streak; a growing union (reset only on a non-member row)
   would not. Exact identity until a workload shows it.

## 7. References

- `docs/design/52-recurrence-resident-promotion.md`: resident sets, the
  sentinel key, mixed support, the drain rules, the demotion notice.
- `docs/design/17-exit-branch-patching.md` §B3/B4: promotion grammar.
- `docs/design/47-f64-array-append.md`: fallback regions, parked proofs.
- `src/trace_link.zig`: `considerSilentPromotion`, `promoteResidentSet`.
- `src/trace_native_registry.zig`: `observePromotionCandidate`,
  `checkPromotable`, the demotion notice.
- `src/trace_regionops.zig`: `closeRegionBecause`,
  `demotePromotionsForRegionReason`, `applyWindowDecision`.
- `src/trace_region_topology_build.zig`: the receipt-map filters.
- TODO.md: "A loop of a few dozen iterations per call never goes silent".
