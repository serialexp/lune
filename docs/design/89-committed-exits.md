# 89 — Committed exits: retiring entry replay — Design

Status: partial — Phases 0–7, the Phase 8 groundwork and §6.15 items 1–9 landed, `.link` admission included, the link contract's parts 1, 1b (its tests complete), 2, 3, 4 and 5, and increment 2's test list (round 13 closed, both reviewers approve), and §6.16 increments 1 and 2 (one-shot traces commit with every exit merged, stitched loop roots included; round 21 closed, both reviewers approve), and §6.17's P0, P1 (precise records in the one record store, one restore on both tiers; round 23 closed, both reviewers approve) and P2 (one mode: a precise recording is a committed trace with `inline_effects`; round 24 closed, both reviewers approve), and P3 (the lazy `guard_gc`, no forced loads, one own-effect rule; round 27 closed, both reviewers approve), the merge lift deferred on its census, and Phase 9's capacity check at an inlined call (`guard_room`) and F1 (records in inlined frames, 2026-12-22) and F4a (side traces that start inside inlined frames, plain calls, 2026-12-22, reviewed as built in round 31) and F3 (the multret top on an exit record, reviewed in round 32, 2026-12-23) and F4b (side traces that start inside protected and metamethod frames, 2026-12-23, reviewed and measured in round 34, 2026-12-24) and F2 (records in glue traces, built, reviewed and fixed in round 35, 2026-12-24, §6.18 "As built: F2"); committed exits are on by default (`--jit-no-committed-exits` turns them off); Phase 10 planned and not started (§7.1–§7.8; round-2 revision done, Q1–Q7 settled); Phase 9's leftovers, the rest of Phase 8 and Phase 11 outstanding. Revision 5 (five review rounds; Codex and Antigravity both APPROVE; §12), §6.15 approved in rounds 6–9, its implementation corrections in rounds 10–11, item 9 in round 12; item 8 as built in round 13 (runtime approved; test list approved after six passes and two confirmations, 2026-12-12); sibling roots at one header and the carried link contract in round 14; part 1b in round 15; part 4 as built in round 16; part 5 in round 17 (Codex only); two fixes found writing increment 2's tests in round 18. Antigravity was out of quota for rounds 17 and 18; Bart decided (2026-12-12) that Codex and a Claude reviewer carry the rounds from here, and the Claude reviewer approved both.
Owner: Bart + agents
Last updated: 2026-12-24 (Phase 10 planned, §7.1–§7.8; before that, F2 reviewed, fixed and measured, §12 Round 35; before that, F2 built and measured, §6.18 "As built: F2" and §12 Round 35; before that, F4b reviewed and measured, §12 Round 34; before that, F2 design settled, §6.18 and §12 Round 33; before that, F4b built, §6.19 "As built: F4b"; before that, F3 reviewed and measured, §12 Round 32; before that, F3 publication witnesses strengthened, §6.18; before that, F4b worked out in §6.19 and F4a's board explained in §12 Round 31; before that, F3 built, §6.18; before that, F4a reviewed as built, §12 Round 31; before that, Phase 9 F4a landed: §6.19 "As built"; before that, §6.19 written: side traces that start inside inlined frames, F4; before that, Phase 9 F1 landed, with three older bugs its measurement found: a loop closed inside a recursive call of its own function, a frame-link request that was never dropped, and `href` missing from the side exits; board geomean -0.907% against the board before F1; before that, 2026-12-21, §6.18, Phase 9's plan in three increments (F1 inlined frames, F3 multret top, F2 glue), revised twice in review round 29 (frame images per push site, closures carried in the exit result, every consumer, the collector's own slot rule, per-frame liveness), second confirmation owed; before that, round 28 closed on Phase 9's capacity check; `tostring()` with a Lua `__tostring` is a host barrier, fixing an object-id divergence older than this doc (tostring_meta at tier-0 speed until precise traces inline); before that, Phase 9's first slice landed: `guard_room`, the capacity check at an inlined call, fixing an inlined call that passed tier 0's depth and slab walls (older than this doc); before that, the merge lift measured and deferred: an effect loop resumes from a pre-effect exit at most 146 times a run on the board; before that, §6.17 P3 change 3 landed and round 27 closed, both reviewers approve: one own-effect rule, `post` records and raise-only exits outside it, a precise breach aborts, board geomean +0.037% with every structural column identical; before that, P3 change 2 landed and round 26 closed, both reviewers approve: a precise recording loads slots lazily, board geomean -0.054%, trace counts unchanged; before that, P3 change 1 landed and round 25 closed, both reviewers approve after three confirmations: a precise recording takes the lazy `guard_gc`, a host call guards before its `guard_native`, the four `head_walk_fail` qualifiers are gone, board geomean -0.101%; before that, §6.17 P2 landed: `precise` left `DeoptMode`, a precise recording commits with `TraceCode.inline_effects`, wire v9, counter blocks identical on 72 programs apart from the census; before that, §6.17 P1 landed: precise traces keep their records in the one record store and restore them through the generic restore on both tiers; round 23 closed with both reviewers approving after three confirmations; before that, §6.17, the precise unification design: a bug fix P0 and increments P1 to P3, approved by both reviewers in round 22 after six passes; before that: §6.16 increment 2 landed and round 21 closed with both reviewers approving: a stitched loop root commits as a one-shot trace, under native a committed trace with no page is skipped as an entry-replay one is, and a tier 1a walk that ran a stitched root's iteration twice, older than this doc, is fixed. Before that, §6.16 increment 1 landed: head and continuation traces with a `.terminal` tail commit, every exit merged; counter block identical on 76 programs apart from the commit census; rounds 20 and its confirmation, Codex and Claude: R3 also refuses a sunk `sgm_setpos` after another store, and the recorder's alias holes both reviewers reproduced around a gmatch state's cursor and a `_G` handle are fixed; the second confirmation found two more of the same kind, a store reaching `_G` through a `__newindex` hop or a fused index and a sunk store to a state's cells 1 and 2, fixed; a third confirmation one more, an inline store after the step to cells 1 and 2, fixed; Claude then approved; Codex, after three prompts refused on a content flag, found global reads and stores on trace following `_G`'s metatable and a coverage loss behind a gmatch step, fixed; a fifth pass found no wrong result and one coverage regression, fixed by guarding at the global read instead of routing it; a sixth pass had Codex approve and Claude find an older bug outside the recorder, a committed exit or exit adapter that restores a permutation of slab-resident slots writing one before it read it, fixed in both; a seventh pass (Claude only, Codex refused the prompt) approved that fix and found five older faults its fuzzing reached, a wrong result and a Debug panic from a link peel left open at the recording's anchor, close-time guards behind an inline store, a ledger replay case missing with committed exits off, and the precise materializer's unordered slab writes, all fixed; an eighth pass, both reviewers, rejected the peel fix: the peel's in-place rewind kept the discarded body's stores and allocation guard, so on Bart's decision the rewind is deleted and an abort inside a peel re-records the anchor without one; the same pass fixed a ledger-replay panic on a region tombstoned inside its own walk and a tier-1a chain walk that seeded a continuation before the loop's final store; five confirmations followed (2026-12-14), which turned the exit's lost recording request into a bounded owed retry, `ExitSideBudget.retry_refusals` and `retry_firings`, and both reviewers approve)

## Implementation status

Tracking the gap between this design and what's on the main branch.
Tick items as they land; move whole sections to "done" once everything
inside them is checked. Every phase lands behind `just test` and
`just hashgate`. Phases 1–2 land behind the runtime switch
`committed_exits` (default off), as doc 56 did, so the board and every
digest stay identical until Phase 4 turns it on (D6; Phase 3 landed
behind it too). A trace converts as a
whole (§6.1): until Phase 11 a trace that is not commit-eligible keeps
its old contract, so no trace ever mixes the two.

### Done

- [x] **Research round.** LuaJIT exits, snapshots, PHIs and stores (§2);
  mahina's exit model and the ~35 mechanisms that depend on entry replay
  (§3); census of exit attachability across the board (§3.3).
- [x] **End state.** Bart 2026-12-09: retire entry replay (D1).
- [x] **Q1 / Q2 settled.** After second opinions from Codex and
  Antigravity (D2, D3).
- [x] **Phase 0 — baselines.** `tools/jit_board.py` measures every
  `@bench` row under `--jit-native`: min `instructions:u`/`cycles:u` over
  3 runs, native code bytes, traces, `rsp`-operand instructions (objdump
  of the `--dump-native` bytes; the register-pressure proxy for B2), exit
  snapshot bytes and the attach census; `--compare` prints per-row deltas
  and the instruction geomean. Baseline: 
  `bench/results/doc89-board-p0-3e9631e.tsv` (70 rows). The adversarial
  row is `bench/exit_pressure.lua` (64 carried locals, 64 rarely-taken
  branches, two stores per iteration; hashgate digests added): 2.57 G
  instructions, 335 KB of native code in 3 traces, 13,607 `rsp`
  operands, 31 KB of exit snapshots, 176 exits refused `no_back_edge`.
  It runs only 0.7% of its time as a trace: every exit replays to tier-0,
  which runs on until the next entry, so it is also the row that shows
  what committed exits buy. As built, two items moved: exit firing counts
  per kind are counted by `restoreExit` itself in Phase 2 (counting them
  in today's dispatcher means four hand-tuned consume paths, for a number
  Phase 2 measures directly), and the admission-budget boundary tests
  that exist (doc 45's snapshot budgets) are the Phase 0 set; each new
  budget gets its boundary test in the phase that adds it. Nothing
  measures compile time today, so Phase 1 adds the counter (below).
- [x] **Phase 1 — the committed contract (switch off).** Commits
  eabd078 (contract, tier-1a), e973b10 (`hashgate --flag`), 4955d8e
  (wire v7), fa87117 (compile counter). As built:
  `DeoptMode.committed`, decided per trace in finalize
  (`settleCommitted` → `commitVerdict`, refusal kept in
  `TraceCode.commit_refusal`); with `--jit-committed-exits` every
  exit-site op gets its own exit record through `IrInstr.snap`
  (`Snapshot.post` marks a record that resumes past its bytecode; the
  numeric `for`'s loop exit and body re-entry and a branch's not-taken
  successor are post records); `tropt` roots and remaps records through
  `snap`; `exitWork = (ord - 1) + post`. Tier-1a restores a `work > 0`
  exit (the `appliesAtExit` sunk stores, then the record's slots) and
  returns `ExitReason.committed` (wire 7); `work == 0` stays `.normal`,
  which is entry replay exactly. The dispatcher resumes tier-0 at the
  record's pc (`consumeCommittedExit`) with a progress-aware receipt
  (`onCommittedExitReceipt`: `completed + (work > 0)` for the legacy
  thrash rule). Wire v7 carries `deopt_mode`, both snapshot families and
  `exit_snap_by_ord`; the D8 refusal and every exec-log suppression of
  precise traces (and host calls) are gone; the viz reads v7. `--jit-stats`
  prints `committed: traces=N/M exits=K; refused: …` when the switch is on
  and `native compiles: N (bails: B; cycles: C)` always; the board has
  `compile_kc`. Gates: `just test`, `just hashgate` 210/210, and
  `just hashgate --flag=--jit-committed-exits` 210/210 on the Release
  and Debug binaries. Switch off, the board against a HEAD shadow is
  geomean −0.003% instructions (while_shortcircuit_probe +0.55%: per-trace
  record cost; euler14-bit's +1.23% from LLVM un-inlining
  `finishLoopLane`'s memo readers was fixed by marking them `inline`).
  Census, switch on, all 70 rows under `--jit-native`: 117 of 384 traces
  commit (39 rows have one); 9.07 M committed exits fired; refusals
  `trace_shape` 221 (link-tailed, head/continuation, peeled), `no_snapshot`
  44, `multret_consumer` 2. Deviations from the plan, each moved to the
  phase that now owns it:
  - **§6.1's stub-per-site test** is an op inventory instead (every op
    native lowering can exit at, `bodyExitShape != .never`, is an
    `isExitSiteOp`); the per-site stub check lands with Phase 2's exit
    tails, which are what emit one stub per site.
  - **§6.3's liveness extension** and native-ledger committed rows move
    to Phase 2: native refuses committed traces in Phase 1, so neither has
    a consumer yet.
  - **Chains, links and bursts.** Committed traces are excluded from
    `driveChain`'s sibling walk, every link arm and the provenance drain,
    and `runLinkedBurst` ends at a committed (or precise) inner root's
    anchor (it once ran one on tier-1a and replayed a committed exit's
    iteration; the hashgate `--flag` run found it). Phase 4 brings them
    back as P-entry linking.
  - **`strFailure`** stays precise-only; the raise outcome is Phase 2.
- [x] **Phase 2 — native generic restore (switch off).** Commit 928eb4d
  (and b00379a, the board's `--flag`). As built: a committed trace
  compiles natively. Every committed exit with `work > 0` gets a stub
  (`emitAbiRestore`, `exit_instr`, the doc 56 adapter check) that jumps
  to one per-page tail; the tail stamps `completed` from `rbx`, reason
  `.committed`, its `.committed` ledger row (`LedgerKind.committed = 14`)
  and `final_trace_id` in asm, then enters the per-VM restore trampoline
  (`McodeArena.ensureRestoreTrampoline`: saves `rbp`, `r8`–`r15` and
  `xmm2`–`xmm15` into an `ExitRegs` frame and calls
  `nativegen_restore.restoreExit`, then leaves through `shared_exit`).
  `restoreExit` applies the exit's sunk stores (array, hash or upvalue
  cell, grid) and then the record's rows from registers, spills, slab
  payloads, a constant pool or a slab copy, all resolved at compile time
  into the `ExitRestoreDesc` the `CompiledTrace` owns, and counts firings
  per exit (`fired`). `work == 0` exits stay entry replay through
  `deopt_exit`. The allocator extends liveness to every committed exit's
  record and store operands (§6.3). `--jit-stats` prints
  `committed native: pages= restores= desc bytes=`. A committed page arms
  its doc 56 adapters (`.exit_side`, a P-entry arm) and `arm` refuses
  every anchor-entry kind into or out of it (§6.13; tests pin both).
  Adapters skip a carried home the exit's snapshot overrides, so both
  restore paths write the same state at P. Parity: `interp_committed_test`
  runs float, bool and int registers, constant and copy rows, a pending
  hash, array, upvalue and grid store and a 20-local spill program on
  the ten-leg matrix; on the native leg each must restore generically
  and through an adapter on the committed page. Two pre-existing bugs
  fixed on the way: `forEachStoreRead` did not name a `gstore`'s row and
  column, so an adapter read a placeholder spill for them; and
  `opMayExitInBody` over-approximated (`guard_fits` on f64, bool and i64
  lanes and `guard_true`/`guard_false` on proven kinds emit no exit).
  The inventory is now exact (`layout.fitsGuardExits`, `.truth_true`,
  `.truth_false`), lowering asserts every exit it emits is in it, and a
  committed page asserts one stub per restore entry (the stub-per-site
  test). Gates: `just test`; `just hashgate` and
  `just hashgate --flag=--jit-committed-exits` 210/210 on Release and
  Debug. Switch off, the board against a HEAD shadow: code size
  identical on all 70 rows, geomean −0.004% instructions; euler14-bit
  +0.34% and nsieve-bit-fp −0.46% are LLVM codegen in the inlined
  `finishLoopLane` (callgrind: ~20 instructions per call spread over
  `ExecResult` copies and region-op inlines, no new logic on the path).
  Switch on (recorded, not gated, §8): geomean +32.3% instructions, and
  it is linking, not restore. On nsieve, link arms fall 13 → 0, the
  linked loop-done and bridge fusions (~4,100 each) go, and native
  execution falls from 47% to 23% of the run. On resident_alternate,
  adapter bursts out of the committed page are not silent-promoted, so
  `replayLedger` walks rise 13 → 479,846. Hence D6. Deviations, each
  moved to the phase that now owns it:
  - **Raise outcome.** A failing helper on a committed exit resumes at
    the helper's own bytecode and tier-0 re-executes it and raises
    there, which is the same observable outcome; the dedicated `raise`
    outcome (and `strFailure`) moves to Phase 8 with the coherent one.
  - **`loop_done_linked`'s rewritten flush and `replayLedger`'s committed
    rows** move to Phase 4. A committed page emits no linked loop-done
    branch (`linked_loop_done_ok = false`), and its committed row is
    always the only row of its ledger (asserted by the dispatcher), so
    neither has a consumer yet.
  - **§6.11's comparison table** is the ten-leg output matrix, as doc
    56's own parity matrix is; every restored value is printed.
- [x] **Check before Phase 3 — region receipts of committed exits.** The
  receipt does not need the exit's work. Region work counts outer
  traversals, and an entry-replay exit at the same point also reports
  zero (tier-0 re-runs the partial iteration), so a committed exit with
  `completed = 0` and `work > 0` is the same barren intra-region
  transition its entry-replay twin is: consumed and counted toward
  `barren_run` in a qualified activation, unconsumed in an unqualified
  one. The exit's work reaches only the legacy thrash machine, where
  §6.7 makes a partial iteration productive (it clears where the twin
  strikes). The gate test "doc 89 §6.7: a committed exit's receipt reads
  like its entry-replay twin…" (`trace_gate_test.zig`) pins all four
  cases side by side. A committed page cannot be a region member yet
  (the provenance drain declines committed endpoints); Phase 4 revisits
  this when it can.
- [x] **Phase 3 — in-place carried updates (switch off).** Commits
  974e650 (and 384cdf8, the board's `in_place`/`kept_by` columns;
  84af855 made the adapter allocation-failure test independent of heap
  layout, which the allocator's new scratch buffer had shifted). As
  built, in `nativegen_alloc.analyzeInner`'s home coalescing (win 2):
  - **Condition (1)** blocks an update only if an entry-replay exit
    (`opMayExitInBody && !committedExit`) is at or after it, or a
    committed exit at or after it restores the slot from its home.
    `carriedHomeRow` is §6.4 steps 2–3 as one predicate: a slot whose
    record names it by its own entry load, or does not name it and is
    live at the resume pc, is restored from the home; one dead there on
    a maskable proto is not written. The allocator gate, the native
    restore builder and committed-page adapters all call it, and the
    restore builder fails closed (asserting in Safe builds) if it would
    ever read a home an update already overwrote.
  - **Carried-home targeting** (§6.5, `homeTarget`): any producer that
    materializes a result (`isTransient`, not a konst, not a body
    callout) is computed into the home when nothing reads the old value
    at it, since the home is then as free as any register the scan hands
    out. When the old value is an operand, only win 1's alias shapes
    qualify: `a` (with `b` possibly the same ref), or a commutative op's
    `b`, no `aux` read, a register home unless the op is one the
    lowering updates in place (and not `imul` into a spilled home); a
    float op must be two-address. A ref that updates two slots (a
    generic `for`'s control slot and its visible copy) goes into the
    first claimant's home and the other copies it. The first cut let
    both claim it and left one home unwritten; two program tests caught
    it, and a lowering test now pins the shape.
  - **Census.** `SlotInfo.in_place` records the outcome or the first
    condition that kept a carried slot out (exit conditions first, so
    `op`/`operand` count only producer-blocked slots); `--jit-stats`
    prints `in-place ordinary:`/`in-place committed:` with the reasons,
    and the board sums them.

  Tests: `interp_committed_test` (a while loop and a `for` loop update
  every carried slot in place across the bottom loop test with the
  switch on and none with it off; a slot whose new value precedes an
  exit that still needs the old one stays in its home; a slot dead at
  the exit updates in place), and `nativegen_lowering_test` (`-y` into
  `home(x)` with the old `x` dead, `x + x`, and a producer feeding two
  slots), each run against the oracle. Gates: `just test`; `just
  hashgate` and `just hashgate --flag=--jit-committed-exits` 210/210 on
  Release and Debug. Switch off, the board against Phase 2: code size
  identical on all 70 rows and instructions identical (geomean +0.001%
  over the 68 rows without the noisy `proc_*` pair). No carried slot of
  an entry-replay trace goes in place: its bottom loop test is a replay
  exit. Switch on (recorded, not gated, D6), against Phase 2 switch on:
  geomean −1.29% instructions over 68 rows; pi_leibniz −25.8%,
  field_hash −9.0%, loop_ring −7.4%, grid_matmul −4.9%, grid_matmul_f64
  −5.0%, partialsums −4.1% (code −10.5%, 30 fewer `rsp` operands),
  scimark-lu −3.8%, loop_ring_16 −3.9%, scimark-sor −3.1%, sieve_int
  −2.5%; no row above +0.3%. Census, switch on: 242 of 456 carried
  slots update in place (exit_pressure 67/67, 134 fewer `rsp` operands).
  Of the rest, 205 are kept by entry-replay exits, which are traces that
  do not commit yet (Phases 5–11 widen eligibility); `op` 3, `home_read`
  2, `kind` 2 and `peeled` 2 account for the remainder. Targeting beyond
  win 2's old op set added little on its own (−0.02% over step A's
  board) but is the general rule: every producer `op` blocked before
  (74, 65 of them exit_pressure's `% M`) now goes in. Deviation, moved
  to Phase 4:
  - **Adapters on a committed page read the boundary record**
    (`exitSnapIdx` by ord), while the restore reads the exit's own
    record. An in-place update can leave an adapter's home row stale; the
    adapter then fails closed (`.not_held`, through `valueRow`'s
    `live_until = store_ref - 1`) and the exit restores generically.
    Phase 4's P-entry linking moves committed adapters to the exit's own
    record.
- [x] **Phase 4a — LuaJIT's merged snapshots (§6.6, D7).** Found while
  diagnosing nsieve's switch-on cost: the append trace of its init loop
  fails `guard_append` at its first iteration on every later call
  (fill-then-reuse, doc 47), and as a committed exit at `pc 5` with
  `true` loaded it resumed mid-iteration in tier-0 every time (3.84 M
  restores at `nsieve 9`) instead of handing off to the in-bounds sibling,
  which never ran. LuaJIT never resumes such a guard there: it takes a
  new snapshot only after an effect, at a comparison and at `FORL`, so a
  guard before the iteration's first effect exits to the loop snapshot.
  As built: finalize's `trace_exit_attach.mergeEntryExits` gives every
  exit of a committed trace before the iteration's first snapshot point
  `snap = 0` (an entry-state exit, `work = 0`, the anchor-coherent
  replay path). A point is an effect (`resumeClass` `.flush_store` or
  `.effect`, sunk stores by their ordinal), an exit with a `post` record
  (a condition test's retarget, a `for` loop exit), or (mahina's
  addition) a carried slot's producer, so a merged exit never keeps an
  update out of its home (§6.5). The ordinal records stay for doc 56's
  adapters. `--jit-stats`' committed line gains `entry-merged=`. Tests:
  `trace_exit_attach_test` (the effect point, a `post` point, an
  effect-free body, a producer point) and `interp_committed_test`
  (fill-then-reuse: the append guard is merged on every leg). Gates:
  `just test`; both hashgates 210/210 on Release and Debug. Board,
  switch on, against Phase 3 switch on: geomean −1.37% instructions over
  70 rows; nsieve −67.8%. repack +19.9% (225 M → 270 M; switch off is
  290 M): its fresh-table guards are anchor-coherent again and take the
  entry-replay routes switch off takes (6 traces, as off's 7, against
  Phase 3's 3), where Phase 3 had resumed them mid-iteration. Code grows
  on rows with merged exits (grid_matmul 15.8 → 21.3 KB, off 49.8 KB):
  a merged exit carries the ordinary stub (bridge candidate, silent
  site), which serves the anchor-entry arms Phase 4b lets it take.
- [x] **Phase 4b-1 — arms into committed traces (§6.13).** Commits
  32fb15f, f307e57 and the Phase 4b-1 commit. Every arm whose child is
  committed is legal: a committed child's entry is an ordinary
  anchor entry, and whatever it exits through is its own contract.
  `arm` refuses only precise children (and anchor-entry arms out of a
  committed parent, as before), `exitSideTarget` accepts a committed
  loop root, and a committed page may take the linked loop-done branch
  when every loop-done guard restores its own record
  (`linked_loop_done_ok`; a merged loop-done guard still clears it).
  `replayLedger` accepts a committed row as a span's last row: it
  checks the row's static contract (owner committed, own record,
  `work > 0`), resumes at the record's pc and charges it as
  `consumeCommittedExit` does (`accountCommittedLedgerRow`, shared with
  the direct consumer), hotness (`noteTakenExit`) included. The charge
  sits in the walk, not in a driver, because the row is always last and
  always returns: the first cut charged it in `driveDispatcherLedger`
  only, and exits reached through `driveChain`'s seed spans never got
  hot. `driveChain`'s hop-0 sends a 2-row `.link` span ending in a
  committed root to `driveSeedLedger`; the dispatcher's direct committed
  arm takes only one-row results, and a fused committed result skips
  the anchor-keyed side/cont/glue arming. The provenance drain deletes
  an edge only for an entry-replay parent with a non-precise child.
  `--jit-stats` prints `exits=N (fused F)`. Two pre-existing defects
  surfaced on exit_pressure and were fixed on the way:
  - **Rule 8's flat 128-bytecode scan** (f307e57). A resume pc more
    than 128 bytecodes before its loop's back-edge was refused
    `no_back_edge`, so 50 of exit_pressure's 64 branch exits could never
    grow a child at P; with entry replay their prime-side siblings had
    hidden it. A start inside the anchor's loop now scans to that loop's
    closer.
  - **Region-topology liveness** (32fb15f) asked the parent trace per
    live slot per edge per round; with 67 traces it took 76% of
    exit_pressure. It now runs on per-edge emission bitsets.

  Tests: `interp_committed_test` (a continuation links into a committed
  root, and the fused committed exit is taken natively; a committed
  parent still takes no anchor-entry arm) and `trace_exit_attach_test`
  (rule 8 at a 300-bytecode body). Gates: `just test`; both hashgates
  210/210 on Release and Debug. Board, switch on, against Phase 4a
  switch on: geomean −15.0% instructions; resident_many −86.7%,
  resident_phase −87.4%, resident_alternate −89.4%, nsieve-bit-fp
  −67.7%, scimark-fft −62.1%, records −41.5%, globals −39.4%,
  nsieve-bit −38.1%, nsieve −34.1%, sieve_int −33.0%,
  while_shortcircuit_probe −29.9%. exit_pressure is −19.4% against the
  arms alone, which first cost it +16.9% (its 21 children linked back
  into the committed root, but its 43 other hot exits could not attach
  until rule 8's scan was fixed). Switch on against switch off: +9.46% geomean (Phase 4a:
  +28.8%). Rows still above off: scimark-sparse +348.5%, loop_ring_16
  +210.2%, scimark-fft +169.1%, nsieve +146.1%, sieve_int +125.9%,
  nsieve-bit +93.4%, loop_ring +81.4%, nsieve-bit-fp +71.5%,
  scimark-lu +48.7%, globals +17.7%, resident_alternate +15.8%,
  scimark-sor +13.7%. resident_alternate's remainder, and nsieve's
  `t2 ei19`, is the committed loop-done exit with no link (switch off
  links it `loop_done_linked` into glue). Switch off, the scan fix
  moves exit_pressure +4.8% instructions (3 → 67 traces, code
  335 → 3,659 KB, snapshots 31 → 1,014 KB, compile 5.2 → 59 M cycles)
  and leaves every other row within ±0.8% (geomean −0.04%): its 64
  hot exits now each get a side trace, as LuaJIT's would, and code per
  trace halves (112 → 55 KB).
- [x] **Phase 4b-2 — committed loop-done linking (§6.13).** A committed
  loop-done guard that restores its own post-loop record
  (`TraceCode.committedLoopDoneLinked`: `snap != 0`, `work > 0`) gets
  the linked branch. In link mode it runs the record's compiled restore
  (`nativegen_restore.emitCompiledRestore`: the applied sunk stores
  through the body's leaf emitters, then the descriptor entry's rows as
  inline moves, in `restoreExit`'s order) and leaves through the guard's
  slot with a `.loop_done_linked` row, exactly the legacy flush's tail;
  outside link mode it keeps the trampoline restore and its `.committed`
  row. `nativeLinkedLoopDone` is the one predicate the readers ask
  (dispatcher, `tryRunGlueNative`, `driveChain`, the burst, the fact
  builder). `arm` admits `.loop_done_linked` out of a committed parent
  at such a guard. `consumeCommittedExit` arms the continuation (or
  glue) at the post-loop pc for a loop-done exit and the caller resumes
  there in `.full`, so the first committed loop-done grows the trace the
  next ones link to. The fact tables list the exit with its row writes
  (`transferRows`: a tag per row, an exact value per scalar constant, a
  copy row only kills), so proven-entry elision stays sound. A link
  through `link_terminal` enters the committed root in link mode, so a
  fused span now ends in the root's `.loop_done_linked` row instead of
  its `.committed` row; Phase 4b-1's end-to-end test of the fused
  committed row asserts the loop-done link instead, and no test program
  ends a span in a committed row any more (TODO.md). Tests:
  `interp_committed_test` (a committed inner loop links to its
  continuation, with an int and an XMM-carried float record),
  `nativegen_factbuild_test` (the row transfer). Gates: `just test`;
  both hashgates 210/210 on Release and Debug. Board, switch on, against
  4b-1 switch on: geomean −8.0% instructions; scimark-sparse −78.2%,
  sieve_int −57.9%, nsieve −61.6%, scimark-fft −55.5%, nsieve-bit
  −50.7%, nsieve-bit-fp −43.3%, scimark-lu −35.8%, scimark-sor −14.6%,
  grid_matmul −12.2%; records_script +7.3%, loop_ring_16 +6.6%,
  loop_ring +3.9%, resident_many/phase +3.1%. Switch on against switch
  off: +0.69% geomean (4b-1: +9.46%). Rows still above off: loop_ring_16
  +230.7%, loop_ring +88.5%, scimark-fft +19.8%, globals +17.7%,
  resident_alternate +9.1%, pcall_faults +2.6%; below: while_shortcircuit
  −32.4%, euler14-bit −30.9%, pi_leibniz −25.8%, field_hash −9.0%,
  grid_matmul −7.6%, nsieve −5.5%. Switch off unchanged (geomean
  +0.07%, process rows only).
- [x] **Phase 4c — glue links into committed roots (§6.13).**
  `armGlueTerminalLink` refused every target that was not entry replay,
  so the glue returning from one helper never linked into the next
  helper's committed loop root and every round ran a tier-0 lap per
  helper (loop_ring_16: 0 link arms and 0 fused loop-dones with the
  switch on against 2 and 159,907 off). It now refuses only precise
  roots; `arm` already admitted a committed `.link_terminal` child, and
  `linked_loop_done_ok` still demands every loop-done guard restore its
  own record. Turning it on exposed a bug in the glue burst's own ledger
  walk (`Vm.consumeGlueBurst`): it had no `.committed` arm, so a burst
  that ran into a committed root's guard resumed at the root's anchor
  over the already-restored record and re-ran the iteration
  (globals_script indexed `t[#t + 1]`). The row's validation and
  accounting moved out of `replayLedger` into
  `TraceState.consumeCommittedRow`, which both walks call; the glue walk
  resumes at the record's resume pc and arms glue after a committed
  numeric-`for` loop-done as after a `.deopt` one
  (`Vm.armGlueAfterLoopDone`, now shared by the three arms that did
  this inline). Tests: `interp_committed_test` (the loop ring links glue
  into committed roots; a glue burst ending in a committed while-loop
  exit resumes at its record — fails without the arm). Gates: `just
  test`; both hashgates 210/210 on Release and Debug. Board, switch on,
  against 4b-2 switch on: geomean −3.17% instructions; loop_ring_16
  −71.9%, loop_ring −53.5%, resident_alternate −9.5%, globals −3.9%;
  records_script +4.2% (back to switch off: the glue link itself costs
  that row 4.9% with the switch off too, TODO.md). Switch on against
  switch off: −2.50% geomean (4b-2: +0.69%). Rows still above off:
  scimark-fft +20.0%, globals +13.1%, pcall_faults +2.6%, proc_pipe
  +2.7% (process row); loop_ring −12.3% and loop_ring_16 −7.2% are now
  below off. Switch off unchanged (−0.03%).
- [x] **Phase 4c follow-up — a revived exit re-heats (doc 64 2d).**
  scimark-fft's hot committed exit (t2 e75 → the `while` marker at pc 30,
  61k firings, every one ending a span in a `.committed` row) never
  reached the loop root behind its marker. With the switch on the root
  at the header was first recorded peeled (`k` still an int on the
  while's first trip), which `exitSideTarget` refuses, so the exit
  recorded at `P`, got a loop at the marker instead of a `.link`
  continuation and gave up at commit, which DONE-latches its counter. The
  real root's commit then revived it, but the revival kept the DONE latch,
  so the exit never counted again. A switch-off bug the switch-off run
  dodged only by recording the root first; fixed in doc 64's revival
  (`reviveExitSide` restarts the counter). Test: `interp_nest_test` (a
  revived exit re-heats even when its give-up DONE-latched the counter;
  fails with the old reset). Board, switch on against 4c on: −0.17%
  geomean; scimark-fft −17.7%, repack −5.4%. Switch on against switch
  off: −2.72% geomean; scimark-fft −1.2% (was +20.0%). Rows still above
  off: globals +13.0%, pcall_faults +2.6%. Switch off unchanged
  (+0.02%, process rows only).
- [x] **Phase 4c follow-up — committed exits arm at their record's pc.**
  globals_script's `reap` while exit (t1 e23 → pc 27) never armed its
  glue with the switch on: entry replay arms it in `consumeEntryResult`'s
  productive arm, but the committed arms armed only a numeric `for`'s
  loop-done. `armAtCommittedResume` now arms at every committed exit what
  tier 0 arms on reaching the record's pc: a numeric `for`'s post-loop
  continuation, else a glue recording at a glue seed (a `while`/`repeat`
  test whose continuation returns included) whose seed pc is the
  record's pc. It runs on the direct committed arm, at both dispatcher
  span ends (`resumeAfterCommittedSpan`) and at a glue burst's committed
  end. An inline filter on the two memoised fact bits keeps the
  per-exit cost off exits that seed nothing (euler14-bit's hot `break`
  exit fires 300k times; an out-of-line call cost it +2.4%, the filter
  +0.18%). Test: `interp_committed_test` (a committed while loop's exit
  arms glue at its record's pc; fails with the non-numeric arm
  disabled). Board, switch on against the 4c follow-up on: −0.54%
  geomean; globals −11.9%, pcall_faults +0.9% (codegen placement: the
  exit's executed arming path is the old one's, and moving dead code
  moves the row by as much). Switch on against switch off: −3.2%
  geomean; the only row above off is pcall_faults (+3.5%).
- [x] **Phase 4 — the loop lane's lean committed arm.** A committed exit
  of a loop visit entered through the loop lane (doc 87 §5.6) always fell
  to `finishLoopLane`'s full decode, consumers and walk tail, while entry
  replay's loop-done exit took the lane's lean arm. `loopLaneLeanCommitted`
  asks the raw result whether the long form would take only
  `consumeEntryResult`'s committed arm (one `.committed` row of the entered
  trace, no descent, no silence, nothing to settle), and
  `loopLaneCommittedExit` takes exactly those steps. `consumeCommittedExit`
  takes the exit's scalars instead of a decoded result. Safe builds check
  the test against the decoded result and count the arm
  (`loop_lane_lean_committed`). Tests: `interp_trace_test` (committed
  exits leave a visit through the lean committed arm; the lane/long-form
  differential over every loop-lane program with the switch on). Board,
  switch on against the previous on: euler14-bit −8.8%, pcall_faults
  −1.7%, every other row flat (process rows aside). Switch on against
  switch off: −3.08% geomean; pcall_faults +1.7% is the only row above
  off, about 135 instructions per exit of restore, receipt and arming
  against a three-trip loop whose replayed final trip is cheaper.
- [x] **Phase 4 — merged exits keep off the anchor-entry arms (measured,
  plan reversed).** The plan gave a committed parent's merged exits
  (`TraceCode.exitReplaysEntry`: no work past the iteration start) the
  anchor-entry arms an entry-replay trace's exits take. Built and
  measured, it restored the off mode's arm set exactly (only sibling
  handoffs moved: grid_matmul and grid_matmul_f64 3, nsieve and
  nsieve-bit-fp 1, repack 3), and every row it changed got worse against
  the previous switch-on board: grid_matmul(_f64) +2.7% instructions and
  +50% code, repack +10.7%; nsieve's arm never fires, since the entry
  patch takes its entries. The handoffs (on repack, a same-anchor chain
  t0 → t2 → t4 on one `guard_append` exit) displace the exit-side
  adapters, the P-entry side traces this design converges on, and
  Phase 8 deletes sibling handoff anyway. So `arm` keeps refusing every
  anchor-entry kind out of a committed parent (§6.13; the refusal test
  stands), and only the predicate landed.
- [x] **Phase 4 — tier-1a chains committed traces (extended beyond the
  plan).** Bart, 2026-12-10: build it before the switch-on. Tier-1a
  linking runs through `driveChain`, the burst (`driveBurstCore`) and
  glue (`execGlueFlushed`), and all three skipped committed traces, so
  with the switch on every tier-1a loop nest went back through tier 0
  at each committed exit (26 test failures on the first switch-on run,
  every tier-1a nested-loop and glue test among them). As built:
  `driveChain` admits a committed sibling on the IR tier (native still
  skips it, below) and consumes its `.committed` exit through
  `TraceState.consumeCommittedExit`, resuming at the record's pc; a
  link-closing numeric-`for` loop-done whose record resumes past the
  loop (`committedRecordResumesPast`) seeds glue there, as the legacy
  flush did. The burst admits a committed inner root on the IR tier,
  and both of its calls consume a committed exit the same way. The
  dispatcher's committed arm, on tier-1a, chains at a committed
  loop-done (`Vm.chainAtCommittedLoopDone`: `driveChain` into the
  continuation, else the runnable glue at the record's pc).
  `ExitMaterialization.exit_side` is now `.at_resume_pc`, which covers
  both doc 56's exit-side exits and committed exits. Some loop-done
  records do not resume at the post-loop pc (a numeric `for` over mixed
  index/limit/step types); the predicate sends those through the
  ordinary committed path, which the type-mix test caught. Tests:
  `interp_gc_test` and `interp_semantics_test` (a committed loop-done
  over a non-maskable proto links on every tier, and its record keeps
  `R[a+3]`), and the existing tier-1a nest and glue suites, now on
  committed traces.
- [x] **Phase 4 — switch on (D6).** Bart, 2026-12-10 ("Flip now").
  `Config.committed_exits` defaults to true; `--jit-no-committed-exits`
  (CLI, `hashgate --flag`, `jit_board --flag`) turns it off. A committed
  loop-done arms its continuation or glue only on a productive exit
  (`completed > 0`), the contract `maybeArmContinuation` states for
  entry replay. The first switch-on armed at the trace's first run,
  while doc 47's calibration row was still growing `vy` from empty, so
  the recording aborted on the intended near-grow abort and the anchor
  was struck for the rest of the run. Tests that pin an entry-replay
  mechanism run with the switch off and say why, mostly §6.13's
  anchor-entry arms: doc 56 R1 and Phase 6 (d), A-viii's live
  ordinary/sibling edge, nsieve's prime chain, the loop-lane lean-arm
  tests, the loop-done flush declines. Doc 56 Phase 1 and Phase 6 and
  doc 58 §4.5 run both models: a committed trace's in-place update ends
  its carried home's life at the update, and a slab coherent at P is
  checked on the slots live there (`R[a+3]` is dead before `for_loop`).
  Gates: `just test`; `just hashgate` and
  `just hashgate --flag=--jit-no-committed-exits` 210/210 on Release
  and Debug. Board, on against off: geomean −3.05% instructions over
  70 rows; while_shortcircuit_probe −32.7%, euler14-bit −35.8%,
  pi_leibniz −25.8%, loop_ring −12.3%, repack −10.8%, field_hash −9.0%,
  grid_matmul(_f64) −7.7%/−7.8%, loop_ring_16 −7.2%, nsieve −5.5%.
  Rows above off: pcall_faults +2.06% (about 135 instructions per exit
  of restore, receipt and arming against a three-trip loop whose
  replayed final trip is cheaper; the explained row the §8 budget
  allows), nbody +0.18%, every other row within +0.2%. Code per trace
  stays within 10% (euler14-bit's +83.7% is 2 traces against 1, −8%
  per trace); compile time and snapshot bytes on ray (+4.4%, +7.9%)
  and globals_script (−0.7%, +6.9%) stay within 10%.
- [x] **Phase 5 — same-bytecode effects: the inventory (§6.8).** Every
  site where an exit could follow an effect of its own bytecode, by
  recorder path:
  - **Guards first already:** the append (`arraySetShape` emits
    `guard_append` and `guard_fits` before `astore_append`).
  - **Sunk below every guard:** the flush stores (`astore`, `hstore`,
    `gstore`, `ustore`) and `sgm_setpos`, through `pending_stores`.
  - **Precise only** (an ordinary recording aborts `needs_precise` or
    `host_barrier`): `tnew`, `tset`, `tclone`, `tfreeze`, `tsetmt`,
    `tinsert`, `tremove`, `tmove`, `tsort`, `sencode`, `call_host`.
    Precise traces do not commit until Phase 8, which owns them.
  - **Structural:** a peeled trace's slot φ (Phase 6).

  So no ordinary recording of a shape that can commit has an own-effect
  exit, and none keeps replay for one. Safe builds now assert it at every
  finalize (`assertGuardsFirst`: `commitShapeOk` traces only), and the
  whole suite plus both hashgates' Debug runs hold it. A `--jit-debug`
  probe at finalize prints every own-effect site of every ordinary trace
  (`own-effect: … bc=… shape_ok=…`). Across the 70 board programs it
  found 3, all one peeled trace's φ (scimark-fft, `shape_ok=false`).
  `ownEffectOf` names the effect (`trace_exit_attach_test`). Deviation:
  `CommitRefusal.own_effect` stays, as the fail-closed check for the
  shapes Phases 6 and 8 convert. The post-effect records it gives way to
  belong to Phase 8's precise ops, and the φ to Phase 6 (both moved
  there). No release code changed (the check is Safe-only, the probe
  comptime-off), so the board is unchanged.
- [x] **Phase 6 — peeled traces (§6.14).** Pre-roll and body records
  commit. As built: the own-effect scan counts only guest effects
  (`isGuestEffect`), so the lazy φ no longer refuses; `commitShapeOk`
  accepts peeled traces; `TraceCode.peel_marker` (set at finalize) gives
  O(1) `isPeelBodyExit`/`peelOrd`, which also replaced the linear
  `isSteadyRegionExit`; body exits count work from the steady
  iteration's first ordinal and always restore their record
  (`exitRestoresRecord`); pre-roll exits merge as before. A body record
  names the slot's internal φ, creating it ahead of the exit as a read
  would (`peelRecordRef`/`peelPhi`); post records and slots written
  before capture keep the iteration-1 binding under `finishPeel`'s
  fail-closed check (`PeelState.records_ok`). Natively: pre-roll exits
  write no carried home, internal φs get exit places (`valueRow`), and a
  committed peeled page drops the runtime `rbx == entry_rbx` compare (it
  stays for entry-replay peeled pages until Phase 11). Two bugs found on
  the way, both fixed and pinned: the native committed consumers passed
  the raw `result.completed` (a peeled page's run-once iteration exists
  only in `localCompleted`), now the local count; and the receipt's
  `work > 0`, which ReleaseFast had folded to a constant through the
  `exitWork > 0` assert, became a real `exitWork` per committed exit once
  that invariant widened. It is now a bool (`committedExitWorked`: O(1)
  on unpeeled traces) and the per-exit asserts are Safe-only. Tests:
  `trace_exit_attach_test` (peeled classification, merge, the
  zero-work body exit), `interp_native_test` (doc 39/40 programs commit
  their peeled traces; the doc 40 phase 0 program in both modes, whose
  witness `peeled_first_steady_exits` now requires the exact
  first-trip completion count on every executing leg). Gates: `just
  test`; both hashgates 210/210 Release + Debug. Board against HEAD
  (16a543b): instruction geomean +0.04%; scimark-fft −0.002%
  (1017.27M → 1017.25M, checksum unchanged, its peeled trace commits);
  euler14-bit +0.79% (457.96M → 461.56M, 300k committed exits, about 12
  instructions each for the progress bit's `peeled` test and its
  register shuffle); pcall_faults +0.12%.
- [x] **Phase 7 — `guard_gc` placement (D8).** Planned as "`guard_gc`
  at iteration top for every trace"; settled instead as: the guard stays
  where the recorder places it, before the first allocation, because
  committed exits make that placement sound (D8 has the argument and the
  second opinions). What Phase 7 built is the two policy holes the
  reviewers found in the lazy placement, both with the same cause: a
  budget exit is tier-0's to serve, not a path the trace missed.
  `TraceCode.isBudgetExit` names it. (1) Progress: a lazy guard after the
  iteration's first snapshot point keeps its own record, so its exit had
  `work > 0`. Under `gc_stress` every entry ended there, and each firing
  cleared the anchor's penalty: 3992 of 4000 iterations entered the
  trace. `committedExitWorked` now says a budget exit is never progress
  (screened by `alloc_bound`, so a non-allocating trace loads no
  instruction), and the consumers ask for the bit only on a lap-less
  receipt, the one it decides; the anchor now gates after 13 entries.
  (2) Evidence: a loop trace's budget exit with no completed lap reached
  `noteTakenExit`'s same-anchor side want, unpatching the entry and
  recording a sibling of the same loop. Its counter is now latched
  `EXIT_COUNT_DONE` at commit (LuaJIT's `SNAPCOUNT_DONE`, as it never
  patches its GC exit), so the existing first test drops it at no cost;
  this subsumes the precise-head-only check. Witness:
  `committed_budget_exits` (Safe builds). Tests (`interp_trace_test`):
  a loop whose store and carried update precede the allocation keeps the
  tier-0 collection count, `object_count`, `next_gc` and `next_obj_id` on
  tier-1a and native, with budget exits restoring their record; under
  `gc_stress` on both tiers it matches tier-0's output, gates within 100
  entries and leaves the guard's counter latched. Each assert fails with
  its fix removed. Gates: `just test`; both hashgates 210/210 Release +
  Debug. Board against HEAD (d3abf3d): instruction geomean −0.055%;
  str_gmatch −0.83% (4 traces → 1: the side traces recorded at its budget
  exits are gone, code −75%); euler14-bit +0.13% (461.56M → 462.16M, 300k
  committed exits, about 2 instructions each for the receipt's runtime
  `completed > 0` test, which the old constant-true bit had folded away).
- [x] **Phase 8 groundwork — committed exits on chains, bursts and
  exit-side routes (extended beyond the plan).** Built while converting
  `.link` continuations (first slice of Phase 8). That conversion is held
  back (§6.15); what is live without it:
  - a chain or burst run's committed exit charges the `.legacy` route
    (`consumeCommittedExit` takes the `ExitRoute`; only the dispatcher's
    direct entry takes adapters, so those firings must not push a wanted
    exit toward giving up);
  - a committed chain candidate that made progress (laps or `work`)
    serves the exit like a run to `.link` (`ChainResult.committed_progress`,
    `exitSideChainOutcome` `.served`, the router binds it);
  - a committed loop-done links its slot to the `.link` continuation
    already at its post pc (`armAtCommittedResumeSlow` →
    `armLoopDoneLink`). `maybeArmContinuation` records only where no
    trace is, so without it the post-loop body stayed tier 0;
  - `exitSideTarget` serves a loop root anchored AT `P` (a numeric `for`'s
    back-edge pc), `noteExitSideCommit` binds whatever `exitSideTarget`
    accepts, and `armExitSide` compiles every child (`stubEnterable`
    never compiles).
  Dormant until §6.15 admits `.link` continuations: the native chain
  consumes a committed `.link` candidate's exit at its record's pc, and
  `arm` takes a committed `.link` terminal as a P-entry `link_terminal`.
  Gates: `just test`; hashgate 210/210 Release + Debug. Instruction
  counts match HEAD (feca91f): nsieve-bit-fp 1111M, scimark-fft 1017M.
- [x] **Phase 8 — §6.15 items 1–7 (increment 1's behaviour; `.link`
  admission held).** Committed own-record exits ride doc 56's exit side:
  the own record is the exit-side snapshot and decides attachability;
  wanted/attached/gave-up lifecycle with raw-header root entry; hotness
  from every route; the resume action (`Vm.routeExitSide`, up to
  `committed_route_hops` = 8 chained committed exits) serves a
  materializing exit at `P` on every consumer (direct, chain, burst,
  ledger, loop lane) before it records; the charge is keyed on the exit
  (item 5's correction, round 10). `ChainResult.end_exit` is one union
  (`none`/`committed`/`exit_side`). Give-up counts attempts, a firing the
  exit side was offered (item 4's correction, round 11): with the
  exit's adapter published, firings that could take it; with none, each
  run of the resume action (`chargeResumeAttempt`). The firing that gives
  up resumes at `P` unserved on every route (`Vm.routeExitSide` asserts
  every served exit materializes), which also fixed doc 56's
  `hotexit + tryside` firing. Admission stays off
  (`commitShapeRefusal` keeps `.not_loop_closed`): admitted, a committed
  continuation's loop-done cannot take its armed `loop_done_linked` slot,
  because the exit-side arm enters the child at its ordinary entry
  (nsieve-bit-fp +17.5% instructions), so admission moves to increment 2
  with item 8. Hot-path codegen kept at HEAD by an inline
  `consumeEntryResult`, a register-returned `CommittedResume`
  (`packed struct(u64)`) and an out-of-line `resumeCommittedRouted`.
  Tests: the two round-11 tests (`interp_committed_test`: an exit whose
  continuation never binds gives up within `tryside` resume-action runs,
  with and without adapters; both fail with the fix removed), and the
  existing doc 56 tests updated to the committed route. Gates: `just
  test`, jit-debug suite, hashgate 210/210 Release + Debug. Board against
  HEAD (8d1aeea), 70 rows: instruction geomean +0.050%; largest
  nsieve-bit-fp +0.77%, euler14-bit +0.59%, while_shortcircuit_probe
  +1.59% (1.18M instructions: per-trace setup), records_script −1.30%.
  euler14-bit under `--jit-no-exit-side-native` +0.60% (+62.9% before
  round 11's correction).
- [x] **Phase 8 — §6.15 increment 1's test list.** The behaviour landed
  (Done) with only the round-11 tests new. Written since, per "Tests,
  increment 1": the `trace_exit_attach_test` facts, adapter-vs-restore
  state equivalence, the route tests in `interp_committed_test`, the
  accounting tests (round 10's list), the failure paths and the parity
  legs, each as far as it goes without admission. Tests that need `.link` admission or item 8 land with increment
  2 (its bullet carries them): a continuation's "loop again" exit, the native chain consumer, and
  state equivalence for numeric `for` exits (both polarities, `R[a]` and
  `R[a+3]`, ascending, descending and float step). Today no `for` exit
  has an own-record adapter: the loop-done polarity stays on
  `loop_done_linked`, the continuing one lives in continuations, and an
  outer peeled trace's adapted exits are merged. The raw-header root
  entry has the same dependency: no board program reaches
  `exit_side_root_entries` with admission off. Done so far: the attach
  facts (`trace_exit_attach_test`, 46a8787); branch-exit state
  equivalence with a carried slot dead at `P` and with carried aliases
  (`expectOwnRecordBothPaths`, 13c396c; the Phase 2 programs cover
  spills, slab copies and constants); the receipt half of the accounting
  rule (`trace_gate_test`: a forward-charged `.committed` firing and an
  `.exit_side` firing leave identical selection, legacy and region state
  at `local == 0` and `local > 0`, unqualified, qualified and regionless).
  The classification half: each `.committed` consumer (the direct one,
  `replayLedger`, the glue burst through `consumeGlueCommittedRow`)
  charges a cold firing and the `hotexit`-th one §6.7's way, the next
  ones doc 56's, and a given-up exit's §6.7's again
  (`interp_committed_test`, `expectConsumerClassifies`; mutation-checked
  against a direct read after `noteTakenExit` and a ledger charge moved
  after it); a budget own-record exit keeps §6.7's charge on all three
  past `hotexit + tryside` (mutation-checked against the commit-time
  DONE latch). The `tryside`-th attempt's `local + 1` needs no test of its
  own: both `.exit_side` consumers charge it without reading the state.
  From the route list, indirect firings never give a wanted own-record
  exit up and one direct firing after many does not either
  (`expectIndirectNeverStrikes`, mutation-checked against `noteTakenExit`
  counting every route as an attempt); the rest of the route list needs
  admission. A productive exit-side cycle through an own-record exit
  (the armed edge asserted `usesOwnRecord`) promotes to silent and runs
  silent hops. Failure paths, all with an entry_replay continuation
  bound to a committed parent's own-record exit (binding needs no
  admission): the child refusing its entry after the adapter jumped in
  (disarmed, slab coherent at `P` on every leg, gc-stress included), and
  rowed bursts yielding at `LEDGER_CAP` on the child's `.link` after an
  adapter hop. Silent emission credits a zero-lap own-record exit-side
  hop `local + 1`: a cycle whose exit fires on every first lap runs
  silently with no barren exhaustion (mutation-checked against the
  `.exit_side` site charging `local`). The promotion test's
  `linked_completed` clause: hand-made rows on the real cycle (adapter
  row, then the child's closing `.link`) leave `linked_completed` at the
  parent's laps plus one, at zero and three laps (mutation-checked
  against the adapter row crediting `local + 1`); the silent `.exit_side`
  site never writes `rbx`, and the `.link` count carries the `+1`, read
  from the code rather than tested, since a drained `completed` reaches
  no counter. A silent prefix ending in the exit: with `silent_budget`
  5 the cycle's bursts stop right after the adapter
  (`silent_exit_side_ends`, a new counter) and tier 0 resumes at `P` on
  every leg (mutation-checked against such a burst resuming at the
  parent's anchor). Replacement at `P` is §6.15 item 9 (Done). A seed decline: a small
  program cannot make a bound continuation decline after the jump (a
  hash decline still runs it on tier 1a; corrected in round 13's fourth
  pass, §12: a shape drift under the armed exit does, and a native test
  now runs it), so hand-made rows on a real
  armed own-record cycle pin the grammar: the adapter row then the
  child's hash or capacity decline resumes at `P` with the parent's
  laps, no strike, and the arm kept. Retiring
  either end mid-run: item 9's tests (Done) replaced the first version,
  which pinned the restore fallback.
  Parity: the matrix legs (tier 1a, native, each
  with and without gc-stress) run every program above; an effect-log
  replay of a run that binds an own-record exit reproduces its output
  and every tiering counter on tier 1a and native, with and without
  gc-stress.
- [x] **Phase 8 — §6.15 item 9: retiring an exit's server unbinds the
  exit (replacement at `P`).** `removeTraces` step 3, after
  `dropExecLogsOfDoomed` and before `unpublishLogical`, runs
  `reviveExitsServedByDoomed` (trace_link): an O(D) early out unless a
  doomed trace `servesExits`, then every surviving parent with
  `side_children > 0` and every waiting given-up exit whose resume
  point a doomed trace served (`exitSideTarget` at `P`, or at `H`
  behind the marker at `P`) goes back to `.none`: adapter unpublished,
  entry cleared directly, latch and counts reset, waiting entry
  removed, `side_children` kept (`maxside` bounds re-binds). Counted in
  `exit_side_retire_revivals` and the `RetireWork.exit_side` step. The
  teardown treats an `.exit_side` link, proof or set edge whose parent
  exit is no longer `.attached` as orphaned
  (`orphanedExitSide`, trace_native_registry), at once or at the
  release point. Tests (`interp_committed_test`, a `retire(n)` native
  that retires through `removeTraces` between outer passes and checks
  the batch's effect on the spot): committed and entry-replay parents
  re-bind a new continuation; retiring the parent, or parent and child
  in one batch, revives nothing; a root at `H` behind the marker
  retires and the exit re-binds the surviving composite at `P` through
  a chain, no recording; the composite at `P` retires and the exit's
  arm into the surviving root is torn down and re-made; several doomed
  servers of one exit revive it once; a given-up waiting exit revives;
  under a suspension the revival is in the batch and the teardown waits
  for the release, and inside a lease no region rebuild runs before it;
  at `maxside` the revived exit stays `.none`; a surviving float twin
  that does not fit is replaced by a recording at `P`; an effect-log
  replay of a retiring run reproduces every tiering counter, the
  revival included. Mutation-checked: the revival call removed (five
  tests fail), `orphanedExitSide` false (the at-`P` test), the entry
  cleared through `setExitSideEntry` (the lease test), the `maxside`
  gate lifted (the `maxside` test). `bench_retire` roots carry an
  attached exit bound to their continuation; `work` stays linear (×4.0
  per ×4 N in every row) and the 20% rows revive exactly their doomed
  continuations (25/100/400); `expectLinearTeardown` bounds the step by
  `d + t`. Gates: `just test`; hashgate 210/210 Release + Debug. Board
  against HEAD (65ee05c), 70 rows: instruction geomean −0.007%, every
  row within ±0.02% but proc_pipe −0.44% and proc_capture −0.07%, code
  size unchanged.
- [x] **Phase 8 — §6.15 increment 2's behaviour: item 8 and `.link`
  admission.** As item 8's "As built" describes: the committed loop-done
  attaches on the exit side at its post record (rule 3, Shape A glue
  through `isGlueAttachableLoopExit`), heats like any committed exit,
  and every committed half of `loop_done_linked` is gone (the
  `committedLoopDoneLinked` predicate, the page's linked branch and its
  compiled restore and fact shape, `chainAtCommittedLoopDone`, the
  §6.13 arm, the glue burst's committed arm); `arm` asserts it,
  `replayLedger` panics on it. `.link` continuations commit
  (`commitShapeRefusal`). Served = `linked_trace orelse
  committed_progress`; the frozen credit fold; `ExitLocMap.built`. Tests:
  the Phase 4, 4b and glue tests assert `.exit_side` arms from committed
  loop-dones (`committedLoopDoneExitSideArms`); the progress binding
  (`expectProgressBinds`, tier 1a); the attach facts for the anchor and
  inner loop-done and the glue arm; the fold against per-window
  crediting; the built empty map; G6 and the A-viii lanes cycle pinned
  to entry replay. Gates: `just test`; hashgate 210/210 Release + Debug.
  Board against HEAD (3d45391), 70 rows: instruction geomean −1.369%;
  nsieve-bit-fp −25.04%, sieve_int −13.40%, nsieve −12.22%,
  exit_pressure −10.68%, repack −10.06%, globals_script −8.98%,
  nsieve-bit −5.15%, meta_ops −3.22%; above zero: scimark-sparse +1.85%
  and scimark-fft +1.66%, then records_script +0.56%, resident_alternate
  +0.24%, scimark-lu +0.19%, scimark-sor +0.18%, the rest under +0.1%.
  sparse and fft pay the adapter hop: each inner-loop completion now
  leaves through the exit's adapter into the continuation, where the
  page's linked branch ran before (sparse 2 → 6.0M hops, about 5.5
  instructions each; fft 1.24M → 3.27M, about 8). Register inheritance
  (Defer, below) removes that hop's restore. scimark-lu (27k → 438k
  hops) and resident_alternate (+20k, one per outer pass) pay the same
  hop: +0.19% and +0.24%, which misses the increment's "no worse than
  increment 1" for the Phase 4b rows (Outstanding). fft's residency: native
  89.7% → 89.4% of iterations, while its tier-0 iterations fell (7.88M
  → 6.87M); the native iterations it is a share of changed with the new
  trace shapes, so the tier-0 count is the one that shows dispatch is
  not starved. Code size falls or holds on every row (nsieve
  −22.1%, exit_pressure −69.3%); snapshot bytes grow on the newly
  committed rows (nsieve +26.3%, continuation records) and fall on the
  largest traces (globals_script −5.1%, ray unchanged); compile time on
  ray −8.7%, globals_script −4.8%. Review round 13 (§12).
- [x] **Phase 8 — sibling roots at one header: a `.link` runs the root
  its state fits and arms the root its close validated** (b38a933,
  8b220e1, 997f8cc, 8bdb6fe; board vs 411e655 +0.007% instructions,
  exit_pressure +0.30% from the hop top's fit read; found by `expectProgressBinds`'s native leg,
  35e7848). An anchor can hold sibling roots (an int and a float
  specialisation of one loop). The recorder used to resolve only the
  most-hit root at a header (`findLoopTrace`), so a continuation whose
  float state fit only the float twin could not link. It unrolled the
  loop to `loop_unroll`, the record gate struck `P`, and the wanted exit
  gave up (on 411e655 the twin program, `sibling_twin_src` in
  `interp_committed_test.zig`, gave up an exit on both tiers; TODO.md's
  "unsettled root" note was this). The recorder now keeps the header's
  `.loop` roots, most hits first (`InstructionContext.inner_roots`, at
  most 8). Back-edge and marker closes (`recForLoop`, `recLoopLink`,
  `tryGlueCloseAtLoop`) link only into a non-peeled root whose entry
  contract the state satisfies (`linkableInnerRoot`); the glue
  `for_prep` close takes any root that fits; doc 47's peel promotes
  only when no root takes the first trip (`peelContract`). Two closes
  stay speculative, as before: a `for_prep` whose first trip fits no
  root and promotes toward none links anyway, and the peel rewind
  re-closes without a fit. Each close records the root it validated
  (`TraceCode.link_root`, LuaJIT's `T->link`; null for the two
  speculative closes).
  The runtime splits the pick as doc 17 §B4.7 D1′ does. The RUN pick
  at the hop top is `findFittingLoopTrace`: the most-hit root the live
  state fits, in one pass that reads a contract only for a root that
  would replace the best so far, and none it does not fit; with roots
  but none fitting, the burst ends chargeless at the header for the
  dispatcher's typed walk (`matchesFingerprint`). The ARM pick never
  reads live state: `linkArmRoot` is the recorded root while it lives
  at the header, else `findLoopTrace`; every arm funnel takes it (the
  replay `.link` arm, the native burst's call-A arm, which arms only
  when the root it ran is that root, `armGlueTerminalLink` among its
  eligible roots, the glue burst's `.link_terminal`). An arm keyed on live
  state (8b220e1 as first committed) flips a slot between siblings as
  int and float states alternate; an untyped stable arm, measured as
  the alternative, left the twin program at 91.2% native and 2,497
  replay walks (23 with the recorded root). The exit-side root pick
  takes the most-hit sibling that both serves the exit and fits
  (`exitSideRootServes`), not only the most-hit root. Without the
  recorded root, a helper loop called through glue in int, float, int
  phases armed the float phase's glue into the int root, whose
  prologue refused every call: 1,025 native entries; 40 with it.
  Tests: the recorder's sibling cases with the recorded id; the peel
  with a sibling fit; `collectInnerRoots` order, ties and cap; the run
  pick (fit, no fit, lone root); the arm pick (recorded root over a
  more-hit sibling, a foreign id, a retired root); the twin program on
  both tiers (mutating the hop top back to `findLoopTrace` fails it);
  the glue program (each glue armed to its recorded root, both types
  armed; mutating the glue arm to the untyped pick fails it); and
  `expectProgressBinds`'s native leg, which inspects each bound exit's
  armed child against the root's contract. The twin program: tier 1a
  traced iterations 87.5% (411e655) → 93.5%, native 99.3% → 99.5%. The
  context grows `Vm` by 176 bytes, `link_root` by 16 more
  (`offsets_x64.inc`).
  Board vs 411e655: code identical on 70/70 rows, geomean −0.036%
  instructions (8b220e1); 997f8cc vs 8b220e1 −0.011%, code identical;
  hashgate 210/210 Release + Debug. Review round 14 (§12).
- [x] **Phase 8 — §6.15 increment 2's test list (round 13, finding 7).**
  The behaviour landed (Done). Increment 1's tests that need admission
  or item 8: a continuation's "loop again" exit, the native chain
  consumer, state equivalence for numeric `for` exits (both
  polarities, `R[a]` and `R[a+3]`, ascending, descending and float
  step), the raw-header root entry (`exit_side_root_entries`, the root
  executing its body on tier 1a and native), and the rest of the route
  list. Then "Tests, increment 2": the opposite-polarity sibling, a
  numeric helper loop returning through glue, mixed entry-replay and
  committed chains, a promoted silent cycle through the new edge, with
  each fusion attributed to its edge. (`expectProgressBinds`'s native
  leg landed with the sibling-root fix, Done.) Round 13 closes when both
  reviewers approve the list.
  Landed so far (round 18): the promoted silent cycle through the new
  edge (42447b5, `expectCommittedNestSilent`) and a continuation's
  "loop again" exit recording and binding at the raw header (61d981b,
  `expectLoopAgainExitServed`). Both needed a runtime fix first (§12
  Round 18). Then the raw-header root entry on both tiers
  (`expectRawHeaderRootEntered`) and numeric `for` state equivalence
  end to end, over ascending, descending, float-step and one-trip
  ranges ("numeric for exits leave the loop state every tier resumes
  from"), and the opposite-polarity case: a continuation's
  loop-ending `for` exit served through the exit side
  (`expectContinuationLoopDoneServed`). Phase 4's tests already cover a
  committed loop-done reaching a `.link` continuation and Shape A glue
  ("a committed inner loop's loop-done links to its continuation",
  "glue returning into a caller links into the next helper's committed
  root", "a committed while loop's exit arms glue at its record's
  pc"). The rest of the route list landed on 2026-12-12:
  - the chain consumer serving a committed continuation's exit, on tier
    1a and native, in a mixed chain (an entry-replay root that inlines a
    call, a committed `.link` continuation): "a committed continuation
    chained out of an entry-replay root has its exit served by the chain
    consumer". It needed a way to tell the consumers apart:
    `exit_side_committed_route_origins` (direct, span, chain, glue,
    routed), printed by `--jit-stats`;
  - an anchor full of fitting children: "an exit whose resume pc is full
    of fitting children binds a cached one without recording";
  - a root committing after a bind (retarget) and after a give-up
    (revival): "a root committing behind the marker retargets a bound
    own-record exit and revives one that gave up";
  - no sibling handoff, and each fusion attributed to its edge: "every
    fusion in a committed nest is an exit-side arm's or a link's" (a
    nest, and sibling int and float roots at one header).
  Mixed chains with glue (entry-replay) on either side of a committed
  root are Phase 4's three tests above. Both reviewers asked for changes
  (§12, "Round 13, the test list"); fixed since: per-shape tests for a
  numeric `for`'s loop-again and loop-done exits (restore, adapter and
  armed child for that one exit), the raw-header root shown to run
  (`RootEntryWitness`), a give-up before a real root commit revived by
  it, per-leg origins in the chain-consumer test, slot-keyed arm checks
  and child kinds. Second pass (§12), fixed since: the per-shape exits
  pinned to the loop the test names with their own restore counts, the
  root witness crediting a completed lap, native `.chain` reached inside
  an observation window, a dispatch-gate refusal, the `tryside`-th
  attempt's charge, and the generic restores after a child's
  retirement. Third pass (§12), fixed since: the root witness fed from
  the execution's own laps, per-edge fusion counts (`EdgeFusionWitness`)
  in the per-shape, silent-cycle and attribution tests, the direct
  `tryside` test through the shared receipt code, and a collection at
  `P` after a child's refusal. Fourth pass (§12), fixed since: the root
  witness credits nothing behind a silent prefix, the refusal's
  collection is pinned to the refused exit's `P` with a heap value in a
  slot its record writes, a continuation's seed declines natively
  behind the armed jump, the full-anchor exits also run on a `.link`
  continuation with per-slot fusion counts, and a live region reads a
  forward `.committed` firing and the `.exit_side` one alike on the
  three consumers (the glue burst's `.exit_side` arm moved to
  `TraceState.consumeGlueExitSideRow`). Open: a root preferred over a
  cached continuation at a raw header, and the other items in TODO.md
  ("Doc 89 round 13, test-list review: what is not covered"). The list
  goes back to both reviewers. Fifth pass (§12), fixed since: the glue
  burst's `.exit_side` selection charge has its own test, the region
  cases start independently and cross the qualifying boundary, the
  refusal's collection compares its keep-set with `P`'s live-in row, the
  §6.2 restore fixtures need one exit that both restored generically
  and fused through its adapter, §6.7's charge has a lower bound, and
  `Vm.ownLaps` is tested on hand-made results. Open, annotated: a firing
  after a set demotion. Sixth pass (§12): Codex approves; Claude's one
  Medium fixed since (the §6.2 fixtures check every restored adapter
  exit, not any one). Confirmation pass (§12): Codex approves; Claude's
  Medium fixed since (the fixtures walk the restore table, so an exit
  with no adapter at all fails too). Second confirmation (§12): Codex
  and Claude both approve 8701ac0; round 13 is closed.
- [x] **Phase 8 — §6.16 increment 1: one-shot traces commit, every exit
  merged (R1–R4).** Built 2026-12-13.
  - Admission (R1): `commitShapeRefusal` admits a head or continuation
    anchor whose tail is `.terminal`; any other one-shot tail keeps the
    `.head`/`.cont` refusal (fails closed).
  - Merge (R2): `mergeEntryExits` clears the record name on every exit
    site of a one-shot trace, and `settleCommitted` then compacts the
    records exactly as it does for a trace that does not commit. It must
    read "does any instr name a record" before the merge clears the
    names; reading it after skipped the compaction and grew the snapshot
    count on 18 rows, which the counter diff below caught.
  - Refusal (R3): `oneShotVerdict` returns the new `one_shot_record`
    refusal when an exit site follows an `.effect` op other than
    `astore_append`, or when an exit site that is itself a state effect
    (the sunk `sgm_setpos`) follows any store (added after review, R3's
    follow-up). No bench row produces it; a head that steps a gmatch
    iterator after another store does, and has a test.
  - Reads (R4): no new branch in the consumers. `assertOneShotReplays`
    (Safe builds only) sits at the five one-shot consumer sites
    (`accountHeadIntermediateRow`, `consumeHeadBurst`'s deopt arm,
    `consumeDescentTerminalRow`'s deopt arm, `enterHeadNativeQuiet`'s
    zero exit, `consumeEntryResult`'s one-shot zero exit), and
    `consumeEntryResult`'s `.committed` arm asserts a loop anchor.
    `assertGuardsFirst` skips one-shot anchors (their exits never resume
    at their own bytecode).
  - Not changed, and why: the provenance drain's `sibling_handoff` gate
    (trace_regionops.zig). Provenance edges come only from loop-anchor
    side-trace wants (`rec.side_src` in `onBackEdge`), so a one-shot
    parent never has one; a mutation there was not observable and the
    edit was dropped.
  - Budget, counter equality: the `--jit-counters` event block of 76
    programs (every `@bench` row plus fib, mutual recursion, a branching
    head and a three-deep chain), ReleaseFast before (56d25c7) against
    after, cycles normalised: 58 identical, 18 differ only in the
    `committed:` census line (ray 0/42 to 38/42, recursive-fib 0/4 to
    4/4, globals_script 4/25 to 20/25, binary-trees 0/11 to 8/11). The
    `head` and `cont` refusals are gone from every row.
  - Tests: `trace_exit_attach_test` (a one-shot trace commits and every
    exit merges; the per-exit record rules do not gate it; a one-shot
    anchor without a `.terminal` tail and a precise one are refused; R3's
    refusal), `interp_committed_test` (loop-free recursion runs the same
    one-shot machine with committed exits on and off, both tiers, with
    non-vacuity on pushes, pops, links, sibling hits and handoff arms;
    an inline append, a pure-write store and a read-modify-write before a
    branch exit each apply once; a committed one-shot trace round-trips
    through the trace file). Mutations: `arm` refusing `sibling_handoff`
    on a committed one-shot parent fails the on/off equality; leaving
    `post` exits on their record panics in the Safe asserts.
  - After review (2026-12-13, §12): R3's second rule; `mergeEntryExits`
    as the merge's only owner, so the mutation "the merge leaves `post`
    exits on their record" is a single edit and panics in the R4
    asserts (run again); the `arm` assert; tests for the refusal end to
    end (a sunk read-modify-write before an iterator step, two
    iterators) and for a real `guard_gc` and an inlined callee's exits
    in a committed head. Dropping the second rule fails the unit and
    the program test.
  - Gates: `just test` green, hashgate 216/216 Release and Debug, board
    against board-r23.tsv: geomean instructions −0.079% over 72 rows, no
    row above +0.02%, code size and snapshot bytes +0.0 on every row
    (board-r24.tsv).
- [x] **Phase 8 — §6.16 increment 2: stitched loop roots commit
  (item 5).** db2977a, 206a058, 645801e, e160a0a (2026-12-14). A
  loop-anchored recording closed by a `.terminal` commits as the
  one-shot family does: `commitShapeRefusal` admits it, `commitVerdict`
  judges it by `oneShotVerdict`, `mergeEntryExits` merges every exit,
  and finalize's guards-first assert and `settleCommitted` key on
  `endsInTerminal()` instead of the anchor kind. `not_loop_closed` now
  only fails closed. Three things the increment made necessary or its
  review found (§6.16 item 5 "As built", §12 round 21):
  - under native, the anchor walk skips a committed trace whose page
    does not compile and gates the anchor, as it does an entry-replay
    one (it entered on tier 1a, a Phase 1 leftover), and a stitched
    root's entry patch needs the page too (`installPending`);
  - the tier 1a sibling walk no longer enters a `.terminal`-closed
    candidate: it ran the iteration's stores, reported no iteration
    completed, and tier 0 ran the iteration again (wrong results under
    `--trace`, older than this doc, committed exits on or off);
  - `--jit-native`'s help and its off-target warning say loops stay on
    tier 0, not tier 1a.
  Evidence: `--jit-stats` counter blocks identical to 405cc86 apart
  from the commit census on 64 stitching programs in `--trace` and
  `--trace --jit-native` (128 runs, 90 of the first 120 with a stitched
  root); `just test`, hashgate 216/216 on both builds; board-r40.tsv
  against board-r38.tsv geomean instructions +0.015% (r39 −0.011%, r40
  +0.025% on r39, the process rows carrying both); no board row has a
  stitched root. exit_pressure, while_shortcircuit_probe and
  wide_contract moved +0.10 to +0.16% with identical counter blocks
  (layout), spectral-norm +0.06%. Tests: the unit test of the shape, the verdict and the
  merge; a program test of two stitching programs, on against off;
  the unsupported-page skip over four warm-ups (one commits on the
  last lap and meets the patch); the double-run program. Mutants:
  admission, merge-all, the walk skip, the patch rule and the chain
  skip each fail a test when reverted.
- [x] **Design review rounds 1–4.** Codex and Antigravity: CHANGES
  REQUESTED in rounds 1–3; round 4 Antigravity APPROVE, Codex one major
  (folded in); round 5 Codex APPROVE. Dispositions in §12.

- [x] **Phase 8 — §6.17 P0: `table.pack` and `set_list` pin their
  operands before their first effect** (2026-12-14). A precise bug older
  than doc 89, found in §6.17's review: `recTablePack` emitted `tnew`
  and then pinned each argument, so a pin's guard exited through the
  bytecode's boundary record with the table already allocated, tier 0
  ran `table.pack` again, and every later object id was one higher than
  tier 0's (shown on tier 1a with a closure argument, on both tiers with
  a metatable change). `pinOperandRun` pins the run first, for both
  recorders. Two program tests (ids against tier 0, with the closure
  and the table pin each shown to have fired; the recorded order),
  both failing with the old order restored. `just test`, hashgate
  216/216 on both builds, board instructions unchanged on all 70
  deterministic rows (geomean -0.024%, the two `proc` rows).

- [x] **Phase 8 — §6.17 P1: one record store, one restore**
  (2026-12-14). A precise recording builds sparse records in
  `exit_snapshots` through `exitBoundary`/`commitExitSnap`, coherent
  ones for a host run (`C_B`, and `C_B+1` with `post`), mandatory
  (a refused record fails the candidate). Tier 1a restores them with
  `materializeExitRecord`, the host preflush included. A precise page
  restores through the shared trampoline and `restoreExit`
  (`TraceCode.restoresRecords()`), with a raise tail that keeps the
  stub's `runtime_error`, descriptor entries with no steps for coherent
  records, and the host preflush as a call into a second arena
  trampoline and `preflushRecord`. `snapBoundary`, `Builder.add`,
  `trace_snapshot.validate`, `Budget.max_vectors`,
  `TraceCode.snapshots`/`snapshot_slots`, `HostCallSite.preflush_snap`,
  `emitPreciseSnapshotFlush` and `PRECISE_FLUSH_STORE_MAX` are gone;
  wire format v8. Beyond the plan:
  - the restore builder names a proven-nil value and a home-less pinned
    slot as constants (precise records name them; a committed trace
    that named one used to fall to tier 1a);
  - precise traces take the in-place carried update (its gate reads
    `committedExit`, which now covers them): `in-place ordinary` on
    `tbl_ops` 0/14 to 5/14, `sort_cmp` 0/20 to 10/20;
  - the precise head trace the D6.1 decline test relied on compiles
    now, and none of some twenty other shapes tried is refused (the
    compiler can still refuse one: `Builder.build` returns
    `Unrestorable`), so the test makes its trace unsupported with a new
    `Config.native_max_instrs` (the compiler's own `u16` limit by
    default);
  - no exit tail writes `runtime_error` (`initResult` zeroes it and
    only a raise stub stores to it), one instruction less per committed
    restore than before.
  Measured: outputs identical on 90 bench and test programs against the
  build before it, and the counter block identical apart from `exit
  snapshots`, `exit attach` (precise exits count as `trace_shape`),
  `committed native`, `hot committed exit` and `in-place ordinary`.
  Board against r41: geomean instructions -0.017% over 72 rows; precise
  pages shrink (`tbl_ops` code -36.8%, `lua54` -21.0%, `str_sort`
  -20.2%, `tbl_stack` -13.0%), `tbl_stack` -0.29% and `lua54` -0.38%
  instructions, `euler14-bit` -0.07%; largest rise `exit_pressure`
  +0.04%. `just test`, hashgate 216/216 on both builds, viz 127/127.
  Not measured: the host preflush as a call instead of inline stores
  (`trace_host_calls` is off by default and no board row or probe runs
  a traced host call; its tests pass on both tiers).
  From review round 23: a preflush is not an exit, so the restore
  builder refuses a page where a preflush entry writes a slot that is
  read from the slab afterwards (`preflushKeepsSlabReads`; no recorded
  host trace has the shape).
  Tests, against §6.17's P1 list. Records: a record-less body exit site
  refused (`trace_finalize_test`); a coherent record validating only
  with an empty vector (`trace_snapshot`) and round-tripping
  (`traceser_test`); a precise loop in an unmasked proto and one with
  committed exits off, both on the ten legs (`interp_trace_test`).
  Restore, new on the ten legs: the `while` loop exiting after its
  `tnew` in a later iteration; in `interp_hosttrace_test` the list walk
  with an epoch exit, a collection while an object is held in a carried
  home, a callback that writes a local of the calling frame (through a
  guest closure it calls) and then returns or raises, a raising
  call as the body's first effect, `local t = i + 1; host(); i = t`, and
  200 preflushes leaving at most the loop's own exits in the resume
  count and the descriptor's fire counts. Restore, new on tier 1a and
  native: a one-shot allocation failure swept over every allocator call
  of four loops (a hash insert, an array store, a store that is the
  body's first bytecode, a string helper that is its first exit site),
  never survived; the >1,024-store page compiles; the D6 permutation
  fixture flipped. Already covered and unchanged: `tnew` OOM as the
  first bytecode on both tiers, the string helpers' OOM, the host
  raise, epoch and result-tag exits (doc 63 §5.4 group), one-shot head
  traces with a post-effect exit (the recursive tree builder and the
  8-mode slab-rotation test). Three entries are met differently from
  how the list words them:
  - a table store's failure is not compared with tier 0's heap: tier 0
    grows a table through `Vm.gpa`, which the injected allocator
    (`heap.gpa`) does not see, so the test asserts the raise is never
    survived (a replay would retry and succeed) and parks at two
    bytecodes;
  - no ledger row is asserted for the preflush test (no counter for
    rows exists; the fire counts and the resume count are);
  - the tier-1a preflush has no scan counter: the test asserts every
    host trace has `no_sunk_stores`, the fact that skips the scan.
- [x] **Phase 8 — §6.17 P2: one mode** (2026-12-14). Finalize gives a
  precise recording `deopt_mode = .committed` and
  `TraceCode.inline_effects`; `DeoptMode` is `entry_replay` and
  `committed` (so Phase 11's bullet has one member left to remove).
  `ExitReason.precise_resume`/`precise_error` and
  `LedgerKind.precise_deopt`/`precise_error` are retired, their numbers
  not reused; a restored record reports `.committed`, a raise
  `ExitReason.raise` (8) with `LedgerKind.raise` (15). Wire format v9
  (`Trace.inline_effects`; the viz reads v9 and refuses v8). As
  designed, site by site:
  - `exitRestoresRecord`: an `inline_effects` exit restores exactly when
    it names a record; the work count classifies ordinary committed
    exits only.
  - Commit is mandatory: finalize asks `shapeRefusal` before the
    candidate exists, and a refusal is `error.InvalidSnapshotMetadata`,
    a recording abort. `CommitRefusal.precise` is gone.
  - No loop exit is newly merged. A one-shot `inline_effects` trace
    merges its pre-effect entry-pc branch guards at finalize
    (`mergeInlineEntryExits`); `isMergedInlineExit` is the test native
    and `arm`'s `sibling_handoff` rule use. Tier 1a now leaves such an
    exit `.normal` at the entry pc, as native did.
  - The four dispatcher arms are the `inline_effects` branch of
    `.committed` and `.raise`, tested before the ordinary committed arm;
    `loopLaneLeanCommitted` excludes such a trace; every exclusion keeps
    its meaning under the new name. Beyond the plan's list:
    `hasNativeLoopDoneLink`, `armLoopDoneLink*` and `nativeLinkedLoopDone`
    answer false for an `inline_effects` trace before any other test
    (`arm` refused such a link already; no counter moved).
  - Names kept: the recorder's `precise` flag, `precise_anchor_memo`,
    and the counters `precise_resumes`/`precise_errors`.
  `--jit-counters`: the census line reads `committed: traces=N/M (inline
  effects K) exits=…`, and an `inline_effects` page counts under
  `in-place committed`. `--dump-traces` prints `mode   committed, inline
  effects` and `commit %NNN … coherent`.
  Measured against the build before it, 72 bench programs under
  `--jit-native` and under `--trace`: output and exit code identical,
  and the counter block identical apart from those census lines (the
  `precise=N` refusals are gone, `entry-merged` counts the new traces'
  sites, binary-trees merges 2 one-shot branches). Board against r42:
  geomean instructions -0.010% over 72 rows; code bytes, trace counts,
  `rsp_ops`, attach and in-place columns identical; the largest rises
  are `proc_capture` +0.37% (no trace; it moves 0.8% between two runs of
  one binary) and `euler14-bit` +0.19% (no `inline_effects` trace).
  `just test`, hashgate 216/216 on both builds, viz 128/128.
  Tests, against §6.17's P2 list. New: the census line
  (`interp_trace_test`, ten legs); the classifier at a zero-work
  boundary record and the one-shot merge rule with its three negative
  cases (`trace_exit_attach_test`); a refused candidate fails finalize
  (`trace_finalize_test`); the fact round-trips (`traceser_test`) and a
  v8 file is refused (`viz/test/decode.test.ts`); an effect loop with no
  page runs on tier 1a under native; a one-shot effect head whose
  pre-effect branch leaves at the entry on tier 1a and natively, with
  the same heads and the same number of restored records on both, and,
  natively, a `sibling_handoff` arm out of exactly the merged exit into
  the ordinary sibling; a recorded inline-effects trace round-trips its
  fact (`traceser_test`); native refuses a page to inline effects on a
  trace that is not committed (`nativegen_lowering_test`); an effect loop gives the same run with
  the loop lane on and off and never takes the lean committed arm; a
  failing string helper in an ordinary trace, committed or with the
  switch off, raises from tier 0 with tier 0's heap and pc. Two
  mutations fail them: finalize without the merge (the tiers disagree),
  and the loop lane without its exclusion (the lean arm's assert).
  Renamed, already covering their entry: the provenance drain's
  exclusion test (not armed), the host tests (`C_B+1` and `host_result`
  exits, one call per iteration), the gate tests. Met differently from
  how the list words them:
  - "not chained into": no test. `driveChain` skips an `inline_effects`
    candidate, and removing the skip fails nothing. Its two walks reach
    such a candidate differently. The `.ordinary_header` walk needs an
    ordinary trace and an `inline_effects` one at one loop anchor (head
    anchors use the head walk), and no program I tried makes one: a
    branch at the top of a committed loop leaves mid-body, so the
    prime-side want is never consumed, and with committed exits off the
    anchor's precise re-record aborts (the replay starter bypasses
    `arm`, `trace.zig`'s needs-precise comment). Nine shapes tried
    (round 24). The `.at_resume_pc` walk (exit side) reaches it with no
    pair, but there, as on the native and loop-done walks, the later
    "not a `.link` continuation" tests refuse the candidate anyway (an
    `inline_effects` trace never closes `.link`); the skip decides only
    on the tier-1a `.ordinary_header` walk (round 24, second
    confirmation). TODO.md;
  - "a loop whose first bytecode is a host call / a `tset`": no source
    loop puts an effect in its first bytecode's zero-work record (the
    call's arguments are moved first), so the classifier is tested on a
    fixture with a record at ordinal 1 and the end-to-end host tests
    cover the exits after a call at a later ordinal;
  - the ledger kind is not asserted in a test: `nativegen_artifact`'s
    decode asserts `.raise` reasons pair with `.raise` rows on every
    native exit in safe builds;
  - "a string OOM at a merged exit and in a commit-refused trace": the
    ordinary committed loop and the same loop with the switch off are
    tested; no one-shot or glue fixture with a failing helper was built;
  - the one-shot test compares the tiers on the optimised tier-1a leg
    (the unoptimised leg records no head trace for the function).
- [x] **Phase 8 — §6.17 P3, change 1: the lazy `guard_gc`** (2026-12-21).
  `beginPreciseInner` keeps only the forced loads; a precise recording
  takes the `guard_gc` every recording takes, before its first
  allocating op, and `recHostCall` calls `ensureAllocGuard` before its
  `guard_native`, so the guard names the call's boundary record S_B and
  `call_host` still follows `guard_native`. The four `head_walk_fail`
  qualifiers are dropped with it. Site by site:
  - Finalize: the guard's bound is asserted positive or the trace holds
    a host site; the demand that every precise recording carry a guard
    (`InvalidSnapshotMetadata` without one) is gone. In its place, in
    every build, `gcGuardFirst` refuses a precise candidate in which an
    op that allocates or can collect (`tnew`, `tclone`, the allocating
    string ops, `call_host`) comes before any `guard_gc` (round 25 and
    its confirmation). A Safe-build `assertGcGuardFirst` checks, for
    every `inline_effects` trace, that its `guard_gc` has an ordinal and
    a record and that no effect of its own bytecode precedes it (D8's
    proof; `assertGuardsFirst` and the full own-effect rule come with
    change 3).
  - The prover lowers an `aux == 0` guard only with host sites; native
    lowering refuses an unmerged inline-effects exit with no record
    (`error.Unsupported`) instead of asserting it is the eager guard, and
    admission tests `isExitSiteOp` there; tier 1a's inline restore
    asserts `isExitSiteOp` (the guard is not in
    `requiresPreciseSnapshot`).
  - Interp: the native inline-effects arm's remaining exits are
    `.prologue_fail` and the back-edge interrupt poll (`.normal` with no
    guard identity), asserted; the first build asserted `.prologue_fail`
    only, and an interrupt panicked it (round 25). The four qualifiers
    go: what they excluded, the eager guard's record-less exit, no longer
    exists.
  Measured: board against a fresh build of 2b54ee5 (the r43 file was
  lost with the scratchpad), geomean instructions -0.101% over 72 rows;
  no row rises above +0.004%; binary-trees -0.02%, tbl_ops -0.01%;
  tbl_stack -1.79% (code -3.3%: its three inline-effects traces had three
  `guard_gc`s and now have none), scimark-lu -0.77%, proc_pipe -3.20%,
  proc_capture -0.80%. `just test`, hashgate 216/216 on both builds.
  Tests, against §6.17's P3 list: a host call in a loop that allocates
  nothing carries one `guard_gc`, before the first `guard_native`, with a
  record and bound 0 (`interp_hosttrace_test`; output on ten legs, the
  shape on the four non-stress tracing legs, where host traces form;
  removing the `ensureAllocGuard` call fails it). The guard firing: a
  callback fills the heap to two objects short of the threshold, the
  body's `{}` after the call takes it to one short, and the next
  iteration's guard exits through the call's boundary record, so tier 0
  makes the next call (`interp_hosttrace_test`; with the guard placed at
  the `{}` instead and the placement check removed, the trace makes that
  call; the test also requires the call before it made from the trace,
  natively from machine code, and exactly one record restored between
  the two). The epoch guard after a call checks the bound left after its
  site, so a callback can make the next iteration's guard fail on its
  own only when the trace allocates before the call (bound A above what
  is left); when the trace allocates nothing at all (A = 0) the epoch
  guard always exits first. The pre-seeded precise loop with no
  allocation and no host site has no `guard_gc`, its prologue loads have
  no ordinal and no record
  (`interp_trace_test`, rewritten from the eager shape); a precise
  `table.insert`/`table.remove` loop has no `guard_gc` and reaches its
  own record exits on the tier 1a stress legs. Natively under stress
  every entry fails its prologue: the forced loads of dead scratch
  registers start loop-carried phis, whose tags the native entry checks
  (`boundary.entryTag`, `emitEntryChecks`), and the collector scrubs dead
  registers to nil at every stress safepoint (`scrubDeadRegisters`), so
  the tag a scrubbed register has no longer matches; tier 1a has no such
  check. The eager guard hid it, and change 2, which drops the loads,
  should end it (it then drops the native exception in
  `P1Precise.executed`). An interrupt stops a running inline-effects
  trace on both tiers (`interp_interrupt_test`). Finalize refuses a host
  run with no `guard_gc`, an allocation-only page whose `tnew` has none
  before it, and a guard with no record; native admission refuses a
  `tnew` ahead of its guard and compiles the two in the other order
  (`trace_finalize_test`; `allocatesOrCollects` cut to `call_host` fails
  the allocation-only case, removing admission's `gcGuardFirst` fails the
  native case). The firing test requires the exit before the next call
  to be the host trace's `guard_gc` (`last_exit_instr`). The hand-built
  host fixtures take the lazy shape.
- [x] **Phase 8 — §6.17 P3, change 2: no forced loads** (2026-12-21).
  `beginPreciseInner` and `precise_prologue_done` are gone: a precise
  recording loads a slot when its body first reads it, as every
  recording does, and its records name only what is live. The native
  stress exception in `P1Precise.executed` goes with them: the loads of
  dead scratch registers started loop-carried phis whose tags the
  native entry checks, and with them gone a native precise loop with no
  `guard_gc` reaches its own exits under GC stress. Board (board-r45.tsv
  against board-r45base.tsv, a shadow build of a1f49e7): geomean
  instructions -0.054% over 72 rows; lua54 -1.80% (code -15.2%),
  tbl_ops -1.32% (code -19.4%), tbl_stack -0.83%, str_sort -0.28%,
  pairs_hash -0.16%, binary-trees -0.04%; the one row above zero,
  proc_pipe +0.85%, moves ±5% between two runs of the same binary and
  its code is unchanged. Trace counts are identical on all 72 rows, so
  no precise anchor ends up with different traces (§6.17's question);
  what shrinks is the phi census (`in_place` denominators, tbl_ops 14 to
  3, sort_cmp 25 to 8, and the `op` and `old_live` keep reasons of the
  forced-load phis are gone). Tests: "a precise anchor without forced
  loads matches tier 0 on all ten legs" (`interp_trace_test`: three
  locals live across the loop and never read in it are loaded by no
  precise trace; putting the forced loads back fails it, and fails the
  change-1 stress test on its native leg). `just test`, hashgate
  216/216 on both builds.
- [x] **Phase 8 — §6.17 P3, change 3: one own-effect rule** (2026-12-21).
  One rule for every trace, in `trace_exit_attach.ownEffect`: an exit
  that resumes at its bytecode's boundary may not follow an effect of
  that bytecode. Two kinds of exit fall outside it (`outsideOwnEffectRule`):
  a `post` record, which resumes past the bytecode, and the raise-only
  ops `tnew`, `tclone`, `tset` and `call_host`, which never resume (their
  only exit raises from the trace). At a `post` exit the bytecode's own
  sunk stores apply too: `appliesAtExit` and `storeRule` take the exit's
  ordinal plus one, and `mergeEntryExits` skips an exit an effect of its
  own ordinal precedes. A precise finalize aborts on a breach
  (`firstOwnEffectBreach`, one pass with a bitset per ordinal, O(n));
  ordinary traces keep the Safe assert, `assertGuardsFirst`, now on the
  same rule, and tier 1a's restore asserts it for every non-raising,
  non-post precise exit. The `--jit-debug` census runs for every
  recording and prints `inline=` and `outside=`. The census question is
  answered: no board recording breaks the rule (every structural board
  column is identical), and the test suite stays green with the abort
  in place. Board (board-r46.tsv against board-r45.tsv): geomean
  instructions +0.037%, traces, code and every census column identical
  on all rows; the largest deterministic deltas over three A/B runs
  against a shadow of 6ade914 are while_shortcircuit_probe +0.19%
  (+2283 instructions of 1.2M), wide_contract +0.12% and exit_pressure
  -0.10%, finalize-time work (the post-record lookups `fillFacts` makes
  per instruction, and `ownEffect` stopping early at a post exit).
  Tests: "an inline-effects recording with a guard, or a declining
  helper, after an own effect is refused" (`trace_finalize_test`: a
  guard or `tinsert` at the `tnew`'s boundary record aborts, a `tset`
  or a guard at a `post` record commits; removing the abort fails it);
  in `interp_trace_test`, "a raising tset after an effect of its own
  bytecode raises from the trace and nothing runs again" (tier 1a and
  native; dropping `tset` from `raisesOnly` fails these and the next),
  "set_list's tsets after its first are recorded, outside the
  own-effect rule", "an exit after a codes step, in the same iteration,
  sees the cursor advanced once" (a branch exit at the next bytecode's
  boundary; treating no record as `post` fails many host tests, whose
  epoch guards restore a `post` record), and "a string.char decline after an
  effect of an earlier bytecode resumes and tier 0 raises". The
  set_list `tset` raise itself is unreachable (the table is presized,
  the existing TODO gap), so that test pins the structure only. `just
  test`, hashgate 216/216 on both builds. Round 27 follow-ups: the
  exemption keys on the record an exit restores, not on its own `snap`
  (`appliesAtExit`, `forEachStoreRead`, `ownEffect` and `storeVerdict`
  take that record, so an attachable exit restoring its boundary record
  while its own is `post` re-runs the bytecode and applies none of its
  stores); native admission refuses an inline-effects trace that breaks
  the rule, as finalize does; an attach unit test pins a `post` record
  applying its own bytecode's stores and a boundary record not; the
  `table.pack` raise is checked against a tier-0 run parked at the same
  pc; the `string.char` test's store adds one, so a second run would
  show.
- [x] **Phase 8 — precise unification, host calls.** Doc 45 precise
  becomes `committed`; the coherent outcome (§6.9). Head/cont traces
  commit under §6.16 (bullet above). Sibling handoff and head siblings
  were to be deleted here; §6.16 item 6 moves that to Phase 11. Moved here from Phase 2: the `raise` outcome
  (`strFailure` and the helper statuses), alongside `.precise_error`.
  Moved here from Phase 5: the post-effect records. Every effect op but
  the append is recorded only in precise mode, and each exits through
  its doc 45 per-op snapshot (`call_host`'s epoch guard already through
  a coherent record at `B + 1`). When those snapshots become committed
  records, an exit an effect of its own bytecode precedes is legal
  exactly when its record resumes past the bytecode, and then the
  bytecode's own sunk stores apply at it too (`appliesAtExit` takes only
  earlier ordinals today). `CommitRefusal.own_effect` becomes "own effect
  before a boundary record" then. From Phase 7 (D8): precise traces keep
  their eager `guard_gc` until a host call has a guard before it
  (`ensureAllocGuard` in `recHostCall`, `aux == 0` legal with host sites).
  A host call can allocate or collect before the first `emitAlloc`, so
  "nothing allocates before a lazy guard" does not hold for precise
  bodies until then. The four dispatcher `head_walk_fail` sites
  (interp.zig ~7122, ~7397, ~7697, ~8692) drop their `deopt_mode !=
  .precise` qualifier (`!inline_effects` since P2), so no budget exit is handoff evidence.
  Follow-up (2026-12-21): the guard and the qualifiers landed in P3's
  first change. The last clause overstated it: an ordinary one-shot's
  merged `guard_gc` still reaches `head_walk_fail`, as it did before
  §6.17, and the branch-only handoff eligibility rejects it downstream.
  Designed in §6.17 (2026-12-14, round 22, both reviewers approve), a
  fix and three increments:
  - P0, P1 and P2 landed (2026-12-14, Done list).
  - P3 landed (2026-12-21, Done list: changes 1 to 3).
  The merge lift is deferred (Outstanding).

- [x] **Phase 9 F1 follow-ups.** Check both region contexts immediately
  after publishing them (`b713d234`). Retire `guard_tostring` and its
  execution paths, leaving wire ordinal 103 unused (`3253c2eb`).
- [x] **Phase 9 F3 — the multret top on a record, census group C.**
  Wire v12; both refusing trace kinds now commit. See §6.18 "As built:
  F3" for the limits and the remaining attachment refusal.

### Outstanding

- [ ] **Defer — the three Phase 4 items with no board effect at the
  switch-on** (Bart, 2026-12-10). Re-measured at each later phase, and
  built when a row shows one:
  - committed-page adapters read the exit's own record, not the
    boundary record (from Phase 3): 0 `not_held` refusals across the
    board, so no adapter fails closed today;
  - silent promotion of adapter cycles out of a committed page (from
    Phase 2): resident_alternate and the other adapter-cycle rows are
    already at switch-off parity;
  - `driveChain`'s committed skip on the native tier: tier-1a chains
    committed siblings now (Done), native still skips them; measured
    before the switch-on, the skip's cost was tier-1a only.

  What the anchor-entry arms gave entry-replay traces stays on P-entry
  linking (§6.13): the composite bridge as root linking at P == header,
  the dispatcher sibling trial on P-state.
- [ ] **pcall_faults +2.06% against switch off.** The one row above off:
  per-exit restore, receipt and arming on a three-trip loop. Revisit
  with B1 (a compiled restore) or when Phase 8 changes host-call exits.
- [ ] **Increment 2's Phase 4b miss: scimark-lu +0.19%, resident_alternate
  +0.24%.** Acceptance said "no worse than increment 1". Both pay the
  exit-side adapter hop per loop-done where the page's linked branch ran
  before (Done bullet). A cheaper hop is a general lever (every
  exit-side firing pays it): register inheritance (Defer, below) or a
  compiled adapter restore shared with the page. Revisit with either.
- [ ] **Round 13 follow-ups (TODO.md).** The test-list review closed with
  two list bullets annotated open: a root preferred over a cached
  continuation at a raw header, and a firing after a set demotion
  ("Doc 89 round 13, test-list review: what is not covered"). Found on
  the way and also there: an exit stays armed into a continuation whose
  seed declines forever.
- [ ] **Phase 8 — a `.link` carries its root's contract** (review round
  14 amendment, §6.15 "Sibling roots at one header"). A close that
  validates a root guards that root's entry types on the slots the
  linking trace passes through, so one continuation or one shared glue
  stops serving int and float states with an int-validated arm
  (`pass.lua` and Codex's shared-call-site glue: 1,021 native entries).
  Five parts: the transfer at the close, tier 1a refusing before the
  body, typed glue lookup, native glue chaining on a contract miss, and
  the hop top trusting the carried `link_root`. Approved in round 14's
  fourth pass (Codex) and fifth (Antigravity), §12 rows 9–33; the
  seeded-input gap it leaves is in TODO.md.
  - [x] Part 1, the transfer at the close (2026-12-11): all six
    validated close sites, classify then emit, the finalize window
    filter, and native `check_only` for the guard-only loads it leaves
    (§6.15 part 1 "As built"). `pass.lua` 1,021 → 36 native entries.
    Test: "a pass-through .link carries its root's contract", committed
    exits on only.
  - [ ] **Defer — the committed-exits-off leg of that test ("part
    6").** An entry-replay loop-done continuation never gets a typed
    twin, because `maybeArmContinuation` refuses when `hasTrace(key)`.
    Not built (Claude, 2026-12-11, Rule Z-7): the gap is speed only
    (the off leg re-enters through the dispatcher, whose pick reads the
    fingerprint), it exists only with the switch off, and Phase 11
    deletes entry replay and the switch. A typed twin for entry-replay
    continuations would be new machinery inside the mode being removed.
    Closes with Phase 11.
  - [x] Part 1b, the second copy of the root's tag checks on a native
    `.link` hop (2026-12-11, round 15): proven stubs, the need list and
    the arm funnel (§6.15 part 1b "As built"). Board −0.346% against
    part 1, −0.106% against 8bdb6fe.
  - [x] Part 1b's prologue-order, refusal-priority, seed-decline and
    heap-structure tests through a proven stub (`runFromStub`).
  - [x] Part 1b's remaining tests (2026-12-12): three proven `.link`
    hops closing one six-page native cycle, and a promoted silent set
    running each of them (`interp_trace_test.zig`, recorded at the CLI's
    `hotloop`; §6.15 part 1b "As built", last paragraph).
  - [ ] exit_pressure and while_shortcircuit_probe against 8bdb6fe.
    +1.91% and +0.70% after part 1b, from part 1's contract checks on
    dispatcher entries (every exit_pressure arm is proven). Measured
    again after part 5: +1.60% and +0.74%, with loop_ring_16 +0.18%,
    globals_script +0.13% and sieve_int +0.13% also over the ±0.1%
    per-row budget (geomean −0.132%). The contract transfer is 0.09% of
    `wide_contract`; what is left on exit_pressure is region topology
    rebuilds (TODO.md, about half its instructions), which sibling
    roots multiply. Closes with that TODO.
  - [x] Part 2, tier 1a refusing before the body (2026-12-11):
    `driveChain`'s candidates and call B check the entry contract after
    seeding and flushing; the walk flushes once and continues past a
    refusal; a flushed walk with no candidate left returns the post-loop
    result (§6.15 link contract part 2 "As built"). Board +0.015%
    against part 1b, process-spawn rows only.
  - [x] Part 3, glue split by type (2026-12-11): one `findGlue` lookup
    checks pops, ancestor validity and (typed, at the coherent sites)
    the entry contract. A float state at an int glue's call site records
    a float sibling (§6.15 link contract part 3 "As built"). Board
    −0.034% against part 2.
  - [x] Part 4, native glue chains type misses (2026-12-11): the glue
    wall checks the entry contract after the caller-pin walk and routes
    a miss to `glue_caller_next`; the motion permission's universal part
    declines first (§6.15 link contract part 4 "As built"). Board
    −0.061% against part 3, −0.186% against 8bdb6fe. Round 16
    correction: the wall reports a motion decline itself
    (`glue_motion_held`); board −0.010% against part 4 as first built.
  - [x] Part 5, the hop top trusts a recorded root (2026-12-11):
    `linkRecordedRoot`, no contract read at the hop top when the link's
    close validated a live root (§6.15 link contract item 5 "As
    built"). exit_pressure −0.32%. Budget measured: board −0.132%
    against 8bdb6fe; `bench/wide_contract.lua` added.
- [ ] **Phase 8 — one-shot traces commit (§6.16).** Head and
  continuation traces take the committed contract with every exit
  merged (entry-coherent), and keep the sibling walk, wants and
  handoff. Design proposed 2026-12-12, revised after round 19 and its
  second pass (Claude only; Codex was at capacity).
  Revised after review round 19: a one-shot trace's exits are all
  entry-coherent, so they all merge and the doc 44 machine stays (R1–R7).
  - Increment 1 (R1–R4) landed 2026-12-13 (Done). Claude and Codex
    reviewed it (§12 round 20 and its confirmation; both CHANGES
    REQUESTED, fixed, the second time for recorder bugs that predate
    §6.16; four confirmation passes, the last with Claude approving
    and Codex finding three more in the globals routing, fixed; a
    fifth with no wrong result and one coverage regression, fixed; a
    sixth with Codex approving and Claude finding that a restore of
    permuted slab-resident slots lost values, natively and in the
    exit adapter, fixed; a seventh, Claude only, approving that and
    finding five older faults around link peels, close-time guards,
    the ledger replay and the precise materializer, fixed; an eighth,
    both reviewers, replacing the link peel's rewind by a re-record
    and, after five confirmations, both approving, 2026-12-14).
  - Increment 2 (item 5, loop-anchored `.terminal` tails) landed
    2026-12-14 (Done; §12 round 21, both reviewers approve).
  - [ ] Serving a one-shot own-record exit (item 4, R6): behind Phase 9,
    before Phase 10. Now Phase 10's first increment, 10a.
- [ ] **Defer — the merge lift** (after P3, measured alone): merging
  the pre-effect exits of an effect loop, by instruction index.
  Measured 2026-12-21, before any code: the precise-resume probes
  now print `loop=` and `pre=` (no state effect and no string
  allocation before the exit, `exitIsMergeCandidate`), and across the
  72 board programs under `--jit-native` an effect loop resumes from
  such an exit at most 146 times a run (lua54; tbl_ops 58, str_sort
  21, co_garbage 7, pairs_hash and sort_cmp 5, none elsewhere; the
  one-shot population is binary-trees' 225 non-branch exits). A few
  hundred restores a run turned into anchor exits cannot show on the
  board, against a new merge rule and the anchor-entry consumers it
  opens, so it is deferred as the three Phase 4 items were (Bart,
  2026-12-10). Re-measured when Phase 10 makes every recording keep
  effects in order, which is when effect loops become common.
- [ ] **Phase 9 — frames.** Per-exit frame deltas (pops and pushes),
  restore through the dispatcher, call sequence, multret top, coroutines
  (§6.12). Plan: §6.18 (drafted 2026-12-21, revised after review round 29;
  design rounds closed under Rule Z-9).
  - [x] F1 — records in inlined frames (`exit_frames` as tier 0's push
    images, the frame stack captured at `exitBoundary`, slots under the
    collector's rule, `exit_closures`, `Vm.pushExitFrames` reached from
    every consumer, fresh call seqs), census group A. Landed 2026-12-22
    (8158553, cc8f7a7, 42f7ee3). As built, against §6.18: a record's
    extent is derived from its leaf frame (base + register count) and not
    stored; a frame carries its proto's id and a borrowed proto pointer
    that is not serialized; the closures an exit pushes travel in an
    executor-independent `ExitClosures` until the VM push.
    Measuring it on ray found three more bugs, all older than F1:
    - A loop trace closed at its anchor pc inside an inlined recursive
      call of its own function, so a function whose loop body calls
      itself hung in every traced mode. The close now needs inline depth
      0, LuaJIT's `framedepth + retdepth == 0` (`atAnchor`; 5e77594).
    - A frame-link request whose awaited entry never came pinned every
      later dispatch to the full path. It is now met by that entry or
      dropped (`dropUnmetFrameArms`; 5e77594; ray -28.2%).
    - `href` was no side exit, though native leaves at it when a table
      of another shape comes by (LuaJIT's `HREFK` is a guard). Nothing
      could attach there, so each trip of another shape walked every
      sibling at the anchor and struck it until it was gated
      (`isSideExitInstr`; ray -40.3%, no other row moved).
    Board board-r52.tsv vs board-r50.tsv (before F1): see §12 "Phase 9
    F1, as measured".
  - [x] F1 leftovers, tests: the protected, metamethod and chain-consumer
    cases of §6.18 "Tests" (85b3122, 479abe6, ba04a7c, a036485, 49819f0,
    `interp_exit_side_test.zig`). All seven mutations are caught. Dropping
    the region publish used to survive a dispatcher reload; with the Safe
    check it now fails in `pushInlinedFrames` on the nested-callee test.
  - [x] F2 — glue records: pops then pushes, the `.link` motion on the
    same funnel, census group B. §6.18 G1–G7, including leaf continuations.
    - [x] Pass the restore descriptor index in the native exit stub
      (8b091f2c).
    - [x] Records, motion and continuations on both tiers, wire v13
      (dfd787e9). Written and tested by @gentle-magpie; mutation witnesses,
      coverage and instruction gates: §6.18 "As built: F2" and §12 Round 35.
    - [x] The one review of the built change (Rule Z-9; `a7b5ec53`,
      `6f68b99b`, `241f5c01`, `c3a4df2b`, §12 Round 35).
  - [x] F4a — side traces that start inside inlined frames, plain calls
    (§6.19), landed 2026-12-22. Replaces "decided by the board after F1":
    array3d at its default size ran 125.6 G instructions after F1 because
    a hot exit in a callee resumed in tier 0 every lap; it now runs
    18.29 G, 99.9% of its laps native. What differs from the plan, and the
    budget line it misses: §6.19 "As built". New board row `lane_widen`.
    Reviewed as built on 2026-12-23 (§12 Round 31).
  - [x] F4b — the same for protected and metamethod frames, landed
    2026-12-23 (§6.19 "F4b, worked out" and "As built: F4b"). New board row
    `handler_branches`.
  - [x] F4b's implementation review and its board against F3's
    (board-f3.tsv), 2026-12-24: §12 Round 34.
  - [ ] **array3d 300 back to its level before F1** (4.04 G instructions;
    18.29 G after F4a, 678 a lap). After the grid's lane widens, every lap
    takes the root's framed exit, so it pays about 279 instructions of
    root prologue (nine cell seeds, two upvalue seeds, the entry checks),
    about 145 of root prefix up to the lane guard, and about 254 in the
    adapter, the framed child and its link back. LuaJIT's side traces have
    the same shape, with a far shorter prologue. No planned step removes
    it. The general idea is in TODO.md: retire and re-record a root whose
    own loop never closes because an attached child takes every lap.
    Measured again 2026-12-24: 18.29 G is the fill loop alone, the whole
    program is 21.35 G. Phase 10 does not change it (§7.6).
  - [ ] Share liveness and restore-row work between exits that use one
    record, instead of repeating it per exit. It is what remains of nbody's
    +6.3% once Phase 10 ends the exit-side store walks (§12 "Phase 9 F1, as
    measured"). Measured by compile instructions on nbody at N=500 and on
    ray. Moved to Phase 10, increment 10g.
  - [ ] Framed recordings that still give up: one that reaches a nested
    traced generic `for` in a deeper inlined frame, one that goes past the
    root frame's `ret`, and one that writes an inlined callee's upvalue
    abort `cross_frame` (ray's remaining framed give-ups are the first
    two). Entry seeds of kind `upvalue_cell` have no inline form, so such
    a child is seeded by the C callout.
  - [ ] Defer — the one-shot own-record exits (Phase 8 bullet, item 4).
    Moved to Phase 10, increment 10a.
  - Census (2026-12-21, `commit-census:` probe at finalize, `--jit-debug`,
    the first refusing exit of each ordinary recording that does not
    commit, 72 board programs under `--jit-native`): (A) an exit inside
    an inlined frame, depth 1, with no record (§6.12: the recorder takes
    none there): about 25 trace kinds across call_small_fn,
    call_two_shapes, globals_script, nbody, ray (`uvload`,
    `guard_uvslot`), the four scimark `checksum`s, spectral-norm,
    records_script and the metamethod rows (`href` in an `__index`
    callee: meta_close_reused, meta_fields, meta_ops, meta_proxy,
    tostring_meta); (B) glue traces, a shape refusal: 13 kinds
    (globals_script, loop_ring, loop_ring_16, scimark-fft, records_script,
    the three resident rows, str_concat_grow); (C) `multret_consumer`
    after a `guard_builtin`: records_script `tags`, str_manip. Four exits
    first read as depth 0 were non-guard exit sites, which carry no
    provenance; the probe now reads the frame from the exit's program
    point (`in_anchor=`): `le` (array3d), `ne` (meta_ops) and `mul`
    (meta_calls) ran in an inlined callee and belong to (A). The one
    anchor-frame exit with no record is str_gmatch's sunk `sgm_setpos`:
    a sunk store is emitted at finalize with no record, so it is Phase
    10's (stores stay in bytecode order and take their bytecode's
    record), not this phase's.
  - [x] The capacity check at an inlined call (2026-12-21, §6.12 "As
    built: the capacity check"). A bug older than doc 89: an inlined
    call pushed no frame and checked neither tier 0's depth wall nor
    its slab wall, so native and tier 1a completed iterations where
    tier 0 raised a stack overflow. A new operand-free guard
    `guard_room` before each inlined push checks both on both tiers.
    Tests: "an inlined call two frames deep raises tier 0's stack
    overflow at the depth tier 0 does" and "an inlined call past the
    register slab's end raises tier 0's stack overflow where tier 0
    does" (interp_trace_test.zig). Each fails when either check is
    removed from either tier. Board board-r48.tsv vs board-r47.tsv:
    instruction geomean -0.231%. The worst rows are loop_ring_16
    +0.84%, euler14-bit and tostring_meta +0.58% (the hoisted guard
    and the per-episode room computation). Round 28 (§12) added tests
    per push site and found an older id divergence on the inlined
    `tostring()` handler, fixed by making that call a host barrier
    (test: "tostring() of a table with a Lua __tostring keeps tier 0's
    object ids").
  - [ ] **`tostring()` with a Lua `__tostring` inlines again.** A host
    barrier since round 28 (Bart, 2026-12-21): tostring_meta runs at
    tier-0 speed, +16,348% instructions against its native trace. It
    returns when a precise trace can inline the handler and mint the
    `.tostring` activation's closure in the trace (this phase's frames
    in precise traces), or if tier 0 stops making a closure per
    activation (declined for now, 2026-12-21). A nearer partial step
    (round 28's second confirmation, Claude): a recorded builtin that
    declines could end the trace at the call (`mayEndAtHostCall`, a
    `.call_interp` stitch) instead of aborting, so the loop around it
    stays traced while tier 0 makes the call; that would also cover
    `table.sort` with a comparator and `gsub` with a function (TODO.md).
    Moved to Phase 10, increment 10e.
- [ ] **Phase 9, what is left** (checked 2026-12-24). Every ticked piece is
  in the tree. Of the five open bullets above, three moved to Phase 10
  (per-record liveness, one-shot exits, `tostring()`). Two stay: array3d at
  300, and the framed recordings that abort `cross_frame`. Neither blocks
  Phase 10.
- [ ] **Phase 10 — inline stores and `lj_opt_mem`.** §7; plan in
  §7.1–§7.8, pre-implementation review owed (Rule Z-9).
  - [ ] 10a — one-shot traces restore records after an effect, then serve
    those exits (R6, round 19 findings A–H).
  - [ ] 10b — the memory pass in `tropt`: one effect table, the alias
    rules, and every trace shape admitted.
  - [ ] 10c — stores in bytecode order, one cell class per commit; the
    committed-exits switch goes; dead stores.
  - [ ] 10d — delete exit-side store application.
  - [ ] 10e — one kind of recording: lift each `inline_effects` limit, then
    delete the precise mode.
  - [ ] 10f — globals are hash values on `_G`.
  - [ ] 10g — the merge lift re-measured, per-record liveness work shared,
    the adversarial bench, the phase's board.
- [ ] **Phase 11 — delete entry replay.** `entry_replay` and `precise`
  leave `DeoptMode` (the enum goes; `precise` left in §6.17 P2), `deopt_exit` goes, the switch goes,
  doc 02's exit contract is reworded. From §6.16 item 6: sibling handoff
  and head siblings are deleted here, once no entry-replay trace is
  left to use them, and the question of what serves a merged one-shot
  exit (a same-anchor arm, or no merge) is settled then by measurement.
- [ ] **Defer — register inheritance.** LuaJIT's `asm_head_side`: a side
  trace imports the parent's registers and the patched guard skips
  restore. Until then doc 56 adapters stay the native link path (D2). It
  gets its own design doc.
- [ ] **Question B1 — generic restore cost on hot unlinked exits.** §9.
  Phase 2 measured it (callgrind, exact counts): `restoreExit` costs
  ~1,280 instructions per firing on `exit_pressure`'s 64-row exits
  (~20 per row, plus ~45 for the trampoline), 0.05% of that run. The
  inline `deopt_exit` it replaces writes ~2 words per carried home but
  makes tier-0 replay the partial iteration. No row's switch-on
  regression comes from restore cost (all are linking, D6), so the
  verdict on a compiled restore waits for the board after Phase 4.
- [ ] **Question B2 — exit-liveness register pressure.** §9.
- [ ] **Question B3 — alias rules Phase 10 needs.** §9. Answered on paper in
  §7.3; ticked when 10c's board confirms it.

## 1. Why this exists

Every ordinary mahina loop trace uses the **entry replay** contract. A
failing guard writes the loop-carried slot homes back with the values
they had at the top of the iteration, and tier-0 resumes at the trace's
anchor and runs the whole iteration again
(`nativegen.zig` `deopt_exit`, ~line 3491; doc 02). It is simple and it
made the early JIT sound, but three costs come from it and they no
longer pay:

1. **Carried slots can never be updated in place.** The iteration-start
   value must survive until the last exit. Every `while`/`for` trace tests
   at the bottom, so the last exit is the loop test itself, and win-2
   (`nativegen_alloc.zig` ~1694–1718, condition (1)) never fires on a
   real loop. Every carried slot pays a back-edge copy, and its new value
   lives in a second register across the test (TODO.md "in-place carried
   updates vs the bottom loop test", 2026-12-09). On pi_leibniz that is
   three copies per iteration.
2. **Stores are sunk.** Replay must be idempotent, so a store that follows
   a heap read is moved below every guard (`pending_stores`,
   trace_recorder.zig ~975; appended by trace_finalize.zig ~149). The
   recorder needs its own forwarding (`forwardPendingArrayLoad`,
   `forwardHashLoadRef`) and aborts shapes it cannot defer (the C1
   `.store_after_load`/`.needs_precise` aborts). Store operands stay live
   to the trace end.
3. **A second exit model grew on top.** Doc 45 (precise, `new_table`
   anchors) and doc 56 (exit snapshots and native adapters for hot exits)
   both restore state at the exit's own pc, because replay cannot express
   what they need. Each has its own fallbacks to replay, and the
   accounting has to know which contract every row used. About 35
   mechanisms (§3.2) exist to bridge the two.

LuaJIT has one model: every exit restores the guest state at its own
resume pc from its snapshot and carries on from there. Nothing is ever
replayed. This doc is the contract for moving mahina to that model and
deleting entry replay.

## 2. How LuaJIT does it

All references are to `~/Projects/LuaJIT/src/`.

### 2.1 Snapshots name the state at the resume pc

- Each guard has a snapshot: slot → IR ref, plus the pc to resume at.
  `rec_comp_fixup` (`lj_record.c:2205`) retargets a comparison's snapshot
  to the branch *not* taken, so an exit resumes exactly where the
  interpreter would have gone.
- `rec_for` (`lj_record.c:520`) emits `idx + step`, then the snapshot at
  the post-loop pc, then the compare guard. The bottom exit's snapshot
  names the *new* index. Nothing needs the old one after the add.

### 2.2 Restore is generic

- `asm_exitstub_gen` (`lj_asm_x86.h:9`) emits groups of tiny stubs:
  `push exitno; jmp` into a common handler. The handler (`->vm_exit_handler`,
  `vm_x64.dasc`) saves every GPR and XMM into an `ExitState` and calls
  `lj_trace_exit`.
- `lj_snap_restore` (`lj_snap.c:940`) walks the snapshot: each entry is a
  constant, a register (read from `ExitState`) or a spill slot. It writes
  the Lua stack, rebuilds frames, materialises sunk allocations, and
  returns the pc to resume at.
- `asm_snap_alloc` (`lj_asm.c:1014`) makes every snapshot ref a weak
  reference: it keeps a register or a spill slot until the snapshot's
  guard, and no longer.
- Register renames after a snapshot are recorded per snapshot
  (`ra_rename`, `lj_asm.c:734`; `IR_RENAME`; `snap_renamefilter` in
  `lj_snap.c`), so the restorer reads the right register. This exists
  because LuaJIT assembles backwards; mahina's forward linear scan gives
  each ref one location over its live range and needs no renames (§6.3).

### 2.3 Hot exits skip restore

`lj_asm_patchexit` (`lj_asm_x86.h:3127`) rewrites the guard's `jcc` to
jump straight into the side trace. `asm_head_side` (`lj_asm.c:1941`)
makes the side trace read the parent's registers and spill slots
directly. A hot edge never runs `lj_snap_restore`.

### 2.4 Loop-carried values are updated in place by allocation

`lj_opt_loop.c` copy-substitutes the body into a pre-roll plus loop and
emits PHIs below it (`loop_emit_phi`, line 104). `asm_phi`
(`lj_asm.c:1647`) gives the PHI's right ref a register r and hints the
left ref to r, so the update lands in the carried register by
construction. A mismatch is fixed by `asm_phi_shuffle` (line 1491) and
`asm_phi_break`; `asm_loop` (line 1686) ties it together. Because exits
restore from snapshots, no exit needs the old value once the new one
exists: the copy disappears.

### 2.5 Stores are where the bytecode puts them

There is no store sinking for replay (LuaJIT's `lj_opt_sink` sinks
*allocations*, a different thing). `lj_opt_mem.c` does alias analysis
(`aa_table`, `aa_ahref`: NO/MAY/MUST), store-to-load and load-to-load
forwarding, and dead-store elimination that refuses to cross a guard
(line ~352), because an exit can observe the heap.

## 3. mahina today

### 3.1 Exit paths

- **`deopt_exit`** (default): `emitCarriedHomesFlush`
  (`nativegen_emit.zig:3704`) → `boundary.carriedWrites`, a `.deopt`
  ledger row, jump to the exit target; the dispatcher resumes at the
  anchor (`interp.zig` ~8946).
- **Doc 45 precise** (`DeoptMode.precise`, `trace_snapshot.zig:44`):
  compile-time flush code per snapshot (`emitPreciseSnapshotFlush`,
  `nativegen.zig:842`) with a store budget; over budget the trace is not
  compiled natively.
- **Doc 56 adapters** (`nativegen_adapter.zig`): built at runtime when an
  attachable exit attaches to a child. They apply sunk stores of earlier
  bytecodes (`appliesAtExit`, `trace_exit_attach.zig:266`), write carried
  homes and snapshot slots, write an `.exit_side` ledger row and jump
  straight to the child's `ordinary_entry` (Phase 5 direct jump).
  Tier-1a has the same contract in `materializeExitSide`
  (`irinterp.zig:203`).
- **Loop done** (`emitLinkedLoopDoneSnapshot`, `nativegen_emit.zig:3664`):
  the numeric-`for` bottom exit's mode-1 stub.

### 3.2 What depends on entry replay

The research round listed about 35 mechanisms. Grouped by what happens
to them:

- **Deleted:** the C1 sunk-store rationale and its aborts; prime-side and
  replay-side; head siblings and `force_ordinary`; sibling handoff
  (doc 17 Part S); M1; the `.ordinary_header` walk; the legacy
  `noteTakenExit` route; precise as a separate mode; the
  `rbx == entry_rbx` skip.
- **Adapted:** exit location and liveness (all exits); the composite
  bridge (P = loop header becomes ordinary linking); the dispatcher
  sibling trial; loop-done and continuation; accounting (partial-commit
  semantics; `accountLegacyThrash` needs a new rule); peeled traces;
  tier-1a exits; snapshot serialization; `guard_gc` placement;
  host-call snapshots.
- **Unaffected:** interrupt poll, keyframes, `.link`/`.terminal`,
  coroutines.

### 3.3 Census

`--jit-stats` "exit attach:" over the 64 bench programs: 3152 exits
attachable today. Refused: `trace_shape` 2038 (precise, peeled or
non-loop anchor; ray 1189, globals_script 395, array3d 92,
binary-trees 62, fft 59, sparse 59, meta_fields 58, records_script 37),
`resume_header` 299, `loop_done` 224, `resume_mismatch` 9,
`no_back_edge` 3, `multret_consumer` 2. Every refusal is a shape a phase
below converts.

## 4. Goals

- Every exit of every trace resumes at its own pc with the guest state
  tier-0 would have there, or raises the error tier-0 would raise. No
  exit re-runs bytecode.
- Loop-carried values are updated in place; a back-edge copy remains only
  where a snapshot genuinely needs the old value.
- Stores stay in bytecode order; `tropt` forwards and eliminates through
  alias analysis instead of the recorder deferring.
- One exit model, one ledger meaning for an exit row, one accounting
  rule.
- Determinism unchanged: every tiering decision stays a pure function of
  deterministic counters; every mode's hashgate digests stay identical
  (no phase changes program output).

## 5. Non-goals

- Register inheritance on side-trace entry (deferred, D2).
- New side-trace policy. Which exits get children stays doc 56's.
- Allocation sinking (`lj_opt_sink`). Separate design if wanted.

## 6. Design

### 6.1 Per-trace conversion

`DeoptMode` gains `committed`. Finalize gives a trace `committed` when
the switch is on and **every** exit passes `commitEligible`; otherwise
the trace keeps `entry_replay` (or `precise`) unchanged. A trace never
mixes contracts, so the dispatcher, ledger and accounting each look at
one mode per trace (D4).

"Every exit" needs one definition. `exitSites(code)` enumerates every
instruction that can leave the trace: the side-exit instructions
(`isSideExitInstr`, trace_ir.zig ~1304) **and** every helper or
arithmetic failure exit. A Phase 1 test asserts that nativegen emits
exactly one exit stub per site it lists, so the two cannot drift.

`commitEligible(code, gi)` is one predicate in `trace_exit_attach.zig`,
built from the attachability rules that are about *state* (the exit can
be restored exactly), not those about *side-trace policy* (whether a
child is worth recording). It holds when:

- the exit has a snapshot (no fail-soft drop, §6.6);
- every deferred effect ordered before the exit is one restore can apply:
  `appliesAtExit` covers its kind, and its operands are ready at the exit
  (today's `store_unordered`/`store_kind`/`store_operand` rules,
  trace_exit_attach.zig ~498). A deferred kind it does not cover, such as
  `sgm_setpos` (trace_recorder.zig ~7291, not a `flush_store`), makes the
  trace ineligible until that kind gets a restore leaf or Phase 10
  removes deferral;
- no effect of the same bytecode ran before the guard (until Phase 5);
- the exit is not a multret consumer's (`multret_consumer`,
  trace_exit_attach.zig ~368; until Phase 9 restores the top);
- the trace is not peeled (until Phase 6), not a head/continuation or
  host-call trace (until Phase 8), and has no inlined or glue frame live
  at the exit (until Phase 9).

Each phase widens `commitEligible`; Phase 11 deletes it, because by then
it is always true. The census (§3.3) is rerun at each phase as
"committed traces / all traces".

### 6.2 Generic restore (D2)

- **Exit tail.** Each exit's stub runs `emitAbiRestore` (the body may
  have evicted `rdi`/`rsi`/`rdx` into `abi_cell` spill slots,
  nativegen_alloc.zig ~480; nativegen_emit.zig ~720), stores the exit
  number into `NativeResult.exit_instr` as today, and jumps to a
  per-trace tail that loads the trace's `ExitRestoreDesc` pointer and
  jumps to one per-VM trampoline in `nativegen_mcode.zig`, beside
  `ensureTrampoline`. The identity is needed because a fused burst chains
  traces without returning to Zig, and `final_trace_id` is only stamped
  in `emitReturn`. `ExitRestoreDesc` (trace id, exit location map,
  snapshot rows, frame size) is heap-allocated and owned by the
  `CompiledTrace` like `slots` and `exit_side_cells`, and freed in its
  `deinit`, because `compileImpl` returns `CompiledTrace` by value
  (nativegen.zig ~621) and no address inside it is stable at emit time.
  A helper-failure exit's status lives in `rcx` (the precise stubs
  publish it today, nativegen.zig ~3293); the tail stores it into
  `NativeResult` before anything clobbers `rcx`.
- **Trampoline.** Pushes the allocatable GPRs and XMMs onto the stack
  (LuaJIT's `ExitState` layout in `vm_x64.dasc`), which clobbers nothing,
  is re-entrant, and leaves the body's spill area at a fixed offset. It
  calls `restoreExit`, pops the saved state and jumps to `shared_exit`.
  `restoreExit` stamps `final_trace_id` and `completed` (from the saved
  `rbx`) itself.
- **`restoreExit`** lives in nativegen, obeys
  `tools/check-jit-boundaries.py`, and takes only `tags`, `payloads`,
  `*NativeResult`, `*const ExitRestoreDesc`, `*const ExitRegs` and the
  spill base. No allocation per
  firing. It writes the state at P by the order rule (§6.4), applies the
  sunk stores `appliesAtExit` selects (until Phase 10), writes the ledger
  row, and returns an outcome: `resume(P)`, `coherent(P)` or `raise`
  (§6.9), or `needs_vm(P)` (frames, §6.12) for the dispatcher to finish.
  Cost is O(snapshot entries + applicable stores); every location is
  resolved at compile time, so nothing scans IR at exit.
- **Linked exits.** An exit with a native child keeps doc 56's adapter
  and direct jump. Restore is the unlinked path. There is no third tier
  for hot unlinked exits unless B1 shows one is needed.

### 6.3 Liveness and the location map

Every snapshot ref stays live to its guard, like `asm_snap_alloc`:
`extendExitSideLiveness` (nativegen_alloc.zig ~731) covers every exit of
a committed trace. It also extends, for every exit `gi` and every carried
slot that is live at the exit's P and that `gi`'s snapshot does not name,
that slot's entry-load ref to `gi` (to `gi + 1` when `gi` is itself the
producer that would overwrite the home, i.e. an exiting op such as
`int_of_float` or a typed load). This is what makes §6.4 step 2 sound: an
exit that still needs the old value keeps it alive, so win-2's condition
(2) refuses any coalescing that would destroy it. mahina's allocator is a
forward linear scan, so each
ref has one location over `[def, last_use]`, and the location map reads
it from there. Nothing is pinned past the last snapshot that needs it,
and no rename table is needed. If B2 shows pressure, the lever is
spilling refs that only snapshots read (or splitting their ranges), not
LuaJIT's renames. The extension costs O(exits × (snapshot + stores)) at
compile time and is part of the Phase 0 compile-time baseline.

### 6.4 Restore order

Restore writes each slot of the window at most once:

1. Slots the exit snapshot names get their snapshot ref.
2. A carried slot that is live at P and that the snapshot does not name
   still has its guest value from the top of this iteration (no bytecode
   before the exit assigned it). It is written from its entry-load ref,
   which §6.3 keeps live at that exit. It does not matter where
   the value is produced: in `local t = i + 1; if c then break end; i = t` the add
   runs before the guard, but `i`'s load stays live to the guard, so the
   add cannot take `i`'s home there. A producer that CSE merged with an
   earlier one is covered the same way.
3. Slots dead at P are not written, under doc 61's contract and only
   there: the proto is `maskable` and the slot is not live-in at P
   (`proto.reg_live`). On a proto that is not maskable the GC scans every
   register of the frame and captured registers count as live
   everywhere (bc_liveness.zig ~21), so every slot is live and steps 1–2
   cover it. Doc 56 snapshots already apply this rule when they omit
   changed-but-dead slots (trace_recorder.zig ~1708–1719).
4. Nothing else is written; the slab already holds it.

**The `for` visible variable.** Under `for_alias` (trace_recorder.zig
~1760–1774; nativegen_alloc.zig ~1028) `R[a+3]` is an input aliasing
`R[a]`'s load and the back-edge never writes it, which saves a store per
iteration on every `for` loop; it stays that way.

- An exit before the increment flushes `R[a+3]` from `R[a]`'s entry-load
  ref (`flushSource`, nativegen_exitloc.zig ~95). That ref is live there
  under §6.3, because `R[a]` has not been assigned yet.
- The loop-exit snapshot names `R[a]` (`rnext`, as tier-0 leaves it) and
  `R[a+3]` (the old index) unless step 3 lets it drop them: the proto is
  maskable and the slot is not live-in after the loop. That is the same
  gate `loopDoneFlushSupported` uses today (trace_code.zig ~956–975).
  When it holds, the snapshot names none of `R[a..a+3]`, which is
  LuaJIT's `J->maxslot = ra` (`lj_record.c` ~571).
- The body-polarity exit's snapshot names `R[a]` and `R[a+3]`, both from
  `rnext`.

So where the loop-exit slots are dead, the old index is never needed
past the increment and `R[a]` is updated in place. Where `R[a+3]` is
live after the loop (or the proto is not maskable), the old index stays
live to the loop test and that one copy remains: it is the value tier-0
leaves there.

Doc 56 adapters (nativegen_adapter.zig ~277) change from "all carried
homes, then the snapshot" to this order in Phase 2, so an adapter no
longer refuses (`.not_held`) after a coalesced update.

### 6.5 In-place carried updates

On a committed trace win-2's condition (1) goes; only condition (2), "is
the old value still live", remains, and liveness includes snapshot uses
(§6.3). Phase 3 generalises win-2 from "the update op reuses the home" to
LuaJIT's PHI hint: the producer of a carried slot's back-edge value is
allocated into the home where possible, and a shuffle in the
`asm_phi_shuffle` shape fixes the rest. Because Phase 1 already commits
loop-test exits, every eligible `for` and `while` loop trace qualifies
from Phase 3 on.

### 6.6 Snapshots for every exit, loop tests included

- **Per-exit snapshots.** Today an exit finds its snapshot by bytecode
  ordinal, one per bytecode (`exit_snap_by_ord`, trace_code.zig ~672–679).
  One bytecode can need two states (the numeric `for` below needs the old
  index before the increment and the new one after), so a committed
  trace's exit names its snapshot itself, through the `IrInstr.snap`
  index doc 45 already uses (one-based into the trace's snapshots). The
  ordinal lookup stays only as the way the recorder picks the default
  snapshot. Serialization carries `snap` (§6.10).
- **The optimizer and snapshots.** `tropt` roots and remaps snapshots
  through `snap` for every exit site (not only `isSideExitInstr`, and not
  through `by_ord`, tropt.zig ~594–604, ~1227–1240), and tracks the
  `(slots_begin, slots_len)` spans it has remapped, since shared vectors
  are no longer only consecutive ordinal runs. A guard CSE merges keeps
  the earlier guard's snapshot. A guard LICM hoists into the preheader
  (tropt.zig ~616, ~1142–1145) runs before any of the body, so its body
  snapshot would name refs that have not run yet (validation rejects
  them, trace_snapshot.zig ~380). A hoisted exit therefore gets the
  entry-state snapshot instead: resume at the anchor pc with `work = 0`.
  That is exact, because nothing of the iteration has run. The same
  holds for a prologue exit.
  Today `snap != 0` means "precise exit" everywhere (trace_code.zig
  ~670); Phase 1 changes those checks to read the trace's `deopt_mode`,
  the first step of Phase 8's unification.
- The fail-soft drops close. The `inline_depth`/`exit_snap_exhausted`/glue
  early return (trace_recorder.zig ~1625) and finalize's OOM and
  validation drops (trace_finalize.zig ~492–515) make the trace
  ineligible instead of leaving an exit without a snapshot. Ineligible
  keeps the old contract until Phase 11, when they become recording
  aborts with their own reason.
- **Numeric `for`.** Today's bytecode-boundary snapshot precedes the
  increment and `rnext` comes later (trace_recorder.zig ~5544). The
  committed contract has three exits, each specified against tier-0's
  `forloop` semantics:
  - the overflow/limit precondition before the increment resumes at the
    `forloop` bytecode with the old index (nothing of it ran, so tier-0
    re-executing it is exact);
  - the loop-exit polarity (the test fails, the loop ends) resumes after
    the loop with the index as tier-0 leaves it;
  - the opposite recorded polarity (trace_recorder.zig ~5575: the trace
    recorded the exit path and the guard fails into the body) resumes at
    the body with both the index and the visible variable updated, the
    way LuaJIT moves the snapshot pc around the guard (`lj_record.c`
    ~566).

  Each of the three exits names its own snapshot, and unrolled copies
  get their own set per copy.
- **`while`.** The test exit resumes at the branch not taken
  (`rec_comp_fixup`).
- `resume_header` and `loop_test_copy` exits resume at their own pc;
  when P is the loop header they link to the root.

**Follow-up (Phase 4a, D7): merged snapshots.** The per-exit snapshot
above was written as if every LuaJIT guard had a snapshot at its own
bytecode. It does not. `lj_record.c` takes a new snapshot only when
`needsnap` is set (after a store or an effectful call, `lj_record.c`
~585, ~711, ~1861, ~2220) and at a comparison's retarget and `FORL`
(~574, ~2201). `lj_snap_add` (`lj_snap.c` ~181) merges a snapshot with
no guard since the last one, so a guard recorded before the iteration's
first effect exits to the loop snapshot, and the interpreter re-executes
the pure bytecodes since. Re-executing them from the iteration-start
state is exact, so such an exit stays anchor-coherent: the sibling trial
and sibling handoff stay sound for it, and a trace whose first-iteration
guard fails on every entry hands off to the sibling that fits (doc 47's
fill-then-reuse) instead of resuming mid-iteration each time. Finalize
therefore merges every exit of a committed trace before the iteration's
first snapshot point into the iteration start (`snap = 0`, `work = 0`,
the entry-replay exit until Phase 11 turns it into the entry record's
restore). Points are effects (sunk stores by ordinal), exits with a
`post` record, and, beyond LuaJIT, the producer of a carried slot's next
value. LuaJIT pays a copy there (its loop snapshot names the PHI's old
ref, so `asm_phi` cannot land the update in place); keeping such an exit
on its own record at `P` is just as exact and keeps §6.5's in-place
update. The ordinal records (`exit_snap_by_ord`) are untouched, so doc
56's adapters still resume at `P`.

### 6.7 Ledger and accounting

- A committed exit writes an exit row with its resume pc. The
  `.exit_side` consumers today assume the exit is attachable and
  `.wanted`/`.attached` (interp.zig ~7744 asserts `materializes()`;
  trace_chain.zig ~2195 panics otherwise). Phase 1 defines a committed
  row for every exit of a committed trace and updates the direct,
  chained, burst and silent consumers together. Ledger replay resumes a
  committed row at its pc.
- **Coherence is not progress.** Finalize gives every exit a `work`
  number: how many bytecodes of the current iteration its restore
  commits. It counts the bytecodes before the guard's, plus the guard's
  own bytecode when the exit resumes after it (a post-effect snapshot,
  the body-polarity `for` exit). P alone cannot tell this: a body-polarity
  `for` exit resumes at the loop header having committed a whole body. A
  row's progress is `completed` iterations and the exit's `work`. Zero of
  both (a top-of-iteration `guard_gc` or type guard on the first
  iteration) is zero progress and strikes, as a `.gave_up` exit does
  today, so a trace that always exits there retires instead of
  turnstiling. `accountLegacyThrash`'s replay rule becomes this rule, and
  `done = completed + 1` (interp.zig ~7748) is not used for committed
  rows.

  Follow-up, Phase 7 (D8): `guard_gc` stays before the first allocation
  rather than at the iteration top, so its exit can carry work. A budget
  exit is still never progress, wherever it sits
  (`committedExitWorked`), so the `gc_stress` turnstile retires as this
  rule intends.

### 6.8 Same-bytecode effects (Phase 5)

An exit after an effect of its own bytecode cannot resume at that
bytecode (the effect would run twice). Each `own_effect` site
(trace_exit_attach.zig ~78, ~226) is converted one of two ways:

- **Guards first.** LuaJIT's invariant: every guard of a bytecode
  precedes its effect. Where the guard checks a precondition, the
  recorder emits it before the effect.
- **Post-effect snapshot.** Where the guard checks the effect's result,
  the exit resumes at the next bytecode with a snapshot taken after the
  effect, which describes the bytecode's full result.

The inventory of sites, with the choice per site, is Phase 5's first
deliverable; no site keeps replay.

### 6.9 Errors (Phase 2) and coherent snapshots (Phase 8)

- **Raise (Phase 2).** Any trace that converts can hold an allocating
  helper, so the raise outcome lands with native restore; until then an
  ordinary trace discards the failure and tier-0's replay raises it
  (irinterp.zig ~221). A helper that fails (`tnew`, `tset`, `tinsert`, `call_host`,
  string OOM via `strFailure`, irinterp.zig ~221) restores the state at
  its bytecode and raises there, without retry or tiering receipts, as
  `.precise_error` does today (trace_exec.zig ~58; interp.zig
  ~8412–8440). `restoreExit` returns `raise`.
- **Coherent (Phase 8).** After a host call the slab is already the truth
  (`Snapshot.coherent`, trace_snapshot.zig ~62): restore writes nothing
  and returns `coherent(P)`. A callback that mutates the window and then
  errors is a test case.

### 6.10 Serialization (Phase 1)

The trace schema gains `deopt_mode`, snapshots and exit snapshots, and
the doc 45 D8 refusal (traceser.zig ~101) goes, because precise traces
round-trip too. `record_exec_log` stops suppressing precise traces.
`execlog.zig` and `viz/` are checked for any assumption that an `.exit`
event resumes at the anchor. A round-trip test preserves the mode, every
resume pc and every snapshot ref.

### 6.11 Parity

One test table runs `restoreExit`, the doc 56 adapter builder and
tier-1a's `materializeExitSide` on the same exits and compares every
slot live at P, heap effects, the resume pc, the error outcome, frame
and top state (from Phase 9) and the ledger row. Slots dead at P are
excluded (§6.4 step 3). It extends doc
56's parity matrix and is the oracle for every phase.

### 6.12 Frames (Phase 9)

`Snapshot` holds one activation today (trace_snapshot.zig ~48), and the
recorder takes no snapshot inside inlined or glue frames. Inlined frames
only push; glue traces also return out of activations and rebase onto an
ancestor (trace_code.zig ~549). So Phase 9 gives each exit a **frame
delta** relative to trace entry:

- the activations popped before the exit, each with its upvalues to
  close and its region cleanup, in tier-0's order;
- then the frames pushed and live at the exit, each with proto, closure,
  base offset, return pc, return base and count, and vararg state;
- the call-sequence offset from trace entry.

Restore returns `needs_vm(P)`: the dispatcher (which has `*Vm`;
nativegen does not) applies the pops, then the pushes, publishes the
new frames to the GC before anything can allocate, sets `next_call_seq`
to the value tier-0 would have at P (it is observable:
stdlib/errors.zig ~175 and keyframes), invalidates by `code_cache_gen`
as doc 54 P0 does, and resumes.

Frame and slab capacity is checked where tier-0 checks it: at the call
boundary, before any of the callee's effects (interp.zig ~3778; native
physical pushes already do this, nativegen_emit.zig ~1242). The trace
emits that check as an ordinary exit before the inlined callee's first
effect, which resumes at the call bytecode. Reconstruction at a later
exit therefore cannot run out of capacity, and an overflow raises at the
call, as tier-0 raises it. A multret consumer
records its top; the dispatcher sets `reg_top` and `reg_top_pending`.
Frames go onto the running coroutine's stack. Tests: unwinding through
a restored frame, a glue exit after a return, a coroutine yield and
resume across a restored frame, an error that observes `next_call_seq`,
and capacity exhaustion at a restore.

**As built: the capacity check (2026-12-21).** The check came first,
because it fixes a bug older than this doc. An inlined call checked
neither of tier 0's walls: the depth wall (`depth >= max_call_depth`)
and the slab wall (`base + nreg > regCapacity()`). So a trace that
inlined `leaf -> leaf2` completed iterations natively where tier 0
raised a stack overflow. The recorder now emits `guard_room` (IR
ordinal 144) at each of its four inlined push sites (`recCall`, the
`__tostring` handler, `recMetaCallAt`, the protected call), after the
callee pin and before the push.

- The guard has no operands. Its aux is a `RoomAux{frames, extent}`
  relative to trace entry: the frames live after the push
  (`inline_depth + 1`, less the glue pops already used) and the
  callee's highest slot (`callee_base_off + nreg`, less glue's
  reserved shift). It passes iff `frames <= max_call_depth - depth`
  and `extent <= regCapacity() - base`.
- The two room figures are fixed for a whole episode, so tropt treats
  the guard as invariant and hoists it (`OpKind.roomguard`). A loop
  trace checks it once in its preheader, and a failure is an entry
  exit that resumes at the anchor. Tier 0 then makes the call and
  raises where it would have.
- It is an exit site, not a side-exit guard (no exit pc), like
  `guard_gc`. Exit attach classes it neutral, and it is admissible
  inside a link peel.
- Tier 1a reads `ExecCtx.room`, which defaults to zero room so that a
  caller that forgets it fails closed. The dispatcher sets
  `TraceState.exec_room` once per episode (`prepareNativeEpisode`,
  `Vm.roomAt`); the glue walk computes it from its frame's base.
  Native reads `vm.depth`, `base` and `reg_capacity` through
  `NativeSeedCtx`, and `compileImpl` refuses a trace with the guard
  when there is no seed context or frame ABI.

- `tostring(t)` with a Lua `__tostring` (review round 28, Claude): tier 0
  runs the handler from the `.tostring` native activation, so it holds
  two frames (the activation's 4-register window at the caller's
  window end, then the handler above it) where the trace inlines one.
  `emitRoomGuard` adds one frame and one activation window for that
  push (`recMetaCallAt`'s `via_act`) and for every inlined frame
  already entered that way (`from_tostring_act`), so a call inlined
  inside such a handler counts it too. The interpolation path
  (`recTostrHandler`) calls the handler directly, as tier 0's `tostr`
  does.

  Follow-up (round 28's confirmation, Bart, 2026-12-21): the inlined
  `tostring()` handler is gone, and the accounting above with it. The
  activation's closure takes an object id that the trace never minted,
  so ids diverged from tier 0 (older than this doc). `recBTostring` now
  aborts `.host_barrier` at a Lua `__tostring`, and every inlined push
  is one tier-0 frame again.

One decision was made in place of the text above: the check is one
hoisted guard per push rather than an ordinary exit at the call
bytecode. Its two inputs do not change inside an episode, so checking
at entry raises at the same call, and LICM leaves no per-iteration cost.

### 6.13 Arms on committed traces (Phase 2, Phase 4)

An armed exit jumps somewhere without the runtime. Several arm kinds
today assume entry-replay state: the target is entered at the shared
anchor with the iteration-start homes. Examples are ordinary-guard arms,
which take precedence over adapters (nativegen.zig ~3313), sibling
handoff (trace_link.zig ~2847), and region bridges into an anchor. After
a committed exit the state is the state at P, so entering at the anchor
would run part of the iteration twice. On a committed trace, Phase 2
therefore arms only P-entry targets:

- doc 56 exit-side children through their adapter;
- `loop_done_linked`, with its flush rewritten (below);
- `link_terminal`, unchanged (below);
- `ret_cont` and `call_head` where the target's entry pc is P.

`arm` (`trace_link.zig`) refuses the other kinds for a committed trace,
and a test pins that.

The two linked kinds have opposite contracts, and they are specified
separately:

- **`loop_done_linked`** takes the numeric-`for` post-loop exit into a
  continuation or glue trace through the legacy mode-1 flush,
  `emitLinkedLoopDoneSnapshot` (nativegen_emit.zig ~3664), gated by
  `linked_loop_done_ok` (trace_link.zig ~2780–2803). It commits the final
  inner iteration and fires once per outer iteration, so it must stay
  native. On a committed trace Phase 2 rewrites that flush to emit §6.4's
  rows for the loop-exit snapshot. It becomes the compiled restore for
  one exit kind, built from the same rows as `restoreExit`, and the
  parity table covers it.
- **`link_terminal`** is not an exit. It is a continuation's `.link`
  terminal: the continuation writes back its slot-bound values
  (`emitExitWrites(.writeback)`, nativegen.zig ~2860–2874) and enters the
  inner root at its entry, with that root's full entry state
  (trace_chain.zig ~2315–2327). Committed exits do not change it, and it
  keeps its own writeback; it is never given loop-exit rows. Its only tie
  to this design is the condition it already has: the child's loop-done
  guard must support the linked flush (`linked_loop_done_ok`,
  trace_link.zig ~2805–2815). On a committed child that means the
  rewritten flush above.

Arms *into* a committed child do not change the child's entry contract.
They can, however, end a fused burst with a committed or `raise` row,
which the chain replay panics on today (trace_chain.zig ~2103, ~2189).
Phase 1's ledger grammar (§6.7) makes `replayLedger` accept those rows
at a chain's end. Until it does, `arm` refuses a committed child the way
it refuses a precise one (trace_link.zig ~2771).

Phase 4 then gives committed traces back what
those arms bought, as P-entry linking: the composite bridge becomes root
linking at the header, and the dispatcher sibling trial runs from
P-state.

Follow-up (Phase 4, measured): a merged exit (no work past the
iteration start) leaves the homes in the entry state, so the
anchor-entry kinds would be sound on it, and the plan briefly gave them
back. They cost more than the exit-side adapters they displace
(grid_matmul +2.7%, repack +10.7%), so committed parents keep refusing
them on every exit.

### 6.14 Peeled traces (Phase 6)

A peeled trace (doc 39) records two guest iterations: a run-once pass
with the entry types (the pre-roll), the `preheader` marker, then the
steady body that loops. It is register-only (`peelAdmissibleOp`: no
stores, no allocations, no `guard_gc`). Before Phase 6 it kept no exit
records: every exit replayed from the header, and an exit before the
first back-edge left the slab untouched (the native flush is skipped at
`rbx == entry_rbx`), so tier 0 replayed both iterations. One trace on
the board peels (scimark-fft), so this phase is for the model, which
Phase 11 needs, and not for the board.

- **Records in both passes.** The recorder captures records as for any
  ordinary recording. A pre-roll record names the iteration-1 bindings
  since the trace's entry, which is exact. A body record must not name
  an iteration-1 binding of a carried slot: from the third trip on, the
  slot holds the previous trip's value. LuaJIT's loop copy of the
  snapshot names the PHI (`loop_subst_snap`), and so does mahina: a body
  record that captures a slot the body has not touched yet creates the
  slot's internal φ, as a read would (`peelRecordRef` → `peelPhi`), and
  names it. The φ must precede the exit, since tier-1a gives an internal
  φ its init when the first body pass reaches it; `commitExitSnap` runs
  inside `emit`, before the exit is appended, so it does. A slot the
  body never writes then carries `b = a`, exact on every trip. Doc 39's
  own test program needs this: its branch exit records `x` before the
  body reads it. Where no φ can be named, the record keeps the
  iteration-1 binding, which is exact while the body leaves the slot
  alone, and `finishPeel` checks that: a post record (`addPostExitSnap`
  builds it after its exit, too late to place a φ ahead of it) and a
  slot the current bytecode wrote before its record was captured. When
  the body does replace such a slot, and when a φ only records created
  has a carried type that flips (the stability check would abort the
  peel; the φ becomes an inert `b = a` carry instead, and only a φ a
  body read consumed aborts, as before), the recording keeps no records
  (`PeelState.records_ok` false) and the trace stays entry replay.
- **Q6.** A lazy internal φ carries the ordinal of the bytecode that
  first read the slot and can precede that bytecode's guards. It is
  trace structure, not a guest effect, so the own-effect scan counts only
  `flush_store` and `effect` rows.
- **Work and accounting.** Ordinals run on across the marker, which
  carries the last iteration-1 ordinal. `TraceCode.peel_marker` (the
  marker's index, set at finalize; `isPeelBodyExit` and `peelOrd` read
  it in O(1)) marks where the second iteration starts, and a body exit's
  work counts from there. Every body exit restores its record, even one with
  no work past the second iteration's start (whose record resumes at the
  header). On the second trip the homes do not hold that iteration's
  start state: carried homes still hold the entry values, and the
  steady homes the deopt flush boxes are not seeded until the marker. So
  the classifier is `exit_attach.exitRestoresRecord`, not `work > 0`. A
  committed body exit before the first back-edge reports one completed
  iteration (iteration 1, which its restore commits); the first back-edge
  still counts two. Natively that +1 exists only in
  `CompiledTrace.localCompleted` (`result.completed` stays the raw `rbx`
  delta), so every native consumer of a committed exit passes the local
  count, never `result.completed`. Merged entry exits (§6.6) stay in the
  pre-roll.
- **Restore.** Tier-1a's registers hold the entry state until the first
  back-edge, and the last back-edge's state after it, the same contract
  as any trace, so `materializeExitRecord` does not change. Natively, a
  pre-roll exit writes no carried home: every home still holds its entry
  value, which the slab already has, and the steady homes are not seeded
  yet. A body exit writes a steady-φ slot from its steady home, the
  deopt flush's rule.
- **The `rbx == entry_rbx` skip.** On a committed peeled page only the
  pre-roll reaches the entry-replay exit (body exits all restore), so
  `deopt_exit` and its silent duplicate skip the flush statically. The
  runtime compare stays for peeled traces that do not commit, until
  Phase 11.

### 6.15 Continuation exits without sibling handoff (Phase 8 finding)

Found converting `.link` continuations, the first slice of Phase 8
(2026-12-10). Review round 1's finding #13 (Antigravity) warned that
deleting sibling handoff before head/continuation traces convert would
leave their exits unserved; its disposition moved the deletion to Phase 8
but did not say what serves them. Converting continuations shows two
shapes that entry replay serves through the anchor and a committed
continuation does not:

- **An exit that resumes at the continuation's own anchor.**
  nsieve-bit-fp's continuation at the `while` body (`main:41`) records
  one trip; its "loop again" guard restores the next trip at pc 41.
  Doc 56's `.link`-at-`P` shape binds the exit to the continuation
  itself, so each further trip is a trace-to-trace hop. Measured against
  refusing that binding (new verdict, tier 0 resumes and the inner loop
  gets its own root): binding is better (refusing: scimark-sparse 6×,
  nbody +38% wall-clock), because after a committed exit the inner loop's
  root recording sees one back-edge where entry replay gave it two, and
  needs about twelve backed-off retries to close. Bound, the hops write a
  ledger row each until silent promotion, which fails on the enclosing
  closed SCC (`armable=false`, doc 47 Increment B).
- **A numeric `for` test recorded with the loop-done polarity.**
  scimark-fft's continuation at the `for a` loop's `for_loop` (`:97`)
  recorded the loop ending; its exit is "loop again" and its record
  resumes at the body, the loop header (`:52`, §6.6's opposite
  polarity). Rule 3 refuses it (`loop_done`, the role ignores polarity),
  and its `B` is the continuation's own anchor. Nothing serves it: 1.0M
  committed exits resume tier 0 at `:52`, which runs the `for a` body
  until the inner root takes over. Tier 0 never takes the `:97 → :52`
  back-edge (the continuation runs it natively), so no root is recorded
  at `:52` either. Entry replay handed this exit to a same-anchor sibling
  that recorded the other polarity.

LuaJIT serves both with a side trace started from the exit's snapshot:
the second from the body with the index updated (`lj_record.c` ~566),
recording the body and linking into the inner loop's root. Our
equivalent is doc 56's exit-side continuation at the committed record's
pc, and that needs:

- attachability on the committed record (`P` = its resume pc) for these
  two shapes, where doc 56's rules read the ordinal record at `B`;
- an adapter (and the chain) that restores the committed record before
  entering the child, where doc 56's adapter materializes the ordinal
  record;
- a header `P`. Narrowing rule 8 to "not the trace's own header" for
  every exit was measured and refused: alone it costs nsieve-bit-fp
  +16% instructions, by making attachable header exits that tier 0
  served well. The narrowing is for these shapes only.

**Proposed design (for review, 2026-12-10).** The trace dump of
scimark-fft (`--dump-traces`, 20 cycles; the bytecode does not depend
on the count) names the actors. Two `.link` continuations sit at the
`for a` loop's `for_loop` (`:97`). One recorded the test with the loop
ending: it links to the outer `repeat` body's first loop (`-> 15`), and
its exit (`%010 guard_false`) is "loop again". The other recorded it
with the loop continuing: it runs the body `:52..` to the inner loop's
`for_prep` and links to the inner root (`-> 71`), and its exit is the
loop ending. `:51` is the `for a` loop's `for_prep`, with a continuation
of its own; `:52` is the header, and nothing is anchored there. Under
entry replay each continuation's test exit resumes at `:97` and hands
off to the other. Committed, the "loop again" exit restores its `post`
record at `:52`.

A first draft generalised the committed loop-done link
(`loop_done_linked`) to both polarities of a numeric `for` test. Review
round 6 rejected it (§12): that branch runs only in legacy linked mode,
and its ledger, silent and cursor accounting assume a loop root that
completed an iteration. The design below is the one both reviewers
proposed.

**One route for committed exits: doc 56's exit side, from the exit's
own record.** A committed exit that restores its own record
(`exitRestoresRecord`) already leaves the slab coherent at that
record's pc. Doc 56's exit-side route (wanted → record a continuation
at `P` → bind → adapter in the slot) already serves `.link` and
`.loop` parents, and takes its adapter in every native entry mode
(nativegen ~3373; it does not depend on `linked_loop_done`). It selects
`.link` continuations and loop roots at `P` (`exitSideTarget`,
`exitSideRoot`). What it lacks on a committed page is to read the
exit's own record instead of the boundary record at `B`. That is the
deferred Phase 4 item "committed-page adapters read the exit's own
record", which becomes this amendment's core.

1. **One accessor.** `TraceCode.exitSideSnapIdx(gi)`:
   - On a committed page, for a side-exit instruction
     (`trace_ir.isSideExitInstr`, the gate `exitSnapIdx` has, which
     keeps out `guard_gc` and fallible helpers) that restores its own
     record, it returns `ins.snap`, bounds-checked.
   - Otherwise it returns `exitSnapIdx(gi)`, the ordinal record, as
     today.

   A merged exit (`snap == 0`) keeps the ordinal record and its current
   doc 56 eligibility, and gains no own-record admission.

   Readers that switch to it are the ones that restore or describe an
   attachable exit's state:
   - the adapter builder (`nativegen_adapter.build`);
   - the tier-1a materializer (`irinterp` ~204);
   - adapter liveness (`nativegen_alloc` ~810);
   - the snapshot-write probe (`trace.zig` ~4824);
   - the `--jit-stats` exit census (`trace.zig` ~5421, ~5438);
   - `trace_link` ~3988.

   Readers that stay on `exitSnapIdx`:
   - `--dump-traces` (`trace.zig` ~5155), which prints the own record
     already;
   - `bridgeMatchesExitSnapshot` (`trace_code` ~1339), which is
     entry-replay only.

   `exitResumePc` keeps its single source, the commit-time fact. The
   fact's resolver (`attachWith`) and the uncached fallback
   (`exit_attach.resumePc`, used when facts are not built) both resolve
   through the same own-record path, so they never disagree. Today an
   attachable committed exit already resumes at the same effective pc
   either way: `irinterp` ~2063 asserts the own record's pc equals `P`.
   The records themselves differ: a branch exit's own record is a `post`
   record at the successor that shares the boundary record's slot vector
   (`retargetBranchExit`, trace_recorder ~5420). The adapter today
   decides carried homes from the ordinal record's pc
   (`carriedHomeRow`'s `liveIn(rec.resume_pc, …)`). The page's restore
   and liveness decide them from `ins.snap`. That is a latent mismatch
   when a carried slot is live at `B` and dead at `P`, and switching the
   adapter to the accessor removes it. A test pins state equivalence
   (below), not just the pc.
2. **Attachability from the own record** (`attachWith` on a committed
   page, for an exit that restores its own record): `P` is the record's
   resume pc.

   Some rules are settled by the record or by commit eligibility
   (`commitEligibleWith`, trace_exit_attach ~760), and no longer apply:
   - rule 4 (`B` mismatch);
   - rule 5 (branch fix-up: the `post` record names the successor);
   - rules 6 and 7: an own effect refuses the commit, and the adapter
     applies `appliesAtExit`'s sunk stores exactly as `restoreExit` does
     until Phase 10.

   These rules stay:
   - rule 1 (shape; a peeled trace stays out, doc 56 finding 5);
   - rule 2 (a snapshot);
   - rule 3's complete-provenance check, `inlined` (depth 0, the anchor
     proto) and `loop_test_copy`;
   - rule 9 (multret);
   - the back-edge reach from `P` (`no_back_edge`).

   Changed:
   - **rule 3's `loop_done` refusal** applies in increment 1 only to the
     polarity the committed loop-done link serves: the `guard_true`
     numeric `for` test of a loop-anchored trace
     (`committedLoopDoneLinked`).
   - **rule 8** (`resume_header`) admits a header `P` only for a
     `for_loop`-sourced test exit whose `post` record resumes at its
     loop's header (the loop-continuing polarity), and only when `P` is
     not the parent's own anchor. A loop root is never its own parent's
     child (`exitSideTarget`), so such an exit could only cycle through
     wanted, record and give up. Everything else at a header stays
     refused. That includes a branch's `post` record at a loop header:
     every `branch_cond` exit is `post` (`retargetBranchExit`), and
     narrowing rule 8 for those cost nsieve-bit-fp +16% (measured
     above). The admitted shape is the one tier 0 serves badly: resuming
     at the header, it runs a whole body before any back-edge offers a
     trace (fft's 1.0M bodies).
3. **Targets and selection are doc 56's.** At a header `P`,
   `exitSideTarget` accepts a `.link` continuation anchored at `P`, or a
   loop root at `P`: anchored at `P` or behind a marker there, not the
   parent's own anchor, not peeled, not precise. `exitSideRoot` ranks
   roots (most hits, then lowest id) and offers them before
   continuations (doc 64 §9). `driveChain(.at_resume_pc)` walks the
   continuations.

   A continuation recorded at fft's `:52` records the body to the inner
   `for_prep`, and `recForPrepLink` closes it with `.link -> 71`. That
   is the trace the sibling handoff ran, now reached from the exit, and
   it is LuaJIT's side trace from the `FORL` exit's snapshot. Recording
   on demand is doc 56's: `maybeArmExitSide` records at `P` while the
   anchor has room (`max_traces_per_anchor`). `maybeArmContinuation` is
   not involved, so its `completed > 0` gate, its `guard_true`-only seed
   and its "any trace here" suppression do not apply.

   **Lifecycle matches selection.** Revival and retargeting
   (`servedResumePc`, `reviveExitSideAt`, trace_link ~1095, ~1162) must
   recognise every shape `exitSideTarget` accepts. Today they see a root
   only behind a `.loop` marker. They also take `anchor.pc == served_pc`
   as proof the newcomer is a continuation, which a root anchored at `P`
   breaks. A root that commits at `P` after an exit bound a continuation
   there, or after it gave up, revives or retargets that exit like any
   other target. Matching asks `exitSideTarget` for each waiting exit
   rather than comparing one served pc. A root behind a marker at
   `pc - 1` serves exits waiting at either pc. Retargeting disarms only
   `.link` continuations, never another root at `P`.
4. **Hotness from every route, give-up only from attempts.** Today:
   - one counter (`exit_counts`) both heats an exit and, at
     `hotexit + tryside`, gives a wanted exit up (`routeExitSide`);
   - chain and burst firings pass `.legacy`, which skips the exit-side
     route;
   - `consumeCommittedRow` passes `.native_direct` for ledger firings
     even inside a seed span or burst, where `exit_side_ok == 0` and no
     adapter can run (trace_chain ~1886; compare
     `dispatcherTerminalRoute` ~3920).

   A continuation is mostly reached inside a chain or burst (fft's
   `:97` continuation is entered from the inner root's linked
   loop-done), so its exit would never become wanted. If indirect
   firings went on advancing the shared counter, the first direct firing
   after them would give the exit up at once.

   For a committed exit that restores its own record:
   - **Origin.** Every consumer passes the firing's true origin: an
     *attempt* when the firing could take the adapter (a native run with
     `exit_side_ok`, or the tier-1a direct route), otherwise *indirect*.
     The chain result and the ledger terminal carry it (`ChainResult`
     gains the committed terminal: owner, exit, resume pc, origin).
   - **Two counters.** Hotness (`exit_counts`) counts every firing and
     moves `.none → .wanted` at `hotexit`, publishing the adapter. A
     separate per-exit attempt count, advanced only by attempts while
     `.wanted`, gives up at `tryside`. Indirect firings never strike. A
     committed exit resumes at `P` on every route, so a doc 56
     materializing firing is not needed for the recording at `P`.
   - **One resume action: serve, then record.** The restored state at
     `P` goes through doc 56's target selection before anything is
     recorded, as the materialized direct route does today
     (`Vm.routeExitSide`, interp ~7814–7879). That means: offer a root at
     `P` (entered as below), then try the continuations at `P`
     (`driveChain(.at_resume_pc)`), and bind the one that serves. Only
     when none serves does a `.wanted` exit request a recording at `P`
     (`maybeArmExitSide`, with the frame's base). It reuses the
     restored state and the firing's one charge: nothing restores or
     charges twice. Otherwise a wanted exit whose anchor is full of
     fitting children would ask to record, be refused, and never be
     served, and indirect firings would never end that by giving up.
     `armAtCommittedResume` becomes this action, and every consumer
     calls it: direct, chained, burst, silent drain, the glue burst
     (whose `depth >= 2` guard moves inside the glue arm, so a burst
     returning to the top frame still serves its exit), and the three
     native `driveChain` returns that resume tier 0 directly today
     (interp ~9034, ~9116, ~9201). Each switches to `.full` when the
     action armed a recording.
   - **A root at a raw header is entered, not just bound.** Behind a
     `.loop` marker, resuming tier 0 at `P` reaches the marker, which
     offers the root. A numeric `for` header has no such operation: the
     root is offered at its `for_loop` and `for_prep`, not at the body
     (trace_link ~3619, interp ~11887). Resuming tier 0 at `:52`
     therefore bypasses it, which is the very gap this section closes.
     So the action enters a selected root at a raw-header `P` directly,
     on both tiers. Natively, the bound adapter jumps into it, and the
     first firing enters through the dispatcher's root entry, whose
     contract (slab coherent at the anchor) the restored state meets.
     Tier 1a executes it through the same dispatcher entry. The marker
     shape keeps resuming at `P`.
   - **Counter lifecycle.** The attempt count resets wherever
     `exit_counts` and `exit_side_misses` do: bind (`bindExitSide`),
     give-up (`routeExitSide`, `noteExitSideChain`) and revival
     (`reviveExitSide`).

   `noteExitSideChain`'s misfit count for attached exits takes the same
   origin, so an indirect misfit does not strike either. This replaces
   the groundwork's blanket `ExitRoute.legacy` for these exits.

   **Correction (2026-12-11, implementation finding; for review).** An
   exit whose trace runs a native page *without exit adapters*
   (`exit_side_native` off, the doc 56 Phase 4 ablation) has no firing
   that could take an adapter, so under the rule above it never makes an
   attempt: once wanted, it stays wanted, and every firing runs the
   resume action for good (euler14-bit under `--jit-no-exit-side-native`:
   +63% instructions, the same exit recorded six times). For such a
   trace the resume action is the exit's only service on every route,
   direct or indirect, so every firing counts as an attempt (and every
   misfit as a miss). After the fix the ablation is +0.60% vs HEAD.

   **Round 11 (review of the correction).** Keying on the configuration
   missed two cases with the same shape: `nativeFor` keeps a wanted or
   attached exit's state when the late adapter build is refused, and a
   tier-1a trace reached only by chains never has a direct run. So the
   rule is stated per exit, on one principle: *an attempt is a firing the
   exit side was offered.* With the exit's adapter published, that is a
   firing that could take it, and an indirect firing never strikes (the
   rule above, unchanged). With none published (a tier-1a trace, a page
   without exit adapters, a refused build), the resume action is the
   exit's only service on every route, so each run of it is the attempt,
   charged where the action is offered (`chargeResumeAttempt`, at the top
   of each pass of `Vm.routeExitSide`), not at `noteTakenExit`. A firing
   the action never reaches (the `committed_route_hops` limit, a glue
   burst that ends in another frame) is not charged. The `tryside`-th run
   gives the exit up and resumes at `P` unserved, as the `tryside`-th
   adapter attempt does. An attached exit's misfits strike on the same
   terms (`ownRecordStrikes` in `noteExitSideChain`).

   Confirmation round (Codex): the `tryside`-th *direct* attempt gave up
   in its receipt (`noteTakenExit`) and then ran the service anyway, so a
   `.gave_up` exit could be entered, bound or armed. The same held for
   doc 56's `hotexit + tryside` give-up firing. `Vm.routeExitSide` now
   resumes at `P` unserved on any pass whose exit is not offered (a direct
   firing whose receipt gave up, or a resume-action run the charge
   refused), and asserts that every served exit materializes. Both round
   11 tests tripped that assertion before the fix.

   Residual, by decision: an exit whose adapter is published but whose
   firings all arrive where no adapter can run (every entry of its trace
   is a chain or burst with `exit_side_ok` off, e.g. under a tier-1a
   parent, or with `safe_to_arm` off) still never strikes. Antigravity
   asked to address or document it, and Codex asked to keep the
   indirect-firing protection. It stays documented here: the adapter
   exists, so these firings are exactly the indirect ones the rule
   protects.
5. **Accounting: one rule per firing, whatever served it.** A `.committed`
   row with `local == 0` credits no region work (trace_chain ~2262); an
   `.exit_side` row credits one (~2268, and silent emission
   independently, nativegen_emit ~2076). Publishing an adapter must not
   change the evidence the same committed firing produces. An
   `.exit_side` row of a committed own-record exit is charged by the
   committed rule: §6.7's progress, `completed` and the exit's `work`.
   One helper serves replay, the reporting ledger, the direct
   `.exit_side` consumer (interp ~7749), the glue burst's `.exit_side` arm
   (~10396) and silent emission. In silent emission, a committed
   own-record `.exit_side` row with `local == 0` and no work advances the
   barren run (`cur_zero_run`, unless `barren_exempt`) instead of
   resetting it as an entry-replay `.exit_side` row does (nativegen_emit
   ~2076). A test compares the same exit's charges before and after its
   adapter is published.

   **Correction (2026-12-11, implementation finding; for review).** The
   committed rule at the `.exit_side` row makes a productive exit-side
   cycle read as barren. In such a cycle the root fails its branch exit
   after `local` laps (0 on most firings), the adapter enters the bound
   child, and the child's `.link` closes the iteration back into the
   root. Doc 56 credits that iteration once, at the `.exit_side` row
   (`local + 1`); the child's `.link_terminal` row credits no region
   work by design, so the iteration is never credited twice. Under the
   committed rule the exit row credits `local`, 0, and nothing else
   credits the iteration: a cycle that completes one iteration per hop
   reads as zero region work, advances the barren run, and never
   promotes to silent. The doc 56 tests "an exit-side cycle runs silent,
   keyed by cell" and "a flipped branch's exit-side cycle promotes" fail
   on exactly this once the rule is in. §6.7's "region work counts
   whole iterations" was written for a committed row that resumes tier
   0. It does not fit an exit whose continuation completes the
   iteration.

   The corrected rule keys the charge on the exit, not on the row kind,
   so publishing an adapter still does not change the evidence (round 7
   finding 6). An own-record exit whose exit side materializes
   (`.wanted` or `.attached`, the condition under which the resume
   action of item 4 routes it, `committedRoutes`) is charged by doc 56's
   rule on every row and receipt, `.exit_side` and `.committed` alike,
   on every consumer (direct, replay, reporting ledger, glue burst,
   silent): region and selection work `local + 1`, the interrupted
   iteration committed forward at `P`. That includes a wanted exit that
   no child serves yet, whose remainder tier 0 finishes, as doc 56
   charges it. Every other committed exit keeps §6.7's rule. For the
   thrash machine the two rules agree where it matters: an own-record
   exit on an unpeeled trace always has work (`committedExitWorked`
   asserts it, and peeled traces are refused attachment), so its
   progress is never zero under either; only region work, selection
   work and the barren run differ. Silent emission therefore needs no
   `committed_rule` variant: every silent `.exit_side` site is armed, so
   its exit materializes and charges doc 56's way. The accounting test
   becomes: the same firing of a materializing own-record exit charges
   identical region work, selection work and barren-run state whether it
   wrote a `.committed` or an `.exit_side` row; and a productive
   exit-side cycle through an own-record exit promotes to silent.

   **When the state is read (review round 10).** Each firing is
   classified once, at the firing, before anything its consumption does
   can change the exit side (`noteTakenExit` moves `.none → .wanted` at
   `hotexit` and `.wanted → .gave_up` at `tryside`), and that one
   classification feeds its region, selection and barren charges:
   - an `.exit_side` row or direct `.exit_side` firing materialized by
     construction (both consumers assert it), so it always takes doc
     56's charge, with no state read at all. The `tryside`-th attempt,
     which gives the exit up while it is consumed, is still charged
     `local + 1`;
   - a `.committed` row or firing reads `committedRoutes` before
     `noteTakenExit`, on every consumer. The `hotexit`-th firing, which
     makes the exit wanted, is charged §6.7's way; the next is charged
     doc 56's way. No adapter exists while the exit is `.none`, so that
     firing could only ever be `.committed`, and adapter publication
     still changes nothing.
   Between a native firing and its ledger replay the state cannot
   change: native code never writes it, and the only replay arm that
   can (`consumeCommittedRow`'s `noteTakenExit`) is the last row. One
   predicate (`TraceState.committedRoutes`) and one charge helper serve
   all consumers.

   The `+1` is doc 56's forward-credit convention, not proof that the
   iteration completed: the child can decline, the ledger can yield
   before entering it, tier 0 can raise before reaching the back-edge,
   and a wanted exit whose recordings keep aborting stays wanted on
   indirect firings, crediting each one. None of these can spin
   silently: a wanted exit is never armed, so never promoted, and its
   `.committed` row always ends the ledger. The `+1` stays out of
   `linked_completed`, which the child's closing `.link` already
   credits.

   Rejected alternatives:
   - Keep the committed rule at the exit row and credit the iteration
     at the child's closing `.link` when the exit side entered it. The
     silent `.link_terminal` site does not know how it was entered, so
     a per-entry flag would have to ride through the adapter, and a
     `.link` row closed after a sibling or the loop's own back-edge
     would have to tell the cases apart: more state for the same number.
   - Key on `usesOwnRecord` alone, `local + 1` whatever the exit side's
     state. That changes Phases 1 to 7's accounting for every committed
     exit, including ones no continuation serves. The rule above
     confines the change to the exits doc 56 already charged this way.
6. **Native chain calls still need the committed consumer.** Native
   chain candidates run with `exit_side_ok == 0` (`runCapturingLedger`,
   nativegen_artifact ~964), so a chained committed continuation still
   returns through its generic restore. The groundwork's native
   committed `.link` candidate consumer (trace_chain ~628) and the
   committed `.link_terminal` arm (§6.13) are live once `.link`
   continuations commit. They stay, with tests.
7. **Shape (a), the own-anchor exit, stays on this route.** Doc 56 binds
   it to the continuation itself (`P` = its anchor, a `.link` at `P`).
   Measured best: nsieve-bit-fp +1.8% instructions. The remaining cost
   is one ledger row per hop in a region that fails owner election: doc
   47 Increment B (Rule Z-8, layer 2), not an arming gap.
8. **Increment 2: the committed loop-done leaves `loop_done_linked`.**
   With items 1 to 7 in place, a committed `guard_true` loop-done exit
   has two linkers: `loop_done_linked`, which runs only in legacy linked
   mode, and the exit side at its post-loop `P`. Increment 2 moves
   committed pages onto the exit side:
   - rule 3 admits that polarity;
   - Shape A glue: `isGlueAttachableLoopExit` admits a committed
     `for_loop` loop-done exit whose post-loop pc reaches a `ret` with no
     enclosing back-edge. Today it refuses `for_loop` (trace_exit_attach
     ~406). The glue binding and arm (`armGlueLoopDoneLink`) move to the
     exit side's glue target;
   - the committed loop-done hotness exclusions go (`isLoopDoneGuardIndex`
     in `consumeCommittedRow` ~1886 and `consumeCommittedExit` ~1927),
     so the exit can become wanted;
   - the committed half of `loop_done_linked` is deleted:
     `committedLoopDoneLinked`, the §6.13 arm, `armAtCommittedResumeSlow`'s
     loop-done arm, `chainAtCommittedLoopDone` (interp ~8263), the glue
     burst's committed arm (~10497), and the committed cases in
     `trace_regionops` ~142 and replay;
   - entry-replay pages keep `loop_done_linked` until Phase 11 deletes it;
   - the `link_terminal` writeback (§6.13) is a different mechanism and
     stays.

   **As built (2026-12-11, implementation finding; review round 13).**
   The list above landed as written. Glue binds through the exit side's
   glue target (`maybeArmGlueWithSrc`); the glue burst's committed
   loop-done arms what `armAtCommittedResume` arms; the native page
   emits no committed linked loop-done branch, so its compiled restore
   and fact shape (`nativegen_restore`, `nativegen_factbuild`) went with
   it; `hasNativeLoopDoneLink` answers false for a committed page, so it
   dispatches in ordinary mode; `replayLedger` panics on a
   `loop_done_linked` row from a committed owner; and `arm` asserts no
   committed parent asks for `loop_done_linked` (refused in release, as
   before). Measuring it turned up four more changes:
   - **The loop-done's continuation binds by its progress.** On a
     committed page the loop-done restores its post record at `P`, and
     `maybeArmContinuation` records a `.link` continuation there exactly
     as before. That continuation is the exit's server: it is anchored
     at the exit's `P`, and the exit's record is its entry state. Once
     the exit heats, `routeExitSide` runs it through `driveChain`
     (`.at_resume_pc`), and `linked_trace` is set only when a candidate
     runs to its `.link`. A committed continuation usually leaves mid-body
     through a committed guard of its own instead, so `exitSideChainOutcome` scored the firing `.misfit`, and
     after `tryside` such firings the exit side recorded a twin at `P`
     (nsieve +9.6% instructions in the first cut). A prototype served the exit when the candidate's link fitted
     (`ld_fit`); both reviewers rejected it: it keyed on the trace kind,
     not on what the exit got, and doc 56 R4 counts a firing served only
     by what ran. Kept instead: `driveChain` returns
     `committed_progress` when the candidate it ran made progress, and
     `routeExitSide` treats `linked_trace orelse committed_progress` as
     served. The rule is about the firing (something ran past `P`), not
     about the trace, and it binds the continuation without a second
     recording (`expectProgressBinds`: one server at each bound root
     exit's `P`). A native candidate whose prologue rejects the entry
     slot types makes no progress, so on native the exit still binds a
     twin that fits; that is the binding working, not a gap.
     Correction (2026-12-11): on native that twin could not finish
     recording when this was written. Its recording saw only the
     most-hit (int) root at the header, so its link close found no root
     its float state fit; it unrolled to `loop_unroll`, and the exit
     gave up. It binds
     since the sibling-root fix (Done: "sibling roots at one header"),
     and `expectProgressBinds`'s native leg pins it.
   - **Region credit folds a frozen window in O(1).** An `.exit_side` hop
     credits `local + 1` to `region_work`, where the old linked loop-done
     credited the hop alone. `nextCreditWindow` handled one `min_useful`
     window per call, and `creditRegionWork` looped, so a frozen
     accumulator paid O(work / n) per credit: `drainSilentResult` grew
     from 5% to 12% of nsieve's cycles. Every whole window of a frozen
     accumulator is full, so none strikes or unfreezes it, and each
     verdict is a `.recover` of the owner or none. The first recovery can
     empty the gates, after which a window takes the gates-empty branch;
     that branch charges the same counters, and recovering again is a
     no-op. So the policy decides once and adds the other `k - 1`
     windows' flushes, flushed work and useful streak in one step. The
     test "the frozen fold leaves exactly what per-window crediting
     leaves" keeps the per-window code as its reference and compares the
     two on the owner gated alone, beside an unrelated gate and ungated,
     with no definition, across qualification and freezing in one
     credit, with a remainder, and at saturation. An unfrozen
     accumulator still takes one window per call, since a window can
     qualify, freeze or strike it.
   - **An empty exit map is still a map.** `ExitLocMap` gains `built`.
     The adapter refused `no_map` on a built map with no entries (a
     trace with no live exit locations), which a committed continuation
     with nothing live at `P` hits; it now refuses only an unbuilt map.
   - **Tests that pinned `loop_done_linked` on committed pages.** The
     Phase 4, Phase 4b and glue tests now assert committed loop-dones
     reach their continuation or glue through `.exit_side` arms
     (`committedLoopDoneExitSideArms`, which fails on any committed
     `.loop_done_linked` arm) with `exit_side_fused > 0` and no
     loop-done link fused. Tests about entry-replay mechanics (G6, the
     A-viii lanes cycle) set `committed_exits = false`, as doc 56's own
     tests do for its legacy route. The retire twin program changed so
     its twin is a different shape at `P`, not a copy of the bound
     continuation.

   Codex also recommended a guarded numeric-`for` step-and-test entry at
   the loop's back-edge, so a root could be entered at its header from
   the loop-continuing exit. Antigravity judged it unsound against the
   root's entry contract. Not built: the measured regression was the
   region drain, not the entry point, and the loop-continuing polarity
   already attaches through rule 8's header `P`.

   Measured against HEAD (3d45391), instructions, `--jit-native`:
   nsieve −12.22%, nsieve-bit −5.30%, nsieve-bit-fp −24.96%,
   spectral-norm −0.75%. The board and the gates are in increment 2's
   Done bullet.
9. **Retiring an exit's server unbinds the exit (replacement at `P`;
   implementation finding, 2026-12-11; approved in round 12, landed
   2026-12-11, see Done).** An
   attached exit is bound to a resume point, not to a trace:
   `bindExitSide` sets `.attached`, DONE-latches the exit's counter and
   counts the child against `maxside`, and `exit_side_entry` names the
   entry pc. Retiring the trace that serves it (`removeTraces`: the
   collector's dead constants, widen eviction) leaves all of that in
   place. The exit's firings still materialize at `P` and chain into
   nothing; after `tryside` misfits it gives up into
   `exit_side_waiting`, where only a commit at `P` revives it, and
   nothing requests one (`P` is mid-body, and only a wanted exit asks for
   a recording there). The exit is served by its restore for the rest of
   the run. Increment 1's retire test pins that fallback; this item
   replaces it. It is not specific to committed pages: an entry-replay
   parent's exit loses its continuation the same way.

   LuaJIT never reaches this state: it flushes root traces
   (`trace_flushroot`, lj_trace.c:235), and a side trace dies only with
   its root, so a live parent's exit never points at a dead child. What
   it does for the flushed root is `trace_unpatch`: the anchor's
   bytecode is restored and its hotcount restarts, so the loop re-heats
   and records again. mahina retires single traces, so the exit needs
   its own unpatch. Revised after review round 12 (§12):
   - **When.** In `removeTraces` step 3, the logical step, next to
     `dropWantsFromDoomed`: the doomed traces are marked and still in the
     anchor index (`unpublishLogical` runs after it), and the step runs
     under a suspension too (doc 63 §5.10 defers the physical half).
   - **Which exits.** An exit `e` of a surviving trace `parent`, not a
     glue seed, whose resume point a doomed trace served: some doomed
     `d` among the traces at `P`, or at the header `H` behind the
     `.loop` marker at `P`, passes `exitSideTarget(parent, e, d)`. Two
     states qualify:
     - `.attached` (the candidates: traces with `side_children > 0`,
       the only ones that can hold an attached exit);
     - `.gave_up` and waiting at `P` (`exit_side_waiting`): its misfit
       evidence was about the traces at `P`, and one of them is gone.
     A surviving trace at `P` that also passes `exitSideTarget` does not
     keep the exit attached: the test is static (anchor and terminal,
     not entry types), so it cannot tell the int continuation that
     served the exit from a float twin that never would. The revived
     exit's first wanted firing chains at `P` before it asks for a
     recording, so a twin that fits binds again at the cost of
     `hotexit` restored firings, and one that does not is replaced by a
     recording. Glue seeds are skipped: an attached glue exit records
     new glue itself when no glue at `P` runs (interp ~7985). A doomed
     parent's exits go with it.
   - **What.** The exit returns to `.none`, as `reviveExitSide` does:
     adapter unpublished, DONE latch, misses and attempts cleared, a
     waiting entry removed. `exit_side_entry` is cleared directly, not
     through `setExitSideEntry`, whose region-rebuild request could run
     `rebuildRegions` before a suspended batch's teardown (a lease
     inside a suspension keeps `releaseDeferredRetire` waiting while a
     drain tail runs `drainPendingRegionRebuild`). The batch rebuilds
     the regions itself, at step 7 or at the release point.
     `side_children` is not decremented: like LuaJIT's `nchild`, it
     counts children ever made, so `maxside` also bounds how often one
     parent's exits are revived and re-bound. Counted in
     `exit_side_retire_revivals` only (`exit_side_revivals` stays the
     commit-driven count).
   - **Then.** The exit re-heats through `hotexit` like a fresh one and
     becomes wanted. Its first wanted firing materializes at `P` and
     either chains into a continuation there (a twin, or a widen
     eviction's replacement; the chain binds it) or requests a recording
     at `P` (`maybeArmExitSide`), whose commit binds it. A parent at
     `maxside` keeps the exit `.none` and on today's routes.
   - **Physical half.** The exit may be armed to the doomed server or,
     since any doomed static server revives it, to a surviving one (an
     int twin armed while the float twin retires; a root at `H` armed
     while a continuation at `P` retires). Either way the batch teardown
     (`tearDownDoomedLinks`: `dropParkedProofsTouchingDoomed`,
     `demoteSetsTouchingDoomed`, `resetLinksTouchingDoomed`, at once or
     at the release point) treats an `.exit_side` link or edge whose
     parent exit is no longer `.attached` like one with a doomed end:
     its proofs drop, its sets demote and its slot resets. That
     predicate names exactly the links the revival orphaned, because
     every other way off `.attached` disarms first (`noteExitSideChain`)
     and `.wanted` and `.gave_up` exits are never armed. It is one more
     test per link or edge the teardown already visits. One write in
     step 3 is physical: unpublishing the adapter clears the exit's
     exit-side cell on the parent's page. That is deliberate and safe
     under a suspension: it only sends the exit back to its ordinary
     restore, so a resumed parent reaches neither child through it until
     the teardown resets the slot.
   - **Bounds.** One revival per retirement of a serving trace, and
     retirements are bounded by commits, so the exit is never revived
     periodically. Deterministic: a function of the batch and the cache
     (the anchor index and the exit states, never the armed links,
     which tier 1a does not have).
   - **Cost.** An O(D) early out when no doomed trace can serve an exit
     (`servesExits`). Otherwise one pass over the cache for traces with
     `side_children > 0`, their exit-side arrays (one byte per IR
     instruction), and per attached exit the traces at `P` and at `H`
     (at most `max_traces_per_anchor` each); the waiting list likewise.
     O(T + Σ IR(parents) + (A + W)·k), never O(A·D). Counted in a new
     `RetireWork` step, `exit_side`, and `bench_retire` gains attached
     exits at its scale.
   - **Tests.**
     - The retire test, on every leg (the victim found from the exit
       states and the anchor index, not the armed links, so tier 1a
       retires too), for a committed own-record parent and an
       entry-replay parent: after the bound continuation retires, the
       exit is revived once, its state, counters and entry are reset,
       it binds a new continuation at `P`, and on the native legs runs
       it through the exit side again; the cycle's promoted set is
       demoted by the retirement. Output fixed on every leg.
     - Retiring the parent, and the parent with the child in one batch,
       revives nothing.
     - A loop root behind a `.loop` marker (`H != P`) retires: the exit
       revives and binds again.
     - A surviving twin at `P` that fits: the exit revives and re-binds
       the twin through a chain, without a recording; with the exit
       armed to the surviving twin while the other retires, the arm is
       torn down and re-made.
     - A surviving twin that does not fit: the exit revives and a
       recording at `P` replaces the retired server.
     - Several doomed static servers of one surviving exit in one batch:
       exactly one revival.
     - A given-up exit waiting at `P` whose server retires revives.
     - `maxside`: at the cap, the revived exit stays `.none`, nothing
       re-binds, and `side_children` is unchanged.
     - Under a suspension and under a suspension with a lease: the
       revival happens in the batch, the teardown waits for the release
       point, and no region rebuild runs before it.
     - Replay: an effect-log replay of a run that retires and revives
       reproduces every tiering counter, the revival and the re-bind
       included.
     - `RetireWork.exit_side` grows linearly in `bench_retire`.

**Increments.** Each is measured and committed alone:

1. Items 1 to 7, then admit `.link` continuations.
2. Item 8.

**Reordered (2026-12-11, implementation finding).** Admission moved to
increment 2. With items 1–7 in, admitting `.link` continuations cost
nsieve-bit-fp +17.5% instructions: a committed continuation's loop-done
exit is linked by `loop_done_linked`, but its exit-side arm enters the
child at the ordinary entry, so the loop-done slot is never taken. Item
8 is what moves that exit onto the exit side, so admission lands with
it. Increment 1 is items 1–7 with admission off, gated by the "both
increments" acceptance; its admission acceptance moves to increment 2.
Increment 2 as built: item 8's "As built" paragraph.

**Acceptance.**
- Both increments:
  - `just test`;
  - hashgate 210/210 on Release and Debug;
  - no board row more than +2% instructions against the same tree
    before the increment, unless explained in the Done bullet. An
    unexplained row blocks the increment;
  - the board geomean not worse;
  - code size and compile time per row within §8's budgets.
- Increment 1:
  - `.link` continuations admitted;
  - scimark-fft and nsieve-bit-fp within 2% instructions of the same
    tree with admission off;
  - scimark-fft's `--jit-stats` native residency no lower than with
    admission off.
- Increment 2:
  - nsieve, scimark-lu, resident_alternate and the other Phase 4b rows
    the committed loop-done link fixed: no worse than increment 1;
  - globals_script and the glue rows (doc 87): no worse;
  - no committed page arms `loop_done_linked` (a debug assert in
    `armNativeLink`).

**Tests, increment 1.**
- `trace_exit_attach_test` (the facts):
  - a `for_loop` continuing `post` header record attaches;
  - a boundary header record refuses, and so does a branch's `post`
    record at a loop header, including the trace's own;
  - the `guard_true` loop-done refusal holds (since item 8, on the
    entry-replay view and for a `loop_done` role that is not the
    numeric `for`'s own loop-done; a committed loop-done attaches at its
    post record, pinned by "item 8: the anchor loop's own loop-done
    attaches at its post-loop record");
  - `inlined` and `loop_test_copy` refuse;
  - a merged exit keeps its ordinal eligibility and gains no own-record
    admission;
  - an attachable committed exit keeps its `P`;
  - the uncached `resumePc` agrees with the facts.
- State equivalence: for each attachable committed exit of a set of
  programs, the adapter's restored state equals `restoreExit`'s. The
  set includes branch exits with a carried slot live at `B` and dead at
  `P`, spills, slab copies and carried aliases. Both `for` polarities
  check `R[a]` and `R[a+3]`, over ascending, descending and float-step
  loops. (Round 13, third pass: "equal" means the state live at `P`.
  Loop-again leaves both control slots live there; loop-done leaves
  them dead, so its tests pin the exit, its restores and its fusions,
  and the printed sums.)
- `interp_committed_test` (the route):
  - a continuation's "loop again" exit becomes wanted when reached only
    inside a burst or chain, records a continuation at the header,
    binds it and runs it natively;
  - indirect firings never give it up, and one direct firing after many
    indirect ones does not either;
  - a root at the header is preferred over a continuation, and it runs:
    on tier 1a and natively, the root executes the body; binding and
    route counters alone do not pass. (Round 13, third pass: "it runs"
    is shown at a raw `for` header; "preferred over a continuation that
    is there" is shown behind a `.loop` marker, by the retarget test.
    No program is known that caches a fitting continuation at a raw
    header that also has a fitting root; TODO.md.);
  - an exit reached only indirectly, whose anchor is full of fitting
    children, is served by a cached child without another recording;
  - a root committing after a continuation is bound, and after the exit
    gave up, revives or retargets it;
  - no sibling handoff is taken;
  - the native chain consumer serves a chained committed continuation.
- Accounting: the same exit's region work and barren-run state before
  and after adapter publication are equal. Corrected (round 10):
  - for a materializing own-record exit at `local == 0` and
    `local > 0`, a `.committed` and an `.exit_side` firing charge the
    same region work, selection work, qualifying rows and barren state,
    on the direct consumers, `replayLedger` and the glue burst. (Round
    13, fourth pass: the region half is compared with a live activation
    that owns the exit, accumulator and flush counts, from a nonzero
    barren run, before and after it qualifies.);
  - the `hotexit`-th firing charges §6.7's way on every consumer, the
    next one doc 56's;
  - the `tryside`-th attempt charges `local + 1` on the direct and the
    ledger consumers, and the following `.committed` firing (now
    `.gave_up`) §6.7's way;
  - `.none`, `.gave_up` and budget own-record exits keep §6.7's charge;
  - a productive exit-side cycle through an own-record exit (asserted
    `usesOwnRecord`, not merged) promotes to silent; no extra
    `linked_completed` credit.
- Failure paths:
  - the bound child's prologue fails or its seed declines, and the slab
    stays coherent at `P` with the right GC mask. (Round 13, third
    pass: the prologue failure runs natively, with a collection at `P`
    over heap references the parent carried. The seed decline is shown
    for the replay's bookkeeping only, from hand-made rows; TODO.md.
    Fourth pass: the collection is pinned to the refused exit's `P`,
    and a hash seed decline runs natively behind the armed jump; the
    hand-made rows stay for the capacity decline and the exact counts.
    Fifth pass: that collection's keep-set for the frame is compared
    with `P`'s live-in row.);
  - a silent prefix ends in the exit;
  - a ledger-cap yield;
  - retiring either end (`resetLinksTouching`, set demotion) falls back
    to restore. (Round 13, fifth pass: retirement is shown; no test
    fires the exit after a set demotion with its arm gone; TODO.md.);
  - replacement at the same `P`.
- Parity: tier 1a against native (the hashgate legs), `gc_stress`, and
  execution-log replay of a run that binds such an exit. (Round 13,
  sixth pass: the effect-log replay of doc 02, as the checklist and the
  test say.)

**Tests, increment 2.**
- A committed loop-done reaches:
  - a `.link` continuation through the exit side;
  - a Shape A glue trace through the exit side;
  - neither through `loop_done_linked`.
- The opposite-polarity sibling's loop-ending exit takes the same route.
- A numeric helper loop returning through glue.
- Mixed entry-replay and committed chains.
- A promoted silent cycle through the new edge.

**Sibling roots at one header (review round 14 amendment).** An anchor
can hold sibling `.loop` roots, an int and a float specialisation of
one loop. Three rules keep the recorder, the run and the arms agreeing
on which one a `.link` means.

- *Close.* A back-edge or marker close links only into a non-peeled
  root whose entry contract the state satisfies, any sibling, not only
  the most-hit one (`linkableInnerRoot`); a `for_prep` close into any
  root that takes the first trip; the peel promotes only when none
  does. The close records the root it validated
  (`TraceCode.link_root`, LuaJIT's `T->link`). The `for_prep` close
  whose first trip fits no root and promotes toward none, and the peel
  rewind's re-close, stay speculative and record none.
- *Arm.* Every funnel that arms a `.link` terminal (the replay arm,
  the native burst's call-A arm, `armGlueTerminalLink`, the glue
  burst's `.link_terminal`) arms `linkArmRoot`: the recorded root
  while it lives at the header, else `findLoopTrace`. The pick is a
  pure function of the code and the cache, as doc 17 §B4.7 D1′ asks of
  an arm pick, so a slot never flips between siblings as int and float
  states alternate; a run that diverges from it leaves the slot alone.
- *Run.* The native burst's hop top runs the most-hit root the live
  state fits (`findFittingLoopTrace`), as the tier-0 dispatcher's walk
  does (`matchesFingerprint`), and none it does not: with roots at the
  header but none fitting, the burst ends chargeless at the header and
  the dispatcher enters one or warms a new specialisation. Tier 1a
  checks a committed root's types only where its body reaches them, so
  an untyped run pick ran the state through a root's prefix and out an
  exit into children recorded for other types.

*The link carries its root's contract.* A trace that passes a slot
through unchanged accepts any type in it, so one continuation (or one
glue, at one call site) serves an int state and a float state alike,
and its stable arm names the int root it was validated against. The
float state then fails that root's prologue on every pass: a loop over
int, float, int phases that links through one continuation or one
shared glue ran 1,021 native entries (`pass.lua`, Codex's glue repro)
where the all-int run takes about 20. LuaJIT never meets this: a side
trace starts from its parent exit's snapshot with every slot typed
(`lj_snap_replay`, `IRSLOAD_INHERIT`), so the float root's exit gets
its own side trace. mahina shares continuations by `(proto, P)` and
glue by `(proto, post_pc)` across parents, so the equivalent is that a
link names its type contract and the shared trace splits by type. The
first draft of this paragraph (guard each pass-through slot at the
close, deduped through `guarded_refs`) was rejected in round 14's
confirmation (§12, rows 9–14), the second and third in later passes
(rows 15–31); the design below is the fourth.

1. *Transfer at the close.* A close that validated a root (one that
   records `link_root`) visits every guard `g` of that root's entry
   contract and resolves the destination slot's current SSA ref
   through the current frame's `base_off`. The ref is one of three
   things, and each is handled by a rule that native can compile
   (`nativegen_prove` discharges a body `guard_int`/`guard_float` only
   on a value already proven that type, so a type guard can only ever
   live in the prologue):
   - *An entry `slot_load`* (a slot the trace has not written; at
     inline depth ≥ 1 `recCall` forwards the caller argument's ref, so
     this is the caller's own load when the argument was one). If a
     guard on it already implies `g`, nothing is emitted; otherwise
     the close emits the concrete guard for the value it observed,
     which finalize turns into an entry guard. Implication: `guard_int`
     implies `.int` and `.number`, `guard_float` `.float` and
     `.number`, `guard_is_true`/`guard_is_false` the pin and
     `.boolean`, `guard_bool` `.boolean` only, `guard_is_nil` `.nil`, `guard_table` with or
     without `GUARD_TABLE_ANY_META` `.table`, `guard_string` `.string`.
     The emitted predicate always implies `g` and adds nothing outside
     it but the observed specialisation: `.number` becomes `guard_int`
     or `guard_float` by the observed value (never `guard_number`, which
     native does not compile), `.table` becomes `guard_table` with
     `GUARD_TABLE_ANY_META`, so no metatable restriction is added. The check reads a
     per-ref strongest-guard map the recorder keeps for every guard it
     emits on a `slot_load` (`guard_table` and `guard_string`
     included), beside the presence-only `guarded_refs`, whose callers
     are unchanged.
   - *A konst*: checked statically; it holds, since the close
     validated it.
   - *A computed value*: its statically proven result type (typed
     integer or float arithmetic, a typed array or hash load, a
     compare for `.boolean`) implies `g`, and nothing is emitted; or
     `g` is a value pin over a proven boolean, and the close emits the
     body `guard_is_true`/`guard_is_false` (native compiles those on a
     computed boolean, `nativegen_prove`, as a real compare); or the
     type is unproven (a boxed call result, say) or a numeric
     refinement native cannot discharge, and the close *refuses* the
     link.
   The close first classifies every guard of the contract and only then
   emits, so a refused close leaves no guard behind. A refused close
   takes its site's existing no-root outcome and counts
   `link_contract_refusals`: the back-edge sites (`recForLoop`'s glue
   pop and side closes, `tryGlueCloseAtLoop`, `recLoopLink`) unroll
   (`noteLoopIteration`), `recGlueForPrepClose` and the peel's pending
   close abort, and `recForPrepLink` emits its speculative `.link` with
   no `link_root`, which runs only fitting roots (call A) and is the
   one place the old prologue refusal can remain.
   A doc 47 peel's pending close transfers from the post-body refs it
   closes with. The two speculative closes (no `link_root`) transfer
   nothing. The finalize filter that admits entry guards compares
   against the glue-rebased window (`actual_anchor_nreg`), not the
   anchor proto's register count. Cost: one walk of the root's entry
   contract per validated close, amortised linear; the strongest-guard
   map reuses the recorder's scratch and the emitted guards and loads
   go through the recorder's normal budget and OOM handling.
   *As built (2026-12-11):* the implication check sorts the owed guards
   by ref and makes one pass over the recorder's IR, binary-searching
   each existing type guard's operand (O(IR · log contract), no map and
   no allocation past the reused `contract_scratch`). A contract guard
   over a slot the trace never touches leaves a load that nothing reads
   but its own entry check. Native gives such a slot no register or
   prologue load: `check_only` homes it in its own payload cell, the
   way doc 57's `pin_only` already did for pins (`nativegen_alloc`,
   `gatherReaders`, one pass over the IR for every slot). Measured cost
   on the board against 8bdb6fe (part 1 alone): geomean +0.241%. The
   rows are hot pass-through `.link` traces that now tag-check root
   slots they never touch on every hop (nsieve-bit-fp +2.91%: nsieve:51
   `.link -> 32`, 1.67M hops, +13 instructions a hop). A native `.link`
   hop enters the root through `linked_entry` → `body_entry`, which
   re-runs the root's own tag checks, so natively these are a second
   copy that only routes. Removing that copy is open (Outstanding).
2. *Tier 1a refuses before the body.* Every tier-1a entry of a trace
   that native would enter through its prologue checks
   `matchesFingerprint` after the inputs it needs are materialised and
   seeded and before the body, treating a miss as `prologue_fail`:
   `driveChain`'s candidates, the burst's call B continuation (call A
   already runs only a fitting root), and glue (`execGlueFlushed`
   already does). Without it a guard hoisted to the entry would run
   after the body on tier 1a: an entry-replay continuation would redo
   its prefix, and a committed one would restore a late record and
   report `committed_progress`, binding the int continuation to the
   float root's exit instead of recording the twin. A refusal before
   the body leaves the slab as it was, so `driveChain` tries the next
   candidate at the same pc under every materialization, not only
   `.at_resume_pc` (today a numeric-`for` loop-done walk ends at its
   first refusal). The loop-done flush runs lazily, at the first
   eligible candidate and at most once per walk; a walk that flushed
   and then ran out of candidates returns
   `.{ .completed = 0, .resume_pc = walk_pc }` instead of `null`, so its
   caller (interp ~9231) resumes past the loop rather than replaying
   the header over post-loop registers.
   *As built (2026-12-11).* `driveChain`'s tier-1a arm flushes once
   per walk (`walk_flushed`), checks `matchesFingerprint` after the
   seed and the flush, and charges a miss as an `.entry_refusal`
   receipt before trying the next candidate. Call B's miss sets the
   tail's charge kind to `.entry_refusal` and ends the burst, as
   native's `replayLedger` does for a `.link` owner's `prologue_fail`
   row (`break_burst`), so both tiers charge alike. A walk that
   flushed and found no candidate to run returns the post-loop result
   with no `glue_exit`: before part 2 a flush was always followed by a
   run, so that return never reached `tryRunGlueTier1a` either, and
   part 3 rewrites the glue lookup. Board against part 1b: geomean
   +0.015%. Only the two process-spawn rows moved (proc_pipe +1.15%,
   proc_capture −0.10%), since the change touches tier 1a alone.
   `just hashgate` 210/210 on both builds.
   One existing test changed its expectation, as finding 10 intends.
   "A committed continuation's progress serves the exit, so no twin
   records at P" pinned the tier-1a binding this part removes: the int
   continuation ran its committed int prefix for the float root's exit
   and bound through `committed_progress`. Tier 1a now refuses it
   before the body as native does, so a float twin records at `P` on
   both tiers. The test is now "a continuation that refuses the exit's
   types before its body leaves the exit to a twin at P", and its
   inspection, renamed `expectRefusalBindsTwin` from
   `expectProgressBinds`, holds both tiers to the native expectation
   and checks on tier 1a that a server at `P` agrees with the root's
   types. `committed_progress` itself keeps coverage: disabling it
   fails three item 9 tests.
   Tests (`trace_chain_test.zig`, "part 2"): a refused candidate hands
   the next one the slab, flushed once (the failed trace's flush is
   not idempotent, so a second flush shows in `r2`); a walk that every
   candidate refuses resumes past the loop with the final iteration
   kept; call B refuses a pass-through continuation that the inner's
   flush no longer fits (without the check the burst spins its whole
   hop budget). Each of the four mutations (no walk check, no call B
   check, no post-loop result, a flush per candidate) fails at least
   one of them.
3. *Glue splits by type.* A glue matches a live call only when its
   pops match, its ancestor window is valid, and its entry contract
   fits that window. Validity is checked per candidate before any slot
   is read, since sibling glues at one `(proto, post_pc)` may pop
   different depths: the depth covers the pops, each popped frame sits
   at its parent's base plus the pop's shift (the native wall's
   adjacency check), and `ancestor.base + actual_anchor_nreg` is within
   the slab's capacity. The fingerprint is then read at the ancestor's
   base (seeded slots are not in the contract). Every glue lookup takes
   the live slab and applies this match: `hasMatchingGlueForPops`
   (through `GlueArmCtx`, which gains the slab), `selectRunnableGlue`,
   `maybeArmGlueAfterDispatcherBurst`, `armGlueAfterLoopDone`,
   `consumeGlueBurst`'s chain arm and `tryRunGlueNative`. Where the
   window is not yet coherent the fingerprint waits for it:
   `tryRunGlueTier1a` checks that some glue passes pops and validity,
   flushes the loop's final iteration, then picks the most-hit valid
   sibling that fits (all of them are reconsidered, not one
   pre-selected winner). With none it resumes tier 0 at `post_pc` over
   the flushed slab, offering a recording there (`maybeArmGlueHere`),
   and gains the `mode` parameter so a recording armed in `.fast`
   returns `switch_mode_at = post_pc`, as `finishChainGlueExit` does.
   At a site whose slab is not yet flushed (the unflushed `.deopt`
   loop-done paths: interp ~9127, `enterLoopLane`,
   `maybeArmGlueAfterDispatcherBurst` and `consumeGlueBurst` through
   `armGlueAfterLoopDone` on `.deopt`) both the lookup and the
   recording admission match on pops and validity only, since the
   callee slots still hold the header's values. The loop-done arm such
   a site makes is therefore the stable, untyped pick, and a state of
   another type reaches its sibling through the native chain (part 4);
   the type split is admitted at the coherent sites that follow a flush
   (`.loop_done_linked`, `tryRunGlueNative`, `consumeGlueBurst`'s
   `prologue_fail` arm, `finishChainGlueExit`, `tryRunGlueTier1a` after
   its flush, `armAtCommittedResumeSlow`). A float state at a call site whose only glue
   is int-typed therefore records a float sibling there, bounded by
   `max_traces_per_anchor` as before.
   *As built (2026-12-11).* One lookup, `TraceState.findGlue(proto,
   post_pc, live, match, blackout)`, replaces `findMatchingGlueTrace`
   and `hasMatchingGlueForPops`. `GlueMatch` is `.untyped` or `.typed`.
   The live call is a `LiveCall.FrameCall` read off the frame stack, or
   a `LiveCall.PopsCall` built from `GlueArmCtx`'s collected pops (the
   context gains the slab and the match). `findGlue` takes either one
   generically and reads a frame only when a candidate's pops reach it.
   An eager copy of four frames per lookup measured +0.3% on
   globals_script. The capacity check uses `entrySlotBound(callee_nreg)`
   rather than `actual_anchor_nreg`, because it is the window every run
   reads: `execGlueFlushed`'s seed window and the native wall's bound,
   which covers the pushed target frame as well. On a miss,
   `GlueLookup.miss` names the furthest check a candidate reached, and
   `selectRunnableGlue` charges that check's decline counter. Its own
   adjacency and capacity walls are gone.
   Three corrections came from measuring. All three are behaviour-
   preserving in the board's counters, and each is general:
   - A run lookup (`selectRunnableGlue`) passes the doc 24 D8 blackout,
     so `findGlue` skips an allocating glue before reading its contract
     (miss `.blackout`, ranked before `.fingerprint`). A non-allocating
     sibling can then serve the call; before, the most-hit glue was
     picked and declined.
   - `consumeGlueBurst`'s `prologue_fail` arm searches for a sibling
     only when the decline was not the motion permission.
     `noteGluePrologueDecline` returns that (`motion_held`). The
     prologue refused before it read any state, and a type sibling with
     the same pops gets the same verdict. resident_phase takes 319,824
     such declines, and the typed search on each cost +1.6%. Part 4
     checks the contract before the motion wall, so a motion decline
     there means the glue fit, and the skip still holds.
   - The lookup and run paths take `GlueMeta` by pointer (`findGlue`,
     `selectRunnableGlue`, `execGlueFlushed`, the seed context,
     `noteGluePrologueDecline`, `armGlueTerminalLink`, and the
     `flushLimit`/`entrySlotBound` receivers). Copying it by value
     stalled the first field read on store forwarding.
   `execGlueFlushed`'s own contract check became a Safe-build assertion,
   since every caller selects through a typed lookup on the same slab.
   Repros: `codex_glue.lua` now records two glues, with 0 fingerprint
   declines and 33 native entries. Before, it recorded one glue, took
   991 fingerprint declines on tier 1a and 1,021 native entries.
   `pass.lua` stays at 36 native and 351 tier-1a entries.
   Board against part 2: geomean −0.034% (resident_many −1.30%,
   resident_phase −1.37%, records_script −0.13%, globals_script +0.19%,
   proc_capture +0.25%). globals_script pays about 28 instructions per
   tier-1a glue run (82,589 runs) for the validity checks. Against
   8bdb6fe: −0.125%. `just hashgate` 210/210 on both builds.
   Tests:
   - `trace_chain_test.zig`, "findGlue (… part 3)": a typed lookup
     picks the sibling the state fits and an untyped one the most-hit;
     a skewed frame layout, a window one slot past the register file
     and another caller pc are misses with their named check, and
     `fromPops` agrees with `fromFrames`; under the blackout an
     allocating glue is skipped for a non-allocating sibling, and is
     the miss when alone.
   - `interp_glue_test.zig`, "link contract part 3": the float/int
     call-site program, on both legs. With committed exits it reaches
     the glue through the exit-side glue seed. With them off, it
     reaches the glue through `tryRunGlueTier1a`, which no committed
     program does.
   Each mutation fails at least one of these tests: no typed check
   (the end-to-end test also trips the new assertion), no adjacency,
   no capacity (an out-of-bounds read), no blackout skip,
   `tryRunGlueTier1a` selecting untyped, and admitting untyped.
4. *Native glue chains type misses.* Today a glue's prologue runs the
   entry wall (`emitInlineGlueEnter`: the caller-pin walk, the shape
   walls, then the shift of `rdi`/`rsi` down to the ancestor's base),
   then `emitAbiPark`, the seed prologue, the hoisted tag guards and
   the heap subtype checks, and every failure after the caller-pin
   walk goes to `prologue_fail`. A glue's *contract checks* move to
   right after the caller-pin walk, before the shape walls (so a
   sibling's silence or glue-gate decline cannot shadow a fitting
   sibling behind it): for every unseeded `EntryGuard`, the full
   predicate (the tag; for `.table` and `.string` the object header's
   type as well; for a value pin the payload), read from the unshifted
   `rdi`/`rsi` at `slot - total_pop_shift`. A miss takes the
   `glue_caller_next` tail dispatch a caller-pin miss takes, with
   `rdi`/`rsi`/`rdx`/`rbx` untouched as that path requires. The checks
   outside the contract (array lanes, metatables, identity, carried
   pins the contract does not list) stay where they are and still
   fail to `prologue_fail`. `noteGluePrologueDecline`, which accounts
   declines for `--jit-stats`, is reordered to the native wall order
   (depth, the caller-pin walk, the contract, then the shape walls it
   now checks first as `blocked`) and attributes a contract miss to
   `fingerprint`, not `blackout`. `armGlueCallerChain` chains siblings that
   differ by type as it chains those that differ by caller. A
   loop-done exit's arm into a glue stays the one it first took; a
   state of another type reaches the sibling through the chain, never
   by re-arming the exit (doc 17 §B4.7 D1′ again). The chain bound
   (`MAX_GLUE_CALLER_CHAIN`) holds. *Not covered:* a seeded input's
   type follows a global or upvalue, and siblings can differ there
   (an int glue and a float glue over one global), but seeded slots
   are in no trace's contract, so neither lookup nor the chain sees
   them. That is pre-existing and shared by every seeded trace, loop
   roots included; TODO.md carries it.
   *As built (2026-12-11).* `boundary.GlueContract` (nativegen_boundary)
   is the one predicate. It names the guards the wall checks (every
   `EntryGuard` of a glue whose slot no active seed writes) and answers
   for the prologue whether the wall already proved a slot's [RV-1] tag
   and pin (`coversTag`) or its `.table`/`.string` header
   (`coversObject`). `emitEntryChecks`, the `.ptr` table loop and the
   string pin loop skip what it covers. Every entry of a glue page runs
   the wall (a glue page has no proven stubs), so a skipped check is
   never missing on any path. `emitContractCheck` emits the full
   predicate with r11 as the only scratch. `GlueContract.fits` answers
   the same question for the interpreter's decline attribution.
   Three corrections came from measuring:
   - The motion permission's universal part moved to the front of the
     wall, ahead of the depth check, instead of staying after the
     contract. It is the part that refuses every glue shape:
     `glue_ok == 0`, or a silent burst whose ledger holds rows. No
     sibling behind the glue could pass it, so it cannot shadow a
     fitting one. A held region declines there on every call:
     resident_many declines 47,868 times, and with the contract checks
     ahead of the permission each decline cost +146 instructions
     (+1.45% on the row). The shape-specific remainder (a non-1R1C
     glue's `silent_active == 0` and `glue_ok == 2`) stays after the
     contract. `noteGluePrologueDecline` follows the same order:
     the universal part (`blackout`, motion held), depth, the walk, the
     contract (`fingerprint`), the remainder and the unicode pin
     (`blackout`, motion held), then the remaining walls. So a motion
     decline still means the state was never read for that glue, and
     part 3's skip of the typed search holds.
   - Finalize lists each `(slot, type)` entry fact once. Two consumers'
     guards on one load (loop_ring's caller reads and stores `data`)
     had listed the table twice, and the wall checked it twice on every
     entry.
   - The prologue's `header.type == table` check on a `.ptr` slot is
     skipped when the wall proved it. Each table guard in the contract
     still costs one load the prologue repeats: the wall reads the
     payload into r11 before the shift, and the home load follows it.
   Repros, each a caller slot alternating type by phase at one call
   site (`--jit-native`; 20 phases of 100 calls): int ↔ float, table ↔
   string and a true ↔ false pin each go from 1,030 native entries and
   1,000 `blackout` declines (the wall off) to 42 entries and 0
   declines.
   Board against part 3: geomean −0.061% (resident_many −0.41%,
   resident_phase −0.43%, loop_ring_16 +0.17%, proc_pipe −3.78%,
   which is subprocess noise and swings both ways). Against 8bdb6fe:
   −0.186%. `just hashgate` 210/210 on both builds.
   Tests (`interp_glue_test.zig`, "link contract part 4"): the three
   phase programs (the pin one tests the flag after the call, so both
   phases share the call site) on both tiers (no `blackout` decline, at most two
   `fingerprint` declines, at least 1,900 hits, fewer than 100 native
   entries) and loop_ring's shape (each entry fact listed once). Each
   mutation fails at least one: the contract off, no header compare,
   no pin compare, `fits` always true, finalize keeping duplicates, and
   the universal `glue_ok` decline removed. Removing the universal
   silent-ledger decline fails no test. That 1R1C check had no test
   before either; TODO.md carries it.

   *Correction (2026-12-11, review round 16).* As first built,
   `noteGluePrologueDecline` re-derived the motion permission: it
   recomputed `glueMotionPerm` and read `silent_active != 0 and
   ledger_len != 0`. Both were wrong after the fact. The decline's own
   `prologue_fail` row is in the ledger by then, so every decline of a
   silent burst, a rowless contract miss included, read as motion held:
   it was counted `blackout` and the typed sibling search was skipped,
   so a resident ring whose state changed type never found or recorded
   its sibling. And the recomputed permission is not the `glue_ok` the
   episode latched. The wall now reports it: the universal part, the
   non-1R1C remainder and the unicode pin jump to a second tail that
   stamps `NativeResult.glue_motion_held = 1` and joins
   `prologue_fail`'s, which stamps 0 (one byte store on each decline,
   none on an entry). `decodeResult` carries it into `ExecResult` for
   a `prologue_fail` result only, and `noteGluePrologueDecline` reads
   it first and re-derives only the walls that follow from frame
   state. The remainder and the pin run after the contract has read
   the state; they still report motion held, and skipping the search
   after them is policy, not proof: the remainder depends on the
   glue's push count and the pin on the individual trace, so a sibling
   could in principle pass. Only the universal part guarantees every
   sibling declines. The `frame_ctl` check on
   `reg_top_pending` and `final_cut` is gone: `glue_ok` latches 0
   under either, so the flag covers them. Finalize's dedupe is one
   bit per `EntryGuardType` per window slot instead of a scan of the
   list. `GlueStats.sibling_searches` (`--jit-stats`
   `sibling-searches=`) counts the typed lookups a decline runs.
   Tests: a ring that goes resident on int state and is then entered
   with a float accumulator records a float glue with no `blackout`
   decline (the old ledger read restored fails it), and two helpers
   whose cycles go resident decline at least 400 times at the
   permission with zero sibling searches (the motion tail stamping 0
   fails it: 590 searches). The second reaches the wall through
   `glue_ok == 0`; a pending row in a silent burst is still untested
   (TODO.md). Board against part 4 as first built: geomean −0.010%
   (resident_many −0.55%, resident_phase −0.58%: the decline path no
   longer recomputes the permission). Hashgate 210/210.
5. *The run pick trusts a carried contract.* The hop top runs the
   link's recorded root without reading its contract iff the link has
   a `link_root` and that id resolves to a live `.loop` root at the
   header (by id, never through `linkArmRoot`'s fallback, and never
   because a root is the only one left). Part 1 makes that sound: the
   state reached the link through the contract's guards. Otherwise the
   run pick is `findFittingLoopTrace` as now. Fused results still
   resolve by the id that actually ran. This returns the exit_pressure
   cost 8bdb6fe added (+0.30% instructions).

   *As built (2026-12-11).* `TraceState.linkRecordedRoot` resolves a
   link's `link_root` by id and returns it only while it is a `.loop`
   root at that header; `linkArmRoot` is that or the untyped pick.
   `driveBurstCore`'s hop top takes the recorded root and reads no
   contract; without one it runs `findFittingLoopTrace` as before. A
   Safe build asserts the trusted root's contract against the live
   window at that point, so the whole suite and the hashgate's Debug
   leg witness part 1's claim (neither fired). exit_pressure −0.32%
   instructions against the round 16 tree; no other row moves. Tests:
   `linkRecordedRoot`'s four answers (recorded, speculative, an id at
   another header or naming a `.link`, retired), and a burst over two
   int roots the same state fits, where the recorded one runs although
   its sibling has ten times the hits, and the most-hit one runs after
   a speculative close or the recorded root's retirement. Both fail
   under their mutation (the hop top never trusting; the lookup falling
   back to the untyped pick).

   *The budget, measured after part 5 (2026-12-11).*
   - Board against 8bdb6fe: geomean −0.132% instructions. Rows outside
     ±0.1%: exit_pressure +1.60% (part 1's transferred guards and part
     1b's stubs, less this part's −0.32%), while_shortcircuit_probe
     +0.74%, loop_ring_16 +0.18%, globals_script +0.13%, sieve_int
     +0.13%; faster: resident_phase −3.49%, resident_many −3.24%,
     scimark-sparse −2.30%, nsieve-bit-fp −0.99%, scimark-fft −0.82%,
     resident_alternate −0.63%, records_script −0.58%, scimark-lu
     −0.45%, recursive-fib −0.37%, and six more under 0.3%. proc_pipe
     and proc_capture are subprocess noise. The geomean meets the
     budget; exit_pressure's row does not, and its cost is the
     topology rebuild's (TODO.md), which every guard a trace gains
     pays again.
   - Repros, mixed-type against all-int, native entries: `pass.lua` 36,
     the glue repro 33, int ↔ float / table ↔ string / pin 42 against
     36 all-int. Tier 1a enters once per call in both (2,000 against
     2,000).
   - The wide-contract benchmark is `bench/wide_contract.lua` (W typed
     locals read by a loop root, a pass-through continuation, M nests;
     a board row at W=32, M=60). At W=32 and M=300 the transfer's only
     visible symbol is 0.09% of the run (`perf`), so a close does not
     notice the contract's width. What the row does show is the cost
     of each further trace: `topologyView` and
     `trace_region_topology_build.build` are 54% of that run, and at
     W=2, M=60 the JIT run costs 203M instructions against tier 0's
     106M. That is TODO.md's topology entry, not this contract.

Budget: the board within ±0.1% instructions after part 5; `pass.lua`
and the glue repro at about the all-int entry count on both tiers; a
wide-contract benchmark (a loop root with 32 typed slots linked from a
pass-through continuation) records within 5% of the narrow one per
close.
Tests:
- the two repros on both tiers: entries, one continuation or glue per
  type, each armed to its validated root, and the armed-slot invariant;
- native glue chaining on a type miss: int ↔ float, table ↔ string,
  and a carried true ↔ false pin;
- the typed glue lookup's validity checks: a near-capacity call, and a
  live frame layout that differs from the recorded one;
- `tryRunGlueTier1a` when the loop's final iteration changes a guarded
  callee slot's type, and with two cached siblings whose lower-hit one
  is the fit; a sibling recording armed from it in `.fast` mode starts;
- each predicate mapping: `.number` lowered by the observed type,
  `.table` keeping metatables, value pins over a compare, and a weaker
  existing guard not suppressing a stronger one;
- a slot the trace never read; a computed value that implies the
  contract (no guard), a computed boolean under a value pin (a body
  guard), and a boxed one (the site's no-root outcome, no stray
  guard, the counter);
- a peel close; a speculative close (no transfer);
- tier 1a refusing a misfitting continuation before its body (no
  `committed_progress`), through `driveChain` and through call B;
- a numeric-`for` loop-done walk retrying past a refusal, flushing
  once; one whose every candidate refuses resumes past the loop with
  the final iteration's effects kept;
- RUN ≠ ARM at call A: a retired `link_root` and a speculative link
  both fall back to the fitting pick, and two overlapping roots whose
  hit ranking changes keep the recorded one.

**Part 1b: a native hop skips the checks its parent proved** (approved
2026-12-11, review round 15). Part 1 left a second
copy of the root's tag checks on every native `.link` hop (part 1's
"As built"). Doc 67 built the machinery to remove such copies and was
parked (2026-10-22) because its dry run proved none of the hot arms.
Two things changed. Part 1 puts the root's contract into the linking
trace's own entry checks, so the parent's exit now proves the root's
tags (exit_pressure's dry run: 65 of 65 `.link_terminal` arms, was 2).
And the remaining misses are two exclusions this part lifts or
narrows: a seeded child, and facts the prologue never checks.
nsieve-bit-fp's 8 `.link_terminal` misses under `-Djit-debug`
(`proven-miss:`) are all "child seeds", and the facts named are a
seeded slot's tag and a `step_up`. Part 1b is doc 67 P1 and P2 without
doc 67 §4.2: no guard moves into the prologue.

1. *Entry facts are exactly the prologue's checks.* `E(P)` is the
   [RV-1] tag rows and the invariant pins (`boundary.entryTag`,
   `entryPin`), over every slot, seeded ones included (they are
   checked after the seed, so they hold when the body starts).
   `entryFacts` stops listing `entryGuardHoisted` facts: no prologue
   checks a step or overflow guard today (§4.2 never landed), and a
   fact list that claims a check nothing runs would make `F(P, e)`
   unsound as soon as something trusts it. `entryGuardHoisted` stays,
   unused, for doc 67 if it is ever unparked. The exit lists keep the
   §5.1 transfer unchanged.
2. *The skippable requirement.* A slot is *skippable* on a page when
   no active seed writes it (`t.inputs[i].slot`) and, on a seeded
   page, it is below the anchor proto's register count, which only the
   seed's capacity check makes safe to read above. One predicate,
   `boundary.entrySkippable(t, seed_plan, nregs, slot)`, beside
   `entryTag`/`entryPin`, decides it for both `lower` and `factbuild`.
   `nregs` is passed in, read from the anchor proto only on the
   production path (`arena != null`), since hand-built self-framed test
   pages leave `anchor` undefined and get no stubs; there a seeded page
   has no skippable slot, so its order is today's. A page's proven
   requirement `R(c)` is the part of `E(c)` on skippable slots, stored
   beside the entry list in `PageFacts` (one more list; for an unseeded
   page it is the entry list itself). `buildChecked`'s pre-count and
   `BUDGET_BYTES` include it. A glue page has no tables and no proven
   stubs.
3. *Prologue order.* Today: glue entry wall, `emitAbiPark`, seed
   prologue, all [RV-1] checks, `snapshotBoxedTags`, home loads, heap
   structure checks. New, for every non-glue page: the checks on
   skippable slots first, then the label `proven`, then `emitAbiPark`,
   the seed prologue, the remaining checks (the other slots'),
   `snapshotBoxedTags`, homes and heap checks, unchanged. The order
   does not depend on whether the fact tables built (they are built
   after `lower`); a page whose tables failed has stubs that no arm
   targets. Glue pages keep today's order (part 4 reorders their
   contract checks separately). The moved checks are sound before the
   park and the seed: they read `rdi`/`rsi` in place and use no cell;
   the park only stores registers to cells; the seed writes only
   active seed slots, which are not skippable; the moved checks read
   only slots below the register count, which every frame push already
   guarantees fit the slab (`base + num_registers <= regCapacity()`);
   and `prologue_fail` reads `rdx`/`rbx` only (glue's wall already
   reaches it before the park).
   *Refusal priority changes, deliberately.* On a seeded page an entry
   that fails both a moved check and its seed now ends
   `prologue_fail`, not `seed_hash_decline` or
   `seed_capacity_decline`. Keeping seed-first priority would need
   either a second copy of the seed prologue in the proven path or a
   per-entry flag test on every seeded entry; both cost more than they
   protect. Neither outcome commits guest execution (a seed decline
   may have written dead scratch slots), and both are functions of the
   VM state, so this is deterministic. The type miss is the more basic
   refusal: this trace does not fit the state, so re-selecting it (the
   hash rerun a seed decline routes to, the dispatcher's H1 downgrade)
   would refuse again (part 2); another walk candidate may still fit,
   and `prologue_fail` continues the walk to it.
   A declined entry also no longer pays the seed. Tests cover the
   simultaneous failures (below).
4. *Proven stubs.* Beside `linked_entry` and `ordinary_entry`, every
   non-glue page with `shared_exit` gets `linked_proven_entry` (preset
   `linked_loop_done = 1`) and `ordinary_proven_entry` (preset 0).
   Each stores `entry_rbx` (what `body_entry` does first) and jumps to
   `proven`. A seeded page's proven entry runs the park, the seed and
   the remaining checks, so `stubEnterability` answers for a proven
   stub exactly as for the checked stub of the same entry kind.
5. *The arm funnel.* One function, `linkTarget(kind, child_c,
   proven) ?usize`, derives a slot's target: the proven stub when
   `proven`, else today's checked stub; null when that entry is
   missing. `armNativeLink`, silent promotion (`trace_link.zig` ~1945)
   and the identical re-arm and invalidation compares
   (`trace_native_registry.zig` ~1449, ~1478) all use it. `proven` is
   `provenKind(kind) and child_c has a proven stub and proves(F(parent,
   e), R(child))`, with `provenKind` the kinds `ArmKind.provenShape`
   names (`.link_terminal`, `.ordinary_guard`, `.sibling_handoff`,
   `.loop_done_linked`, `.region_bridge`); frame motion, exit-side
   adapters and glue dispatch keep their checked targets (doc 67 §7).
   `NativeLink` records `proven` as written. Identical republication:
   when the record has the same child and kind and
   `linkTarget(kind, child_c, l.proven)` (null is a mismatch) equals
   the slot, it is unchanged and `proves` does not run. Anything else,
   including a child recompiled under the same `*Trace` (new stub
   addresses, possibly no tables), is a changed relation: `proves` runs
   once, `l.proven` is updated, and a failed proof falls back to the
   checked stub rather than declining. `.sibling_handoff` keeps its
   exclusion from the unchanged path (its latch accounting).
   `proven_dry_run` becomes the live counter: arms, and arms that took
   a proven stub, per kind, in `--jit-stats`; `dbgProvenMiss` reports
   against `R(child)` and drops the "child seeds" reason.
   `hasArmedExitSide` and the ordinary-arm test against `shared_exit`
   are unchanged (exit-side arms are excluded; a proven target is not
   `shared_exit`).
6. *Soundness.* As doc 67 §6, per activation of a page `P`: a checked
   entry ran every check of `E(P)`; a proven-stub entry skipped only
   `R(P)`, which the arming exit's `F` proved when it jumped, and ran
   the rest. So `E(P)` holds when the body starts, and the body writes
   the slab only in exit materialization, which `exitWrites` lists. The
   heap structure checks always run. Determinism: the decision is a
   function of the two compiled pages and the arm event.

Cost: nothing per hop on a checked arm; on a proven arm the hop runs
the two stub stores and a jump instead of `R(child)`'s checks. Compile
time: the fact tables already exist; `proves` binary-searches the
exit's list for each required fact (O(|R| log |F|), plus the `exact`
lookups), once per changed relation. Budget: the board against 8bdb6fe
recovers part 1's +0.241% (within ±0.1%), nsieve-bit-fp's `.link` arms
into its root take the proven stub, and no row moves past ±0.1% on its
own account.

Tests, part 1b:
- the prologue order: a seeded and an unseeded page under
  `--dump-native`, `proven` after the skippable checks and before the
  park; a glue page unchanged;
- selection, for `.link_terminal`, `.ordinary_guard`,
  `.loop_done_linked`, `.region_bridge` and `.sibling_handoff`: a
  parent whose exit proves every `R(child)` fact arms the proven stub,
  including when it leaves the child's seeded slots unproven; one
  leaving a skippable slot unproven, or with a pin mismatch, keeps the
  checked one; the excluded kinds (`.exit_side`, `.ret_cont`,
  `.call_head`, `.glue_caller_next`) and glue endpoints always keep
  the checked target;
- a seeded child entered through its proven stub re-seeds and checks
  its seeded slots: a global changing type between hops declines;
- refusal priority: a seeded page failing a moved check and its seed at
  once ends `prologue_fail` without seeding, through a direct entry and
  a fused hop, with the routing and the counters that follow;
- capacity: a valid frame whose synthetic seed slots exceed the slab,
  through the checked and the proven entry (`seed_capacity_decline`);
- heap structure: a proven entry whose table lane, metatable or
  subtype check fails still ends `prologue_fail`;
- facts: an unhoisted `guard_step_up` or `guard_for_nov` appears in
  neither `E(P)` nor `F(P, e)`, and its body guard still exits
  (`nativegen_factbuild_test.zig`'s expectations of those facts
  change);
- chains: proven parent → proven child → proven grandchild, with the
  values compared against tier 0 and native without proven arms;
- consumers: silent promotion promotes a cycle of proven links;
  identical republication keeps the slot and does not re-run `proves`
  (counter); identical `.sibling_handoff` republication keeps its latch
  balanced; a child recompiled under the same `*Trace`, with and
  without tables, re-runs `proves` and falls back to checked when
  needed; re-arm to a different child, disarm and retirement reset the
  record;
- a mutation check: forcing `proves` true on an arm whose exit writes a
  slot with another type gives a wrong result or a crash in the
  selection test, so the test sees the check.

*As built (2026-12-11).* The predicate is `boundary.Skippable`
(`init(t, seed_plan, production)`, then `slot(s)`) rather than a
free function taking `nregs`; `lower` (`emitEntryChecks`, once for the
skippable part before `proven:` and once for the rest after the seed)
and `factbuild.build` construct it from the same arguments. The
counters are `ProvenArms` (`attempts`, `arms`, `proven` per kind;
`--jit-stats` "proven arms:"). One consumer the design missed: silent
promotion does not only derive a target at promotion, it rebuilds
`NativeLink` values from `PromotedEdge`s when it re-validates a set
(`promoteSet`, resident re-validation) and in `noteMembershipGrowth`.
Those literals had no `proven`, so their recomputed target was the
checked stub, which no longer matched a proven slot, and 49 tests lost
their silent promotion. `PromotedEdge` now carries `proven`, the
parked-proof compare includes it, and `noteMembershipGrowth` (and the
exit-side test that built edges the same way) reads the live record
through `NativePhysicalRegistry.linkAtCell` instead of building one.

Measured: the dry run's misses are gone (nsieve-bit-fp 8/8
`.link_terminal` arms proven, nsieve 4/4, exit_pressure 65/65). Board
(instructions) against part 1 (9aaf6cf + fa80ab8): geomean −0.346%,
nsieve-bit-fp −3.78%, proc_pipe −2.75%, resident_alternate −2.52%,
scimark-fft −2.46%, scimark-sparse −2.30%, resident_phase −2.30%; no
row worse. Against 8bdb6fe: −0.106%, so part 1's +0.241% is recovered
in full. Two rows stay above 8bdb6fe on part 1's account:
exit_pressure +1.91% (every one of its 65 arms is proven; the residue
is part 1's contract checks on its 13,325 dispatcher entries) and
while_shortcircuit_probe +0.70%. `just hashgate` 210/210.

Tests landed: the facts (`nativegen_factbuild_test.zig`: hoisted
guards in no list, the need list skipping seeded slots and slots above
the frame); selection for the five proven kinds, a seeded slot left
unproven, an exit without a list, an unproven tag, a child without a
proven stub or tables, and the excluded kinds `.ret_cont`,
`.call_head`, `.exit_side`, `.glue_caller_next`; identical
republication keeping its decision (an ordinary arm and a
`.sibling_handoff`), a recompiled child with and without tables,
tables appearing on the same stubs, retirement
(`trace_native_registry.zig`, "part 1b"); end to end, a continuation's
`.link` entering a seeded root proven while the global changes type,
and a `.link` from a parent that never touches a slot its root checks
(`interp_trace_test.zig`). Forcing `proves` true fails the
"cannot prove" selection test; making seeded slots skippable fails
the facts test. Neither end-to-end program is sensitive to those
mutations: once the root's input changes type the `.link` re-arms to
the sibling root its close validates, so no leg reaches an unsound
skip.

Added after the first commit: `CompiledTrace.runFromStub` enters a
page through one of its stubs, as an arm's jump does, so a native
test can pin what each entry checks. With it,
`nativegen_carriedheap_test.zig` covers the prologue order on a
production seeded page (the proven entry seeds once and computes what
the checked entry does; a wrong-typed skippable slot refuses the
checked entry with no seed call, under every seed outcome, which is
the deliberate refusal priority, while the proven entry seeds and
reaches the body; both seed declines end a proven entry before the
body), and `nativegen_arraywrite_test.zig` covers a heap structure
check (a frozen table refuses through the proven stub). Making no
slot skippable fails the first. Still open: a chain of three proven
`.link` pages and a promoted silent cycle asserted to hold proven
links. The test harness's tiering does not form the shape the CLI
does: three sequential loops in one outer loop give the CLI a six-page
native cycle with three proven `.link` hops (`--jit-stats`:
`link_terminal=3/3`, output identical to tier 0, committed exits on
and off), but only one in the harness's native leg. A `.link` page
linking straight into another `.link` page did not occur in the
programs tried. Under committed exits off, the loops' `loop_done_linked`
arms stay checked: the third loop's exit list says nothing about `a`,
which it never touches and the continuation checks (`proven-miss:
unproven tag ... untouched=4`), as the design intends.

Closed 2026-12-12. What differed was the recording threshold: the
harness records at `hotloop = 4`, which takes the outer loop first, and
at the CLI's 56 the harness's native leg forms the CLI's cycle. The test
"three proven .link hops close one native cycle, and a promoted silent
set holds them" runs that program at 56 on all ten legs and, on the
native ones, requires exactly three `.link_terminal` arms, all proven,
each cell holding its child's proven stub, into three different roots,
with each root's `.exit_side` arm reaching the next link's parent (one
cycle through six pages). In a Safe build each hop fused more than 2,500
times of the 3,000 outer trips, inside a promoted set
(`witness.silent_fusions`), and with promotion off the same three hops
fuse through rowed bursts with no silent count. Mutations: a
`PromotedEdge` that drops `proven` fails the silent count; `provenEligible`
forced false fails the arm count. Two things the design's list asked for
are not in it. "Native without proven arms" as a comparison leg: there is
no switch for it; the tier-1a legs run the same traces with no proven
entry, and tier 0 is the oracle. A `.link` page linking straight into
another `.link` page: no program forms one (a `.link` targets a root).
The committed-exits-off leg checks values only: without `--jit-stats`
the first two loops get no linked continuation there, so one `.link`
forms; the three seen earlier came from `--jit-stats`, whose coverage
accounting turns entry patching off (TODO.md).

### 6.16 One-shot traces commit (Phase 8)

Proposed 2026-12-12 and revised the same day after review round 19
(§12): **the design in force is "Revision after round 19" at the end of
this section.** Items 1–8 below are the first proposal, kept for the
reasoning; items 3, 4 and 7 are superseded, and the revision says by
what. §6.1 leaves function-head and
continuation-anchor traces (doc 44's one-shot family, closed by a
`.terminal`) on entry replay "until Phase 8", and the Phase 8 bullet
says they commit and that sibling handoff and head siblings go. Neither
says what a committed one-shot exit does or what serves it. This
section does.

**Where they stand.** Census over `bench/*.lua` (`--jit-stats`
"committed:", 2026-12-12): 281 of 350 traces commit. Refused: `head` 14,
`cont` 11 (this section), `glue` 21, `no_snapshot` 22 and
`multret_consumer` 1 (Phase 9), `precise` 0 (`trace_host_calls` is off
by default), `not_loop_closed` 0.

An experiment (the shape check in `commitShapeRefusal` relaxed to admit
a head or continuation anchor with a `.terminal` tail, nothing else
changed, then reverted) shows what already holds and what does not:

- tier 1a runs a branching head function and recursive `fib(24)` with
  tier 0's output, restoring 74,978 own-record exits in `fib`
  (`materializeExitRecord`, `exitWork`, `mergeEntryExits` and
  `restoreExit` read no loop anchor);
- the native tier runs the branching function, and panics on `fib` in
  `consumeDescentTerminalRow` ("terminal row kind outside the head
  grammar"): the head consumers have no committed arm;
- no exit is ever wanted: `attachWith` refuses every one-shot parent
  (`trace_shape`), so nothing serves a hot exit.

**What entry replay gives a one-shot trace today** (doc 44 D8–D12). A
failed guard leaves the registers at the entry pc, so the dispatcher
tries the anchor's other traces (`.next_candidate`, the sibling walk in
`finishPatchedWalk`), a hot failure asks for a sibling recorded from
the entry on the activation that failed every candidate
(`wants_head_sibling`), and a hot failing exit is patched to jump into
the sibling that completes the call (`sibling_handoff`,
`noteSiblingTerminal`). `fib` runs natively on that: the descender's
`n < 2` exit hands off to the base-case sibling, whose return pops
inline into the caller's continuation trace (347 dispatcher entries for
`fib(24)`).

**Design.**

1. **Admission.** `commitShapeRefusal` admits a head or continuation
   anchor whose last instruction is `.terminal`; `CommitRefusal.head`
   and `.cont` go. Per-exit eligibility is unchanged, so a one-shot
   trace with an exit inside an inlined frame stays entry replay
   (`no_snapshot`, Phase 9), and a precise one stays precise (item 8).
   The terminal is not an exit: its writeback and its frame motion
   (`self_call_interp`'s push, `return_interp`'s pop, `ret_cont`,
   `call_head`) do not change, as `.link` did not (§6.13).
2. **Exit state.** An own-record exit restores its record at `P` in the
   activation the trace ran in. After a native descent (D11) that is the
   leaf activation, which is where the registers the page holds belong
   and where entry replay resumes today. `completed` is 0 on every
   one-shot exit; the exit's progress is its work (`exitWork > 0`).
   A merged exit (§6.6: no snapshot point before it) and a prologue
   failure leave the entry state, as today.
3. **Consumers.** Each one-shot consumer gets the committed arm the
   loop consumers have: receipt (`onCommittedExitReceipt`), then the
   resume action at `P` (item 4), else tier 0 at `P`:
   - tier 1a and the native full path (`consumeEntryResult`'s committed
     arm has no anchor check and already runs);
   - `enterHeadNativeQuiet`;
   - `consumeHeadBurst` and `accountHeadIntermediateRow`: the head
     ledger grammar gains a `.committed` terminal row and `.exit_side`
     intermediate rows;
   - `consumeDescentTerminalRow`: a `.committed` row resumes the leaf at
     the record's pc, where a `.deopt` row resumes it at the entry pc.

   An own-record exit ends the walk: no `.next_candidate`, no
   `head_walk_fail` evidence, no `pending_descent_fail`, no head-sibling
   want, and the entry patch's strike count resets (the exit made
   progress). A merged exit keeps all of those (item 6).
4. **Hot own-record exits ride the exit side, and their child is a doc
   44 continuation trace at `P`.** A branch exit's record is `post` at
   the other successor, so it is never merged: `fib`'s `n < 2` exit
   restores at `return n`. What runs from there to the function's
   return is exactly a `.cont` recording: it closes at a depth-0 `ret`
   (`return_interp`, with the inline pop and `ret_cont`), a depth-0
   self-call, a host call, or a traced loop's `for_loop`
   (`backedge_interp`), and aborts on any other back-edge. So:
   - **Attachability** (`attachOwnRecord`, one-shot parent): complete
     provenance, depth 0, the anchor proto, not a multret consumer
     (rules 3 and 9), and `P` is not a loop header (`resume_header`: the
     loop's own root is offered there) and not the parent's own entry
     pc. The back-edge reach (`no_back_edge`) does not apply: the child
     closes at the function's terminal, not at a `.link`.
   - **Request.** `requestExitSideRecording` for a one-shot parent sets
     `pending_ret_anchor` (`resume_pc = P`, the frame's base and
     `call_seq`), which `maybeStartCont` consumes at `P`'s prologue in
     the same activation and records `.cont` at `contAnchorPc(P)`. The
     per-exit request budget (`ExitSideBudget.requests`, round 18)
     bounds it as it bounds a loop parent's.
   - **Target.** `exitSideTarget` accepts, for a one-shot parent, a
     `.terminal`-tailed trace anchored at `contAnchorPc(P)`, not
     precise: `{ resume_pc = P, entry_pc = P }`. Its anchor comparisons
     go through `entryPc`. Loop parents keep their three shapes and gain
     none.
   - **The child is an ordinary continuation anchor.** It takes a
     `jcont` entry patch at `P`, so tier 0 reaching `P` on any path
     enters it, it has the anchor's sibling population and gate, and a
     later exit bound for `P` finds it (`reviveExitSideAt`). A `P` that
     already is a post-call continuation anchor shares its traces.
   - **Arm.** `arm` admits `.exit_side` from a committed one-shot
     parent (today a one-shot parent carries only `sibling_handoff`,
     `ret_cont` and `call_head`). The adapter restores the record and
     jumps to the child's ordinary entry, as for a loop parent. The
     child's own terminal does the frame motion.
   - **Serving before recording** is §6.15 item 4's resume action:
     at `P`, the continuation traces there are tried through the
     one-shot entry (`oneShotGate`'s walk at the `jcont`), the one that
     completes binds, and only a `.wanted` exit nothing serves requests
     a recording.
5. **Loop-anchored `.terminal` tails** (trace stitching: a loop root
   that ends at a host call; `not_loop_closed`) stay refused in this
   increment. None is on the board. They take the same consumers
   (`enterHeadNativeQuiet` runs them) and convert in the increment
   after this one, with their sibling walk left the loop grammar's.

   **As built (2026-12-14, increment 2).** Admission, verdict, merge
   and the two finalize checks read `endsInTerminal()`, so a stitched
   root is a one-shot trace wherever commit asks. Its exits were entry
   replay before and are merged now, so no exit's state changes, and
   the counter block is the same with the increment and without it
   (128 runs). Four findings, the last three from review round 21:
   - A committed trace whose native page does not compile entered on
     tier 1a under native: the walk's native safety net skipped only
     entry-replay traces, from when Phase 1 had no native restore. A
     stitched root that bails in `proveKinds` would have gone from
     skipped to tier 1a by committing (92.4M instructions against
     21.4M). The walk now skips every trace but a precise one. On an
     ordinary committed loop that is a gain of its own: the link-peel
     abort fixture ran 61.1M instructions under native and runs 11.4M
     (tier 0: 9.5M). Its peel now opens only on the tier 1a leg, which
     is the leg the "doc 47 A" abort tests inspect; TODO.md holds the
     two `proveKinds` bails.
   - A stitched root is patched at commit, page or no page, and the
     patched entry ran it on tier 1a past the walk's skip. Under native
     `installPending` now compiles the page and suppresses the patch of
     a root without one (a precise root keeps it).
   - Tier 1a's sibling walk (`driveChainCandidates`) ran a same-anchor
     stitched root from another root's exit and took its terminal, with
     zero iterations completed, for "nothing ran". The iteration ran
     twice: `t.n` 8717 for 7500 on a loop whose slot turns float
     mid-run. Older than this doc. The walk skips `.terminal`-closed
     candidates, as the native walk already did.
   - Off x86-64 Linux, `--jit-native` now leaves every loop but a
     precise one on tier 0 (entry-replay loops already did). The
     warning and the help say so and name `--trace`. Not run on such a
     target.

   Noted and left: `arm` refuses `ordinary_guard`, `region_bridge` and
   `sibling_handoff` from a committed loop-anchored parent, a stitched
   root included, where it allowed them from the entry-replay one. No
   stitched root asks for one (0 attempts on the polymorphic programs,
   before and after), so nothing is widened without a case (Rule Z-8).
6. **Merged exits keep the sibling machinery, and its deletion moves to
   Phase 11.** A merged exit's state is the entry state, and the
   P-entry child of an exit at the entry is the anchor's own sibling:
   there is no adapter alternative to offer, which is what moved loops
   off anchor-entry arms (§6.13's follow-up). So for a committed
   one-shot parent:
   - a merged exit and a prologue failure return `.next_candidate`, feed
     `head_walk_fail`, and may set the head-sibling want, as today;
   - `arm` admits `sibling_handoff` from a committed one-shot parent on
     a merged exit only (`snap == 0`), where today it admits it from any
     pre-effect exit of an entry-replay parent. Loop parents keep
     refusing it.

   The Phase 8 bullet's "sibling handoff and head siblings are deleted
   only now" cannot hold: entry-replay traces remain until Phase 9
   converts the last shapes (glue, inlined frames, multret), and they
   use both. Deletion moves to Phase 11 with entry replay. Whether
   merged one-shot exits then keep a same-anchor arm or lose the merge
   (LuaJIT has neither: every guard has its own snapshot, and a type
   guard at the head exits to a side trace at pc 0) is decided there,
   measured on the polymorphic-head rows (`call_two_shapes`).
7. **Evidence that used to make siblings.** A branch exit of a head
   used to produce a head sibling (recorded from pc 0) and a handoff.
   Committed, it produces a continuation at `P` and an exit-side arm,
   and the anchor keeps one head trace per entry shape. The entry-patch
   retention rule (no retirement strikes while the anchor is below
   sibling capacity) reads merged exits only.
8. **Precise unification** (doc 45; `trace_host_calls`, off by default)
   is the increment after items 1–7 and 5: `precise` becomes
   `committed` with the coherent and `raise` outcomes (§6.9), the
   post-effect records, the eager `guard_gc` rule and the four
   `head_walk_fail` qualifiers the Phase 8 bullet lists. Nothing here
   depends on it.

**Budget.** The board (instructions) does not regress against the
commit before this section's first change, per the §8 rules; the
one-shot rows are named in the As-built note with their counts
(`fib`-shaped recursion must keep its native descent: self-call pushes,
self-ret pops and frame-link hits within 1% of today's).

**Tests.**
- admission: a head and a continuation trace commit; one with an
  inlined-frame exit does not (`no_snapshot`); `commitShapeRefusal`'s
  unit expectations change;
- parity on all ten legs for: a head whose branch exit fires hot (both
  polarities recorded first), a continuation whose branch exit fires
  hot, recursion with a base case (`fib`), mutual recursion, a head
  whose own-record exit follows a table store (the store is applied
  once), a head whose exit resumes at a loop header (refused,
  `resume_header`), and an exit after a native descent (the leaf
  resumes at `P`, pinned by a function whose leaf path differs from its
  entry path);
- each consumer's committed arm, driven on its own: quiet, burst (a
  `.committed` terminal after an `.exit_side` row), descent, full path,
  tier 1a;
- the exit side from a one-shot parent: wanted at `hotexit`, the
  request records a `.cont` at `contAnchorPc(P)` in the same
  activation, the commit binds, the native arm is `.exit_side` into the
  child's ordinary entry, and fusions are counted
  (`witness.fusions`); `tryside` gives up when the child aborts
  (`cont_backedge`);
- merged exits: the sibling walk, the head-sibling want and a
  `sibling_handoff` arm on a merged exit of a committed head
  (`call_two_shapes`'s shape); `arm` refuses `sibling_handoff` on an
  own-record exit;
- `fib(24)` natively: pushes, pops and frame-link hits against today's
  counts, and dispatcher entries no more than today's;
- mutations: resuming an own-record exit at the entry pc (wrong
  output); treating an own-record exit as `.next_candidate` (a store
  applied twice).

**Revision after round 19 (2026-12-12; the design in force).** The
review (§12) found that item 4 does not work for the exit it was built
around, and that item 3 regresses `fib` on its own:

- `fib`'s `n < 2` exit resumes at `P` = the `ret`. A `.cont` recording
  there has no body: `closeHeadTerminal` aborts `.self_terminal` when
  the terminal resumes at the trace's own entry pc, because tier 0
  would resume through the `jcont` patch it just left, and the return
  hooks refuse a `ret` resume pc for the same reason.
- inside a native descent every armed dispatch that is not frame motion
  is rewritten to the shared exit (`emitForcedYieldCheck`), only
  gate-approved `sibling_handoff` hops go rowless, and
  `consumeMotionTotals` panics on an exit-side record. An exit-side arm
  on the leaf's exit would end the descent at every base case: about
  75,000 dispatcher entries for `fib(24)` against 347.
- with branch exits on their own records and nothing serving them, the
  base-case sibling, its handoff and its 74,814 rowless hops are gone.

What the first proposal missed is that every exit of an ordinary
one-shot trace is exact under entry replay, a branch exit included, and
that this is the property doc 44's machine (sibling walk, head-sibling
want, handoff, rowless hops, the D12a descent-bottom pairing) is built
on. The registers are untouched until the terminal (tier 1a writes them
only there; the native page classes a loaded and stored slot
`.invariant`, `nativegen_alloc`). What can run before an exit (second
pass, finding F1) is:

| Op | Emitted | Before an exit? | Why replay from the entry is exact |
|---|---|---|---|
| `astore`/`hstore`/`gstore`/`ustore` after a heap load | sunk below every guard | no | not executed at the exit |
| the same with no earlier heap load in the trace | inline | yes | a pure write, idempotent (`trace_recorder` ~4092) |
| `astore_append` | inline | yes | the replay overwrites in bounds (`trace_recorder` ~4013); `exitIsPreEffect` keeps such an exit off handoff |
| `sgm_setpos` | sunk | no | not executed at the exit |
| `tnew`, `tset`, `tclone`, `tfreeze`, `tinsert`, `tremove`, `tmove`, `tsort`, `tsetmt`, `sencode` | precise only (`needs_precise`) | not in an ordinary trace | |
| `call_host` | loop-anchored precise only | not in a one-shot trace | |

Committing at `P` gives that up to save tier 0 one function prefix, and
then needs a second machine to get back what it gave up. So:

R1. **Admission** is item 1's: a head or continuation anchor with a
    `.terminal` tail passes `commitShapeRefusal`. One without it is
    refused (`CommitRefusal.head`/`.cont` stay for that, fail closed).
R2. **Every exit of a committed one-shot trace is merged.**
    `mergeEntryExits` on a one-shot trace clears `snap` on every exit
    site: no snapshot point, no producer rule (the writeback φ rows of
    a one-shot trace update nothing before the terminal), `post`
    records included. The per-exit record rules of `commitEligibleWith`
    (`no_snapshot`, `own_effect`, the store rules, `multret_consumer`)
    are about restoring a record and do not run for a one-shot trace:
    none of its exits restores one. The records are then unnamed, and
    the store is compacted back to the ordinal records as it is for a
    trace that does not commit, so the page and its memory are what
    they are today. Loop traces keep §6.6's rule unchanged.
R3. **The exactness is checked, not assumed.** `commitVerdict` refuses
    a one-shot trace (`CommitRefusal.one_shot_record`) when an
    `.effect`-class instruction other than `astore_append` sits before
    an exit site in instruction order: that is the table above as a
    predicate, and a new inline effect the recorder learns to emit
    fails it until someone decides. No trace recorded today is refused
    by it. Such a trace keeps entry replay, which is what it would have
    had.

    Follow-up (review of increment 1, 2026-12-13): two things here were
    wrong. A trace recorded today is refused: a head that steps two
    gmatch iterators sinks two `sgm_setpos`, the second an exit site
    after the first's effect. And the predicate missed a case: the sunk
    `sgm_setpos` is the one store that can exit (bad layout), and after
    a sunk read-modify-write (`t.n = t.n + 1` before the iterator step)
    its exit would replay that store; a flush store is not
    `.effect`-class, so the trace committed. `oneShotVerdict` now has a
    second rule: an exit site that is itself a state effect is refused
    after any store (`isStateEffectOp`). A store before a guard stays
    admitted, on the recorder's discipline (inline only when a pure
    write, sunk below the last guard otherwise). The refused traces run
    exactly as before, and the hazard is the entry-replay one they had
    before §6.16. Round 20's confirmation pass reproduced it (a frozen
    state; a store through a table that is the state on a later run),
    with four more wrong results around the cursor cell and one around
    a `_G` alias, all with committed exits off as well. They are fixed
    in the recorder (§12, round 20 confirmation), which also makes the
    `sgm_setpos` exit unreachable; the second rule stays, fail closed.
R4. **Nothing on the one-shot paths may read the mode where it means
    the exit.** With R2 a committed one-shot exit is
    `exitReplaysEntry` by construction, and the second pass found no
    one-shot path that branches on the mode for a merged exit: `arm`
    already admits a one-shot parent that is not entry replay for
    `ret_cont`, `call_head` and `sibling_handoff`; the native stub
    picks the ordinary deopt tail per exit (`nativegen` ~3447);
    `nativegen_restore.build` returns null without own-record exits;
    tier 1a returns `.normal`. So this is verification: each consumer
    (`enterHeadNativeQuiet`, `consumeHeadBurst`, the descent consumers,
    `consumeEntryResult`, `finishPatchedWalk`, the lane) gets a
    Safe-build assert that a zero exit of a committed one-shot trace
    replays the entry, and no new branch. `exitIsPreEffect` and
    `siblingHandoffEligible` are not touched (finding F2: they ask
    whether an inline effect precedes the exit, which merging does not
    change; replacing them with `exitReplaysEntry` would make an exit
    after an inline store handoff-eligible). `assertGuardsFirst` keeps
    skipping one-shot shapes: it guards `own_effect`, which no merged
    exit can hit.

    As built (2026-12-13): the asserts sit at the five places that read
    a one-shot row or zero exit (`accountHeadIntermediateRow`,
    `consumeHeadBurst`, `consumeDescentTerminalRow`,
    `enterHeadNativeQuiet`, `consumeEntryResult`); `finishPatchedWalk`
    and the lane reach those and have none of their own. Rowless
    sibling hops write no row to check, so `arm` asserts at arm time
    that a `sibling_handoff` slot of a committed one-shot parent
    replays the entry. One place owns the merge: `mergeEntryExits`
    clears the names, and `settleCommitted` clears them itself only for
    a trace that does not commit.
R5. **Own-record exits on one-shot traces arrive with precise
    unification** (item 8), for precise traces only: their exits after
    an effect already resume at their snapshot's pc, every head
    consumer already has that arm (`precise_resume`, the
    `precise_deopt` row, `resume_tier0(snap.resume_pc)`), and no side
    trace serves them (doc 45 suppresses `wants_side_trace`).
    Unification renames those arms to the committed own-record ones and
    keeps their receipts striking as they do today (`onSideExitReceipt`;
    a renamed committed receipt that always "worked" would never gate a
    head whose exit fires on every call, finding G). Ordinary one-shot
    traces stay all-merged, and R3's refusal stays, until R6.
R6. **Serving a one-shot own-record exit (item 4) moves behind Phase
    9, as a prerequisite of Phase 10.** It is needed when stores stop
    being sunk and stop being replay-exact by construction: an exit
    after a store can then not replay the entry, and a hot one needs a
    child at `P`. It needs what the review listed, and most of it is
    frame work that Phase 9 builds: a child for a `P` that is a `ret`
    (a terminal-only page), an exit-side hop that stays rowless inside
    a descent, the lane's `exit_side_ok`, the head-burst grammar after
    an `.exit_side` row (never `.next_candidate` once a record is
    restored), a source on the pending anchor so the commit binds, the
    lifecycle sites that key on a raw `P`, the recording refusals, and
    a thrash rule for a head whose exit fires on every call with no
    child. Item 4 stays as the sketch; those findings are its
    requirements (§12 round 19, findings A–H).
R7. **Deletion of sibling handoff and head siblings moves to Phase 11**
    (item 6's conclusion stands; its "no adapter alternative" argument
    is replaced by the paragraph above: entry-coherent exits are what
    the one-shot machine serves, and they stay).

Items 5 (loop-anchored `.terminal` tails) and 8 (precise unification)
stand, in that order after this increment.

**Budget (revised).** No behaviour changes, so the bar is equality, not
"no regression". Committed exits on against off also flips every loop
trace, so that comparison isolates this change only on loop-free
programs; the rest is compared before and after the change, with the
switch on both times:

- loop-free (`fib(24)`, mutual recursion), on against off, in a test:
  trace count, dispatcher entries, self-call pushes, self-ret pops,
  frame-link arms and hits, rowless sibling hits and `sibling_handoff`
  arms are the same numbers;
- before and after, by script: the whole `--jit-stats` event-counter
  block of every `bench/*.lua` row with a one-shot trace is identical
  but for the "committed:" census line and the lines derived from it,
  and no board row's instruction count moves beyond what an unrelated
  commit moves it.

**Tests (revised).**
- admission: a head and a continuation trace commit with every exit
  merged (`entry-merged = n/n`), including a branch exit, an exit after
  a sunk store, an exit after a writeback φ's producer, an exit inside
  an inlined frame and a `guard_gc`; a head anchor without a
  `.terminal` tail is refused; `commitShapeRefusal`'s unit expectations
  change; a hand-built one-shot trace with an exit after a `tset` is
  refused `one_shot_record`, and one with an exit after an
  `astore_append` commits;
- loop traces: `mergeEntryExits` and `commitVerdict` give what they
  gave (the existing tests);
- the loop-free equality above, in one test;
- the existing doc 44 tests (head and continuation recording, D8/D10
  siblings and wants, D11 descent, D12a pairing, D12c pops, stitching)
  run with committed exits on, the default, and pass;
- all ten legs: a head with an inline `astore_append` before a branch
  exit (the append lands once, and the exit arms no handoff); a head
  with an inline pure-write store before a branch (the same); a head
  whose exit follows a sunk store (applied once);
- a committed one-shot trace round-trips through serialization;
- mutations: `arm` refusing `sibling_handoff` on a committed head
  (`fib`'s rowless hops go to zero); `mergeEntryExits` leaving a
  one-shot branch exit on its record (the Safe-build asserts of R4
  fire).

### 6.17 Precise unification (Phase 8)

Proposed 2026-12-14. §6.16 item 8 and R5 say doc 45's precise mode
becomes `committed`; the Phase 8 bullet lists what moves with it. This
section says how, in increments that each leave one model where there
were two.

**Where precise stands.** It is a default population, not only
`trace_host_calls`: `new_table` and the `canPromotePrecise` ops abort
`.needs_precise` and the anchor re-records precise. On the board:
binary-trees 2 of 9 traces (depth 10), tbl_ops 2 of 2, both compiled
natively.
(The "precise 0" of §6.16's census counted `bench/*.lua` only.)

| | precise (doc 45) | committed (doc 89) |
|---|---|---|
| Records | full window, one per bytecode, built eagerly (`snapBoundary`), in `TraceCode.snapshots` | sparse (`.def` slots live at `P`), built when a bytecode reaches an exit site (`commitExitSnap`, `addPostExitSnap`), in `exit_snapshots` |
| Named by | `ins.snap` on every body op; every non-`.undef` slot captured, loaded ones included | `ins.snap` on every exit-site op; 0 is merged |
| Effects | inline, in guest order; no sunk store may exist | sunk below the guards; a record applies the earlier bytecodes' (`appliesAtExit`) |
| Entry | every window slot force-loaded, then an eager `guard_gc` | lazy loads; `guard_gc` before the first allocating op |
| Optimizer | never (`tropt.dupe`) | `tropt`, records are liveness roots |
| Tier 1a exit | `materializeSnapshot`; `.precise_resume` or `.precise_error` | `materializeExitRecord`; `.committed` when the record did work |
| Native exit | one inline materializer per snapshot (`emitPreciseSnapshotFlush`, 1,024-store budget, bails to tier 1a over it) | the shared trampoline and `restoreExit` over a descriptor |
| Host call | coherent records `C_B`, `C_B+1` (no vector) | none (`validateSparse` rejects `coherent`) |
| Failure of a helper | raises at the record's pc, no receipt | none: no committed trace holds a raising op |
| Consumers | own arms (`precise_resume`, `precise_deopt` rows); never chained into, armed only as a one-shot parent, no side trace, receipts strike | chains, arms, exit side |

`requiresPreciseSnapshot` plus `guard_gc` is `isExitSiteOp`: the two
modes already agree on which ops exit. What differs is the record, who
restores it, and what the consumers allow.

**Design.** A bug fix, then three increments (revised 2026-12-14 after
round 22: the first draft had five, and split the record store from
its native restore, which cannot stand alone). Each increment deletes
the precise half of some rows of the table; none adds a second copy of
anything.

P0. **A bug precise has today** (found in round 22; fixed first, on its
    own). `recTablePack` emits `tnew` and then pins each argument
    (`pinAnyValRef`: the type guard on the loaded value, when nothing
    earlier in the iteration guarded it). Such a guard exits through the bytecode's boundary record, tier 0 runs
    `table.pack` again, and the abandoned table has taken an object id
    that `tostring` shows: every later id in the program is one higher
    than tier 0's. The fix is the rule ordinary recordings already
    keep (`own_effect`, guards first): the pins are emitted before the
    `tnew`. `recSetList` has the same order (pins between its `tset`s);
    replay is exact there (same keys and values into a bound table, no
    allocation), and it takes the same reorder so that P3's rule needs
    no exemption for it.

P1. **One record store, one restore.** Records and the code that
    restores them are one contract (a sparse record is complete only
    together with the carried-home rows of §6.4), so they move
    together, on both tiers. The mode, the exit reasons and every
    consumer stay.

    *Recorder.* A precise recording opens its bytecodes with
    `exitBoundary` and its exit sites commit the boundary record as a
    committed recording's do (`commitExitSnap`). The stamping in `emit`
    is unconditional for a precise recording: `--jit-no-committed-exits`
    selects how an ordinary recording exits, and a precise one has no
    other way to exit. `snapBoundary`, `Builder.add`,
    `trace_snapshot.validate`, `TraceCode.snapshots` and
    `snapshot_slots` go. What a precise record is:
    - *A boundary record*, resuming at its own bytecode with the state
      before it, except `C_B+1`, which resumes past the call and is
      built `post = true` (it is `post == false` today,
      trace_snapshot.zig `addCoherent`; nothing reads the bit on a
      coherent record until Phase 10 sinks stores). No branch retarget
      (§6.6's `post` on a taken branch stays a non-precise rule).
    - *Sparse.* It names the slots `.def` at the boundary and live at
      `P`. A slot the recording only loaded is `.input` and is not
      named; where its current value is depends on the tier, and each
      restore below says how it reaches the window.
    - *Coherent for host ops.* `addCoherent` records go into the same
      builder, and `validateSparse` admits a coherent record with an
      empty vector; `hostPlacementValid` keeps deciding where one may
      sit. `recHostCall` commits the boundary record `S_B` for
      `guard_native` (`commitExitSnap`, as any exit site), and names
      `C_B` for `call_host` and `C_B+1` for `guard_host_epoch` and the
      `host_result`s through the override `cur_snap` is today (a
      record `emit` stamps in place of the boundary's, set and cleared
      by `recHostCall` and `pending_host`). `HostCallSite.preflush_snap`
      goes: `guard_native.snap` is the preflush record. `hostRunLen`
      loses only its comparison of the two; it keeps the op order, the
      register bounds, and that `C_B` resumes at the call and `C_B+1`
      after it (an epoch exit resuming at the call would run the
      callback twice).
    - *Mandatory.* The fail-soft paths of an ordinary recording are
      hard for a precise one, at the point the record is refused:
      `exit_snap_exhausted`, `exit_ord_overflow`, an inlined frame and
      finalize's drops (`trace_finalize.zig` ~303, ~518–544) abort
      `.snapshot_limit` or fail the candidate
      (`InvalidSnapshotMetadata`). One fail-soft case becomes eligible
      instead: a proto with no liveness table (`bc_liveness.compute`
      gives up on a large proto, and `exitBoundary` opens no boundary
      then). Precise records such a proto today, so a precise boundary
      needs no liveness row: the record names every `.def` slot, as
      `commitExitSnap` already does for a non-maskable proto. The
      check's domain is every `isExitSiteOp` instruction with an
      ordinal (today: `requiresPreciseSnapshot` ops after the eager
      `guard_gc`), and it runs before P2's one-shot merge clears a
      name.
      `exitBoundary`'s two other bails cannot occur (a precise
      recording never inlines, so the frame and the register count are
      the anchor's; `pc == 0` is a synthetic test drive), and are
      asserted.

    *Tier 1a.* The precise tail and the host preflush call
    `materializeExitRecord`. No sunk store exists, and the function
    does not look for one: its scan of the instructions after the site
    is skipped for a trace finalize found no sunk store in (a per-trace
    fact), so a preflush costs its record's slots, not the body's
    length per call. `.input` slots are current in `regs`: tier 1a writes the
    window at `.loop`, at the preflush and in `call_host`, and
    `host_result` reads it back.

    *Native.* A precise page's exits go through the shared trampoline
    and `restoreExit`; `emitPreciseSnapshotFlush` and
    `PRECISE_FLUSH_STORE_MAX` go. After the first back-edge a carried
    slot's value is in its home and the slab is stale; the full window
    flushed it, and under sparse records §6.4's step 2 does
    (`carriedHomeRow`: a carried slot the record does not name, live at
    the resume pc or on a non-maskable proto, is written from its
    home). `nativegen_restore.build` builds a precise trace's
    descriptors (rows for a sparse record, none for a coherent one).
    Added to the restore, all three §6.9's:
    - *raise*: the stub of a raising op stamps its status and takes a
      second page tail into the trampoline. `restoreExit` restores the
      record and leaves `runtime_error` as stamped (it zeroes it
      today), and the tail reports the raise.
    - *coherent*: a coherent record restores nothing, not even carried
      homes. Its window was made current by the preflush and then
      written by the callback. `carriedHomeRow` answers false for a
      coherent record, so the in-place update gate, the descriptor and
      the adapters still agree.
    - *the host preflush* (`guard_native` on a pass) applies `S_B`'s
      rows and carries on into `call_host`. It writes the record's
      slots and the carried-home rows, so every slot tier 0 may read
      at `B` is in the window before the callback can read it,
      collect, or fail. A slot dead at `B` is not written, and the
      frame is masked there (doc 61's contract, the one every
      committed exit has). The exit trampoline cannot be reused as it
      is (it is entered by a jump, assumes no return address, and ends
      in `shared_exit`), and `restoreExit` is an exit (it reads
      `result.exit_instr`, counts `fired`, writes `snapshot_id`, zeroes
      `runtime_error`). So: a second trampoline entry that is called
      and returns, saving and restoring the caller-saved registers
      around the call; and the row-applying core of `restoreExit`
      split out, taking the descriptor entry as an argument and
      writing nothing but the window. A preflush stamps no exit
      reason, no `completed`, no ledger row and no `fired` count: it
      is not an exit, and `restores` in `--jit-stats` does not count
      it.
    The restore machinery that keys on `deopt_mode == .committed`
    (`build`'s assert and its call at nativegen.zig ~310,
    `committedExit`, `extendCommittedLiveness`, the in-place update
    gate and `firstExit` (nativegen_alloc.zig ~2841), the stub choice
    at nativegen.zig ~3490, and ~238, ~3695) reads one predicate,
    `TraceCode.restoresRecords()`: committed or precise in this
    increment, the mode test again after P2. The exclusions stay on
    the mode (P2 renames them); the two that test
    `exit_snapshots.len` and would flip now that a precise trace has
    records (`nativegen_exitloc` ~37, `nativegen_factbuild` ~139: no
    exit-location map, no exit lists) already test the mode; a third
    excludes precise only because `exitSnapIdx` is null without
    `exit_snap_by_ord` (`classifyBridgeCandidate`, which feeds
    `bridge_cand` and `siblingHandoffEligible`) and takes the mode
    test explicitly. Every `exitSnapIdx` caller is checked for the
    same.
    For a precise trace "this exit restores its record" is `snap != 0`
    minus one set, not `exitWork > 0` (below, P2). The set is the
    pre-effect branch exits of a one-shot precise trace
    (`isPrecisePreEffectBranchExit`): it moves to `trace_exit_attach`
    as the one classifier (reading `exit_snapshots`), `committedExit`
    and the descriptor exclude it, and the page keeps its staged slot
    and `deopt_exit` for it. Tier 1a keeps restoring that record until
    P2, as it does today.

    Expected: outputs identical. The counter block identical apart
    from the snapshot sizes and the `committed native:` and `hot
    committed exit` lines of `--jit-stats`, which now count precise
    pages' descriptors and restores. A page over the old store budget
    compiles (counted), and the D6 slab-permutation shape, refused by
    the materializer, is restored through the descriptor's
    `slab_moves`.
P2. **One mode.** Finalize gives a precise recording `deopt_mode =
    .committed` and sets `TraceCode.inline_effects`: recorded with
    effects in guest order, so no sunk stores, and an exit after an
    effect is on its own record. `precise` leaves `DeoptMode`.
    `--jit-no-committed-exits` does not apply to such a trace, and
    commit is mandatory for it: a refusal is a recording abort, never
    a fall back to entry replay (`settleCommitted` clearing every
    `snap` would replay inline effects). `commitVerdict`'s own-effect
    rule does not run for it in this increment (P3 brings the rule
    such a recording obeys); `validateSparse` and the mandatory-record
    check do. The wire format is bumped twice, at P1
    (`TraceCode.snapshots` leaves the schema) and here:
    `DeoptMode.precise`, `ExitReason.precise_resume`/`precise_error`
    and `LedgerKind.precise_deopt`/`precise_error` are retired, their
    numbers not reused, a file of an older version is refused by the
    version check as any is, and `viz/src/gen/generated.ts` is
    regenerated. The
    executor reports `.committed` for `.precise_resume` and the raise
    outcome for `.precise_error`; the `.precise_deopt` and
    `.precise_error` ledger rows become the committed row and its raise
    form. Then, site by site:
    - *Which exits restore.* In an `inline_effects` trace an exit
      restores its record exactly when it names one (`snap != 0`).
      `exitRestoresRecord`'s `exitWork > 0` is wrong for it: a boundary
      record at the iteration's first bytecode has zero work, and is
      entry replay only because `own_effect` forbids an effect before
      such an exit. With inline effects (a loop whose first bytecode is
      a host call, a `table.pack`, a `tnew` then `tset`) replay would
      run the effect again and drop a raise. The one classifier
      (`exitRestoresRecord`, hence `exitReplaysEntry`, `committedExit`
      and the tier-1a tail) takes the fact.
    - *Merging: none new.* `mergeEntryExits` does not run over an
      `inline_effects` loop: every exit keeps its record, as today.
      Its rule is by ordinal (`ins.ord > sp.ord`) and leans on
      `own_effect`; here `guard_host_epoch` and `host_result` share
      `call_host`'s ordinal, and `guard_native` is neutral yet its
      record is the preflush's, so the rule would merge exits a call
      precedes. A one-shot `inline_effects` trace merges exactly
      P1's set (a branch guard at the entry pc with no effect and no
      string allocation before it): finalize clears those exits'
      `snap`, on both tiers. Native is unchanged by that (the staged
      slot and `deopt_exit` it has today), and `arm`'s
      `sibling_handoff` rule for such a parent becomes "a merged
      exit": no record, with an ordinal (the eager `guard_gc` has
      neither, and its stub bypasses the slot). Tier 1a changes: it restores these records and
      reports `.precise_resume` today, and reports `.normal` at the
      entry pc after, the head exit path native takes (which may ask
      for a sibling recording). That is the one behaviour change of
      P2, on the `--trace` leg only, and the two tiers agreeing is the
      reason for it. R2's merge-all and R3 do not run for the trace.
      Merging the pre-effect exits of an effect loop is a
      later lift: it turns restores into anchor exits, which moves
      counters and opens the anchor-entry consumers, so it is measured
      alone, with a rule by instruction index.
    - *Failures.* `strFailure`'s mode test becomes `inline_effects`,
      and so does native's choice of the raise stub (nativegen.zig
      ~3441).
      An ordinary trace keeps discard-and-replay for a failed helper
      (tier 0 retries the bytecode and raises there), and glue and
      commit-refused traces have no record to raise at.
    - *Dispatcher arms.* The four precise consumers (interp.zig: the
      head burst ~7197, the pushed descent ~7474, the quiet lane
      ~7689, the full path ~8741) are keyed on the retired reasons and
      rows. They stay, as the `inline_effects` branch of the
      `.committed` reason and row and of the raise form, tested before
      the ordinary committed arm, with their receipt, the directive
      each returns today for a record that resumes at the entry pc
      (`.next_candidate` in the head burst and the full path,
      `.resume_frame_motion` in the pushed descent, whose walk belongs
      to another activation) and the host-blacklist and lane-evict
      hooks. `consumeCommittedExit` is never reached for such a
      trace: the loop lane's fast path (`loopLaneLeanCommitted`, which
      takes any `.committed` exit there and would assert on a
      zero-work record) excludes `inline_effects` traces, and the ordinary arm's assert
      that no one-shot trace restores a record (~8846) becomes "a
      one-shot trace that does is `inline_effects`". The raise form is
      a reason and a row kind of its own under a mode-neutral name
      (`ExitReason.raise`, `LedgerKind.raise`, new numbers in the
      second wire bump); `runtime_error` alone never tells a raise
      from a resume.
    - *Receipts* (R5). A record restored out of an `inline_effects`
      trace keeps the receipt it has today (`onSideExitReceipt`,
      striking), asks for no exit-side child and no side trace, and
      keeps the host-blacklist and widen-eviction hooks. The committed
      receipt (`onCommittedExitReceipt`, `committedExitWorked`) is not
      used for it until a child can serve the exit (R6 for one-shot
      parents; for loops, a lift).
    - *The exclusions keep their meaning under the new name.* Each
      `deopt_mode == .precise` test outside the executor becomes
      `inline_effects`: never chained into (`driveChainCandidates`,
      `runLinkedBurst`'s inner pick), `findLinkTrace`, `arm`'s child
      and parent rules (trace_link.zig ~3163, ~3591, ~4117), the
      exit-adapter child, the region provenance edge, the loop-done
      fast consumer and the precise loop `.normal` arm (interp.zig
      ~8962), the A1' ordinary probe, the anchor walk's tier-1a entry
      of a page-less trace (interp.zig ~14693: an effect trace native
      cannot prove still runs on tier 1a), the one-shot native decline,
      `assertOneShotReplays`' exemption, trace.zig ~3213,
      trace_exit_attach.zig ~384, and the native ones
      (`nativegen_exitloc`, `nativegen_factbuild`, nativegen_alloc.zig
      ~813/~1282/~1533/~2713, `nativegen_prove`'s kind rule and its
      precise-only op admissions). Lifting one is a separate change
      with its own soundness argument and measurement; none is part of
      this section.
    `CommitRefusal.precise` goes from the census; `commitShapeRefusal`
    refuses nothing for the mode. Acceptance: `rg '\.precise\b' src`
    finds `rec.precise`, the outcome and reason names that were not
    part of the mode, and nothing else.

    Expected: outputs identical; the counter block identical apart
    from the census line, the renamed outcomes, and on tier 1a the
    one-shot pre-effect exits above.
P3. **The recorder's two entry rules become one.** Three changes,
    landed separately, each measured on the precise rows.
    - *`guard_gc`*: a precise recording takes the lazy guard, and
      `recHostCall` calls `ensureAllocGuard` before its `guard_native`
      (a host call can allocate or collect before the first
      `emitAlloc`, and finalize wants `guard_native` right before
      `call_host`); the `aux == 0` case then exists only with host
      sites (Phase 7, D8). Finalize's demand for a `guard_gc` in every
      precise trace relaxes to the ordinary one: exactly when the
      trace allocates or holds a host site. A precise trace with
      neither loses the exit its `aux == 0` guard takes every
      iteration under `gc_stress`, as ordinary traces have none: a
      counter change on the stress legs, on both tiers at once.
      D8's proof leans on `assertGuardsFirst`, which skips precise
      today: it runs for an `inline_effects` recording too, asserting
      the guard precedes every effect and allocation of its own
      bytecode.
    - *Forced loads*: `beginPreciseInner`'s load of every slot goes; a
      sparse record does not need them. A load nothing reads is
      already kind `.none` natively, so what changes is the φ set, the
      fingerprint and which sibling a precise anchor records.
    - *Own effects*: one rule for every recording. An exit that
      resumes at its bytecode's boundary may not follow an effect of
      that bytecode (`own_effect`, as today). Two kinds of exit are
      outside it. (a) One whose record resumes past the bytecode
      (`post`); the bytecode's own stores then apply at it
      (`appliesAtExit` takes the exit's own ordinal for a `post`
      record). `call_host`'s epoch guard and the `host_result`s are
      the first users, through `C_B+1`; until Phase 10 no
      `inline_effects` trace has a sunk store and `C_B+1` restores
      nothing, so the `appliesAtExit` half has nothing to apply and
      its test waits for Phase 10. (b) The exit of an op whose every
      failing status raises: `tnew`, `tclone`, `tset`, `call_host`.
      Nothing is run again, and the effects before it are the ones
      tier 0 had made when it raised. The exemption is by op, because
      the rule and its census see ops, not statuses: an op with any
      resuming status is under the rule for all of them, its
      allocation failure's raise included. Those are `tinsert`,
      `tremove`, `tmove` and `tsort` (`.decline`), `tfreeze` and
      `tsetmt` (tier 1a's failure), and the string helpers and
      `sencode` (the zero word: `string.char` out of range resumes so
      that tier 0 raises the catchable error). Tier
      1a's heapless and non-table fall-outs of `tnew`, `tset` and
      `tclone` resume as well and are asserted unreachable after an
      own effect. No recorder site breaks the rule once P0 has landed:
      every decline precedes its op's mutation and is the first effect
      of its bytecode, and the shapes with two effects in one bytecode
      have only raise-only exits after the first (the `tnew` and
      `tset`s of `table.pack` and of the gmatch and codes state
      builders, `set_list`'s `tset`s, and the codes step's two, which
      are in-bounds value-lane stores behind `guard_bounds` and cannot
      fail at all). What a raise leaves behind under a failing
      allocator is not claimed equal to tier 0's, and two gaps older
      than this section stay in TODO.md: a constructor's `tnew` may
      pre-size its array (the `set_list` hint), raising at `new_table`
      where tier 0 raises at `set_list`; and a traced `set_list`
      stores value by value, so a widening that fails on the second
      store leaves the first in place, where tier 0 allocates for the
      run before writing any. There is no "re-execution-exact" exemption (the
      second draft had one: replay is not exact when an abandoned
      allocation has taken an object id, P0). `ownEffectCensus` and
      `assertGuardsFirst` run for `inline_effects` recordings, and a
      recording that breaks the rule aborts.
    - The four `head_walk_fail` qualifiers (interp.zig, the head
      burst, `pending_descent_fail`, the quiet lane, the full path)
      drop their mode test (`inline_effects` since P2), with the
      `guard_gc` change and not before it: what the qualifier excludes
      is a precise head's eager `guard_gc`, which has no record, and
      the lazy guard gives that exit one. After it, an exit that
      restored a record is never handoff evidence, whatever recorded
      it.

**What stays different after P3**, and why it is not a second model:
an `inline_effects` trace skips `tropt` (its records' refs are not
rooted through a CSE'd stream; Phase 10 owns that), never peels, never
closes `.link`, merges no loop exit and is not a chain or arm target.
Those are admission limits of one contract, the kind `glue` and
`no_snapshot` are, and each has a phase or a measured lift that removes
it. `rec.precise` stays the recorder's name for "this recording keeps
effects in guest order" until Phase 10 makes that every recording.

**Decisions** (mine, 2026-12-14; each follows from a decision already
in this doc, none is new policy):
- Sparse records replace full windows rather than the reverse: D1 and
  §6.3 (records name what is live at `P`).
- The generic restore serves precise exits and the host preflush: D2.
  If it costs a precise row instructions, that is question B1's
  answer, and B1's remedy (a compiled restore), not a reason to keep
  the materializers.
- Exclusions are renamed, not lifted, and no loop exit is newly merged
  in this section: R5, and the budget below.
- A failed helper raises only where it does today.

**Budget.** Per increment, against the commit before it: the board's
instruction geomean no worse, and no row with a precise trace
(binary-trees: 2 of 9 traces at depth 10; tbl_ops: 2 of 2; and whatever
the census names when P1 starts) above +0.2% without a named cause. P1
and P2 change no counter but the ones their "Expected" lines name. The host-call population is off the board: its gate is
`interp_hosttrace_test` and `capi_hosttrace_test`, and P1 reports
instructions per host call before and after on one host-call program
(the preflush becomes a call).

**Questions only building can answer.**
- B1 on precise exits and on the preflush: instructions per firing of
  `restoreExit` against the inline materializer, on binary-trees,
  tbl_ops and a host-call loop (P1).
- Whether dropping the forced loads changes which traces a precise
  anchor ends up with on the board (P3). Answered (2026-12-21, change
  2): no; trace counts are identical on all 72 rows, and only the phi
  census shrinks.
- Whether any recorder site besides the two P0 reorders puts a
  resuming exit after an own effect (`ownEffectCensus` over the test
  suite and the board, P3; a hit is a recorder fix, not an exemption).
  Answered (2026-12-21, change 3): no; with the precise abort in
  place the test suite stays green and every structural board column
  is unchanged.
- Whether any precise recording today holds an exit site the mandatory
  rule aborts (P1 counts the aborts by cause).

**Tests.**
- P0: `table.pack(x)` in a loop where `x`'s type changes after the
  trace is compiled and nothing earlier in the iteration guards `x`
  (the type change must reach the pin's own guard, not fail the
  page's entry check before the `tnew`: the test asserts that exit
  fired, and fails with the old order restored),
  printing `tostring` of the packed table and of a
  table made after it: ids equal tier 0's on all ten legs (they differ
  today); for `{x, y}`, whose replay reuses the table `new_table`
  made and so shows no id, a recorder test that every pin precedes
  the first `tset`.
- P1, records: every end-to-end precise test passes unchanged (doc 45
  groups in `interp_trace_test`, `interp_hosttrace_test`,
  `capi_hosttrace_test`); the hand-built fixtures that fill
  `t.snapshots`, full-window vectors or `preflush_snap`
  (`nativegen_lowering_test`, `trace_finalize_test`, `trace_snapshot`'s
  own, `traceser_test`) are ported to sparse records, and the ones
  that compile without an arena get one; a precise candidate
  with a record-less body exit site is refused; a coherent sparse
  record round-trips and validates only with an empty vector; a
  precise loop in a proto with no liveness table records and matches
  tier 0; `--jit-no-committed-exits` leaves a precise trace's records
  in place.
- P1, restore (all ten legs, GC stress; the parity table of §6.11
  gains each): a loop `while i < n do local t = {} ... i = i + 1 end`
  whose exit after the `tnew` fires in iteration 2 or later, with `i`
  carried and only loaded before the exit (native must write it from
  its home); a host loop `while node do host(); node = node.next end`
  whose epoch guard fails in iteration 2 or later; a callback that
  collects while an object is held only in a carried home; a callback
  that mutates the window and then errors; a raise from each source
  there is (a failing allocator under a `tset` that grows the array or
  inserts in the hash, a `tnew` OOM, a string helper's OOM through its
  failure word, a `call_host` returning an error), each also as the
  trace's first bytecode (the raise must not
  become a replay; a frozen table is no such source, its
  `guard_table` resumes and tier 0 raises); a one-shot head
  trace with a post-effect exit (the descriptor restore has not
  served a `.terminal` page before); `local t = i + 1; host(); i = t`
  with a coherent exit in iteration 2 or later (the old `i` is in the
  window, the in-place update refused); a loop that preflushes N times
  and ends normally leaves no ledger row, exit reason or `restores`
  count from the preflushes; the D6 slab-permutation shape compiles
  and matches tier 0 (the existing lowering test expects a refusal and
  flips); a page that needed more than 1,024 materializer stores
  compiles; a tier-1a preflush in a long body visits its record's
  slots only (a counted scan, not a timing).
- P2: the census shows no `precise`; an `inline_effects` loop is not
  chained into and not armed (the existing exclusion tests, renamed);
  a loop whose first bytecode is a host call runs the call once per
  iteration when `C_B+1` or `host_result` exits, preflush intact; a
  loop whose first bytecode is a `tset` applies it once when a later
  exit of that bytecode fires; a one-shot effect head keeps sibling
  handoff on its pre-effect branch and resumes past an effect on its
  record, with tier 1a and native agreeing on the pre-effect exit's
  reason and resume pc (and the ledger kind asserted on native, which
  alone writes one); a string OOM in an ordinary
  committed trace, at a merged exit and in a commit-refused trace
  still replays; receipts strike as before (the gate test); a trace
  round-trips with the fact, and a file of the previous wire version
  is refused; an `inline_effects` candidate the verdict refuses aborts
  the recording; a page-less `inline_effects` trace runs on tier 1a
  under native; an effect loop's exits get the same receipts and
  output with the loop lane on and off.
- P3: a host call that collects before the first allocating op is
  guarded; a precise anchor without forced loads matches tier 0 on all
  ten legs; a precise trace with no allocation and no host site has no
  `guard_gc`; a raising `tset` inside `table.pack` and `set_list` (a
  failing allocator) raises tier 0's error at tier 0's pc without
  running the bytecode again (the table's partial contents are not
  compared, above); an exit in the
  bytecode after a codes step sees the cursor advanced once; a
  `string.char` decline after an effect of an earlier bytecode still
  resumes and tier 0 raises; hand-built recordings with a guard, and
  with a declining helper, after an own effect abort.
- Mutations: dropping the carried-home rows from a precise restore (a
  stale loop counter); a preflush that writes only the record's slots
  (a lost object under collection); `exitWork > 0` as the restore
  test for an effect trace (an effect runs twice); merging
  `guard_host_epoch` (the call runs twice); a coherent record that
  writes a slot (a callback's write is lost); dropping the raise (an
  error becomes a resume).

### 6.18 Frames, as built in three increments (Phase 9)

§6.12 is the contract; this section is the plan for building it, written
2026-12-21 from the Phase 9 census (Phase 9 bullet) and a map of the
code. The capacity check landed first (§6.12 "As built: the capacity
check"): every frame a record can name was pushed behind a passing
`guard_room`, so a restore never meets a full stack.

#### What the code does today

- Records exist only in the anchor frame: `exitBoundary` returns early
  when `inline_depth != 0`, for a glue recording, or when `base_off != 0`
  (trace_recorder.zig ~1659). A bytecode with no record leaves `snap == 0`
  on its exit sites, `commitEligible` answers `no_snapshot`, and one such
  exit keeps the whole trace entry-replay (`settleCommitted`).
- `Snapshot` names a resume pc and a slot vector over the anchor window.
  It has no frames.
- Tier 1a writes a record into its window (`materializeExitRecord`).
  Native writes it through the shared trampoline into the page's window
  (`restoreExit`, which has no `*Vm`). The dispatcher's committed arm
  asserts the record's proto is the anchor's and resumes the current
  frame at `resume_pc`. `needs_vm` exists only in §6.12's text.
- Tier 0 keeps frames as `CallFrame` structs (`closure`, `call_seq`,
  `base`, `pc`, `ret_dest`, `ret_count`, varargs, `code_cache`, `ctl`,
  `in_flight`, `multret_top`). A call pushes through `pushFrameImage`,
  which mints `call_seq` from `next_call_seq`. A metamethod handler
  pushes through `pushMetaFrame`: the window sits at `stack_top`, the
  caller stays `in_flight` at the pending instruction, the frame's `ctl`
  is `{cont = .finish_op, phase}`, and `ret_dest`/`ret_count` hold the
  continuation's cursor and span. A `pcall` has no frame of its own: it
  writes `true` at its call register and marks the callee frame
  `ctl.protect = .pcall`.
- The recorder's `InlineFrame` describes the inlined frame as the
  recorder needs it, not as tier 0 pushed it. Round 29 found where the
  two differ:
  - A protected call with `c == 0` gets `ret_dest = a` and
    `finish = .result`. Tier 0 uses `a + 1` and marks the frame
    `protect`.
  - Tier 0 writes `true` at `call_a` (and, for `xpcall`, moves the
    handler into `call_a + 1`) when it enters the callee. The recorder
    writes `true` only at the return.
  - A `__call` handler goes through `recMetaCallAt` with a `finish`, but
    tier 0 enters it as an ordinary call (`enterCallee`, after shifting
    the span up one slot).
  - A template `__tostring` frame has no closure ref (`callee = null`,
    pinned by `guard_tostring` through the receiver).

  `InlineFrame`'s size is pinned by `src/asm/offsets_x64.inc`. It holds
  the caller's `base_off`, `ret_dest`, `ret_count`, the call edge
  (`caller_proto_id`, `call_pc`), the callee ref, `finish` and
  `tostr_answer`. `meta_keys` hold a pending instruction's extra state.
  `reg_map` is addressed from the anchor base, callee windows included.
- Several finishes emit their guards after `recReturn` has popped the
  frame, under the `ret`'s boundary: `finishClose`, `finishIndex2Mid`
  and `finishIndex2SetMid`, and `finishMetaCompare`. `commitExitSnap`
  builds lazily at the first exit a bytecode emits, so building a record
  from the live `frames` there would miss the frame the boundary was in.
- Five places consume a committed exit, and each returns a bare
  `resume_pc` that tier 0 resumes in the current frame:
  - the dispatcher's committed arm (`consumeCommittedExit`);
  - `tryChainExit` (`trace_chain.zig` ~660, `end_exit.committed`);
  - the `replayLedger` committed arm, then `resumeAfterCommittedSpan`;
  - the linked inner (~3688) and the continuation link (~3960);
  - the glue burst (~1949).
- The anchor proto is assumed in three more places: `commitEligible`
  reads `code.anchor.proto.code[p]`; `armAtCommittedResumeSlow` checks
  only `owner.code.anchor.proto != proto`; and `consumeCommittedExit`
  asserts the anchor's `register_count`.
- A glue trace moves frames only at its `.link` (tier 1a
  `execGlueFlushed`, native `emitInlineGlueMove`). Any other exit leaves
  every frame as it was at entry and replays from the glue's anchor
  (`post_pc`) in the callee frame. `shapeRefusal` refuses glue outright,
  and `nativegen_restore.build` asserts the trace is not glue.
- A `multret_consumer` refuses because the consumer reads `Vm.reg_top`,
  which no record carries.

#### How LuaJIT does it

A LuaJIT snapshot lists slots, and a frame is one of them: the slot below
a frame's base holds the callee function, flagged `SNAP_FRAME`, and the
snapshot's tail (`snapshot_framelinks`) gives each frame's return pc (a
metamethod's continuation is a `SNAP_CONT` slot holding the continuation
function, `rec_mm_prep`). `lj_snap_restore` writes the slots, writes each
frame link into its slot and sets `L->base` to the innermost frame. It
sets `L->top` from the resume opcode: `frame + nslots` for a multret
consumer (`BC_CALLM`, `BC_RETM`, `BC_TSETM`), the frame's size otherwise.
A frame is data in the record, and restoring it is writing that data. A
mahina frame is a `CallFrame` rather than slots, so the same data becomes
a list the restore pushes.

#### Decisions

1. **A record names its frame stack as tier 0 pushed it (D1).**
   `Snapshot` gains `frames_begin: u32` and `frames_len: u8`, which index
   a new flat `TraceCode.exit_frames: []FrameRecord`, outermost first,
   with one entry per inlined frame live at the exit. `resume_pc` is a pc
   of the innermost frame's proto, which is the anchor proto when
   `frames_len == 0`. Consecutive records with the same frame stack
   share one list, as `addSparse` shares an identical vector.

   ```
   FrameRecord {
       closure: Ref,       // the frame's closure (a trace ref or konst)
       base_off: u32,      // the frame's base above the anchor base
       caller_pc: u32,     // the caller's frozen pc
       ret_dest: u16,      // tier 0's ret_dest for this push
       ret_count: u16,     // tier 0's ret_count for this push
       protect: enum { none, pcall, xpcall },
       cont: enum { none, finish_op },
       phase: u1,          // a finish_op frame's phase
   }
   ```

   Every field is what tier 0's own push for that site stores, never a
   value derived from `InlineFrame`. Each push site fills a recorder-side
   `FrameImage` next to `frames[inline_depth]` at the push. A separate
   array, so `InlineFrame` and the pinned `Vm` offsets stay as they are.
   The sites map as tier 0's do:

   | Recorder push | Tier 0's push | Image |
   |---|---|---|
   | `recCall` | `enterCallee` | `caller_pc = call_pc + 1`, `ret_dest = a`, `ret_count = c` |
   | `recCallMeta` (`__call`) | the span shift, then `enterCallee` | as a call; the handler is the closure; the shifted span is caller slots (D2) |
   | the protected call | `enterCallee` with `shift` 1 or 2 | `ret_dest = a + 1`, `ret_count` by tier 0's formula, `protect = .pcall`/`.xpcall`; caller writes in D2 |
   | `recMetaCallAt` finish sites | `pushMetaFrame` | `cont = .finish_op`, caller `in_flight` at the pending pc, cursor/span/phase as `pushMetaFrame` takes them at that site |
   | the fused second handlers: `get_index2`'s (`index2Second`) and `set_index2`'s `__newindex` hop (`finishIndex2SetMid` → `recordNewindexHop`) | `pushMetaFrame` with phase 1 | as above with `phase = 1`; both record `finish = .result`, so the phase comes from the site, never from `finish` |
   | `recTostrHandler` | tier 0's template push | as tier 0's template push (`finish_op` frame) |

   The `__close` frame's cursor is tier 0's `tv.reg`, which the recorder
   holds in `InlineFrame.ret_dest`, not `MetaKey.reg` (that is the
   lowest register the `close` closes). Its span is the recorder's 0,
   which F1 checks against tier 0's for a fixed-count `ret_close`.

   Every frame must have a closure ref. `recTostrHandler` has none
   today. So F1 types the receiver first (`metaReceiver`, or a
   `guard_table`, since `loadMetaField` needs a table-typed receiver),
   then loads the handler through `loadMetaField` and pins it with
   `guard_func`, the way `recMetaCallAt` does. `guard_tostring` has no
   other recorder site, so it retires along with:
   - its executor arms;
   - its pinned ordinal (`traceser_test.zig`, under F1's wire bump);
   - its `nativegen_alloc` host-pin case, which `guard_table` already
     covers;
   - `interp_template_test`'s count, which becomes a `guard_func` count.

   The frame stack is captured at `exitBoundary`, not when the record is
   built. `exitBoundary` copies the live images, `inline_depth`,
   `base_off` and the innermost proto into the pending capture (at most
   three images, so O(1) and no allocation). `commitExitSnap` builds from
   that copy. A finish emitted after `recReturn` popped the frame still
   records the frame its boundary was in, with `resume_pc` the callee's
   `ret`. `exitBoundary` stops returning early for `inline_depth != 0`
   and `base_off != 0` (glue stays refused until F2). Instead it requires
   `reg_live.available()` for every frame's proto on the stack, not only
   the innermost.

   **Slot space and liveness are per frame.** A record's slots stay
   anchor-relative, as `reg_map` is. Its slab extent (the innermost
   window's end, plus F3's span) is a separate field, `slab_extent`,
   used by the record validator and the restore's bounds. It is not the
   innermost proto's `register_count`, which `consumeCommittedExit`
   asserts on the innermost frame alone. Every reader that asks whether
   a record's slot is live goes through one helper,
   `recordSlotLive(t, rec, slot)`. It finds the frame owning `slot` and
   that frame's pc: `resume_pc` for the innermost frame, and for a
   suspended frame the pc its frame record froze, whether `caller_pc` or
   the pending pc. Those readers are `carriedHomeRow`, the native
   writeback, the adapters and `commitExitSnap`. In particular the
   anchor frame's pc in a frame record is `frames[0].caller_pc`, not
   `resume_pc`. `carriedHomeRow` reads the anchor proto at `resume_pc`
   today, which is wrong for any record with frames.

2. **Slots under the collector's own rule, frame by frame (D2).** The
   record covers every slot the collector would keep, from the anchor
   base to the innermost window's end, that the trace wrote. Per frame,
   that is `commitExitSnap`'s rule applied to that frame's proto at its
   shape: for a maskable proto, the `.def` slots in its `reg_live` row
   up to `frameMask`'s limit (the innermost frame at `resume_pc`, a
   suspended caller at `caller_pc` with limit `call_a`, a frame
   `in_flight` at its pending pc with its limit); for any other proto,
   every `.def` slot of its window (`fillKeep` keeps such a frame
   whole). Two more groups of slots, which `fillKeep` keeps and which sit
   in no masked window, are covered too:
   - a protected call's whole kept span, `[call_a, call_a + 1 +
     shift)` (`fillKeep`'s protect range). Tier 0 wrote `true` at
     `call_a` and, for `xpcall`, the handler copy at `call_a + 1` when it
     entered the callee. The record writes those two as a konst row and a
     handler-ref row, because the recorder's `reg_map` still holds the
     builtin and the callee there until the return. The rest of the span
     comes from `reg_map` like any slot: `pcall`'s callee at `call_a + 1`,
     and `xpcall`'s handler left at `call_a + 2`. In an inlined callee
     those slots were above `stack_top` for the whole trace and never
     scrubbed, so a slot left out would hand the collector stale contents.
   - a `__call` span's gap slot: the last argument shifted to
     `caller_base + nreg` when the span crosses the caller's window. Once
     the frames are pushed it is below `stack_top` and in no window.
     `recCallMeta` writes only slots inside the window today, and
     `recMetaCallAt` seeds from above the gap. So F1 makes `recCallMeta`
     define the gap slot with the last argument's ref, which is tier 0's
     value there, and the record writes it. The in-window part of the
     shifted span lies above `call_a` and is masked, so it needs no row.

   Open upvalues are the other slots `fillKeep` keeps outside a mask. A
   suspended caller's mask stops at `call_a`, but no open upvalue can sit
   above it: a call's base is the register top, above every active
   local, and only locals are captured. The funnel asserts that in Safe
   builds (no `open_upvalues` entry in `[caller_base + call_a,
   caller_base + nreg)` of a suspended caller).

   Write tracking (`exit_def_bits`, `exit_undo_*`) widens from the anchor
   window to the whole `reg_map`.

   The synthetic entry-input slots start at `anchor_num_registers`, the
   same slab slots as the first callee window. Native restore reads every
   row's value before it writes any (all values come from saved
   registers and spills, or from the slab for inputs). F1 confirms that
   order, and pins it with a test whose callee window overwrites an input
   the record also reads.

   The draft's "restore callee windows whole" is withdrawn. It rested on
   the collector scanning the whole live prefix, but `fillKeep` masks
   maskable frames by `live_in` and `scrubDeadRegisters` nils dead slots.

3. **The closure values travel with the exit (D3a).** By the time the
   dispatcher runs, SSA refs cannot be resolved. So the restore hands
   each frame's closure back in the exit's result: `exit_closures:
   [MAX_INLINE_DEPTH]Value` on `ExecResult` (tier 1a; `ExecCtx` is
   passed by value, so it cannot carry results back) and on
   `NativeResult` (native; `restoreExit` already takes `*NativeResult`,
   and the field goes past every offset `offsets_x64.inc` pins).
   - Native: an `ExitRestoreDesc` entry gains `closures_begin` and
     `closures_len`, a list of sources (the same `RowSrc` the slot rows
     use) that `restoreExit` writes into `result.exit_closures`. It
     applies them **before** any slab row and before the parallel move.
     They write nothing in the slab, so reading them first is always
     safe, even when a closure comes from a synthetic input slot that a
     callee row then overwrites.
   - Tier 1a: `materializeExitRecord` fills `ExecResult.exit_closures`
     from `values` the same way.
   - Frame closure refs are liveness roots, as slot refs are. A closure
     whose value `nativegen_restore.build` cannot place makes the record
     `Unrestorable`, the existing fallback, with the same answer on tier
     1a (parity test).
   - A Value outside the slab is not a GC root, so nothing may allocate
     on the GC heap between the restore and the push (D3b's invariant).

4. **One push funnel, reached from every consumer (D3b, §6.12's
   `needs_vm`).** Both tiers write the record's slots as they do today.
   `guard_room` proved the slab holds every window. A record with frame
   motion (any frames, F2's pops or F3's top) then reaches
   `Vm.pushExitFrames(code, si, entry_base, closures)`,
   which does what tier 0's pushes did, in order:
   - set the caller's `pc` to `caller_pc`, and set the caller `in_flight`
     for a `finish_op` frame;
   - push through `pushFrameImage`, which mints a fresh `call_seq` and
     fills the code cache for the current `image_gen`;
   - set the frame's `ctl` (protect, or `{cont = .finish_op, phase}`);
   - publish the region context as `pushFrame` does
     (`setRegionContext`, `syncRegionCallerContext`);
   - bump the host epoch once per `finish_op` frame, as `pushMetaFrame`
     does.

   Then it sets the innermost frame's `pc` to `resume_pc` and
   `stack_top` to its window end, and the dispatcher resumes with
   `.resume_frame_motion`, which reloads the top frame. A raise never
   carries frame motion: raises come only from `inline_effects` traces,
   and a precise recording never inlines a call (`recMetaCallAt`,
   `recBProtectedCall` and `recCall` all refuse under `precise`). The
   loop-anchor consumers panic on `.raise_frame_motion_at`, so the
   funnel asserts the record is not a raise rather than offering a raise
   variant.

   `entry_base` is the base of the frame the consumer ran the trace in
   (the dispatcher's `base` at entry). It is not
   `ExecCtx.activation_base`, which is (0, 0) in production.

   Every consumer routes to the funnel:
   - the dispatcher's committed arm;
   - the loop lane's lean committed arm (`loopLaneCommittedExit`, from
     `loopLaneLeanCommitted`), the loop lane's common exit and so the
     main F1 case;
   - `tryChainExit`'s `end_exit.committed`, which grows to carry
     `(code, si, base)`;
   - the `replayLedger` committed arm and `resumeAfterCommittedSpan`;
   - the linked inner and the continuation link;
   - the glue burst.

   The precise-only consumers (interp.zig ~7207, ~7483, ~7711) assert the
   record has no frame motion. Whichever consumer takes the record, it
   calls the funnel whenever the record has frame motion, so an F3 top
   is set on every path and not only at the dispatcher arm.

   A chain driver never continues past a frame record. The chain ends
   there and hands the record up, so a callee pc is never read in the
   caller's frame. If a driver's return path can reach a
   `switch_mode_at` with a frame record, F1 adds the frame-motion
   variant. Otherwise it asserts the record has no frames.

   **No GC allocation from the restore to the last push.** The callee
   windows sit above `stack_top`, unrooted, until the push, and the
   closures sit in a result struct. The invariant is about GC
   allocation, not about order. `tryChainExit` runs the receipt
   (`consumeCommittedExit`, `armLoopDoneLink`) before it returns, and
   neither allocates on the GC heap. That covers the chain drivers'
   return, `routes`, receipts and arming. A Safe-build no-GC-allocation
   window (entered at the restore, left after the push) asserts it.

   `pushMetaFrame` and `enterCallee` notify the glue census
   (`trace.glue`, `glueCall`/`glueMetaCall`). The census stays on while
   traces run (`glueArrive` at every entry), and it tracks frames by
   depth. So the funnel notifies it once per restored frame, as tier 0's
   push for that site would. A test runs a frame exit with the census on.

   The glue tier-1a `.link` motion (`execGlueFlushed`) pushes frames
   with the same steps, so F2 moves it onto this funnel.

5. **Fresh call seqs (D4).** A restored frame mints a new `call_seq`,
   as a native self push does (nativegen_emit ~1297) and as the glue
   push does. §6.12 said to set `next_call_seq` to "the value tier 0
   would have at P". That cannot hold. An inlined call never mints one,
   so after any completed iteration that inlines a call, the counter
   already differs between modes. Like the host epoch, it is runtime
   state that differs by mode, and the program cannot observe it (the
   errors.zig use is a test predicting a region key). Replay
   reproduces it within a mode, as now.

6. **Head-count ticks are not replayed (D5).** Tier 0's call ticks the
   callee's call-entry counter (`onCallEntry`). A call inside a trace
   never did, so a restored frame does not either. The glue push's
   `tickCallEntry` stays a glue decision and is not part of the shared
   steps.

7. **Frame exits restore; arming at them waits (D6).** A frame exit is
   eligible for commit and restores at its own pc, so the trace commits.
   The anchor-proto assumptions become explicit:
   - `commitEligible` reads the innermost proto's code at `resume_pc`;
   - `consumeCommittedExit` asserts the innermost proto's
     `register_count`;
   - `armAtCommittedResumeSlow` and the arming paths gate on
     `frames_len == 0`;
   - `attachOwnRecord` keeps refusing `.inlined`;
   - `attachWith`'s non-own-record path reads the innermost proto, not
     `code.anchor.proto` (trace_exit_attach.zig ~411);
   - the Safe assertion on `anchor.proto.code.len` in the glue burst
     (trace_chain.zig ~2009) checks the innermost proto.

   A hot frame exit therefore pays restore plus pushes each time instead
   of an entry replay. Arming at a P in a callee proto (exit-side
   children anchored there) is a later increment, together with the
   one-shot own-record exits already waiting on this phase (Phase 8
   bullet, item 4). The board after F1 will show whether it is needed.
   (2026-12-22: it is; §6.19.)

8. **Increments.**
   - **F1, inlined frames (census group A).** D1–D6 for every push the
     recorder makes, the `recTostrHandler` ref, and every consumer.
     Wire bump for `exit_frames`; viz fixtures regenerated.
   - **F3, the multret top (group C).** `Snapshot` gains `top: u16`
     (0 = none, else the top's slot offset + 1, from the recorder's
     `multret_top` shadow at the consumer's boundary). `recReturn` can
     land dynamic results past the window, up to `reg_map.len`, so the
     record also covers the span `[nreg, top)` of the frame that consumes
     it. That is a slot range like any other, and it needs
     `exit_def_bits` and the capture to reach it, which D2's widening
     already gives. The funnel, which every consumer calls for a
     record with a top, sets `reg_top = base + top - 1` and
     `reg_top_pending`, as LuaJIT sets `L->top` for a multret consumer.
     It leaves `stack_top` at the window end, as tier 0 does, and
     `reg_top_pending` keeps the span. `isMultretConsumer` stops
     refusing. It is small, so it lands right after F1.
   - **F2, glue (group B).** A glue record also counts the ancestors
     popped before it (`glue_pops_used` at the boundary). The funnel
     first pops that many real frames: drop their region activations,
     lower `depth`, and recompute `stack_top`, with no upvalue to close.
     `collectGluePops` admits only pops above the open-upvalue ceiling,
     of plain frames: not in flight, no `protect`, no `cont`, not
     multret, a non-vararg parent, and a frame whose base is exactly
     its parent's base plus the parent's `nreg`. Then the funnel pushes
     the record's frames. A record that pops and pushes nothing
     (`frames_len == 0`, pops > 0) still has frame motion: it goes
     through the funnel, and its `resume_pc` and liveness resolve against
     the surviving ancestor's proto before any arming is considered. A record's
     slots are relative to the recording origin, `glue_unused_shift`
     above the runtime ancestor base (`buildGlueMeta`), so finalize
     rebases them by it. `nativegen_restore.build` takes glue pages,
     whose window `emitInlineGlueEnter` already moved to the ancestor
     base. `shapeRefusal` stops refusing glue. Exits before the first
     pop resume in the callee frame with no frame change.

   Order: F1, F3, F2. Each is a commit with its own review round.

#### As built: F3 (2026-12-23)

`exitBoundary` freezes the leaf-relative **exclusive** end before the
consumer can replace the recorder's shadow. Zero in `Snapshot.top` means
absent; an empty span is still present. End 65535 cannot be encoded and
gets no record, as does an absolute end beyond 65535 or `reg_map.len`.
The restore extent is the leaf base plus the larger of `register_count`
and the decoded end. Validation requires every extended slot, in order,
and checks the top against the leaf opcode. A post or coherent record
cannot carry one. `Snapshot` stays 24 bytes and `RecordingSession` 2576
on x86-64; wire v12 adds two bytes per record.

`hasMotion` includes a pending top even with no frames. The VM publishes
it after any pushes, without changing `stack_top` or staging closures for
a top alone. A merged exit still replays entry. The commitment refusal
is lifted, **not** the attachment refusal: §6.19 E4 has no entry top.
The one-shot terminal protocol and the inline-effects exclusion stay as
before. A one-result lap leaves a stale top that cannot supply the last
argument of the cold `math.max` call. Skipping publication changes the
answer on the direct, patched loop, `resumeChainEnd`, `routeExitSide`,
ledger, silent and glue burst paths, including inlined and wide consumers.
`resumeAtFramedAnchor` has no separate witness: the sibling probes reached the consumer through `routeExitSide`, not after an armed child's entry refusal.

Census (`--trace --jit-native --jit-stats`, argument 300): records_script
27/33 → 28/33 committed (the five refusals left are glue), str_manip
0/1 → 1/1. Each loses its one `multret_consumer` commitment refusal and
keeps one attachment refusal. See §12 Round 32 for the board.

#### Cost

- **Per exit:** the slot rows plus at most three frame pushes (F1/F3),
  or up to `MAX_GLUE_POPS = 4` pops before them (F2). Each push is
  `pushFrameImage` plus the region publish, a few dozen instructions.
  An entry-replay exit instead reruns the iteration's whole prefix in
  tier 0, so a restore costs no more than what it replaces.
- **Per record:** one shared frame list and the slots D2 names. Records
  grow in number, since every inlined bytecode can now take one, and in
  slots. Both count against `trace_snapshot.Budget` (2000 records,
  65536 slots), which already refuses before it allocates. The census
  before and after F1 reports how many recordings that budget refuses.
- **Live ranges:** a frame exit keeps its frame closures and its live
  callee slots alive until the exit, which is register pressure on
  traces with inlined calls. Question B2 (§9) covers it, and the board
  after F1 measures it.

**Budget.** For each increment:
- Its census group commits: the `committed:` count in `--jit-counters`
  rises by that group, and the group's `commit-census:` lines disappear.
- The board's instruction geomean is no worse than +0.1%.
- Any row worse than +0.5% gets a cause stated before the increment
  lands.

A new `--jit-counters` line, `frame restores: exits=N frames=M pops=P`,
shows the funnel's work.

#### Tests

F1 runs on both tiers, with committed exits on and off, and must match
tier 0's output and the multi-mode equivalence check:

- An exit in an inlined callee at depths 1, 2 and 3 resumes in the
  callee: the trace commits, `frame restores` counts the exit, and the
  run finishes as tier 0 does.
- One exit per push kind:
  - a call;
  - a `__call` handler, plus one whose span crosses the caller's window,
    on the gc-stress leg (the gap slot);
  - an `__index` handler (`finish_op`, `result`);
  - a compare-branch handler (`branch_true`);
  - a fused `get_index2`, at its first lookup (phase 0) and at its
    second handler (phase 1);
  - a `__close` handler, including one with a second closer still
    pending;
  - a template `__tostring` handler.
- An exit under a `ret` boundary after the handler returned (`finishClose`,
  `finishIndex2Mid`, `finishMetaCompare`): it resumes at the callee's
  `ret` with the frame restored.
- A `pcall`ed callee's exit, then an error. The restored protect frame
  catches it, and `pcall` returns false with the message. Run with
  `c == 0` and `c > 0`.
- An `xpcall`ed callee's exit, then an error: the handler runs on the
  message, as in tier 0.
- One committed frame exit through each consumer: the dispatcher arm,
  `tryChainExit`, the ledger replay, the linked inner, the continuation
  link, and the glue burst.
- `debug.traceback` read after a restore names the restored frames as
  tier 0's does.
- A collection right after a restore, on the gc-stress leg, with a
  non-maskable callee proto holding heap values in slots it no longer
  reads (D2's per-proto rule).
- A restore whose first callee window overlaps an entry input the record
  reads (D2's read-before-write order).
- Native vs tier 1a parity when `build` falls back on a frame closure
  (`Unrestorable`).
- A frame exit with the glue census on: its frame tracking matches tier
  0's.
- A `set_index2` exit inside its phase-1 `__newindex` handler.
- A `pcall` and an `xpcall` frame exit inside an inlined callee, on the
  gc-stress leg (the whole protect span).
- A pop-only glue record and an F3 top reached through `tryChainExit`
  and the loop lane (frame motion on every consumer).
- A record with frames whose anchor-window slot is live at the anchor's
  `caller_pc` but dead at `resume_pc`'s pc number in the anchor proto
  (`recordSlotLive`).
- A frame exit in a coroutine body, then a yield and resume across the
  restored frame.
- A keyframe captured after a restore replays to the same output.
- Restored frames' call seqs are fresh and ascending (Safe build).
- Mutation checks, each of which must fail a test:
  - drop a caller's `in_flight`;
  - drop the frame's `ctl`;
  - map the `c == 0` pcall's `ret_dest` from `InlineFrame`;
  - skip the protected call's caller writes;
  - build the frame stack at `commitExitSnap` rather than at
    `exitBoundary`;
  - drop the `__call` gap slot;
  - skip the region publish (Safe asserts).

F3:

- `f(g())`-shaped multret consumers at the resume pc, with an exit
  before the consumer: the consumer reads the restored top.
- A consumer whose results cross the window boundary, with an exit
  before it.

F2:

- A glue exit after one pop resumes in the ancestor.
- A glue exit after a pop and a push resumes in the pushed frame.
- The tier-1a `.link` motion runs through the shared funnel, with the
  existing glue tests unchanged.

#### F2, worked out — records in glue traces (2026-12-23)

Design, not built. This replaces the short F2 sketch above where it says
what happens before the first pop and which base a record uses. Doc 87's
Shape A stays: one trace between loops, **no physical return or call in the
body**. A `.link` moves the frames as today. A failing body op moves only
as far as its record. The two can name different callers and different
callees, even on a trace whose terminal has no pushes.

**What it buys.** On the F3 board (38aed331), 583 of 629 live traces
commit. Glue is **45 of the 46 refusals**, on 10 of 75 rows. The other is
`str_gmatch` (`no_snapshot`). These are sums over runs, not distinct source
sites. Same binary, arguments and working directories as the board, with
`--jit-native --jit-counters` (not `--jit-stats`, which turns patching off):

| Row | Glue refusals | Body runs | Reached link | Body exits | Blackout declines |
|---|---:|---:|---:|---:|---:|
| globals_script | 2 | 85,597 | 39,628 | 45,969 | 182 |
| loop_ring | 2 | 39,981 | 39,980 | 1 | 0 |
| loop_ring_16 | 2 | 159,975 | 159,974 | 1 | 0 |
| scimark-fft | 1 | 0 | 0 | 0 | 0 |
| records_script | 5 | 19,994 | 19,994 | 0 | 59,950 |
| resident_many | 12 | 12 | 12 | 0 | 47,868 |
| resident_phase | 16 | 16 | 16 | 0 | 319,824 |
| resident_alternate | 1 | 19,990 | 9,994 | 9,996 | 0 |
| small_array | 3 | 100,010 | 100,009 | 1 | 49,918 |
| str_concat_grow | 1 | 0 | 0 | 0 | 0 |
| Total | 45 | 425,575 | 369,607 | 55,968 | 477,742 |

`guard` counts exits from an entered body, not necessarily comparisons.
Counting `(row.id,row.exit)` at the native `.deopt` charge in
`consumeGlueBurst`, and `gres` at the other charge in `execGlueFlushed`,
then matching those counts against `--dump-traces` gives:

- `globals_script`: `reap → tick → main → tick` (2R1C)
  leaves 38,414 times at `%39`, the first condition of the spawn test,
  27 at `%66`, its second, and once at `%10`, the loop end. The first
  condition is **after** `frame = frame + 1`, whose `hstore` is sunk below
  the guard. The other glue, `collide → tick → reap` (1R1C), leaves 7,527
  times at `%8`, `alen`. One of the 27 is the IR run on the native route.
- `resident_alternate`: 9,995 exits at `%28`, the parity branch **in the
  caller**, and one at `%19`, the numeric loop end. One parity exit is IR.
  The other three rows with a firing have one each. Thus two programs
  account for all but three body exits. The five refusals on `records_script`
  are real, but no replay cost there is a promised saving. A wall decline
  has not run the prefix and owes no restore. Do not change the wall or
  count declines as potential wins.

**What a firing costs.** F3 ReleaseFast, GDB instruction steps
from the failure stub's exit-index store to the next native trampoline
(excluded), including the return through the ledger, not timing. Matching
steady hits, not means. The middle column is the work F2 can actually
replace, **not** the whole interval. The last part starts with the first
handler retained, or with `jcont` when the continuation moves.

| Failure | Through dispatch reload | Replaceable replay | Remaining | Total | Resume after F2 (zero-based) |
|---|---:|---:|---:|---:|---|
| globals_script %39 | 1,804 | 1,158 | 447 | 3,409 | tick:14, 2R1C, post |
| globals_script %8 | 1,292 | 599 | 498 | 2,389 | reap:3, 1R1C, retry `len` |
| resident_alternate %28 | 2,177 | 461 | 859 | 3,497 | main:132, 1R0C, post |
| effectful alternate arm (`d2`) %24 | 1,131 | 195 | 252 | 1,578 | frame:19, 1R0C, post |
| pure alternate arm (`p`) %16 | 1,708 | 256 | 252 | 2,216 | frame:15, 1R0C, post |

The first three run back to a loop patch. `alen` still pays for the length
search. The rare %66 path enters `rand` natively after 3,686 steps today;
F2 has **finished** `rand`, so compare through the next `tick` loop.
The last two go straight from `opRet` to a native `.cont` at `frame:4`:
99,926 runs each on 99,978 and 100,177 glue guard failures respectively.
Their continuations at 17/13 finish the **other** arm. The native calls
at 4 cost 1,349/754 steps, 79/61 before the first multiply. F2 skips the
prefix, not the long suffix. Restoring without a new entry would send
60/30 lines of arithmetic back to tier 0. G6a is part of F2, not follow-up.

**G1. The base is a property of the exit, not just the trace.** Keep one
new byte `pops` (default 0) on `Snapshot`, alongside `frames_len`, not on
the shared vectors. It counts returns from frames real **at glue entry**;
an inline call finished inside the trace contributes neither a pop nor a
push. Only `recGlueReturn` advances it, after copying exactly `ret_count`
results, padding with nil or truncating, including a dynamic producer
returning to a fixed-count caller. An exit before the first pop can still
have a push, a top, a store or a later pc in the starting callee.

Let `R = glue_reserved_shift`, `K = gm.pop_count`, `S(i)` the sum of the
first `i` shifts, `U = R − S(K)` and `A = entry_callee.base − S(K)`.
`A` is the base of the **terminal** common ancestor. A record with `k`
pops (`0 ≤ k ≤ K ≤ 4`) has a surviving real frame:

| | At capture | In the finished trace |
|---|---|---|
| survivor base offset | `R − S(k)` | `B = S(K) − S(k)` |
| survivor proto | anchor if `k == 0`, else `pops[k−1].parent_proto` | same |
| physical slot / push base | `s` in `reg_map` space | `s − U` above `A` |
| leaf base offset | last push base or `R − S(k)` | last push base or `B` |

Example: reserve 30, actually cross shifts 6 and 10. Strip 14, not 30.
After one return the live root is at slot 10, not 0; a result in its r2
writes slot 12. Before either return the root starts at 16. After both it
starts at 0. The real frames below the survivor are still suspended and
untouched. No snapshot row may write below `B`. A popped window may be
reused immediately, but none of its old definitions is a destination just
because it is still in the bitmap. A **source** can still be an entry load
there. Never clear it on pop.

Use one bounded resolver of `(anchor, pop prefix, k, images)` for the
survivor, leaf and offsets, with an ordinary trace the zero-shift case.
The recorder uses the reserved prefix; the finished trace uses `GlueMeta`.
Do not duplicate a proto pointer or the shift sum per snapshot. The
leaf's `register_count`, `resume_pc` and F3 `top` are local; the slab end
is `leaf_base + max(register_count, top −| 1)`. `hasMotion` includes pops,
including equal numbers of pops and pushes; `frames_len` alone governs
closure staging. Do not infer motion from net depth or use the terminal's
`target_proto` to interpret a guard.

**G2. Record the boundary.** `maybeStartContinuationWithSeq` reserves the
whole prefix. `exitBoundary` admits `.glue` with committed exits enabled;
check the reserved entry width, not equality with the callee nreg. Freeze
`glue_pops_used` with `exit_depth`, `exit_frames`, pc and top before
`recordOne`. Use the frozen prefix even if the first guard is emitted
after a return or another push. `frameProto()` (9e9bf9be) is the live
answer when opening a boundary; the frozen equivalent, not the anchor,
checks `retargetBranchExit`. `finishMetaCompare`'s result pins still
belong to the handler's return, its branch to the new caller boundary.
A failed post fix-up must not rerun an already finished handler: if that
successor record is unavailable, refuse commitment rather than keeping a
pre-comparison record there.

- Route both `commitExitSnap` and `addPostExitSnap` through the framed
  capture for glue **even at depth zero**. Walk just the bitmap words
  intersecting the survivor through the leaf, masking both ends. Read the
  boundary definitions through the undo log, or the current definitions
  for a post record. Use D2's `recordSlotLive` starting at the survivor's
  proto and offset, not at slot zero. Keep the caller limit, continuation
  pc, shifted `__call` gap, non-maskable frames and dense F3 extension.
  Require the existing liveness evidence on the participating chain. A
  slot still `.input` or `.undef` is inherited only where the real slab
  already supplies it; newly pushed windows are seeded by their push site.
- `addShared` preserves `pops` when retargeting a branch. Both numeric
  `for_loop` polarities use the running frame: post-loop the index alone
  steps; body re-entry also writes `a+3` at the leaf offset. Contract
  guards emitted by `transferLinkContract` after the index bindings are
  still guards of their own source bytecode, not of the terminal target.
  Check the `for_prep`, back-edge, generic and marker closes. Keep the
  ordinals of pending stores even when the producer's frame is gone.
- F4b's push images and `returnWiring` are the source of truth, including
  a temporary `finish_op` handler. Do not reopen a frame from its eventual
  return destination. Require the separate `m.lua` fix
  before F2: `buildGlueMeta` uses the live image of each terminal push,
  not `.result` and a stale `glue_callee_protos` entry at reused depth.
  Keep that fix's admission rules. (Landed 2026-12-23, doc 87's checklist.
  The native push also takes each frame's base from the recorded `base_off`
  now, not from its caller's `nreg`.) The terminal
  still requires its closure in the flushed caller slot. Exit closures
  come from SSA, never that slot.

**G3. Finalize once.** Remove `glue_meta == null` from the snapshot take,
not from the special terminal φ rules. A `.link` still takes `tropt.dupe`.
After ownership transfer, subtract `U` from each stored slot and each
frame base **once per flat array element**, not once per referring record.
Do not run those destinations through `Rebase.slot`: above `orig_limit`
a record can name a real pushed register or scratch, not a synthetic
input. Entry `slot_load`, seed paths, `href`, `uref`, `uvload`,
`guard_uvslot` and entry slots keep their existing real/seed split. Use
wide checked sums before narrowing, including the last relocated seed.
A synthetic input may overlap a wider intermediate restore destination:
read the old cell before writing it, not a second time after the pop.

`validateFramed` / `exitSnapshotsValid`, `commitEligibleWith`, the native
allocator's `carriedHomeRow`, both restores and the hot-exit diagnostics
use G1. Check `k` against the actual prefix, shifts, parent PCs and return
ranges, base order and non-overlap, each caller PC against its own proto,
leaf PC/width/top, sparse bounds and dense extension, closure and value
refs defined before the guard, and both ordinal and own names. Reject
pops without glue, coherent glue records, mismatched terminal kind or
shape, and arithmetic overflow. A width or pc valid only in the anchor
is no proof. Neither the optional `src_by_ord` map nor provenance is a
correctness input. For the next trace wire version carry `pops` and the
ordered glue pop descriptions once per trace (parent proto id, resume pc,
shift, return destination and count); this lets the reader derive `B`
and resolve a pop-only pc. Update schema descriptions, pinned codecs,
`traceser`, viz decoder and fixture together; no pointers or live values.

**Zero pushes need not mean the anchor.** Audit by function, lines
at F3. In `trace_snapshot.zig:188–208`, include pops in `hasMotion`,
use B rather than zero for a pushless `slabExtent`, and start
`recordSlotLive` at the survivor and B (also in `nativegen_alloc:866`).
Pass the resolver into `trace_finalize.exitSnapshotsValid:666` for width,
code length, top and `validateFramed`; use its leaf for `validTop` in
`trace_exit_attach.commitEligibleWith:1175–1193` and the Safe pc check
in `trace_chain.consumeCommittedExit:2021–27`. In `interp.pushExitFrames:7923`
assert the physical anchor **before** pop, survivor after, leaf after push;
do not take the old no-push shortcut past the pops. `trace.zig:5956–71`
reports the actual leaf and its continuation for glue, not a framed anchor
under the departing callee. Test with a caller pc outside the anchor and
vice versa, with no pushes, including one remaining pop below the survivor.

**G4. Admission is not attachment.** In `shapeRefusal` admit a validated
Shape A `.link` (`glue_pop` or `glue_call`), not a new one-shot terminal.
Use `commitVerdict` over every body exit, including value-producing ops,
`guard_room`, allocation guards and sunk store operands. Keep §6.1's
own-effect rule and §6.4's order (`< ord`, or `≤` for post); do not call
`oneShotVerdict` or merge all exits. **Use §6.6 unchanged.** A logical
return alone is not a barrier: no physical frame moved, the entry cells
are unchanged, the return copies are SSA, and the entry contract rules
out closing or firing a continuation on that return. A pure prefix may
therefore replay through the return. Do not widen the rule: a `post` exit
or one at/past the first writeback producer still cannot merge. Even `p`'s
pure `%16` is post and past `%4` feeding r4's φ (`firstSnapshotPoint`,
`mergeEntryExits`, `trace_exit_attach.zig:1392–1468`). It needs G6a too.
Ordinal zero, entry walls and legal merges stay entry-coherent. The
ordinal record is not authority to pop on a merged exit.

- No **pre-motion** body attachment, anchor-relative seed, loop-done link,
  sibling handoff, bridge, or framed child from a glue page. Reject at
  `attachWith` before own/merged resolution and in both cached and
  scanning source classifiers (`buildFrameMemo`/`computeAnchorFrameGuard`,
  `buildExitFacts`, bridge and link eligibility). Depth zero after a pop
  need not be the anchor, even if proto **and** pc match recursively.
  `exitFrames`/`EntryFrames.ofRecord` cannot represent a pop. Keep the
  incoming links from real loops, the successful `.link` and typed caller
  chain. `glue_caller_next` is an **entry miss** with unshifted pointers,
  not a side exit. Keep 6081c40c's reachability walk to the end of merged
  chains and re-head instead of closing a cycle. Never retry a glue sibling
  after a body restore. Heat and enter **after** motion at the leaf (G6a).
- Keep `collectGluePops`/`findGlue`, `selectRunnableGlue` and
  `emitInlineGlueEnter`'s contract: full terminal prefix pinned before any
  effect, matching parent proto/pc and return wiring, fixed demand,
  adjacency, non-vararg parents, plain frame controls, no in-flight parent
  or intermediate frame, no open upvalue in the popped range. Keep the
  writable-base alias check as each return exposes another caller; a cell
  in a surviving ancestor is not a cell of the departing callee. No new
  `ret_close` pop, protected return, `pcall`/`xpcall` recording in glue,
  vararg inline, non-adjacent frame, host call, precise promotion or peel.
  F4b does not lift these refusals. A temporary handler may be present at
  a guard without being a legal terminal push.
- Preserve the descent, Unicode, seed, region/silence, allocation blackout,
  pending-top, final-cut and execution-log restrictions. Check the maximum
  **number of pushes** required by any restoring record or the link for
  `next_call_seq` headroom in both entry walls and `noteGluePrologueDecline`;
  total pops do not give sequence numbers back. A failed `guard_room`
  resumes **before** its push: do not require its failed window at entry.
  Keep `RoomAux` relative to initial callee depth/base (net frames and
  extent above that base), even though the native slab pointers shift.
  Each restored push has passed that guard. For F3 scratch, prove capacity
  from the producer's guarded extent or require the extra end at both
  entry walls; never rely on the terminal target's smaller width. Keep
  seed bounds distinct from intermediate writes and check before access.
- Exhausted budget, unavailable evidence, missing boundary, invalid
  restore or unsupported store refuses the **whole conversion**, never a
  partly committing page. Until Phase 11 keep the ordinary entry-replay
  fallback (clear own names, no glue attachment), or abort the recording
  if its entry/terminal is unsafe. OOM follows existing ownership rules.
  Switch off: no glue record capture or new entry requirements. A failure
  to lower a valid committed trace is not permission to change its exit
  contract: decline that native page, with IR execution only where allowed.

**G5. Two materializers, one VM operation.** `irinterp.materializeExitRecord`
and the native restore trampoline both receive the slab at `A`:
`execGlueFlushed` selected the ancestor window, and `emitInlineGlueEnter`
shifted `rdi/rsi` *before* ABI parking. Do not shift again or index from
`NativeSeedCtx.base`. Keep those pointers through the committed tail.
No frame move or terminal φ flush on that tail. Keep the `opMayExitInBody`
/ `committedExit` agreement between liveness, descriptors and stubs.

- Remove `nativegen_restore.build`'s blanket assertion. A `.link` page's
  loaded and written slots are **invariant** until terminal writeback
  (`nativegen_alloc.analyzeInner`), not loop homes. A `.boxed` pass-through
  is an entry `slot_load`: restore the whole tag and payload by `.copy`
  from the unchanged slab, never `flushTag(.boxed)` or the terminal's tag
  scratch. Assert no carried rows for glue; refuse an unproved source.
  Stage closures before slab writes, apply earlier sunk stores once and
  order slab reads before writes, including `slab_moves` for permutations.
  IR uses SSA values even for a result whose old frame is about to go.
- On return to the VM, take the **last owner's current** top frame, not
  the dispatcher entry or a predecessor in the ledger. For a glue record
  it is still the original callee of that glue. Before any change, check
  its identity, the prefix and that `frames[depth−1−k].base == A+B`.
  With the lease held and no GC, yield, nested dispatch or retirement
  between restore and publication, drop each departing activation by its
  own `call_seq` top down. Lower depth, set `stack_top` to the survivor's
  fixed end and keep its closure, return wiring and sequence. **No**
  `doReturn`, close, result copy, or second store. The record already did
  every register move. Preserve the caller beneath the survivor.
- Factor the pop and push work out of `pushExitFrames`/`pushInlinedFrames`
  and `execGlueFlushed`. Install images from the staged closures at
  `A + image.base_off`, not `survivor.base + image.base_off`. For ordinary
  F1/F4 restores `A` is their entry base. Freeze each caller pc and pending
  control, mint fresh sequences, install the current fetch image, and set
  the leaf pc even for a pop alone. Publish both region contexts (clear
  the caller at depth one), then F3's pending top **once**, relative to
  that leaf, without extending `stack_top`. Assert the contexts and GC
  witness before dispatch reload, including pop-only and top-only exits.
  Return `.resume_frame_motion` so cached frame, registers and instruction
  image are reloaded. Do not look up the next handler in the old image.
- The tier-1a successful link uses the same operations with `K` and
  `gm.pushes` (plain images, closures saved from flushed `callee_slot`s
  before moving frames), the link pc and no top. Only this link ticks
  `tickCallEntry` per push, never an exit restore (D5). Report crossings
  to the optional glue census in depth order: retain each popped return's
  source pc and dynamic flag at `recGlueReturn` for `RetFacts`, and use
  the D3 push notifications. No fake host return or pointer identity on
  the wire. Native success keeps `emitInlineGlueMove` and its budget,
  `pushed_frames` marker even for kR0C, seed context and direct jump.
  A later guard must not apply those earlier moves again.

**First change: pass the descriptor index.** Keep §6.2's generic
trampoline. F3 `restoreExit` took 83 steps with one row, 164 with two
stores; `desc.indexOf` costs 13–14 per missed comparison. The stub
already knows the descriptor entry. Bake its index at compile time for
all committed exits, including raise, keeping the real IR index for the
ledger, diagnostics and `fired` attribution. Verify the pair in Safe.
Measure this separately before enabling glue. No per-exit machine-code
copies of the restore in F2. If the budget below fails, report the
figures before considering §9 B1's on-demand hot compiled restores.

**G6. Every consumer.** One glue-body exit receipt and one operation for
G5, not an alternate dispatcher. Keep a link hit distinct from a guard:
`runs = hits + guard_exit` on entered bodies, with committed restores a
subset of `guard_exit`. Add the pop count to `frame restores:` and report
committed glue exits separately from successful links and merged guards.
Print `pops` with exit records in `trace.zig:5829–54`. In the glue owner's
`.committed` arm Safe-assert last row, `.normal`, and result identity:
owner, exit and nonzero own snapshot id all agree.

| Route | Required action |
|---|---|
| `tryRunGlueTier1a`, `finishChainGlueExit` (including `tryChainExit` and `runLinkedBurst`), `routeExitSide` | All reach `execGlueFlushed`; **even a native dispatch** can run that IR body. Stage `gres` immediately. Distinguish `.committed` before testing for `.link`; consume its own `snapshot_id` and apply G5. Only a merged/ordinary failure returns to the old `post_pc`. |
| `tryRunGlueNative` | Its own `runCapturingLedger` can return just **one** glue row, with zero native pushes. Stage its closures and enter `consumeGlueBurst` directly. |
| `enterSelectedTrace` and the patched loop lane | The full path and `finishLoopLane` stage the result before `consumeNativeEntryHead`. A glue-crossing ledger or silent result goes to `consumeGlueBurst` even with no earlier motion. The lean lane consumes only its own scalar result; test the handoff, not a fictitious direct glue entry. Keep one-shot `consumePushedDescent` separate. |
| `consumeGlueBurst` | Drain the silent prefix and settle provenance once. A silent link with no suffix has already moved. A restored guard always reports a terminal, normal-outcome `.committed` row, even behind a silent prefix or at the ledger cap. Handle it in **both** the glue-owner accounting switch and the last-glue-owner switch before the `post_pc` return. Use `row.id`/`row.exit`, not the armed head, and validate against the final result. |
| Non-glue last owner after a glue link | Keep `consumeGlueCommittedRow`, `resumeCommitted`, exit-side routing, `resumeTopFrameAt` and F1/F3 motion on that owner's frame. No pop from a previous glue. A failed glue prologue/seed retains its own old callee and the existing typed re-arm rules. |
| `trace_chain`'s native chain drivers and `replayLedger` | These hold an unchanged frame and suppress glue with `glue_ok = 0`. A jump into glue there can only decline before the body. Assert this; do not pop in the chain driver. A chain **request** for IR glue returns to `finishChainGlueExit` above. |

For a glue owner share the static checks and committed counters of
`consumeCommittedRow` (and the direct IR equivalent), not an ordinary
loop's hot-exit policy. Local laps and forward credit are zero. Apply
`allow_region` and the zero-work region receipt once, **before** dropping
activations; retain the existing caller-keyed restriction after prior
motion. Count committed work by §6.7, not a completed loop or a link hit;
a budget exit is not progress. Do not heat, gate or retire an unrelated
loop at the same numeric pc. No call to `armAtCommittedResume`,
`noteTakenExit` or `maybeArmGlueAfterDispatcherBurst` on a glue body guard.
Successful links and their silent bulk accounting stay as in doc 87.

**G6a. Keep the continuation after motion (H1).** This is not an
exit-side arm at the old anchor. On a real return `opRet:14703` calls
`onRetResume`; an entry miss at the caller has a chance to become a
`.cont`, and the patched `jcont` runs the other arm. G5 no longer executes
that return. Its earlier cursor is **not** an entry for the new state.

1. At the end of the shared VM operation, after the one receipt and after
   frame/pc/context publication (before reload, no recorder or patch
   work until the last use of the old owner and ledger), take the actual top's proto, `resume_pc`,
   absolute base, `call_seq` and current image. Heat **that** continuation
   once for an own, productive, non-budget glue exit, IR or native. No
   heat from a wall, merged replay, silent success, prior owner or link;
   a replay gets its ordinary `opRet` hook. No synthetic return event or
   `.ret_cont` transition. Use the tagged `contAnchorPc(P)` key (including
   proto id), **not** an untagged `.continuation` that requires a `.link`
   and aborts at depth-zero return. The owner of heat is the leaf site,
   shared by exits and real returns there, not the source trace. No new
   cache, pending kind, anchor kind or steady-state allocation.
2. Factor `onRetResume`'s settled/live test, `resumeRefused` and
   `noteResume` (`trace.zig:4969–5114`) into the common continuation
   probe. Use `hotcall` and the same gate, retry, abandonment, repatch
   and sibling policy. Keep the settled/image fast path: **no map probe
   at a live patch or settled refusal**. A cold site uses the existing
   counters. Require an ordinary resumable bytecode boundary, no F3 top
   or multret consumer, suspension, recording, pending request collision,
   logging or interfering observer. Keep vararg, system, return and loop
   patch exclusions. **The glue caller**, not `resumeRefused`, checks pc
   zero (reserved for the head even unpatched) and pending call, return,
   replay and exit anchors before probing. Never overwrite another request
   or settle a transient refusal. Check the restored **leaf** is not
   `in_flight`; a suspended caller underneath may be. `ctl.cont` and
   `protect` on the leaf govern its eventual return, not entry at an
   ordinary instruction inside it. Preserve both; only the interpreter's
   real return or the existing guarded return path may consume them. Keep
   normal entry checks including open-cell/seed checks and the one-shot
   descent and return controls; a pushed handler retains its real pending
   caller, never a fabricated plain caller. A declined attempt leaves the
   restored state intact. A real loop/head patch still executes normally.
3. On threshold file `PendingRetAnchor` with `host_call_pc=no_host_call`,
   **leaf** base and sequence. No source pointer survives the lease. It
   sets `FastBit.ret_anchor`. `resume_frame_motion` reloads the leaf and
   parks `.fast` for `.full` when `!runFastPath()` (including the patched
   loop and backedge paths, `interp:12773,12865,15122`). The next prologue
   calls `maybeStartCont` before mirroring. Like `startFramedContinuation`
   it consumes or discards immediately on proto/pc/base/sequence mismatch;
   recheck eligibility before arming. No request overwrites another.
   Start at the canonical leaf instruction with `anchor_abs_base` set
   from that leaf, not A. Commit qualifies the one-shot patch immediately
   (`trace.zig:5697`). Keep `.cont`'s existing terminal/minstitch rules,
   including bounded abort/backoff on short paths into loops. Count cold
   attempts and aborted recordings separately, not as entries.
4. On a live patch, or after repatching a surviving trace, **dispatch the
   new image**. Finish the previous call's bookkeeping before any new native
   call. `reloadTopFrame` obtains current code even if a patch drain changed
   generation. `opJCont:12996` runs `oneShotGate` and its lane/walk; on
   refusal execute the canonical instruction once, never re-enter the same
   patch without progress. No second dispatcher, no per-guard scan for a
   target. No motion fast path may bypass this for a 0R0C own exit. The
   ordinary entry wall still applies to **all** arrivals at this pc, not
   just the glue exit: exercise other callers, ordinary fallthrough and
   different live inputs. Check no pending-top consumer gets patched.

A later direct edge needs the same materialized values, motion contract,
leaf key and independently guarded continuation. The VM route is required
even then (IR, warming, capacity cut, unarmed/retired target and entry
miss). Only its successful handoff could be bypassed, not the recorder,
restore plan, target policy or fallback. Never point a current glue guard
slot at a `.cont`: neither the physical stack nor ledger grammar would
match. No direct native motion edge is needed for this increment.

**G6b. Why the terminal row fits.** Induct on transfers, not on the
observed burst length. A fresh `NativeResult` starts at length zero
(`nativegen_artifact:1148`). Every reporting transfer that appends and
then chains checks **after** append: `emitReturn` with a slot, deopt,
rows-mode call/return and the exit-side adapter (`nativegen_emit:957–72,
1058–1101`, `nativegen:3069,3200,3657`, `nativegen_adapter:409–17`).
At CAP the armed jump yields to `shared_exit`, not a child. A region
bridge can jump directly only at pre-append length ≤ CAP−2; at CAP−1
it takes the capped deopt tail (`nativegen:3432–64`). Rowless transitions
and caller misses do not increase length. Silence starts with zero rows
and cannot restart behind reporting (`nativegen_emit:2015`); a glue body
cannot enter behind a nonempty silent suffix (`:1673–76`). Thus every
entered body has length **< CAP**. No intermediate append precedes its
own guard tail. At 31/32 it appends the last `.committed` row normally
and stops; no forced yield or dropped row. At 32/32 it could not have
entered. Exercise both sides and the bridge exception; test a silent
prefix separately, not the impossible 31-row silent suffix into glue.

**G7. Tests and the changes that must break them.** Use `interp_glue_test`
and the module tests. Run each program against tier 0, IR and native,
commitment both ways. Pin the actual firing (owner, instruction, own
snapshot, pops, pushes, leaf proto/pc, store set and descriptor `fired`
on native); output alone also passes on a replay. Keep the existing
mid-glue coarse test as the off leg. For each mutation below demonstrate a
failure, not just a trace dump. Use a focused recording fixture for an
unreachable malformed shape, not a VM switch to manufacture it.

1. Put a non-idempotent sunk store on each side of a return and a cold
   branch before the first return, between two returns, after the last,
   and inside a fresh call. Force the caller and callee pc ranges to
   differ, then repeat with recursion and identical pc numbers. Check
   exact values, nil fill, truncation, fixed-demand dynamic return,
   traceback and survivor sequence. Substitute terminal `K` for `k`,
   subtract `R` for `U`, omit the pop-only publish or replay the prefix.
2. Exercise 1R0C, 1R1C, 2R1C, 1R2C and max depth, unused reservation,
   temporary push deeper than the terminal, reused inline depth, return
   from `__lt` into a caller branch, phase-1 `finish_op`, zero-trip and
   both `for_loop` directions. Replace the frozen stack with the live
   one, use the anchor for the caller pc, drop `a+3`, or let a handler
   use a stale plain-call proto at the link. Include `guard_room` failure
   before push, exact capacity/one short, and exhausted sequence space.
3. Share a vector and stack across retargets. Swap two boxed entry cells,
   overwrite a closure source with a pushed row, read a caller upvalue,
   reject a pop exposing an aliased local, and use non-maskable slots with
   an immediate collection. Rebase a shared vector twice, relocate a
   scratch destination as a seed, remove staging, or apply a later store.
   A short interpreted span then a wider cold F3 consumer after a pop
   must lose its last argument if top publication is removed.
4. Exercise each reachable G6 route. Force a one-row native result, a
   multi-row burst with and without earlier moves, a patched entry and
   a silent prefix with a reporting suffix, including the cap boundary.
   Break the IR result dispatch, each of the two native switches, closure
   staging and survivor region publication separately. Check both region
   keys before reload, no stale fetch after a pop, no stray activation,
   no double charge, no phantom hit and no census depth drift. Preserve
   the native chain blackout test, mixed caller shapes, opposite-order
   chain test, retirement and full-miss termination; mutate the cycle
   check with a bounded structural walk, not a hanging guest.
5. At and one past the record, slot, frame, pop, shift and seed bounds,
   and under allocation failure, check refusal without partial state or
   leaks. Corrupt `k`, first base, ancestor identity, scratch density,
   closure ref and leaf pc individually. Force `Unrestorable` and cache
   memo allocation failure. Pin wire round-trip with shared and pop-only
   records, stable ids after keyframe replay, GC stress, coroutine yield
   after restore and the eight-mode gate. Logging still disables glue
   execution; assert that rather than taking logging parity for coverage.

6. **Alternate-arm continuations.** Keep both review programs as formatted regression
   fixtures and measured rows. `frame(k)` sums the first 100 integers in
   an inner loop, sets `x = sum + k`, then on even k adds another sum
   through 99; odd k does `x = (31*x + i) % 65521` for consecutive
   **straight-line** i. Run 200 rounds of 1,000 calls. `d2` increments
   a table cell before testing parity and has 60 steps; `p` computes
   `q=3*x` before the test and adds it into the cell only after the 30
   steps. Preserve the guards and outputs (4,328,475,400 / 200,000;
   4,323,713,200 / 1,665,000,000). Assert the **paired** sequence with
   a test observer: firing, restored `(proto,P,base,seq)`, entry there
   and completed alternate-arm terminal on that activation. For the off
   leg follow the replayed return to 4. Count once per firing; never infer
   a run from a patch or include the even-arm continuation. Require
   the coverage gate below and report exact paired counts against F4b; on IR require actual continuation execution.
   Keep test observations out of release dispatch. Drop the hook, heat the
   old pc, stamp the departed sequence, hold stale code, suppress the
   fast-mode flip or count just the even arm: each must fail. Test cold,
   live, gated, repatch, retirement, changed sequence at the same base,
   changed proto/pc/base, pc zero, existing loop patch, F3 top, GC and
   allocation failure. Repeat with a pushed leaf and IR-on-native.
   Separately force a **pre** guard after a logical return, before any
   effect, post point or writeback producer. Assert merged `snap=0`, no
   frame move on the exit, ordinary `opRet` heat and continuation entry.
   Mutate a pop barrier back in. Keep a post control and an earlier sunk
   store control that must restore; a merge-all mutation must fail too.

7. In the caller's numeric loop, resume on a suffix of ≥48 recorded IR
   instructions leading to its traced backedge. Assert a stitched `.cont`
   commit, `.backedge_interp` and subsequent native entry. Just below
   `minstitch`, count attempts through abandonment, then assert the site
   settles and no more attempts accrue. Drive two hot exits on the **same**
   glue to distinct leaf pcs; require both continuations and paired hits.
   Mutate the pc-zero and pending-request checks independently. Restore a
   metamethod leaf and check its caller's pending `finish_op` completes
   exactly once after continuation execution. Check the dump's `pops`.

**Budget and Phase 11.** Reuse the undo arrays and bitmap, flat shared
vectors and stacks, and already allocated exit scratch. No allocation per
pop, push or steady firing (cold sites use doc 44's maps), no scan of
the trace or suspended call stack in the new motion code. At most four pops and three pushes; capture scans the
active bitmap words and definitions, validation and rebasing are linear
in the stored rows plus referenced slices, not a copy per sharing record.
Keep 2,000 records and 65,536 slots per candidate. Check `Snapshot` still
fits 24 bytes on x86-64. Charge descriptor bytes, compile instructions,
spill count and code bytes separately from firing cost. Use §8 and the
§6.18 budget: compare against **reviewed F4b**, ≤+0.1% board geomean,
explain every row worse than +0.5%. Re-run the ten rows and a wide
store-heavy ring (four returns, three pushes, alternating branches and
many warm successful links). Require no lost native links or fallback
hidden by a lower refusal count. Report exits per shape, actual pops and
instructions per crossing; measure hot restores separately from the
successful `.link` path, which must not walk records. No wall-clock tests.

Against reviewed F4b the **whole-run instruction count** on each of
`d2`, `p` and a 20-step effectful variant must be ≤+0.5%, including
warmup, and `d2` and `p` must each retain ≥99% of F4b's guard-to-native
entries. Compare completed terminals and guard-to-next-entry samples by
matched route. Report attempts, aborts and entries separately at `tick:14`,
`reap:3` and `main:132`. Check bounded recording work, no lost patches
and no extra map walk once settled. These gates are additional to the
board gate, not averaged into it.

Reconcile all 45 F3 instances by shape against F4b and the new run; the
same population with just this refusal lifted would be **628/629**, not
629/629. `glue` must disappear as a family refusal. Identify any newly
exposed per-exit refusal by opcode and ordinal; do not just relabel it.
F2 needs no new arm kind. It removes a reason to keep `entry_replay`,
not the last one. Before Phase 11 account for `str_gmatch`, Phase 10's
store rules and every budget/metadata failure. When entry replay goes,
refuse an unrepresentable candidate before publication; never discard an
already executed effect. Keep explicit entry-state exits (wall misses,
seeds and proven merges), the incoming exit-side glue path and typed
caller-miss chaining. Retire the old `.loop_done_linked` entry-replay
route with its producers, not the committed loop edge into glue.

#### As built: F2 (2026-12-24, 8b091f2c and dfd787e9)

As designed in G1–G7. What the design left open, or what a reader should
know first:

- **The record.** `Snapshot.pops` counts the glue's returns that had run.
  `Survivor.resolve` turns it into the frame that is left, its proto and its
  base. A record's slots and frame bases are relative to the terminal common
  ancestor, once finalize has stripped the shift the glue did not use.
- **The restore.** `resumeGlueRecord` drops the popped activations
  (`moveGlueFrames`), then installs the record's frame images or, when it has
  none, publishes the survivor. A successful `.link` on tier 1a uses the same
  operations. `noteGlueResume` then heats the leaf's continuation through the
  probe a real return uses (G6a).
- **The extent.** `Snapshot.slabExtent` is computed from the base it is
  given and reads no proto. `validateFramed` checks the cached width against
  the leaf's proto, and `guard_room` checks the callee's whole window before
  each push.
- **The descriptor index.** An exit stub stamps its zero-based descriptor
  index into `NativeResult.snapshot_id`; `restoreExit` replaces it with the
  public id. The search by instruction is gone.
- **`guard_room` without a wall.** A push into space that earlier returns
  freed may need neither check. It then emits no branch, and
  `opMayExitInBody` says so.
- **Merged exits** still replay from the caller's `post_pc` (§6.6), and a
  glue page still takes no arm on a body guard.
- **Wire v13:** `SnapRecord.pops`, and `Trace.glue_pops`, the glue's returns
  in order.
- **Tests:** `interp_glue_boundary_test.zig`, `interp_glue_cont_test.zig` and
  `interp_glue_motion_test.zig`, and beside each module.
  `trace_glue_probe.zig` pairs a glue exit with the continuation that ran
  after it; it exists in Safe builds only. Rows `d2`, `d2_20` and `p` are
  G7.6's programs.

### 6.19 Side traces that start inside inlined frames (Phase 9, F4)

Bart, 2026-12-22, asked how a hot exit inside an inlined call should go on
natively: "Never deliberately build anything we are going to replace.
Always go straight to (what we consider at the time to be) the proper/best
solution." The alternative was to push the frames natively and enter a
glue trace in the callee. It was prototyped, measured and dropped.

#### Why

F1 commits traces whose exits lie inside inlined calls, and such an exit
restores its frames and hands them to tier 0 (§6.18 D6). When it fires on
every lap, every lap pays a restore, one to three frame pushes, and the
rest of the lap in tier 0. array3d with its default size (300, unpacked)
shows it: from the lap where `x*x` no longer fits the recorded element
lane, a `guard_lane` in the inlined callee exits every time. The run went
from 0.42 s before F1 to 9.0 s, 4.04 G to 125.6 G instructions, which is
worse than tier 0 alone (92.8 G). The board runs size 80 and barely shows
it. The dropped prototype reached 34.5 G.

LuaJIT has no such case. A side trace may start in any frame:
`lj_snap_replay` seeds the recorder with the parent snapshot's slots, frame
slots included, and sets `baseslot` and `framedepth` from them. Nothing is
pushed at run time, because the parent's exit already wrote those slots.

#### The design in one paragraph

The child is an ordinary exit-side continuation (doc 56) of the ROOT's
frame. Its recording starts with the exit's inlined frames already open in
the recorder, as though it had inlined them itself. At run time those
frames stay virtual: the parent jumps into the child with the same frame
base, no VM frame is pushed, and the child returns from the callee as an
inlined return and links to its root like any other continuation. Frames
are pushed only where they are today, when a run ends inside an inlined
call and tier 0 has to go on (`pushExitFrames`).

#### Decisions

1. **E1, what a framed anchor is.** A framed anchor is the root proto, the
   leaf resume pc, and the frame list of the exit's record without its
   closures: per frame the proto id, `base_off`, `caller_pc`, `ret_dest`,
   `ret_count`, `protect`, `cont`, `phase`. `TraceState.frame_anchors`
   interns these by content. An index is never reused. The table holds at
   most 16,384 anchors; past that a framed exit that gets hot gives up and
   goes on as F1 has it, and `--jit-counters` counts it. The anchor's `AnchorKey` is
   `(root proto, FRAMED_PC_BIT | index)`, with `FRAMED_PC_BIT = 1 << 30`.
   - Two exits with the same frames and pc share their children, as two
     exits at one pc do today. Two different paths to the same leaf pc
     never do: their windows and returns differ.
   - Counters, gates, strikes, revival, sibling limits and region nodes
     are keyed by the exact `AnchorKey`, so they need nothing new.
   - The index comes from the order in which exits get hot, a pure
     function of the receipts, so it is the same in every run.
   - `anchorKind` gets a fourth class, `.framed`. The compiler's limit on
     code length drops from `1 << 31` to `1 << 30`. Code asking
     `anchorKind(pc) != .loop` means "one-shot" at nearly every site, and
     those become `isOneShotAnchor(pc)`; the `switch`es are exhaustive and
     get their arm. `entryPc` is a pure function of the pc and cannot
     answer for a framed one: it is unreachable there, and code that needs
     the real pc reads `entry_frames.leaf_pc`. Each remaining read of
     `anchor.pc` as a bytecode index is audited (list below).
   - Where an anchor pc stands for a place in the ROOT proto's loops, a
     framed anchor's place is its outermost `caller_pc`
     (`TraceCode.rootPc()`, and the recorder's twin). Two readers matter:
     `continuationReachesEnclosingBackEdge`'s inner anchor, and
     `linkKindAt`, which tells whether a `.link` finished an iteration of
     the loop it enters. With the raw framed pc every inner back-edge
     would count as enclosing, and no completed lap would be counted.
     The first of them also uses its anchor as a loop header, to scan as far
     as that loop's closer. A place is no header, so there the scan's end
     comes from the innermost loop that holds the place; otherwise the flat
     128-bytecode cutoff would come back for long bodies.
   - No bytecode is ever patched for a framed anchor, no hot counter ticks
     for it, and no dispatcher lookup by a real pc can find its traces.

2. **E2, the entry state.** At a framed anchor the slab is coherent for
   every window from the root's base to the end of the leaf's
   (`entry_window = leaf.base_off + leaf nreg`), exactly what the exit's
   restore and F1's record rules already leave. The frames' closures are
   not in the slab. They travel in `ExitClosures`, where F1 puts them: in
   `NativeResult.exit_closures` between native pages (the adapter writes
   them), in `TraceState.exit_frames` between runs. A slab place for them
   was rejected: it would sit past the window `guard_room` proved is there.
   The child's own entry declines when its seeds do not fit, as any seeded
   page's does.

   Every producer and holder of them, in both tiers:
   - A framed restore (native and tier 1a) and a framed exit's
     materializer (the adapter; `irinterp.materializeExitSide`, which
     passes no closures today and asserts there are none) write them and
     set `closures_set` in the result.
   - A run entered at a framed anchor starts with the staged closures in
     its result and `closures_set` on; any other run starts with it off.
   - `stageExitFrames` stages whenever `closures_set` is on, whatever the
     exit reason (today: only at `.committed`). It is still one compare on
     every other run, and it follows every run, so the staged closures are
     always the last run's.
   - They stay valid until the next run or push. Nothing between may
     allocate on the GC heap. The Safe check stamps the object count when
     staging, so a child that allocated and then fell back to its entry is
     stamped after its allocations. The staged owner is either a record
     (trace and snapshot id, as today) or a framed anchor.

3. **E3, starting the recording.** `RecordingSession.startFramed` arms with
   `anchor_num_registers = entry_window`, and a second field,
   `root_num_registers`, holds the root proto's own count (equal to the
   first for every recording but a framed one and glue, which takes no
   records). Each reader names the one it means:
   - entry window: the lazy `slot_load` (`refOfAbs`), `noteEntryKind`, the
     entry-guard limit in finalize, the first seed slot, `uvload`'s window
     (it exits when a cell is open over any of it);
   - root window: `exitBoundary`'s admission, the depth-0 records
     (`commitExitSnap`, `addPostExitSnap`: the range walked, the liveness
     row of the root proto, `register_count`), `exitSnapshotsValid`, the
     open-upvalue slot alias, `closeDynamicTerminal`, finalize's
     `flush_limit` and its `phiLiveRow`.

   A peel never happens in a continuation, so its readers do not care.
   `startFramed` then opens one `InlineFrame` per anchor frame with its image, and
   sets `base_off` and `inline_depth` from the innermost.
   - `callee` is a new entry seed, `InputKind.entry_closure` with the
     frame's index as `source`, loaded by a `slot_load`. A captured
     variable of the callee is then an ordinary `callee_upvalue` seed
     whose `callee_slot` is that seed's slot, and a record's
     `FrameRecord.closure` is that ref.
   - `InlineFrame.ret_dest`, `ret_count`, `finish` and `meta_keys` are
     derived from the image by the inverse of `frameImage`. For a plain
     call it is the identity.
   - The recording begins right after `pushExitFrames`, so tier 0 runs the
     real frames while the recorder treats them as inlined, which is the
     relation every inlined call has during recording. `anchor_abs_base`
     is the root frame's base.
   - A slot of an entry window is `.undef` until read, and then `.input`:
     the slab holds it, so records skip it as they do anchor slots.
   - No open upvalue points into the entry windows above the root's: the
     frames were just pushed and have run nothing. Safe builds check it.

4. **E4, what the recording may do.** Everything a continuation may. While
   frames are open its exits are framed records (F1), and those can get hot
   and have framed children of their own. After the last return it is at
   depth 0 in the root's frame, and links or ends as any continuation does.
   `atAnchor` never holds, since a framed pc equals no bytecode pc: a
   recording that comes round a loop inside a callee spends `loopunroll`
   and aborts. It cannot link to a loop root of the callee's own proto,
   whose base is not the root's; it aborts there too. The exit then gives
   up after `tryside` attempts and goes on as F1 has it. Such an abort is
   counted by reason, so the board shows whether it matters.

5. **E5, which exits attach.** `attachOwnRecord` admits a framed record
   when all of these hold:
   - the parent's shape is admitted today, and the exit restores its own
     record, with complete provenance and no `loop_test_copy` or `loop_done`
     role. A framed trace is itself an admitted parent (its shape is a
     continuation's), so a grandchild needs no rule of its own;
   - `P` is no multret consumer and no loop header of the leaf proto
     (`Ctx` keeps one header bitmap per leaf proto it meets; today's is
     the anchor proto's);
   - `P` reaches a `ret` in the leaf proto, each middle frame's
     `caller_pc` reaches one in its own, and the outermost `caller_pc`
     reaches the enclosing back-edge of the parent's `rootPc()` in the
     root proto (`continuationReachesEnclosingBackEdge`);
   - every frame is of a kind the recorder can reopen (F4a and F4b below).

   `exitResumePc` keeps answering the real pc. A new `exitServePc` answers
   the anchor pc children are looked up by: the same pc for an exit without
   frames, the framed anchor pc otherwise (interned when the exit is first
   wanted, kept in `exit_facts`). Everything that looks a child up, compares
   with a child's anchor, or files a revival uses `exitServePc`; everything
   that indexes bytecode or resumes tier 0 uses `exitResumePc`.

6. **E6, entering a child natively.** The exit's adapter does what it does
   today plus the closures: it stores each frame's closure into
   `result.exit_closures` BEFORE any slab write, since a closure can be a
   slab-resident input a callee row overwrites (F1's read-before-write
   rule), then writes the record's rows, then jumps. The child's prologue
   copies the `entry_closure` seeds from the result into their slots, after
   its capacity check, in append order, so `callee_upvalue` seeds that read
   them come after. `canInlineSeeds` accepts the kind, so no C call is
   added per lap. The parent's exit location map gets a row for each frame
   closure of an attachable exit; one that is not held at the exit refuses
   the adapter (`.not_held`), and the exit then goes through the runtime.
   A run the VM starts at a framed anchor first copies
   `TraceState.exit_frames` into the result.

7. **E7, when the run ends at a framed anchor.** Two ways lead there. A
   child can fail at its entry: an entry guard, a seed decline, an exit
   merged to the entry. Or the hop can stop between the adapter and the
   child: a full ledger yields (row `.yielded`), or a silent run's budget
   ends there and answers with the resume pc in the exit's metadata. In
   both the state is the entry state, and tier 0 needs the frames. So
   whatever names the resume of an exit whose adapter ran (the ledger
   replay, the silent metadata, a chain's `walk_pc`) names `exitServePc`,
   which carries the frames, and never `exitResumePc`. A run whose
   resume pc is a framed anchor pc is treated as a framed committed exit
   everywhere: `Vm.pushAnchorFrames(anchor)` pushes the anchor's frames with
   the closures of the result, sharing the body of `pushExitFrames`.
   - The closures are intact. Only a framed exit writes
     `exit_closures`, and a run that ends at a framed entry took none after
     the hop that brought it there.
   - `ChainResult.resume_pc` and a replayed ledger may carry a framed pc.
     The places that turn one into an `EntryDirective` go through one
     function, `resumeAt`, which is the only one to see the difference.
     `resumeAt` runs before any reader of the chain's resume pc
     (`consumeSideTraceWantAtResume`, `maybeArmContinuation…`,
     `maybeArmGlue…`), so those never see a framed one. In Safe builds every
     `EntryDirective` arm that carries a pc refuses `FRAMED_PC_BIT`.
   - **Refusals.** A hoisted entry guard names no exit (`exit_instr =
     maxInt`, both tiers) and has no slot to patch, so neither
     `noteTakenExit` nor a sibling handoff can serve it. `resumeAt` does.
     When the run ended because the child refused its entry, it first walks
     the anchor's other children (`driveChain` at the framed pc). When none
     serves, it counts one refusal on the ANCHOR (`FrameAnchor.refusals`),
     pushes the frames, and at `hotexit` refusals files a framed recording
     request there and starts the count again, while the anchor holds fewer
     than `max_traces_per_anchor` traces and is not barred. A capacity
     decline does not count: a sibling would decline too. An exit merged to
     the entry is a refusal like the others. A run stopped by the ledger cap
     or the silent budget refused nothing: it pushes the frames and counts
     nothing.
   - Framed anchors use none of the program-wide want slots
     (`wants_side_trace`, `wants_prime_side`, `wants_head_sibling`):
     `noteTakenExit` stops after the exit-side route for a trace at one.
     Tier 0 stands at `P` when `resumeAt` runs, so no want has to wait.
   - A merged entry exit has a slot, so two siblings can hand over natively
     there (`.sibling_handoff`). A hoisted guard crosses the runtime once
     per switch of type, as at every other continuation, without a push.
     The parent's exit counts its own routed misfits towards `tryside` as in
     doc 56.

8. **E8, routing.** `routeExitSide` serves a framed exit the same way, with
   the chain walked at `exitServePc` and windows `entry_window` wide. It
   offers no loop root and no glue there, since both are entered in a frame
   of their own proto. When nothing serves, it pushes the frames, and a
   wanted exit has requested its recording first. The pending request
   carries the framed key and the pushed leaf's `call_seq`. The next
   dispatch is at `P` in that frame, so it starts there or, at any
   mismatch, is dropped: a framed request never waits.
   `consumeCommittedRow/Exit` heat an attachable framed exit
   (`noteTakenExit`), which today they skip.
   Routing comes before every push. Today three sites push a framed exit
   without asking: `resumeCommitted`, the lean loop lane, and
   `pushChainExitFrames`. Each asks `committedRoutes` first (after the
   closures are staged) and pushes only when the exit does not route. A
   chain that ends in a routing framed exit is served in turn, within
   `committed_route_hops`. Every early return of `routeExitSide` (not
   offered, nothing serves) goes through `resumeAt`.

9. **E9, regions and silent runs.** A framed child is a region node like
   any continuation, keyed by its anchor. The exit-side edge into it and
   its `.link` out are the existing kinds. Its rows charge the root's
   activation (`call_seq` of the root frame), which is the frame that is
   live while it runs. So promotion and silent execution need no new rule,
   only the `exitServePc` lookup. Owner election does need one: it compares
   member pcs with loop extents and the dominator tree, and a framed pc lies
   in none, so one framed member would leave a whole nest without an owner
   and unarmable (doc 58 measured 284 ms against 73 ms for that on fft).
   The builder therefore gives each node a place, the anchor pc or for a
   framed anchor its outermost `caller_pc`, and uses the place in
   `comp_pcs`, the boundary-source test and the dominance envelope. The
   framed pc stays the node's identity. Several nodes may share a place.

10. **E10, what a trace carries.** `TraceCode.entry_frames` holds the leaf
    pc and the frame images (borrowed protos, as `exit_frames`), empty for
    every other trace. `TraceCode.entryWindow()` answers `entry_window` or
    the proto's register count, and replaces
    `anchor.proto.num_registers` wherever that means "slots the entry may
    read" (nativegen's seed base, capacity bound and boundary plan, the
    seed list's start in `seedTraceInputs`, which must widen the window for
   a framed trace without seeds too, the entry-guard check). Where
    it means the root's own window (a depth-0 record's `register_count`)
    it stays. Slots at or above the root's register count are dead at a
    `.link`, so `phiWritebackKept` refuses them, ahead of its rule that
    keeps every slot read at entry. The trace wire format
    gains `entry_frames`; the visualiser names such an anchor by its leaf
    proto and pc.

#### Sites that read an anchor pc or window as the root's own

Checked one by one when built, each with its answer in the commit:
`driveChain`'s `walk_pc` and window; `replayLedger`'s eleven resumes at
`owner.anchor.pc`; `driveLinkedBurst`'s `resume_pc`; `noteTakenExit`'s want
at the anchor (E7); `chainEndsEnclosingLoop` (`P` stands for the outermost
`caller_pc`); `TraceCode`'s own classifiers (`computeOwnLoopTest`,
`anchorBranchShape`, `computeContinuationSeed`, the loop-header one);
`glueArrive`;
`doomedServesExit` and `orphanedExitSide`; `resolveSuccessorAnchor`;
`trace_region_topology_build`'s owner election (never owns: it is no loop;
its place is E9's); `Vm.consumeGlueBurst`, which builds
`.resume_frame_motion` itself from the last owner's anchor, a yielded row's
resume pc and the silent resume pc;
`trace_entry_registry` (no patch); finalize's `phiLiveRow` and
`exitSnapshotsValid`; the recorder's comparisons with `anchor.pc` at a
back-edge; `traceser`, `trace_viz` and the `--jit-stats` printers.

#### Increments

- **F4a.** All of E1–E10 for exits whose frames are all plain calls
  (`protect` and `cont` both `.none`). array3d, nbody, ray and
  globals_script are of this kind.
- **F4b.** Protected and metamethod frames: the inverse of `frameImage` for
  them, with `finish` and `meta_keys` read from the pending instruction at
  `caller_pc`, as `finishOp` reads it. Nothing of F4a changes.

#### Cost and budget

- Per hop: the record's rows, one store per frame closure, one load and
  store per closure the child uses, and the jump. No push, no C call.
- Per framed exit that gets hot: one intern (a hash of at most three
  frames). Nothing for one that does not.
- Memory: 32 bytes a frame per interned anchor.
- array3d 300: at most twice the 4.04 G instructions of before F1, and
  native residency back above 95%. *(Residency met, instructions not:
  18.29 G. Accepted for now on 2026-12-22: Bart, relayed by the agent
  steering this doc, "we don't need it back now. We need it back
  eventually". Tracked in the checklist under Phase 9.)*
- Board: geomean no worse than F1's, and no row worse than +0.5% without
  its cause stated. The board gains a row whose element type changes lane
  in the middle of the run, so this class of regression shows.

#### Tests

Each on both tiers, committed exits on, against tier 0's output:

- An exit in a callee at depths 1, 2 and 3 that fires on every lap: one
  child records, binds and arms, and `frame restores` stops growing.
- The array3d shape: a store lane that widens in the middle of a run.
- The child reads a captured variable of the callee through its entry
  closure, for two closures of one proto that alternate per lap.
- The child writes such a variable.
- The callee's window overlaps the parent's entry inputs, with the closure
  in an overwritten slot (E6's order).
- One leaf pc reached through two call sites: two anchors, no sharing.
- Two parents with the same frames and pc: one child serves both.
- A child that fails its entry guard: tier 0 resumes inside the callee with
  its frames. A callee slot that alternates int and float per lap ends with
  two siblings at one framed anchor, and `frame restores` stops growing.
- A nest with two inner loops under one outer loop, one of them with a framed
  child: its region still elects an owner and stays armable.
- A framed exit that gets hot in the lean loop lane, and one at the end of a
  chain: each requests its child.
- A framed exit more than 128 bytecodes before its loop's back-edge attaches.
- A hop stopped between adapter and child, by a ledger filled to its cap
  and by a silent budget that ends there: tier 0 resumes in the callee.
- A child without seeds, on tier 1a.
- Completed laps are counted when a framed child links to its root.
- A child whose own framed exit gets hot (a grandchild).
- An exit of the child after the frames returned: it resumes at depth 0.
- A child that inlines a further call, up to `MAX_INLINE_DEPTH`.
- A callee loop at `P` that comes round: the recording aborts, the exit
  gives up, output unchanged.
- The seed capacity decline at a framed anchor near the slab's end.
- A gc-stress run, a coroutine body, and a keyframe taken after a framed
  resume.
- Retiring the child and the parent; a revived exit; the wire round trip.
- Mutations, each of which must fail a test: leave `base_off` out of the
  intern key; write the slab before the closures; resume at a framed anchor
  without pushing; start the seeds at the proto's register count; keep
  writebacks above the root's window at `.link`.

#### As built: F4a (2026-12-22)

The shape is E1–E10. What the build changed or settled:

- **Refusal of a framed pc by tier 0** needs no code of its own: `P` with
  `FRAMED_PC_BIT` is past any proto's code, so Safe builds trap on the
  slice index, and `pushInlinedFrames` asserts the resume pc. ReleaseFast
  has neither; every consumer routes a framed pc through
  `resumeAtFramedAnchor` or `pushAnchorFrames` before it reaches dispatch.
- **Misfits at a framed anchor do not strike** while the anchor can still
  take a trace (`framedAnchorOpen`). Its refusals ask for the sibling.
- **Merged exits inside inlined frames attach** at their own boundary
  record, loop roots included, so a loop's framed guards are served though
  the exit itself resumes at the anchor.
- **A side want is displaced** by another anchor's hot exit (a want no
  dispatch came back for blocked every later one), and only an exit that
  replays its entry files one. A given-up exit that does not replay is
  latched, so its counter stops costing.
- **A run the ledger cap stops at a loop header re-enters the loop
  directly** instead of taking a lap in tier 0.
- **Primary regions whose accounting does not pay go dormant**, keep their
  topology and links, and wake on a full ledger that proves their set. The
  observer answers for deeper frames inline.
- **`.none` loads are widened** in every committed trace, not only the
  framed children.
- **Costs found by measuring, all general:** store and effect lookups in
  the finalizer indexed by ordinal, one base check per run of seeds, and
  `guard_room`s folded into the first one that covers them.
- **The seed mutation of "Tests" lives in the recorder.** The start of the
  seeds in `entryWindow()` only widens a conservative bound; the one that
  matters is `next_input_slot` in `openEntryFrames`.
- **A closure is read from a slab slot only in a one-shot parent.** A loop
  that carries a closure local stays off native code, so E6's order has its
  test on a continuation.
- **A callee's upvalue writes still abort** the recording (`cross_frame`),
  so that test pins the output and the counts, not a child.
- **Memory** is about 150 bytes an interned anchor (three inline frames),
  not 32 a frame.
- **Trace wire v11** carries the framed entry pc and the entry frames.

All eight mutations fail a test: the five listed above, closures bound
without the frame base (`held`), a `guard_room` fold that keeps the first
extent, and a region place taken from the anchor's pc.

#### F4b, worked out (2026-12-23)

Written before the build; what differs is in "As built: F4b" below.
Nothing in E1–E10 changes. The anchor's key, the adapter's rows, the closures,
the pushes (`pushInlinedFrames` already handles `protect` and `finish_op`)
and the wire format all carry these frames today. Two places refuse them:
`attachFramed` and `openEntryFrames`.

**Why it is needed.** A loop of 2 M laps whose callee takes the other side of
an `if` on every second lap, instructions a lap on 6081c40c:

| The callee is | Tier 0 | JIT | Exits restored to tier 0 |
|---|---|---|---|
| a plain call (F4a) | 683 | 140 | 10 |
| a `__call` handler (F4a, tier 0 pushes it as a call) | 839 | 150 | 10 |
| `pcall`ed | 895 | 894 | 999,972 |
| `xpcall`ed | 943 | 904 | 999,972 |
| `__index` | 943 | 903 | 999,972 |
| `__add` | 962 | 1170 | 999,972 |
| `__lt` in an `if` | 1192 | 1510 | 888,863 |
| `__newindex` | 1006 | 1152 | 999,972 |
| `__index`, first half of `t[i][j]` | 1329 | 1131 | 999,972 |
| `__index`, first half of `t[i][j] = v` | 1219 | 1839 | 1,999,845 |
| `__close` | 1169 | 1118 | 999,972 |
| `__tostring` in an interpolation | 1282 | 1450 | 999,972 |

No board row has such an exit hot, so the board does not show it.

**What the recorder must know to reopen a frame.** At the callee's `ret` it
reads `ret_dest`, `ret_count`, `finish`, `tostr_answer` and, for three
finishes, `meta_keys`. The push sites fill these by hand today. All of them
follow from the frame's image and the pending instruction, because tier 0's
`finishOp` has nothing else to go on:

1. **One function, `returnWiring(caller: *const Proto, image: FrameImage)`,**
   answers the first four. `pushInlineFrame` calls it for every push, and so
   does `openEntryFrames`. The sites stop passing them (`recMetaCallAt`,
   `recBinaryMetaCall`, `eqTables`, `compareRef` and `GetFrame` lose their
   `finish`). A derived answer used only by F4b would be a second source that
   could drift from the first.

   | Image | `ret_dest`, `ret_count` | `finish` |
   |---|---|---|
   | call, `protect = .none` | the image's | `.result` |
   | call, protected | the image's | `.protect_ok` |
   | `finish_op`, value ops (arithmetic, `neg`, `bnot`, `len`, `concat`, `get_index`, `get_field`), and `get_index2` in phase 1 | `a`, 1 | `.result` |
   | `finish_op`, `tostr` | `a`, 1 | `.result`, with `tostr_answer` |
   | `finish_op`, `eq`/`lt`/`le`/`gt`/`ge`, and `ne` | `a`, 0 | `.truthy`, and `.truthy_not` |
   | `finish_op`, a compare-and-branch | unused, 0 | `.branch_true` or `.branch_false`, from `condBranchOf(...).on_true` |
   | `finish_op`, `set_index`, `set_field`, and `set_index2` in phase 1 | 0, 0 | `.result` |
   | `finish_op`, `get_index2` in phase 0 | `a`, 0 | `.index2_mid` |
   | `finish_op`, `set_index2` in phase 0 | `a`, 0 | `.index2_set_mid` |
   | `finish_op`, `close`/`ret_close` | the image's cursor, 0 | `.close` |

   The switch is exhaustive over what `Vm.finishesOp` answers yes to; any
   other op is unreachable. The instruction is read from the proto's
   canonical code, as `finishOp` reads it.
2. **A protected call with `c == 0` becomes `.protect_ok`** like the others
   (today `.result` at `a`). The image cannot tell `c == 0` from `c == 1`,
   and need not: neither wants a result, and tier 0 has written `true` at `a`
   in both.
3. **`meta_keys` goes.** Its proto is the caller's, which `frame_images` (or
   the anchor) names. Its register is the pending instruction's: `aux` for
   `get_index2`, `a` for `close`, 0 for `ret_close`. Its saved key value is
   replaced by a read of the caller's window at the `ret`, which is what
   `finishOp` does and what `finishIndex2SetMid` and `finishClose` do already
   (`regs.below`). In a framed recording nobody was there to save the value,
   and the caller's real window is on the slab, since tier 0 runs the pushed
   frames.
4. **`call_pc`** is `caller_pc - 1` for a call and `caller_pc` for a
   `finish_op` frame.

**What holds without a change, and why:**

- **Place in the root's loops (E1, E9).** A `finish_op` frame's `caller_pc` is
  the pending instruction itself, so it lies in exactly the loops that
  instruction is in, a compare-and-branch that closes its loop included. The
  reachability scan starts at that instruction and follows both its edges. A
  pending `ret_close` in the root's frame reaches no back-edge, so such an
  exit is refused (`no_back_edge`), as an unframed one is.
- **The slab at entry (E2).** The pending instruction's operands are live at
  its own pc, so the exit's record or the slab holds what the finish reads:
  the second key, the stored value, the variables still to be closed. A
  protected call's `true` and moved handler are in the record's rows
  (§6.18 D2).
- **An exit at the handler's `ret`** (a finish's own guard, emitted after the
  return) resumes at the `ret` with the frame open. Its child's first
  bytecode is that `ret`, which finds the wiring in place.
- **Errors.** No committed trace with inlined frames raises. A fault in a
  protected callee is a guard that fails, and the record's push restores the
  frame that catches it.
- **The host epoch** is bumped when a `finish_op` frame is pushed, and not
  while it stays virtual, as for every inlined handler today.

**Tests,** beside F4a's in `interp_framed_side_test.zig`, on both tiers
against tier 0's output:

- Each row of the first table: one child records, binds and arms, and
  `frame restores` stops growing.
- `pcall` and `xpcall` with `c` of 0, 1, 2 and `all_results`; and an error
  raised on a later lap inside the framed child's part of the callee: `pcall`
  answers false with the message, `xpcall` runs its handler.
- `get_index2` with the exit in its first and in its second handler, and the
  same for `set_index2`.
- `==` and `~=`, `<` as a value and in a branch of each polarity, and a
  compare that closes its loop (`repeat ... until a < b`).
- A `close` with two variables, the exit in the first handler: the child runs
  the second one too, in order.
- An exit on the type of a handler's result, taken at the `ret`.
- Depth 3 with three kinds: a `pcall`ed function that indexes an object whose
  handler adds two others.
- A gc-stress run and a coroutine body for one protected and one metamethod
  kind.
- `returnWiring` against tier 0: for each op of `finishesOp` and each phase, a
  unit test of the table above; the exhaustive switch keeps a new op from
  slipping past it.
- Mutations, each of which must fail a test: ignore `phase`; swap the branch
  polarity; drop `tostr_answer`; take `call_pc` one off for a `finish_op`
  frame; land a protected call's results at `a`; read the second key in the
  handler's window.

**Budget.** Every kind in the first table at no more than half of tier 0's
instructions a lap, with exits restored to tier 0 below 1% of the laps. Board
geomean no worse than before F4b, and no row worse than +0.5% without its
cause stated. A push derives four fields it used to be handed, at recording
time only. The board gains a row, `handler_branches`, that runs one loop of
each kind.

#### As built: F4b (2026-12-23)

Built as worked out: `returnWiring` answers for every push and for
`openEntryFrames`, the push sites hand over the image alone, `meta_keys` is
gone, and `attachFramed` refuses only a frame without a proto. The wire format
is unchanged. What differs from the text above, or was found on the way:

- **One `.branch` finish** replaces `.branch_true` and `.branch_false`. The
  finish reads the pending instruction anyway, and `condBranchOf` has the
  polarity there.
- **The consumer refusal covers these frames too.** An exit that resumes at a
  multret consumer (§6.18, F3) inside a `pcall`ed function or a handler
  commits and is restored, but starts no child. Without that refusal a
  program aborts; two tests pin it, one on the classification and one that
  runs four such programs hot.
- **A dispatch bug older than F4b**, found by fuzzing it (seed 18445): when a
  recording closed on the instruction being dispatched, committing it could
  drain an entry patch at that very pc, and `dispatchPostObserve` then ran the
  handler of the patched-out op on the restored instruction. A numeric `for`
  raised a `TypeError` on correct code. The handler is now chosen from the
  instruction as it stands after the recording step (`4ccad568`).
- **Limit: a `pcall` with an open argument span beyond the caller's window**
  aborts its child with `frame_bounds`. The root has the same limit (doc 61
  P1); it isn't F4b's.
- **A child that allocates** refuses its entry while a collection is due, so
  that lap is restored to tier 0. It costs one restore a collection, the
  1,275 of `t[i][j] = v` in the table.

The first table again, instructions a lap on 6081c40c and with F4b:

| The callee is | Tier 0 | Before | F4b |
|---|---|---|---|
| a plain call | 683 | 140 | 140 |
| a `__call` handler | 839 | 150 | 150 |
| `pcall`ed | 895 | 894 | 154 |
| `xpcall`ed | 943 | 904 | 159 |
| `__index` | 943 | 903 | 156 |
| `__add` | 962 | 1170 | 176 |
| `__lt` in an `if` | 1192 | 1510 | 272 |
| `__newindex` | 1006 | 1152 | 220 |
| `__index`, first half of `t[i][j]` | 1329 | 1131 | 287 |
| `__index`, first half of `t[i][j] = v` | 1219 | 1839 | 453 |
| `__close` | 1169 | 1118 | 180 |
| `__tostring` in an interpolation | 1282 | 1450 | 533 |

Every kind runs at 0.42 of tier 0 or less, and at most 0.1% of the laps are
restored to tier 0, so the per-kind budget holds. `handler_branches 100000`
takes 302.5 M instructions, against 1,351.8 M before and 1,258.7 M on tier 0.

Checked by eleven mutations of the wiring and the refusals, each caught by a
test, and by a program fuzzer that runs each program in eight configurations:
12,000 new seeds without a difference after the dispatch fix.

## 7. Stores (D3)

Through Phases 1–9 stores stay sunk and restore applies the ones that
precede the exit pc, exactly as adapters do today. Phase 10 ends
sinking:

- The recorder emits stores in bytecode order. `pending_stores`,
  `forwardPendingArrayLoad`, `forwardHashLoadRef` and the C1 aborts go.
- `tropt` gets LuaJIT's NO/MAY/MUST alias analysis for arrays, hashes,
  grids, upvalues and globals, as one forward pass in trace order that
  keeps per-kind store chains. LuaJIT does this on the fly through
  `J->chain`; mahina's `tropt` is a batch pass, so the pass builds the
  chains as it walks. A NO alias is skipped, a MUST alias forwards, a
  MAY alias stops forwarding; nothing aborts recording.
- Store-to-load and load-to-load forwarding. A forwarded load's presence
  and type guards fold, since the stored value's type is known;
  otherwise traces keep guards that recorder forwarding removes today.
- DSE never crosses a guard (an exit can observe the heap) nor any op
  that reads, reshapes or re-tags a table: `tset`, `tinsert`, `tremove`,
  `tmove`, `tsort`, `tclone`, `tfreeze`, `tsetmt`, `astore_append`,
  `call_host`, `tlen`, `alen`, `tbounds`, `tnext`, `tconcat`. The check
  is an exhaustive switch over `IrOp`, like `resumeClass`
  (trace_exit_attach.zig ~116), so a new op cannot slip past it.
- `tableWrites` (tropt.zig ~340) includes every table-mutating op, so
  key-sensitive LICM (`hoistableRead`, ~394) stays sound with body
  stores.
- Restore and adapters lose exit-side store application.

### 7.1 Phase 10 plan: where the code stands (2026-12-24)

Written against c3a4df2b, after Phases 7 to 9 and §6.17; revised in review
round 2 (Rule Z-9) against `19f98383` and `.zig-cache/phase10-review/FINDINGS.md`
(Q1–Q7 decided, §7.7). §7 above is the decision and stands; this is how it
lands. "Pass" below means `tropt`'s memory pass, new in increment 10b.

**What sinking is today.** `pending_stores` holds five kinds (`astore`,
`hstore`, `gstore`, `ustore`, `sgm_setpos`), appended below the last guard
at finalize with the ordinal of the bytecode that made them
(trace_finalize.zig ~275). A store with no heap load before it in the
trace is a pure write and is already emitted in place, and so is
`astore_append`. So both tiers already run stores in the body: Phase 10
needs no new store lowering, it changes where the recorder puts them and
who proves the loads around them.

**What the sinking costs, and what replaces it.**

| Today | Where | After Phase 10 |
|---|---|---|
| The deferred queue and its flush | trace_recorder.zig `pending_stores`, trace_finalize.zig ~275 | a store is emitted at its bytecode, after that bytecode's guards |
| Recorder forwarding, with runtime alias guards | `forwardArrayLoadRef`, `forwardHashLoadRef`, `forwardPendingUload`, `guardDistinctTables` | the pass forwards on MUST and stops on MAY, with no guard |
| Aborts `store_fwd_ambiguity`, `store_after_load` | recorder, C1 sites | gone: the load is simply done again |
| Exit-side application: `appliesAtExit`, `storeBound`, `forEachStoreRead`, `flushStores`, `OrdIndex`, `storeVerdict`/`storeRule`/`operandReady` | trace_exit_attach.zig | deleted: at any exit the earlier stores have run and the later ones have not |
| The same, per tier: `applyStore`, `preflushKeepsSlabReads`, the adapter's store path, `applySunkStore`, `no_sunk_stores`, `isSunkStoreOp` | nativegen_restore.zig, nativegen_adapter.zig, nativegen_artifact.zig, nativegen_emit.zig, irinterp.zig, trace_code.zig, nativegen_alloc.zig | deleted, the preflush ordering rules with them: a restore writes registers and frames only |
| Refusals `store_kind`, `store_unordered`, `store_operand`, `one_shot_record` | `CommitRefusal` | deleted |
| A second kind of recording: `needs_precise`, `precise_anchor_memo`, `canPromotePrecise`, `force_ordinary` probe siblings, `inline_effects` | recorder, trace.zig ~1658 and ~5170–5563, and the readers listed in 10e | deleted: every recording keeps effects in guest order |

**What does not change.** `firstSnapshotPoint` counts a store by its
ordinal, not its position, so a loop merges exactly the exits it merges
now. Guards still come first within a bytecode (`firstOwnEffectBreach`),
and `guard_gc` stays lazy (D8).

**Two consequences §7 did not state.**

1. *A trace that keeps entry replay cannot hold an inline store with an
   exit behind it.* The replay would run the store twice. So from 10c on,
   a candidate that does not commit and has such an exit is refused, as a
   precise one is today, whatever the reason (a snapshot budget, an OOM, a
   validation failure). The board has none: 646 of 647 traces commit and
   the last is `sgm_setpos`, which 10c fixes. For the same reason
   `--jit-no-committed-exits` cannot survive 10c (Q1).
2. *No alias rule is needed to make inline stores correct; every rule is
   needed to make them fast.* A load that is always done again is right.
   What must be right before the first store moves are the facts `tropt`
   already keeps across instructions (merged guards, `aref` addresses,
   hoisted reads), and what must be fast is the read-modify-write the
   recorder forwards today. §7.3 marks each rule accordingly.

### 7.2 One table of memory effects and `tropt` op classes

A switch over `IrOp` with **no `else` and no `unreachable`**, beside
`resumeClass`, replaces `tableWriteOf` and `kindOf`'s `unreachable` arms
(`tropt.zig:223-224`) and is the only thing the memory pass, LICM, liveness,
`in_pre`, and compaction ask (removing the `else => {}` shortcuts in
`tropt.zig:1100-1117`). Adding a new `IrOp` is a compile error until it
declares both its memory effect and its motion/lifetime class.

**Memory effects.** For each op:

- **reads**: which cells its result depends on;
- **writes values**: array element, hash value, grid cell, upvalue cell,
  gmatch cursor, any;
- **reshapes**: may grow, re-lane, rehash or move an array or hash part;
- **retags**: changes a metatable or the read-only bit.

Value writes end forwarded values. Reshapes also end *addresses and shape
facts*. Retags also end `load_meta`, `tis_frozen`, and `guard_table`'s
metatable/writable facts. They are separate because an in-place store must
not cost the trace its `aref`s:

| Op | Reads | Value | Reshape | Retag |
|---|---|---|---|---|
| `astore`, `gstore` (in bounds) | — | that element (if value not proven non-`nil`, may shrink `#t`, L1) | no | no |
| `hstore` (present key) | — | that key | no | no |
| `ustore` | — | that cell | no | no |
| `sgm_setpos` | — | element 3 of the state | no | no |
| `astore_append` | — | that element, the length | length only (capacity is guarded) | no |
| `tset`, `tinsert`, `tremove`, `tmove`, `tsort` | input table(s) (`tmove` reads `a` and writes `b`; `tsort` reads/writes `a`) | any key of an aliasing table | yes | no |
| `tfreeze`, `tsetmt` | — | none | no | yes |
| `tnew` | — | none (a fresh empty table, no alias with older handles) | no | no |
| `tclone` | input table `a` (array + hash cells, D1) | none (a fresh object, no alias with older handles — *not* a constant template, M4) | no | no |
| `sencode` | string `a` | none (a fresh populated byte table, no alias with older handles — *not* empty, M4) | no | no |
| `sdecode`, `tconcat`, `tbounds`, `sgsub` (when `repl` is table), `tnext` | input table(s) (array + hash cells, D1; `sgsub` also writes `match_scratch[0]`; `tnext` writes `heap.next_pair`) | none | no | no |
| `call_host` | everything reachable | everything reachable | yes | yes |

`tsort` with a comparator does not reach a trace (it is a host barrier).
Everything else reads only its explicit cell class (`aload`, `hload`, `uload`,
`uvload`, `gload`, `load_meta`, `tis_frozen`, `alen`, `tlen`, `guard_absent`,
`sgmatch`, `kvload`) or is pure.

**`tropt` motion and lifetime class (all 144 `IrOp`s, exhaustive, no `unreachable`, no `else`):**

| Class | Rule in `tropt` | Ops |
|---|---|---|
| `pure_move` | May move (LICM when invariant in a non-peeled `.loop`), may drop if dead, may merge/CSE (except `scp`, `sfindp`, `str2num_i`, `str2num_f`, math `fsqrt..fmodf_frac`, `slen` keep their existing no-fold/no-CSE opt-outs; `konst`/`slot_load` are preheader-cone leaves, never dropped while referenced) | `konst`, `slot_load`, `add`, `sub`, `mul`, `div`, `idiv`, `mod`, `rem`, `pow`, `flogb`, `fatan2`, `band`, `bor`, `bxor`, `shl`, `shr`, `sar`, `eq`, `ne`, `lt`, `le`, `ult`, `imin`, `imax`, `fmin`, `fmax`, `neg`, `not`, `bnot`, `iabs`, `fabs`, `fsqrt`, `fsin`, `fcos`, `fexp`, `flog`, `ftan`, `fasin`, `facos`, `ffloor`, `fceil`, `ftrunc`, `fmodf_frac`, `slen`, `scp`, `sfindp`, `str2num_i`, `str2num_f` |
| `guard_merge` | May drop if always-pass or duplicate, may merge (`guard_table` AND-merges aux only with no intervening `retag` on a possible alias, T1; `guard_room` always hoists and folds into first), may hoist iff invariant and its §7.3 rule permits (`guard_absent` bounded by T2; `guard_table` by T1; `guard_step_up`/`guard_step_down`/`guard_for_nov`/`scodes_step`/`int_of_float` as `.cvt`). | `guard_int`, `guard_float`, `guard_number`, `guard_true`, `guard_false`, `guard_bool`, `guard_is_nil`, `guard_is_false`, `guard_is_true`, `guard_func`, `guard_builtin`, `guard_string`, `guard_sid`, `guard_uvslot`, `guard_lane`, `guard_bounds`, `guard_present`, `guard_fits`, `guard_append`, `guard_hash`, `guard_grid`, `guard_stride`, `guard_gcol`, `guard_gpresent`, `guard_absent`, `guard_table`, `guard_step_up`, `guard_step_down`, `guard_for_nov`, `scodes_step`, `int_of_float`, `guard_room` |
| `guard_fixed` | Never dropped, never merged, never hoisted (must re-check live GC budget every iteration before the first alloc/host op). | `guard_gc` |
| `mem_addr_load` | May drop if dead; may forward, CSE, or hoist only under §7.3 (never across a conflicting write, reshape, or retag). | `aref`, `href`, `uref`, `garow`, `gcell`, `aload`, `hload`, `uload`, `uvload`, `gload`, `load_meta`, `tis_frozen`, `alen`, `tlen` |
| `store_effect` | Never hoisted, never merged, never dropped except by D1 (`astore_append`, `tset`, `tfreeze`, `tinsert`, `tremove`, `tmove`, `tsort`, `tsetmt` are never D1-dropped). `tmove` is also paired with its preceding `tbounds` (`heap.join_parts[0..2]`). | `astore`, `hstore`, `gstore`, `ustore`, `astore_append`, `tset`, `tfreeze`, `tinsert`, `tremove`, `tmove`, `tsort`, `tsetmt` |
| `alloc_fixed` | Never dropped (preserves `next_obj_id` stream), never hoisted, never merged, never reordered across `guard_gc` or each other. `tconcat`, `sjoin`, `sfmt`, and `sgsub` are also paired with their staging/scratch peers below. | `tnew`, `tclone`, `sencode`, `tostr_int`, `tostr_num`, `ssub`, `srev`, `schar1`, `srep2`, `supper`, `slower`, `sdecode`, `sconcat`, `tconcat`, `sgsub`, `sfmt`, `sjoin` |
| `neighbour_pinned` | **Must stay in place with its neighbour** — never hoisted, never dropped (always-live root, except `scap_int` drops only when unused), never merged, never reordered past its peer: (1) host tuple `guard_native, call_host, guard_host_epoch, host_result×nwanted`; (2) `match_scratch`: `smatch` → `scap_int`/`scap_str` (and ordered against `sgsub`); (3) gmatch cursor: `sgmatch`, `sgm_setpos` (S1); (4) shared `heap.next_pair`: `tnext` → `kvload`; (5) shared staging buffers: `tbounds` → `tconcat`/`tmove`, `sjpart` → `sjoin`, `sfmt_arg` → `sfmt`. | `guard_native`, `call_host`, `guard_host_epoch`, `host_result`, `smatch`, `scap_int`, `scap_str`, `sgmatch`, `sgm_setpos`, `tnext`, `kvload`, `tbounds`, `sjpart`, `sfmt_arg` |
| `structural` | Fixed structural boundary or terminal; never moved, dropped, or merged. | `phi`, `preheader`, `loop`, `link`, `terminal` |

*Double-checked count*: 49 + 32 + 1 + 14 + 12 + 17 + 14 + 5 = **144** (every variant in `src/trace_ir.zig` including `load_meta = 104`).

**Which `tropt` passes run per trace shape** (replaces `tropt.zig:643`'s `op == .loop` assert and `trace_finalize.zig:430`'s skip list):

| Trace shape | Fold / CSE / Guard dedup | Memory pass (fwd/L2L/T1/T2/L1/R1) & D1 | DCE | LICM + `.preheader` synthesis | `guard_room` fold |
|---|---|---|---|---|---|
| `loop` (ordinary) | yes | yes (gated by `!has_sunk_stores` until 10c) | yes | yes (`terminal == .loop`) | yes |
| `peeled` (`rec.peel != null`) | yes (within each side of `.preheader`) | yes (no walk across the peel `.preheader`; gated by `!has_sunk_stores`) | yes (keeps existing `.preheader`!) | **no** (keeps recorder's single `.preheader`; avoids two-marker bug at `trace_finalize.zig:747`, `nativegen_alloc.zig:943`, `irinterp.zig:464`, `nativegen.zig:3251`) | no (stays in place; or fold within region) |
| `link` (`rec.link_target != null`) | yes | yes (gated by `!has_sunk_stores`) | yes | **no** (no `.phi`s; LICM would hoist every `slot_load` and clear snaps) | no |
| `terminal` / `one-shot` (`rec.terminal_close != null`) | yes | yes (gated by `!has_sunk_stores`) | yes | **no** (same as `link`) | no |
| `glue` (`kind == .glue`) | yes (within its terminal class: `link` or `loop` or `terminal`) | yes (gated by `!has_sunk_stores`) | yes | only if `terminal == .loop` and not peeled | only if LICM runs |
| `inline_effects` (`rec.precise`) | yes (respects `alloc_fixed` and `neighbour_pinned`) | yes (`has_sunk_stores` is false for inline table/host effects) | yes (never drops `alloc_fixed`, `store_effect`, or host tuple!) | only if `terminal == .loop` and not peeled (never hoists `alloc_fixed`, `store_effect`, or `neighbour_pinned`) | only if LICM runs |

**Finalize invariants (unchanged, checked *after* `tropt`):** `trace_finalize.zig` and `nativegen.zig` keep enforcing `hostPlacementValid` (`trace_finalize.zig:1090-1137`, `nativegen.zig:262`), `gcGuardFirst` (`nativegen.zig:266`), `firstOwnEffectBreach` (`nativegen.zig:270`), and the mandatory-snapshot rule (`requiresPreciseSnapshot` / `isExitSiteOp`). One surgical adjustment for `inline_effects` loops with LICM: `tropt` clears `ord = 0, snap = 0` on hoisted preheader ops (`tropt.zig:1194-1197`), and only pure/read/guard ops preceding any effect may hoist, so a pre-`.preheader` (`i < body_start`) exit is strictly an entry-state exit with zero effects run. `trace_finalize.zig`'s mandatory-snapshot check and `nativegen.zig:294, 3331` exempt `i < preheader_idx` on `inline_effects` loops (note `isMergedInlineExit` returns false when `ord == 0`, so the exemption checks `preheader_idx` directly), and `irinterp.zig:2079`'s comment is updated because `body_start` can now be non-zero on an `inline_effects` loop (its `slot_load`s are still invariant if hoisted before `.preheader`).

**Facts a reshape ends**, on any table that may alias the one reshaped:
`aref`, `href`, `garow`, `gcell`; `guard_lane`, `guard_bounds`,
`guard_present`, `guard_append`, `guard_hash`, `guard_absent`,
`guard_grid`, `guard_stride`, `guard_gcol`, `guard_gpresent`; `alen`,
`tlen`, `tbounds`; and the values the prologue seeds or hoists (`hash_cell`
seeds, array bases and lengths). Natively the last are handled now by
`has_table_mut` (nativegen_prove.zig ~488), which demotes every table
`slot_load` when any reshaping op is in the trace. That stays, driven by
this table's column instead of its own list, so there is one list.

### 7.3 Alias rules (answers B3)

The answer is NO, MAY or MUST for two accesses of the same cell class.
"Speed" rules are the ones without which a read-modify-write loop
regresses when stores go inline; they land in 10b, before 10c. "Safety"
rules limit the others; each is a wrong result if it is missing.

| # | Rule | LuaJIT | Kind | Without it |
|---|---|---|---|---|
| A1 | Same table ref, same key ref: MUST | `aa_ahref` | speed | `t.n = t.n + 1; t.n = t.n + 1` loads and guards `t.n` twice |
| A2 | Different constant keys, any tables: NO | `aa_ahref` | speed | every field store ends every other field's value (nbody) |
| A3 | Array keys `base + c1`, `base + c2`, `c1 ~= c2`: NO. Integer add wraps, and distinct offsets stay distinct | `aa_ahref` | speed | stencils and `t[i], t[i+1] = …` reload |
| A4 | Same key, different table refs, neither made on trace: MAY | `aa_table` | safety | `a.x = 1; b.x = 2; return a.x` with `a == b` gives 1, not 2 |
| A5 | Different non-constant keys: MAY | `aa_ahref` | safety | `t[i] = 1; t[j] = 2; return t[i]` with `i == j` gives 1 |
| A6 | Two tables made on trace: NO. One made on trace against another ref: NO only if it has not escaped (stored, or passed to a host call) before the access | `aa_table`, `aa_escape` | speed, with a safety half | `g.t = n; g.t.x = 5; return n.x` gives the old `x` |
| A7 | Keys of different type: NO, where int and float count as one number class. A float key not proven non-integral is MAY against an int | `aa_ahref`, less its number split | safety | `t[1] = 1; t[k] = 2; return t[1]` with `k == 1.0` gives 1 |
| A8 | Constant string keys compare by the canonical constant ref. Strings are interned, so equal contents are one ref | same | speed | none; states why A2 is right for strings |
| A9 | A grid cell against a grid cell: by row and column, each under A2, A3, A5. A grid cell against a plain element or hash value: MAY unless the two tables are proven distinct or a live `guard_grid` and `guard_lane` separate them | none | safety | `g[i][j] = 1` through one handle, a read through another gives the old cell |
| M1 | A MUST forwards only if the stored value's static type is the one the load recorded; else it is a MAY. On a narrow lane the store's `guard_fits` makes it exact | `fwd_ahload` type check | safety | a float's bits read as an int |
| M2 | A forwarded load drops its presence and type guards, and nothing else's | same | speed | the guards stay after the load is gone |
| M3 | Load to load: the same walk, down to the previous load or the first MAY | `fwd_ahload` L2L | speed | 35 loads on the board are exact repeats |
| M4 | A load from a fresh `tnew` with no aliasing store folds to `nil`. `tclone(rtab)` clones a **dynamic runtime table** (no constant template, unlike LuaJIT's `IR_TDUP`) and `sencode(s)` allocates a populated byte table: for both, we know only that the result is a **fresh object** (no aliasing with older handles under A6 until it escapes) — loads from `tclone` or `sencode` do **not** fold to `nil` or a template value. A reshape of a possible alias stops folding | `lj_opt_mem.c:130, 189` (`tnew` only) | speed, with a safety half | `local t = {}; fill(t); return t.x` gives nil; `local c = table.clone(t); return c.x` wrongly returns nil (or stale constant) |
| M5 | Nothing is forwarded across the back edge. A hoisted read needs NO against every store in the body, whatever the order | `lj_opt_loop` | safety | iteration 2 reads iteration 1's old value |
| U1 | Same `uref` class: MUST. Two classes: NO, which entry checks (`upvalue_disjoint_check`) | `aa_uref` | speed | a captured counter reloads |
| U2 | `uvload` (a cell found at run time) against any `ustore`: MAY | `aa_uref` | safety | two closures over one variable: the reader sees the old value |
| G1 | A global is the hash value (`_G`, name), under A2, A4 and A7. Until 10f its value is an entry snapshot, which is a load at the top of the trace: any store that may name it ends it | globals are `HREFK` on the environment | safety | `function f(t) t.X = X + 1; return X end` with `t == _G` gives the old `X` |
| S1 | The gmatch cursor is element 3 of the state table's array. `sgmatch` reads elements 1 to 3, and is never forwarded or moved | none | safety | a store to `state[3]` between two steps is lost |
| L1 | A length (`alen` and `tlen`) ends at an append, at a store that may fill a hole (no live `guard_present`), at **any `astore` (or write) whose stored value is not proven non-`nil`** (`.nil` or `.unknown`, even when `guard_present` is live — a `.value`-lane `t[3] = nil` creates a hole and shrinks `#t`), and at any reshape of a possible alias | `lj_opt_fwd_alen` | safety | `t[#t+1] = 1; return #t` gives the old length; `local x = t[3]; t[3] = nil; return #t` gives 3, not 2 |
| T1 | `load_meta`, **`tis_frozen`**, and `guard_table`'s metatable and read-only facts end at any `retag` (`tfreeze`, `tsetmt`, `call_host`) of a possible alias: `tropt`'s CSE (`815`), `guard_table` dedup/merge (`765`), and `hoistableRead` (`411`, plus `.guard_table`) all stop at the `retag` | `lj_opt_fwd_fload` | safety | `setmetatable(t, mt); return t.y` skips `__index`; `local a = table.isfrozen(t); table.freeze(u); return a, table.isfrozen(t)` returns `false, false` when `u == t`; `t[1] = 1; table.freeze(u); t[1] = 2` fails to raise |
| T2 | A metatable is a table: its fields follow A1 to A7, and `guard_absent(t, k)` (used for **all** raw absent reads, not only metatable lookups) ends at **any store (`astore`, `hstore`, `sgm_setpos`), insert/append (`astore_append`, `tset`, `tinsert`), bulk mutation (`tremove`, `tmove`, `tsort`), or `call_host`** that may alias `(t, k)` under A1–A7, plus `tsetmt` on `t` via T1 when protecting a metatable lookup | `lj_opt_fwd_href_nokey` (`324-349`) | safety | `mt.__newindex = f; t.new = 1` stores raw; `u[80] = nil; ... local a = u[80]; u[i] = i*10` hoists/keeps `guard_absent` across an in-bounds `astore` hole fill and prints `0` instead of `8000` |
| R1 | Addresses and shape facts end at a reshape of a possible alias (§7.2) | `lj_opt_fwd_hrefk` | safety | a store into the array part that `insert` just freed |
| D1 | An earlier store to the same cell is dead only if no exit site, no read of that class that may alias (**including `sdecode`, `tconcat`, `tbounds`, `sgsub` with table `repl`, `tnext`, and `tclone`**), and no reshape or retag lies between, and never across the back edge | `lj_opt_dse_ahstore` | safety | an exit between the two sees neither value; a dead-store drop before `tconcat`/`sdecode`/`tclone` loses the element |

A9, S1 and the int/float half of A7 are mahina's own. `tnext`/`kvload` read
and write the single shared `heap.next_pair` buffer (`table_runtime.zig:496-525`)
and are never forwarded, CSE'd, or hoisted. Where the recorder guards `a ~= b`
today to keep forwarding across A4, the pass just stops, as LuaJIT does (Q5).

**The walk.** The batch pass keeps one chain per cell class, and hash
values with a constant key get a chain per key plus one shared chain for
stores with a computed key. A walk goes newest first and takes at most 64
steps, then answers MAY, which is always sound. So the pass costs O(n)
with a fixed factor, at `maxrecord`'s 2,000 instructions included, and it
replaces `traceHasHeapLoad`, which scans the whole trace per store. Steps
are counted and a test pins them (Rule #22).

### 7.4 Increments

Each leaves the tree green, and each is a part of the end state.

**10a — one-shot traces restore records after an effect (R6, correctness
half only).** Today an ordinary one-shot trace merges every exit, which is
exact only while no read-modify-write runs before one.

- *Census (2026-12-24, `bench/run.py` default `argv`, all 78 programs, 0
  errors, `board-c3a4df2b.tsv`):* **0** `one_shot_record` refusals, and
  **0 firings** of any one-shot exit behind a store or non-append effect.
  Of 81 cached one-shot traces, 17 hold a state effect:
  - 13 ordinary (`globals_script` 4, `ray` 1, `scimark-fft` 2, `scimark-lu`
    1, `scimark-sor` 1, `scimark-sparse` 2, `meta_fields` 1, `p` 1): **0**
    exit sites behind any store (all stores are sunk below the last guard).
  - 2 ordinary (`lane_widen`, `grid_set`): 6 exit sites behind
    `astore_append`, **0 firings** (all 61 exits are `exit=29`
    `guard_lane`, before the append).
  - 2 `inline_effects` (`binary-trees` `argv=['12']`, `BottomUpTree`): 8
    exit sites behind `tnew`/`tset`, **0 firings** (all 228
    `precise-resume`s are `guard_gc` *before* `tnew`: 164× `t=3 exit=0`,
    64× `t=4 exit=6`).
  - `ray`'s 179,889 `head zero-exit`s (`argv=['6', '64']`): **0** sit behind
    a store.
- *Scope (revised 2026-12-24 — option 2):* build the **correctness half**
  now — it is part of the final design and `10c` cannot be correct without
  it. A one-shot exit keeps its record once an effect the replay would
  repeat wrongly precedes it: any effect except an append or a store with
  no heap load before it (§6.16's table, whose argument still holds). All
  earlier exits stay merged, `post` branch exits included, so `fib` and the
  sibling handoff are untouched. This replaces `oneShotVerdict`'s refusal.
  It includes findings B, C and D of round 19: a restored exit is never
  `.next_candidate`, in the lane, in a descent, or in the head burst.
- *Serving (findings A, E, F, G, H) deferred to `10c`.* Nothing on the
  board exercises it today, so it moves to its own step inside `10c` right
  after the first commit that puts one-shot stores inline, triggered by a
  measurement: any board row > `+0.5%`, or a restored exit that fires hot
  (`ray`'s `intersect()` `%131` at 15,142 firings and `globals_script`'s
  `collide()` at 102 firings are the ones to watch). If neither shows up,
  it goes to `TODO.md` with the numbers.
- Files: trace_exit_attach.zig, trace_link.zig, trace_chain.zig, interp.zig,
  trace.zig, nativegen.zig.
- Tests: directed programs where a one-shot exit **really fires** (firing
  count asserted!) after an append, a table creation, and a `tset`, each
  counting its effects, on tier 0, 1a and native, with a GC between them and
  an error raised at the exit; round-19 B, C, D tests; a fuzzer shape that
  fires restored one-shot exits (printing its share of firing exits).
  Mutations: merge past the effect; return `.next_candidate` after a
  restore.
- Rows: board unchanged (0% expected). Budget: geomean ≤ +0.1%.

**10b — the memory pass.** §7.2's exhaustive table/op-class switch and
§7.3's rules in `tropt`: forwarding, load-to-load, invalidation, and
`hoistableRead` on the same table. `tropt`'s header is rewritten first,
since its premises (no side effects, every exit at the loop header) are
already false. The pass then runs on the shapes `tropt` skips now per
§7.2's pass matrix: `.link`, peeled (no LICM, keeps existing `.preheader`),
one-shot (no LICM), and `inline_effects` traces (`trace_finalize.zig:430`),
with `trace_finalize.zig` / `nativegen.zig:294, 3331` exempting hoisted
pre-`.preheader` (`i < preheader_idx`) entry-state exits on `inline_effects`
loops and updating `irinterp.zig:2079`. For mandatory-record shapes, a
record whose refs cannot be rooted fails the candidate instead of being
dropped, and an OOM falls back to the unoptimized copy.

- **No sunk-store ordinal relocation (Rule Z-7).** Moving stores inline
  first would regress every read-modify-write loop (`nbody`, `meta_ops`,
  `meta_calls`, `globals_script`) in the intermediate commit past the
  `+0.5%` budget. Instead, `trace_finalize.zig` passes a single boolean
  `has_sunk_stores = rec.pending_stores.items.len != 0` to `tropt`:
  - Traces with `has_sunk_stores == true` **decline the new memory pass's
    forwarding and DSE** and keep `tropt`'s existing `tableWrites`-based
    `hoistableRead` (which scans all `instrs`, tail included, so T1/T2/L1/R1
    remain sound with zero ordinal-walking code).
  - Traces with `has_sunk_stores == false` (all pure/read-only loops and
    `inline_effects` traces whose table/host effects are already inline)
    get the full memory pass immediately.
  - *What the board does in between:* zero regressions on sunk-store traces
    (the recorder's forwarding stays active until `10c`); `inline_effects`,
    `.link`, peeled, and one-shot traces immediately gain CSE/LICM (where
    admitted) and T1/T2/L1/R1. In `10c` commits 2–5, each trace automatically
    switches to the memory pass once all its store classes are inline; a
    mixed trace holding both an already-inline class and a not-yet-moved
    sunk class simply reloads the inline class (correct, temporary speed dip)
    until `10c` step 5 deletes `pending_stores` and `has_sunk_stores` together.
- Files: tropt.zig (split: the pass goes in its own file), trace_finalize.zig,
  nativegen.zig (preheader exemption on `inline_effects` loops), irinterp.zig
  (comment at 2079), nativegen_prove.zig.
- Tests:
  - One per rule in §7.3, on a hand-built trace and as a program on every
    tier with the aliasing case taken on a later run — specifically including
    **T1** (`tis_frozen` and `guard_table(WRITABLE)` across `tfreeze`/`tsetmt`
    with `u == t`), **T2** (`guard_absent` across an in-bounds `astore` hole
    fill, `u[80] = nil; ... u[i] = i*10` printing `8000`), **L1** (`#t` after
    `.value`-lane `t[3] = nil` with live `guard_present`, printing `2`), and
    **M4** (`tclone` and `sencode` do *not* fold to `nil` or a template).
  - New trace shapes: `inline_effects` loop with `call_host` + unused
    `host_result` + loop-invariant `guard_native` (must keep contiguous tuple
    and pass `hostPlacementValid`), unused `tnew`/`tclone`/`sencode` (must not
    be DCE'd), `inline_effects` one-shot, `.link`, and peeled trace with
    `PHI_INTERNAL` + existing `.preheader` (must keep exactly one `.preheader`).
  - `has_sunk_stores == true` gate test (confirms the new memory pass is
    skipped rather than relocating sunk stores; no hand-built ordinal-walk test).
  - New `alias` shape in `tools/fuzz_jit.py`: a few tables under many
    handles, every table op, exits between. Step-count test at 2,000 instructions.
  - Mutations: flip each **MAY / safety** rule's answer to `NO` (must fail
    soundness tests); **MUST / speed** rules get op-count assertions plus
    gate mutations flipping them to `MAY` (must verify forwarding still
    triggers); one mutation per reshape and retag entry in §7.2; drop the
    `neighbour_pinned` rule on `host_result` / `guard_native` / `tnext` /
    `tbounds` / `smatch`.
- Rows: inline-effects loops (`tbl_ops`, `tbl_stack`, `sort_cmp`,
  `pairs_hash`, `scimark-sparse`) and non-sunk-store traces improve now;
  sunk-store rows (`nbody`, `meta_ops`, `meta_calls`, `globals_script`,
  `records_script`) stay flat until `10c` lifts `has_sunk_stores`. Budget:
  no row > +0.5%; compile instructions ≤ +5% on ray, globals_script and nbody.

**10c — stores in bytecode order.** One commit per cell class, each moving
that class's stores inline and deleting its recorder forwarding and
aborts. The classes do not share cells except the gmatch cursor and array
elements, so a mixed state is sound between commits, with the guard that
keeps those two apart staying until the last one.

1. The switch goes (Q1): remove `Config.committed_exits`, `src/main.zig:375`
   (`--jit-no-committed-exits`), the stale help examples in
   `tools/hashgate.py:101, 221` and `tools/jit_board.py:8, 219` (`fuzz_jit.py`
   never passes it and `hashgate.py` defaults to no extra flags), and refuse
   any candidate that would replay an inline store. All **31
   `.committed_exits = false` test sites** across 10 files are handled
   explicitly:
   - *Retired (23 sites — assert `entry_replay`-only retry, loop-done,
     region-bridge, anchor-reentry, or switch-off behaviour whose
     committed-exit twins exist or cannot survive `10c`):*
     - `interp_committed_test.zig` (8): `:458`, `:910`, `:2027`, `:2035`,
       `:3797` (`:3793` is committed twin), `:3973` (`:3974` is on leg),
       `:4020`, `:4726` (`:4727` is on leg).
     - `interp_exit_side_test.zig` (3): `:1884`, `:1977`, `:2294`.
     - `interp_lanes_test.zig` (2): `:256`, `:450`.
     - `interp_native_test.zig` (3): `:992`, `:2279`, `:2562`.
     - `interp_tier1a_test.zig` (2): `:283`, `:673`.
     - `interp_meta_trace_test.zig` (1): `:820`.
     - `interp_trace_test.zig` (4): `:7280`, `:7295`, `:7444`, `:7449`.
   - *Converted (8 sites — drop `.committed_exits = false` and keep the
     semantic/GC/counter test running under committed exits):*
     - `interp_semantics_test.zig` (2): `:3719`, `:3723`.
     - `interp_gc_test.zig` (2): `:197`, `:201`.
     - `interp_phaseq_test.zig` (1): `:659`.
     - `interp_trace_test.zig` (3): `:1037`, `:6747`, `:11784`.
2. `sgm_setpos`, in ordinary and precise recordings alike (precise uses
   `tset` today). It gets its bytecode's record, which removes the last
   uncommitted trace on the board.
3. `ustore`, deleting `forwardPendingUload` and the precise abort in
   `recSetUpval`.
4. `hstore` and `gstore`, deleting `forwardHashLoadRef`. Precise
   recordings use `hstore` where they fall back to `tset` after a load.
5. `astore`, deleting `forwardArrayLoadRef`, `guardDistinctTables` on
   stores, `storeClearOfGmatchStates`, `traceHasHeapLoad`, `pending_stores`,
   and `10b`'s `has_sunk_stores` gate.
6. Serving restored one-shot exits (findings A, E, F, G, H) — **only if
   triggered** by a board row > `+0.5%` or a hot restored exit (watch `ray`
   `intersect()` `%131` and `globals_script` `collide()`). If neither shows
   up, record in `TODO.md` with the numbers.
7. Dead stores (D1).

- Files: trace_recorder.zig, trace_finalize.zig, trace.zig, main.zig,
  tools/hashgate.py, tools/jit_board.py, and the 10 test files listed above.
- Tests: for each class, a read-modify-write with an exit behind it, taken
  on both tiers, inlined, in a glue, in a one-shot and in a peeled trace;
  an error raised behind a store; `guard_gc` behind a store (D8); the
  snapshot budget at its limit and one over (confirming an un-committed
  candidate containing an inline store is **refused**, never replayed). The
  TODO.md cases that abort now must record: `t[i] = t[i-1] + …` after a step,
  an array load after a gmatch step, a grid store after a load. Mutations:
  emit a store before its bytecode's last guard; publish an uncommitted
  candidate that holds one; let D1 cross (a) an exit, (b) an aliasing read
  (`aload`, `hload`, `uvload`, `sgmatch`, `sdecode`, `tconcat`, `tbounds`,
  `sgsub`, `tnext`, `tclone`), (c) a reshape (`astore_append`, `tinsert`,
  `tremove`, `tmove`, `tsort`) or retag (`tfreeze`, `tsetmt`, `call_host`),
  and (d) the loop back-edge.
- Rows (measured after step 5, once `has_sunk_stores` is gone): nbody (69
  stores; 10 repeated loads), meta_ops, meta_calls, meta_fields,
  globals_script, records_script, scimark-fft, -lu and -sor, str_gmatch
  (commits), scimark-sparse (its 5 `store_after_load` aborts go). Budget:
  geomean ≤ 0, no row > +0.5% unexplained. nbody is the row to watch, for A4
  without guards and for register pressure (if > +0.5%, return numbers to
  `@kind-weasel` before adding anything, Q5).

**10d — delete exit-side stores.** With nothing sunk this is code no trace
reaches: the two exit-side rows of §7.1's table and the three `store_*`
refusals. No behaviour
changes, so the board's code sizes must be equal or smaller.

- Files: trace_exit_attach.zig, nativegen_restore.zig, nativegen_adapter.zig,
  nativegen_artifact.zig, nativegen_emit.zig, nativegen_alloc.zig
  (`markExitReads`), irinterp.zig, trace_code.zig, and the store cases of
  about a dozen test files (trace_exit_attach_test, trace_record_test and
  interp_exit_side_test hold the most).
- Tests: the deleted ones are replaced by 10c's program tests, not dropped
  silently; the commit lists each. The `appliesAtExit` case at a `post`
  record (round 27, #2) goes with the function, and 10c's error-behind-a-
  store test covers what it stood for.
- Rows: compile time on nbody and ray. Budget: no row worse than +0.1%.

**10e0 — effects raising or resuming in an inlined or glue frame**
(prerequisite before `10e`; numbered `10e0` to keep `10e`–`10g` references
stable). Unwind through snapshot frames on **both tier 1a and native** when
an effect (`tset` on a frozen table, `tnew`/`sconcat` OOM, `tinsert`, etc.)
raises `.raise` or exits `.committed` inside an inlined callee or after glue
pops. `call_host` stays restricted to `inline_depth == 0 and glue_pops_used
== 0` in `10e0`, so `nativegen_restore.zig:465` (`coherent` snapshots carry
`frames_len == 0`) and `hostPlacementValid` need no coherent-frame extension
here.

- **Design (both executors + every consumer):**
  - *Recorder (`trace_recorder.zig`):* lift `exitBoundary`'s `if (self.precise)`
    asserts (`1804-1813`) so `inline_effects` recordings use the same
    `exitRoot(self.glue_pops_used)` + `liveFrameImages()` path as ordinary
    committed recordings (keeping the no-liveness-table fallback for
    unmaskable protos). Lift the `.kind == .glue` aborts (`2341, 9336, 9365,
    9428, 9456, 9491, 9527, 9582, 9620, 9652, 9763, 9802, 9869, 9935`;
    `recBProtectedCall` at `9700` stays deferred to `10e`) and `!self.precise`
    at `6114` for the inline-effect ops enabled here.
  - *Finalize (`trace_finalize.zig:708-713`):* move `gm.exit_pushes` and
    `gm.scratch_end` computation *out* of `if (!rec.precise)` so every
    committed glue trace (including `inline_effects`) records them.
  - *Native (`nativegen.zig:281`):* remove `if (rec.hasMotion()) return null;`
    so `inline_effects` traces with inlined frames or glue pops compile to
    native. Validate `snap.resume_pc` against the innermost frame's proto
    when `rec.frames_len > 0` and bound `exit_frames`. `raise_tail`
    (`nativegen.zig:3520`) already jumps through `rt.trampoline`, and
    `nativegen_restore.zig:151, 478-485, 564` already populates
    `result.exit_closures` for any non-coherent exit.
  - *Tier 1a (`irinterp.zig:2111-2114`):* remove
    `if (runtime_error != 0) assert(frames_len == 0)`.
    `materializeExitRecord` (`irinterp.zig:228-262`) already stages
    `out.exit_closures[0..s.frames_len]` and `out.closures_set = true` on
    both `.committed` and `.raise`.
  - *Consumers (`interp.zig`):*
    - `pushExitFrames` (`7987-8011`): remove `assert(!code.inline_effects)`
      (`7993`) and take `raise_err: ?Error`. Apply `pops` and
      `pushInlinedFrames` (with closures staged via `stageExitFrames` /
      `stageExitClosures`, **before** any GC-allocating call such as
      `raisedError` or `parkErr`). Return `.resume_frame_motion` (setting
      `pending_top` if `rec.top != 0`) when `raise_err == null`, or
      `.raise_frame_motion_at = .{ .pc = rec.resume_pc, .err = err }` when
      non-null (skipping `pending_top`, since a raise unwinds the frame).
    - `consumeEntryResult` (`9186-9245`), `consumeHeadBurst` (`7343-7367`),
      `consumePushedDescent` (`7602-7628`), and `consumeRowFreeFrameMotion`
      (`7818-7843`): drop `frames_len == 0` / `activation_depth == 0` /
      `pushed_frames == 0` / `popped_frames == 0` asserts on `.raise` and
      `.committed and inline_effects`; check `snap.resume_pc` against the
      innermost frame's proto (not `anchor.proto`); when `snap.hasMotion()`
      or `result.popped_frames != 0`, route through `pushExitFrames(..., err)`
      (or `null` for `.committed`) so `pcall`, `<close>`, and tracebacks
      unwind from the inlined callee or popped glue frame instead of the
      caller frame.
    - **Loop-anchor dispatch arms (`interp.zig:12937, 13029, 15289`):**
      currently all three `@panic` on `.raise_frame_motion_at`. Handle it
      with `reloadTopFrame(st); st.frame.pc = r.pc; return parkErr(st, r.err);`
      matching `13133` and `13221`. (`loopLaneLeanCommitted` at `11642`
      already rejects `ct.code.inline_effects` and non-`.committed` exits.)
- Files: trace_recorder.zig, trace_finalize.zig, nativegen.zig, irinterp.zig,
  interp.zig.
- Tests (tier 1a and native): `.raise` from `tset` on a frozen table, `tnew`
  OOM, and `sconcat` OOM inside (a) an inlined callee of a **loop** trace
  (covers `12937`/`13029`/`15289`), (b) an inlined callee of a head/one-shot
  trace, and (c) a **glue** trace after frame pops — each with `pcall` and
  `<close>` checking that the handler and traceback see the innermost frame;
  `.committed` exit inside an inlined callee with an effect; and an explicit
  assertion that `inline_effects` traces with `hasMotion()` compile to native
  (`nativegen.zig:281`). Mutations: skip `pushExitFrames` on `.raise` (must
  fail traceback/`<close>` test); leave `12937`/`13029`/`15289` panicking.
- Budget: geomean ≤ +0.1%; no row > +0.5%.

**10e — one kind of recording.** Built on `10e0`. General ops (`tset`,
`tinsert`, `call_host` and the rest) are recorded in any recording. Each
remaining limit an `inline_effects` trace has is lifted in its own commit,
while the flag still exists, and the flag goes last, when nothing reads it:

1. inlined calls and glues (re-enabling Lua `__tostring` inlining whose
   frame closure is minted on trace, plus any remaining `recBProtectedCall` /
   `call_host`-in-frame rules — extending coherent snapshots with frame
   motion if `call_host` is admitted inside inlined/glue frames);
2. `.link` closes and links into and out of the page (trace_link.zig ~1226,
   ~3268, ~3735; trace_chain.zig ~373, ~3530);
3. peeling, and unrolling (`enterUnroll`, `maybeEnterPeel`);
4. loop merges under the one rule (`mergeEntryExits`), retiring
   `mergeInlineEntryExits`;
5. the register allocator's opt-out (nativegen_alloc.zig ~2701), decided by
   op and not by trace;
6. then `needs_precise`, the memo, promotion, the probe siblings, the flag
   and its wire byte (a new wire version).

- Files: those, plus trace.zig, trace_finalize.zig, interp.zig's
  `inline_effects` readers, traceser.zig, viz.
- Tests: each limit's shape with a `tset` in it, on both tiers; a `tset` in
  an inlined callee; an allocation behind an effect in a chain (doc 45 D6's
  reason for refusing the link). Mutations: skip each new consumer's
  restore.
- Rows: the 21 programs that abort `needs_precise` now, most in
  binary-trees and lane_widen (8 each) and sort_cmp (7); tostring_meta.
  Budget: geomean ≤ 0; total recorded traces and aborts do not rise.

**10f — globals are hash values.** `get_global` records an `hload` on `_G`
with its name as a constant key (through `hashGetShape(..., .raw = true)`,
handling absent keys via `guard_absent` as well as present keys via
`href`+`hload`), and LICM hoists it when no store in the body may alias it.
The generated code for a read-only global is then what the entry snapshot
gives. `globalsStoreBars`, `alias_stores`, `guardNotGlobals`,
`guardAliasStoresOf` and the `global_mutable` memo go.

- Tests: a store through a `_G` handle, a `__newindex` hop and a fused
  store, to the same and to another name; an **absent (`nil`) global**
  (`MISSING`, and with `setmetatable(_G, { __index = ... })`) when `_G` is
  modified (`_G.MISSING = 1`), verifying `recGlobalLoad` uses full
  `hashGetShape` rather than assuming `href`+`hload`. Mutation: hoist past
  an aliasing store.
- Rows: globals_script (9 `global_mutable` aborts), d2, d2_20, p, pairs_hash
  and str_long_keys (their alias guards, +0.50% and +0.40%). Budget:
  geomean ≤ 0, no row > +0.5%.

**10g — measure and settle.** The merge lift, re-measured as the checklist
says now that effect loops are ordinary; the shared per-record liveness
work, which is what is left of nbody's +6.3% (§12 "Phase 9 F1, as
measured"); the adversarial bench of §8; and the board of the whole phase
against board-dfd787e9.tsv.

**Gates for every increment**: `just test`; `just hashgate` on both builds;
`just fuzz` with `--variants` on seeds not used before; the board with
every row over +0.5% explained; viz tests when the wire format moves. Code
size and snapshot memory stay within §8's +10%.

### 7.5 Where the deferred items went

| Item | Goes to |
|---|---|
| One-shot own-record exits: Phase 8's and Phase 9's open bullets, §6.16 item 4 and R6, round 19 A to H | 10a |
| R3's `one_shot_record` refusal | 10a |
| `tropt` on inline-effects traces, rooted records (§6.17 "What stays different") | 10b |
| `str_gmatch`'s sunk cursor store (Phase 9 census) | 10c, 2 |
| Ineligible deferred kinds (§6.1) | 10c |
| `guard_gc` behind an inline store, guards first (D8) | 10c, tests |
| Exit-side stores in the adapter (§6.15 item 2) | 10d |
| `appliesAtExit` at a `post` record (§6.17 P3; round 27) | 10d, deleted |
| Effects raising or resuming in inlined or glue frames (tier 1a & native) | 10e0 |
| Precise's limits: peel, `.link`, chains, arms, merges; the name `rec.precise` | 10e |
| `tostring()` with a Lua `__tostring` | 10e, 1 |
| The merge lift | 10g |
| Per-record liveness and restore rows | 10g |
| TODO.md: array load after a gmatch step; grid store before an exit; tier 1a's scan for sunk stores per hop | 10c, 10c, 10d |
| TODO.md: a `_G` store bars every global snapshot; alias guards left in the loop body | 10f (and 10c for the array ones) |
| Budget and metadata failures become refusals (§6.18 F2, "Budget and Phase 11") | 10c for traces with an inline store, Phase 11 for the rest |
| `set_upval` on an open upvalue (TODO.md) | not Phase 10: it needs a cell address, not an alias rule |
| Framed recordings that abort `cross_frame` (Phase 9's open bullet) | stays in Phase 9: seeds, not stores |
| A constant numeric-`for` step (TODO.md) | not Phase 10: without it A3 answers MAY and the load is repeated, which is right but slower |

### 7.6 array3d at size 300

**Phase 10 does not bring it back.** The whole program runs 21.35 G
instructions now, 7.54 G in v0.1.4. The fill loop is 18.29 G of it, 677
instructions a lap over 27 M laps. The same loop storing values that need
the wide lane from the start runs 4.49 G, 166 a lap, in one trace.

The profile puts 96% of the fill loop in native code. Every lap enters the
root trace, runs its prologue and prefix, leaves at the lane guard and
finishes in a child trace that links back. What Phase 10 could take off is
two repeated field loads and their guards in the prefix, and a few
instructions in the child. The cost is that two traces run where one would
do, because the root was recorded for the lane the array had before it
widened. The fix is the general one in TODO.md, "Retire a root whose
attached child takes every lap". It is independent of Phase 10 (Q4).

### 7.7 Decisions (settled 2026-12-24)

- **Q1 — remove `--jit-no-committed-exits` in 10c instead of Phase 11?**
  **Decided: yes.** With inline stores the switch would have to refuse
  every loop that stores and can then exit, so it would no longer compare
  two exit models. Entry replay itself still goes in Phase 11.
- **Q2 — serve one-shot exits (10a's second half) before stores move?**
  **Decided (revised 2026-12-24 after census): no — correctness half in
  `10a`, serving deferred to `10c`.** The census found 0 firings behind any
  store/effect across all 78 board programs (0% gain today), so serving
  could not be measured against real traffic. Build restore + findings B, C,
  D in `10a`; run serving inside `10c` right after the first commit that
  moves one-shot stores inline, only if a board row regresses > `+0.5%` or
  a restored exit fires hot (otherwise `TODO.md` with the numbers).
- **Q3 — globals as hash values in Phase 10?** **Decided: yes, last (`10f`).**
  It is the globals half of §7's alias analysis, and it removes three
  mechanisms that exist only because a snapshot cannot be invalidated. If
  `10f` misses its budget it is dropped alone; nothing after it depends on it.
- **Q4 — when to do the array3d fix?** **Decided: its own design, outside
  Phase 10.** It touches trace retirement and no file `10b` to `10d` change
  heavily, so it can go before, after or beside them.
- **Q5 — drop the recorder's alias guards, or keep them where they let a
  load forward?** **Decided: drop.** A guard costs two instructions a lap
  and an exit that fires for good when two handles do meet; LuaJIT reloads
  instead. `nbody` decides: if it regresses past `+0.5%` in `10c`, bring the
  numbers back to `@kind-weasel` before adding anything.
- **Q6 — a recording that exceeds the snapshot budget is refused once it
  holds an inline store. Raise the budget?** **Decided: no.** Nothing on the
  board reaches it. The boundary tests pin the behaviour, and the abort
  reason names the budget so a real program that hits it can be seen.
- **Q7 — inline stores of heap values (tables, strings), which need a write
  barrier and go through `tset` today?** **Decided: no (not in Phase 10).**
  It is a lowering, not an alias rule, and it can be added to the same table
  later. `tset` is 6.1% of tbl_stack and 1.3% of scimark-lu, and did not
  reach 0.2% on the thirteen other rows with a usable profile (sort_cmp and
  meta_calls gave none).

### 7.8 Risks

- **A wrong NO is a silent wrong result.** Mitigation: the exhaustive
  144-op switch (no `unreachable`, no `else`), one mutation per safety rule,
  the `alias` fuzz shape, and an unknown pair always answering MAY.
- **More records to restore.** An exit behind a store in a one-shot trace
  restores a record where it replayed before. 10a measures it alone.
- **Losing forwarding the recorder has.** `10b` declines sunk-store traces
  via `has_sunk_stores` (zero regressions and zero throwaway relocation
  code, Rule Z-7); `10c` measures the full switch after step 5, when every
  store class is inline. Q5 is the one deliberate difference (`nbody` > `+0.5%`
  returns to `@kind-weasel`).
- **Frame-motion raises (`10e0`) and unifying recordings (`10e`).** `10e0`
  isolates snapshot-frame unwind on `.raise`/`.committed` across tier 1a,
  native, all consumers, and loop-anchor dispatch arms before `10e` lifts
  the remaining limits one commit at a time. The phase can stop between
  any two commits with the tree in a final shape for what has landed.

## 8. Phasing and budget

As in the checklist. Phase 1 builds the contract together with tier-1a
and the ledger, so the first native phase lands on a complete contract.
Phase 3 delivers the first measurable win (the back-edge copies) on
every eligible loop trace. Phases 4–9 widen eligibility, 10 changes the
store model, 11 deletes the old path.

**Performance budget (Rule #20).**

- Phases 1–2: with the switch off, every trace's `--dump-native` size
  line and the board are identical to Phase 0. With it on they are
  measured and recorded here, not gated.
- From Phase 3: board geomean (instructions) does not regress against
  Phase 0; no single row regresses more than 2% without an explanation
  recorded in this doc; code size per trace grows no more than 10%;
  compile time and snapshot memory grow no more than 10% on the board's
  largest traces (ray, globals_script).
- Exit firing cost is measured per exit kind in Phase 2 (B1).
- **Adversarial bench** (Phase 0, kept in `bench/`): a loop with a wide
  window (200 live slots), 64 exits and a deep sunk-store queue. It
  bounds compile time, snapshot memory and restore cost at the worst
  shape the budgets admit. Deterministic tests sit at each admission
  budget's boundary (at the limit and one over), as doc 45's do.

## 9. Questions only building can answer

- **B1 — generic restore on hot unlinked exits.** Some exits fire every
  outer iteration and never get a native child (an inner loop's done
  exit, for one). Phase 2 measures restore cost per firing against
  today's inline `deopt_exit`. If a row regresses past the budget, the
  answer is a compiled restore for that exit built from the same rows
  (the doc 56 adapter builder with target = P), added then, not before.
- **B2 — exit-liveness register pressure.** Phase 1 measures spills per
  trace across the board with liveness to every exit.
- **B3 — alias rules.** Which alias rules Phase 10 needs before inline
  stores stop regressing read-modify-write loops. Settled by the board
  at Phase 10. Follow-up, 2026-12-24: §7.3 lists them, the speed rules
  against the safety rules.

## 10. Decisions

- **D1 — retire entry replay.** Bart, 2026-12-09. Not "commit where
  needed": the end state is LuaJIT-complete; every exit commits and
  replay is deleted.
- **D2 — exit restore: generic restore; adapters stay for linked exits.**
  Settled by Claude as tiebreaker, 2026-12-09, after Bart asked for
  second opinions. The options were (a) generic restore, (b) an inline
  materializer per exit, (c) a hybrid with inline adapters for hot exits.
  Codex recommended (a): it is LuaJIT's shape, it avoids per-exit code
  and doc 45's store-budget cliff, and a third tier should wait for
  evidence. Antigravity recommended (c): without register inheritance a
  hot hop through Zig costs ~600 ns (doc 56 Phase 4 measured fft
  208 → 344 ms when hops went through the runtime), so hot exits need
  native adapters. Both agree that (b) costs too much code (doc 56 §4.6
  priced compile-time materializers at 5–10 KB per trace), and that the
  existing doc 56 adapter stays the path for exits linked to a native
  child. They differ only on whether hot *unlinked* exits get one too.
  The hops Antigravity cites were linked hops, which doc 56 Phase 5
  already made native. Nothing yet shows an unlinked hot exit that needs
  one, so that tier waits for B1.
- **D3 — stores: keep sinking through the exit phases; inline stores and
  an `lj_opt_mem` port as Phase 10.** Claude, 2026-12-09; Codex and
  Antigravity both recommended this. Doing both at once couples two
  large correctness surfaces (exit state and alias/DSE). Keeping sinking
  forever keeps the C1 aborts, the exit-side store work and the register
  pressure (Z-7).
- **D4 — convert per trace, behind a switch.** Claude, 2026-12-09, from
  review round 1. A trace is committed only when every exit is eligible,
  so no consumer ever sees mixed contracts in one trace. Phases 1–2 land
  with the switch off, so the gates hold while the contract is
  incomplete.

- **D5 — per-exit snapshots, per-exit work, P-entry arms only.**
  Claude, 2026-12-09, from review round 2. A bytecode can need two
  states, so committed exits name their snapshot (§6.6). P cannot tell
  progress, so finalize stamps `work` per exit (§6.7). An anchor-entry
  arm is unsound after a committed exit, so committed traces arm only
  P-entry targets from the phase their native exits land (§6.13).

- **D6 — the switch turns on after Phase 4, not Phase 3.** Claude,
  2026-12-10, from Phase 2's switch-on board (+32.3% geomean
  instructions; nsieve +1067%, scimark-fft +617%). Every large row
  regresses because a committed page loses the linked loop-done, the
  bridge and silent promotion, which Phase 4 restores, and not because
  of restore cost. Phase 3's budget (no geomean regression against
  Phase 0) cannot hold without them, so Phase 3 lands switch off and
  Phase 4 ends by turning it on.

  Follow-up, 2026-12-10: the switch is on. Bart chose to flip once the
  budget passed ("Flip now") rather than build first the three Phase 4
  items that measured no board effect; they are deferred with their
  measurements in the checklist. He had tier-1a chaining of committed
  traces built first ("Build it now"), since without it every tier-1a
  loop nest fell back to tier 0 at each committed exit. On against off
  at the switch-on: geomean −3.05% instructions, pcall_faults +2.06% the
  only row above +0.2%.

- **D7 — merged snapshots before the iteration's first snapshot point.**
  Claude, 2026-12-10, from Phase 4's nsieve diagnosis. LuaJIT's
  discipline (§6.6 follow-up): an exit before the first effect, `post`
  exit or carried producer resumes at the iteration start, not at its
  bytecode. The alternative, P-entry siblings for those exits (a second
  continuation at `P` beside the stale one), rebuilds the anchor's
  sibling machinery at every `P`, and LuaJIT has no such thing. This
  does not reopen D1: in the end state these exits restore the entry
  record like any other committed exit, and what tier-0 re-runs is pure.

- **D8 — `guard_gc` stays lazy (Phase 7).** Settled by Claude as
  tiebreaker, 2026-12-10, after Bart asked for second opinions; it
  replaces round 1 finding #12's disposition ("Phase 7, before Phase
  10"). Under entry replay the finding held: inline stores before a lazy
  guard would be replayed by its header exit. Committed exits remove that
  reason. Nothing allocates before the guard (`emitAlloc` places it), so
  no collection is due earlier in the iteration than in tier-0. Its exit
  restores its own record (`mergeEntryExits` keeps it there once a store
  or carried producer precedes it), so earlier bytecodes' effects, sunk
  now and inline from Phase 10, are committed once, never replayed. An
  effect of its own bytecode cannot precede it: `assertGuardsFirst`
  covers it through `isExitSiteOp`, and Phase 10 keeps guards-first for
  every guard. Moving it to the top would cost a re-record per
  allocating anchor (a memo through every recording start path) or a
  ref-renumbering pass at finalize, since the recorder cannot know at the
  top whether the body allocates. LuaJIT's placement does not carry
  over: it assembles backward, so its GC check's step count is free at
  the loop and head snapshots, and the check runs a GC step on trace,
  where mahina's guard exits to tier-0. Codex and Antigravity both
  recommended keeping it lazy. Antigravity found the progress and
  hot-exit holes Phase 7 fixed; both raised the Phase 8 obligation
  for precise host calls (Phase 8's bullet). Codex added that the proof
  assumes no collection is due at entry, which a `collect()` that skips
  its cycle on worklist-reservation OOM breaks. That case is a genuine
  allocator OOM and not specific to this placement: a non-allocating
  trace already runs whole bursts while such a collection is due. It is
  recorded in TODO.md.

## 11. References

- Doc 02 (determinism), doc 17 (exit patching, Part S), doc 45 (precise
  deopt), doc 54 (frame motion ABI), doc 56 (exit-started side traces),
  doc 63 (host calls, coherent snapshots).
- LuaJIT: `lj_snap.c`, `lj_asm.c`, `lj_asm_x86.h`, `lj_opt_loop.c`,
  `lj_opt_mem.c`, `lj_record.c`, `vm_x64.dasc`.
- TODO.md "JIT: in-place carried updates vs the bottom loop test"
  (2026-12-09).
- `tools/check-jit-boundaries.py` (what nativegen may import).

## 12. Review

### Round 1 (2026-12-09): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

Each finding was checked against the tree before it was applied. All
were accepted; none were rejected.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | A complete snapshot is not enough; deferred `sgm_setpos` is not applied at exits (Codex, blocker) | Accepted: `commitEligible` (§6.1). Verified: trace_recorder.zig ~7291 defers it; `appliesAtExit` takes only `flush_store` |
| 2 | Adapters flush carried homes from entry-load refs, which an in-place update kills (both, blocker) | Accepted: restore order (§6.4); adapters change in Phase 2; the `for` visible variable is its own slot |
| 3 | Phase 2 before ledger and tier-1a breaks asserts, hashgate and tier parity (both, blocker/major) | Accepted: Phase 1 builds tier-1a, ledger and accounting; Phases 1–2 behind a switch (D4). Verified: interp.zig ~7744 asserts |
| 4 | Phase 3 cannot fire on `for` loops before loop tests commit (Antigravity, blocker) | Accepted: loop-test snapshots moved to Phase 1 (§6.6) |
| 5 | Trampoline misses `AbiEvict`, trace identity in fused bursts, re-entrant register save, the JIT boundary check (Antigravity, blocker) | Accepted: §6.2 |
| 6 | `ra_rename` does not apply to a forward linear scan (Antigravity, blocker) | Accepted: §6.3; §2.2 notes why LuaJIT needs it |
| 7 | Committed is not progress; zero-progress exits would turnstile (both, major) | Accepted: §6.7 |
| 8 | Snapshots have no frame records; `next_call_seq`, multret top and coroutines unspecified (both, major) | Accepted: §6.12. Verified: trace_snapshot.zig ~48 |
| 9 | Error and coherent outcomes missing (both, major) | Accepted: §6.9 |
| 10 | Numeric `for` needs separate pre-increment and both-polarity contracts (Codex, major) | Accepted: §6.6 |
| 11 | `own_effect` exits have no plan (Antigravity, major) | Accepted: Phase 5, §6.8 |
| 12 | `guard_gc` must move before stores inline (Antigravity, major) | Accepted: Phase 7, before Phase 10 |
| 13 | Sibling handoff deleted before head/cont traces convert (Antigravity, major) | Accepted: deleted in Phase 8 |
| 14 | `lj_opt_mem` is on-the-fly in LuaJIT and batch here; guard folding; barrier list; `tableWrites` (Antigravity, major) | Accepted: §7 |
| 15 | Serialization scheduled after it matters; the precise refusal; execlog/viz (both) | Accepted: Phase 1, §6.10. Verified: traceser.zig ~101 |
| 16 | Finalize also drops snapshots on OOM/validation (Antigravity, minor) | Accepted: §6.6 |
| 17 | The `rbx == entry_rbx` skip belongs to the peeled phase (Antigravity, minor) | Accepted: Phase 6 |
| 18 | Budget too strict for Phases 1–2; add compile time and metadata memory (both, minor) | Accepted: §8 |
| 19 | Parity must cover heap effects, errors, resume pc, frames and the ledger (Codex, minor) | Accepted: §6.11 |

Follow-up to #12, 2026-12-10: Phase 7 found committed exits had removed
the reason for it, and the guard stays lazy (D8).

### Round 2 (2026-12-09): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

Antigravity found 18 of the 19 round-1 items resolved; Codex found #3,
#8 and #9 resolved and the rest partly. The new findings were checked
against the tree, and all were accepted.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | §6.4's "every later snapshot names it" is false: a producer can run before the assigning bytecode, CSE can merge producers, an exiting producer can overwrite the home (Antigravity, blocker); sparse snapshots omit changed-but-dead slots (Codex, blocker) | Accepted: §6.3 extends each carried slot's entry-load ref to every exit that needs it; §6.4 rewritten; dead slots stated as unwritten |
| 2 | `R[a+3]` is a `for_alias` input with no home; removing `flushSource` makes it stale, and keeping the old value at the loop exit blocks the in-place index (both, blocker) | Accepted: §6.4 keeps `for_alias`, flushes before the increment, and leaves `R[a..a+3]` out of the loop-exit snapshot (LuaJIT `maxslot = ra`) |
| 3 | Ordinary arms and sibling handoff enter at the anchor; they must be excluded the moment committed native exits land (Codex, blocker) | Accepted: §6.13, Phase 2; Phase 4 redefined as P-entry linking parity |
| 4 | `commitEligible` misses multret consumers, store operand readiness and the full runtime-exit inventory (Codex, major) | Accepted: §6.1 (`exitSites`, a stub-count test, the added conditions) |
| 5 | The progress rule contradicts the body-polarity `for` exit, which resumes at the header after a whole body (Codex major, Antigravity minor) | Accepted: per-exit `work` (§6.7) |
| 6 | One snapshot per bytecode ordinal cannot hold both `for` states (Codex, major) | Accepted: per-exit snapshots through `IrInstr.snap` (§6.6) |
| 7 | Errors scheduled too late; `rcx` carries helper failure status (Codex, major) | Accepted: raise outcome in Phase 2 (§6.9); the exit tail saves `rcx` (§6.2) |
| 8 | Glue traces pop activations too (Codex, major) | Accepted: per-exit frame delta (§6.12) |
| 9 | `CompiledTrace` is returned by value, so its addresses are not stable at emit time (Antigravity, major) | Accepted: heap `ExitRestoreDesc` (§6.2) |
| 10 | DSE barriers miss `tclone`/`tfreeze`/`tsetmt`; make the check exhaustive (Antigravity, minor) | Accepted: §7 |
| 11 | Scale validation is board-only (Codex, minor) | Accepted: adversarial bench and boundary tests (§8, Phase 0) |

### Round 3 (2026-12-09): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

Both agree that round-2 items #4, #5, #7, #8, #9, #10 and #11 are
resolved. Codex also counts #2, #3 and #6 resolved; Antigravity counts
#1, #2, #3 and #6 partial. The findings below were checked against the
tree, and all were accepted.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | Dropping `R[a..a+3]` at the loop exit ignores doc 61: only maskable protos with the slot not live-in may leave slots unwritten; §6.4 and §6.6 contradicted each other (both) | Accepted: §6.4 step 3 and the loop-exit bullet are gated on `maskable` and `reg_live`, like `loopDoneFlushSupported` |
| 2 | A guard LICM hoists into the preheader cannot keep its body snapshot; tropt roots and remaps by `by_ord` and assumes shared vectors come in consecutive runs (both) | Accepted: §6.6 "The optimizer and snapshots": hoisted and prologue exits get the entry-state snapshot with `work = 0`; rooting and remapping by `snap` |
| 3 | Frame capacity found at restore is too late; tier-0 checks at the call (Codex) | Accepted: §6.12 checks at the call boundary, before callee effects |
| 4 | `loop_done_linked`/`link_terminal` run the legacy mode-1 flush, not root linking; arms into committed children can end a fused burst with rows the chain replay panics on (Antigravity) | Accepted: §6.13 rewrites the flush onto §6.4 rows; `replayLedger` accepts committed rows in Phase 1, and `arm` refuses committed children until it does |
| 5 | `isSideExitInstr` is at trace_ir.zig ~1304 (Antigravity, nit) | Fixed |

### Round 4 (2026-12-09): Antigravity APPROVE, Codex CHANGES REQUESTED

Both confirmed every round-3 finding resolved. Antigravity found nothing
new. It noted one implementation point: the `in_pre` operand-cone check
in `tropt` must gate snapshot rooting as well, not only `hoist[i]`
(tropt.zig ~988). Phase 1 carries that.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | §6.13 conflated `link_terminal` with `loop_done_linked`. `link_terminal` is a continuation's `.link` writeback into the inner root, not the loop-done flush (Codex, major) | Accepted, checked at nativegen.zig ~2860 and trace_chain.zig ~2315: §6.13 specifies the two separately, and `link_terminal` keeps its own writeback |

### Round 5 (2026-12-09): Codex APPROVE

Codex confirmed the round-4 finding resolved and found nothing new.
With Antigravity's round-4 APPROVE, the design is approved by both.

### Round 6 (2026-12-10, §6.15 first draft): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

The first draft generalised `loop_done_linked` to both polarities of a
numeric `for` test. Both reviewers found the same blockers and proposed
the same alternative: one committed route, doc 56's exit side reading
the exit's own record. §6.15 was redrafted on that basis.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | The linked loop-done branch runs only when `linked_loop_done != 0`; `ordinary_entry` clears it, so a continuation's new branch never runs, and dropping the gate sends unarmed exits down a linked row (Codex, Antigravity, blocker) | Accepted: the draft's branch is dropped; the exit-side adapter sits in the exit's own slot and is taken in every entry mode |
| 2 | Ledger replay panics on a `.link` owner and on a `.loop` successor; region work, `linked_completed`, hops and silent `loop_done_count` would credit completions the exit did not make (Codex, Antigravity, blocker) | Accepted: the exit side has its own row kind and accounting; `loop_done_linked` is untouched in increment 1 and leaves committed pages in increment 2 |
| 3 | A root successor corrupts the chain cursor (`cursor.cont`, `link_pc`) and its prologue-fail fallback pc (Codex, blocker) | Accepted by the same move: exit-side targets are entered through the adapter, which the route already supports for roots |
| 4 | Recording on demand is unreachable: `completed > 0`, the `guard_true`-only seed, and chain or burst exits never reaching the resume arm (Codex, Antigravity, major/blocker) | Accepted: recording goes through `maybeArmExitSide`; every route charges hotness for a committed own-record exit (§6.15 item 3) |
| 5 | No shared selector for a root and a continuation at one `P`; `resolveLoopDoneCont` and `.at_resume_pc` filter roots (Codex, Antigravity, major) | Accepted: `exitSideTarget`/`exitSideRoot` are the one matcher, roots offered first as doc 64 §9 already orders them |
| 6 | Many `guardExitPc` readers beyond the three named (Codex, Antigravity, major) | Accepted: nothing reads `guardExitPc` for the new exits; the record pc reaches consumers through `exitResumePc` and `exitSideSnapIdx`, whose readers §6.15 item 1 lists |
| 7 | The draft conflated `.link` terminals with `anchorKind` (Codex, Antigravity, minor/major) | Accepted: the redraft does not touch `anchorKind` gates |
| 8 | Acceptance misses failure paths, lifecycle, values, parity, per-row ceilings and residency (Codex, Antigravity, major/minor) | Accepted: §6.15's acceptance and tests list them |
| 9 | Two P-entry linkers on committed pages is narrower than LuaJIT's one side-trace route (Antigravity, major; Codex, the same as its closing recommendation) | Accepted: increment 2 moves the committed loop-done onto the exit side |

### Round 7 (2026-12-10, §6.15 redraft): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

Both confirmed the redraft's direction and that round 6's mode, cursor
and `anchorKind` findings are resolved. Their new findings overlapped;
all were accepted and folded into §6.15.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | `exitSideSnapIdx` must keep `isSideExitInstr` and bounds, or `guard_gc` and fallible helpers join (Antigravity, major) | Accepted, item 1 |
| 2 | Rule 8 gated on `post` alone admits every branch exit at a header (all branch records are `post`), own header included (Antigravity, major) | Accepted: `for_loop` continuing polarity only, `P` not the own anchor (item 2) |
| 3 | One shared counter both heats and gives up; indirect firings would exhaust it; `consumeCommittedRow` mislabels burst firings `.native_direct`; native `driveChain` returns bypass the resume arm; `noteExitSideChain` misfits take no route (Codex, Antigravity, major) | Accepted: true origin, two counters, one resume action at every consumer (item 4) |
| 4 | Native chain calls run with `exit_side_ok == 0`, so the committed chain consumer and committed `.link_terminal` arm are needed, not dead (Codex, major) | Accepted, item 6 |
| 5 | Revival and retargeting do not recognise a root anchored at `P` (Codex, major) | Accepted, item 3's lifecycle paragraph |
| 6 | `.committed` and `.exit_side` rows credit region work differently for the same firing (Codex, major) | Accepted: the committed rule for both, one helper (item 5) |
| 7 | Increment 2 loses numeric-`for` Shape A glue, keeps two hotness exclusions, misses several sites, and has no acceptance or tests (Codex, Antigravity, major) | Accepted, item 8 and its acceptance and tests |
| 8 | The record-agreement claim is about the pc only; branch own records differ in metadata, and the adapter's carried-home decision reads the ordinal record's pc (Codex, Antigravity, minor) | Accepted: reworded, the latent mismatch named, and a state-equivalence test added |
| 9 | Test list: the loop-ending sibling belongs to increment 2; a merged exit keeps ordinal eligibility; add failure-path, GC-stress, replay and indirect-heating tests; reader-list nits; the uncached `resumePc` path (Codex, Antigravity, minor) | Accepted, the tests lists and item 1 |

### Round 8 (2026-12-10): Antigravity APPROVE, Codex CHANGES REQUESTED

Both confirmed every round-7 finding resolved.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | The resume action requests a recording without first serving an existing target; a full anchor of fitting children then starves an indirectly reached exit forever (Codex, major) | Accepted: serve, then record (item 4), with a test |
| 2 | A root anchored at a raw numeric `for` header is bound but never entered: tier 0 resuming at the body bypasses its `for_loop`/`for_prep` offers, and `.at_resume_pc` excludes roots (Codex, major) | Accepted: the action enters it directly on both tiers (item 4); the test asserts it runs |
| 3 | The glue burst's `depth >= 2` guard would skip the new action at the top frame (Antigravity, minor) | Accepted, item 4 |
| 4 | Silent emission's barren run and the direct and glue-burst `.exit_side` sites must share the committed rule (Antigravity, minor) | Accepted, item 5 |
| 5 | Revival matching for a marker root at `pc - 1`; retargeting must not disarm a root (Antigravity, minor) | Accepted, item 3 |
| 6 | Reset the attempt count with the other counters (Codex, Antigravity, minor) | Accepted, item 4 |

### Round 9 (2026-12-10): Codex APPROVE

Codex confirmed both round-8 majors resolved and found nothing new. With
Antigravity's round-8 APPROVE, §6.15 is approved by both.

### Round 10 (2026-12-11, item 5 correction): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

Implementing item 5 broke two doc 56 promotion tests: under the
committed rule a productive exit-side cycle read as barren. The
correction (item 5's "Correction" paragraph) keys the charge on the
exit's exit-side state. Both reviewers agreed with the rule, the
double-counting and thrash analysis and both rejected alternatives, and
both raised the same finding.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | The state is mutable and consumers read it on opposite sides of `noteTakenExit`: the `hotexit`-th `.committed` firing and the `tryside`-th `.exit_side` attempt would be charged differently by direct and ledger consumers (Codex, Antigravity, major) | Accepted: one classification per firing, before any transition; `.exit_side` unconditionally doc 56's; `.committed` reads `committedRoutes` before `noteTakenExit` ("When the state is read") |
| 2 | The `+1` is a forward-credit convention, not proof of completion; say so, and keep it out of `linked_completed` (Codex, minor) | Accepted |
| 3 | Tests for both transition boundaries, row-kind parity across consumers, unchanged non-materializing exits, an own-record-asserted promotion (Codex, Antigravity, minor) | Accepted, the accounting test bullet |

Follow-up: with the classification fixed before any transition and the
`+1` stated as a forward-credit convention, both reviewers APPROVE.

### Round 11 (2026-12-11, item 4 correction): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED, then both APPROVE

Implementing item 4 under `--jit-no-exit-side-native` left a wanted
own-record exit wanted for good (euler14-bit +63% instructions): no
firing could take an adapter, so none was an attempt. The first
correction keyed the fix on the configuration.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | Keying on the configuration misses a refused late adapter build (`nativeFor` keeps the state) and a tier-1a trace reached only by chains; state the rule per exit (Codex, Antigravity, major) | Accepted: an attempt is a firing the exit side was offered. Adapter published: a firing that could take it. None: each run of the resume action, charged where it is offered (`chargeResumeAttempt`); unreached firings are not charged |
| 2 | Keep the indirect-firing protection for exits with a published adapter (Codex) | Accepted |
| 3 | An exit with a published adapter whose firings are all indirect never strikes: address or document it (Antigravity) | Documented as a residual by decision (item 4): those firings are exactly the indirect ones finding 2 protects |
| 4 | Confirmation round: the `tryside`-th direct attempt gives up in its receipt, then is served anyway (root entry, chain, bind, arm on a `.gave_up` exit); doc 56's `hotexit + tryside` firing too (Codex, P2) | Accepted: `Vm.routeExitSide` resumes at `P` unserved when the exit is not offered and asserts every served exit materializes; both round-11 tests tripped the assertion before the fix |
| 5 | Stale comments on trace_link `routeExitSide`, `noteExitSideChain` and interp `resumeCommitted` (Antigravity, nit) | Accepted |

Antigravity approved after findings 1–3; Codex approved after finding 4.

### Round 12 (2026-12-11, §6.15 item 9, replacement at `P`): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

The draft revived an attached exit whose server retired unless a
surviving trace at `P` passed `exitSideTarget`.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | A survivor passing the static `exitSideTarget` does not prove it serves the exit (an int exit, a float twin): the exit stays attached, misfits and strands again (Codex, Antigravity, major) | Accepted: any doomed server revives the exit; a fitting twin re-binds through the wanted exit's first chain |
| 2 | The survivor search reads `P` and `H` while `exitSideRoot` reads `H` behind a marker, else `P`, and the chain at `P` accepts only `.link` continuations (Codex, major) | Moot with finding 1: no survivor predicate remains |
| 3 | The cost is O(A·D), not linear; scanning the exit-side array is O(IR); count it and benchmark it (Codex, Antigravity, major) | Accepted: doomed servers found through the anchor index at `P` and `H` (step 3 precedes `unpublishLogical`), an O(D) early out, a `RetireWork.exit_side` step and `bench_retire` coverage |
| 4 | `setExitSideEntry(null)` requests a region rebuild that a lease inside a suspension lets run before the deferred teardown (Antigravity, blocker) | Accepted: the entry is cleared directly; the batch rebuilds the regions itself |
| 5 | A loop root at `H` retiring while a continuation at `P` survives leaves `exit_side_entry` at `H` (Antigravity, major) | Moot with finding 1: the exit revives and the entry is cleared |
| 6 | Tests: tier-1a legs (the victim was found through armed links), entry-replay parents, roots behind markers, twins, suspension and leases, `maxside`, promoted sets, batches with several doomed traces, replay with retirement (Codex, Antigravity, major) | Accepted, the "Tests" bullet |
| 7 | Unpublishing the adapter in step 3 is a physical write under a suspension (Antigravity, minor) | Accepted, documented as a deliberate exception ("Physical half") |
| 8 | A given-up exit waiting at `P` strands the same way when its misfitting server retires (Antigravity, minor) | Accepted: it revives too |
| 9 | Glue exits re-record while attached; cover or exclude them (Codex) | Excluded: glue seeds are skipped |
| 10 | Which revival counter counts (Antigravity, nit) | `exit_side_retire_revivals` only |

Confirmation round: Codex APPROVE, asking for two explicit tests (an
incompatible surviving twin; several doomed servers of one exit in one
batch), both added. Antigravity CHANGES REQUESTED:

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 11 | With no survivor predicate, an exit armed to a surviving child revives while its `.exit_side` link, slot, proofs and sets survive the teardown, which only tests doomed endpoints; the re-published adapter would then jump through the stale slot (Antigravity, major) | Accepted: the teardown treats an `.exit_side` link or edge on a non-attached exit like a doomed one ("Physical half") |
| 12 | `giveUpWanted` is not reached from a receipt under a suspension, so it is no precedent for the step-3 write (Antigravity, nit) | Accepted: the clause is dropped |

Antigravity approved after findings 11–12.

### Round 13 (2026-12-11, §6.15 item 8 as built): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

Before building, both were consulted on the regression the first cut
showed (nsieve +9.6%: a twin recorded at the loop-done's `P`). Codex
recommended `.link` admission, binding on committed progress and a
guarded numeric-`for` step-and-test root entry; Antigravity recommended
`.link` admission, dropping the `ld_fit` prototype and an O(1) frozen
credit fold, and judged the step entry unsound. Taken: admission,
`ld_fit` dropped, committed-progress binding, the fold; not the step
entry (item 8, "As built"). The review of the result found the runtime
sound (the progress rule against doc 56 R4, the fold's equivalence, no
committed path left to `loop_done_linked`, no second owner at `P`) and
asked for:

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | The inner `for` loop-done fixture encodes source pc 5 (`aux`), so it never exercises the numeric-`for` admission (Codex, P2) | Accepted: encoded at the inner `for_loop`, asserted `isNumericForLoopDoneGuard`, attaches at its post record; a non-`for` `loop_done` role keeps its refusal |
| 2 | The fold test has no region definition, so it cannot see a lost recovery; compare against per-window crediting (Codex P2, Antigravity minor) | Accepted: the per-window code kept as the test's reference, driven as `creditRegionWork` drives it, over ten cases; mutation-checked |
| 3 | The fold rationale says gates cannot change while frozen; the first recovery can clear them (Codex) | Accepted: code comment and item 8 reworded |
| 4 | Item 8 says the exit is anchored at `P`, the outcome `none`, and that the candidate path sets no `linked_trace`; it does when the candidate reaches its `.link` (Antigravity) | Accepted: reworded |
| 5 | Stale comment on `consumeCommittedExit` (link mode) (Antigravity, nit) | Accepted |
| 6 | No unit test for `isGlueAttachableLoopExit`'s `for_loop` arm, nor for an adapter from a built empty map (Antigravity, minor) | Accepted: both added, mutation-checked |
| 7 | The admission-dependent tests deferred from increment 1 and increment 2's own list are missing; `expectProgressBinds` skips the native leg (Codex, Antigravity, blocking) | Accepted: the "Tests, increment 2" bullet, the next unit; the behaviour lands first, as increment 1's did |

### Round 14 (2026-12-11, sibling roots at one header): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED

Reviewed b38a933, 8b220e1 and 35e7848 (the recorder keeps every root at
a header; the runtime runs and armed the root the live state fits). Both
found the recorder and the run pick sound (the insertion sort keeps
ties in cache order, its element 0 is `findLoopTrace`'s pick, O(8 ×
traces at the anchor), no allocation, no new nondeterministic input).

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | Glue still arms the most-hit root: `armGlueTerminalLink` and the glue burst's `.link_terminal` (`nextTraceExcluding`, which is not even filtered to `.loop` roots). A helper loop called in int, float, int phases: 1,021 native entries against 19 all-int (Codex, Antigravity, major) | Accepted: both take the root the glue's close validated (`link_root`); the repro is a test, 1,025 → 40 entries |
| 2 | The replay `.link` arm re-picks from live registers, so alternating int/float states re-arm one slot between siblings, each change dropping proofs and demoting promoted sets: doc 17 §B4.7's convergence hazard (Codex, major) | Accepted: ARM and RUN split as in D1′. The close records the root it validated (`TraceCode.link_root`, LuaJIT's `T->link`); every arm funnel takes it (`linkArmRoot`), the run pick stays fitting. An untyped stable arm was measured and rejected (twin program 91.2% native, 2,497 replay walks) |
| 3 | `exitSideRootServes` checks the fit of the most-hit root alone, missing a fitting sibling (Antigravity, major) | Accepted: the most-hit root that serves the exit and fits; `exitSideRoot` folded into it |
| 4 | The no-fit fallback and the lone-root shortcut enter a root the state does not fit; on tier 1a a committed root checks lazily, so its prefix runs. Return null, and check a lone committed root on tier 1a (Antigravity, major; Codex: not a wrong-result defect, but the code must not claim a fit) | First rejected on the claim that the tier-0 dispatcher's walk enters the same root untyped; the confirmation round showed it does not (it skips a candidate failing `matchesFingerprint`). Accepted: the run pick returns only a fitting root, and with none the burst ends chargeless at the header for the dispatcher (§6.15, "Sibling roots at one header") |
| 5 | The recorder skips peeled roots at back-edge closes; the run pick does not, so it can enter a peeled root from a back-edge `.link` and the arm refuses it (Antigravity, minor) | Pre-existing (`findLoopTrace` never filtered them). The arm now names the validated, non-peeled root; the run pick enters a peeled root only when the live state satisfies its entry contract, which keeps every guard |
| 6 | "Every link close asks `linkableInnerRoot`" is false: a `for_prep` close with no promotable root, and the peel rewind, link without a fit; the correction should say the twin could not finish recording (Codex, minor) | Accepted: the Done bullet names the back-edge policy and the two speculative closes (which record no root); the correction reworded |
| 7 | Tests: `collectInnerRoots` ties and cap, `peelContract` with a fitting sibling, the arm under alternating states and after its root retires; `expectProgressBinds` should inspect the armed child, not count traces at `P` (Codex, Antigravity, minor) | Accepted, all added |
| 8 | The Done bullet omits 35e7848, points at "the program below" that is not there, and its native figure needs its baseline (Antigravity, nit) | Accepted |

Confirmation round (2026-12-11, fixes 1–8 and the contract amendment's
first draft): both reviewers approve fixes 1–8 as landed (997f8cc,
8bdb6fe) and request changes to the amendment.

| # | Finding | Disposition |
|---|---|---|
| 9 | Glue has no typed sibling selection: `hasMatchingGlueForPops` blocks a float twin from recording, `findMatchingGlueTrace` and `selectRunnableGlue` pick untyped, the exit-side glue dispatch binds before its fingerprint check; natively a type miss goes to `prologue_fail`, not `glue_caller_next`, and the type checks run after `emitInlineGlueEnter` shifts `rdi`/`rsi` (Codex, Antigravity, blocker) | Accepted: amendment parts 3 and 4 |
| 10 | Tier 1a checks a guard at the close after the body: `driveChain`'s IR paths and call B never check `matchesFingerprint`, so a committed continuation would report `committed_progress` and bind wrongly (Codex, blocker) | Accepted: part 2 |
| 11 | Dedup by ref presence lets a weaker guard suppress a stronger one; `.table` needs `GUARD_TABLE_ALLOW_META`; `.number` lowers to `guard_number`, which native does not compile; `guard_table`/`guard_string` are not in `guarded_refs`; a compare does not prove a value pin (Codex, Antigravity, major) | Accepted: part 1's implication rules and concrete lowering |
| 12 | Guard the actual source ref; a polymorphic load is computed, not an entry load, and needs a body guard; a peel's pending close transfers from post-body refs; callee-window refs are seeded `.def`; seeded slot loads leave `entry_guards`, and finalize's filter should use the rebased window (Codex, Antigravity, major) | Accepted: part 1 |
| 13 | All seven validated close sites, not only the back edge; the speculative closes transfer nothing (Codex, minor) | Accepted: part 1 |
| 14 | Tests: RUN ≠ ARM at call A, the chargeless no-fit burst result, wide-contract cost (Codex, Antigravity, minor) | The no-fit burst test landed in 8bdb6fe; the rest are in the amendment's test list and budget |

Second pass (the amendment's second draft): both CHANGES REQUESTED.

| # | Finding | Disposition |
|---|---|---|
| 15 | Moving the hoisted tag loop does not move the whole contract: `.table` and `.string` share `TAG_HEAP` and are told apart only by the later header checks; `entryPin` omits carried pins (Codex, Antigravity, major) | Accepted: part 4 checks each unseeded `EntryGuard`'s full predicate before the shift |
| 16 | Type checks after the shape walls let a sibling's silence decline shadow a fitting sibling (Antigravity, minor) | Accepted: the contract checks follow the caller-pin walk, before the shape walls |
| 17 | Typed lookup reads slots before adjacency and capacity are checked; five lookup sites, not one; `GlueArmCtx` has no slab (Codex, Antigravity, major) | Accepted: part 3's per-candidate validity and site list |
| 18 | `tryRunGlueTier1a` selects before flushing the loop's final iteration, so a fingerprint would read stale slots (Antigravity, blocker) | Accepted: select, flush, then fit (part 3) |
| 19 | Seeded inputs can differ between siblings, so "every sibling would refuse alike" is false (Codex, major) | Accepted as a correction; the gap is pre-existing and shared by every seeded trace, so it is named as not covered and carried in TODO.md rather than widened into this amendment |
| 20 | Part 5: fit is not ranking, and "the only root" is unsound after a retirement or for a speculative link (Codex, Antigravity, major) | Accepted: the exact-id rule |
| 21 | `driveChain` ends a numeric-`for` loop-done walk at its first refusal (Antigravity, major) | Accepted: a pre-body refusal continues the walk under every materialization; one flush per walk (part 2) |
| 22 | Native cannot compile a body type guard on an unproven value, so "a body guard at the close" for a computed ref would bail the whole trace (Antigravity, minor) | Accepted: a computed ref is proven by its static type or the close does not link (part 1) |
| 23 | The flag is `GUARD_TABLE_ANY_META`; `recCall` forwards the argument's ref, which need not be a `slot_load` (Codex, Antigravity, nit) | Accepted |
| 24 | "O(contract) with no allocation" overstated; IR refusal must check after materialization and seeding (Codex, minor) | Accepted: parts 1 and 2 |
| 25 | Tests: call-A RUN ≠ ARM, wide contracts, a computed-value test that actually discriminates, both tier-1a refusal sites, findings 18 and 21 (Codex, Antigravity, minor) | Accepted: the test list and budget |

Third pass (the third draft): both CHANGES REQUESTED; Codex found no
further issue in parts 4 and 5, Antigravity checked them sound.

| # | Finding | Disposition |
|---|---|---|
| 26 | A loop-done walk that flushed and then exhausts its candidates returns `null`, and its caller replays the header over post-loop registers; an eager flush would also flush with no eligible candidate (Codex, Antigravity, blocker) | Accepted: lazy once-per-walk flush and a post-loop result (part 2) |
| 27 | Post-flush fitting must reconsider every sibling, not the pre-selected winner (Codex, major) | Accepted (part 3) |
| 28 | Unflushed `.deopt` loop-done sites call `maybeArmGlueHere` before the flush, so a typed admission would read the header's values; `tryRunGlueTier1a` needs `mode` to start a recording it arms (Antigravity, major) | Accepted: admission there is untyped, the split is admitted after the flush; `mode` added (part 3) |
| 29 | "Ends the way a close with no fitting root ends" is not one outcome: sites unroll, abort or emit a speculative link; guards must not be emitted before the refusal is known (Codex, Antigravity, major) | Accepted: classify then emit, per-site outcomes named (part 1) |
| 30 | A value pin over a computed boolean is expressible as a body guard (Codex, minor); `.nil` missing from the implications (Antigravity, nit) | Accepted (part 1) |
| 31 | `noteGluePrologueDecline` would attribute a contract miss to `blackout` (Antigravity, minor) | Accepted (part 4) |

Fourth pass: Codex APPROVED (one nit: the `.number` lowering does
narrow, soundly; reworded). Antigravity CHANGES REQUESTED:

| # | Finding | Disposition |
|---|---|---|
| 32 | The unflushed `.deopt` sites also run the typed lookup (`findMatchingGlueTrace` in `maybeArmGlueAfterDispatcherBurst` and `armGlueAfterLoopDone`), so a stale header type misses an existing fitting glue and leaves the exit unarmed (major) | Accepted: lookup and admission there are both untyped; the arm is the stable pick and the native chain splits by type (part 3) |
| 33 | `noteGluePrologueDecline` checks `blocked` before the caller-pin walk, unlike the native wall (minor) | Accepted: reordered to the native order (part 4) |

Fifth pass: Antigravity APPROVED (rows 32–33 resolved, nothing new).
The amendment is approved by both.

### Round 15 (2026-12-11, §6.15 part 1b): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED; second pass both APPROVE

Part 1b removes the second copy of the root's checks that part 1 left
on a native `.link` hop. The approach is doc 67 P1 and P2, narrowed to
tag and pin facts and extended to seeded children. Bart's question
(narrow fix now, unpark doc 67, or parts 2–5 first) went unanswered,
and the narrow fix was taken as the default. Both reviewers found the
reordered prologue sound before the park and the seed, found no
missed consumer of a slot's target, and agreed that dropping the
`entryGuardHoisted` facts from `E` is necessary.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | Moving the checks ahead of the seed changes refusal priority: a double failure ends `prologue_fail`, not a seed decline, and the two route differently (Codex, major) | Adopted deliberately, with the reasoning in item 3. Seed-first priority would need a second seed copy or a per-entry flag. Tests cover simultaneous failures, direct and fused. Antigravity checked every consumer in the second pass and found the change sound |
| 2 | The identical-republication shortcut must compare the derived target, not only child and kind: a child recompiled under the same `*Trace` gets new stubs and maybe no tables (Antigravity, major) | Accepted: `linkTarget` with null as a mismatch; a changed relation re-runs `proves` and falls back to checked (item 5) |
| 3 | The selection test contradicted `R(c)`: an unproven seeded slot must still arm proven (Codex, Antigravity, major/minor) | Accepted |
| 4 | Self-framed seeded test pages leave `anchor` undefined (Antigravity, minor) | Accepted: `nregs` only on the production path (item 2) |
| 5 | The tables are built after `lower`, so "a page without tables keeps today's order" is unbuildable; `R` must count in the budget; `dbgProvenMiss` still reports "child seeds" (Antigravity, minor) | Accepted: the order is unconditional on non-glue pages; budget and probe updated |
| 6 | Tests: capacity overflow, a heap-structure failure on a proven entry, step/nov facts leaving `E`, identical `.sibling_handoff` latch, a recompiled child, excluded kinds (Codex, Antigravity, minor) | Accepted: the test list |
| 7 | `proves` is a binary search, not a merge (Codex, minor) | Accepted: the cost line |
| 8 | One skippable-slot predicate for `lower` and `factbuild` (Antigravity, nit) | Accepted: `boundary.entrySkippable` |
| 9 | "Leaves the slab untouched" is too strong; another walk candidate may fit (Codex, Antigravity, minor/nit) | Accepted: reworded |

### Round 16 (2026-12-11, §6.15 part 4 as built): Codex CHANGES REQUESTED, Antigravity CHANGES REQUESTED; second pass both APPROVE

Both reviewed commit fa28ee7. Both found the wall's order, the
contract check on the unshifted window and the prologue's skips sound.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | `noteGluePrologueDecline` reads `ledger_len != 0` after the decline appended its own row, so every silent decline counts as motion held and the sibling search never runs (Codex, Antigravity, major) | Accepted: the wall stamps `glue_motion_held` (part 4 "Correction") |
| 2 | The recomputed `glueMotionPerm` can differ from the `glue_ok` the episode latched; the doc should say the remainder and the pin run after the contract read the state (Codex, major) | Accepted: same flag; the correction says so |
| 3 | Finalize's dedupe is quadratic in the entry guards (Codex, minor) | Accepted: a per-slot bitmask |
| 4 | The `frame_ctl` check on `reg_top_pending` / `final_cut` cannot fire (Antigravity, low) | Accepted: removed |
| 5 | Tests: a rowless silent contract miss must reach its sibling; a held decline must not search (Codex, Antigravity) | Accepted: both added and mutation-checked. The pending-row form of the held decline is still untested (TODO.md) |
| 6 | Second pass: "a sibling with the same pops gets the same verdict" holds only for the universal part (Codex, minor) | Accepted: reworded as policy |

### Round 17 (2026-12-11, §6.15 part 5 as built): Codex CHANGES REQUESTED, then APPROVE (ebe760e); Antigravity unavailable

Antigravity's quota was exhausted (resets in about 38 hours), so this
round has one reviewer; its review is owed. Codex reviewed 2b6829a in a
fresh thread and found the recorded-root pick sound: every path to call
A's non-fused branch carries the owner of the `.link` terminal the
state just left, with its entry checks run or proven; all seven
recorder sites set `link_root` after a successful transfer; `.link`
traces bypass `tropt` and finalize's dedupe keeps the IR guards.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | The three in-burst `.run_inner_from` arms replace `current_link` without refreshing `snt`; after a `C1 → I → C2` span and a scalar loop-done, call B runs `C1`'s page and the replay panics on the seed check. Present before this commit (Codex, high) | Accepted: call B resolves the page from the current driver, the one place it is entered. A Safe-build witness found no program in the corpus that reaches it, so there is no regression test (TODO.md) |
| 2 | The tests pin the pick, not the handoff: add the native handover regression, a recorder-made link refusing a mismatching input on both tiers, and a hotter incompatible sibling under the fallback (Codex, medium) | Partly accepted: the hotter float sibling is added. The refusal before the body is parts 1b's and 2's tests. The handover regression is finding 1's open test |
| 3 | Trace ids are a `u32` with no exhaustion check (Codex, low) | Accepted: `TraceRegistry.allocate` refuses with `error.OutOfMemory` once the counter reaches its maximum, so an id is never reused (aborted recordings consume ids without growing the id index, so the index does not bound them). Tested in `trace_registry.zig` |

### Round 18 (2026-12-11, found writing increment 2's test list): Codex CHANGES REQUESTED three times, then APPROVE (d35ff2b); Antigravity unavailable

Two of the list's tests could not pass on the tree as it stood. Both
gaps are in machinery older than this doc that committed exits now lean
on, so they are deviations from docs 52 and 56 as written.

| # | Finding | Disposition |
|---|---|---|
| A | Doc 52's recurrence funnel (`tryRecurrencePromotion`) took a burst as evidence only when it ended in a `.deopt` row with reason `.normal`. A committed burst ends in a `.committed` row, whose reason is the exit's own, so a nest whose inner loop-done is committed never went silent | Fixed (42447b5): a `.committed` terminal with outcome `.normal` is a natural end. `bench/loop_nest_seq.lua` 447.9M → 344.0M instructions (entry replay: 345.9M); board geomean +0.061%, exit_pressure +0.30% the largest row |
| B | A wanted exit's recording request was refused while the record gate barred its resume pc. A root recording that aborts at an inner `for_prep` strikes that header, and the cooldown counts tier-0 back-edges, which stop under native code: the exit spent its `tryside` attempts on refusals and gave up for good | Fixed (61d981b): exit-side requests answer to the dispatch gate only, and an exit-side recording's abort strikes no gate (LuaJIT: `trace_abort` penalizes `J->parent == 0` only). The second half was found by phase Q's link-peel test: with the strikes left in, four back-to-back aborts barred the routes that take an exit over after it gives up. records_script −20.44%, globals_script +1.23%, geomean −0.327% |
| C | Recurrence evidence needs every non-final row to be a region member, so a burst that carries on past the region through other traces never qualifies. Whether a nest goes silent depends on its streak of four completing before the outer continuation binds | Open, TODO.md. Doc 52 behaviour in both modes |
| D | A continuation whose first instruction is a `set_index` on a table still growing aborts at IR length 0 (`f3` in phase Q's test, `reap:10` in globals_script). With B each such exit now spends its four attempts back to back before the older routes take it over | Open, TODO.md: globals_script's +1.23% |

The glue test "a decline at the motion permission runs no sibling
search" relied on gap B to keep an exit unserved; it now sets
`tryside = 1` to get one.

Antigravity's quota is still exhausted (about 36 hours to its reset),
so its review of this round and of round 17 is owed. Codex found A
sound (a short normal `.committed` row only marks where the observed
prefix ended; promotion still checks every prefix edge and revalidates
before publishing) and B's other paths bounded.

| # | Finding (reviewer) | Disposition |
|---|---|---|
| 1 | An indirect firing of an own-record exit whose adapter is published spends no attempt, yet its resume action can request a recording. With the gate strike gone, a recording that aborts there is retried on every visit, without bound (Codex, high) | Accepted: `requestExitSideRecording` charges the request itself when nothing else charged the firing, at most `tryside` of them, counted with the exit's direct attempts; the next gives the exit up. An indirect firing that requests nothing still never strikes. Test: "an indirect firing's recording requests are bounded by the exit's attempts". No board row moves |
| 2 | Second pass: an entry-replay exit gives up on its hot count, which saturates below `hotexit + tryside` for a large `hotexit` and is latched done by a child recorded at another pc; its direct firings then request recordings without bound (Codex, high) | Accepted: the request budget covers every firing that did not spend an attempt, own-record or not. Test: "an entry-replay exit's recording requests are bounded by its attempts, not its hot count". No board row moves |
| 3 | Third pass: a direct firing of an own-record exit whose hot count a child at another pc latched done returns from its receipt before the exit side, spends nothing, and is still taken as charged (Codex, high) | Accepted, and the approach of findings 1 and 2 dropped: inferring whether a firing was charged elsewhere missed a route three times. Each exit now counts the recordings it requested (`ExitSideBudget.requests`, beside its attempts) and gives up at `tryside` of them, whatever the firings were charged. Test: "a latched own-record exit's direct firings request a bounded number of recordings". No board row moves |

### Rounds 17 and 18, second review (2026-12-12): Claude APPROVE on both

Bart's decision (2026-12-12): Antigravity is out of quota, so Codex and
a Claude reviewer (a fresh agent, given the commits and not the
conclusions) carry the review rounds from here. The Claude reviewer
read 2b6829a, ebe760e and round 18's five commits, ran the test filters
and six scratch programs in seven modes each, and approved both rounds.
Checked and found sound: the recorded root cannot be stale (the id
index is nulled on every retire path, ids never repeat, committed IR is
immutable and a page is compiled once); every route into call A
carries the link the state just left; the call-B fix covers all three
`.run_inner_from` arms; a `.committed` row is always final with a
normal outcome, and the recurrence route is what promotes the nest
(seen under `-Djit-debug`); `requests` is reset only on a transition
out of `.wanted`, new wanted periods need a commit at the resume pc or
a retirement, and nothing in the bound reads a clock, an address or a
hash order.

| # | Finding (Claude, all low) | Disposition |
|---|---|---|
| 17.1 | The call-B fix has no regression test | Known: round 17 finding 1, TODO.md |
| 17.2 | The part 5 chain test runs tier 1a only; the native hop top is pinned by the Safe-build assert alone | Open, TODO.md |
| 17.3 | The run pick now ignores hit counts: with two fitting roots at a header the hop stays on the recorded one even when the sibling is hotter. Unstated | Accepted as stated here: it is the point of part 5 (the close validated that root; the arm names it), and a state that fits both is served correctly by either |
| 17.4 | `snt_in` is dead on the native tier since call B resolves its own page | Open, TODO.md (a ten-call-site cleanup of the burst core) |
| 18.1 | The abort bound is per exit, not per resume pc: three exits resuming at one pc spent four doomed recordings each, and the older routes struck the record gate six more times, 18 aborts where the shared gate capped it near six | Accepted as the cost of the rule, which is LuaJIT's shape (`tryside` per snapshot). The aborts in the reviewer's program are the rootless `for_prep` gap already in TODO.md; the count is recorded there |
| 18.2 | A request `maybeArmExitSide` refuses neither counts nor gives up: an exit whose resume pc is full of traces that do not fit stays `.wanted` and asks on every firing | First fixed by counting a lasting refusal (231bb8d), then reverted on Codex's review of that change (next section, finding A): a refused request spends nothing. The exit stays `.wanted`, which costs one refused request per firing and keeps it eligible for a cached child that fits later and for the first request after the blocker clears. Test: "a refused recording request spends nothing, and the exit records once the blocker clears" |
| 18.3 | Stale comment in the `needs_precise` block (it promises a gate strike an exit-side recording no longer takes); `commit_failure` still strikes the record gate for one | Comment fixed. The `commit_failure` strike stays, with its reason written down: a failed commit says the pc takes no trace now, which the glue and continuation routes there should hear |
| 18.4 | The three "requests bounded" tests call `requestExitSideRecording` directly, so reverting the one production call site to `maybeArmExitSide` passes them; no test drives a real aborting recording | `maybeArmExitSide` is now private to `trace_link.zig`: the bounded request is the only way to ask, enforced by the compiler. Added "an exit fired only inside bursts whose recordings always abort gives up after tryside of them", a real `host_barrier` abort; it is not mutation-sensitive (that exit's firings are charged as attempts too) and says so |

LuaJIT differences the reviewer asked to have stated: a give-up there
is final (a stub is patched in), here a commit at the resume pc or a
retirement revives the exit with a fresh budget; and after a give-up
the gate-governed routes here still try the same pc, a second phase
LuaJIT does not have.

### Round 13, the test list (2026-12-12): Codex and Claude, both CHANGES REQUESTED

Both reviewers got the test list as committed in 231bb8d; Codex also
got the refusal-counting change of 18.2 (A below). They agreed on every
finding either raised; no trade-off was left to break a tie on except
A, where the second reviewer (Claude, 18.2) had asked for the change
Codex rejected. Codex is right: giving up is only sound where something
revives the exit, and nothing does for a refusal's causes.

| # | Finding | Disposition |
|---|---|---|
| A (Codex, High) | Counting refused requests gives up exits nothing revives: a dispatch gate's cooldown spends the budget while the exit could never record; a slot freeing at `P` (a retirement of a trace that never served this exit) wakes no given-up exit; a cached child that starts to fit later is never offered | Accepted, reverted. `maybeArmExitSide` returns a bool again and a refusal spends nothing. The test asserts both refusal kinds leave `requests == 0` and `.wanted`, and that the next request after the blocker clears arms |
| 1 (both, High) | The numeric-`for` state test asserts only `expectCommittedFired`: nothing shows a loop-done or a loop-again exit of each step shape restored, adapted and was served | Fixed. Four tests, one per shape (ascending and descending integer, ascending and descending float), each two runs: one trip then several (the continuation's loop-again exit) and several throughout (its loop-done exit). Each asserts the exit is attached with a `.link` child at its resume pc on every executing leg, and on native that this exit restored generically, has an adapter on the same record and its own slot is armed into that child (`expectExitRestoredThenArmed`). One program cannot hold both exits of one loop: the continuation records one polarity and the other is its exit. The five-shape output test stays |
| 2 (both, High) | The raw-header root test reads counters bumped before the directive is consumed: nothing shows the root ran | Fixed. `RootEntryWitness` (Safe builds): the directive's consumer opens a window, the first dispatcher entry inside the back-edge epilogue it tail-calls answers it, the epilogue's return closes it. The test asserts every directive ran the root (491 of 491 on tier 1a, 1 of 1 on native), the bound entry is the header, and on native the exit's slot is armed into the root. Mutation: dropping the directive fails it ("expected 491, found 0") |
| 3 (both, High) | The revival half drives `reviveExitSideAt` by hand after the root exists; no test gives an exit up before a real root commit | Fixed. "an own-record exit that gave up before the root behind its marker commits is revived by that commit and binds the root": a test native gives the exit up at trip 4040 (it fails if the root already exists), the program runs on, and the exit must end revived, bound to the root's header and, on native, armed into it. Mutation: skipping the commit-time `reviveExitSideAt` fails it |
| 4 (both, High) | The chain-consumer test accepts any origin on any leg | Fixed. Per leg: tier 1a enters by `.chain` (34) and never `.span`; native enters by `.span` (1) and never `.chain`; both go on by `.routed`; `direct` and `glue` are 0; one exit wanted, bound, none given up; the origins sum to the routes. On native the `.chain` origin is reachable only before the loop-done arm exists or when arming is unsafe; no test reaches it there (TODO.md) |
| 5 (both, Medium) | Arm checks match parent and child but not the slot; the loop-again parent is not required to be a continuation | Fixed in `expectLoopAgainExitServed`, `expectContinuationLoopDoneServed` and the full-anchor test: arms are keyed to `slot_index`, the loop-again parent must end in `.link`, both full-anchor exits must be bound to the one child's entry and armed into it |
| 6 (Claude, Medium) | Phase 4's two loop-done tests accept any child kind | Fixed: the continuation test counts only arms into a non-glue `.link` trace, the glue test only arms into glue |
| 7 (both, Medium) | The aborting-recordings test is named for burst-only firings, which it does not have, and does not show the gate untouched | Renamed ("an exit whose every recording aborts gives up within tryside of them, and no abort strikes a gate"); it now asserts no record-gate entry at the given-up exit's resume pc |
| 8 (Codex, Medium) | The ledger-cap test infers the cap from a fusion count | Fixed: a Safe-build count of full ledgers with a `.yielded` terminal (`SafeWitnesses.ledger_cap_yields`) must be nonzero |
| 9 (both, Medium/Low) | Not covered: the `tryside`-th attempt charged across the real transition; the GC mask after a prologue or seed decline; per-consumer `.exit_side` accounting deltas; a promoted set's edge firing counts; the first restore after a child's retirement; `native_link_follow_count` also counts dispatcher follows | Open, TODO.md. None is a route the list names; each needs its own instrumentation |

The witnesses live in `TraceState.witness`, a plain field in every
build that only a Safe build writes. Declaring it `void` without
runtime safety made the compiler reorder the struct; as a plain field
it still moved `fast_block` 4 KiB further into `TraceState`, in both
layouts (`offsets_x64.inc`).
Board against board-r19.tsv: no trace row's instruction count moved
(geomean −0.082%, all of it `proc_pipe`).

Found on the way, not doc 89's: a numeric `for` whose index is a float
and whose limit is an integer never compiles natively (TODO.md).

### Round 13, the test list, second pass (2026-12-12): Codex and Claude, both CHANGES REQUESTED

Both got 1a86d75. Codex raised three Highs, Claude three Mediums and no
High; they overlap on every High. No tie to break. Rows 2, 4 and 9 of
the table above are corrected here rather than rewritten.

| # | Finding | Disposition |
|---|---|---|
| 1 (Codex High, Claude Medium) | The per-shape tests take any attached exit of the right polarity: nothing ties it to the loop whose shape the test names, and "restored generically" is not shown for that exit | Fixed. The exit must resume at the middle loop's header (loop again) or just past its back edge (loop done), found from the bytecode (`middleLoopHeader`), and its own generic restores are counted from the page's restore descriptor (`genericRestores`: 10 of about 1000 firings, the rest took the adapter). Declined: comparing the control slots at `P` for loop-done; they are dead at the post-loop pc, so no restore writes them and the output is the only state there is |
| 2 (Codex High, Claude Low) | The witness counted an attempted entry at two call sites, not a run of the root; a declined entry passed | Fixed. `RootEntryWitness.enter` only names the candidate (a `.loop` root at the directive's header, at the one full entry site); `receipt`, called from `accountTraceRun`, credits `ran` when that trace completes at least one lap, and closes the window. Row 2's "first dispatcher entry" no longer describes it. Still open: a root preferred over an *available* continuation at the header (no `.link` trace exists at that pc in the test; TODO.md) |
| 3 (Codex High, Claude Medium) | Native `.chain` is never reached, so `resumeChainCommitted`'s native half is untested; row 4 said so and left it | Fixed. The mixed-chain program runs again natively inside an observation window (`setRecordSafepointLines(true)`), where nothing arms and the dispatcher's `driveChain` carries every hop: `.chain` > 0 (34), `.span` 0, no armed link. Mutation: dropping the route in `resumeChainCommitted` fails it |
| 4 (Codex Medium, Claude Medium) | The refused-request test covers a recording in flight and a full pc, not a dispatch gate | Fixed: a third leg gates the resume pc (`record_abort`), asks 2 × `tryside` times (`requests` stays 0, the exit `.wanted`), moves the tick to the gate's `retry_at`, and the next request arms. The doc comment of `requestExitSideRecording` no longer claims a freed slot revives a given-up exit in general (only `reviveExitsServedByDoomed` does) |
| 5 (Codex Medium) | Row 9 called the uncovered items "not a route the list names"; the list (§6.15 "Tests", accounting and failure paths) does name them | Accepted; row 9's sentence is wrong. Built since: the `tryside`-th attempt ("the tryside-th attempt charges local + 1 on the direct consumer / the ledger consumer, and the given-up exit §6.7's way after"; mutation: charging `local` in `replayLedger`'s `.exit_side` arm fails the ledger one), and the restore after a retirement ("retiring a committed parent's bound continuation revives the exit, which restores generically until it binds a new one": at least `hotexit` generic restores of that exit after the batch). Not built: the collector mask after a child's decline. An allocating child fails its `guard_gc` on every gc-stress entry and gives the exit up before any refusal, and without gc-stress no collection lands at `P`; the existing refusal test's comment no longer claims the mask. Per-consumer deltas, promoted-edge firing counts and native-versus-dispatcher link follows stay open (TODO.md) |
| 6 (Claude Low) | `installGiveUp` could pick a wanted exit; the revival test accepted any number of revivals; stale comments | Fixed: only an `.attached` exit is given up, exactly one revival and no new trace at `P` are asserted, comments corrected |
| 7 (Claude Low) | A request that arms and is dropped at the recorder's last gate check still spends one of `tryside` requests | Open, TODO.md. Bounded, strands nothing |

The first accounting test mirrors two private consumers
(`Vm.consumeExitSide`, `consumeExitSideTerminal`): it sends their
receipts in their order. Only the ledger row itself runs the real
consumer (TODO.md). (Replaced in the third pass, below.)

### Round 13, the test list, third pass (2026-12-12): Codex and Claude, both CHANGES REQUESTED

Both got cdda388. Codex: one High, four Mediums. Claude: no High, three
Mediums, four Lows. Two findings needed a tiebreak (4 and 7 below).

| # | Finding | Disposition |
|---|---|---|
| 1 (Codex High, Claude Low) | `RootEntryWitness` read `accountTraceRun`, whose count carries forward credit (`completed + 1` on an `.exit_side` or forward `.committed` row, 1 for a zero-lap loop-done link), so a root that closed no lap could count; a lap-less receipt closed the window before the walk's next candidate; the candidate could outlive a declined entry | Fixed. One hook, at the dispatcher's entry site, fed from the execution's own result (`Vm.ownLaps`): tier 1a's `completed`, or the first ledger row of a native entry (the entered trace's first exit, 0 for a refused prologue). A loop root at the header with at least one lap answers the window; anything else leaves it open. No candidate is remembered, and no receipt is read. The seed-decline rerun reports again. The test still reads 491 of 491 and 1 of 1 |
| 2 (Codex Medium) | The per-shape tests infer that the adapter ran: few generic restores and a VM-wide hop count pass if the parent stops running after warm-up | Fixed. `EdgeFusionWitness` (Safe builds; no storage in a release build) counts native fusions per edge where the VM-wide counters are bumped. The loop-again exit fused 989 times beside its 10 generic restores (1000 firings), the loop-done exit 887 beside 10 (900); the tests ask for 900 and 800. Both also assert the exit's source pc is the middle loop's back edge. Codex agreed with leaving loop-done's dead control slots out; the list's wording now says "state live at `P`" |
| 3 (both, Medium) | The direct `tryside` test supplied `local + 1` itself, so `Vm.consumeExitSide` could change and leave it green; a hit threshold accepts an overcharge | Fixed. The receipt halves moved to `TraceState.exitSideDirectReceipt` (takes the run's whole laps, returns the charge) and `exitSideTerminalReceipt`; `Vm.consumeExitSide` and `consumeExitSideTerminal` call them, and so does the test. Each `local` runs twice: a hit at threshold `local + 1`, none at `local + 2` |
| 4 (Codex Medium, Claude Medium) | The collector mask after a refusal is promised by the list and was left open; an allocating child is not the only construction | Fixed: "a collection at P right after a bound child's refusal scans a coherent frame". Two tables are swapped every trip, so the parent's page carries heap references and its exit record writes them home; under gc-stress every dispatch collects, and a collect probe counts the collection at the first safepoint after the refusal's disarm (1 on the gc-stress native leg). The refusal arm then reads through the swapped table |
| 5 (Codex Medium, Claude Low) | "A root is preferred over a continuation" is shown only where no continuation exists | Tiebreak: open, with the list annotated. The marker case is shown (the retarget test binds a continuation, then the root commits and takes the exit). At a raw header I found no program that caches a fitting continuation beside a fitting root: in the test the exit is a continuation's loop-again exit of a loop whose root already exists, so the root serves it from its first routed firing and nothing is ever recorded at the header. Claude accepts it open if the list says so; Codex wanted it built and gave no construction. TODO.md |
| 6 (Claude Medium) | The seed-decline half of the failure path is hand-made ledger rows; no child declines a seed natively after the jump | Open, list annotated, TODO.md |
| 7 (Codex Medium) | Remaining gaps: `.committed` against `.exit_side` charges on the named consumers; the full-anchor test's second exit reached indirectly; a receipt tying a promoted edge to its firings; a native `.link` fusion told from a dispatcher follow | Partly fixed. The promoted own-record edge's own fusion count is asserted in the silent-cycle test (2231 of 2250 firings; 2000 asked), and the fusion-attribution test sums `EdgeFusionWitness` per armed edge: exit-side and `.link` fusions both nonzero, dispatcher follows not counted. Selection charges are pinned on the three `.committed` consumers (a hit at threshold `local + 1`) and the two `.exit_side` ones (also none at `local + 2`); region work and barren state are not compared directly, and the full-anchor second exit is not fired indirectly (TODO.md). Tiebreak: Codex itself rates the arm-then-cancel request, the abort site and the yielded row's kind as follow-ups |
| 8 (Claude Low) | The dispatch-gate leg never asked again after the cooldown | Fixed: the first request after `retry_at` arms and is the first one counted; the full-anchor leg then refuses without spending and the next request is the second |
| 9 (Claude Low) | The native `.chain` leg infers its tier | Kept: `native_entries > 0` with no armed link and `.span == 0` leaves `resumeChainCommitted`'s native half as the only source of `.chain` there (Codex verified the call site) |

Layout: the witnesses' Safe-build storage grew (`offsets_x64.inc`, the
runtime-safety block); the release block is back at its values from
before the round (the fusion table is `void` there and the root witness
lost its candidate pointer). (Fourth pass, correction: back at
1a86d75's values, the first pass of this review, with
`TRACE_FAST_BLOCK` at 11500; before the round it was 7372.)

### Round 13, the test list, fourth pass (2026-12-12): Codex and Claude, both CHANGES REQUESTED

Both got 3901f78. Codex: one High, three Mediums. Claude: no High, two
Mediums, five Lows. No finding needed a tiebreak; where they disagreed
(the seed decline) the stricter reading was built.

| # | Finding | Disposition |
|---|---|---|
| 1 (Codex High, Claude Low) | `Vm.ownLaps` over-credits behind a silent prefix: the first ledger row's `cum`, and `completed` with no ledger, include the set's cumulative count (`silent_cum`) | Fixed. A result with a silent prefix credits nothing: the root's share of a set's laps is not recoverable, so the witness may under-count and never over-counts (TODO.md, low) |
| 2 (Codex Medium, Claude Low) | The refusal test's collect probe took any move of `exit_side_disarms` (an attached-miss give-up moves it too) and never looked at the collecting frame | Fixed. The probe tracks every armed own-record exit at each collection; on a disarm with no miss give-up it finds the one that came down and requires the top frame to be innermost at that exit's `P`, with a heap value in a slot its record writes. Any other collection after a refusal fails the test. Building it showed why the pin matters: two exits are armed in that program, at pcs 39 and 30, and the refused one is 30 |
| 3 (Codex Medium, Claude Medium) | Region work, qualifying rows and barren state of `.committed` against `.exit_side` were equal only by being untouched: no fixture had a live region | Fixed: "a live region reads a forward committed firing and the exit-side firing alike on every consumer". A live activation of a region that owns the real exit (`ForwardTwin`'s setup on the VM's trace); each consumer fires both row kinds from one saved accumulator with a barren run of 2, at `local` 0 and 2, before and after qualifying; accumulators and flush counts must be equal and the barren run must end. The glue burst's `.exit_side` arm moved to `TraceState.consumeGlueExitSideRow` so the test runs it. Mutation-checked: charging the region `local` on the direct receipt or on the glue row fails it |
| 4 (Codex Medium) | The full-anchor test's second exit is shown bound and armed, never fired indirectly | Fixed with Codex's construction: an inner loop ahead of the conditional puts both exits on a `.link` continuation (asserted), still one trace at the shared `P` under the one-trace cap, a chain bind, no give-up, and each slot's own fusion count nonzero. The original program keeps its leg, with the per-slot fusion counts added |
| 5 (Claude Medium; Codex accepted it open) | No continuation declines a seed natively after the jump | Built, with Claude's program: the continuation reads `t.v` through a seeded shape and `t.w = 5` drifts it under the armed exit. Hash declines counted, a Safe-build witness that the decline came behind the `.exit_side` row (`exit_side_seed_declines`), no disarm, no give-up, the exit still armed into the seeded child. The run also confirmed Claude's side observation: after the drift every firing declines for the rest of the run and nothing re-records (TODO.md, "An exit stays armed into a continuation whose seed declines forever") |
| 6 (Claude Low) | `firedForward` accepts an overcharge on the `.committed` consumers | Fixed: the forward firings also count nothing at threshold `local + 2` |
| 7 (Claude Low) | The silent-cycle test never shows the promoted set held the own-record edge | Fixed, differently: the set is demoted when the loop ends, so membership cannot be read after the run. `SafeWitnesses.silent_fusions` counts the fusions a set's summaries reported, per edge; the test asks for a nonzero count on the own-record edge |
| 8 (Claude Low) | Wording: the layout note above; a stale comment on `TraceState.witness`; the route `Vm.consumeExitSide` passes is unpinned | The two wordings corrected; the route is in TODO.md's low list |

Both reviewers accept the raw-header root preference as open with the
list annotated.

Layout: the Safe-build block of `offsets_x64.inc` moved again (the
second fusion table and one count); the release block is unchanged.
Board against the third pass (board-r23.tsv vs board-r22.tsv): no trace
row moved (proc_pipe +2.85%, a process-spawning row).

### Round 13, the test list, fifth pass (2026-12-12): Codex and Claude, both CHANGES REQUESTED

Both got 8195b33. Codex: three Mediums, one Low. Claude: one Medium,
four Lows. Both confirm the fourth pass's High (the witness behind a
silent prefix), the full-anchor continuation leg, the native seed
decline, the silent-fusion witness and the release behaviour of the
production changes. No tiebreak was needed.

| # | Finding | Disposition |
|---|---|---|
| 1 (both, Medium) | The glue burst's `.exit_side` selection charge is pinned nowhere: the live region consumes every receipt, so the region test never reaches the legacy half. Claude changed `consumeGlueExitSideRow` to charge `local` and the whole suite passed | Fixed: "the glue burst charges an exit-side row local + 1 for selection" (no region receipt; a hit at threshold `local + 1`, none at `local + 2`). The same mutation now fails it |
| 2 (Codex Medium) | The region test's cases shared one accumulator, so the glue consumer started already qualified, and nothing asserted the work delta or the qualifying boundary | Fixed. Each consumer, `local` and start gets its own accumulator: far from a window, one `local + 1` charge short of the first window (a charge of `local` would not qualify it), and already qualified. Asserted: both row kinds equal, the traversal delta is `local + 1`, the barren run ends, the activation qualifies exactly in the boundary and qualified cases |
| 3 (Codex Medium) | The refusal's collection could scan the whole frame and pass; the probe took the first arm that disappeared and never checked the frame's proto | Fixed. At that collection the probe fills the keep-set (`Vm.fillKeep`) and requires the frame's registers kept exactly where `P`'s live-in row says, with at least one dropped, and the heap value the record wrote among the kept. Exactly one armed own-record exit may have come down, and the frame's proto must be its parent's |
| 4 (Codex Medium) | The §6.2 fixtures (`expectRestoredAndAdapted`: spill, slab copy, pending stores) asked for a generic restore somewhere and an adapter somewhere | Fixed for every user of the helper: one own-record exit must have its own generic restores, an adapter, and a nonzero fusion count of its own. These programs have one hot branch exit, whose record carries the state the test names |
| 5 (Codex Low) | Cold, given-up and budget firings only bound §6.7's charge from above | Fixed: two laps count at threshold 2 on every consumer in the three cases |
| 6 (Claude Low) | The `Vm.ownLaps` fix has no test | Fixed: `ownLaps` is `pub` and tested on hand-made results (tier 1a, ended in the trace, another trace's terminal, first ledger row, another trace's row, a refused prologue, and a silent prefix with and without a ledger) |
| 7 (Claude Low) | "Set demotion falls back to restore" has no direct test | Open, list annotated, TODO.md |
| 8 (Claude Low) | The full-anchor continuation leg shows firing only on the native Safe leg, and drops `exit_side_records == 1` | Kept. Tier 1a has no per-edge count; there the evidence is the bind, the `.link` parent and the chain bind. One trace at `P` under the one-trace cap is what "without another recording" needs |
| 9 (Claude Low) | `consumeGlueExitSideRow` always builds an exit key; the inline code passed none for an exit of `maxInt` | No change: an `.exit_side` row always names its exit, as `consumeGlueCommittedRow` assumes of a `.committed` one |

No release code changed in this pass (`ownLaps` became `pub`).

### Round 13, the test list, sixth pass (2026-12-12): Codex APPROVE, Claude CHANGES REQUESTED

Both got df4cfd7. Codex: all four of its findings resolved, no High or
Medium, two Low follow-ups. Claude: one Medium, six Lows; every other
row of the fifth pass held under its mutation runs.

| # | Finding | Disposition |
|---|---|---|
| 1 (Claude Medium) | `expectRestoredAndAdapted` passes on any one exit, and the fifth pass's row 4 is wrong that these programs have one hot branch exit: the pending array store, the register-kinds and the grid-store fixtures have two or three adapter exits with generic restores | Fixed, and row 4 corrected here: every own-record adapter exit that restored generically must also have fused, and at least one must exist. So the exit whose record carries the named state cannot stop binding unnoticed |
| 2 (Claude Low) | The keep-set comparison reads the row `fillKeep` itself reads; what it adds is that the frame is masked at all | Agreed; the comment says so. Claude's mutation (an unmasked frame) fails the test |
| 3 (Claude Low) | The region test does not compare hits between the row kinds under the live region | Fixed: the hit delta is part of what must be equal |
| 4 (Claude Low) | Nothing pins that `Vm.consumeGlueBurst` passes the row's own laps to `consumeGlueExitSideRow`; the loop-done-into-glue test reads the VM-wide fusion count; the fusion condition is skipped without runtime safety | TODO.md, low list. The last is true of every witness |
| 5 (Codex Low) | A demotion fixture that expects a generic restore must also take the adapter down: demotion alone returns the edge to reporting execution, and a disarmed jump can leave a published adapter reporting an unarmed exit | Added to the TODO.md entry |
| 6 (Codex Low) | The list says "execution-log replay"; the checklist and the fixture say effect-log replay | The list's parity bullet annotated |

### Round 13, the test list, confirmation pass (2026-12-12): Codex APPROVE, Claude CHANGES REQUESTED

Both got f504165. Codex: its approval stands; one Low. Claude: the
sixth pass's Medium is half closed.

| # | Finding | Disposition |
|---|---|---|
| 1 (Claude Medium) | `expectRestoredAndAdapted` walks the page's built adapters, so an exit whose adapter build was refused, or that never bound, is skipped: refusing the publish for the grid-store fixture's exit 29 (799 generic restores, given up) left the test green on the other exit. Row 1 of the sixth pass claimed more than that | Fixed. The helper walks the page's restore table: every own-record exit with at least `hotexit` generic restores must have an adapter and its own fusions, and at least one must. Claude's mutation now fails the fixture ("exit 29: generic restores 799, fusions 0, gave_up"). The sixth pass's row 1 holds as of this commit |
| 2 (Codex Low) | The region test's hit deltas compare zero with zero: no case charges a whole window | Fixed: a third `local` of `min_useful - 1` from the qualified start, where both row kinds must count one hit |
| 3 (Codex, note) | An adapter with no fusions is legitimate in general (an exit that goes hot on its last firing, or publishes and never binds) | The all-exits rule lives in this helper only, for fixtures where every hot exit binds; Claude's dump shows each at exactly `hotexit` generic restores on both legs |

### Round 13, the test list, second confirmation (2026-12-12): Codex APPROVE, Claude APPROVE

Both got 8701ac0. Codex: approval stands. Claude: the Medium is closed
(its publish-refusal mutation now fails the grid-store fixture; both
native legs read the same counts for every exit of the eight fixtures),
nothing blocks closing the round; three Lows, in TODO.md: the helper
filters with the production predicate `ownRecordExit`, so pinning the
number of hot exits per fixture would be tighter; `fired >= hotexit`
could be `==`; the fusion half needs a Safe build. Round 13 is closed
with two list bullets annotated open (TODO.md).
### Round 19 (2026-12-12, §6.16 one-shot traces commit): Claude CHANGES REQUESTED; Codex unavailable (model at capacity)

The first proposal (§6.16 items 1–8) went to Codex and a Claude
reviewer. Codex's turn failed ("Selected model is at capacity"); it gets
the revision. Claude's findings:

| # | Finding | Disposition |
|---|---|---|
| A (blocker) | A `.cont` child cannot be recorded at a `P` that is a `ret` (`closeHeadTerminal`'s `.self_terminal`, the return hooks' `ret` refusal); `fib`'s base-case exit is exactly that. Same class: `P` at a traced `for_loop`, `.cont_backedge`, `minstitch` | Accepted, with the reviewer's option (b) taken further: on a one-shot trace every exit before a real effect is entry-coherent and merges, branch exits and exits after sunk stores included (R2). Serving at `P` moves behind Phase 9 (R6) |
| B (blocker) | Exit-side arms are refused inside row-free descents (`emitForcedYieldCheck`, `consumeMotionTotals`, the rowless gate) | Accepted: no exit-side arm on a one-shot parent in this phase (R3); a requirement of R6 |
| C (high) | The one-shot lane enters with `exit_side_ok = 0` and `enterHeadNativeQuiet` returns `.next_candidate` on a zero exit, unsound once a record is restored | Moot in this increment (merged exits only, R3); the own-record arm arrives with precise unification, whose consumers have it (R5); the lane's permission is a requirement of R6 |
| D (high) | The head-burst grammar after an `.exit_side` row falls back to `.next_candidate` (a double effect) | As C: a requirement of R6 |
| E (high) | "Serve before record" and the child's binding have no mechanism (`rec.side_src`, the single `pending_ret_anchor` slot, the leaf's frame after a descent) | A requirement of R6 |
| F (high/medium) | Lifecycle sites beyond `exitSideTarget` key on a raw `P` (`servesExits`, `doomedServerAt`, `reviveExitSideAt`, `maybeArmExitSide`) | A requirement of R6 |
| G (medium) | No thrash rule: a one-shot own-record exit always "worked", so a head whose exit fires every call is never gated | A requirement of R6, and of precise unification for the exits R5 brings |
| H (medium) | Unstated recording refusals (vararg, system proto, protected frames) and the gate at `contAnchorPc(P)` | A requirement of R6 |
| I (medium) | Item 6's "no adapter alternative" is inaccurate; after item 4 only merged `guard_lane`/`guard_absent` exits would be handoff-eligible, so `fib`'s machine would not survive | Accepted: the argument is replaced (R7), and R2 keeps branch exits entry-coherent, which is what keeps the machine |
| J (low/medium) | `snap == 0` is the wrong predicate; `!exitRestoresRecord` is right (a record with no work replays the entry) | Accepted (R4) |
| K (low) | Missing tests | The ones that apply to R1–R4 are in the revised list; the rest belong to R6 |

The reviewer also found `zig-out/bin/mahina` stale: it was the build of
the admission experiment, left after the source was reverted. Rebuilt
from the committed source at once.
### Round 19, second pass (2026-12-12, §6.16 revised): Claude CHANGES REQUESTED; Codex unavailable again

Codex's turn failed a second time on capacity (a fresh thread,
01a26a99-ce90-7b32-866b-0f18a27e1219); it owes round 19. Claude's
findings on the revision, all accepted and written into R1–R7:

| # | Finding | Disposition |
|---|---|---|
| F1 (high) | The premise "no guest effect before the terminal" is false: a pure-write store with no earlier heap load and `astore_append` are emitted inline in ordinary one-shot traces (seen with `--dump-traces`). Replay is exact because those are idempotent | The premise is restated as the op table; the conclusion (every exit replays the entry exactly) stands |
| F2 (high) | Replacing `exitIsPreEffect`/`siblingHandoffEligible` by `exitReplaysEntry` would make an exit after an inline store handoff-eligible | Neither is touched (R4) |
| F3 (medium) | One-shot traces do carry writeback φ rows, so `firstSnapshotPoint`'s producer rule would keep an exit after a producer off the merge | A one-shot trace merges every exit; no point, no producer rule (R2) |
| F4 (medium) | `commitEligibleWith` runs before the merge and would refuse one-shot traces R2 admits (`no_snapshot`, the store rules, `multret_consumer`) | The record rules do not run for a one-shot trace (R2); R3's check is by instruction index |
| F5 (medium) | Dropping R3's refusal at precise unification would leave ordinary post-append exits on their own records with no server until R6; a renamed committed receipt stops striking | R5: precise traces only; receipts keep striking; R3 stays until R6 |
| F6 (medium) | On against off also flips loop traces; missing tests | Budget and tests rewritten |
| L1 | A merged-only trace keeps unnamed records | Compacted as for a trace that does not commit (R2) |
| L2 | R4's list of sites | R4 is now verification with asserts, and names the lane |
| L3 | R1 should fail closed | Done (R1) |

### Round 20 (2026-12-13, §6.16 increment 1 as built, 36452a8): Claude CHANGES REQUESTED; Codex unavailable

Codex's turn failed a third time, now on a content flag (thread
01a26d19-6f4f-7bc2-8a93-1c4eb029dce4). Claude found no behaviour
change against entry replay (19 scratch programs, five modes each) and
no consumer that mistakes a committed one-shot trace for a loop trace.
Its findings, all accepted:

| # | Finding | Disposition |
|---|---|---|
| 1 (medium) | R3's predicate is inconsistent: two gmatch iterators in a head are refused (the doc said nothing recorded today is), and a sunk read-modify-write before a sunk `sgm_setpos` is not, though that exit would replay the store | `oneShotVerdict`'s second rule (an exit site that is a state effect, after any store); R3's follow-up; unit and program tests. The same shape under entry replay predates §6.16 and is in TODO.md |
| 2 (low/medium) | The merge was done twice (`mergeEntryExits`, then `settleCommitted` cleared every name), so the claimed mutation was not a single edit | `settleCommitted` clears names only for a trace that does not commit; the single-edit mutation panics in the asserts |
| 3 (low/medium) | Rowless sibling hops have no replay check | `arm` asserts it at arm time (a rowless hop has no row to check) |
| 4 (low) | R4's list of assert sites differs from the code; two stale comments | R4's as-built note; `trace_code.zig` and `trace_link.zig` comments corrected |
| 5 (low) | No end-to-end `one_shot_record` test, no real `guard_gc` or inlined-frame exit in the admission tests; the round trip compares lengths | The first two added. The round trip stays as it is: with every name zero and the ordinal records compared as slices, the lengths are what is left to compare |

### Round 20, confirmation (2026-12-13, 33ac6e7): Codex CHANGES REQUESTED, Claude CHANGES REQUESTED

Codex answered this time (thread 01a26d3b-82eb-7b10-8dba-fc3e1704d63b).
Both found §6.16's increment itself sound (no consumer mistakes a
committed one-shot trace for a loop trace; compaction and the wire
format are right; round 20's five findings are resolved). Both then
reproduced wrong results that do not depend on §6.16: every one prints
the same with `--jit-no-committed-exits`. They are bugs in the
recorder's entry-replay discipline (docs 30 and 43), found here because
R3 rests on that discipline. All accepted and fixed in the recorder:

| # | Finding | Disposition |
|---|---|---|
| C1 (high) | `t.X = X + 1` through a handle that is `_G` only on a later run: the global read is an entry snapshot, the store is inline, and the replay of a later exit increments twice (tier 0 `2 1`, traced `2 2`) | `storeClearOfGlobalSeeds`: a string-keyed store through a handle that was not `_G` when recorded guards `handle ~= _G` when its key is a snapshotted name or is computed; otherwise the key is remembered and a later `get_global` of it loads from the globals table (`alias_store_keys`). Covers the reverse order too (store, then a stale snapshot on trace) |
| C2 (high) | A state frozen after warm-up: `sgm_setpos` declines after the sunk `t.n` store was applied, and the replay increments again (131 against 132) | `sgmatchCore` exits on a read-only state, before any sunk store |
| K1 (medium) | TODO.md said the `sgm_setpos` exit could not be made to fire; it can (a sunk store through another register that is the state at run time) | The entry is gone with the bug |
| K2 (high) | Stores to the state's cursor cell are not coordinated with `sgmatch`/`sgm_setpos`: a sunk `st[3] = v` before the step (stale read), one state under two registers (both steps read one cursor), an inline `st[3] = 0` after the step (the flush overwrites it) | `recBSGmatchIter` rules out or guards every pending store that can be the cursor cell (a second step's, a `.value`-lane `astore` whose key is not a constant other than 3); `storeClearOfGmatchCursors` does the same for a store recorded after the step. Observed the same table: abort. Observed distinct: an inequality guard |
| nits | `oneShotVerdict`'s pure-write sentence; the `one_shot_record` comment; `trace.zig`'s "cannot precede an exit"; an unused capture in the unit test | Corrected |

Tests: `interp_semantics_test` "doc 30 §6: stores that alias a gmatch
state's cursor" (six programs), "a state frozen after warm-up exits at
the step", "doc 81 §7: a field store through a handle that is `_G` on a
later run" (four programs), all ten legs each. Disabling each of the
four fixes fails its test. `just test` green, hashgate 216/216 Release
and Debug. Board against board-r25.tsv (board-r26.tsv): geomean
instructions +0.080% over 72 rows; the rows that moved are the ones
that store through a computed string key or step a gmatch iterator
and now carry the guard: pairs_hash +0.50%, str_long_keys +0.40%,
str_gmatch +0.14%. The guard's compare is hoisted, its `guard_true`
and the globals seed's `guard_table` stay in the body (tropt hoists
neither; TODO.md). The Safe and release blocks of `offsets_x64.inc`
moved with the recorder's new field (`TRACE_FAST_BLOCK` 14236 and
11516). Still open from Claude's list, low: the R3
program test's `oneShotHas(.sgm_setpos)` check says less than the
refusal count beside it, and `arm`'s assert does not bound-check
`slot_index` (no fixture reaches it).

### Round 20, second confirmation (2026-12-13, c2eab50): Claude CHANGES REQUESTED, Codex unavailable

Codex refused the prompt on a content flag (the third such refusal
this round); a reworded request is owed. Claude built c2eab50 and a
shadow of its parent and ran each probe in the four modes on both.
The fixes hold for the shapes they target. Two holes of the same
kind, both older than §6.16 and both skipped by c2eab50's new code,
still gave wrong results:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| K3 | High | `storeClearOfGlobalSeeds` and `globalsStoreBars` were gated on `f.tab_in == null`, meant as "not `set_global`'s own store". A `__newindex` table hop and a fused `h[i][k] = v` set `tab_in` too, so a store reaching `_G` through either skipped both checks (`p.X = X + 1` with `mt.__newindex = _G`: tier 0 `55 10`, on trace `0 1`) | `SetFrame.own_global`, set only by `recSetGlobal`, replaces the gate at all six sites; the hop clears it |
| K4 | Medium | `recBSGmatchIter` treated a pending store with a constant key other than 3 as another cell, but `sgmatchCore` reads the subject and the pattern from cells 1 and 2 as well: a sunk `u[2] = v` through a table that is the state on a later run left the step matching a stale pattern | A constant key is another cell only outside 1..3 |
| K5 | Low | The observed-distinct guard arms had no test; the fourth `_G` program's comment claimed coverage it does not assert | Tests below; comment corrected |
| — | Nit | The `ne` + `guard_true` + `.alias_disambig` emission in five places; `key_idx = 3` on the `sgm_setpos` pending store never read | `guardDistinctTables`; field dropped |

Not taken: the second step on one state aborts `.bad_type` where the
other same-table cases abort `.store_fwd_ambiguity` (as before
c2eab50; the reason feeds the abort census and nothing else differs).

Tests: `interp_semantics_test` "doc 81 §7: a store reached through a
`__newindex` hop or a fused index is checked against the global
snapshots" (six programs) and "doc 30 §6: a sunk store to a gmatch
state's subject or pattern cell, and the observed-distinct guards"
(five programs). Restoring the `tab_in` gate fails the first,
restoring `k != 3` fails the second. `just test` green, hashgate
216/216 Release and Debug, board-r27.tsv against board-r26.tsv:
instructions ±0.00% on every row (proc_pipe is its subprocess).

### Round 20, third confirmation (2026-12-13, 4bb94f3): Claude CHANGES REQUESTED, Codex unavailable

Codex refused a third wording on the same content flag. Claude found
the globals half sound against everything it tried (thirteen of its
probes fail on c2eab50's recorder), and one hole left in the gmatch
half, older than §6.16:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| K6 | High | A store recorded AFTER the step to cell 1 or 2 is emitted inline (`sgmatch` is not one of `traceHasHeapLoad`'s reads) with no guard; when its table is the state on a later run, a later exit replays the step against the stored cell (tier 0 `true 200`, on trace a raised `bad argument`) | `storeClearOfGmatchStates` (renamed from `…Cursors`) covers constant keys 1..3, as `recBSGmatchIter` does |

Considered and not taken: listing `sgmatch` in `traceHasHeapLoad`, so
every store after a step is sunk. The step reads exactly three cells
of one table, so the inequality guard is the whole replay rule for it;
the blanket rule would sink every store after a step, abort grid
stores and precise upvalue stores there, and buy nothing the guard
does not.

Tests: two cases added to "doc 30 §6: a sunk store to a gmatch state's
subject or pattern cell, and the observed-distinct guards" (restoring
`k != 3` fails the first). `just test` green, hashgate 216/216 Release
and Debug, board-r28.tsv against board-r27.tsv: no trace row moved.

### Round 20, fourth confirmation (2026-12-13, c4616cd): Claude APPROVE, Codex CHANGES REQUESTED

Codex answered a shorter prompt (thread 01a26da4). Claude approved the
three recorder commits with comment nits (corrected: `one_shot_record`'s
note on flush order, what `storeClearOfGmatchStates`'s completeness
rests on, a test name). Codex reproduced three more, all in the
globals routing:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| C3 | High | `recGlobalLoad`, which c2eab50 made reachable from a same-named field store, followed `_G`'s `__index` on a miss; tier 0's `get_global` is raw (`nil 500` against `7 500`) | The load's frame is `raw` |
| C4 | High | `recSetGlobal` followed `_G`'s `__newindex` for an absent name; tier 0's `set_global` is raw. Older than these commits | The store's frame is `raw` |
| C5 | Medium | The routed read is a hash load, and `forwardHashLoadRef` aborted on a pending `sgm_setpos`: a loop that stores `stat.type`, steps a gmatch iterator and calls `type` ran 0 of 3000 iterations natively | A cursor store writes one in-lane array cell, so the hash forwarder skips it, for every hash load behind a step (the hash half of a TODO.md entry; the array half stays there). 2943 of 3000 native |

Tests: `interp_semantics_test` "doc 81 §7: a routed global read and a
recorded global store never consult the globals table's metatable"
(three programs) and "doc 30 §6: a hash load behind a gmatch step
records" (output on ten legs, plus a trace holding an `hload` after
its `sgmatch`). Dropping either `raw`, or the forwarder's skip, fails
its test. `just test` green, hashgate 216/216 Release and Debug,
board-r29.tsv against board-r28.tsv: no trace row moved.

### Round 20, fifth confirmation (2026-12-13, 71b3e16): Claude APPROVE, Codex CHANGES REQUESTED (coverage only)

Both found no wrong result: Codex's 16 probes and Claude's hand probes
and fuzz match tier 0 in every mode, Codex's two reverted-fix findings
included. What Codex still requested is coverage:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| C6 | Medium | c2eab50 routed a `get_global` to a per-iteration hash load once the recording had stored a same-named field (`stat.type = i` then `type(i)`). That load is a heap read: it sank the next store and `next(stat)` aborted `store_after_load`, 0 of 3000 iterations native where renaming the field gave 2943 | The read guards instead of routing: `alias_stores` keeps each unguarded store's key and table ref, and the `get_global` that snapshots the name emits `handle ~= _G` for them first (`guardAliasStoresOf`). The global stays an entry snapshot. The exit sits behind the store, which is sound because the store preceded every read of the name in the recording (argument at the function). 2943 of 3000 native |
| C7 | Medium | A fused or hopped store that reaches a table that IS `_G` when recorded takes the coarse `globalsStoreBars` rule since 4bb94f3, so a read of any other global aborts | Not built; TODO.md. The plain `_G.X = i` handle has had that rule since doc 43, and the fused and hopped forms were wrong without it; a per-name rule for constant keys is the improvement for all three |
| C8 | Low | A raw global store or routed load recorded with no metatable on `_G` keeps the "no metatable" `guard_table`, so `setmetatable(_G, ...)` afterwards fails every entry (also Claude; older than these commits) | Not built; TODO.md, with the general half (a trace whose entry guard always fails is never retired) |
| C9 | Low | The coverage test asserted tier 1a execution only | `expectRanOnTrace` asserts a native entry on x64; the hash-load test reads a plain field now that the global is no longer a load |
| — | Nit | `one_shot_record`'s comment (Claude): the rule is any store ahead of `sgm_setpos` in the IR | Corrected |

Tests: "doc 81 §7: a field named like a global the loop reads keeps the
loop on trace" (ten legs, no recording abort, a native entry). Dropping
the read-side guard fails the store-then-read programs of the earlier
`_G` test; routing instead of guarding fails the new one. All 231
reviewer and session probe programs print tier 0's output in the four
modes. `just test` green (one earlier run failed in
`pty_foreground_test` REQ-52.3, a known load flake, TODO.md), hashgate
216/216 Release and Debug. Board: board-r30.tsv against board-r29.tsv
no trace row moved; against board-r25.tsv (before any recorder fix)
geomean +0.026%, pairs_hash +0.50%, str_long_keys +0.40%, str_gmatch
+0.14%. `offsets_x64.inc` moved 8 bytes with the recorder field
(`TRACE_FAST_BLOCK` 14244 and 11524).

### Round 20, sixth confirmation (2026-12-13, f3923dc): Codex APPROVE, Claude CHANGES REQUESTED

Codex approved (26 probes, and it accepts both TODO.md deferrals).
Claude confirmed the read-side guard's argument (520 fuzz programs
clean) and found a wrong result that is older than the recorder fixes
and not in the recorder:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| K1 | High | A committed exit whose record permutes slots the body left in the slab loses values. On a one-pass trace `t, u = u, t` leaves both as entry values no register holds, the record restores each from the other's slab cell, and `restoreExit` ran those rows in order: the second read what the first wrote (`952 401 400` in tier 0, `1133.5 159 401` native). f3923dc's new guard made one more program reach it | The slab-reading rows of such an exit are one parallel move: `Builder.addExit` detects the overlap (`slabRowsCollide`) and emits them as a `RestoreStoreOp.slab_moves`, the last of the exit's stores, which reads every row into the descriptor's scratch and then writes. Riding the store dispatch costs the other exits nothing: a per-exit check cost 8 instructions per restore on euler14-bit (+0.45% to +0.78%), this form 1,106 instructions in 15.4G |
| K1b | High | Found fixing K1: the exit adapter has the same fault in its steps 2 and 3, with committed exits on or off (it copied in snapshot order: `left left` for a swapped `left right`). Reached by an outer-loop pass that ends by linking into the inner loop and leaves through a hot type guard after the swap | The adapter plans its carried and snapshot writes before emitting any, emits the slab-reading ones first, and when they overlap stages each through cells above the frame (two per copied slot, one per slab-homed value; `Refusal.spill` when the frame has no room). `ExitAdapter.staged_moves` counts them |
| K2 | Medium | No test stores one name through two handles before the read; guarding only the first passed | "doc 81 §7: a global read guards every handle that stored its name, with committed exits on and off" |
| K3 | Low | The read-side guard in a loop never ran with committed exits off | The same test's second leg |
| K4 | Nit | The coverage test's comment claimed more than its `ne` assertion | Reworded: the empty abort log is what shows the global stayed a snapshot |
| K5 | Nit | `guardAliasStoresOf` described only the replay | It now says what an own-record exit does |
| K6 | Nit | `rewindPeelAndCloseLink` does not rewind `alias_stores` | No change in behaviour: the close that follows ends the recording, so nothing consults the per-name sets again. Said at the rewind |

Tests: "restoreExit runs an exit's slab moves as one parallel move"
(unit), "doc 89 §6.2: native restore runs a swap of two slab-resident
slots as one parallel move" (the reviewer's program; a fired exit must
carry the move), "doc 89 adapter: slot writes that permute slab cells
are staged, and refused when the frame has no room", "doc 56 Phase 4:
an adapter restores slots that permute values the trace left in the
slab" (a swap and a three-way rotation, committed exits on and off).
Mutations caught: no overlap detection in the builder, writing while
reading in the move, no staging in the adapter, guarding only the first
handle. All 448 reviewer and session probe programs print tier 0's
output in the four modes. `just test` green, hashgate 216/216 Release
and Debug. Board: board-r31.tsv against board-r30.tsv geomean −0.006%,
no trace row moved but while_shortcircuit_probe +0.15% (1,826
instructions in a 1.2M-instruction run: two adapter builds).

### Round 20, seventh pass (2026-12-13, 639267c and 82a7b54): Claude CHANGES REQUESTED, Codex unavailable

Codex refused the confirmation prompt on a content flag (the fifth
refusal on this thread). Claude approved the slab-move fix itself (about
6,150 fuzz programs, the four mutations confirmed) and its fuzzing
reached five older faults, none in the restore:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| L1 | High | Wrong result with committed exits on: an outer-loop pass peels one iteration of the inner loop it links into (doc 47 increment A), the recording reaches its own anchor inside that peel, and the close aborted into the peel's rewind after one more bytecode had recorded behind the `.link` state (`20 40` in tier 0, `40 20` traced) | `closeTrace` rewinds a pending peel before it closes, so the trace ends at the plain `.link`; an anchor arrival is never a peel's end |
| L2 | Medium | The same arrival, when the close did not abort, committed a loop with the peel pending: finalize's `pending_link_close == null` assert in Debug | The same change |
| L3 | Low | K6's comment ("the close that follows ends the recording") was not true on that path | True now for anchor arrivals. What an abort in the middle of a bytecode leaves behind the rewind is in TODO.md |
| L4 | Medium | Debug panic in `assertGuardsFirst`: a continuation anchored at a loop's `for_loop` records the body and closes on arriving at its anchor by forward flow. The close's carried-type guards joined the ordinal of the body's last bytecode, an inline `v[5000] = i`, behind its store | `RecordingSession.anchorArrivalBoundary`: when the open ordinal holds a guest effect, the close opens the anchor bytecode's boundary first, so those guards resume at the anchor with the body applied. A back-edge arrival's ordinal has no effect and is unchanged |
| L5 | Medium | Panic in `replayLedgerFrom` with committed exits off: a burst `.deopt` (an armed source-branch link into a ramp), `.exit_side` (the ramp left through an adapter with no child bound). The fused M1 production had no case for that successor | Sub-case (e): the delta window moves and the generic `.exit_side` arm bills the ramp's row, as it does for any trace entered at the shared anchor |
| L6 | Low | By reading: `emitPreciseSnapshotFlush` writes snapshot slots in order and reads slab homes, the hazard K1 fixed elsewhere | Confirmed with a hand-built precise trace (it compiled). The materializer now refuses a window that writes a slab cell a later entry reads. No program tried produces one, so nothing is staged; TODO.md |
| L7 | Nit | No directed test stages an adapter's typed write from a slab home | TODO.md |

Tests: "doc 47 A: a link peel the recording reaches its anchor inside is
closed as a plain link", "doc 47 A: a link peel left open at the
recording's anchor does not reach finalize", "doc 56 §4.2: guards added
when a trace closes at its anchor follow the body's last store", "doc 56
Phase 5: a ramp that leaves through an exit adapter is replayed from its
exit-side row" (the reviewer's four programs, committed exits on and
off; three need the CLI's loop threshold, `cli_hotloop`), and "doc 45
D6: a precise snapshot that writes a slab cell a later entry reads is
refused". Each fix's mutant fails its test. All 698 reviewer and session
probe programs print tier 0's output in the four modes on the Release
and Debug binaries. `just test` green, hashgate 216/216 Release and
Debug. Board: board-r32.tsv against board-r31.tsv geomean +0.019%, every
trace row within 0.01% (proc_pipe +1.36% is a process row).

### Round 20, eighth pass (2026-12-13, 34d88a9 and e9d7ccb): Codex CHANGES REQUESTED, Claude CHANGES REQUESTED

Both reviewers approved L4, L5 and L6 as built (Codex checked the M1
accounting of sub-case (e)) and both rejected L1's fix with the same
finding.

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| M1 | High | The link peel's in-place rewind (doc 47 increment A's fallback, which L1 made `closeTrace` use too) truncates the IR and restores the register map but keeps the discarded body's `pending_stores`, `guard_gc_ref` and `alloc_count` (and the constant and dedup maps, and inline frames). Finalize then read past the truncated IR: a Debug panic, a ReleaseFast crash (Codex: three programs; Claude: eight) | Bart decided (2026-12-13): re-record without the peel. The rewind is deleted. Any abort while a peel is pending ends the recording `AbortReason.link_peel`; the hub memoizes the anchor (`TraceState.link_peel_memo`) and re-arms it without a strike, as `.needs_precise` does (`rearmUnpenalized`); the retry's session starts with `no_link_peel` set and closes the plain `.link`. A second `.link_peel` at a memoized anchor is an ordinary strike. A collector cancel does not blame the peel. `snapshot.Builder.mark/truncate` went with the rewind |
| M2 | Medium | Older, committed exits off: `panic: replayLedger: region_bridge edge is tombstoned`. A fallback-owner strike-out on a ledger row tombstones the region at once and defers its links' disarm to the end of the walk (`disarmCondemned`), and the row's own bridge validation then read `armable == false` | `validateRegionBridgeReceipt` accepts a non-armable def when the link is `condemned`, the state only a walk in flight leaves; `promotedEdgeFromLinkHeld` refuses a condemned link, so the promotion caller is as strict as before |
| M3 | Low | `slabCellWritten`'s skip branch had no test | A third case in the D6 unit test; its mutant fails |
| M4 | Low | Two of the seventh pass's tests detect their fault only through Safe-build asserts | Left: the release symptom is a crash at finalize, which the same tests reach on a ReleaseFast run of the programs; noted here |
| M5 | Note | `recLoopLink` sets the link target with no pending-peel check (by reading) | `closeTrace` and the back-edge site abort a recording that arrives with a peel pending, which covers the arrival `recLoopLink` serves |

Found by the sweep over every reviewer program in four modes, older and
unrelated to the peel:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| M6 | High | Wrong result on tier 1a with committed exits off (`2072` for `2080`): `driveChain`'s walk seeded a continuation's global snapshot before it flushed the failed loop trace's final iteration, whose deferred store wrote that global through a `__newindex` hop that is `_G` on the later run. One outer iteration per burst read the store's predecessor | The tier-1a seed moves behind the loop-done flush, where the burst's later hops already had it |

What the peel was worth, measured before deleting its fallback: a census
over 72 bench programs (the new `link peels:` line of `--jit-counters`)
found five setups, two ending `linked` (scimark-sparse) and three
`rewound` (spectral-norm). After the change spectral-norm runs 146,488,727
instructions against 146,713,062, nine traces in both, 27,679 bytes of
code against 28,717.

Tests: "doc 47 A: an abort inside a link peel cancels the recording, and
the retry records no peel" (a deferred hash store and an allocation in the
peeled body), the phase Q link-peel differential (now `aborted`, with
`aborted == link_peel_memo.count()`; the mutant that drops the memo's seed
fails it), "doc 48: a continuation whose link peel failed is re-recorded
without it", "doc 45 D6: a precise head trace whose exit rotates
slab-homed parameters restores all three" (Codex's program), "doc 64 §15:
a region tombstoned inside a ledger walk still proves that walk's bridge
rows", "doc 22 §B.3: a chained continuation's global seed is read after
the loop's final store". Each fix's mutant fails its test. 809 reviewer
and session programs print tier 0's output in four modes on the Release
and Debug binaries. `just test` green, hashgate 216/216 Release and Debug.
Board: board-r33.tsv against board-r32.tsv geomean +0.065% (proc_pipe
+5.20%, a process row); spectral-norm -0.15%, code -3.6%; no other trace
row moved. `src/asm/offsets_x64.inc` moved with `TraceState`'s layout.

Confirmation (2026-12-13, aa086f1): Claude APPROVE (about 12,500 fuzz
programs in the four modes on both binaries, 71 earlier reproducers, each
fix's mutant failing its test). Its Low findings, applied: the
`.link_peel` branch re-armed a hotness counter that no peel-capable
recording starts from (continuation and exit-side recordings start when
their exit fires again), so the call is gone and the comments say what
retries; two stale comments. Left as it is: the `condemned` refusal in
`promotedEdgeFromLinkHeld` has no directed test (the reviewer's reading:
`promotionBelongsToRegion` and `residentAuthorized` already need an
armable def). Codex refused the prompt on its content flag (sixth time).
A fresh Codex thread with a two-line prompt then answered
(01a26f78-9c61-73b3-becf-e9e823d7e09c): CHANGES REQUESTED, two findings.

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| N1 | Medium | An exit-side recording that aborts inside a peel spent one of its exit's `tryside` requests (and attempts). On the last one the next firing gives the exit up before it asks again, so the plain `.link` is never recorded | The first `.link_peel` abort at an anchor refunds the requesting firing's charges (`trace_link.refundExitSideRequest`: the request, and the attempt of an own-record exit or the firing count of an entry-replay one; `AbortNotice.exit_src` names the exit). Test "doc 47 A: a link peel that aborts on its exit's last recording request is still retried" (`tryside` 2 through the harness's new knob; without the refund the memoized anchor has no trace) |
| N2 | Low | The condemned-link refusal in `promotedEdgeFromLinkHeld` (M2) is untested | Removed instead of tested: it changed promotion for every arm kind. `validateRegionBridgeReceipt` takes its use (`BridgeProofUse`); only `.replayed_row` accepts a condemned link under a tombstoned def, and that proof is not memoized, so a `.promotion` proof reads the def exactly as before M2 |

`just test` green, hashgate 216/216 Release and Debug, 804 probe programs
match tier 0 in four modes on both binaries, board-r34.tsv against
board-r33.tsv geomean -0.040% with no trace row moved.
`src/asm/offsets_x64.inc` moved again (the abort notice names its exit).
A confirmation of N1 and N2 by both reviewers is owed.

Confirmation of N1 and N2 (2026-12-14, d939555): Claude APPROVE (the
test fails without the refund; 1,020 fuzz programs clean). Codex CHANGES
REQUESTED:

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| O1 | Medium | The refund is approximate: an indirect firing with a published adapter charged no attempt, so the decrement hands back an earlier firing's; and with `tryside` 1 a direct firing after the abort still gives the exit up before the plain `.link` records | The refund is replaced by a latch, `ExitSideBudget.retry_owed` (`trace_link.oweExitSideRetry`): until the exit's next request arms, it does not give up on attempts (`spendExitSideAttempt`), firings (`routeExitSide`) or requests, and that arm is not counted. No count moves, a refused arm leaves the retry owed (as a refused request spends nothing), and the limits apply again once it has armed |
| O2 | Low | The fixture exercises the firing limit only | "doc 47 A: an exit owed a link-peel retry asks once more at its limits, and gives up after it" drives one exit by hand at its attempt and request limits, through a refused arm, the uncounted arm and the give-up after it; four mutants fail it. The program test stays at `tryside` 2 (at 1 its exits give up before any peel opens) |
| O3 | Low | No direct assertion that promotion rejects the tombstoned proof after a replay | "doc 64 §15: a bridge under a region tombstoned mid-walk proves replayed rows and nothing to promote" (trace_promotion_test.zig): `.replayed_row` proves, `.promotion` returns `RegionTombstoned`, twice over so a memo would show, `promotedEdgeFromLink` is null, and after the walk's sweep nothing is armed. The memo and the use mutants fail it |

`just test` green, hashgate 216/216 Release and Debug, 1,824 probe
programs (the reviewers' fuzz sets included) match tier 0 in four modes on
the Release binary. Board: board-r35.tsv against board-r34.tsv geomean
+0.040%; repack +0.14% (234,670,485 against 234,341,753 instructions, the
same seven traces and code bytes, repeatable), proc rows aside nothing
else moved. The repack cost was the budget's size, not the latch: a build
that never sets `retry_owed` ran the same count, and three bytes an exit
instead of two was the difference. `ExitSideBudget` is a packed `u16`
since (`requests` in seven bits, `Config.tryside` a `u7`): repack
234,342,258, board-r36.tsv against board-r34.tsv geomean -0.001%, `just
test` and hashgate 216/216 on both builds green. A confirmation by both
reviewers is owed.

Third confirmation (2026-12-14, b6c060e and f32d6c3): Claude APPROVE
with three Lows, Codex CHANGES REQUESTED. Both raised the first two.

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| P1 | Medium | An owed retry whose every arm is refused (the resume pc gated for good, or full of misfitting traces) keeps the exit wanted with no bound, materializing on every firing; the Claude probe ran 100,000 firings with no give-up | The latch is a count, `ExitSideBudget.retry_left`: `tryside` when owed, one less per refused arm, and at zero the limits apply again. The budget stays a `u16` (three five-bit counts, `Config.tryside` a `u5`). The hand-driven test walks `tryside` refused firings and the give-up after them |
| P2 | Low | The entry-replay clause in `routeExitSide` was unpinned: dropping it passed the suite | "doc 47 A: an entry-replay exit owed a link-peel retry outlives its firing count until the retry arms"; that mutant fails it now |
| P3 | Low | The retry is consumed when it arms, not when the recording starts, so an arm dropped before it starts (an exec that unwinds, the gate re-check, OOM) loses it | Left as is: an ordinary counted request is spent the same way at its arm, and the window is one resumed instruction |

`just test` green, hashgate 216/216 on both builds, board-r37.tsv against
board-r36.tsv geomean -0.015% with only the process rows moving. A fourth
confirmation is owed.

Fourth confirmation (2026-12-14, 77805e7): both CHANGES REQUESTED.

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| Q1 | Medium (Claude) | `retry_left` moved only on a refused arm. A firing that ends before the request (`Vm.routeExitSide`: a chain at `P` that neither serves the exit nor leaves tier 0 at `P`) spends nothing, so such an exit stayed wanted for good; a probe ran 100,000 firings | Two countdowns, `retry_refusals` and `retry_firings`, each `tryside` when owed: a refused arm spends the first, a firing the latch keeps from giving up spends the second (`owedRetryOutlivesFiring`), and the retry is dropped when either runs out. They are separate because one firing can pass both sites: a single count would let the firing check spend the retry the same firing's request is about to use (`tryside` 1). Four bits a count, `Config.tryside` a `u4`, the budget still a `u16` |
| Q2 | Low (Claude) | The entry-replay test did not pin the boundary of its clause (`retry_left > 1` passed it) | Both tests now walk `tryside` firings that never ask and the give-up on the next; five mutants fail them (either countdown not spent, the clause ignoring or never expiring the retry, the firing budget one short) |
| Q3 | Medium (Codex) | Once the retry is dropped, a persistently blocked exit whose firings are indirect (no attempt charged) and whose arms are refused (no request charged) still stays wanted | Rejected as a finding against this change: that is the exit's state without any owed retry, and round 18 decided it (a refusal spends nothing, because giving up on refusals stranded the exit: no gate expiry or cached child revives a given-up one). The owed retry now adds nothing to it |

`just test` green, hashgate 216/216 on both builds, board-r38.tsv against
board-r36.tsv geomean -0.009% with only the process rows moving. A fifth
confirmation is owed.

Fifth confirmation (2026-12-14, 35b7740): **both APPROVE**. Codex: the
comment on `oweExitSideRetry` claimed more than the bound it adds. Claude
(a 60,000-step random walk against a reference model at `tryside` 1, 2, 4
and 15, clean): the same wording, and one Low test gap, that testing the
limit after the owed-retry check passed both tests. Both answered in the
commit after: the comment is narrowed, and each test fires once below its
limit and expects the owed firings untouched (the two operand-order
mutants fail them). Noted and left: the hand-driven tests run at the
default `tryside` only. The eighth pass is closed.

### Round 21 (2026-12-14, §6.16 increment 2 as built, db2977a): Codex CHANGES REQUESTED, Claude CHANGES REQUESTED; then both APPROVE

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| 1 | High (Claude) | Tier 1a runs a stitched root twice: `driveChainCandidates` enters a same-anchor `.terminal` sibling, which reports `completed == 0` at its terminal, and the anchor runs the iteration again. Older than doc 89, committed exits on or off | Fixed (206a058): the walk skips `.terminal`-closed candidates. Program test, fails with the skip reverted. A slot type flip showed it at scale (`t.n` 8717 for 7500) |
| 2 | Medium (both) | The native skip covers the back-edge walk only: a stitched root's patch is installed without a page, and `enterPatchedTrace` runs it on tier 1a (4 entries when the root commits on a call's last lap) | Fixed (206a058): under native `installPending` needs the page. The skip test runs four warm-ups, `run(56)` being the one that meets the patch |
| 3 | Medium (Codex) | Without a native backend the new skip keeps ordinary committed loops on tier 0 under `--jit-native`, and the CLI warning says tier 1a | The behaviour is kept (tier 1a costs several times tier 0 on these bodies, and entry-replay loops were already skipped there); the warning and the help are corrected and name `--trace` (206a058, 645801e, e160a0a) |
| 4 | Low (Claude) | "Used to enter on tier 1a, 4.3x" describes a state that never shipped for the stitched fixture; stale comments (`oneShotCode`, `OneShotRun`, an unwrapped line) | Reworded in the walk's comment, the test's and TODO.md; the commit message of db2977a stands as written |
| 5 | Low (Claude, suspicion) | The on/off stitching test might compare zero wants | It does not: `exit_wants > 0` is now asserted for the branchy program |
| 6 | Low (Claude, suspicion) | `arm` refuses three kinds from a committed stitched parent | Left, no attempt exists (item 5 "As built") |

Second pass (206a058). Claude: **APPROVE**, after a differential fuzz of
1,400 generated programs in ten modes against tier 0 (0 differences; a
build with both fixes reverted differs on 80), with three stale-text
nits (the `--help` text, the skip fixture's comment, the loop-patch
comment in `enterPatchedTrace`) and one older tier 1a path under native
found by reading (the `.ir` chains after a seed-hash-decline rerun;
TODO.md). Codex: CHANGES REQUESTED, the stitching test's native leg
expecting entries on every target and the warning telling users to drop
the flag. All answered in 645801e. Codex again: the second assertion
needs the same guard and the tier-0 claim should except precise traces
(e160a0a), then **APPROVE**.
### Round 22 (2026-12-14, §6.17 as proposed, b9af880): Codex CHANGES REQUESTED, Claude CHANGES REQUESTED

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| 1 | High (Claude) | A sparse record is not complete at a native precise exit: a slot only loaded is `.input`, not named, and after the first back-edge its value is in a carried home that only the full-window flush wrote | Accepted. Records and their native restore land together (P1), the restore writing §6.4's carried-home rows. Test: an exit in iteration 2 or later with a carried, only-loaded slot |
| 2 | High (Claude) | The host preflush is an inline materializer in the body, not an exit: P2 deleted it without a replacement, and under sparse records it must also write the carried homes, or a coherent exit resumes on stale slots and a collection in the callback misses a root | Accepted. The preflush is the restore of `S_B` run resumably (P1). Two tests |
| 3 | High (Claude) | The merge rule named (`mergeEntryExits`, by ordinal) would merge `guard_host_epoch`, `host_result` and `guard_native` in an effect trace: a call run twice, a preflush reading record 0 | Accepted. No loop exit of an `inline_effects` trace merges in this section; the lift is a separate bullet, by instruction index |
| 4 | High (both) | `exitRestoresRecord` reads a first-bytecode boundary record as entry replay (`exitWork == 0`): an inline effect replayed, a raise dropped | Accepted. For an `inline_effects` trace an exit restores exactly when it names a record. Tests with an effect and a raise as the first bytecode |
| 5 | Medium (both) | `strFailure`: after the mode flip it would return 0 for ex-precise traces; deleting its test would change ordinary traces, and "a raising helper always has a record" is false | Accepted. The test becomes `inline_effects` and stays; ordinary, merged and commit-refused exits keep discard-and-replay, tested |
| 6 | Medium (Claude) | `own_effect` as "legal exactly when `post`" refuses today's mid-bytecode exits between two effects of one bytecode (`table.pack`, the gmatch and codes builders) | Accepted. A second exemption, re-execution-exact bytecodes, by recorder site, with the census |
| 7 | Medium (Claude) | "Mandatory" would abort every precise recording in a proto with no liveness table | Accepted. A precise boundary needs no liveness row; the other fail-soft paths are listed as hard |
| 8 | Medium (Codex) | Removing `!self.precise` leaves the stamping behind `--jit-no-committed-exits` | Accepted. The flag does not apply to a precise recording, tested |
| 9 | Medium (Codex) | The merge rule was broader than today's one-shot handoff set (a string allocation disqualifies; `tostr_int` is neutral to `firstSnapshotPoint`) | Accepted. The one-shot set is exactly `isPrecisePreEffectBranchExit`'s |
| 10 | Low (Claude) | Restore machinery keyed on `.committed` needs "or precise" for one increment; the raise needs a second page tail; the descriptor restore has not served a `.terminal` page; exclusion sites not named; `assertGuardsFirst` skips precise; "entry guards the body never asked for" overstates the forced loads; the census said 3 of 11 | All taken: `restoresRecords()`, the tail, a one-shot parity test, the sites and a grep acceptance, the assert, the wording, 2 of 9 |

The section went from five increments to three.

Second pass (2c8c250), both CHANGES REQUESTED again.

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| 11 | High (Codex) | `table.pack` replay is not exact: `tnew` precedes the argument pins, and a replayed allocation takes an object id `tostring` shows. In precise today | A bug, fixed first (P0): pins before the `tnew` |
| 12 | High (both) | The codes step is not re-execution-exact (the first `tset` moves the cursor); its second `tset` raises today and must keep doing so | The exemption is gone. Raise-only exits are outside `own_effect`; resuming ones obey it everywhere |
| 13 | High (Claude) | `set_list` (pins between `tset`s) was missing from the exemption table: every constructor trace would abort | Reordered with P0; needs no exemption |
| 14 | High (Claude) | The preflush cannot reuse the trampoline (jump-entered, ends in `shared_exit`) or `restoreExit` (exit bookkeeping) | A called trampoline entry and a row-applying core; a preflush stamps nothing |
| 15 | High (Claude) | P2 left the verdict path open: `own_effect` would refuse host and `table.pack` traces and `settleCommitted` would fall back to entry replay | Commit is mandatory for `inline_effects`; a refusal aborts; the own-effect rule arrives in P3 |
| 16 | Medium (both) | The one-shot pre-effect exit: merged on native, restored on tier 1a; P1 and P2 disagreed, and `arm` reads the predicate that clearing `snap` falsifies | One classifier in `trace_exit_attach`; P1 excludes the set from the descriptor; P2 clears `snap` on both tiers, restates `arm`'s rule, and declares the tier-1a change |
| 17 | Medium (Codex) | `materializeExitRecord` scans the rest of the body for stores on every preflush | Skipped for a trace without sunk stores; a counted test |
| 18 | Medium (Claude) | P1's counter claim (descriptor lines change); two tests that cannot hold (the D6 shape is restored, not refused; fixtures are ported); the wire format; `preflush_snap`; missing `restoresRecords()` sites and two exclusions that test `exit_snapshots.len`; where host ops get their record index; `carriedHomeRow` at a coherent record; two `exitBoundary` bails | All taken, in the text |

Third pass (18c1c33). Both CHANGES REQUESTED, on the text: the Claude
reviewer found P0, P1 and P2 sound against the code, the preflush
implementable and no other recorder site with P0's shape. Taken:
- `hostRunLen` keeps its register bounds and the resume pcs of `C_B`
  and `C_B+1` (Codex).
- Rule (b) names the raise-only statuses (`tnew`, `tclone`, `tset`,
  `call_host`); declines and helper failures resume and are under the
  rule (both; `string.char`'s decline is the existing regression test).
- `classifyBridgeCandidate` excludes precise only through a null
  `exitSnapIdx`, which P1 would flip (Claude).
- Tests that could not do what they said: a frozen table does not
  raise in `tset`, the codes step's stores cannot fail, tier 1a writes
  no ledger kind (both).
- `arm`'s restated rule is "merged", not "no record"; the
  `head_walk_fail` qualifiers go with the lazy `guard_gc`;
  `ensureAllocGuard` precedes `guard_native` and finalize's
  `guard_gc` demand relaxes; two bumps of the wire format, not one;
  the Budget paragraph defers to the "Expected" lines; P0's wording;
  `appliesAtExit` for a `post` record has nothing to apply before
  Phase 10 (Claude).
- Two older gaps, not this section's, go to TODO.md: a pre-sized
  constructor raises its array's allocation failure at `new_table`
  (Codex), and whether a host callback can freeze a table the trace
  allocated, whose `tset` carries no writable guard (Claude, unverified).

Fourth pass (c7bdf45). Claude: **APPROVE** (P0 to P3 sound against the
code, every third-pass item confirmed), with text fixes, taken: rule
(b)'s exemption is by op, so a resuming op's allocation failure is
under the rule too; P2 names the four dispatcher arms that consume an
`inline_effects` trace's exits and the assert that changes; the raise
form is named (`ExitReason.raise`, `LedgerKind.raise`); the domain of
the mandatory-record check; the `gc_stress` counter change of the lazy
guard. Codex: CHANGES REQUESTED on three test items, taken: the P0 test
must witness the pin's own exit, a string helper's OOM as a first
bytecode, and `set_list`'s value-by-value stores under a failing
allocator (a second raise-parity gap, TODO.md; the state a raise leaves
is no longer claimed equal).

Fifth pass (9bb2bc1), Codex: CHANGES REQUESTED, three items, taken: the
loop lane's fast path must exclude `inline_effects` traces; the pushed
descent keeps `.resume_frame_motion`; `set_list`'s reorder needs a
recorder-order test, since its replay shows no id.

Sixth pass (8b7ab27), Codex: **APPROVE**. Round 22 closed, both
reviewers approve.

### Round 23 (2026-12-14, §6.17 P1 as built, 099e6c4): Codex CHANGES REQUESTED, Claude APPROVE

The Claude reviewer reproduced no wrong result (120 generated programs
on four configurations, 81 precise traces and 1,449 native restores;
six more host-path tests of its own on every leg).

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| 1 | Medium (both) | `preflushRecord` asserted an entry has no store, but the builder turns colliding slab-reading rows of any record into a `slab_moves` store: in ReleaseFast those slots would not be flushed before the call. Neither reviewer nor I could record a host trace with the collision (a head trace with a host call does not form; a loop's slots are homed) | Fixed: `preflushRecord` runs the entry's slab moves, then its rows, without going through `applyStore`. Unit test. Superseded in the confirmation below: such a page is refused |
| 2 | Medium (Codex) | `validateSparse` did not bound a coherent record's `slots_begin`, which consumers slice | Fixed, tested |
| 3 | Medium (Codex) | Safe builds still scanned the rest of the body on every tier-1a preflush, in an assertion | The assertion is gone: `no_sunk_stores` is finalize's own count of the deferred stores, so it restated the definition |
| 4 | Medium (Codex) | The callback-error test wrote host scratch, not the window | Replaced: the host calls a guest closure that writes a local of the calling frame, then returns (the exit after the call must keep the write) or raises |
| 5 | Medium (Claude) | The carried-home collection test reassigned the object before the call, so the boundary record named it | Reshaped: the call comes first, the object is the previous iteration's |
| 6 | Low (Claude) | No counted scan and no ledger-row assertion (both already declared in the Done bullet) | Stands as declared; with finding 3 the scan cannot run in any build |
| 7 | Low (Claude) | "No recordable precise shape is refused by the compiler" is not shown | Reworded in the Done bullet |
| 8 | Low (Claude) | The preflush as a call is unmeasured (a trampoline saving 12 GPRs and 14 XMM words, and a call, per host call) | Not measured: host-call tracing has no switch outside the tests. TODO.md, to do with the switch |
| 9 | Low (Claude) | Stale comments: full-window snapshots in `nativegen_alloc`, `nativegen_prove` and the recorder's `cur_ord`; "zeroes the word" in `nativegen` | Fixed |
| 10 | Low (Claude) | Older than this commit: an ordinary committed loop that copies an untyped invariant local fails native compile and runs on tier 0 | TODO.md |

Confirmation (1cab2f3). Claude: **APPROVE**, with mutation probes
showing the reworked tests fail when the thing they name is broken, and
a reading proof that `no_sunk_stores` implies no store applies at any
exit after the optimizer. Codex: CHANGES REQUESTED, two items. Taken
from both:
- Finding 1 again (Claude, Low, latent): a preflush is not an exit, the
  trace runs on, so a slab slot it writes is no longer "what the body
  left" for any row that reads the slab afterwards (the same preflush
  in the next iteration, or a later exit); running a parallel move
  there made that worse, not better. The builder now refuses a page in
  which any slab-reading row reads a slot a preflush entry writes, or
  whose preflush entry needs a parallel move
  (`preflushKeepsSlabReads`, unit-tested); `preflushRecord` is rows
  only again. No recorded host trace has the shape (a slot the trace
  writes is carried and has a home; ten loop shapes of the reviewer's
  built none), so no page is lost.
- The native compiler's own admission bounds a coherent record's
  `slots_begin` too (Codex).
- The callback tests assert that the mutating call itself was made
  from a trace (Codex).
- The carried-home test's comment: tier 1a writes carried slots to the
  window at the back-edge, so that test is about the native preflush
  (Claude). More stale comments fixed (`IrInstr.ord`, two "exit
  materializers").

Second confirmation (9d1bc2d). Claude: **APPROVE** (ten more loop
shapes built to make a preflush write a slot whose entry value is
needed later all kept their pages and their results; the preflush set
is exactly the entries the body passes). Codex: CHANGES REQUESTED, two
test items. Taken:
- The rule covered slab reads that are rows; two reads have no row
  (Claude, latent): a slot the page treats as never written (the
  allocator's invariant class, which a record naming it from its own
  load skips) and a sunk store's operands. `preflushKeepsSlabReads`
  refuses a preflush that writes such a slot and any sunk store on a
  page with a preflush. Unit-tested; neither is reachable from a
  recorded trace.
- The callback tests assert the mutating call was made from machine
  code on the native leg and from tier 1a on the others (Codex).
Not built, and in TODO.md: a test that `Builder.run` applies the rule
(Claude) and a direct native-compile test of the coherent-offset bound
(Codex). Both need a hand-built host run that finalizes and compiles;
the one fixture there is (`trace_finalize_test`'s) is refused by the
compiler, and fails `assertWellFormed` once it is given a `.loop` tail.

Third confirmation (5cf60a1), Codex: **APPROVE**. Round 23 closed, both
reviewers approve (commits 099e6c4, 1cab2f3, 9d1bc2d, 5cf60a1).

### Round 24 (2026-12-14, §6.17 P2 as built, e11c619): Codex CHANGES REQUESTED, Claude APPROVE

The Claude reviewer read the commit (no build) and walked every
`.precise` site of the parent commit: each is translated with the same
polarity, and no `== .committed` site the commit left alone is reachable
for an `inline_effects` trace without an earlier guard.

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| 1 | — (Codex) | Native admission accepted `inline_effects` with `.entry_replay`; no restore descriptor is built for that mode, so a record exit trips a Debug assert | Fixed: refused before any other inline check. The lowering fixture is compiled again with the mode changed and must be refused |
| 2 | Low (Claude) | The one-shot test's `sibling_handoff_arms >= 1` is global: an arm from the ordinary sibling into the inline head also satisfies it | Fixed: the test finds the armed `.sibling_handoff` links whose parent has inline effects, requires each slot to be a merged exit and its child ordinary, and requires one |
| 3 | Low (Claude) | `commitsGuestWork`: an inline restore row was `.precise_deopt` (no progress) and is now `.committed` (progress), and its comment is false for a record at the iteration start | Kept as the plan has it, comment rewritten with the argument: the provenance drain deletes edges with a committed parent or an `inline_effects` child, so only a chain of three head siblings under `--jit-no-committed-exits` puts such a row in a verdict's suffix; crediting it keeps a sound arm, and the burst ends at the restore with tier 0 resuming at the record |
| 4 | Low (Claude) | `inline_effects` was round-tripped only as 0 | Fixed: a recorded effect loop round-trips every trace's mode and fact, and has one with the fact set |
| 5 | Low (Claude) | The string-OOM test showed the failure inside a trace on the native legs only | Fixed: the tier-1a legs require a trace entry too. The merged-exit and one-shot cases stay as the Done bullet says |
| 6 | Low (Claude) | `mergeInlineEntryExits` did not test the ordinal `isMergedInlineExit` requires | Fixed: a guard without an ordinal is not merged |
| 7 | Low (Claude) | Loop-done linking now answers false for an inline loop before any other test; untested | Stands as declared in the Done bullet: it is the refusal `arm` already made, and no counter moved on 72 programs |
| 8 | Low (Claude) | Stale text: the Outstanding Phase 8 bullet's `deopt_mode != .precise` qualifier | Fixed (`!inline_effects` since P2) |
| 9 | Low (Claude) | "Not chained into" has no named test | No test exists, and removing `driveChain`'s skip fails nothing. Nine program shapes failed to put an ordinary and an `inline_effects` trace at one loop anchor (Done bullet; TODO.md) |

Confirmation (cdc32d7, 2026-12-21). Claude: CHANGES REQUESTED, all Low,
and accepts keeping `.committed` (finding 3): the drain, edge and arm
claims hold, `stageSilentSuffixProvenance` cannot see such a row (silent
sets come from loop regions, and no arm takes a loop parent into an
inline child), and a mis-credited row only keeps an arm alive in a
capped, walk-bounded head burst. Codex: CHANGES REQUESTED, two test
items. Taken:
- Finding 3's comment had three wrong premises (Claude). `.ret_cont`
  and `.call_head` arm into an `inline_effects` child too (their
  preceding row already counts); a one-shot head whose shape refuses
  commit stays entry-replay with the switch on; a record at the entry
  pc continues the head walk rather than resuming tier 0. The comment
  is rewritten, and the stale "nothing chains into / never armed into"
  comments on `LedgerKind.committed` and in two `replayLedger` arms say
  what holds: never fused or chained, armed into only from a head.
- The string-OOM test's witness is now the trace's own exit count at
  the `tostr_int` instruction, which an ordinary trace takes only when
  the helper fails (both).
- A branch with a record and no ordinal is not merged and keeps its
  record: tested (Codex). Claude suggested an assert instead; the skip
  stays, with the test.
- Finding 9: the `.at_resume_pc` route reaches the skip with no pair at
  one anchor, so "show the pair cannot exist and make it an assert" was
  unsound. The Done bullet and the TODO.md entry name both routes.

Second confirmation (c15e12a). Codex: **APPROVE**. Claude: CHANGES
REQUESTED, all Low, accepting the `op_exits` witness (a `tostr_int` in an
ordinary trace leaves only on OOM in this fixture, and its count is
bumped on every route before any latch or reset) and the ordinal test.
Taken:
- The `.at_resume_pc` route reaches `driveChain`'s skip, but the later
  `.link` tests refuse an `inline_effects` candidate there anyway, so
  the skip decides only on the tier-1a `.ordinary_header` walk. The
  code comment, the Done bullet and the TODO.md entry say so.
- The `replayLedger` comments and `LedgerKind.committed`'s doc name the
  three arm kinds and both consumers (`consumeHeadBurst`,
  `consumePushedDescent`).
- `commitsGuestWork`'s comment: only the edge's parent must be
  entry-replay; its child may be a committed head that hands off to the
  inline one.
- The string-OOM test's native leg again requires a native entry.

Third confirmation (a3be787), Claude: **APPROVE**. Round 24 closed, both
reviewers approve (commits e11c619, cdc32d7, c15e12a, a3be787).

### Round 25 (2026-12-21, §6.17 P3 change 1, 59635b4): Codex CHANGES REQUESTED, Claude APPROVE

The Claude reviewer ran the full suite and a probe (an earlier
bytecode's store before an allocation whose collection comes due): same
output on tier 0, `--trace` and `--jit-native`, and against a build of
2b54ee5; natively the guard now exits through its record, the store
applied once.

| Id | Sev | Finding | Disposition |
|----|-----|---------|-------------|
| 1 | — (Codex) | A native inline-effects loop leaves through the back-edge interrupt poll with `.normal`, and the tightened dispatcher assert wanted `.prologue_fail`: an interrupt panicked a Debug build (Codex reproduced it with `table.insert`/`table.remove`) | Fixed: the assert admits `.normal` with no guard identity (the poll's exit). New interrupt tests on both tiers for such a loop; the native one panicked before the fix |
| 2 | — (Codex) | Finalize accepted a hand-built host run with no `guard_gc` before the call | Fixed: a `guard_gc` must precede the first `call_host` (first in `hostPlacementValid`; the confirmation widened it to every allocation, `gcGuardFirst`); tested, and removing the check fails the test |
| 3 | Medium (Claude) | The host test only checks shape, and nothing makes the guard fire in a host trace | Fixed with a test that makes it fire (the Done bullet). Found writing it: in a body that allocates nothing, a callback's allocations never fire it, since the epoch guard's budget check after the call exits first (the confirmation corrected a wider claim: with allocations before the call, the callback alone can) |
| 4 | Low (Claude) | `assertGcGuardFirst` checks own effects but not allocations before the guard | Fixed: no allocating op or `call_host` may precede it; the P3 text's `assertGuardsFirst` comes with change 3 (Done bullet) |
| 5 | Low (Claude) | Stale comments: `assertWellFormed`'s `guard_gc` arm, two test comments | Fixed |
| 6 | Low (Claude) | The Phase 8 Outstanding text still reads as future work, and its "no budget exit is handoff evidence" is wrong for an ordinary one-shot's merged guard | A follow-up paragraph says it landed and corrects the clause (the body is kept) |
| 7 | Low (Claude) | The Done bullet said "ten legs" for a check made on four | Fixed |
| 8 | Low (Claude) | No test of the stress-leg change, nor of a refused record-less guard | Both added (Done bullet) |
| — | — (Claude, outside the commit) | A probe re-records its loop about twice per call of its function (81 native compiles); 2b54ee5 does the same | Not this change; TODO.md |

Confirmation (9785eaa). Codex: CHANGES REQUESTED, two items. Claude:
CHANGES REQUESTED, one Medium and three Low; it checked the interrupt
assert (the poll is the only `.normal` exit with no guard identity a
native inline loop page has), the placement rule and the allocation set
against every `emitAlloc` caller, and the firing test's arithmetic.
Taken:
- Finalize accepted an allocating inline-effects candidate with no
  `guard_gc` (Codex): `gcGuardFirst` refuses any op that allocates or
  can collect before the first guard, in every build; it replaces the
  `call_host`-only rule in `hostPlacementValid`. A `tnew` with no guard
  is tested.
- The firing test could pass after some other exit (both): it now
  requires the call at `Log.at` made from the trace (natively from
  machine code) and exactly one record restored before the next call;
  the inspect comment argues why that record is the guard's.
- The stress-leg comment and the Done bullet gave a false cause, the
  back-edge poll, which reads only the interrupt flag (Claude, by
  probe): every native stress entry fails its prologue instead. Found:
  the forced loads of dead scratch registers start loop-carried phis
  whose tags the native entry checks, and the collector scrubs dead
  registers to nil at every stress safepoint. Change 2 removes the
  loads; the text says so.
- The claim that a callback alone never fires the guard holds only for
  a trace that allocates nothing (Claude): corrected.
- The interrupt tests' witness stays post hoc (Claude, optional): the
  loop has no exit, so the request lands in the running inline trace,
  and the native test panicked before the fix.

Second confirmation (360e80a). Codex: CHANGES REQUESTED, two items.
Claude: CHANGES REQUESTED, one Medium, two Low, one Low/Medium, one nit.
Taken:
- Native admission lost the guard check that finalize gained (both):
  admission calls `gcGuardFirst` too, beside `hostPlacementValid`. A
  `tnew` ahead of its guard is refused and the swapped order compiles;
  removing the call fails that case.
- The `tnew` finalize case still held a `call_host`, so the old
  `call_host`-only rule passed it (both): it is an allocation-only page
  now, prologue loads and a `tnew` with its record, no host site;
  `allocatesOrCollects` cut to `call_host` fails it.
- The firing test's comment named the guard as the only record exit
  before the next call, but the iteration's type, `tnew` and loop guards
  sit in that window too (Claude): the test now requires
  `last_exit_instr` to name the host trace's `guard_gc` (`%9` on every
  leg; requiring another op fails it).
- The stress cause was stated loosely (Claude): the forced loads start
  loop-carried phis whose tags the native entry checks; the Done bullet,
  the first confirmation's text above and the test comment say so.
- A long line in the Done bullet (Claude, nit): rewrapped.

Third confirmation (44483cd): both approve; round 25 is closed. Codex
ran the focused tests; Claude re-ran the three mutations (admission's
check removed, `allocatesOrCollects` cut to `call_host`, the firing test
asking for another op), each failing. Two optional nits are not taken:
the firing check accepts a `guard_gc` at that index in any cached host
trace rather than the one that exited (only one host trace forms, and
the runtime records no exiting trace id; adding one for a test is not
worth a field), and a wrongly compiled page in the admission case would
leak on failure only.

### Round 26 — §6.17 P3, change 2 (f8a31a1)

Codex: APPROVE, one stale comment (`phiLiveRow`). Claude: APPROVE, no
runtime defect; it checked every record builder, the native preflush
and restore (`carriedHomeRow` adds a live slot's carried row wherever
its load sits), tier 1a's per-pass `slot_load`, the φ filter and the
dispatcher arms; argued that no slot first loaded mid-body can read a
stale value (a callback or collection moves the epoch, precise never
inlines, `guard_gc` keeps collection out of the trace); ran five
adversarial programs on four legs each; and confirmed both tests fail
with the forced loads put back. Its findings were stale comments only,
all taken: `nativegen_prove`'s and `nativegen_alloc`'s `.none` loads
(still reachable, for a load only a record names), tier 1a's restore
comment and its assert, whose `inline_effects and snap == 0` half is
gone (no non-exit-site op exits), the recorder's, finalize's,
`nativegen`'s and `trace_exit_attach`'s "prologue loads", three test
comments, and doc 61's "What does not change" paragraph (a follow-up
paragraph, the body kept).
### Round 27 — §6.17 P3, change 3 (b811d62)

Codex: CHANGES REQUESTED, two findings. Claude: APPROVE, Low findings
only. All taken:

| # | Severity | Finding | Outcome |
|---|---|---|---|
| 1 | (Codex) | `compileInto` skips the own-effect check; a hand-built inline trace could resume after its own `tnew` | Native admission refuses a breach on an inline-effects trace; the admission test gains the case and its swapped control (removing the check fails it) |
| 2 | (Codex) | The codes test resumes at a later boundary; no test shows a `post` restore applying its own bytecode's stores | An attach unit test pins `appliesAtExit` and the commit verdict at a `post` record and at a boundary record (ignoring `post` in the bound fails it); no recording makes such a store before Phase 10 |
| 3 | Low (Claude) | The Done bullet calls the codes test a `post` exit | Reworded |
| 4 | Low (Claude) | Stale comments: `storeVerdict`, `mergeInlineEntryExits`, `trace_ir`'s `ord`, the restore and adapter module docs | Updated |
| 5 | Low (Claude) | The exemption keys on the exit's own `snap`, while an attachable exit not taking its own record restores the boundary record | Keyed on the record restored in every reader; unreachable today, and now unsound nowhere |
| 6 | Low (Claude) | The `table.pack` test never compares with tier 0 | A tier-0 run under a failing allocator must park at the trace's raise pc |
| 7 | Low (Claude) | The `string.char` store is idempotent, so a doubled store is invisible | The store adds one and the output sums the table |
| 8 | Low (Claude) | `raised_after_own_effect` matches any cached inline trace | Counted only when exactly one candidate trace has a raise-only op at the exit |
Confirmation on da9fc5f: Codex APPROVE, no findings; Claude APPROVE,
Low findings only (it mutated the admission check, `storeBound`'s
`post` and `appliesAtExit`'s keying, each caught). Taken: a redundant
`inline_effects` test in the admission check, a test comment that
misnamed record 3, three restore comments still saying only earlier
bytecodes' stores apply, a test precondition written as an assert, and
its coverage finding: a new attach test has an entry-replay exit whose
own record is `post` attach from its boundary record, so keying
`ownEffect` or `storeVerdict` on the exit's own `snap` fails it (both
mutations caught). Declined: `tier0Parks` matching any tier-0 failure
at the pc rather than the same allocation (the two tiers' allocation
schedules differ for a table store, `sweepOom`'s note). Round closed.

### Round 28 — Phase 9's capacity check (2a89670)

Codex: APPROVE. Claude: CHANGES REQUESTED, one Medium and two Lows.
Taken:
- `tostring(t)` with a Lua `__tostring` counted one frame where tier 0
  holds two (the `.tostring` activation's, then the handler's), and the
  handler's window sat four slots low (Claude, Medium, with a repro):
  fixed in 696813c by counting the activation under every handler frame
  entered that way.
- The tests reached only `recCall`'s push (Claude, Low): 696813c added
  the other sites.
- `guard_room`'s doc comment called a hoisted failure an exit at the call
  bytecode (Claude, Low): reworded.

Confirmation (696813c). Codex: CHANGES REQUESTED, one item. Claude:
APPROVE, one Low, plus an older High outside the commit. Taken:
- The `__index`, `__call` and `pcall` fixtures each made a nested call,
  whose guard could stand in for a missing guard at the site itself
  (Codex): each callee makes no call now, and dropping the guard at the
  metamethod or protected-call site fails its fixture (e193df7).
- A call nested inside a `tostring()` handler had no slot-window test
  (Claude, Low): added in e193df7, then removed with the inlining below.
- Older than doc 89 (0f8257b): the inlined `tostring()` handler minted
  no closure where tier 0's activation mints one, so every later object
  id shifted on both traced tiers (Claude, High, with a repro). Bart
  chose (2026-12-21) to stop inlining it over dropping tier 0's
  per-activation closure: `recBTostring` aborts `.host_barrier` at a Lua
  `__tostring`, as `table.sort`'s comparator does, and round 28's
  activation accounting and the recorder's `from_tostring_act` path are
  gone. Cost: tostring_meta runs at tier-0 speed (board-r50 vs r49:
  +16,348% instructions on that row, no other trace row moved).

Second confirmation (58fff83, with e193df7): both approve; round 28 is
closed. Both found one stale clause in `guard_room`'s comment (a
`tostring()` activation's frame), removed. Claude checked every native
that makes an activation (sort, gsub, dofile, require, tostring, print)
against the recorder and ran twelve id-difference programs on three
legs, all agreeing, and re-ran the mutations. Its optional suggestion,
stitching at a declining recorded builtin instead of aborting, is in the
Phase 9 bullet and TODO.md.

### Round 29 — §6.18, Phase 9's plan (0c1aace)

Codex: CHANGES REQUESTED, four items. Claude: CHANGES REQUESTED,
sixteen. Both reviewers found the first four below. Every finding was
checked against the code, and all were taken; the section's Decisions
and Tests are rewritten:
- The frame kinds were tier 0's push shapes guessed per function, not
  per site. `xpcall` had no kind, so its handler would be lost. A
  `pcall` with `c == 0` would take `InlineFrame`'s `ret_dest`, one slot
  low. A `__call` handler is an ordinary call in tier 0, not a finish
  frame. The `__close` cursor is `tv.reg` (`InlineFrame.ret_dest`), not
  `MetaKey.reg`. Now D1: a recorder-side `FrameImage` per push site, as
  tier 0's push stores it (site table), with `protect` and `cont` fields.
- No carrier for the frame closures. The dispatcher cannot resolve a
  ref, and the template `__tostring` frame had no ref at all. Now D3a:
  `exit_closures` on both tiers, refs as liveness roots, `Unrestorable`
  when unplaceable; `recTostrHandler` loads and pins its handler as
  `recMetaCallAt` does, and `guard_tostring` retires.
- Only the dispatcher arm was named among the five committed-exit
  consumers. Now D3b: all five route to the funnel, and a chain ends at
  a frame record.
- F3 restored the top but not results past the window. Now F3 covers the
  span `[nreg, top)`.
- (Claude) The protected call's caller-side writes (`true`, the `xpcall`
  handler move) were missing: D2's caller-writes group.
- (Claude) A record built lazily at `commitExitSnap` would miss a frame
  popped before a finish's guards: the frame stack is captured at
  `exitBoundary`, along with the innermost proto's liveness row and
  `register_count`.
- (Claude) D2's "restore callee windows whole" rested on a wrong reading
  of the collector, which masks maskable frames: withdrawn for the
  collector's own per-frame rule.
- (Claude) A `__call` span's gap slot past the caller's window is kept
  by the collector and sits in no window: D2 covers it.
- (Claude) The no-allocation invariant was scoped to the funnel. It now
  spans the restore through the last push, with a Safe-build GC window,
  and the push comes before any arming.
- (Claude) The three remaining anchor-proto assumptions (`commitEligible`,
  `armAtCommittedResumeSlow`, `consumeCommittedExit`'s assertion) are
  named in D6, with a `frames_len == 0` arming gate.
- (Claude) Entry-input slots overlap the first callee window: D2 states
  the native read-before-write order and pins it with a test.
- (Claude) The funnel ignored the glue census that `enterCallee` and
  `pushMetaFrame` notify. The census stays on while traces run, so the
  funnel notifies it once per restored frame (a first revision wrongly
  asserted that it was off). `collectGluePops` admits only plain frames,
  as F2 now says.
- (Claude) The missing tests are added.
Confirmation (ca9dc3e). Codex: CHANGES REQUESTED, four items. Claude:
CHANGES REQUESTED, twelve. Claude confirmed against tier 0: the
per-site push table, the `exitBoundary` capture, native's
read-before-write order, and the glue-census hooks. All findings were
taken:
- (Codex) Slab bounds and frame size were one field, and liveness was
  read at `resume_pc` against the anchor proto (`carriedHomeRow`):
  `slab_extent` is now separate, and the one helper `recordSlotLive`
  resolves each slot to its frame and that frame's pc.
- (Codex) Open-upvalue slots above a suspended caller's `call_a`: none
  can exist (a call's base is above every active local). The funnel
  asserts that.
- (Codex) A frame closure read from an input slot could be overwritten
  by a callee row: closure sources are applied before any slab row.
- (Codex, Claude) Pop-only F2 records and F3 tops need the funnel on
  every consumer: "frame motion" (frames, pops or a top) triggers the
  funnel everywhere.
- (Claude) The protected call's kept span is `[call_a, call_a+1+shift)`,
  not only `true` and the handler: the whole span is covered.
- (Claude) The loop lane's lean committed arm was a sixth consumer:
  added. The precise-only consumers assert no frame motion.
- (Claude) `set_index2`'s phase-1 `__newindex` hop was missing from the
  site table: added, with a test.
- (Claude) The `__call` gap slot had no ref: `recCallMeta` defines it.
- (Claude) The closure carrier could not work through `ExecCtx` (by
  value) or `NativeSeedCtx` (not seen by `restoreExit`): it is now
  `ExecResult`/`NativeResult.exit_closures` plus a closure source list
  per restore entry.
- (Claude) `entry_base` is the consumer's frame base. A raise never
  carries frames, which the funnel asserts. The invariant is "no GC
  allocation", since `tryChainExit` runs receipts before it returns.
  Two more anchor-proto sites and per-frame `reg_live.available()`
  checks are added. `guard_tostring`'s retirement is spelled out, and
  `collectGluePops`' filter is described in full.

### Phase 9 F1, as measured (2026-12-22)

One post-implementation review ran on F1 (Rule Z-9). It found nested
compare guards retargeting a handler's `ret` record to the caller's pc;
fixed in 42f7ee3 with a regression test.

Board, instructions, F1 with the three fixes its measurement led to
(5e77594 and the `href` one) against the board before F1 (board-r52.tsv vs
board-r50.tsv): geomean -0.907% over 72 rows.

| Better | | Worse | |
|---|---|---|---|
| meta_fields | -26.3% | nbody | +6.3% |
| meta_close_reused | -20.1% | proc_pipe (process row) | +4.2% |
| ray | -8.4% | array3d | +4.0% |
| meta_proxy | -7.3% | globals_script | +3.3% |
| spectral-norm | -6.9% | euler14-bit | +1.7% |
| call_small_fn | -6.6% | records_script | +1.1% |
| call_two_shapes | -5.1% | loop_nest_seq | +1.0% |

nbody, array3d and globals_script were not explained when this was written.

**Follow-up, 2026-12-22.** array3d and globals_script are framed exits that
fire every lap and resume in tier 0. The board's array3d row runs size 80;
at the default 300 the loss is 4.04 G to 125.6 G instructions. §6.19 is the
fix. Inline seeding of inlined callees' upvalues (400cf2d) took array3d down
3.7% and globals_script 2.4% on the board.

nbody (measured by the agents sharing this doc's work) is one-time compile
work, not a hot exit. Its steady loop is 4 instructions a lap shorter than
before F1 (3,421 to 3,417), and the fixed cost grew by about 12 M: its
second trace now commits, with 9,208 snapshot slots where it had 319 and
750 exits where it had 5. The time is in walks made once per exit over the
stores and the record's rows (`forEachStoreRead`, `storeVerdict`,
`resumeClass`, the two liveness extenders, `restore.build`, `valueRow`).
The store walks go with Phase 10, so they are left alone; the per-record
work has its own item in the checklist.


### Round 30 — §6.19 (2026-12-22)

First pass on 9883e56. Codex: CHANGES REQUESTED (3 High, 1 Medium). Claude:
CHANGES REQUESTED (3 High, 2 Medium, 4 Low). Both found the design's shape
sound, and neither found a simpler one. All taken:

| # | Severity | Finding | Taken as |
|---|---|---|---|
| 1 | High (both) | One `anchor_num_registers` for the root's and the entry window: `exitBoundary` would take no record | E3: `root_num_registers`, with every reader assigned |
| 2 | High (Codex) | A hop can stop after the adapter and before the child (ledger cap, silent budget), and its resume pc would name no frames | E7: such a resume is always `exitServePc` |
| 3 | High (Codex), Medium (Claude) | Reachability and `linkKindAt` read the framed pc as a loop position; framed parents were refused | E1 `rootPc()`, E5 |
| 4 | High (Claude) | Closures staged only at `.committed`; tier 1a's exit-side materializer drops them | E2: `closures_set`, all producers named |
| 5 | High (Claude) | No sibling once a child is attached, since a framed anchor raised no want | E7: it does, and `resumeAt` takes it |
| 6 | Medium (Codex) | The intern table had no bound | E1: 16,384, then the exit gives up, counted |
| 7 | Medium (Claude) | `entryPc` cannot answer for a framed pc | E1: unreachable there; `leaf_pc` |
| 8 | Low (Claude) | Pending request match and drop; the narrow window without seeds; one header bitmap; closures missing from the exit map | E8, E10, E5, E6 |

Second pass on 4cd3c2e. Codex: CHANGES REQUESTED (2 High, 1 Medium). Claude:
CHANGES REQUESTED (2 High, 3 Medium, 2 Low). Each checked in the code and
taken. The fixes are local and leave the design's shape as it was, and each
has a named test, so no third pass was run (Rule Z-9); the review after the
build covers them.

| # | Severity | Finding | Taken as |
|---|---|---|---|
| 1 | High (both) | A hoisted entry guard reports no exit and has no slot, so neither a want nor a handoff serves a child that refuses its entry. Row 5 above was answered wrongly | E7 "Refusals": `resumeAt` walks the siblings, counts on the anchor and files the recording itself; framed anchors use no want slot |
| 2 | High (Codex), Low (Claude) | Framed exits are pushed before routing is asked, at three sites | E8: routing first |
| 3 | High (Claude) | A framed member fails every owner-election test, so its nest becomes unarmable | E9: each node has a place |
| 4 | Medium (Codex) | A place is no loop header, so the reachability scan would fall back to 128 bytecodes | E1 |
| 5 | Medium (Claude) | `consumeGlueBurst` and `consumeSideTraceWantAtResume` were missing; the want slots were unnamed | site list, E7 |
| 6 | Low (Claude) | `phiWritebackKept` keeps entry-read slots whatever `phiLiveRow` says | E10 |

### Round 31 — F4a as built (e21587e, 2026-12-23)

The one review after the build (Rule Z-9), by Codex and a fresh Claude
agent. Both: CHANGES REQUESTED. Every finding held up in the code and is
fixed; there is no confirmation pass.

| # | Severity | Finding | Fixed by |
|---|---|---|---|
| 1 | High (Claude) | After an entry that moved frames, four dispatch sites refreshed the fetch image before acting on the directive. `st.frame` could already hold the pushed frame while `st.proto` was still its caller's, so the callee's `code_cache` got its caller's bytecode, stamped current | `EntryDirective.movedFrames`, asked by `refreshCodeAfter` at all five sites; `cachedCodeFor` asserts that the frame runs the proto |
| 2 | High (Claude), older, more reachable since F4a | Two exits that met the same glues in opposite orders linked them in a circle through `glue_caller_next`, and native code never left it | `glueCallerReaches`: an exit whose head the new glue already leads to is pointed at the new glue, which serves both callers; any other link that would close a circle is refused |
| 3 | High (Codex) | `openEntryFrames` could run past the last `u16` input slot | `EntryFrames.fitsSlots`: the exit gives up when it would be named. No program reaches it today: the snapshot budget (65,536 slots a trace) keeps traces of frames over about 4,000 registers from having framed exits |
| 4 | Medium (Codex) | Tier 1a did not count a seed capacity decline, so near the end of the stack each one counted as a refusal of the framed anchor (34 in the test's program) | `seedForTier1a` counts it |
| 5 | Medium (Codex) | A directed loop entry (the ledger-cap re-entry, an exit-side root) presents the back-edge with no lap behind it, and coverage charged tier 0 for one: 3,004 laps of 3,000 | `coverage_no_lap` |
| 6 | Low (Claude), older | Tier 1a read a slot-bound phi's register, which nothing has written yet when it belongs to an inlined window (a panic in Safe builds). The value was never used | the read is gone |
| 7 | Low (Claude) | No test for 1 and 2, nor for a framed exit that heats in the lean loop lane | tests for each; the lane one passed as it was |

Each test for 1–6 fails without its fix, but for 3, which has a unit test of
the bound alone.

**The board after the review** (board-r58 on 6081c40c, instructions): geomean
-1.026% against board-r52 (before F4) and -0.877% against board-r53, over 72
rows. Largest changes against r52: records_script -15.7%, array3d (size 80)
-10.7%, exit_pressure -9.5%, ray -9.5%, globals_script -8.3%, meta_fields
-7.6%, scimark-lu -6.8%. The rows worse than +0.5%:

- **nsieve-bit-fp +0.99%** (830.1 M to 838.3 M). The same 14 traces with the
  same code size. Bursts stop and resume at other laps (a run the ledger cap
  stops at a loop header re-enters the loop, 53 times here), so the links
  arm at other moments and the run takes 52,589 more native hops between
  traces, at about 146 instructions each. The new runtime work is 0.5 M of
  the 8.2 M. The sign depends on the size: +0.02% at 5, +0.99% at 6, -0.99%
  at 7.
- **spectral-norm +0.83%** (137.0 M to 138.1 M). About 19 instructions on
  each of its 59,679 trace entries from tier 0; the entry count is the same.
  callgrind puts 14 of them in `enterSelectedTrace`: `closures_set` joined
  the run's result, which each consumer takes by value, and the anchor and
  closure tests ask one more question. The general fix, a result
  passed by reference, is in TODO.md.
- **nbody +0.57%** (196.5 M to 197.6 M). Compile work, once: the difference is
  1.21 M at 50,000 steps and at 100,000, and native code is unchanged.
- **proc_pipe** (+0.15% against r52, +3.4% against r53) runs a child process
  and its count varies between runs: 9.45 M to 9.76 M on one unchanged
  binary from before F4a, which holds this board's 9.73 M.

**Regions that sleep on tier 1a alone.** The Claude reviewer asked whether
dormancy (credit comes only from native silent sets) costs anything under
`--trace` without native code. Against a build whose regions never sleep:
ray -44.4%, nsieve-bit-fp +2.7%, the other rows measured (nsieve,
spectral-norm, nbody, partialsums, array3d, euler14-bit) within 0.06%. It
stays.

### Round 32 — F3 as built (d493276d, 2026-12-23)

One round, Codex and Claude (Rule Z-9). No wrong result from restoring a
multret top in the review, including 6,000 generated programs, GC stress
and keyframe replay. Codex found that the interpreter's stale top could
make the original tests pass with publication removed. The new witnesses
(e49ec29b, §6.18) distinguish the spans and the seven routes. The hot
inlined case checks the attachment refusal on the actual failing native
exit. The recorder tests cross the map and encoding limits separately.

- A numeric loop-done exit comes from a depth-zero `for_loop`, not a
  multret consumer. Its record repeats the test or resumes past it; a post
  record cannot have a top. `committedRecordResumesPast` checks motion
  defensively, not because such a loop-done can publish a top today.
- An inlined dynamic `ret` copies SSA values without a guard; a dynamic
  `ret_close` can only recheck immutable nil/false locals pinned by `tbc`.
  At depth zero a one-shot uses its terminal top; a loop root aborts.
  Neither return gives a program a failing consumer guard to exercise.
  A synthetic record checks both opcodes at the empty-span boundary.
- The §6.2 swap test in `interp_committed_test.zig` already checks that
  native restore **fires** a staged parallel move on colliding slab rows.

Two older defects surfaced alongside F3. A comparison after a glue pop
looked up its branch in the anchor instead of the running caller (9e9bf9be).
Recording could also drain an entry patch after dispatch fetched the
opcode but before the handler read its operands (4ccad568). Dispatch now
selects the handler from the live instruction after recording.
**Board after review** (38aed331 versus 6081c40c, board-r58): geomean
−0.121% instructions over the 74 common rows. `str_manip` −3.36% (0/1 →
1/1 committed), `globals_script` −1.85% (eight multret refusals gone),
`records_script` −0.08% (25/31 → 26/31). `proc_pipe` −5.70% includes its
child process and is not a claimed win. The two rows worse than +0.5%:

- `euler14-bit` +0.88%. The same 2,409 native bytes, 299,970 entries,
  299,966 committed exits and no frame restores. F3 checks the pending top
  as well as the frames both when charging the exit (`heatsWhenCommitted`)
  and when deciding how to resume it (`Vm.consumeCommittedExit` and the
  loop lane). The committed path costs 14 extra instructions per trip:
  +2,100,008 at 150,000 and +4,199,985 at 300,000. With committed exits
  disabled the deltas are −292 and −425; tier 0 differs by under 200.
- `co_many` +0.57% (41,312,201 → 41,546,522) did not reproduce. Neither
  build enters a trace. With the same binaries, arguments and working
  directory, twelve more runs each gave 41,312,112–41,312,468 before and
  41,311,447–41,311,705 after. A filtered board gave 41,312,126 →
  41,311,445. The original board row stays in the geomean.

The new `handler_branches` row, outside those 74, measured separately on
r58: 1,351,775,711 → 1,343,403,789 (−0.62%). The latter is F4b's baseline:
12 traces, 66,670 bytes and 89 `inlined` attachment refusals.

### Round 33 — F2 design (2026-12-23)

Claude, first pass: the frame arithmetic held. Two High findings changed
what runs after a guard. H1: a replayed return could enter a native
continuation; restoring past it without heating the new leaf loses a whole
branch. G6a restores that opportunity on both tiers. H2: a logical return
alone does not justify a merge barrier. Keep §6.6, not a blanket ban or
blanket permission. The pure branch in `p` still has a post record and a
prior producer. M1 added paired continuation counts and the effectful and
pure rows; M2 named the zero-push consumers. G6b proves the slot at the cap.
The separate `m.lua` stale push-image bug belongs to the prerequisite fix.

Claude, second pass over the changes: no Critical or High. The continuation,
merge rule and ledger induction held. M1: keep the generic restore (§6.2,
§9 B1, §10 D2); pass its known index first, not a second short lowering on
a projected 15-instruction margin. M2: test both sides of `minstitch` and
two hot sites, report the three board sites separately. L1–5: check pc zero
and other pending requests outside `resumeRefused`, name the leaf controls,
dump pops, quantify both gates and assert the terminal receipt in Safe.
Design review closed under Z-9. Implementation and its review outstanding.

### Round 34 — F4b as built (308bba97) and the glue-push fix (1f9e3d8d) (2026-12-24)

One round, Antigravity and Claude (Rule Z-9). Neither found a defect in
either commit.

- Antigravity read `returnWiring` against `finishOp`, `opRet` and
  `enterCallee` one continuation kind at a time, and `buildGlueMeta` and
  `emitInlineGlueMove` for every frame kind they admit. It found four Low
  gaps in the tests: checks that would also pass for another exit in the same
  handler, glue tests that did not show the glue had run, and protected-call
  tests that ignored `ok`. All fixed in 91326a2e.
- Claude ran 287 programs and about 4,800 fuzz seeds against tier 0, with no
  difference, and 21 mutations against the tests as of 91326a2e. All 21 were
  caught.
- Claude found one bug older than this doc, in tier 0: an uncaught error
  inside a `coroutine.wrap` function was reported as a bad argument to
  `@coroutine_wrap_fn`. The cause was shared: an error could leave a dispatch
  as one error while the VM held another. Fixed in 7e963907; an uncaught
  error now reports what `pcall` would have caught.

Two of the mutations were caught only by `returnWiring`'s unit test:

- **A protected frame that returns as a plain one.** With committed exits on,
  the call's entry has already stored the `true`, so the return's write
  changes nothing a program can see. With them off it does: 98f8454b adds
  three `pcall`/`xpcall` loops that print a wrong value under this mutation.
- **`pcall`'s result count not reduced by one.** This writes one register past
  the call's results, and that register is dead, since a call sits at the top
  of the live registers. 900 generated programs on six modes and both builds
  of the mutant showed no difference. The unit test stays its only witness.

**Gates** on 98f8454b: `just test`; `just hashgate` 225/225 on ReleaseFast
and Debug; viz 130/130 and its build; `just fuzz 5000-5499 --variants`, 2,000
programs over the four shapes, six modes and both builds, no difference.

**Board** (98f8454b versus 38aed331, board-f3): geomean −1.934% instructions
over 75 rows. `handler_branches`, the row F4b was built for, accounts for it:
1,343,403,789 → 302,532,885 (−77.48%), with 12 → 30 traces, all 30 committed,
66,670 → 127,327 native bytes, and the 89 `inlined` attachment refusals gone.
`meta_ops`, `meta_proxy`, `meta_calls` and `meta_close_reused` lose their
`inlined` refusals too (113 between them) for at most 5.3% more native bytes,
with instructions within 0.06%. No other row's structural columns moved. One
row is worse than +0.5%:

- `proc_pipe` +3.93% (9,178,334 → 9,539,430) is not F4b's. It enters no
  trace; its count follows how often the parent wakes to pump the pipes. Ten
  alternating runs of each binary overlap: 9,668,225–10,263,365 before and
  9,610,225–10,318,582 after.

### Round 35 — F2 as built (8b091f2c, dfd787e9) and review fixes (`a7b5ec53`–`c3a4df2b`): gates and board (2026-12-24)

Before landing, @amber-badger read the source changes against 8a3202da and
found no defect in them. The post-implementation review (Rule Z-9,
@bold-whale) ran across an isolated shadow of `8a3202da..dfd787e9` (8,700
`fuzz_jit.py` seeds across `9000-11299`, 27 targeted Lua programs, `d2`,
`d2_20`, `p`, and 13 one-line F2 mutations), found zero execution divergence,
and closed the five review findings plus one older bug beside F2:

- **`trace_finalize` seed & operand validation (`a7b5ec53`).** Split glue
  seed validation from the rebase check so non-rebased glues (`unused == 0`
  and `slot_bound == orig_limit`) cannot bypass the writer-only contiguity
  check; checked `.upvalue_cell` `.verify` entries against prior
  `.upvalue_cell` writers; passed `slot_bound + writer_count` to
  `assertWellFormed` for glues; and turned secondary-operand slot checks
  (`< glue_unused_shift`) into `error.InvalidSnapshotMetadata` refusals
  before rewriting.
- **`emitRoomGuard` net-depth test (`6f68b99b`).** Added a `max_call_depth`
  test for a 1-pop 1-push glue (catching mutation `M08`, which dropped
  `- glue_pops_used` and had passed all earlier `doc 89 F2`/`G7` tests).
  All other 12 mutations (`M01`–`M07`, `M09`–`M13`) already failed focused
  F2/G7 tests.
- **`glueCallerChainContains` (`241f5c01`, older than F2).** Removed the
  `MAX_GLUE_CALLER_CHAIN` (8) iteration cap so silent-set validation walks
  merged `.glue_caller_next` chains completely, matching `glueCallerReaches`,
  with a 12-member registry chain test.
- **`retargetBranchExit` at `max_records` (`c3a4df2b`, older than F2).**
  Reproduced double execution of an inlined `__lt` metamethod with an effect
  at the end of `repeat ... until a < b` (`80 80` tier 0 vs `80 81` `--trace`
  and `--jit-native` at default 2,000 records, and across `max_records` 1..40),
  fixed `retargetBranchExit` to clear `snap = 0` on `error.SnapshotLimit` for
  every trace kind (not only `.glue`), added a unit test, and cleared the
  `TODO.md` entry.

**Gates** on `c3a4df2b`: `just test`; `just hashgate` 234/234 on ReleaseFast and
Debug; `just fuzz 12000-12499 --variants`, 2,000 programs (`general`, `frames`,
`glue`, `multret`) across six modes and both builds, 0 differ.

**Board** (`c3a4df2b` versus `board-dfd787e9.tsv`): geomean +0.007%
instructions over 78 rows, 0 structural diffs (`code`, `traces`, `rsp_ops`,
`snap_b`, `committed`, `refused`, `c_refused` all unchanged). One row is
above +0.5%:

- `proc_pipe` +0.82% (9,856,472 → 9,937,663) enters 0 traces (`traces=0`); ten
  alternating runs overlap cleanly (`9,777,001–10,244,737` on `dfd787e9` vs
  `9,619,007–10,221,985` on `c3a4df2b`).

Earlier baselines on `dfd787e9` before review fixes:



**Gates** on dfd787e9: `just test`; `just hashgate` 234/234 on ReleaseFast and
Debug; viz 131/131 and its build; `just fuzz 8000-8499 --variants`, 2,000
programs over the four shapes, six modes and both builds, no difference.

**Board** (dfd787e9 versus 477cfbd5, `board-dfd787e9.tsv`): geomean +0.008%
instructions over 75 rows, inside the +0.1% budget. All 45 `glue` refusals are
gone: 601 → 646 of 647 traces on those rows commit, and the one left is
`str_gmatch` (`no_snapshot`). `globals_script` −3.06%, `euler14-bit` −1.57%.
Two rows are worse than +0.5%:

- `resident_many` +0.53% (482,101,768 → 484,653,311). About 1.74 M of it is
  paid once: its 12 glue traces now commit, and each compiles a restore plan.
  The rest is about 204 instructions a round, of about 120,000. With 1,000,
  4,000 and 16,000 rounds the difference is 1.94 M, 2.55 M and 5.00 M; it is
  proportional to the number of tenants (3, 12 and 48: 0.29 M, 2.55 M and
  10.41 M).
- `proc_pipe` +2.52% is not F2's. It enters no trace, and ten alternating
  runs of each binary overlap: 9,900,891–10,379,728 before and
  9,737,845–10,184,786 after.

**The added gates** (§6.18, whole-run instructions against 477cfbd5, at most
+0.5%):

| Program | Before | After | Change |
|---|---:|---:|---:|
| `d2` | 1,505,964,177 | 1,512,313,166 | +0.422% |
| `p` | 1,003,446,918 | 1,006,370,875 | +0.291% |
| `d2_20` | 990,950,657 | 991,625,460 | +0.068% |
| wide ring, 4 returns and 3 pushes | 427,762,130 | 382,345,264 | −10.617% |

Measured by @gentle-magpie in its shadow of the same source: guard-to-native
entries 99,926 → 99,847 on `d2` and 99,926 → 99,846 on `p`, 99.9% where the
gate asks for 99%; no native link lost on the ten glue rows; and the
continuations at `tick:14`, `reap:3` and `main:132` settle after six aborted
attempts each, with no map probe after that. Its mutations of the restore,
the motion and the continuation hook each failed a test.
