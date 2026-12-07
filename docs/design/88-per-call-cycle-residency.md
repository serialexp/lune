# Promoted cycles that outlive the call — Design

Status: complete
Owner: Bart + agents
Last updated: 2026-12-08

## Implementation status

Tracking the gap between this design and what's on the main branch.
Tick items as they land; move whole sections to "done" once everything
inside them is checked.

### Done

- [x] **Q1 — what a quiet region still counts.** Bart 2026-11-13: no
  activations while resident (§3.3 as written).
- [x] **Q2 — `RESIDENT_SET_CAP`.** Bart 2026-11-13: 8. Superseded by
  Q5 (d): Phase 6 removed the cap.
- [x] **Q3 — disuse eviction.** Bart 2026-11-13: build it with Phase 2.
- [x] **Q4 — candidate identity.** Bart 2026-11-13: exact identity.
- [x] **Phase 0 — evidence across activations.** The candidate lives on
  `RegionDef` (`promotion_sig`, streak, last activation and its run,
  epoch); the registry keeps only `promotion_evidence_epoch` (§3.1, "As
  built"). A short ledger and a lifecycle close keep it. An
  activation-scoped promotion needs `promote_after` observations in the
  current activation; a streak that reaches the threshold only by spanning
  activations is held (`silent_promotion_spanning_held`). Tests:
  `trace_promotion_test.zig` "doc 88 P0" ×3. Measured against HEAD plus
  string `==` (instructions, ReleaseFast): board geomean +0.078%;
  records_script holds 39,926 spanning streaks (promotions 0, as before;
  +0.18%); meta_fields +2.11%. That row now promotes 3 sets during warmup
  (short ledgers no longer reset), which records a different head sibling
  first and runs into an older head-selection weakness (TODO.md "Head
  siblings are tried in id order forever"). Every other row is under
  0.3%. Built alongside: `region_defs.get` (a by-value copy of the whole
  def, ~1 KB with the candidate) became `getPtr` at all 18 sites. Before
  that, the larger def cost nsieve +2.2%, scimark-fft +1.5%,
  scimark-sparse +1.2% and nsieve-bit-fp +1.4%.
- [x] **Phase 1 — a primary region's set goes resident.** A streak that
  spans activations publishes a resident set (doc 52's sentinel key) and
  quiets the region (§3.2, §3.3); demotion of the set wakes it. As built:
  `RegionDef.resident` keeps the region out of the receipt maps (the
  topology build's `quiet` filter, shared with dormant fallback regions);
  `trace_link.zig` `publishSpanningResident` closes the activation with
  the new `CloseReason.resident` (no window verdict), rebuilds the maps,
  then publishes. The order matters, since a rebuild demotes every set.
  The notice drain in `syncNativeInvalidation` clears `resident` and
  schedules a rebuild. Phase 0's `silent_promotion_spanning_held` became
  `silent_spanning_residents`; a spanning streak that finds the one
  resident slot taken counts as `resident_occupied` (Phase 2 lifts the
  cap). Built alongside: `creditRegionWork` re-reads the def only when
  `region_defs_gen` moved, instead of a hash lookup per credited window.
  Tests: `trace_promotion_test.zig` "doc 88 P0/P1" and "doc 88 P0: four
  observations inside one activation". Measured against HEAD plus string
  `==` before Phase 0 (instructions, ReleaseFast, Phases 0–1 together):
  board geomean −0.294%. records_script −8.64% (output unchanged; region 0
  goes resident, 718,510 silent transitions; region 2 waits on the single
  slot, resident-occupied 19,955). nsieve −4.36%, sieve_int −4.00%,
  nsieve-bit −2.20%, repack −1.36%, meta_ops −1.15%, scimark-fft −0.97%,
  nsieve-bit-fp −0.69%, scimark-sparse −0.66%; most of that comes from the
  `creditRegionWork` change. meta_fields +2.17% is Phase 0's head-sibling
  row. io_lines +0.87% is `interp.recordHost` from uncommitted work in
  the tree that is not part of this change, and proc_capture/proc_pipe
  are process-spawn rows.
- [x] **Phase 2 — more than one resident set.** `RESIDENT_SET_CAP` = 8,
  `PROVENANCE_VERDICT_CAP` = 9 × 16 + 32 = 176, the demotion notice as a
  list with an overflow fallback (§3.4), disuse eviction (§3.6). Extended
  beyond the original plan: a topology rebuild or region invalidation no
  longer demotes resident sets wholesale. It re-proves each one against
  the new definitions instead (§3.4 "As built"); without that, every
  publication's rebuild evicted the sets already resident. Tests:
  `trace_promotion_test.zig` "doc 88 P2" ×4, the `.vanished` check in
  `trace_region_test.zig` "A-ii.4 discovery". Measured against the same
  base (instructions, ReleaseFast, Phases 0–2): board geomean −0.516%,
  records_script −19.37% (two regions resident at once, 0 demotions,
  1,698,486 silent transitions against Phase 1's 718,510; output
  unchanged). Every other row is as after Phase 1. Across the board only
  records_script publishes resident sets, and disuse never fires at the
  default 4096 ledgers.
- [x] **Phase 3 — fallback regions take the same path.** A parked proof
  taken by a new activation publishes resident through
  `publishSpanningResident` when a slot is free (§3.5 "As built"); with
  every slot taken it re-promotes activation-scoped as before. Counter
  `silent_parked_residents` (a subset of `silent_spanning_residents`).
  Tests: `trace_promotion_test.zig` "C' parked proof" (now expects
  residency) and "doc 88 P3: with every resident slot taken"; the
  assertions in `interp_native_test.zig` "frame motion: recursion between
  the rounds" and `interp_exit_side_test.zig` "doc 58 §4.8" moved from
  "region still in the receipt maps" / parked reuses to residency.
  Measured against Phase 2 (instructions, ReleaseFast): board geomean
  −0.770%. scimark-lu −15.56%, scimark-sparse −15.53%, scimark-fft −9.55%,
  scimark-sor −4.93%, grid_matmul −1.63%, grid_matmul_f64 −1.51%. Parked
  reuses drop to 0 on all of them. lu, sor and sparse each publish one
  resident set and keep 2 demotions; grid_matmul publishes 2. fft
  publishes 2 but still runs 1,008 activation-scoped promotions and 1,007
  demotions in another region, and nsieve-bit-fp (2,452 of each, no
  resident) is unchanged. Both are for Phase 4. Every other row is under
  0.3%; proc_pipe's +1.03% is process-spawn noise (±3% between runs of
  the same binary).
- [x] **Phase 4 — measurement.** §5 "Results". Board against the
  pre-Phase-0 base (instructions, ReleaseFast, both with string `==`):
  geomean −1.247% over the 66 existing rows, nothing up by more than 0.3%
  except meta_fields +2.20% (Phase 0's head-sibling row) and io_lines
  +0.87% (the other agent's `recordHost`). records_script −19.37%,
  `count:5` 41.2 cycles a traced iteration (237 before; tier 0 ~122).
  Adversarial rows added as `bench/resident_tenancy.lua`
  (`resident_many`, `resident_phase`, `resident_alternate`, hashgate
  digests for all three modes).
- [x] **Q5 — the cliff past `RESIDENT_SET_CAP`.** Settled 2026-11-13 as
  option (d), no fixed cap (§6 Q5, §7). Bart asked for second opinions:
  Codex recommended (d) (Antigravity's quota was exhausted), and the
  code confirmed its finding that the drain scans every published edge.
- [x] **Phase 5 — the drain walks what fired.** §7.2, built as its "As
  built" paragraph describes: metadata carries its set's index, the
  epilogue links each edge into a per-call touched chain at its first
  firing, the drain dedupes the chain to sets and visits only those, and
  return evidence is a per-drain stamp on the parent trace. Cap still 8.
  `--jit-debug` logs byte-identical with the old drain on all 69 board
  rows. Measured against HEAD plus string `==` (instructions,
  ReleaseFast): board geomean −0.089%; `resident_many` K = 1, 2, 4, 8 at
  5.85, 5.80, 5.79, 5.78 G (5.75, 5.83, 6.06, 6.54 G before), K = 9
  −7.34%, K = 12 −3.31%; resident_phase −10.97%, resident_many (K = 12)
  −3.22%. Rows that fire promoted edges pay the one compare and branch per
  firing §7.2 budgets: scimark-sparse +0.96%, scimark-fft +0.79%,
  resident_alternate +1.29%, nsieve +0.48%, ray +0.46% (callgrind on fft:
  the whole delta is native paths gaining 2 or 4 instructions; cycles
  within noise). K = 1 is +1.67%: that compare (46 firings a call) and a
  4-entry chain walk.
- [x] **Phase 6 — no fixed cap.** §7.3, built as its "As built"
  paragraph describes: `RESIDENT_SET_CAP`, `PROVENANCE_VERDICT_CAP` and
  `resident_occupied` are gone; the provenance buffers are
  `TraceState`-owned and reserved by `ensureProvenanceCapacity`; the
  notice list is growable; a region → resident set index answers
  `regionHasResidentSet`. Tests: `trace_promotion_test.zig` "doc 88 P2/P6"
  (12 resident sets) and "doc 88 P6" (a parked proof publishes resident
  with 9 others live). `--jit-debug` logs identical with Phase 5 on 67 of
  69 board rows once the removed counter and code addresses are filtered
  out; the two resident rows differ by design. Measured against Phase 5
  (instructions, ReleaseFast): board geomean −1.383%, resident_many
  (K = 12) −58.62%, resident_phase −4.67%, nothing up. `resident_many`
  K = 1..8 −0.07%; K = 9 −30.7%, 16 −69.2%, 32 −81.0%, 64 −86.5%,
  128 −88.5%, 256 −86.9%. Not flat yet: per call 12.7k instructions at
  K = 8, 14.2k at 32, 25.5k at 128, 53.5k at 256 (tier 0: 17.9k at every
  K). The next bullet is why.
- [x] **Time to residency no longer grows with K.** §3.1 "As built
  (follow-up)". Every topology rebuild used to bump the global
  `promotion_evidence_epoch` and drop every parked proof, and every
  resident publication rebuilds, so each publication restarted every
  other region's streak and regions went resident one at a time
  (candidates 1,635 at K = 32, 99,199 at K = 256, about 1.5 K²). A rebuild
  now resets evidence per region: `RegionDef.defs_epoch` moves (and the
  candidate clears) only for a region whose owner, armable verdict,
  fallback owner or dormancy changed, that came back from vanished, or
  that was tombstoned; a parked proof records the `defs_epoch` it was
  parked under and is stale past it. Activation sets a rebuild demotes
  count under the new `region_defs` reason. Tests:
  `trace_promotion_test.zig` "doc 88 P6: one region's resident
  publication leaves another region's streak running" (fails with the
  bump restored) and "... a change to a region's own definition restarts
  its candidate and makes its parked proof stale"; `interp_phaseq_test.zig`
  "...the region rebuild keeps them too". `--jit-debug` logs identical
  with Phase 6 on 60 of 69 rows once the new `defs=` field and code
  addresses are filtered out; of the nine, four move one demotion from
  `trace` to `defs`, two keep a parked proof past the rebuild until
  membership growth drops it (same outcome), and records_script,
  resident_many and resident_phase publish earlier. Measured against
  Phase 6 (instructions, ReleaseFast): board geomean −0.070%, nothing up
  (proc_pipe's −2.83% is its process-spawn noise, ±3% run to run in both
  binaries). `resident_many` K = 1 +0.00%, 2 −0.13%, 4 −0.44%, 8 −1.04%,
  9 −1.24%, 12 −1.84%, 16 −2.59%, 32 −6.52%, 64 −16.49%, 128 −36.43%,
  256 −62.17%. Per call 12.6k instructions at K = 8, 13.3k at 32, 16.2k
  at 128, 20.3k at 256, all under tier 0's 17.9k except K = 256.
- [x] **scimark-fft's second region and nsieve-bit-fp now span.** §3.1
  "As built (follow-up 2)". Two causes, both general: the evidence's
  "activation" was the call (`call_seq`), so a region closed and reopened
  inside one call (nsieve-bit-fp's inner loop, once per prime, 2,450
  closes under one activation id) never spanned; and a successful
  activation-scoped promotion cleared the candidate, so only fallback
  regions (parked proofs) could carry a set across a close. Evidence now
  counts region episodes (`RegionDef.episode`, moved at every close), the
  candidate survives a promotion, and a full ledger while the episode's
  own set is live leaves the candidate alone (the detector cannot see
  promoted edges). Test: `trace_promotion_test.zig` "doc 88 §3.1: a region
  closed and reopened inside one call spans episodes ...". fft: 15
  promotions and 13 demotions (1,008 / 1,007 before), 4 spanning and 2
  parked residents. nsieve-bit-fp: 14 promotions (2,452), 3 spanning
  residents. Measured against 73aabe0 (instructions, ReleaseFast): board
  geomean −0.198%, scimark-fft −15.15%, nsieve −1.00%, nsieve-bit −0.79%,
  nsieve-bit-fp +4.18% (cycles +1.3%, median of 15 interleaved runs; next
  bullet), every row's output identical. Two tests that pinned incidental
  counts were widened: "frame motion: recursion between the rounds ..."
  accepts either resident path, and "doc 56 Phase 3: a wanted exit binds
  ..." asks for one chain bind, not two (a mutation that drops the bind
  still fails it, on the give-up equality).

- [x] **String `==` lands on top** (`0d4a800`; TODO.md, CURRENT_TASK doc 87 entry):
  re-measured against 6ad92f6 (instructions, ReleaseFast, 69 rows):
  `records_script` −3.043% (8,035 M → 7,791 M), board geomean −0.070%,
  every other non-OS row within ±0.15%. `just test` + `just hashgate`
  (ReleaseFast + Debug, 207 digests) green.
- [x] **nsieve-bit-fp's `while kidx >= cm` trace forms only by luck** (`6c2d457`).
  Fixed two general causes in `src/trace.zig`: (1) past
  `lleave_fast_retries`, `.loop_leave` now backs off exponentially in
  the anchor's OWN back-edge count (batched by `GATE_SKIP = 64`,
  mirroring LuaJIT's per-pc `penalty_pc` hotcount, capped at
  `backoff_max` without permanent abandonment) instead of striking the
  global-tick `record_gate` where unrelated loops burned all 6 strikes
  during an early 1-trip phase; (2) `finishSideTraceProvenance` no
  longer adds a coarse-deopt same-anchor `provenance_edge`
  (`sibling_handoff`) for an exit-side commit carrying modified state
  (`slots_len != 0` or `!exitIsPreEffect`), preserving the zero-write
  pre-effect `sibling_handoff` fast path (`guard_append` on
  `scimark-sparse`/`spectral-norm`). Measured against 0d4a800
  (ReleaseFast, 69 rows): `nsieve-bit-fp` −24.050% (2,954 M → 2,244 M;
  `nsieve:35` 99.3% traced, 99.9% loop coverage), board geomean
  −0.355%, zero regressions. `just test` + `just hashgate` (207
  digests, ReleaseFast + Debug) green.
- [x] **In-place quieting on resident publication (eliminates O(R) topology rebuild).**
  `trace_region_topology_build.build` now emits a per-region reverse
  index (`region_index_keys`) of every key referencing each region in
  `source_exit_regions`, `dest_entry_regions`, and
  `arrival_entry_regions`. `publishSpanningResident` (`src/trace_link.zig`)
  calls `RegionPolicy.quietRegionInReceiptMaps(gpa, rid)` in
  O(|keys(`rid`)|) — zero allocations for singleton buckets — instead of
  a full `rebuildRegions()` whenever `!pending_region_rebuild` (falling
  back to `rebuildRegions()` on pending rebuild or OOM). Test:
  `src/trace_promotion_test.zig` "doc 88 P6 follow-up: resident
  publication quiets receipt maps in-place with zero topology rebuilds".
  Measured against 6c2d457 (ReleaseFast, `perf stat -e instructions:u`):
  `resident_many 1000 K=256` −23.11% (11.77 G → 9.05 G, −2.72 G),
  `resident_many 4000 K=256` −12.91% (21.07 G → 18.35 G, −2.72 G),
  `resident_many 4000 K=64` −4.63%, `resident_many` board row
  (`4000 K=12`) −1.01%, `resident_phase` −0.208%, 69-row board geomean
  −0.013%. `just test` + `just hashgate` (207 digests, ReleaseFast +
  Debug) green.

### Outstanding

None.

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

**Amended 2026-11-13, before Phase 0 was built: one candidate per
region.** The three changes above keep a single global candidate slot,
and that cannot work: records_script's per-call regions interleave within
one round (`carried`, `count`, `configured`, `refine`), so each region's
full ledger replaces the others' candidate long before any reaches the
threshold. The candidate moves onto `RegionDef`, next to doc 52's
recurrence signature, and supersedes the global slot (one model; the
registry's `promotion_candidate*` fields and their resets go):

1. **A pointer-free signature per region.** Parallel scalar arrays of the
   detected set's edges in canonical order (parent trace id, cell, child
   trace id, kind), a streak, and the first and last activation the
   streak was observed in. Trace ids are never reused
   (`next_trace_id`), so a retired or re-armed edge cannot match a stale
   signature, and nothing holds a pointer that retirement would have to
   chase: the registry's mutation resets become unnecessary. A slot
   re-armed to another child shows up as a mismatch at the next
   observation.
2. **Observation.** A full-cap `.yielded` ledger resolved to region R's
   active activation (the existing context, active-region, accumulator
   and frozen checks) runs detection for R as today. A detected set equal
   to R's signature adds one to R's streak and records the activation as
   the last; a different set replaces the signature (streak 1); no
   promotable set clears R's signature. Other regions' signatures are
   untouched.
3. **Nothing else resets it.** A short ledger neither counts nor resets
   (its region is often closing at that drain, and checking it against
   every live signature would put a scan on every short drain in every
   program; doc 52's argument applies: a mis-estimate costs economics,
   never correctness, because promotion re-validates). A lifecycle close
   keeps it. Invalidation, a defs mutation and an election-tier flip clear
   it, with the recurrence fields. A successful promotion clears it.
4. **Threshold.** At `promote_after`, a streak whose first and last
   activation are equal publishes activation-scoped as today; a streak
   that spans activations holds in Phase 0 (saturating, nothing
   published) and publishes resident in Phase 1.

**As built (Phase 0), two refinements of the amendment.** Item 1 says the
registry's mutation resets become unnecessary. They do not entirely:
pointer-free identity catches a slot re-armed to another child, but not a
disarm followed by an identical re-arm between two observations, which
today's resets treat as a broken streak. So the registry keeps one
counter, `promotion_evidence_epoch`, bumped at exactly the old reset sites
(fresh arm, changed re-arm, retire, disarm, a negative demotion, a
membership change, `clear`). A region's signature records the epoch it was
observed under, and a different epoch restarts the streak. The registry
never touches region state. In records_script's steady state there are 16
real arms over the whole run, so the epoch does not stall cross-call
streaks. Item 4's "first and last activation" became the last activation
plus the number of observations made in it (`promotion_last_run`). An
activation-scoped promotion needs `promotion_last_run >= promote_after`,
so a partial streak from an earlier activation never delays promotion
inside the current one. The streak spans activations exactly when it is
larger than `promotion_last_run`.

**As built (follow-up, 2026-11-14): a rebuild resets per region.** The
list above put "a membership change" among the epoch's bump sites, and a
topology rebuild counted as one: it bumped the epoch and dropped every
parked proof. A region id is interned by its edge set, and an
incompatible rebind tombstones the region instead of changing it, so a
rebuild never changes a live region's membership. What a rebuild can
change is a region's own definition: its owner, its armable verdict,
its fallback owner, its dormancy, whether it came back from vanished,
whether it is now a tombstone. Each `RegionDef` carries a `defs_epoch`
that `noteDefsChange` moves (clearing the candidate) at exactly those
changes, and a parked proof records the `defs_epoch` it was parked
under. The rebuild path (`demoteActivationSetsForRegionDefsMutation`) no
longer touches the global epoch or the parked proofs; the wholesale path
(`demoteSetsForRegionDefsMutation`, an epoch clear) still does. Under
the old rule each resident publication, which rebuilds, restarted every
other region's streak, so time to residency was quadratic in the number
of regions (§7.3 "As built", last bullet; measured in Implementation
status).

**As built (follow-up 2, 2026-11-14): evidence spans episodes, not calls.**
Item 1's "activation" was the activation key's `call_seq`. A close demotes
a region's activation set whether or not the call goes on, so a loop that
exits and is entered again inside one call (once per outer iteration) is
the per-call shape again, but its observations all carried one activation
id and never spanned. `RegionDef.episode` moves at every close
(`closeRegionBecause`), and the candidate records the episode instead of
the call. Two smaller changes follow from it. A successful
activation-scoped promotion keeps the candidate: a lifecycle close
leaves the epoch alone, so the next episode's first matching full-cap
ledger spans and publishes resident, while a negative demotion still
bumps the epoch and restarts the streak. And a full-cap ledger that
arrives while the episode's own set is live (`keyOwnsSet`) is skipped:
the detector cannot see promoted edges, so it would have read as "no
promotable set" and cleared the candidate. With this, primary regions
carry a set across a close the way fallback regions do through parked
proofs.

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

(Phase 6, §7.3, later removed the cap, the formula and the fixed list.)

**As built.** Three things the plan above did not foresee:

- Every region-defs mutation used to demote every promoted set
  (`demoteSetsForRegionDefsMutation`: "no promoted set may survive the gen
  bump"). Resident publication rebuilds the receipt maps (§3.2), so a second
  resident region's publication demoted the first, and the two traded the
  slot forever. A rebuild and a region invalidation now demote only the
  activation sets (`demoteActivationSetsForRegionDefsMutation`); resident
  sets stay published and `revalidateResidentSets` re-proves each against
  the definitions as they then stand, through the same `residentProof` that
  publication uses. A set whose region is tombstoned, no longer armable,
  out of the graph, or whose edges are no longer members or no longer match
  their links demotes, and its notice wakes the region. An activation set
  holds a frozen accumulator that the mutation invalidates; a resident set
  holds none, so re-proof covers its whole claim.
- Two parts of the re-proof differ from first publication. The edge's
  silent data cell must hold the set's own metadata address, not 0. And a
  seeded child whose episode is not live at the drain (`.no_episode`)
  passes, because that answer is about the frame, not the page, and a
  resident set runs across frames by design (its prologue re-seeds on
  entry). Only the structural answers demote. records_script's two resident
  regions had demoted each other 5,706 times on `.no_episode` alone.
- A region whose cycle leaves the graph keeps its def and id (it merged
  into a larger cycle, interned under a new id). `RegionDef.topology`
  (`publishTopology` marks it `.vanished`) makes re-proof fail there, so
  the stale set's cells do not block the region that replaced it.

### 3.5 Fallback regions (Phase 3)

A fallback region that re-promotes from a parked proof at every
activation (the scimark rows, grid_matmul) satisfies §3.2's spanning
condition by its second activation; it publishes resident and stops the
per-activation promote/demote. The parked-proof path stays for regions
that never get there. Doc 52's recurrence path is unchanged.

**As built (Phase 3).** The hook is the parked-proof branch of
`considerSilentPromotion`. A taken proof promoted in an earlier
activation of the same region, and the current full-cap ledger is this
activation's pressure, which together are §3.2's spanning condition. So
the branch first offers the proof to `publishSpanningResident`, which now
returns `held` / `published` / `rejected`. `published` counts
`silent_parked_residents`. `rejected` (`promoteResidentSet` failed after the
activation had already closed for publication) returns without a
promotion: there is no activation left to promote into, and the region
returns to the maps at the next drain. `held` (no free
slot, or the region already owns a resident set) falls through to the
activation-scoped parked reuse.

### 3.6 Tenancy

A resident set has no economic eviction (doc 52 "Resident lifetime"). With
several resident sets and primary regions this matters more: a phase that
ends leaves its sets published and its regions quiet. Doc 52's named
contingency, disuse eviction (a per-set count of observed dispatcher
ledgers in which the set fired nothing, demoting at a threshold), is Q3.

**As built (Phase 2).** The clock is `disuse_clock`, one tick per drained
dispatcher ledger (`driveDispatcherLedger`'s drain tail, next to
`considerSilentPromotion`), so it is a pure function of the receipt stream.
A resident set stamps the clock when it fires (`driveSilentBurst`) and when
it is published. `disuse_next_check` holds the earliest deadline, so the
common tick is an add and a compare. The sweep demotes any resident set
whose last firing is `config.resident_disuse_ledgers` (4096) or more ticks
old, with the new `DemotionReason.disuse`. That reason, like a lifecycle
close, does not invalidate other regions' promotion evidence. The notice
wakes the region.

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

**Results (Phase 4, 2026-11-13).** Instructions (`instructions:u`,
ReleaseFast, `--trace --jit-native`). Base = the commit before Phase 0
plus string `==`; candidate = Phase 3 (f1cf62c) plus string `==`.

| row | base | Phase 3 | Δ |
|---|---:|---:|---:|
| records_script | 9,659 M | 7,789 M | −19.37% |
| scimark-sparse | 2,264 M | 1,900 M | −16.08% |
| scimark-lu | 1,823 M | 1,540 M | −15.55% |
| scimark-fft | 1,537 M | 1,377 M | −10.39% |
| scimark-sor | 872 M | 829 M | −4.96% |
| nsieve | 287 M | 275 M | −4.35% |
| sieve_int | 125 M | 120 M | −3.99% |
| nsieve-bit | 179 M | 175 M | −2.20% |
| grid_matmul | 472 M | 464 M | −1.69% |
| grid_matmul_f64 | 511 M | 503 M | −1.56% |
| nsieve-bit-fp | 2,845 M | 2,829 M | −0.57% |
| meta_fields | 1,327 M | 1,356 M | +2.20% |
| board geomean (66 rows) | | | −1.247% |

The prediction above was too pessimistic. With the seam gone,
records_script's `count:5` runs 41.2 cycles a traced iteration
(`--jit-stats`), so it is about 3× faster than tier 0, not at parity.

Adversarial rows (`bench/resident_tenancy.lua`):

- **(a) more cycles than slots** (`many`, 480k calls of a 48-iteration
  branchy loop spread over K distinct protos; base / Phase 3 / tier 0):

  | K | base | Phase 3 | tier 0 |
  |---:|---:|---:|---:|
  | 1 | 26.1 G | 5.75 G | 8.69 G |
  | 4 | 28.3 G | 6.05 G | 8.62 G |
  | 8 | 30.7 G | 6.54 G | 8.61 G |
  | 9 | 31.4 G | 9.19 G | 8.61 G |
  | 12 | 34.3 G | 15.2 G | 8.61 G |
  | 16 | 36.4 G | 20.5 G | 8.61 G |

  No churn: at K = 12, 8 sets publish, none demote, and the other four
  streaks are held 159,878 times (`resident_occupied`). But a held cycle
  runs at the pre-doc-88 per-call cost (the base column, 3–4× tier 0), so
  past the cap the row degrades linearly toward the base. That is Q5.
- **(b) tenancy turnover** (`phase`: eight cycles fill the slots, then
  eight different ones run and the first eight never run again): the
  first eight sets are evicted by disuse (8 `disuse` demotions), all 16
  end up resident, and the held streaks during the changeover (2,004)
  are the same at 2,000 and 60,000 rounds, so the turnover cost is
  bounded. 60,000 rounds: 13.4 G against tier 0's 17.2 G. A phase
  that drains no dispatcher ledgers never ticks the disuse clock, so a
  stale set stays published through it; it costs nothing measurable,
  because nothing consults it.
- **(c) alternating shape** (`alternate`): both branch patterns are
  edges of one armed sibling cycle, so one 4-edge set publishes once
  (streak 4, 2 of it in-activation) and never demotes. 295 M against
  the base's 1,304 M (−77%). The row pins "no churn", not "no
  promotion".

## 6. Open questions for review

All four answered by Bart on 2026-11-13 (checklist above): (a) for Q1,
8 for Q2, disuse eviction with Phase 2, exact identity. The options are
kept as they were put.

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
5. **Q5 — past the cap (open, 2026-11-13).** §5 (a): a held per-call
   cycle pays the pre-doc-88 cost. What the cap bounds today: the
   per-native-call provenance array on the stack
   (`(cap + 1) × PROMOTED_SET_CAP + LEDGER_CAP` verdicts), the inline
   `silent_provenance` array in `TraceState`, the notice list, and the
   per-burst scan over live sets in `driveSilentBurst`. Options:
   (a) keep 8 and accept the cliff (no worse than before doc 88);
   (b) raise the cap (16: 304 verdicts) — moves the cliff, costs stack
   and burst-scan width; (c) replacement by heat with hysteresis — a
   held streak displaces the resident set that fired least over the last
   disuse window, but round-robin K > cap would churn without a margin;
   (d) no fixed cap — growable registry and a provenance array sized by
   the sets a call actually touches, which removes the cliff at the cost
   of reworking the provenance sizing argument.

## 7. Past the cap (Phases 5–6)

### 7.1 What the cap was really bounding

§5 (a) shows the cliff, but the same table shows a second cost: at equal
work `resident_many` goes from 5.75 G (K = 1) to 6.54 G (K = 8), +14%,
with no held streak at all. `driveSilentBurst` is O(E + H·E) in the
published edges E, not in what fired: `silentCellOwner` scans every
metadata cell of every set to resolve each endpoint, the expansion and
the totals walk every set and cell, `silentSiblingEvidence` scans every
edge again for each fired sibling edge H, and `clearSilentSummaries`
zeroes every summary. `prepareNativeEntry` walks every set on every
native entry while an activation set is live. A resident set that does
not fire still taxes every burst. A larger cap would move the cliff and
raise that tax; replacement by heat would churn on round-robin. The
coupling of per-call cost to global residency is the flaw, so the fix is
a drain whose cost is in what fired (§6 Q5 (d)).

### 7.2 Phase 5 — the drain walks what fired

- **Metadata names its set.** `SilentExitMetadata` gains `set_id` and
  `phase` (runtime-only; native never reads them) and `touched_next`
  (native-written). A set's metadata slice is heap-owned and stable for
  the set's life; set ids are never reused.
- **Set id → index.** `NativePhysicalRegistry` keeps a map from set id
  to its index in `promoted_sets`, maintained at the one append
  (publication) and the one `swapRemove` (`demoteSetReason`). Owner
  lookup, `demoteSetsTouching` and the pending-demotion drain resolve
  through it instead of scanning.
- **The touched chain.** `NativeResult` gains `silent_touched`, zeroed at
  call entry with the other silent fields. The epilogue, when a cell's
  `firings` becomes 1, pushes the metadata: `md.touched_next =
  result.silent_touched; result.silent_touched = md`. One compare and
  branch per firing; the push runs once per edge per call.
- **The drain.** `driveSilentBurst` copies the chain into reusable
  scratch, sorts it by `(set index, phase)` — storage order, so every
  counter, credit and staged verdict comes out in the same order as
  today — and runs the totals, the expansion and the per-set work over
  it. Per-set aggregates are summed per run of equal set index.
  Return evidence (`silentSiblingEvidence`) becomes one lookup into a
  `(parent id, max last ordinal)` table built by a second sort of the
  touched cells; only touched cells have a nonzero ordinal, so this is
  exactly the old scan's answer. Clearing zeroes the touched cells and
  unlinks the chain. The storage-consistency check covers touched sets.
- **The entry sweep.** `prepareNativeEntry` walks a list of the live
  activation sets' ids (at most a handful; the sweep keeps it at one at
  native-call time) instead of every set.

Cost after Phase 5: a burst is O(F log F + L) for F fired edges and L
suffix rows, independent of idle residents; native entry is O(live
activation sets). The F bound is `min(published edges, silent budget)`.

Gate: since order is preserved, `--jit-debug` logs must be
byte-identical with the Phase 4 binary on all board rows, and output
digests unchanged. `resident_many` at K = 1..8 should flatten.

**As built.** The plan above, built first, met the gate's order but not
its cost: at K = 1 it was +6.6% against Phase 4, with `std.mem.sort`, the
id-map lookup per chain entry and the per-parent sort as the extra work
(callgrind, x86_64_v3 builds). Three changes took it out:

- The metadata carries its set's **index** (`set_index`), not its id;
  `demoteSetReason` rewrites the moved set's indices after its
  `swapRemove`. Owner lookup checks the index is in range and that the
  address is that set's own cell, so no map lookup runs in a drain. The id
  → index map stays for `drainBarrierSlow`, `demoteSetsTouching` and the
  entry sweep.
- The drain works per **set**, not per edge. `collectTouched` dedupes the
  chain to set indices with a per-set `drain_stamp`, and orders them by
  index (one set needs no sort). The totals, the expansion and the clear
  then scan each touched set's cells, skipping cells that did not fire,
  just as the old drain did for every set. A cycle entered mid-ring
  links its edges in rotated order, so sorting edges cost a sort every
  burst. The check that every chain entry was a fired cell is a count:
  fired cells across the touched sets must equal the chain length.
- Return evidence is a **stamp on the parent trace**
  (`TraceRecord.silent_latest_out`/`silent_latest_seq`), folded over the
  fired cells and valid only for the current drain's sequence number, so
  it is never cleared. That replaces the `(parent id, max ordinal)` table
  and its sort.

A burst is O(Σ touched sets' sizes + L), with no work for a set none of
whose edges fired. The native side is as planned: one compare and branch
per firing.

### 7.3 Phase 6 — no fixed cap

- Admission drops `residentSlotFree`/the cap test in `checkPromotable`;
  `resident_occupied` goes away with it.
- Provenance storage: `NativeCallProvenance.verdicts` (a stack array of
  `PROVENANCE_VERDICT_CAP`) and `TraceState.silent_provenance` (inline)
  move to `TraceState`-owned buffers. Per native call the merged verdicts
  are at most H + (L − 1) ≤ F + 31, so a capacity of (published edges +
  `LEDGER_CAP`) suffices; it is reserved at publication (a safe point,
  where OOM fails the promotion closed), never during a call or a drain.
  Capture and settle never overlap (settlement precedes the next native
  entry; `drainBarrier` panics inside a replay walk), so one buffer
  serves every origin.
- The resident demotion notice list becomes a growable list reserved at
  publication; the wake is idempotent, so the drain tolerates duplicates
  and the dedupe scan goes.
- Known O(R²) left, at publication only: each resident publication
  rebuilds the topology, which re-proves every resident set (§3.4 "As
  built"). Bounded by the number of publications, never per call;
  measured by `resident_many` at K = 256.
- Disuse eviction stays (Bart's Q3). Without a cap it no longer frees
  slots; it reclaims a dead phase's sets and their region's quiet.

**As built.** As planned, with four details:

- `ensureProvenanceCapacity(extra_edges)` reserves both buffers to
  published edges + `extra_edges` + `LEDGER_CAP`. Two callers:
  `promoteSet`/`promoteResidentSet` before the registry publishes, and
  `addProvenanceEdge`, now the only way a provenance edge is added (an
  ordinary capture needs an edge, so that covers the L − 1 bound).
  `NativeCallProvenance` is a count. The verdicts sit in
  `TraceState.provenance_verdicts`, and a safety-build flag checks that
  capture and settle never nest. The reporting suffix in
  `stageSilentSuffixProvenance` keeps a `[LEDGER_CAP]` stack array: an
  ordinary capture over at most L rows yields at most L − 1 verdicts.
- The recurrence path's "this region already owns its resident set" hold
  counts as `region_owned`, and `regionHasResidentSet` is a lookup in
  `resident_set_by_region`, maintained at publication and demotion. It
  used to scan every set.
- The notice list is reserved at each resident publication to one entry
  per live resident set and drops its dedupe scan. `syncNativeInvalidation`
  wakes from the list in place, then clears it.
- `resident_many` at K = 256 found the cost that was hidden behind the
  cap: time to residency is quadratic in K, because each publication's
  rebuild bumps the global evidence epoch. The rebuild itself is the
  O(R²) this section accepts. The epoch bump is gone: a rebuild now
  resets evidence per region (§3.1 "As built (follow-up)").

## 8. References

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
