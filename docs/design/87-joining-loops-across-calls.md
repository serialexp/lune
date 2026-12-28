# 87 — Joining loops across returns and calls — Design

Status: Phases 0–5 landed (2026-12-08) — all design questions settled (Bart
2026-11-11 and 2026-12-08): Shape A (LuaJIT's), Q2 = (R-b) caller-keyed
cross-proto silent regions, Q4 v1 = `1R1C` (incl. `RBBC`) + `1R0C` +
fixed-callee dynamic returns (`return f(...)`), `--glue-census` available in
all builds behind its runtime flag, `min_useful = 8` kept until revisited
after doc 87. Phases 0–5 (census, seam trim, Phase 1–4 core + silent rings,
and Phase 5a/5b/5c widening to `while`/`repeat`/generic `for`, multi-frame
`kR mC`, and polymorphic `glue_caller_next` multi-site callers) have all
landed on `master`.
Owner: Bart
Last updated: 2026-12-23

## Implementation status

Tracking the gap between this design and what's on the main branch.
Tick items as they land; move whole sections to "done" once everything
inside them is checked.

### Done

- [x] **Research round.** LuaJIT's mechanism (`lj_record_ret`,
  `rec_loop_jit`, its trace list on the probe and on `records_script`),
  and mahina's machinery as it stands: continuation arming, exit
  attachability, the one-shot kinds, frame links, regions (§3, §4).
- [x] **Probe and baseline.** The two-function ring of §2.1 at four trip
  counts on tier 0, the JIT and LuaJIT, and a callgrind split of one
  round (§2.2).
- [x] **Prerequisite fix: an admitted region no longer turns off native
  frame motion and the one-shot lane** (§4.4; doc 54 "Episode descent
  gate", follow-up of 2026-11-11). `fib(30)` after a linked 300×300 nest:
  10,092 M instructions → 1,017 M.
- [x] **Q1 — the shape: A, one glue trace whose frames move at its end**
  (§5.2; Bart, 2026-11-11).
- [x] **Q3 — the seam is trimmed before the join** (§5.6; Bart,
  2026-11-11). The work is the "Seam" bullet below.
- [x] **Q5 and Phase 0's row — the probe is a bench.**
  `bench/loop_ring.lua` with two rows, `loop_ring` (20,000 rounds of 64
  trips) and `loop_ring_16` (80,000 of 16), and their hashgate rows. All
  three modes and LuaJIT agree.
- [x] **Seam — a loop visit from tier 0 costs less** (§5.6, follow-up of
  2026-11-11). Exit facts computed once per trace, a native call with
  nothing deferred settled inline, the chain exclusion built only where a
  chain is driven, and the loop lane (`Vm.enterLoopLane`).
  `loop_ring` 150.7 M → 113.1 M instructions (−25.0%), `loop_ring_16`
  457.1 M → 306.5 M (−32.9%).
- [x] **Phase 0 — the glue census** (§8, follow-up of 2026-11-12,
  refreshed 2026-12-08 after doc 88 + string `==` + `nsieve-bit-fp`). What
  tier 0 does between one loop's trace and the next, counted in a
  `-Djit-debug` build under `--glue-census`, and tabulated over the board
  by `just glue-census`. It replaces the counters §8 first listed, which
  count machinery Phases 1 and 2 have yet to build and land with them.
- [x] **Review round** (2026-12-08). All six §11 claims checked against
  the current source; findings recorded in §11 (catches: dynamic
  `all_results` arg spans break adjacency even for non-vararg callees;
  cross-proto frame rewrite must update or invalidate `frame.code_cache`;
  `NativeSeedCtx.proto` and `ExecState` reload on frame change; `u16`
  slots fit via a `caller_base_shift` on `TraceCode` with coarse deopt).
- [x] **Q2 — regions on a ring** (Bart, 2026-12-08): **(R-b)**,
  caller-keyed cross-proto regions that promote to silent (rowless) sets.
  No throwaway `(R-a)` marker-row path.
- [x] **Q4 — v1 scope** (Bart, 2026-12-08): numeric `for` at both ends,
  covering `1R1C` (any caller back-edges up to `loopunroll`, incl.
  `RBBC`), `1R0C` (returning straight into a caller's traced loop), and
  fixed-callee dynamic returns (`return f(...)`).
- [x] **`--glue-census` in all builds** (Bart, 2026-12-08): moved behind
  the runtime `trace.glue != null` check in every build (`just glue-census`
  uses ReleaseFast directly; `trace_glue_census_test.zig` runs in `just test`).
- [x] **Phase 1 — cross-frame glue recording, finalization, tier-1a execution,
  and `--jit-stats` counters** (2026-12-08): `TraceKind.glue` + `GlueMeta` +
  `LinkKind.glue_pop`/`glue_call` + `InputKind.caller_upvalue`, caller-base
  slot addressing with synthetic seed slot shifting when target callee is wider,
  bounded `continuationReachesReturn` + `callerReachesGlueTarget` gates,
  iteration-closing `.link` continuation loop-done seeds, fixed-callee dynamic
  `return f(...)` support, tier-1a execution (`selectRunnableGlue`/`execGlueFlushed`),
  `glue (doc 87):` `--jit-stats` counters, and 10 parity/counter tests in
  `src/interp_glue_test.zig` (`just test`, `-Djit-debug`, `just hashgate`
  207/207 ReleaseFast + Debug).
- [x] **Phase 2 — the join runs natively, with the runtime moving the frames**
  (`6bb6381`, 2026-12-08): native compilation of Shape A glue traces (`nativegen.zig`),
  C-ABI episode-boundary entry wall (`nativeGlueEnterFn`) + `.link` frame-motion
  callout (`nativeGlueMoveFn`) under the `(R-c)` blackout gate, `armGlueLoopDoneLink`
  and `armGlueTerminalLink` (with `glue_stats.arms`), `consumeGlueBurst` /
  `tryRunGlueNative`, `glue_waiting` target-loop wake-up on commit, and
  `href.aux` synthetic seed shifting fix. `loop_ring` (20000 × 64) 113.1 M →
  **71.62 M** instructions (-36.7%, -52.5% vs pre-doc-87), `loop_ring_16`
  (80000 × 16) 306.5 M → **144.69 M** instructions (-52.8%, -68.3% vs
  pre-doc-87).
- [x] **Phase 3 — the frames move in machine code** (`79a3c7c`, 2026-12-08):
  deleted `nativeGlueEnterFn` / `nativeGlueMoveFn`; inline x86-64
  `emitInlineGlueEnter` and `emitInlineGlueMove`; `loop_ring` → **67.34 M**,
  `loop_ring_16` → **127.51 M**.
- [x] **Phase 4 — regions on a ring** (`ff338d5`, 2026-12-08): `(R-b)`
  caller-keyed cross-proto silent regions + spanning doc-88 residency;
  `loop_ring` → **61.96 M** (31 entries), `loop_ring_16` → **104.79 M** (89
  entries, 714 instrs/round marginal).
- [x] **Phase 5 — widen** (`79dac39`, `4bd7edd`, `9fef6c6`, `3fbd229`,
  2026-12-08):
  - **5a (`79dac39`):** `while`, `repeat`, and generic `for` (`tfor_loop`) at
    both ends, attaching via doc 56/58 `.exit_side` adapters and promoting
    `while`/`repeat` glue rings to `(R-b)` silent sets (`while_ring` 20k×2×64:
    80.51 M instrs, 48 entries, 39,896 fused exit-side hops).
  - **5b (`4bd7edd`):** multi-frame `kR mC` glues (`1..4` pops, `0..3` pushes:
    `2R1C`, `1R2C`, `2R2C`, `3R2C`, ...), unified finalize slot rebase,
    inline multi-pop/multi-push x86-64 walls & frame motion, and
    `writableAbsBase()` + `glue_max_open_upval_slot` open-upvalue safety
    (`2r2c_ring` 20k×2×64: 79.70 M instrs, 39,993/39,994 native glue hits).
  - **5c (`9fef6c6`):** polymorphic `glue_caller_next` dispatch chain on
    `caller_miss` (`ArmKind.glue_caller_next`, trailing `slots` cell resetting
    to `glue_prologue_fail` on teardown, silent-prefix parent recovery, and
    `glueCallerChainContains` silent-set validation); eliminates ping-pong on
    multi-site helpers and promotes polymorphic rings to silent (`poly_2site`
    20k×2×64: 62.29 M instrs, 30 entries, 39,996/39,997 hits, 1 caller miss).
  - **Follow-up (`3fbd229`):** moved `route_upvalue_reads` / `route_global_reads`
    memo seeding into `startRecording` so continuations and glues retry after
    `.global_mutable`/`.upvalue_mutable` (unlocking `globals_script`'s `reap`
    `2R1C` glue: `runs=3046`).
- [x] **A glue pushes plain calls' frames, and lays them where tier 0
  does** (2026-12-23). Two bugs. The recorder kept the callee of each depth
  in a list of its own, which a metamethod's frame never wrote: a glue
  ending in a handler's loop could take the frame for an earlier plain call
  and read its closure from a register that held a number (a segfault on
  both tiers). `buildGlueMeta` now reads the live frame images, refuses a
  handler's or a protected call's frame, and the list is gone. And the
  native push laid each frame at its caller's window end, where tier 0 lays
  a `__call` handler one slot higher when the shifted arguments pass that
  end; it now uses the `base_off` the recorder wrote, as tier 1a did. Tests:
  "doc 87: a glue pushes …" in `src/interp_glue_test.zig` and
  `src/trace_recorder.zig`.

### Outstanding
- [ ] **Seam, left open** (§5.6 follow-up, "What the trim leaves"): a
  lean arm for the exits of `while`, `repeat` and generic `for` loops,
  and whether the patched entry's bar of 8 iterations should move now
  that an entry is cheaper.
- [ ] **Defer: vararg frames, `pcall`'d frames, multiple-result returns
  (`all_results`), coroutine boundaries.** Each declines to tier 0, as
  doc 54's pop does today.

## 1. Why this exists

A common program shape is an outer loop that calls helpers, each of which
runs a loop of its own:

```lua
for round = 1, N do
    total = total + carried(inv) + owed(inv)   -- each has `for i = 1, #inv`
end
```

Each helper's loop gets a trace. Nothing connects the end of one loop to
the start of the next. Between them the program leaves native code,
returns, runs the caller, calls, runs the callee's first instructions, and
enters the next loop's trace through the dispatcher. On the probe below
that costs 4,955 instructions a round against 2,426 for the two loops
themselves. LuaJIT spends 231.

`records_script` (doc 85 §7) is this shape with four helpers. TODO.md
carries three entries that are cases of it: "Nothing joins a loop to the
next one across a return and a call", "A short loop in a function is
entered from tier 0 on every call", and the heapsort entry "A short loop
in a function called from a loop".

This doc is the contract for joining those loops: what is recorded, where
the frames move, and what the region and ledger machinery must learn.
Rule Z-8 asks for a design doc before any new arm kind or mediation
layer; §4.1 is the ladder's answer (no arm kind can express the
transition today).

## 2. Evidence

### 2.1 The probe

```lua
local N = tonumber(arg and arg[1]) or 20000
local TRIPS = tonumber(arg and arg[2]) or 64
local data = {}
for i = 1, TRIPS do
    data[i] = i % 13
end
local function sum(t)
    local s = 0
    for i = 1, #t do
        s = s + t[i]
    end
    return s
end
local function weigh(t)
    local s = 0
    for i = 1, #t do
        s = s + t[i] * i
    end
    return s
end
local check = 0
for round = 1, N do
    check = (check * 31 + sum(data) + weigh(data)) % 1000000007
    data[round % TRIPS + 1] = round % 13
end
print(check)
```

`perf stat`, user instructions, 6f34c37 with §4.4's fix. Every row runs
1.28 M iterations of each loop; only the number of rounds changes.

| trips | rounds | tier 0 | JIT | LuaJIT |
|---|---|---|---|---|
| 4 | 320,000 | 1,042.3 M | 69.4 M | 94.3 M |
| 16 | 80,000 | 638.2 M | 456.1 M | 38.6 M |
| 64 | 20,000 | 537.2 M | 150.5 M | 24.7 M |
| 256 | 5,000 | 512.0 M | 74.0 M | 21.2 M |

The three lower rows are linear in the number of rounds, so they split
into a cost per round and a cost per iteration:

| | per round | per iteration |
|---|---|---|
| tier 0 | 1,681 | 197 |
| JIT | 5,094 | 19.0 |
| LuaJIT | 231 | 7.8 |

- **The JIT pays three times what tier 0 pays for a round's glue.** At 16
  trips it is 71% of tier 0's whole run.
- **At 4 trips there is nothing to join.** main's loop root records
  through both calls and unrolls both loops (`loopunroll` is 15), and the
  round costs 217 instructions, under LuaJIT's 295. The cliff is between
  15 and 16 trips.
- **The per-iteration gap (19.0 against 7.8) is a different subject**
  (codegen of the loop body) and is not this doc's.

### 2.2 Where a round goes

Callgrind on an `x86_64_v3` ReleaseFast build of cea1955 with the fix
(valgrind has no AVX-512), 64 trips, the difference between 6,000 and
2,000 rounds divided by 4,000. Self cost.

| where | instructions per round |
|---|---|
| machine code of the two loop traces (126 iterations) | 2,426 |
| `Vm.enterSelectedTrace` | 1,146 |
| receipt, provenance and arming helpers it calls | 1,341 |
| tier-0 handlers | 2,468 |
| total | 7,381 |

The helpers, largest first: `TraceCode.anchorSourceInstr` 260,
`driveDispatcherSilentResult` 154, `maybeArmContinuation` 136,
`guardExitPc` 128, `settleNativeCallProvenance` 94,
`isSourceBranchGuardExit` 86, `onCallEntryTraced` 82,
`captureNativeCallProvenance` 60, `drainSilentResult` 52,
`hasNativeLoopDoneLink` 50, `continuationReachesEnclosingBackEdge` 46.

Tier 0 runs the glue (`opCall` 501, `opForPrep` 410, `opRet` 314 and the
straight-line code) and one iteration of each loop: the trace's loop-done
exit is taken before the final iteration is committed, so tier 0 replays
it.

So a round is one third loop bodies, one third dispatcher (about 1,240
per visit to a loop), and one third tier 0.

### 2.3 `records_script`

20,000 rounds, four helper loops of 64 trips, 9,221 M instructions on the
JIT against 853 M on LuaJIT. `--jit-stats` on 6f34c37 with the fix:

- 37.1% of cycles in tier-0 loop bodies with no trace (`owed`, `tags`
  and `count` do not record; doc 85 §7.3 and TODO.md list why);
- 28.3% outside loops;
- 12.5% in the steering seam (99,965 ledger walks at ~2,830 cycles);
- 20.4% in native code.

**The join is not the largest share of this row today.** The loops that
do not record are. The join's share grows as they start recording: each
one that does adds a seam per round.

## 3. What LuaJIT does

On the probe, five traces:

```
[TRACE   1 ring2.lua:4 loop]
[TRACE   2 ring2.lua:9 loop]
[TRACE   3 ring2.lua:16 loop]
[TRACE   4 (2/3) ring2.lua:12 -> 3]
[TRACE   5 (3/3) ring2.lua:19 -> 2]
```

Traces 2 and 3 are the two loops. Trace 4 starts at the exit of `sum`'s
loop, returns into main, runs main up to the call of `weigh`, enters it
and stops at its loop with a link to trace 3:

```
---- TRACE 4 start 2/3 ring2.lua:12
0001    num SLOAD  #3    PI
0003 >  p64 RETF   proto: 0x708ef7a63a70  [0x708ef7a63b78]
0004 >  num SLOAD  #12   T
0005    num ADD    0004  0001
0006 >  fun SLOAD  #6    T
0007 >  tab SLOAD  #4    T
0008 >  fun EQ     0006  ring2.lua:14
0009    int ALEN   0007  nil
0010 >  int LE     0009  +2147483646
0011 >  int GE     0009  +1
0012    num CONV   0009  num.int
---- TRACE 4 stop -> 3
```

Trace 5 does the same from `weigh`'s exit, passes main's own back-edge on
the way, and links to trace 2. main's loop has no trace. On
`records_script` the ring has four loops and four such side traces
(`25 (3/3) :112 -> 4`, `28 (13/3) :123 -> 5`, `27 (5/3) :134 -> 6`,
`10 (6/1) :143 -> 3`).

The mechanisms, in `lj_record.c`:

- **A return below the start frame is a guard.** `lj_record_ret` at
  `framedepth == 0` in a side trace emits `IR_RETF` holding the caller's
  proto and the return pc, bumps `J->retdepth`, shifts the result slots,
  and keeps recording in the caller. A root trace aborts there instead
  (`LJ_TRERR_LLEAVE`: a return would leave its loop).
- **A side trace that reaches a compiled loop links to it at any depth.**
  `rec_loop_jit` ends the recording with `LJ_TRLINK_ROOT`. The frame
  depth matters only when a trace wants to form a loop with itself
  (`framedepth + retdepth == 0`). A root trace that reaches an inner loop
  aborts (`LJ_TRERR_LINNER`), which is why main's loop never gets one.
- **A frame is two stack slots.** The call the side trace leaves standing
  when it links is a pair of slot stores, and the base moves by an add.
  Snapshots hold the frame links, so an exit anywhere restores the
  frames.
- **The side trace is specific to its caller.** A different caller fails
  `RETF` and grows its own side trace from that exit.

Two things do not carry over as they are. mahina's frames are `CallFrame`
records with a `call_seq` and a region context, not stack slots. And
mahina's exits are coarse: a failing guard resumes at the trace's anchor,
so a trace cannot move a frame and then fail a guard.

## 4. What mahina has today

### 4.1 The path, step by step

`--dump-aborts` on the probe at 64 trips shows every step of the path
ending a recording:

| step | what stops it | where |
|---|---|---|
| the loop-done exit of `sum`'s root | No continuation is armed: `maybeArmContinuation` wants a back-edge of the same function within 128 instructions, and the scan stops at `ret`. `exitAttachable` refuses loop-done exits (`loop_done=3`). The final iteration replays in tier 0. | `trace_link.zig`, `trace_exit_attach.zig` |
| `ret` | A recording that is not one-shot aborts `cross_frame` at a depth-0 `ret`. | `recRet` |
| main between the calls | A `.cont` is recorded at the resume pc and dies at the next loop it meets: `cont_backedge`, 6 at the inlined callee's `for_prep` and 6 at main's own `for_loop`. | doc 44 D12b |
| the call of `weigh` | The recorder inlines the callee. The only terminal that leaves by a call is a direct self-call (`self_call_interp`). | doc 44 D11 |
| `weigh`'s first instructions | Its head trace aborts at the running `for_prep` (`nyi_opcode`, 6 each for `sum` and `weigh`): a head is root-like, and a root never links. | `recForPrepLink` |
| the link into `weigh`'s root | At `inline_depth > 0` `recForPrepLink` unrolls instead of linking: the link target is resolved in the anchor's proto. | `recForPrepLink` |
| main's own loop | Its root dies unrolling the callee's loop (`loop_unroll`, 227 IR, 6 times). | `noteLoopIteration` |

Rule Z-8's ladder ends at its last step here: the exit is not armed
because no trace exists at its destination, and no trace can exist there
because every recording kind stops at one of the rows above.

### 4.2 Frame links (docs 44 and 54)

Native frame motion exists for recursion:

- A head or continuation page whose terminal is a direct self-call pushes
  a `CallFrame` inline and jumps to the head page (`.call_head`).
- A page whose terminal is a return pops inline and jumps to the
  continuation page anchored at the caller's resume pc (`.ret_cont`,
  four resume-pc slots per page).

Both are pinned to one proto. `tryArmFrameLinks` wants parent and child
anchored in the same proto. The pop's walls pin the parent frame to the
anchor proto, want the frame's `ctl` byte zero (no `pcall`), adjacent
windows, no open upvalue at or above the frame, and a fixed result
count. The episode context (`NativeSeedCtx`) treats `proto` and
`reg_capacity` as constant for the episode; a push or a pop refreshes
only the closure, the base and `call_seq`.

Frame motion "begins on, and only ever transfers among, one-shot pages"
(doc 54). The loop replay and the silent burst both panic on a
frame-motion edge. A ring breaks that premise by construction: a loop
page reaches frame motion.

Per call, today's links cost about 376 instructions on `fib(30)` (1,013 M
for 2.69 M calls), each call being a push, a pop and on average two page
entries.

### 4.3 Regions

A region is a cycle of traces of one proto, opened per activation
(`RegionKey{ region_id, activation = call_seq }`) and closed when control
leaves the loop. `resolveSuccessorAnchor` gives no edge across protos
("a known deferred refinement") and none from a one-shot trace. Region
receipts are filed by replaying ledger rows after a native burst, against
the region context current at replay time.

On the probe neither loop has a region (each is a lone root). On
`records_script` `carried` does: its root has exit-side children, and its
activation opens and closes once a round (`loop_exit=39980`).

### 4.4 The gate that was too wide (fixed with this draft)

Native frame motion and the quiet one-shot entry both asked
`RegionPolicy.receiptsInert()`, which is false from the moment any region
is admitted until its traces die. One linked loop nest anywhere turned
both off for the rest of the program. The region term is now
`noOpenActivation()` (and `receiptInertFor(trace)` for the one
loop-anchored case); doc 54 holds the argument. What still declines:
frame motion while an activation is open anywhere. A ring whose loops
have regions of their own is that case, and §5.5 is about it.

## 5. Design

### 5.1 A ring is a nest whose inner loops are in callees

Doc 15 already joins an inner loop to its outer loop inside one function:
the inner root's loop-done exit starts a continuation, which records the
outer body forward and ends with a link to the inner root. The ring is
the same picture with a return on one side of the glue and a call on the
other. The caller's frame is the one thing that stays put for the whole
ring, as the outer loop's frame does in a nest.

Call the code between one loop's last iteration and the next loop's first
the **glue**: the rest of the callee, the return, the caller up to the
next call, the call, and the next callee up to its `for_prep`. Its net
effect on the frame stack is one pop and one push, both under the same
caller frame. With adjacent windows the new callee's window starts where
the old one did.

Two shapes can carry the glue. They differ in where the frames move.

### 5.2 Shape A — one glue trace, frames move at its end

LuaJIT's shape, fitted to coarse exits.

- **Start.** A continuation recording anchored at the loop's exit pc, as
  doc 15 arms one, without the "enclosing back-edge" condition. The
  loop-done exit links to it (`loop_done_linked`), which also commits the
  final iteration natively instead of replaying it.
- **Return.** A depth-0 `ret` records a caller pin instead of aborting:
  the parent frame's proto and resume pc, a zero `ctl` byte, a fixed
  result count. The results move to the caller's registers and recording
  continues in the caller. Nothing is popped yet.
- **Caller code and the call** record as they do now; the callee is
  inlined.
- **End.** At the callee's `for_prep`, with a root compiled there, the
  recording closes with a link that also moves the frames: flush the
  sunk stores, check the walls (§4.2's, minus the same-proto pin),
  rewrite the top `CallFrame` for the new callee, advance `call_seq` and
  `tick` as a return and a call would, set the caller's resume pc, then
  enter the root with the registers `for_prep` would have left.
- **Exits.** Every guard sits before the frame motion, so a failing
  guard resumes at the anchor with the old frame intact. That is today's
  coarse exit, unchanged.
- **Addressing.** With the caller pinned, the callee's window is at a
  fixed offset above the caller's, so the trace can address both from
  the caller's base. It is the layout of a trace that starts inside an
  inlined call, except that the frame it starts in is real.
- **A second caller** fails the pin at entry and gets a sibling at the
  same anchor (doc 17's siblings).
- **The caller's own back-edge** (the last glue of a ring) is passed and
  counted against `loopunroll`, as LuaJIT's side trace does.

What has to be built: the return below the anchor in the recorder
(`recRet`, the register window, entry slots, exit snapshots and exit
locations below the anchor's base); the link at depth
(`recForPrepLink`, `driveChain`, tier 1a); the frame-moving link in both
executors; an episode context whose `proto` and `reg_capacity` change at
the link.

### 5.3 Shape B — a page per frame, joined by frame links

Doc 44's shape, widened from recursion to any call.

- **A tail page**: a one-shot anchored at the loop's exit pc in the
  callee, closing at the `ret` with today's `return_interp` terminal.
- **`.ret_cont` across protos**: the pop sequence loses its same-proto
  pin and keys on the parent's proto and resume pc.
- **The caller's `.cont` page** at the resume pc. It closes at the next
  call with a terminal for a call to another function (today's
  `call_interp` is a host call; a direct self-call is
  `self_call_interp`), and may pass its own frame's back-edge.
- **`.call_head` across protos**: the push sequence for a callee that is
  not the anchor proto.
- **The callee's head page**, which closes at `for_prep` with a link to
  the loop root instead of aborting.

Each page lives in one frame, so no register is addressed below an
anchor's base and no terminal does more than one frame motion. A guard
that fails on the caller's page resumes on the caller's page; the pop
before it stays done.

What has to be built: the two link kinds across protos (arming, the
inline sequences, the episode context); a one-shot kind anchored at a
loop exit and its `loop_done_linked` arm; a `.cont` that closes at a
call and passes one back-edge; a head that links.

### 5.4 Side by side

| | A — one glue trace | B — a page per frame |
|---|---|---|
| traces per glue | 1 | 3 (tail, caller segment, head) |
| page entries per glue | 1, plus the loop root's | 3, plus the loop root's |
| frame motion | one combined pop and push, at the link | a pop and a push, at two terminals |
| values across the glue | stay in the trace (the loop's result reaches the caller's arithmetic without a store and a reload) | stored and reloaded at each hop, with entry guards on each page |
| callers of one helper | a sibling per caller at the exit anchor | one tail page and one head page for all callers; four resume-pc slots per tail page |
| a guard failing in the caller's code | resumes in the callee, at the loop's exit, and tier 0 redoes the return | resumes in the caller |
| new recorder concepts | a return below the anchor; a link at depth; a frame-moving link | a call-out terminal; a head that links; a loop-exit one-shot |
| reuse of docs 44 and 54 | the walls and the frame-write sequences | the walls, the sequences, the link kinds and their arming |
| what recursion gains | nothing directly | cross-proto links also serve mutual recursion and any hot call that is not a self-call |
| known cost today | not built; LuaJIT's 231 per round is the same shape | 376 instructions per call on `fib(30)` with the same kind of pages, so on the order of 1,100 per round on the probe before doc 54's P3 |
| duplication | the glue trace re-records caller code that a `.cont` page may also hold | the caller segment is recorded once and shared with recursion's continuation machinery |

Both shapes need the same four things underneath: a recording that
starts at a loop's exit and leaves the function; native frame motion
between two different protos; a loop root entered from a frame native
code just pushed; and an answer for regions (§5.5).

### 5.5 Regions and the ledger on a ring

Either shape puts frame motion on a path that loop pages are on. Three
ways to account for it; the first is a subset of the other two.

- **(R-c) Inert only.** A glue link is armed only between traces for
  which `receiptInertFor` holds, and taken only while no activation is
  open (today's gate, after §4.4). The probe's ring forms. A loop with a
  region of its own (siblings, exit-side children, an inner nest) is
  entered and left through the dispatcher as now; on `records_script`
  that is `carried`.
- **(R-a) Rows carry frame motion.** Each frame motion on a ring writes
  a marker row. The replay tracks depth and `call_seq` through the
  markers (both are deterministic counters), files every loop row under
  the activation it ran in, and opens and closes activations in order.
  This is the "per-row activation identity" that doc 44 recorded as a
  non-goal. The ledger holds 32 rows, so a ring writing four rows a round
  walks every eight rounds. Rings never become silent.
- **(R-b) The ring is one region of the caller's activation.** Glue
  links become structural edges across protos. The cycle (the loops,
  their own siblings, the glue traces) is one region keyed by the
  caller's `call_seq`, whose members run one frame above their owner.
  Promotion to a silent set makes the ring rowless, as it does for a
  nest today. Owner election, the region context during frame motion
  and the close conditions all need definitions for a region that spans
  frames. Doc 47 Increment B (election on a closed cycle) is the nearest
  existing problem.

(R-a) keeps one region model and adds a row kind and replay logic. (R-b)
changes what a region is and removes the rows. They can be built in that
order or (R-b) alone.

### 5.6 The seam itself

Whatever joins loops, a loop is still entered from tier 0 whenever the
ring has not formed: the first rounds, a cold caller, a declined link, a
shape outside v1. That visit costs about 1,240 instructions on the probe
(§2.2). Doc 84 did this work for one-shot pages; doc 44 D9 left "the
loop-anchor quiet episode" as a follow-up that was never built.

Two items in §2.2's split repeat a decision that cannot change:

- `maybeArmContinuation` re-derives "no enclosing back-edge" on every
  loop-done exit: 384 instructions a round with its callees.
- `isSourceBranchGuardExit` re-derives facts about a fixed guard: 280
  instructions a round with its callees. `anchorSourceInstr`, reached
  from it and from `maybeArmContinuation`, takes 130 instructions per
  call to find a fixed guard's source instruction.

A lean loop episode is independent of the join and survives it. It could
come first, alongside, or later (Q3).

**Follow-up, 2026-11-11: the trim** (Bart: "Trim it before the join").
Four changes. None of them knows the probe; each applies to every loop
trace entered from tier 0.

- **Exit facts.** What `maybeArmContinuation` and
  `isSourceBranchGuardExit` re-derived at every exit is computed once per
  trace (`TraceCode.exit_facts`: a numeric `for`'s loop-done guard, the
  loop's own test, a source branch, the continuation seed). 4aa9f3d.
- **Inline settlement.** A native call that captured no provenance and
  deferred nothing settles with two inline tests in place of the
  capture and settle calls. 57c0c7c.
- **Lazy chain exclusion.** The list of traces a sibling chain must not
  re-enter is built at the two sites that drive such a chain
  (`ChainExclusion`), not on every entry.
- **The loop lane** (`Vm.enterLoopLane`): the loop analog of doc 84's
  one-shot lane, and the episode doc 44 D9 deferred.

The lane, step by step. A loop-patch entry (`.jfor_loop`, a `for_prep`
over one, `.jloop`) first asks `loopSettled`: `fast_block == 0`, no exec
log, no coverage. That word holds the dispatch half of the §R1-5 bypass
set and both frame-link requests, so the bypass set is known false and
`safe_to_arm` known true. `loopLaneGate` then asks for what the rest of
`enterSelectedTrace`'s prelude would otherwise handle: a compiled page,
no hash seed, no sibling arm waiting to be placed, not a stitched root.
The lane makes the native call the long form makes, in ordinary or
linked mode, with the same silent staging and exit-side permission.

One result is consumed in the lane: the entered trace ran its numeric
`for` to the end, in ordinary mode, with one ledger row, nothing captured
and nothing deferred (`loopLaneLeanDone`, a test on the raw
`NativeResult`). For that result the shared consumers reduce to the
receipt, the continuation arm and the mode choice. Every other result is
decoded and handed to the consumers the long form uses
(`consumeNativeEntryHead` and `consumeEntryResult`, extracted from
`enterSelectedTrace` so that both callers share one body), and then to
the walk tail.

So the lane decides nothing the long form does not. Three checks hold it
to that:

- `config.loop_lane` (CLI `--jit-no-loop-lane`) turns the lane off. With
  the jit-debug log on, each of the 66 board programs writes the same
  log, byte for byte, with the lane and without it.
- A test runs seven loop shapes both ways (numeric `for`, `while`,
  `repeat`, a closure-iterator `for`, zero-trip and one-trip visits, a
  branch that moves between visits, a nest) and compares output, entry
  counters and the trace cache.
- Safe builds assert the long form's own tests on every lean exit
  (`assertLoopLaneLean`).

A refused entry writes a "loop-lane refuse:" line with its reason under
`-Djit-debug`, the same line with the lane on or off.

Instructions, `--trace --jit-native`:

| | `loop_ring` (64 trips) | `loop_ring_16` |
|---|---|---|
| before (29033d3) | 150.7 M | 457.1 M |
| exit facts | 139.1 M | 410.5 M |
| inline settlement | 132.5 M | 384.3 M |
| lazy exclusion and the extraction | 129.1 M | 370.8 M |
| loop lane | 113.1 M | 306.5 M |
| LuaJIT | 24.7 M | 38.6 M |

Split as in §2.1, the JIT's cost per round fell from 5,094 instructions
to 3,224 and its cost per iteration stayed at 19.0 (tier 0: 1,681 and
197; LuaJIT: 231 and 7.8).

Callgrind as in §2.2, per round at 64 trips: 7,381 → 5,483. The
dispatcher's part went from 2,487 (about 1,240 a visit) to 664 (about
330 a visit: `enterLoopLane` 265, `onCallEntryTraced` 41,
`maybeArmContinuation` 26). The loop bodies are unchanged at 2,426, and
tier 0 runs 2,392 (`opCall` 501, `opForPrep` 330, `opRet` 314, and the
iteration tier 0 replays after each loop-done exit).

**What the trim leaves.**

- A `while`, `repeat` or generic `for` enters through the lane, but its
  exit goes to the shared consumer. Only a numeric `for`'s end has a
  lean arm.
- The lane needs the patched entry, and a loop root gets one from a
  receipt that completes `min_useful` (8) iterations (doc 20). A shorter
  visit enters through the discovery walk as before. A visit used to
  cost the JIT about 1,700 instructions more than tier 0 and now costs
  about 770; at 178 instructions saved per iteration the break-even
  moved from about 10 trips to about 4.5. Whether the bar of 8 should
  follow is not decided.
- Coverage refuses both lanes, so `--jit-stats` measures the long form.
- What remains of a round is mostly not seam: loop bodies at 19
  instructions an iteration against LuaJIT's 7.8 (codegen, §2.1), and
  tier 0's call, return and `for_prep`, which the join (§5.2) removes.

### 5.7 Determinism and replay

- The frame motion writes the `CallFrame` fields, `call_seq` and `tick`
  exactly as `opRet` followed by `opCall` would (doc 54's rule for the
  push and the pop).
- Arming and the decision to record are functions of deterministic
  counters only: the loop-done exit's hit count, as `hotexit` is today.
- A glue link is one more arm through `commitSlotMutation`; replay sees
  it as it sees every other arm.
- The ten-leg matrix must print the same with glue traces on tier 1a,
  native, and with recording on and off.

## 6. Goals

- A loop that ends, returns, and is followed by a call into another
  loop reaches that loop without the dispatcher and without tier 0.
- The probe's round costs no more than twice LuaJIT's (§9).
- Loops with regions of their own can be on a ring (after Q2).
- No change to a loop that is not followed by a return.

## 7. Non-goals (v1)

- Loops other than numeric `for` at either end of the glue.
- More than one return or more than one call in a glue.
- Vararg frames, `pcall`'d frames, `all_results` returns, coroutine
  boundaries, a callee with open upvalues at the return.
- The per-iteration cost of the loop bodies (19.0 against 7.8).
- The loops of `records_script` that do not record at all.

## 8. Phasing

Phases 0 and 1 are the same for both shapes.

- **Phase 0 — the probe row and counters (inert).** §2.1's program as a
  board row at 64 trips with its hashgate rows; `--jit-stats` counters
  for glue wants, recordings, arms, hits and declines by reason;
  jit-debug probes for each.
- **Phase 1 — a recording that starts at a loop's exit and leaves the
  function.** Arming from the loop-done exit without the enclosing
  back-edge condition; the loop-done exit links to it. Shape A: it
  records through the return and to the next loop, and runs on tier 1a
  with the runtime doing the return and the call. Shape B: it is the
  tail page, and ends at the `ret`.
- **Phase 2 — the join runs natively, frames moved by a callout.** As
  doc 44 D11 began: the helper is `opRet` and `opCall` verbatim. Shape
  A: the frame-moving link. Shape B: the two cross-proto links, the
  call-out terminal, the head that links.
- **Phase 3 — the frames move in machine code.** The inline sequences,
  as doc 54 P0–P1 did for recursion.
- **Phase 4 — regions on a ring**, per Q2. (R-c) is the gate Phases 1–3
  run under.
- **Phase 5 — widen** to `while` and generic `for`, more frames, more
  return sites.

Each phase lands behind `just test`, the jit-debug gate and the
hashgate, and is measured on the probe row.

**Follow-up, 2026-11-12: Phase 0 is a census of tier 0, not counters on
the join.** The counters listed above (wants, recordings, arms, hits,
declines) count things only Phases 1 and 2 create; before those exist
every one of them reads zero, and none of them answers Q4. What Q4 needs
is a measurement of the glue as tier 0 runs it today. So Phase 0 landed
as that, and the listed counters move to the phases that give them
something to count.

The census (`src/trace_glue_census.zig`) is fed five events by the
interpreter: a loop trace entered, a one-shot trace entered, a call, a
return, and a loop header passed on tier 0 without entering a trace.
Entering a loop trace starts a *visit*. When tier 0 is next seen in that
frame outside the loop's bytecode extent (`bytecode.loopExtentFor`), the
loop has ended and a *window* opens; it records every event until the
next loop trace is entered, as a string of at most eight letters (`R` a
return, `C` a call, `B` a loop header passed, `O` a one-shot trace) with
the kinds of loop at both ends and the frame kinds §7 names (vararg,
protected, `all_results`, a dynamic result count, open upvalues, a
native-entered or metamethod frame, the host boundary). It reads no
trace and no receipt, so it reports the same whatever the dispatcher did.

Two limits. A loop left by `break` and a loop that ran to its end look
the same (both put tier 0 past the loop's last instruction). And a
window's frame kinds are those of all its events together, which is
exact for the two- and three-event windows v1 is about and loose for the
long ones.

Where it lives is a choice that can be reversed:

- **As built: in `-Djit-debug` builds only.** The interpreter's hooks sit
  in `enterCallee`, `opRet`, the back-edge handlers and the three trace
  entries, each behind `if (comptime jitdbg.enabled)`. A normal build
  has none of them: `loop_ring` runs 113,569,897 instructions before and
  113,570,054 after, and the binary grows by 880 bytes (the flag and its
  help text). `--glue-census` in a normal build prints a warning and
  does nothing. `TraceState` grows by one pointer in every build.
- **The alternative: in every build, behind a runtime flag**, as
  `--jit-stats` is. The census is then one flag away on any binary, and
  every tier-0 call, return and gated back-edge pays a load and a branch
  whether it is on or not.

`just glue-census` builds the jit-debug binary to its own prefix and
runs `tools/glue-census.py` over every board row.

## 9. Budget (Rule 20)

The probe at 64 trips, instructions per round over the two loop bodies:

| | per round |
|---|---|
| today | 4,955 (callgrind; 5,094 by `perf stat`) |
| tier 0's own glue | 1,681 |
| LuaJIT | 231 |
| proposed ceiling when Phase 3 is in, rows still written | 460 |

The ceiling is twice LuaJIT's. A phase that leaves the probe above tier
0's 1,681 has not paid for itself and does not land as "done".

## 10. Open questions for review

- **Q1 — the shape.** A (§5.2) or B (§5.3). §5.4 lists what each
  costs and reuses.
- **Q2 — regions.** (R-a), (R-b), or (R-a) then (R-b); and whether
  (R-c) ships first as its own step.
- **Q3 — the seam.** A lean loop episode (§5.6) before the join,
  alongside it, or not now. The two repeated refusals listed there are
  small enough to fix on their own if wanted.
- **Q4 — v1 scope.** §7's list.
- **Q5 — the probe as a board row**, and at which trip counts (64 alone,
  or 16 and 64).

### 10.1 Answers, 2026-11-11

- **Q1: A.** Bart asked whether B is strictly worse. It is not on every
  line of §5.4: B shares one tail page and one head page among all
  callers of a helper, a guard failing in the caller's code resumes in
  the caller, and its cross-proto links would also serve mutual
  recursion and hot calls that are not self-calls. On the join itself A
  has fewer entries, one frame motion, and keeps values in the trace.
- **Q2: no smaller first step unless it is reused.** (R-c) builds one
  thing of its own: a refusal at the arm site ("both ends inert"), which
  (R-a) or (R-b) deletes again together with the tests that pin it. The
  episode gate it leans on (`noOpenActivation`) exists already and
  stays. So (R-c) is not a phase. The choice between (R-a) and (R-b) is
  still open, and Phase 2 arms nothing until it is made, because an arm
  without either would need exactly (R-c)'s refusal.
- **Q3: trim the seam first.**
- **Q4: not enough information.** What would answer it, per board row
  and for a script-shaped program: how many loop-done exits are followed
  by a return, by loop kind (numeric `for`, `while`, generic `for`); how
  many of those returns land in a frame that is vararg, `pcall`'d, or
  takes `all_results`; how many frames the glue would cross before the
  next loop. Phase 0's counters produce these without changing any
  behaviour.
- **Q5: as a bench.** Done (`bench/loop_ring.lua`).

### 10.2 Q4's counts, 2026-11-12

From `just glue-census` on af4f2ab plus the census (§8 follow-up), all
66 board rows, each run once under `--trace --jit-native`. A *visit* is
a loop trace entered from tier 0; a *window* is what tier 0 did from the
end of that loop to the next loop trace.

What became of 1,125,676 visits:

| | visits |
|---|---|
| the loop ended and tier 0 went on (a window) | 718,704 |
| the trace left mid-loop and tier 0 took the next trip | 106,990 |
| the frame went away under an error (all `pcall_faults`) | 299,982 |
| the function returned from inside the loop | 0 |

A window's first event:

| | windows |
|---|---|
| a loop header in the same function (the enclosing loop goes round) | 406,145 |
| a call (the function goes on) | 49,987 |
| a return | 262,572 |

**Loop endings followed by a return (the first count §10.1 asks for):
262,572.** The two probe rows are 199,994 of them. The other 62,578:
`records_script` 59,975, `scimark-fft` 2,002, `globals_script` 515,
`spectral-norm` 41, and 27 rows with four or fewer (the program's last
loop and then its end). By the kind of loop that ended: numeric `for`
261,056, `repeat` 1,000 (`scimark-fft`), `while` 516 (`globals_script`),
generic `for` 0.

**Frame kinds (the second count).** Of the 262,572 windows that start
with a return, none has a vararg frame, a `pcall`'d frame, a
native-entered frame or a metamethod's frame anywhere in it. 20,004
have a return with a dynamic result count (`return f(...)`); 19 a return
into a call that takes all results; 11 a frame with open upvalues; 31
the host boundary. Of the 242,445 that reach another loop's trace within
eight events, 6 have any of these (the `all_results` call of the three
nsieve rows, twice each).

The board cannot speak for the frame kinds it does not contain. No row
has a vararg or `pcall`'d function whose loop ends and returns
(`pcall_faults` leaves its loop by an error), and no row leaves a traced
loop by `return` from inside it. A zero here says the board has no such
program, not that programs have no such code.

**Frames crossed (the third count)**, for the 242,445 windows that reach
another loop:

| returns, calls | windows | where |
|---|---|---|
| 1, 1 | 239,967 | the probe rows 199,978; `records_script` 39,956; 33 in seven other rows |
| 1, 0 | 1,498 | `scimark-fft`: the callee's loop ends and returns into a loop of the caller that has a trace |
| 1, 2 | 499 | `scimark-fft` |
| 2, 1 | 381 | `globals_script` (`reap`'s `while`, two returns up) |
| 3, 2 | 80 | `globals_script` |
| 2, 2 | 19 | `spectral-norm` |
| 3, 3 | 1 | `records_script` |

The other 20,127 windows that start with a return do not reach a loop:
20,096 run past eight events and 31 are the program's end.

**The script-shaped row.** `records_script` has three loops with a
trace (`carried`, `configured`, `refine`), each visited once a round,
and every one of its 59,975 loop endings is followed by a return. 39,956
(67%) are the probe's two shapes, `RC` and `RBC`, between numeric `for`
loops, with none of §7's frame kinds. The remaining third is `carried`:
its return is `return math.floor(w * 8)` (a dynamic result count), and
what follows is `owed`, `tags` and `count`, whose loops have no trace
(§2.3), so the window runs on (`RCBCORBC…`) without reaching one.

**What each line of §7 leaves out, on this board.** 239,934 of the
242,445 joined windows are the two shapes §5 designs for (numeric `for`
at both ends, `RC` or `RBC`, no listed frame kind). The other 2,511, by
the first thing that keeps each out:

| | windows | rows |
|---|---|---|
| a loop that is not a numeric `for` at either end | 1,459 | `scimark-fft` 998 (`repeat`), `globals_script` 461 (`while`); 960 of these also cross more than one return or call |
| one return and no call | 999 | `scimark-fft` |
| more than one return or call, numeric `for` at both ends | 20 | `spectral-norm` 19, `records_script` 1 |
| a loop header passed in the callee before its traced loop (`RCB`, `RBCB`) | 27 | `spectral-norm` 19, `nbody` 4, the two `grid_matmul` rows 2 each |
| a listed frame kind (`all_results`) | 6 | the nsieve rows |

Three things the counts raise that §7 does not settle:

- **A glue with a return and no call.** §5 designs for a return followed
  by a call. `scimark-fft` has 1,498 windows where the loop's function
  returns straight into a loop of its caller that has a trace of its
  own. §7's "more than one return or more than one call" does not
  exclude it and §5.2 does not describe it.
- **A return with a dynamic result count.** §7 lists `all_results`
  returns among the frame kinds left out. On the script-shaped row that
  is one loop function in three, by way of `return math.floor(...)`.
  Today it costs nothing, because that window does not reach a traced
  loop anyway; it starts to cost when `owed` records.
- **The enclosing loop on tier 0.** 406,145 windows, more than all the
  returns outside the probe rows, are an inner loop that ended, its
  enclosing loop in the same function going round on tier 0, and the
  inner loop's trace entered again: `euler14-bit` 299,969, `str_gmatch`
  67,047, `scimark-lu` 15,842, `scimark-sparse` 9,999, `spectral-norm`
  5,873. No frame moves, so this is not this document's join; it is the
  nest docs 15, 16 and 47 own. It is listed here because the census
  measures it and it is the larger number.

### 10.3 Refreshed census, 2026-12-08 (post-doc 88, string `==`, `nsieve-bit-fp`)

`just glue-census` on `7505d3cf` (all 69 board rows, now including the
three doc 88 `resident_*` rows and `records_script`'s `count` loop):

- **Return-starting windows:** 670,541 (up from 262,572), of which
  650,359 reach another traced loop within 8 events and **603,855
  (92.8%)** are already v1 (`1R1C`, numeric `for` to numeric `for`, `RC`
  or `RBC`).
- **`records_script`:** 79,975 return-starting windows, **59,948
  v1-eligible (75%)** — up from 59,975 / 39,956 (67%) now that `count`
  traces after string `==` landed (`0d4a800`). The remaining 20,008 are
  still `carried`'s `return math.floor(w * 8)` (`ret_dynamic`).
- **New `resident_*` rows (doc 88):** `resident_many` 47,970 joined
  (43,973 v1 = 92%, 3,997 `RBBC` = 8%), `resident_phase` 319,962 joined
  (279,967 v1 = 88%, 39,995 `RBBC` = 12%), `resident_alternate` 19,989
  joined (100% v1 `RBC`, `self=1, same_proto=1`). All three have per-call
  regions of their own — directly relevant to Q2 (`(R-a)` vs `(R-b)`).
- **`RBBC` (two caller back-edges, still `1R1C`):** 43,992 windows
  across `resident_many` and `resident_phase` (nested `for round` /
  `for k` in the caller). Shape A naturally handles any number of caller
  back-edges up to `loopunroll`, without extra frame motion.
- **`scimark-fft` and `globals_script`:** unchanged (`scimark-fft`
  1,997 joined: 999 `1R0C` + 998 `repeat>for`; `globals_script` 461
  joined: `while>for`).

## 11. Claims verified in review round (2026-12-08)

Each claim checked directly against `7505d3cf`:

1. **Callee window adjacency (`frame.base == parent.base + parent.proto.num_registers`):**
   *Partially false — requires a runtime wall at return.*
   `interp.zig` `enterCallee` computes
   `callee_base = @max(base + st.proto.num_registers, base + a + 1 + nargs)`.
   A fixed-arg call always fits in the caller's window, so adjacency
   holds statically on the push side; **however**, a dynamic
   `all_results` call (`f(g())`) can place `callee_base` past
   `parent.base + parent.proto.num_registers` even when `f` is
   non-vararg. Shape A's return wall must check
   `frame.base == parent.base + parent.proto.num_registers` explicitly,
   and the push wall must check `base + new_callee.num_registers <= reg_capacity`.
2. **`loop_done_linked` commits the final iteration for any child:**
   *Confirmed (with gate widenings).*
   `nativegen.zig` + `nativegen_emit.zig` (`emitLinkedLoopDoneSnapshot`)
   commits sunk stores and loop-done register writes purely from
   `NativeResult.linked_loop_done != 0` and `t.linkedLoopDoneEmitted(ei)`,
   agnostic to the child's body. Only `computeNativeLoopDoneLink`,
   `resolveLoopDoneCont`, `armLoopDoneLinkTo`, `promotedEdgeFromLink`,
   and `replayLedger`'s `.loop_done_linked` arm currently filter on
   `child.instrs[len - 1].op == .link` and widen cleanly for a glue
   terminal. Peeled traces and unsupported post-guard tails already set
   `linked_loop_done_ok = false` and stay mode-0-always.
3. **Completeness of tier-0 call/return side effects:**
   *Catch found: `CallFrame.code_cache` / `code_cache_gen`.*
   `opCall` / `opRet` emit no safepoints directly (`exec_log` /
   `descent_ok` already keep replay/recording off native frame motion),
   and skipping `onCallEntry` / `onRetResume` / `tickCallEntry` matches
   doc 54's inline self-call contract (deterministic via
   `descent_budget`). **However**, `pushFrameImage` populates
   `frame.code_cache` and `frame.code_cache_gen` for the callee's proto.
   Doc 54 self-calls left `code_cache` valid only because
   `old_proto == new_proto`; a cross-proto rewrite MUST update
   `code_cache` or zero `code_cache_gen` so tier 0 never dispatches the
   old callee's bytecode on the new callee's frame.
4. **Changing `proto` and `reg_capacity` mid-episode on `NativeSeedCtx`:**
   *Partially false — `reg_capacity` is already constant, `proto` is not.*
   `NativeSeedCtx.reg_capacity` is `vm.regCapacity()` (the whole VM
   stack slab), so it never changes across frames. **`ctx.proto` DOES
   change**, and post-episode consumers (`enterLoopLane`,
   `enterSelectedTrace`, `consumeNativeEntryHead`, `consumeEntryResult`,
   `replayLedger`) currently pass entry `proto`/`closure`/`regs`/`base`
   by value and return `.resume_tier0` assuming `ExecState` still holds
   the entry frame. Like `consumePushedDescent`, a cross-proto episode
   must update `ctx.{proto,closure,base,call_seq}` on each move (so
   `nativeSeedFn` / `liveEpisodeProto` stay coherent) AND return a
   frame-reload directive so `ExecState` (`st.proto`, `st.closure`,
   `st.code`, `st.regs`) reloads from `vm.frames[vm.depth - 1]`.
5. **Shape A caller-base addressing vs exit snapshots and `u16` slots:**
   *Fits `u16` slots via `caller_base_shift`, with coarse-only exits.*
   `entry_slots`, `EntryGuard.slot`, `SnapshotSlot.slot`, and
   `SlotStore.slot` are all unsigned `u16`. Addressing from the caller's
   base (`caller_base = callee_base - caller_nreg`) keeps caller slots
   in `[0, caller_nreg)` and both old/new callee slots in
   `[caller_nreg, ...)`, so every slot stays non-negative `u16`.
   `TraceCode` adds `caller_base_shift: u16` (0 for normal traces) plus
   `caller_proto` / `caller_resume_pc` so `matchesFingerprint`,
   `irinterp`, `nativeSeedFn`, and the native glue prologue (after the
   caller-pin + adjacency wall) shift `regs` by `-caller_base_shift` and
   shift back `+caller_base_shift` on deopt or on entering the next
   callee's loop root. Doc 56 sparse `exit_snapshots` assume
   `register_count == anchor.proto.num_registers` and anchor-proto PCs,
   so caller-frame guards remain `off_frame` / non-attachable (coarse
   deopt to the callee exit pc, with all stores sunk to the link).
6. **(R-a) deriving `call_seq` from marker rows mid-ring:**
   *Confirmed, provided `entry_next_call_seq` is captured at burst start.*
   Because `call_seq` increments monotonically from `vm.next_call_seq`,
   capturing `entry_next_call_seq` alongside `entry_call_seq` and
   `caller_call_seq` lets `replayLedger` reconstruct every row's exact
   activation token forward through marker rows and assert equality with
   `frames[depth - 1].call_seq` at burst end. Note the performance
   consequence (Rule #20 / §9 budget): under `(R-a)`, rings never go
   silent, so `LEDGER_CAP = 32` forces a `replayLedger` bounce every 8
   rounds on `loop_ring` (4 rows/round) and every 4 rounds on
   `records_script` (8 rows/round) — ~350–1,000 instructions/round of
   permanent ledger-walk tax, competing with §9's 460-instruction budget
   and keeping the doc 88 `resident_*` rows out of silence across hops.

## 12. Implementation log (2026-12-08)

Bart resolved the remaining open questions on 2026-12-08: **Q2 = `(R-b)`**
(caller-keyed cross-proto silent regions, no throwaway `(R-a)` marker-row
path per Rule Z-7); **Q4 v1 scope** = numeric `for` at both ends covering
`1R1C` with any number of caller back-edges up to `loopunroll` (`RC`, `RBC`,
`RBBC`, …), `1R0C` (returning straight into a caller's traced numeric `for`),
and fixed-callee dynamic returns (`return f(...)`); `--glue-census` moved
behind a runtime flag in all builds.

- **Phase 1 (`a4fbee5`) — Shape A glue recording & tier-1a execution:**
  `TraceKind.glue`, `GlueMeta`, `LinkKind.glue_pop`/`glue_call`,
  `InputKind.caller_upvalue`, caller-base addressing (`anchor_abs_base =
  caller_base`), fixed + fixed-callee dynamic `return f(...)`, bounded
  `continuationReachesReturn` + `callerReachesGlueTarget` admission scans,
  tier-1a glue execution & chaining, `glue (doc 87):` `--jit-stats`, and 10
  parity/counter tests in `src/interp_glue_test.zig`. Gated (`just test`,
  `-Djit-debug`, `just hashgate` 207×2).
- **Phase 2 (`6bb6381`) — native glue compilation with C-ABI frame motion:**
  `nativegen.zig` glue codegen with `nativeGlueEnterFn` / `nativeGlueMoveFn`
  under `(R-c)`, `armGlueLoopDoneLink` + `armGlueTerminalLink`,
  `glue_waiting` target-loop wake-up on commit (closes rings on round 2),
  `consumeGlueBurst`, `native_flushed_to_post` guard, `href.aux` synthetic
  seed-slot shifting (`trace_finalize.zig`), `offsets_x64.inc` refreshed.
  ReleaseFast `--trace --jit-native` (`perf stat`):
  - `loop_ring` (20000 × 64): **113.1 M → 71.62 M instructions** (-36.7%;
    -52.5% vs pre-doc-87), 2,525 entries (`arms=4 runs=39972 hits=39971`).
  - `loop_ring_16` (80000 × 16): **306.5 M → 144.69 M instructions**
    (-52.8%; -68.3% vs pre-doc-87), 10,038 entries (`arms=4 runs=159950`).
- **Phase 3 (inline x86-64 walls & frame motion):** deleted
  `nativeGlueEnterFn` and `nativeGlueMoveFn` (removed from
  `tools/check-jit-boundaries.py`); emitted `emitInlineGlueEnter` (~30
  x86-64 instrs) and `emitInlineGlueMove` (~28 instrs `1R1C` / ~16 instrs
  `1R0C`) directly in `src/nativegen_emit.zig`; published `ctx.glue_ok` and
  `ctx.unicode_pinned` in `prepareNativeEpisode` and kept exact cold-path
  `glue_stats.declines.*` via `noteGluePrologueDecline`. ReleaseFast
  `--trace --jit-native` (`perf stat`):
  - `loop_ring` (20000 × 64): **71.62 M → 67.34 M instructions** (-6.0% vs
    Phase 2, -40.5% vs seam trim, -55.3% vs pre-doc-87; 16.57 M cycles,
    4.09 ms; ~934 instrs/round over loop bodies vs tier 0's 1,681/round;
    2,506 entries capped by `LEDGER_CAP = 32` ÷ 4 rows/round = 8 rounds).
  - `loop_ring_16` (80000 × 16): **144.69 M → 127.51 M instructions**
    (-11.9% vs Phase 2, -58.4% vs seam trim, -72.1% vs pre-doc-87; 28.31 M
    cycles, 5.96 ms; 10,005 entries).
  - Gated: `just test` (3,149 tests + `fmt-check` + `check-jit-boundaries` +
    `capi smoke` + `release-lib`), `-Djit-debug`, `just hashgate` (207×2).
- **Phase 4 — `(R-b)` caller-keyed cross-proto silent regions:**
  `RegionDef.caller_keyed` and `RegionPolicy.caller_context` (keying cross-frame
  `1R1C` glue SCCs — including same-proto self-rings — on the invariant parent
  frame `(depth - 1, call_seq)`); `resolveSuccessorAnchor` emits glue
  `.link_terminal` edges into topology discovery (stripping oversized glue
  SCCs `> PROMOTION_SIG_CAP` in a second Tarjan pass so inner per-proto cycles
  like `resident_many`'s 12 doc-88 resident sets stay intact);
  `emitSilentSite` enabled on glue `.link` terminals; `emitInlineGlueEnter`
  permits `1R1C` in pure silence (`ledger_len == 0`) and under a `caller_keyed`
  activation (`glue_ok >= 1`) while declining after a reporting suffix begins
  (`silent_active != 0 and ledger_len != 0`) so downstream resident sets are
  not poisoned; `drainGlueSilentPrefix` + `consumeGlueBurst` caller-keyed
  accounting, promotion, and intermediate-handoff / exit-side continuation
  strike suppression; `maybeArmGlueAfterDispatcherBurst` unlocks glue arming
  after silent/multi-row bursts; `offsets_x64.inc` refreshed (+16 bytes); 4 new
  Phase 4 tests in `src/interp_glue_test.zig`. ReleaseFast `--trace
  --jit-native` (`perf stat`):
  - `loop_ring` (20000 × 64): **67.34 M → 61.96 M instructions** (-8.0% vs
    Phase 3, -45.2% vs seam trim, -58.9% vs pre-doc-87); **31 trace entries**
    (down from 2,506 in Phase 3 / 40,000 pre-doc-87), `link fused:
    loopdone=39913`.
  - `loop_ring_16` (80000 × 16): **127.51 M → 104.79 M instructions** (-17.8%
    vs Phase 3, -65.8% vs seam trim, -77.1% vs pre-doc-87); **89 trace
    entries** (down from 10,005 / 160,000), `link fused: loopdone=159907`.
    Marginal round cost (60k-round delta): **714 instructions/round** (vs
    5,094 pre-doc-87, 3,224 post-seam-trim, 1,681 tier 0 — 2.35× faster than
    tier 0's glue; 7.1× faster than pre-doc-87).
  - `resident_alternate`: **58.05 M instructions**, `trace entries: 4,029 →
    2,033`, `link fused: loopdone=3994`, `resident=1`.
  - `resident_many`: **650.60 M instructions**, `resident=12` intact.
  - `records_script` (20000): **7,950.5 M instructions**, `trace entries:
    1,439,467 → 1,419,458`, `glue: arms=4 runs=19970 hits=19970`, `resident=2`.
  - Gated: `just test` (3,153 tests + `fmt-check` + `check-jit-boundaries` +
    `capi smoke` + `release-lib`), `-Djit-debug`, `just check-release-lib`,
    `just hashgate` (207×2 ReleaseFast & Debug).
- **Phase 5a (`79dac39`) — `while`, `repeat`, and generic `for` (`tfor_loop`)
  at both ends:** widened `isGlueAttachableLoopExit` (preserving
  `!continuationReachesEnclosingBackEdge` so nested `while` loops inside `for`
  stay on normal doc-58 exit-side continuations), `computeGlueSeedWith`,
  `callerReachesGlueTarget`, `routeExitSide`, `armExitSide` (compiling glue
  children before arming), `reviveExitSideForAnchor` wakeup on `glue_waiting`,
  `recLoopLink` / `recTForLoop` (`tryGlueCloseAtLoop` + `TForEntryView`), and
  4 Phase 5a tests in `src/interp_glue_test.zig`. ReleaseFast `while_ring`
  (20,000 × 2 `while` helpers × 64 trips): **80.51 M instructions** (18.70 M
  cycles, 4.44 ms), **48 trace entries**, `exit-side fused hops=39896`,
  `glue: arms=4 runs=39979 hits=39978`. Gated (`just test`, `-Djit-debug`,
  `just check-release-lib`, `just hashgate` 207×2).
- **Phase 5b (`4bd7edd`) — multi-frame `kR mC` glues (`1..4` pops, `0..3`
  pushes):** generalized `GlueMeta` (`pops[4]`, `pushes[3]`, `total_pop_shift`,
  `target_base_shift`, `target_proto`, `is1R1C()`, `flushLimit()`,
  `entrySlotBound()`), `InputSeed.caller_depth`, `ancestorChainReachesGlueTarget`
  scanning across immediate-`ret` thin wrappers, `RecordingSession` multi-pop
  recording with `writableAbsBase()` + `glue_max_open_upval_slot` open-upvalue
  alias safety, unified `trace_finalize` slot rebase stripping
  `glue_unused_shift` (including `upvalue_slot_alias`, `uvload.window`, and
  `guard_uvslot.slot`), generalized `emitInlineGlueEnter` /
  `emitInlineGlueMove` (unrolled `pop_count` checks, single
  `open_upvalue_ceiling <= lowest_popped.base` wall, net `vm.depth` update,
  multi-push frame init), non-`1R1C` guard in `promotedEdgeFromLinkHeld`,
  `offsets_x64.inc` refreshed, and 4 Phase 5b tests (`2R1C`, `1R2C`, `2R2C`
  with ancestor upvalues, and open-upvalue alias abort safety). ReleaseFast
  `2r2c_ring` (20,000 × 2 leaves × 64 trips): **79.70 M instructions**
  (18.47 M cycles, 4.29 ms), `glue: arms=4 runs=39994 hits=39993`. Gated
  (`just test`, `-Djit-debug`, `just check-release-lib`, `just hashgate` 207×2).
- **Phase 5c (`9fef6c6`) — multiple return sites / polymorphic
  `glue_caller_next` dispatch:** added `ArmKind.glue_caller_next`, trailing
  `glue_caller_next_slot` + `glue_prologue_fail` default target on
  `CompiledTrace` (used by `resetTargetFor` across all four
  `NativePhysicalRegistry` teardown/disarm paths), `caller_miss` label in
  `emitInlineGlueEnter` checking `depth` and `caller_pin` before shape walls
  so mixed-shape siblings (`1R2C` + `1R0C` / `1R1C`) coexist cleanly,
  `armGlueCallerChain` (bounded `MAX_GLUE_CALLER_CHAIN = 8`, demotes silent
  set once on append so newly chained siblings join silent promotion),
  `glueCallerChainContains` in `detectPromotableSetMembers`, silent-prefix
  parent recovery on `.prologue_fail` in `consumeGlueBurst`, `offsets_x64.inc`
  refreshed (+24 bytes), and 4 Phase 5c tests (2-site silent ring, 3-site
  `while` `exit_side` chain, mixed-shape `1R2C` + `1R0C`, and middle-glue
  teardown safety). ReleaseFast `poly_2site` (20,000 × 2 call sites to one
  helper × 64 trips): **62.29 M instructions** (15.24 M cycles, 3.62 ms),
  **30 trace entries**, `glue: arms=4 runs=39997 hits=39996 declines(caller=1)`,
  100% silent across both call sites. Gated (`just test`, `-Djit-debug`,
  `just check-release-lib`, `just hashgate` 207×2).
- **General memo-seeding fix (`3fbd229`):** while profiling `globals_script`
  after Phase 5c, found `startRecording` did not seed `route_upvalue_reads` /
  `route_global_reads` (only `armWithPolicy` did), causing continuations and
  glues that read and mutate a scalar global/upvalue to abort `.global_mutable`
  repeatedly. Moved both memo seeds into `startRecording` + regression test;
  unlocked `globals_script`'s `reap` `2R1C` glue (`runs=3046 hits=47`,
  3,772.9 M → 3,757.1 M instrs). `just glue-census` post-Phase-5: `loop_ring`
  7 visits, `loop_ring_16` 6 visits, `resident_alternate` 5 opened (9,996
  continued), `records_script` 19,970 continued; remaining `scimark-fft`
  `fft_bitreverse:36` `1R0C` glue (`arms=2`) awaits outer `fft_transform`
  `repeat` root tracing (which aborts `nyi_opcode for_prep`), and
  `spectral-norm`'s `Av`/`Atv` inner loops already fuse via same-proto
  loop-done linking (`loopdone=4144`). Gated (`just test`, `just hashgate`
  207×2).

## References

- `~/Projects/LuaJIT/src/lj_record.c`: `lj_record_ret`, `rec_loop_jit`,
  `rec_loop_interp`.
- Doc 15 (nested-loop linking), doc 17 (sibling handoffs), doc 44 (call
  anchors, frame links), doc 47 (regions, the receipt tax, Increment B),
  doc 54 (inline frame motion; the descent gate follow-up), doc 56
  (exit-started side traces; "side traces leaving the anchor frame" is a
  non-goal there), doc 58 (while-done links), doc 84 (the lean one-shot
  lane), doc 85 §7 (`records_script`).
- `src/trace_link.zig` (`maybeArmContinuation`, `resolveSuccessorAnchor`),
  `src/trace_recorder.zig` (`recRet`, `recForPrepLink`,
  `noteLoopIteration`), `src/trace.zig` (`tryArmFrameLinks`),
  `src/nativegen_emit.zig` (`emitInlineSelfRetPop`),
  `src/trace_region_policy.zig` (`noOpenActivation`, `receiptInertFor`).
