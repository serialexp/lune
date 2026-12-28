# 63 — Traces call host functions directly — Design

Status: partial — prerequisites, Phases 0, 1, 2a, 2b and 2c landed, and
Phase 3's native lowering (§5.10.6): host calls in precise loop roots
record and run natively behind `Config.trace_host_calls`, which stays off
until the §8 budget is met (`min` is 368 instructions per iteration against
250; parked by Bart 2026-10-30). Loops whose carried locals are only moved
compile since the typed carried loads (§5.10.7), carried tables used as
arrays included. Phase 4 not started. Revision 6, approved by Codex and
Antigravity (confirmation round 6, receipts `docs/reviews/doc63/*-rev6.md`).
Q1–Q5 decided by Bart (2026-10-10; §9). Review history in §11–§15.
Owner: Bart
Last updated: 2026-12-24

## Implementation status

Tracking the gap between this design and what's on master. Tick items as
they land; move whole phases to Done once everything inside them is
checked. Every phase lands behind `just test`, the `-Djit-debug` gate,
`just hashgate` and `just embed-test`.

### Done

- [x] **A Lua call hashes for its code image once per closure, not per
  push** (2026-11-01, §5.10.6 after the table; Bart picked a memo on the
  closure). `Closure.code_memo` holds the image as of an `image_gen`;
  `.call` and the host's pushes fill the frame's cache from it. `two`
  1262 → 1219 a call with the flag on (1228 before its traces compiled),
  `cb` −12. JIT on: binary-trees −0.60%, spectral-norm −0.43%;
  `--trace`: co_pingpong_d150 −1.0%, recursive-fib −0.71%; tier-0 flat
  (worst +0.07%).
- [x] **The entry alias on every root, one home for a `for`'s index and
  its visible variable** (2026-11-01, §5.10.6 after "The entry alias").
  Ordinary roots bind too, and native code gives the visible variable no
  home and no back-edge store (`SlotClass.alias`). JIT on: sieve_int
  −4.1%, nsieve −3.9%, grid_matmul −3.4%, nsieve-bit −2.6%. Also fixes a
  hang the precise-only binding had on a body that starts with a loop.
- [x] **`two`'s 9 instructions a call, explained** (2026-11-01, §5.10.6
  after the table). Not a per-call cost: the steady-state slopes match to
  the hundredth with the flag on and off. The flag-on run carries a fixed
  ~1.7M instructions by call 2000, its warm-up host traces running on
  tier-1a, and the probe divides fixed costs by N. Native refused those
  traces because a bool copied into a slot before any read (the host's
  argument `on`) was refused in the write-dominated carried case; it now
  compiles (`nativegen_alloc.zig`, test in `capi_hosttrace_test.zig`).
- [x] **Decision Q1 — amend the "a host call is a trace barrier"
  commitment.** Yes (Bart, 2026-10-10). The doc 00/02 amendments land
  with Phase 2c (Docs item).
- [x] **Decision Q2 — callbacks from a trace-called or recorded host call
  run with the JIT suspended** in v1. Yes (Bart, 2026-10-10).
- [x] **Decision Q3 — leaf host functions.** Part of this plan, as Phase
  4 (Bart, 2026-10-10).
- [x] **Decision Q4 — disturbance threshold.** Like LuaJIT: a native
  stops being traced after its first disturbing call; threshold 1
  (Bart, 2026-10-10).
- [x] **Decision Q5 — multret host calls.** Deferred past v1; tracked in
  TODO.md (Bart, 2026-10-10).
- [x] **Prerequisite A — precise allocation-helper failures retry
  (pre-existing bug).** In a precise trace a failing string helper exited
  `.precise_resume` and tier-0 retried the allocation, against doc 45
  D5's "never an OOM retry" (§5.4). Fixed 2026-10-10: the allocating
  stralloc shims return a one-word `StrResult` (pointer, OOM `Status`, or
  decline), and precise traces raise the OOM as `.precise_error` in tier-1a
  (`irinterp.zig` `strFailure`) and native (the precise exit stub's
  `isStrAllocOp` split). Injected-OOM tests per helper in both tiers, plus
  a decline test. The reviews found a second pre-existing bug on the way,
  also fixed: native register liveness kept a precise snapshot's refs
  alive only to guards and `tnew`, not to every op that can exit, so a
  helper exit could flush a recycled register. It now follows
  `opMayExitInBody`, and `requiresPreciseSnapshot` covers every
  exit-capable body op.
- [x] **Prerequisite B — doc 61 Phase Q (weak trace pools, invalidate on
  sweep) lands.** Landed in `f1ea468` with follow-ups through `b462369`;
  doc 61 Phase 1 (the masked root walk) followed in `0225b4d`. §5.10.1
  records what the landed code changes for this design.
- [x] **Phase 0 — benchmark and budget.** A host-call benchmark through the
  C API, exact instruction counts, today's numbers, and the shapes in §8.
  Fix the budget. Done 2026-10-11: `bench/embed/tracecall_probe.c` and
  `tracecall.py`; numbers, the call-cost split and the fixed budget in
  §8.1. The tier-0 overhead A/Bs move to the phases whose code they
  measure: the epoch and suspension checks to Phase 1, the entry lease
  to Phase 2b.
- [x] **Phase 1 — epoch, disturbance and suspension (inert).**
  `Heap.host_epoch` bumped at every §5.6 site; `Native.disturbs`
  maintained by `callHostNative` on success and failure (§5.9);
  `TraceState.suspend_depth` honoured by every §5.9 gate. No reader of
  any of them outside tests yet. A test per site and per gate. The
  instruction-count A/B of the epoch compare and the `suspend_depth`
  checks on `bench/` and the §8.1 probe (§8). Done 2026-10-11; see
  §5.9.1. Tests are in `capi_epoch_test.zig` and `capi_suspend_test.zig`.
  - "No reader" means no guard or admission reader. `callHostNative`
    itself reads the epoch to maintain `disturbs`, in every build.
  - Six box-side readers, `mh_script_free` and VM lifecycle are now
    exempt, each argued.
  - Suspension is a `fast_block` bit, so the gates cost the `.fast` hot
    path nothing.
  - Three ungated paths the doc missed were found and gated.
  - Physical teardown waits for Phase 2b, as planned.
  - Region accounting was left ungated; the §5.9.2 amendment below
    settles it.
  - Reviewed by Codex and Antigravity (`docs/reviews/doc63/*-phase1.md`,
    dispositions in `phase1-dispositions.md`).
  - Measured cost (the `disturbs` decision below):
    - +11 instructions per pure host call;
    - +19–23 per call for hosts that call back or write;
    - up to +0.18% on stdlib-heavy tier-0 `bench/` rows.
- [x] **§5.9.2 amendment — region accounting under suspension.** No
  gate (Bart, 2026-10-20). Every path that can open, close or invalidate
  a region is unreachable while suspended, so `openRegion`, `closeRegion`
  and `invalidateRegion` assert that instead. Tested with a real open
  accumulator around a suspended loop, deep recursion and a raising
  callback, with an unsuspended control. Mutation-checked: removing the
  observer's depth rule trips the assert. If the assert ever fires, the
  fallback is to skip the observation while suspended (§5.9.2).
- [x] **Decision — the residual cost of `disturbs` counting.** Accepted
  for now (Bart, 2026-10-20). Phase 2c adds suspension to the same
  funnel and changes `opCall`'s register allocation again, so the cost
  is measured again there (Phase 2c item).
- [x] **Phase 2a — slab-coherent snapshots and the host statuses (inert).**
  The snapshot form, its validation, finalize placement rules, admission,
  both executors and both dispatcher consumers (§5.2); the status
  ordinals (§5.8). Tested with hand-built IR before any recording emits
  them. Done 2026-10-20; see §5.2.1.
  - The four §5.1 ops are declared in 2a, so the placement rule has
    something to name (Bart, 2026-10-20). Wire ordinals 93–96, mirrored
    in viz. Nothing records them.
  - They execute from Phase 2c (tier-1a) and Phase 3 (native). Until
    then tier-1a's `guard_native` always fails through S_B, and native
    admission refuses any trace containing one.
  - So the coherent-exit paths are asserted but first exercised end to
    end in 2c and 3.
  - Fixed on the way: a pre-existing bug in `nativegen_alloc`'s debug
    check, which read the undefined home of every snapshot-only slot.

- [x] **Phase 2b — GC lifetime across a callback** (part 1 landed 2026-10-28:
  the deferred physical retirement and entry leases, §5.10.2; the F1,
  recording-time collection, doomed-executing-trace and blacklist tests landed
  with Phase 2c, §5.10.5). Two pieces moved to Phase 3: publishing `executing`
  (only the native shim needs it; Bart, 2026-10-28: "add it when needed") and
  the §8.1 probe A/B of the lease (the probe's loops take no trace entry until
  the flag is on). Native constants in
  the weak pools; Phase Q's transaction split into logical invalidation
  and deferred physical work, released only when no suspension and no
  entry lease remain, at the entry wrapper or at the end of a
  recording-time host call; the published `executing` borrow; precise
  results consumed through it (§5.8, §5.10). Seeds are left above
  `stack_top` with a debug check that they survive an epoch-clean call
  (§5.5). The instruction-count A/B of the entry lease on `bench/` and
  the §8.1 probe (§8).
- [x] **Phase 2c — recording and tier-1a** (landed 2026-10-29 in three slices:
  tier-1a executes the four ops, §5.10.3; recording behind
  `Config.trace_host_calls`, default off because tier-1a is 3.5× slower than
  tier-0 here, §5.10.4; the exactly-once matrix, the `disturbs` re-measure,
  the blacklist retirement and the doc 00/02/59 amendments, §5.10.5).
  `guard_native`, `call_host`,
  `guard_host_epoch`, `host_result` (§5.1); host calls force precise
  recording (§5.3); the tier-1a arms; exactly-once tests across the ten
  equivalence legs and every route in §5.4.
  - Replace tier-1a's fail-closed `guard_native` arm and the
    `unreachable` arms for the other three ops (§5.2.1).
  - Exercise the coherent exits end to end in tier-1a: the epoch, result
    tag and failure exits write nothing and resume or raise where §5.4
    says.
  - Measure `callHostNative`'s `disturbs` cost again on `bench/` and the
    §8.1 probe once the funnel raises and lowers suspension. With
    threshold 1, `disturbs` is a sticky bit; try folding its check into
    the suspension epilogue so the pure path keeps one value live
    across the call, not two.
- [x] **Docs: doc 00, doc 02 and doc 59 amended with Phase 2c** (2026-10-29):
  a follow-up paragraph at each "a host call is a trace barrier" commitment
  (doc 00 Embedding API, doc 02 transparent recording and host-mediated
  suspension, doc 59's "unknown natives are already trace barriers").

- [x] **Phase 3, part 1 — native lowering** (landed 2026-10-29, §5.10.6).
  The four ops in nativegen: the pre-call materialization reusing the
  precise materializer, the C-ABI shim (`nativeHostCallFn`) as a body
  callout, the post-call epoch and budget checks, the `host_result` tag
  checks and loads, the coherent exits, the call-site rooting rule in
  `nativegen_alloc` (§5.7).
  - Admission's refusal of the four ops is lifted (§5.2.1); its rule that
    only they may take coherent snapshots stays.
  - The coherent materializer runs end to end: the native leg of every
    §5.4 route test makes its calls from machine code
    (`native_host_calls`), and its epoch, result-tag and failure exits
    store nothing.
  - `TraceState.executing` is published by the entry routine (from
    Phase 2b).
  - The live-only callout save (every body callout, not just this one)
    and two pre-existing bugs fixed on the way are in §5.10.6.
- [x] **Phase 3 — loops whose carried locals are only moved compile**
  (landed 2026-10-30, §5.10.7). Bart chose typed entry loads, LuaJIT's
  SLOAD typecheck: the recorder type-guards a loop-carried number copy.
  `w4`/`w8`/`w16`/`wide` and the pure-guest rotations run natively.
  Precise traces now take the widen-eviction probe (`wide` needed it).
  Extended the same day to table and string copies (`guard_table`,
  `guard_string`; native's carried-string slot takes a pinned copy), and
  bool copies (a new type-only `guard_bool`, IR op 100). Then to carried
  tables used as arrays (`a[1]`, `a[2] = …`): native re-reads the current
  table's lane, size and bases each iteration.

### Outstanding

- [ ] **Phase 3, part 2 — the budget (§8).** `min` is 368 instructions per
  iteration with the JIT (budget 250, tier-0 479). §5.10.6 splits the cost
  and lists the options. Parked by Bart (2026-10-30); a hand-written
  native shim may be revisited if the Zig one is not good enough.
  - The §8.1 probe A/B of the entry lease (from Phase 2b), with the flag
    on.
  - Turn `Config.trace_host_calls` on once the budget is met.
- [ ] **A precise host trace native refuses still runs on tier-1a**
  (§5.10.6, last paragraph). No probe shape reaches it since §5.10.7
  except `two`, until its bool argument compiled (2026-11-01); a shape
  that does wants the safety-net gate.
- [ ] **Decision — suspended callbacks run at 2.3× tier-0** (§5.10.5). The
  one disturbing call's callback (`nest`) costs 21.9M instructions against
  9.5M in tier-0: a suspended VM dispatches `.full`, and every back-edge
  takes the JIT's slow path. Three measured options are in §5.10.5.
- [ ] **Phase 4 — leaf host functions** (§5.12; Q3: part of this plan).
- [ ] **Docs.** Doc 45's error contract (the host statuses, the coherent
  snapshot); doc 61 §1 ("trace code never calls `callValue`") and Phase Q's
  F1/F3 (§5.10); doc 04 if the snapshot record is serialized (§5.2).
- [ ] **Later — host calls in optimized traces.** Depends on doc 45's
  outstanding "optimizer integration" item (precise traces leaving the
  dupe path). Not part of v1 (§7.4).
- [ ] **Later — host calls in head-anchored precise traces.** Tier-1a
  runs them today; native does not. v1 admits host calls only where
  native can follow (§3, §5.3).
- [ ] **Later — lift suspension** (episode-owned accounting) if Phase 0
  or users show nested JIT matters under trace-called hosts (§5.9).

## 1. Why this exists

Every loop that calls a host function runs on the tier-0 interpreter.
The recorder aborts at the call with `host_barrier`
(`trace_recorder.zig:4101`), the anchor gates after six aborts, and the
whole loop body, not just the call, stays interpreted.

The callback loop `for i = 1, n do s = s + host_id(i) end`, where
`host_id` is a C function returning its argument, measured by
callgrind on 2026-10-09 (instructions per iteration):

| Shape | JIT | instructions |
|---|---|---:|
| Host call | on (gated) | 740 |
| Host call | off | 664 |
| Guest function `gid(i)` | on (traced, inlined) | 15 |
| Guest function `gid(i)` | off | 833 |

A guest call in a trace is 55× cheaper than in tier-0, while a host call
never leaves tier-0 at all. The call itself (`cHostCall` plus the C
function) is about 80 of the 740. The rest is tier-0 dispatch around it:
the loop, the global lookup, the arithmetic and the call setup. All of it
would compile if the call did not end the trace.

Bart's goal for the embedding API is "option 3": compiled code calls
host functions directly. The tier-0 work (doc 62 slot hints, the gated
back-edge skip in commit ba6ce32, the private host results buffer in
commit 4fed40b) shaved the interpreted path. This doc removes the
barrier itself.

## 2. What LuaJIT does (the reference)

LuaJIT never calls anything from compiled code that might re-enter the
VM. Both of its relevant mechanisms rest on that.

- **Classic `lua_CFunction`s are never called from a trace.**
  `recff_c` is `recff_nyi` (`lj_ffrecord.c:194`): the trace either
  aborts (`LJ_TRERR_TRACEUV`, when it is shorter than `minstitch`) or
  **stitches** (`recff_stitch`): the trace ends before the call, the
  interpreter makes the call, and a new trace starts after it. The trace
  guards the callee's identity (`rec_call_specialize`,
  `lj_record.c:794`) but never emits a call to it.
- **FFI calls are leaf calls.** `crec_call` (`lj_crecord.c:1264`) emits
  `CALLXS` with a `CARG` chain. There is no state sync before the call;
  `J->needsnap = 1` makes the next guard take a post-call snapshot.
  Results have static C types and are mostly converted or boxed without
  a guard; the exception is a `bool` result that is used, which gets a
  caller snapshot (`crec_snap_caller`) and a guarded compare
  (`lj_crecord.c:1301`). The backend only marks the caller-saved
  registers clobbered (`asm_callx`, `lj_asm_x86.h:757`).
- **The leaf assumption is load-bearing.** `HLOAD`/`ALOAD`/`ULOAD`/
  `FLOAD` are forwarded across `CALLXS`, because each forwarding routine
  walks only its own store chain (`lj_opt_mem.c:168`). Only raw-memory
  `XLOAD`/`XSTORE` stop at the last `CALLXS` (`lj_opt_mem.c:839`).
  No GC step can happen inside the call.
- **Re-entry is a fatal error, not a protocol.** `lj_ccallback_enter`
  (`lj_ccallback.c:716`) checks `G(L)->jit_base` and, if a trace is
  running, prints "bad callback" and calls `exit(EXIT_FAILURE)`. To make
  that rare, the interpreter's FFI call notices when a callback ran and
  blacklists the C function from recording (`lj_ccall.c:1199`, checked
  in `crec_call` at `lj_crecord.c:1282`). That is a heuristic: a
  function that calls back only on some paths can still kill the
  process.
- **GC runs only at snapshot-backed points.** `asm_gc_check` at the
  trace head, at `LOOP` and at `GCSTEP` calls `lj_gc_step_jit`, which
  refuses the atomic phase while `jit_base` is set
  (`lj_gc.c:668`) and forces an exit when one is due. Values held in
  registers are never needed as roots on trace.

So Pall's answer for functions that may call back is stitching, and for
functions that never call back it is a plain call. mahina's host
functions are the first kind: `mh_host_fn` may call `mh_call`,
`mh_eval`, `mh_collect`, `mh_table_set`, `mh_global_set`
(`mahina.h`, "Reentrancy: you may call back into the VM"). Replicating
LuaJIT exactly gives us stitching (§7.1) plus, optionally, leaf
functions (§5.12). This doc goes further: a call that may call back,
made directly from the trace, with the trace continuing afterwards when
nothing it relied on changed. It is built on mahina's precise mode
(doc 45), which already makes an execute-once effect (`tnew`) safe
across every exit. It borrows LuaJIT's callback blacklist (§5.9), but
makes a callback from a trace a handled event instead of a fatal one.

## 3. What mahina has today

- **The barrier.** `recCall`'s `.native` arm (`trace_recorder.zig:4101`)
  records natives with a `RecordedBuiltin` tag through `recBuiltin` and
  aborts every other native with `host_barrier`. Host natives can never
  carry a tag (`host != null ⇒ recorded == null`, asserted in
  `Vm.callHostNative`).
- **One invocation funnel.** `Vm.callHostNative` (`interp.zig`) is the
  only path into a host function. Since commit 4fed40b it gives every
  host call a private result range of `Vm.host_out` and returns the
  results as a slice the caller copies out. It does not count a level of
  `native_reentry_depth`; a callback's `callValue` does
  (`interp.zig:2314`).
- **Body callouts never re-enter.** The `BodyCallout` rows
  (`nativegen_alloc.zig:1743`) are leaf helpers with a baked `*Heap`;
  `calloutMayCollect` is false for all of them, and doc 61 §1 states
  "native and tier-1a trace code never calls `callValue`, a native
  through the dispatch arm, a metamethod, or `collect`". Doc 61 Phase Q's
  fact F3 rests on that: no collection runs while trace code is on the
  stack.
- **Coarse deopt re-runs the iteration.** An ordinary trace's default
  exit is anchor-coherent: tier-0 re-executes the partial iteration from
  the anchor (doc 01, `DeoptMode.entry_replay`). Every effect an ordinary
  trace records is idempotent under that replay. A host call is not.
- **Precise mode makes execute-once effects safe** (doc 45). A recording
  that meets an execute-once effect returns `.needs_precise` and is
  re-recorded in precise mode (`trace_recorder.zig:1687`). A precise
  trace snapshots the full window at every bytecode boundary, and every
  body op carries the current boundary's snapshot
  (`trace_recorder.zig:1741`). Its exits are `.precise_resume` (resume
  tier-0 at the snapshot's pc, nothing re-run) and `.precise_error`
  (raise at the bytecode, never retried). Both executors restore the
  failing op's snapshot before either exit (`irinterp.zig:1388`,
  `nativegen.zig:2721`). Precise exits never stage slot dispatch, never
  open patch windows and never take the linked loop-done branch; links
  involving a precise page are refused at arm and at dispatch; the
  loop-done exit uses the resume materializer. `tnew` is tested
  exactly-once through all of it, in tier-1a and native.
- **Precise limits.** Every precise recording is dupe-only (no
  optimizer: doc 45's "optimizer integration" item is outstanding),
  unpeeled, with `body_start == 0`, no frame motion, no inlined calls and
  no link closes. Tier-1a also runs head-anchored precise traces
  (`interp_trace_test.zig:7140`); native admission takes only
  loop-anchored ones with a `.loop` terminal.
- **Precise traces carry heap values in machine registers.** Write-
  dominated carried slots (`local t = {}`) get a heap home
  (`nativegen_alloc.zig:515`). Flushing a slot roots its value; it does
  not take the value out of its home.
- **Native code already writes VM state and continues.** Doc 54's inline
  frame motion writes `frames[]`, `depth`, `stack_top`, `call_seq` and
  `in_flight` from native code, then keeps running. It calls nothing.
- **GC runs only at the tier-0 prologue and `mh_collect`**
  (`interp.zig:3053`, `capi.zig:597`). `guard_gc` keeps on-trace
  allocation within budget (`!gc_stress and object_count +| A <
  next_gc`, `irinterp.zig:832`), so a trace never needs a collection.
  Heap values held in native registers or spill slots are not roots;
  that is sound only because nothing on trace can collect
  (`nativegen_alloc.zig:659`).
- **Nested execution records and runs traces.** A `callValue` from a host
  function runs a bounded nested `execWithEntry` on the fast or full
  path, with no JIT gate. While a recording is active, every instruction
  tier-0 executes feeds the recorder (`interp.zig:3237`), including those
  a callback runs. The native episode state is per VM, not per episode:
  `NativeSeedCtx` (including `touched[]`, `touched_len`, `episode_gen`),
  the page-owned `LinkHitCounter`s, promoted-set summaries, and
  `TraceState.ledger_scratch`. A nested episode overwrites them and can
  retire traces (`trace_registry.zig:55`).
- **Record/replay with host functions is refused by design** (doc 59
  §3.7, E6) but not yet wired: embedding runs with effects `.off`
  (doc 59:54).

## 4. The five hazards

- **H1 — Execute once.** The call must run exactly once per guest `.call`,
  in every tier and through every exit, including helper exits, armed
  exits, the loop-done exit and the error exit.
- **H2 — The host sees the VM.** Through the C API it reads globals and
  tables (stores the trace has made must be visible), and it may write
  them, set metatables, run guest code, deflate grids or collect.
  Anything the trace relied on may be stale afterwards, and the trace
  must not write stale values back over the host's changes.
- **H3 — GC.** A collection inside the callback runs while trace code is
  on the stack. It must not free a value the trace still reads, must not
  keep alive a value tier-0 would free (doc 61's tier-identical root
  set), and must not free a trace constant out from under code that will
  run again.
- **H4 — Nested episodes.** Guest code run by the callback may record,
  run or retire traces, feed an active recording, and overwrite per-VM
  episode state the outer trace still uses.
- **H5 — Unknown results.** The recorder runs before the instruction
  executes and never sees a native's results; host result types are not
  static.

## 5. Design

### 5.1 IR

Four new ops (wire numbers appended, per the trace IR rule). For a call
at bytecode `B` the recorder emits them in this order, with nothing in
between:

```
guard_native  callee, k          ; snap = S_B (full, resume B)
call_host     site               ; snap = C_B (failure); preflush site.preflush_snap = S_B
guard_host_epoch site            ; snap = C_B1; aux = A_rem
host_result   site, 0            ; tag check; snap = C_B1
…
host_result   site, nwanted-1    ; tag check; snap = C_B1
```

`S_B` is the ordinary full-window precise snapshot at `B`. `C_B` and
`C_B1` are **slab-coherent** snapshots at `B` and `B + 1` (§5.2).

`site` indexes a per-trace, read-only table:

```zig
pub const HostCallSite = struct {
    a: u16,               // callee register; results land at a ..
    nargs: u16,
    nwanted: u16,
    b_pc: u32,            // B
    preflush_snap: SnapIdx, // S_B, materialized before the call
};
```

Nothing writes to it at run time; per-call state lives in registers,
spill slots or tier-1a locals (§5.6). The shim finds its trace through
the dispatcher's published borrow and the callee in the slab (§5.8), so
the site names neither.

`IrInstr` field use (`a`, `b`, `aux`, `snap`, `trace_ir.zig:810`):

| Op | `a` | `aux` | `snap` |
|---|---|---|---|
| `guard_native` | callee ref | `k` | `S_B` |
| `call_host` | site index | — | `C_B` |
| `guard_host_epoch` | site index | `A_rem` | `C_B1` |
| `host_result` | site index | result index | `C_B1` |

`host_result`'s expected type is its `ty`, as for any typed load.

- **`guard_native callee, k`**: `ins.a` is the callee ref, `ins.aux` is
  `k`, the snapshot is `S_B`. It passes when the callee is exactly the
  `Native` in trace constant `k` **and** that native's `disturbs` count
  is below the threshold (§5.9): one pointer compare and one byte
  compare, the native being a constant. `guard_func` cannot do this (it
  checks a closure's proto id, `irinterp.zig:747`), and `guard_builtin`
  needs a recorded tag. Comparing the object, not the C function
  pointer, distinguishes two registrations of the same callback with
  different userdata. The constant joins the trace's weak pool (§5.10).
- **`call_host site`**: calls the host function. It is an ordered effect
  root (never CSE'd, moved or removed) and it is in `isStateEffectOp`, so
  no exit after it can count as pre-effect (`exitIsPreEffect`,
  `trace_ir.zig:872`). Its `snap` is `C_B`, so both executors' failure
  handling, which keys on `ins.snap` (`irinterp.zig:1392`), takes the
  coherent path; the preflush reads `S_B` from `site.preflush_snap`
  (§5.5). Finalize checks that `preflush_snap` is the `snap` of the
  `guard_native` immediately before it. The failure exit never restores
  `S_B`: the callback may have changed the slab since the flush.
- **`guard_host_epoch site`**: exits through `C_B1` when the epoch moved
  or the remaining allocation budget is spent (§5.6). `aux` holds
  `A_rem`.
- **`host_result site, k`**: result `k`, read from the slab, with its own
  SSA identity. It loads the tag first and compares it with the type the
  recorder observed; on a mismatch it exits through `C_B1` before
  unboxing. On a match it loads the payload under that kind. Every wanted
  result gets one, with its check, used or not, so its kind is always
  concrete (never `.boxed`, which the precise flush cannot materialize,
  `nativegen.zig:774`). A result that alternates types exits; that is
  the price of a typed result, as for any guard.

### 5.2 Slab-coherent snapshots

The existing contract cannot express "the slab is already the truth":
`trace_snapshot.validate` requires a full window (`trace_snapshot.zig:247`),
native admission repeats it, and both executors restore the failing op's
snapshot before a precise exit. Writing `S_B` back after a callback
would overwrite the callback's changes with pre-call values, and could
resurrect a pointer the callback's collection freed.

A new snapshot form, **coherent**:

- `Snapshot` gains `coherent: bool`. A coherent record has `slots_len ==
  0` and `register_count == proto.num_registers`, so the dispatcher
  consumers' assertions (`interp.zig:4665`, `:4700`) hold unchanged.
  `validate` becomes: coherent ⇒ `slots_len == 0`; otherwise full window,
  as today.
- **Placement rule** (finalize rejects the trace otherwise): a coherent
  snapshot is referenced only by `call_host`'s failure exit (resume `B`)
  and by the `guard_host_epoch` and `host_result` ops of the same site
  (resume `B + 1`), and those ops are contiguous after `call_host`. So
  between the call and every coherent exit nothing runs but loads and
  compares: the slab holds the flushed window, the callback's writes and
  the results, which is exactly tier-0's state. A coherent exit is legal
  only after a preflush; a leaf site (§5.12) has one too, and differs
  only in having no `guard_host_epoch`.
- **Executors.** Tier-1a's restore loop and native's per-snapshot
  materializer write nothing for a coherent snapshot (native jumps
  straight to the family tail). Both assert the placement rule.
- **Admission.** Native admission accepts coherent snapshots on these
  sites only.
- **Schema.** If snapshot records are serialized (the decoder path the
  finalizer's comment names), the field is a doc 04 schema change and
  the replay decoder validates it the same way.

Doc 56's sparse exit snapshots are a different thing (ordinary traces,
exit adapters) and stay separate; precise consumers never see them.

### 5.2.1 As landed: Phase 2a (2026-10-20)

Inert: nothing records a host op, so no committed trace contains one.

**The ops.** The four §5.1 ops are appended at wire ordinals 93–96
(`trace_ir.zig`, `traceser_test.zig`, `viz/src/enums.ts`), with
`HostCallSite` and `TraceCode.host_sites` (owned, copied by finalize
from the recorder's `host_sites`).

- `call_host` is in `isStateEffectOp`.
- All four are in `requiresPreciseSnapshot`, and none is in
  `isSideExitGuardOp`, because their exits are not side-trace evidence.
- `tropt` treats them like `tnew`: precise-only, so unreachable.

Declaring the ops in 2a was Bart's choice (2026-10-20). The placement
rule has nothing to name otherwise.

**Snapshots** (`trace_snapshot.zig`):

- `Snapshot.coherent`, set only by `Builder.addCoherent`, which adds no
  slots and counts against `max_records`.
- `validate` requires `slots_len == 0` for a coherent record.
- `validateSparse` rejects coherent records, since they are precise-only.

**Placement** (`trace_finalize.hostPlacementValid`) is §5.2's rule made
exact. Each site is one contiguous run, `guard_native, call_host,
guard_host_epoch, host_result × nwanted`, and:

- the k-th `call_host` names site k, and every site is named once;
- `guard_native`'s full snapshot is the site's `preflush_snap` and
  resumes at B;
- `call_host` exits through a coherent snapshot resuming at B;
- the guard and the results exit through coherent snapshots resuming at
  B + 1;
- result k has `aux == k` and a concrete type;
- the callee, argument and result registers fit the window;
- no other op uses a coherent snapshot.

Host sites on an ordinary recording also refuse the candidate.

**Executors.**

- Tier-1a's restore tail and native's `emitPreciseSnapshotFlush` write
  nothing for a coherent snapshot. Both assert the placement rule.
- Native admission accepts a coherent snapshot only on a host op, and
  for now refuses every trace containing a host op (Phase 3 lowers
  them).
- Tier-1a's `guard_native` arm fails closed through S_B. Tier-0 then
  resumes at B and makes the call once.
- The other three tier-1a arms are `unreachable`, because finalize
  places `guard_native` immediately before every `call_host`. Phase 2c
  replaces all four.

**Statuses.** `table_runtime.Status` gains `lua_error = 3` and
`stack_overflow = 4`. The ordinal test pins all five. `toError` decodes
them to tier-0's errors, and the dispatcher's `.precise_error` consumer
uses it. The resume consumer needed no change: it checks only
`register_count`, which a coherent record keeps.

`stralloc.StrResult`'s comptime check used to require every `Status`
ordinal to sit below `fail_limit` (`@alignOf(GcHeader)`, which is 4 on
wasm32). `stack_overflow = 4` broke the wasm build. The check now covers
only the words a string shim returns (decline and OOM), which is the
invariant it states.

**Schema.** Snapshot records are not serialized. `traceser` refuses
precise traces (doc 45 D8's interim), so there is no doc 04 change yet.

**Tests.**

- `trace_snapshot.zig`: the coherent form, its budget and validation.
- `trace_finalize_test.zig`:
  - a well-formed run commits with its sites and coherent snapshots;
  - a table of 17 malformed runs is each rejected (mutation-checked),
    plus a stray coherent guard after the run;
  - finalize refuses a broken run, and host sites on an ordinary
    recording;
  - tier-1a's fail-closed exit restores S_B;
  - native refuses a host run and a stray coherent snapshot, with a
    control.
- `table_runtime.zig`: ordinals and decoding.

**Found on the way: a pre-existing bug.** `nativegen_alloc`'s debug
invariant check that slot homes are register-disjoint did not skip
snapshot-only (`.none`) slots. Their `home` is `undefined`, so the check
read undefined memory, and two dead window slots could "collide" and
abort a Debug build. Release builds were unaffected; the check is
compiled out there. It now skips them, as the allocation loop does. The
native test's control (two dead slots) pins it.

### 5.3 Recording: host calls make the trace precise

`recCall`'s `.native` arm gains a host branch. In an ordinary recording
it returns `.needs_precise`, exactly as an execute-once `tnew` does
(`trace_recorder.zig:1687`): the recording is cancelled without a
penalty and re-recorded in precise mode. In a precise recording it emits
the §5.1 sequence.

It records only what v1 can do, and **aborts with `host_barrier`
otherwise** (today's behaviour, so nothing regresses):

- the native is disturbing (§5.9);
- `nwanted` is a fixed count (`c != all_results`) and the argument count
  is fixed (no multret producer feeds it). Doc 27 is deferred (Q5);
- the recording is loop-anchored and will close with a `.loop` terminal,
  the shape native admits; host calls in head-anchored precise traces
  are a later item;
- exec-log sessions never produce a precise trace (doc 45); there the
  host call stays a barrier. (Lifted 2026-12-09: doc 89 §6.10's wire v7
  serializes precise traces, so exec-log sessions record host calls too.)

Tier-0 then executes the call. It runs suspended (§5.9), so a callback
does not feed the recording. If the epoch moved across the call
(`callHostNative` marks the native disturbing, §5.9), the recording
aborts with `host_barrier` at the next instruction: what it recorded
before the call may no longer describe the VM.

Results are typed at the next instruction's prologue: the recorder reads
the result registers tier-0 just wrote and records each observed type as
its `host_result`'s expected tag (§5.1).

### 5.4 Execute-once, route by route (H1)

Precise mode gives every exit after `call_host` a resume-at-pc contract.
Each route the reviews raised:

- **Guards after the call** exit `.precise_resume` at their own bytecode
  boundary; nothing before them re-runs.
- **The call's own coherent exits** (epoch, result tag, failure) resume
  at `B + 1` or raise at `B`, writing nothing (§5.2).
- **Helper exits** (integer division, typed loads, allocation failures,
  `nativegen_alloc.zig:1626`): every precise body op carries its
  boundary snapshot (`trace_recorder.zig:1741`), so a helper exit after
  the call resumes at its own bytecode and never replays the call.
  Phase 2c adds a finalize check that no exit-capable op after
  `call_host` has `snap == 0`.
- **Allocation-helper failures** are a separate, pre-existing problem
  (Prerequisite A). When this section was written, a string helper's
  null return left `runtime_error` at zero (`irinterp.zig:845` at the
  time), so a precise trace exited `.precise_resume` and tier-0 retried
  the allocation, where doc 45 D5 promises `.precise_error` and no retry.
  It does not replay the host call, but it is a precise-mode bug and is
  fixed first: helper allocation failures set `out_of_memory` and exit
  `.precise_error`, in both executors, with an injected-OOM test.

  *Landed 2026-10-10.* A helper failure that is not an OOM is a
  *decline* and still exits `.precise_resume`; tier-0 re-executes the
  bytecode and decides the outcome itself. For an out-of-range
  `string.char` codepoint that is its located `bad argument` raise. For
  a stale match scratch (a defense-in-depth check that a legitimately
  recorded trace never trips) tier-0's replay produces the real value,
  or the real error, from scratch.
- **The loop-done exit** uses the resume materializer and resumes at the
  `for_loop` bytecode, never replaying the body (doc 45 native money
  identity test).
- **Armed exits** (sibling handoff, `ordinary_guard`, region bridges,
  silent paths, ledger-cap yields): precise exits never open patch
  windows and links involving a precise page are refused at arm and at
  dispatch. `call_host` in `isStateEffectOp` is a second, independent
  barrier for `siblingHandoffEligible`.
- **Guards before the call** exit through their full snapshots. They fail
  before the call happens, so tier-0 makes it once.

Phase 2c tests count host invocations and log arguments for a failing
guard before and after the call, a helper exit after the call, the
loop-done exit, an epoch exit, a result-tag exit and an error, under all
ten equivalence legs (`interp_testutil.zig:161`).

### 5.5 Before the call: make the VM state real (H2, H3)

Precise traces are dupe-only: stores execute immediately (no sinking),
and everything live across a bytecode boundary is a window slot. So the
state at `B` is `S_B`, and the trace makes it real with the same
materializer an exit uses (doc 45 D6: konsts as immediates, carried
slots from their homes, in that materializer's order), run inline
instead of on the way out.

Then it writes what tier-0 has at a call in progress (doc 61 §4.2):

- `frames[depth-1].pc = B` and `in_flight = true`, so a collection masks
  the frame with `live_in[B]`, which includes the callee and arguments,
  and an error is located at `B` (`interp.zig:1761`).
- `stack_top` exactly as tier-0's native arm sets it for the call
  (`interp.zig:6710`: raised to the end of the argument span if that
  passes the frame top, which a fixed-count v1 call never does). On
  success it is restored. On an error it stays for the catcher.

**Seeds are neither protected nor rooted.** Seeds are copies of globals,
upvalues and proto constants in slots beyond `proto.num_registers`
(`trace_code.zig:162`, `interp.zig:1198`), so they lie above
`stack_top`. Revision 3 raised `stack_top` over them so that a nested
frame could not overwrite them. That moved where callback frames start,
so a callback that fits in tier-0 could overflow the fixed slab
(`interp.zig:125`, checked at `:2122`) when traced (Codex round 4 #1).
Revision 4 also had to scrub them on error so they would not become
rooted gaps. Neither is needed, because the seeds are only read under
the epoch proof (§5.7):

- If the epoch is unchanged after the call, no guest code ran, so no
  frame was laid out above `stack_top`. Nothing else writes the slab
  above `stack_top` during a host call either: arguments are gathered
  into `boundary_scratch`, results go through `host_out`, the C API
  parks values in `parked_inline`/`parked_results` (`capi.zig:368`),
  and every other slab-writing operation is guest execution or
  collection, which bump the epoch. The seeds are intact.
- If the epoch moved, the trace exits through `C_B1` or `C_B` and never
  reads a seed again.

Being above `stack_top`, the seeds are outside every GC walk, so a
collection inside the callback roots nothing tier-0 would not. Phase 1
adds a debug-build check to the shim: when the epoch is unchanged, the
seed span's bits are unchanged across the call. Phase 2b tests a
callback that drops a seed's original reference and collects (the next
allocation's id matches tier-0 in every leg), and a callback and an
`xpcall` handler that each use the stack up to tier-0's capacity limit.

The slots rooted below `stack_top` are the anchor window, which holds
exactly tier-0's values at `B`, masked exactly as tier-0's frame is. The
root set is tier-0's.

After a successful call the shim sets `frames[depth-1].pc = B + 1`,
clears `in_flight` and restores `stack_top`. On an error it leaves
`in_flight` set and `stack_top` as tier-0 would for the catcher.

### 5.6 After the call: the epoch and GC-budget guard (H2, H3)

`Heap.host_epoch` (`u64`) moves whenever something a trace may rely on
can have changed. It lives on `Heap`, not `Vm`, because `Vm` may move
and native pages bake only stable addresses (`interp.zig:576`, the
`&heap.object_count` precedent). The rule is drawn at the VM boundary, not as a list of API
functions:

- any guest execution: `callValue`, `execWithEntry`, every metamethod
  dispatch (so `mh_table_get` reaching `__index` bumps it), the doc 60
  hand-written entry;
- `collect`;
- any structural change to a heap object made outside a trace: table and
  global writes, metatable changes, grid deflation (`interp.zig:7702`,
  `gc.zig:401`; a C API read can trigger it), rehashes;
- every C API entry not on the exemption list below.

**Exemptions**, each with its argument. Phase 1 states each in code next
to the function and adds a test that it leaves the epoch alone; growing
the list needs the same.

| Function | Why it is exempt |
|---|---|
| `mh_nil`, `mh_bool`, `mh_int`, `mh_float` | build a value; touch no heap object |
| `mh_value_type`, `mh_value_truthy`, `mh_value_int`, `mh_value_float`, `mh_value_bool`, `mh_value_str` | read the value passed in |
| `mh_error_set` | stages message text in the box's `host_error` buffer (`capi.zig:1152`, the box's backing allocator, not the GC heap); it changes no guest state and nothing a trace relies on. Only a failing return raises (`capi.zig:1128`); a staged message followed by a successful return is tested |
| `mh_ref_get` | reads a host ref slot |
| `mh_string_new` | interns a string: an allocation (counted by the budget check), no reentry, no collection, no change to an existing object |
| `mh_table_new` | allocates an empty table: same argument |

Everything else bumps, including `mh_global_get` (it interns the name,
which is harmless, but the list stays short until Phase 0 shows a
reason) and `mh_ref_create`/`mh_ref_free` (they change the root set).

Phase 1 extended the list with the box-side readers, `mh_script_free`
and VM lifecycle. Each has its argument and test in §5.9.1.

`guard_host_epoch` passes when both hold:

- `heap.host_epoch` equals its value before the call. Native code loads
  it through the baked `&heap.host_epoch` into a spill slot before the
  callout and compares after; tier-1a keeps it in a local. No trace
  metadata is written;
- `!heap.gc_stress and heap.object_count +| A_rem < heap.next_gc`, where
  `A_rem` (in `aux`) is the worst-case allocation count from `B + 1` to
  the back-edge, computed by the same finalize pass that computes
  `guard_gc`'s `A`, over the ops after the site. Exempt allocations
  inside the call advanced `object_count` without collecting; if a
  collection is now due before the iteration ends, the trace exits at
  `B + 1`, where tier-0's prologue collects at the same point it would
  have without the trace.

Either failing exits `.precise_resume` through `C_B1`, which writes
nothing (§5.2).

### 5.7 Why values held across the call are safe (H3)

Native code holds heap pointers across the call: carried homes,
including write-dominated heap homes (§3), seeds, and SSA values defined
before the call. Tier-1a holds them in its unrooted `values` scratch
(`trace.zig:1461`). None of them is a root during the call. The proof
that this is sound:

1. Every collection bumps `host_epoch` (§5.6).
2. After `call_host`, every path reads a pre-call value only after
   `guard_host_epoch` passed (§5.1's contiguity rule; the coherent exits
   before it read nothing).
3. So a pre-call value is read only when no collection ran. The GC does
   not move objects, so it is as valid as before the call.

Window slots the callback changed through open upvalues are guest
writes, which bump the epoch, so the trace never reads a stale home for
them either.

`mahina_trace_host_call` is a callout whose `calloutMayCollect` is true.
`nativegen_alloc`'s heap-φ refusal (`nativegen_alloc.zig:659`) keeps
applying to every other callout. It accepts this one by the rule above,
stated and asserted at the call site: the callout is a `call_host`, and
its `guard_host_epoch` follows it. Admission keeps refusing everything it
refuses today. Native tests cover a carried table and a `tnew` per
iteration across the call, with a callback that collects.

### 5.8 The call and its errors (H4)

Native code calls one runtime entry,
`mahina_trace_host_call(ctx: *NativeSeedCtx, site: *const HostCallSite)
callconv(.c) u32`, as a body callout (doc 23 D4 shape: save the
caller-saved lanes, `call`, restore). Native code has no `*Vm` in a
register and cannot bake one (`Vm` may move), but it already bakes the
stable `&NativeSeedCtx` (`compileSeeded`), whose `vm` field is valid for
the prepared episode (`trace_code.zig:267`); the site pointer is baked
from the trace's read-only table. Tier-1a calls the same function; its
`ExecCtx` (`irinterp.zig:241`, today `heap`, activation and
`exit_side` only) gains `seed_ctx: ?*NativeSeedCtx`. The dispatcher
fills it with the same heap-allocated context native code bakes,
`self.trace.registry.native_seed_ctx` (`trace_registry.zig:84`), which
it already prepares before either executor runs (`interp.zig:4309`). A
tier-1a trace containing `call_host` refuses to execute, before any
host call, when the context is missing.

**The owner.** The shim needs the trace it runs in, and neither the
context nor the site names it. Before either executor runs, the
dispatcher publishes the entered trace as `TraceState.executing:
?*Trace`, a borrow held until its result has been consumed (§5.10). The
borrow is the dispatcher's `ct`, not a registry lookup, so it survives
logical invalidation. A precise page never links or fuses, so the trace
whose code reaches the shim is always `executing`. The callee is not
looked up in the trace's constants. It is read from `regs[base + a]`,
which the preflush wrote and `guard_native` checked.

The shim:

1. raises `TraceState.suspend_depth` (§5.9) and sets
   `TraceState.suspended_trace = executing` (§5.10);
2. gathers the arguments from the slab and calls `Vm.callHostNative`, the
   single funnel (E6 will log there). The funnel returns a slice of its
   private `host_out` range and never writes registers. The shim copies
   that slice into `regs[base + a ..]` and nil-pads up to `nwanted`, as
   tier-0's native arm does (`interp.zig:6761`);
3. lowers `suspend_depth`, clears `suspended_trace`, finishes the frame
   per §5.5, and returns a status.

It does **not** count a level of `native_reentry_depth`. Tier-0's host
dispatch does not either (`interp.zig:6761`), so the recursion limit is
the same in every tier. `host_out`'s sizing holds without it: every
nested host call is reached through a callback's `callValue`, which
counts (`interp.zig:2314`), and `callHostNative` already returns
`StackOverflow` when `host_out` is exhausted.

The status extends doc 45's `table_runtime.Status`, with pinned
ordinals; the existing ordinal test (`table_runtime.zig:30`) grows to
cover the new ones:

| Status | Ordinal | Meaning | Raised as |
|---|---:|---|---|
| `ok` | 0 | results written | (continue) |
| `out_of_memory` | 1 | `host_out` or VM allocation failed | `Error.OutOfMemory`, uncatchable (doc 45 D5) |
| `type_error` | 2 | the host returned a malformed value (`fromC`) | `Error.TypeError` |
| `lua_error` | 3 | the host failed; `cHostCall` already set the pending error value via `raiseLocatedError`, located at `B` (§5.5) | `Error.LuaError`; the VM owns the pending value, as in tier-0 |
| `stack_overflow` | 4 | `host_out` exhausted | `Error.StackOverflow` |

**Follow-up (2026-12-24).** A fifth failure exists: `uncatchable = 5`. The
callback re-entered the VM and that entry ended the run (`os.exit`, an
interrupt, a fatal error), which none of the four above can say. `hostStatus`
keeps the error itself in `TraceState.host_error`, and the dispatcher raises
that one.

On any status but `ok` the trace exits `.precise_error` through `C_B`:
nothing is written back, so the callback's changes stay, and nothing is
retried. The dispatcher's consumer (`interp.zig:4645`) decodes the new
statuses and returns `raise_at{pc = B, err}`. Its existing requirements
hold: the trace is precise, and the error row is the single terminal
row. The frame keeps `in_flight` and the raised `stack_top`. Phase 2c
tests a callback that changes an open upvalue, drops the old value,
collects, and then fails; the catcher sees the new value in every leg.

### 5.9 Nested execution runs with the JIT suspended (H4)

**Suspension.** While `TraceState.suspend_depth > 0`, guest code run by a
callback executes on tier-0 only. Exactly one party raises and lowers it
per call. For a traced call that is the shim (§5.8), together with
`suspended_trace`. For a tier-0 call made while a recording is active
it is `callHostNative` itself, only in that case
(`self.trace.isRecording()`), so a callback cannot feed the outer
recording. It is never raised twice for one call. Host calls
from tier-0 with no recording active are unaffected, and their callbacks
can still record and run traces, as today.

The gates, each with a Phase 1 test. The rule for each is that the
suspension check comes **before** any JIT decision or JIT-state
mutation on its path, and the canonical instruction then runs exactly
once:

- **the recording feed**: no instruction feeds `recordInstr`, and no
  recording starts (hot counters may still count; they are JIT-only
  state);
- **back-edge entry**: the shared back-edge path's cached-trace entry
  predicate (`eligible`, `interp.zig:7088`) gains `suspend_depth == 0`,
  as well as `onBackEdge`'s selection, so neither a fresh selection nor
  a cached entry runs;
- **patched entries**: each of the four patched handlers checks
  `suspend_depth` at its top, before its non-live recovery
  (`unpatchSlot`, `interp.zig:5931`, which runs before the R1-5 bypass
  at `:5980`; `:6081`, `:6158` and `:6259` have the same order). A
  suspended handler runs the canonical instruction without unpatching,
  entering or touching the patch, using each handler's existing
  provenance rule. The two loop handlers take their virgin path as their
  R1-5 bypass does today. The head and continuation handlers dispatch
  `&st.proto.code[cur_pc]`, never `&patch.orig`, because straight-line
  dispatch walks to the next instruction and a detached struct has none
  (`interp.zig:6134`, `:6246`). A callback's collection can leave a
  patch non-live (§5.10), and recovery must wait for the release point.
  Tests cover a cached unpatched entry, a logically invalidated patched
  entry reached while suspended, and a suspended head/continuation
  bypass followed by straight-line instructions;
- **head and continuation hooks**: no head-anchored or continuation trace
  is entered on a call or return;
- **unwind hooks**: pending exit/replay anchors are neither consumed nor
  set;
- **arming, linking and draining**: nothing is armed, disarmed or
  drained;
- **physical teardown**: no trace is destroyed; invalidation is logical
  (§5.10).

Saving and restoring episode fields cannot isolate a nested episode:
`touched[]`, the page-owned hit counters and the promoted-set summaries
are overwritten in place, and nested draining clears all summaries
(`trace_code.zig:343`, `nativegen_artifact.zig:281`,
`trace_chain.zig:1229`). Suspension avoids the problem instead of
patching it. Q2.

**Disturbing natives.** Suspension has a cost: a hot guest loop inside a
callback runs on tier-0 for its whole length. LuaJIT's answer is to stop
tracing calls to C functions that call back (`lj_ccall.c:1199`). mahina
does the same, deterministically:

- `Native.disturbs` (saturating `u8`) counts calls during which the
  epoch moved. `callHostNative` maintains it in every tier, on success
  **and** on failure: it reads `heap.host_epoch` before the call and
  compares in a `defer`, so the early error return (`interp.zig:2269`)
  is counted the same way. One load and compare per call, and a store
  only when the epoch moved.
- The recorder refuses a native whose count has reached the threshold
  (§5.3). v1's threshold is 1, LuaJIT's choice. Q4.
- **Every traced invocation checks it first.** `guard_native` fails
  when the native's count has reached the threshold (§5.1), through
  `S_B`, before the call: tier-0 makes the call, with the JIT on inside
  its callbacks. This holds for every cached trace that calls the
  native, not only the one that saw the disturbance, and whether the
  disturbing call succeeded or failed.
- When a precise exit at a `guard_native` finds its native over the
  threshold, the dispatcher retires the trace (logically, §5.10), so it
  stops paying an entry and an exit per iteration. The re-recording
  refuses the native, and the anchor falls back to tier-0 as today.

So suspended nested execution happens at most once per native with
threshold 1: on the first disturbing call made from a trace or during a
recording. Every later call is refused before it is made. Hosts that
only compute, or only read and allocate (§5.6 exemptions), keep the full
win.

Lifting suspension (episode-owned accounting) is a later design, in
Outstanding.

### 5.9.1 As landed: Phase 1 (2026-10-11)

All three are inert. Only tests raise `suspend_depth`. `callHostNative`
maintains `host_epoch` and `disturbs` in every build, but nothing acts on
them yet: Phase 2c adds the guard and admission readers.

**The epoch.** `Heap.host_epoch` (`gc.zig`) is bumped by
`Heap.bumpHostEpoch` in the following places:

- `Vm.exec`, the public entry `run`, `start` and a resume use (the CLI
  and replay).
- `Vm.callValue`, after the reentry count. Metamethod dispatch and
  `pcall` go through it.
- `Vm.execWithEntry`, at its top. Every closure `callValue` runs reaches
  it, including the C API's chunk runs (`mh_run` and `mh_eval` run the
  chunk as a closure).
- `Vm.collect`, once `beginCollect` succeeds.
- `Heap.deflateGrid`, after the swap.
- `capi.bumpEpoch`, first thing in every non-exempt C API entry:
  `mh_collect`, `mh_compile`, `mh_run`, `mh_eval`, `mh_call` and its
  doc 60 hand-written path (`mhCallViaH1`), `mh_global_get`,
  `mh_global_set`, `mh_ref_create`, `mh_ref_free`, `mh_register_fn`,
  `mh_table_get`, `mh_table_set`, `mh_table_len`,
  `mh_table_metatable_get`, `mh_table_metatable_set`,
  `mh_table_iter_new`, `mh_table_iter_next` and `mh_table_iter_free`.
  Each exempt entry says why in a comment next to it. The differential
  tests' `mh_call` reference leg (`hostcallReference`) bumps the same
  way.

Table and global writes from the guest don't bump it: guest execution
already did. A host write goes through a bumping C API entry.

Each site is pinned by a test that fails without it.

- **C API entries.** Each entry is called with an argument it rejects
  right after its bump. The rejection path reaches no other site, so a
  delta of exactly 1 can come only from that entry's own bump.
  `mh_collect` has no rejecting argument; it is pinned at exactly 2, its
  own bump plus the collection's.
- **Core sites.** Each is pinned by its exact delta:
  - `Vm.run` of a call-free chunk: 1 (`exec`);
  - `callValue` on a native: 1;
  - `callValue` on a closure: 2 (`callValue`, then `execWithEntry`);
  - `mh_run` of a call-free chunk: 3;
  - `collect`: 1;
  - `deflateGrid`: 1.

  Removing any one of the five core bumps fails its test (checked by
  hand, one at a time).

**Exemptions added beyond §5.6's table.** Each has its argument in code
and a test (`capi_epoch_test.zig`):

| Function | Why it is exempt |
|---|---|
| `mh_last_error`, `mh_output`, `mh_output_clear`, `mh_warnings`, `mh_warnings_clear`, `mh_mem_stats_get` | They read or clear box-side buffers and counters: `last_error`, the output and warning sinks, the tracking allocator's statistics. These sit on the box's allocator, never on the VM or the GC heap, so nothing a trace relies on changes. |
| `mh_script_free` | It frees only the box-side handle. The program image stays VM-owned (`compileImage`), so no VM state changes. |
| `mh_vm_new`, `mh_vm_free` | They create or destroy the VM. No trace of that VM is running or can run across them. `mh_vm_free` refuses while the VM is executing. The tests check two things: another VM's creation and destruction leave this VM's epoch alone, and a refused free from inside a host call leaves it alone too. |

**`disturbs`.** `callHostNative` takes `*Native` and reads
`host_epoch` after reserving its `host_out` range. A `defer`
increments `nat.disturbs` (saturating at 255) if the epoch moved. The
`defer` runs on every return, so a failing call counts the same as a
successful one. Both funnels are tested: the dispatch `.call` arm and
`callValue`'s native arm (`pcall`, `mh_call`). The tests cover:

- a pure host and a host that only allocates through exempt entries;
- a host that calls back, then succeeds or fails;
- saturation;
- an error staged with `mh_error_set`, then a successful return.

**Suspension is a `fast_block` bit.** `TraceState.raiseSuspend` and
`lowerSuspend` are the only writers of `suspend_depth`. They keep
`FastBit.jit_suspended` set while the depth is non-zero. The trace-owned
bits are now 0–7 and the VM bits 8–10; `runFastPath` and the hand-written
entry test only the whole word.

A set bit makes `runFastPath` false, so a suspended VM always dispatches
in `.full`. `Vm.jitSuspended(mode)` is therefore comptime false in
`.fast`, where it asserts in debug builds. Every dispatch-handler gate
uses it, so the gates add nothing to the `.fast` hot path.

`onCallEntry`/`onRetResume` test the recording and suspension bits in
one `fast_block` load. The first cut tested `suspend_depth` directly in
every patched handler, which cost euler14-bit (JIT) +0.22%, about 8
instructions per patched back-edge. With the bit, that row is −0.01%.

**The gates** (`capi_suspend_test.zig`). Most tests use a host that
raises suspension around an `mh_call`. Every test pairs the suspended
run with an unsuspended control that does reach the gate.

| Gate | Where it is | What the test shows |
|---|---|---|
| Recording feed | `dispatchPostObserve` computes `jit_live = mode == .full and !jitSuspended(mode)` and uses it for steps 8–11: closing at an anchor, continuation and replay-side starts, head and continuation starts, and the recording mirror. The region observer (step 5) runs before it and is not gated (see below). `onBackEdge` and `startRecording` assert they are not suspended. | A for loop, a while loop and recursive `fib` record nothing; the unsuspended control records all three. |
| Back-edge slow path | `backEdgeEpilogue` skips everything after `skipBackEdge`'s counting while suspended: the recorder's slab base (`pending_anchor_base`), `onBackEdge`, cached entry, `armShortLoopSkip` and `afterBackEdge`'s skip window. Hot counters still count, as §5.9 allows. | With native codegen off, a cached trace with no entry patch is not entered, and `pending_anchor_base` is unchanged; the control enters it. |
| Patched entries | `opJForLoop`/`opJLoop` skip their non-live `unpatchSlot` and take the virgin path. `opJFuncHead`/`opJCont` dispatch `&st.proto.code[cur_pc]` before their non-live recovery. | All four patched kinds are installed. For each of `work`, `wloop` and `fib`, a suspended call enters nothing and changes no image op, and the unsuspended control enters. Every patch, of all four kinds, is then marked pending. Suspended visits leave each one pending and patched; the next unsuspended visit settles each one. |
| Head and continuation hooks | `onCallEntry` and `onRetResume` return early. They also reach `maybeRepatchHead`/`maybeRepatchCont`, which drain. | Covered by the `fib` entry and image checks above. |
| Unwind hooks | `clearPendingExitAnchor` returns before clearing. `abortRaised` skips an active recording. | A pending exit anchor survives a suspended raising call and starts no recording; the control clears it. On a real recording, `abortRaised` is a no-op while suspended and aborts in the control. |
| An active outer recording | All of the above. | A run is stepped one safepoint at a time with `suspend_ctl` until its loop is recording. A suspended callback then runs a loop, a recursive call tree and `abortRaised`. The recording, its IR, path and constants, `pending_anchor_base`, the pending exit anchor and the trace count are all unchanged, and the outer run resumes to the right answer. |
| Arming, linking, draining | Their callers are gated as above. `arm` and `drainEntryPatchWork` assert they are not suspended. | The asserts run in every test above whose suspended callback reaches those paths: loops, calls and returns. |
| Physical teardown | Phase 2b, as planned (§5.10). A callback's collection can still run Phase Q's sweep invalidation today. | — |

Removing the back-edge gate trips `onBackEdge`'s assert in every
suspended test.

**Three paths the §5.9 gate list did not name.** Implementation found
all three, and Phase 1 gates all three:

1. `onCallEntry`/`onRetResume` reach `maybeRepatchHead`/`maybeRepatchCont`,
   which drain the entry-patch work. Gated with the head and
   continuation hooks.
2. An active outer recording would otherwise react to the callback.
   `onBackEdge` can close or abort it, and `maybeCloseAtAnchor` can
   close it. Gated with the recording feed and the back-edge slow path.
   This can only arise once Phase 2c raises the depth during recording;
   Phase 1 gates it now.
3. `execWith`/`execWithEntry` call `clearPendingExitAnchor` on exit and
   `abortRaised` from an `errdefer`. Both are gated inside those two
   functions, as the unwind hooks.

`execWithEntry`'s `setRegionContext` is region accounting, covered by
the next item.

**Not gated yet: region accounting.** Tier-0 departure observation
(`observeRegionProgramPoint`, through the region trampoline),
`opRet`'s `dropRegionActivation`, and `dropRegionActivationsFromDepth`
on a caught unwind can all reach `closeRegion`, and they run inside a
suspended callback. `closeRegion` → `applyWindowDecision` can then:

- gate the owner anchor (`gateAnchor(.region_decay)`);
- disarm every link (`disarmAllLinks`);
- demote promoted sets (`demotePromotionsForRegion`).

All three are JIT-state mutations that §5.9's rule forbids while
suspended. Closing these paths needs a written amendment, because each
choice changes region profit accounting:

- skip the observation entirely while suspended;
- defer the closes to the release point;
- treat a suspended callback as opaque to the enclosing activation.

The amendment goes to review before Phase 2c raises the depth for real.
It is in Outstanding.

*Follow-up (2026-10-20):* §5.9.2 shows these paths cannot reach
`closeRegion` while suspended, and none of the three options is needed.
The paragraph above overstated the hazard. It stays as written.

**Cost** (§8). This is a ReleaseFast instruction-count A/B against HEAD
`81d6f24`, over every `bench/` program, tier-0 and JIT on.

The counts are deterministic: the min-to-max spread over repeated runs
is 0.00% on every row, for both binaries. So every delta below is a real
cost, not noise, and §8's "no more than noise" rule cannot be read as a
tolerance.

- **JIT on.** Every row is within ±0.06% except tbl_ops at +0.15%.
- **Tier-0.** The largest rows:
  - str_manip +0.18%;
  - tbl_ops +0.16%;
  - scalar +0.15%;
  - array3d +0.07%;
  - nsieve-bit-fp, partialsums, lua54 and str_gmatch +0.06%.

  Everything else is within ±0.01%.

None of these programs calls an embedder host, and `callHostNative`
serves only embedder hosts.

A callgrind line diff of tbl_ops (tier-0) puts all of its +0.8M
instructions in `opCall`, about 2–3 per stdlib native call. The new code
on the host arm adds live state across the C call: the epoch snapshot,
and `nat` as a mutable pointer. The added instructions fall on lines
that are shared, such as the argument copy, frame restore and lines
callgrind cannot attribute. So inlining the host arm changes register
allocation for the whole `opCall` handler, and stdlib calls pay for it.

On the §8.1 probe, every pure host call costs **11 instructions more**
in both modes. For example, `min` goes from 690 to 701 with the JIT
off, and from 723.2 to 734.2 with it on. The disturbing shapes pay
more, because their callbacks now pass through more bumping entries:

| Shape | Extra instructions |
|---|---:|
| `cb` | 19 |
| `two` | 19 |
| `fail` | 21 |
| `tw` | 23 |

A callgrind run of `minl` (tier-0, on a baseline-CPU build, +16 per call
there) splits the per-call cost:

- **About 5 are the compare itself**: the load before the call, and the
  load, compare and branch in the `defer`. This matches §5.9's "one load
  and compare".
- **About 11 are the same register-allocation effect in `opCall`.**

Making `callHostNative` `noinline` was measured and rejected: `min` rose
to 736, against 690 at base and 701 inlined.

Both residual costs have one cause, the inlined funnel's extra live
state. They are recorded for Bart's decision, in Outstanding.

*Follow-up (2026-10-20):* accepted for now. Phase 2c measures the cost
again, after adding suspension to the same funnel.

### 5.9.2 Amendment: region accounting while suspended (2026-10-20)

**Rule.** Region accounting runs unchanged inside a suspended callback.
No gate is needed, because nothing it does there can open, close or
invalidate a region. `openRegion`, `closeRegion` and `invalidateRegion`
assert that they are not suspended.

**Why it cannot happen.** Take a host call made from a guest frame at
depth `d`. Suspension is raised for the host call, and lowered after it.

- **Open accumulators are rooted at `d` or shallower.** An accumulator
  opens only through a trace receipt (`applyDestination` →
  `openRegion`). No trace runs while suspended, so every open
  accumulator was opened before the host call, on a frame that was live
  then.
- **The observer cannot close one.** Every callback frame is deeper than
  `d`. `nextDeparture` lets a point deeper than an accumulator's root
  survive, on both paths: the fast path returns null on
  `depth > root_frame_depth`, and the slow path skips the accumulator.
- **Activation drops cannot close one.** `opRet` drops by the popped
  frame's `call_seq`. A callback frame's `call_seq` was minted after the
  host call began, so no accumulator is keyed on it.
  `dropRegionActivationsFromDepth`, on the C API's caught-unwind path,
  drops only frames above the callback's entry depth.
- **Every other caller is already gated.** `invalidateRegion`,
  `considerSilentPromotion`, `tryArmRegionBridge`, `chargePayoffReceipt`
  and the topology rebuild's `closeNonArmableAccumulators` all start
  from a trace run, the ledger, an arm or a commit. `clearCache` runs
  only at depth 0.

The premise this rests on is that every popped frame drops its
activations. Tier-0 `opRet` does. The native inline self-pop runs only
under the descent gate, where the map is empty, and asserts that. If a
future pop path skipped the drop, an accumulator would outlive its frame
at a depth a callback can reach. The asserts catch exactly that.

**What still runs.** `setContext` moves `region_context` onto the
callback's frames, and the pops move it back or clear it. The same
happens for unsuspended callbacks today. The caller's next observation
sets it again, before any receipt can read it.

**Why not the three options.** Each one changes the profit accounting to
guard against something that cannot happen:

- skipping the observation costs a check on the region trampoline;
- deferring the closes adds a queue and a drain at the release point;
- treating the callback as opaque is what the depth rule already does.

**Fallback.** If an assert ever fires, skip the observation while
suspended. A callback's points cannot be members of an enclosing
activation's region, so that is the opaque rule made explicit.

**Tests and evidence.** `capi_suspend_test.zig` opens a real accumulator
on the caller's activation, then makes suspended callbacks: a loop,
recursion 15 deep, and a callback that raises. In each case the
accumulator is unchanged after the callback. Control: once suspension is
lowered, the caller's next instruction is at the root's depth but
outside the region, and the observer closes the accumulator.
Mutation-checked: removing the fast path's depth rule trips
`closeRegion`'s assert from `observeRegionProgramPoint`.

### 5.10 GC lifetime across a callback (H3)

Doc 61 Phase Q makes trace pools weak: a sweep that would free a pooled
constant first invalidates every trace naming it. It rests on F3: no
collection runs while trace code is on the stack. A callback from a
trace breaks F3. Phase 2b amends Phase Q:

- **F1 grows.** `guard_native`'s constant is a `Native`, not an interned
  string. It joins `heap_consts`, so a host function that is replaced
  and collected invalidates the traces that guard it. Phase Q's audit is
  extended to it.
- **Phase Q's transaction is split in two.** Its bulk retirement
  (`removeTraces`) mixes two kinds of work: making doomed traces
  unreachable, and tearing down their memory (record and code
  destruction, slot rewrites, promoted-state teardown, entry-patch
  drain and reuse, graph-cache rebuilds; `61:1251`, `61:1274`).
  - **Logical** (always at the sweep, so guest GC timing is unchanged):
    mark doomed traces retired, remove them from the cache, from every
    lookup a later entry or a later collection's pool scan consults, and
    clear their entry patches' `live` flag. A second collection in the
    same callback no longer sees them, so it never scans a freed
    constant.
  - **Physical**: runs at once only when `suspend_depth == 0` **and**
    no entry lease is outstanding; otherwise it is queued on
    `TraceState.deferred_retire`. The condition applies to every
    retirement source: collection-driven invalidation, the blacklist
    retirement of §5.9 (which happens inside the precise consumer while
    the entry wrapper still holds its patch), and the existing
    in-consumer removals that Phase Q moves into the bulk call.
- **Entry leases.** `TraceState.entry_leases: u32` is raised by every
  entry wrapper (`enterPatchedTrace`, the back-edge entry path, the head
  and continuation entries) before it enters a trace, and lowered after
  its last access to the patch and the trace record (`interp.zig:5339`,
  `:5455`). It is two instructions per trace entry. Phase 0 measures
  them with the rest of the tier-0 overhead (§8).
- **Release points.** The queue drains, before any later trace entry,
  at whichever of these brings both counters to zero:
  - an entry wrapper lowering the last lease, the case of a call from a
    trace;
  - `callHostNative` lowering a suspension it raised itself to 0, with
    no lease outstanding. That is the case of a call made by tier-0
    during a recording (Codex round 4 #3), where no wrapper is on the
    stack. A traced call's shim lowers its own suspension while its
    wrapper still holds a lease, so it never drains.

  Tests: a blacklist retirement through a patched entry; recording-time
  callbacks that collect once and twice, on success and on failure; and
  a recording that aborts without ever entering a trace. The queue's
  storage is reserved at commit time with Phase Q's other bulk scratch
  (its item 6), so neither the logical step nor queueing allocates.
- **The suspended trace itself may be doomed.** A collection bumps the
  epoch, so after the call that trace takes a coherent exit, which reads
  no constant (§5.2). The dispatcher must not resolve it by id: the
  native path's `traceById(final_trace_id)` panics on a missing id
  (`interp.zig:4492`). A precise page never links or fuses, so its final
  trace is the entered one. The dispatcher therefore handles precise
  terminal results **before** live-id resolution and before the ordinary
  post-run drains, through the retained entered-trace borrow (`ct`, the
  same borrow §5.8 publishes as `TraceState.executing`), asserting
  `final_trace_id == ct.id`. For a retired `ct` it skips the
  receipt and memo updates; it reads only the snapshot record, which
  lives until the release point. Tests: a callback collection that
  dooms the executing trace, followed by a successful return and,
  separately, a failing one.
- **`TraceState.suspended_trace: ?*Trace`** is set by the shim, from
  `executing`, while the call runs. At most one trace is ever suspended,
  since nothing enters a trace while `suspend_depth > 0`.
- **F3 is restated**: no collection runs while trace code that will read
  a pooled constant afterwards is on the stack. `invalidateDeadTraceConsts`
  asserts it: a doomed trace is either not executing or is
  `suspended_trace`.

### 5.10.1 As landed: doc 61 Phase Q and Phase 1 (2026-10-11)

§5.10 was written against Phase Q's design. Phase Q (`f1ea468`, follow-ups
through `b462369`) and Phase 1 (`0225b4d`) have since landed. The design
above stands; these are the facts about the landed code that it now
rests on, and what each changes for the phases.

- **F1 needs no new code.** Finalize indexes every heap value in the
  pool into `heap_consts` (`trace_finalize.zig`), not only strings, and
  `Native` is a heap object, so `guard_native`'s constant is scanned by
  `invalidateDeadTraceConsts` as soon as it is in the pool. The F1 item
  becomes a test (a native that is replaced and collected retires every
  trace that guards it) plus the audit entry. `guard_native` is recorded
  only from Phase 2c, so the test lands there, or earlier on a hand-built
  trace whose pool holds a `Native`.
- **What is already split, and what is not.** `removeTraces`
  (`trace_link.zig`) runs Phase Q's steps 2–7 as one transaction: the
  `doomed` bit, the relation and want drops, unpublishing (cache
  compaction, `trace_by_id`, the anchor index, entry patches marked
  non-live and pending), anchor reopening, `destroyDoomed`, and the
  graph rebuilds. Step 8, the entry-patch drain, already runs at the
  next safe point rather than inside the collection, and a non-live
  patch dispatched before it takes the §R6-1 recovery arm (doc 61 §7.1,
  "As built"). Unpublishing is not purely logical today:
  `unpublishDoomed` (`trace_registry.zig`) also calls
  `resetLinksTouchingDoomed`, which demotes promoted sets and rewrites
  surviving parents' slots. A callback's collection can doom any trace,
  ordinary ones included, not only the suspended one. So Phase 2b
  extracts the logical part of unpublishing (the doomed bit, cache
  compaction, `trace_by_id`, the anchor index, entry patches non-live)
  and defers everything else with the physical batch until both
  counters are zero, as §5.10 requires: link teardown and slot rewrites,
  promoted-state teardown, `destroyDoomed`, and the graph rebuilds. The
  existing deferred step 8 drain runs after that batch.
- **A collection inside a recording-time callback can cancel the
  recording.** `invalidateDeadTraceConsts` cancels an active recording
  that names a constant the sweep will free (`cancelRecording(.const_swept)`).
  During a recording-time host call (§5.3, §5.9) that is the recording
  the call belongs to. The epoch has moved in that case, so §5.3 would
  abort the recording at the next instruction anyway; the difference is
  that it is already gone. Phase 2c therefore keeps every piece of
  pending host-call state (the post-call epoch check, the result typing
  at the next prologue) inside the `RecordingSession`, so the cancel
  discards it, and the next-instruction hook does nothing when no
  recording is active. Test: a recording-time callback that drops and
  collects a constant the recording holds.
- **Collections now scrub dead registers.** `collect` nils every register
  below `stack_top` that the masked walk did not keep
  (`scrubDeadRegisters`), after invalidation and before the sweep. For
  this design:
  - the trace's anchor frame is `in_flight` at `B` (§5.5), so it is
    masked with `live_in[B]` up to `num_registers` (a fixed-count v1 call
    never takes the multret limit `CallFrame.multret_top`; lifting Q5
    must set it as tier-0 does);
  - seeds the callback did not overwrite lie above `stack_top`, so they
    are neither walked nor scrubbed. A nested guest frame can be laid
    out over part of the seed span (`bindAndPushClosure`, then
    `pushFrameTrusted` raising `stack_top`); those slots then hold that
    frame's values and may be walked or scrubbed. Either way the epoch
    has moved, so the trace never reads a seed again (§5.5);
  - a scrub implies a collection, which moves the epoch, so the trace
    takes a coherent exit that writes nothing, and tier-0 resumes on the
    same scrubbed registers it would have had without the trace. §5.7's
    proof is unchanged: a pre-call value is read only when no collection,
    and so no scrub, ran.
- **F3's assertion has a home.** `invalidateDeadTraceConsts` documents
  "no trace code is on the stack here". Phase 2b replaces that comment
  with the restated F3 assertion (a doomed trace is not executing, or is
  `suspended_trace`).

The line numbers cited elsewhere in this document are from revision 6
and have drifted; the named functions are the reference.

### 5.10.2 As landed: Phase 2b, part 1 (2026-10-28)

Inert: no host call is traced yet, so only the physical teardown of a retirement
changes, and only when a suspension or a lease is outstanding.

- **Queue.** `TraceRegistry.deferred_retire` holds traces already removed from
  every lookup whose records are still allocated. `attach` reserves its capacity,
  so queueing never allocates. `deferred_teardown` records that a suspended
  retirement still owes its link teardown and graph rebuilds.
- **Logical / physical split.** `unpublishDoomed` is now `tearDownDoomedLinks`
  followed by `unpublishLogical`. A retirement under suspension runs only the
  logical half, the anchor reopen, and queues. Under a lease alone the link
  teardown runs at once and only the destruction waits. Suspended retirements
  leave the edge cache and region indices stale until release; §5.9's gates keep
  entries, chains and recording from reading them meanwhile.
- **Entry leases.** `TraceState.entry_leases`, raised and lowered by
  `enterSelectedTrace` and `enterHeadNativeQuiet` (so every caller, the patched
  routes and the back-edge included) through a `defer`.
- **Release point.** `lowerSuspend` and `lowerLease` call `releaseDeferredRetire`
  when the last counter reaches zero. It runs the deferred teardown and rebuilds,
  then destroys the queued records. Both counters are checked in one place.
- **Tests** (`interp_phaseq_test.zig`, "doc 63 §5.10"): a suspended retirement
  waits for the lowering; a lease defers only the destruction; a lease inside a
  suspension holds the physical half until both lift. Mutation-checked: disabling
  the suspended queue fails the first.
- **Offsets.** `offsets_x64.inc` tracks the new `TraceState` fields in both
  blocks.
- **Cost** (ReleaseFast user instructions, `--trace --jit-native`, against the
  stitching build `/tmp/st/out5`, which matches commit 233b5c4):
  - with `executing` published on every entry (not kept): binary-trees +0.60%,
    co_pingpong_d20 +0.21%, spectral-norm +0.28%; every other `bench/` row
    within ±0.1%;
  - without it (the state landed here): binary-trees +0.35%, co_pingpong_d20
    +0.12%, spectral-norm +0.43%. Spectral-norm rose, which the lease does not
    explain; it is code-layout noise, not measured further.
  Publishing `executing` cost about 0.25% on binary-trees and is deferred to
  Phase 2c, its only reader (the shim).
- **Not done in part 1:** `executing` publication, the F1 test (a replaced native
  retires its guard), the recording-time collection tests (they need the tier-0
  suspension that Phase 2c adds), the blacklist-through-patched-entry test, and
  the §8.1 probe A/B.

### 5.10.3 As landed: Phase 2c, slice 1 — tier-1a semantics (2026-10-28)

Inert: the recorder still emits no host op, so no committed trace contains one.
Tier-1a now executes the four §5.1 ops, tested on finalized hand-built runs.

- **`guard_native`** passes only for the trace's own native, below the disturb
  threshold (`function.disturb_threshold`, Q4), with a shim and a heap bound.
  It then flushes S_B: the §5.5 preflush, the same materializer a precise exit
  uses (`materializeSnapshot`). Any other failure exits through S_B, so tier-0
  makes the call once. A run with no shim fails closed the same way.
- **`call_host`** calls the shim, which performs the call, writes the results
  and returns a status. Nonzero exits `.precise_error` through C_B with no
  restore, so the callback's changes stand.
- **`guard_host_epoch`** passes when the epoch equals the value before the call
  and the budget holds (`guard_gc`'s rule). Otherwise it exits through C_B1.
- **`host_result`** checks the tag against the observed type (`observedMatches`)
  and exits through C_B1 on a mismatch.
- **The shim** (`Vm.traceHostCall`) mirrors tier-0's host arm. It leaves the
  frame at B with `in_flight` set, raises suspension with `suspended_trace` set,
  calls `callHostNative`, writes the results with nil padding, and on success
  sets pc to B+1 and clears `in_flight`. Statuses map from the four host errors
  (`hostStatus`).
- **`ExecCtx.host_call`** carries the shim, bound to the entered trace record.
  The dispatcher sets it only for traces with host sites.

**Deviation from §5.8.** The shim takes the executing trace as a parameter
instead of reading `TraceState.executing`. Tier-1a has the record in hand, so
the borrow is not needed here. `executing` stays unpublished, so the F3
assertion in `invalidateDeadTraceConsts` is still vacuous. Publishing it is
Phase 3's job, because native reaches the shim only through a baked context.

**Tests** (`trace_finalize_test.zig`, "doc 63 tier-1a"): a failing call exits
at `call_host` as a precise error with status 3, having made one call. A
disturbed native, and a run without a shim, both refuse at `guard_native`
before any call. A callback that moves the epoch exits at B+1 with its result
in the window. A wrong-typed result exits at B+1. Mutation-checked: making the
epoch guard always pass fails the epoch test.

**Not done in this slice:** recording emits no host op yet (2c slice 2), so no
end-to-end trace runs a host call. The precise-only admission, the exact
exactly-once tests across the ten legs, and the §8.1 probe A/B wait for it.

### 5.10.4 As landed: Phase 2c, slice 2 — recording (2026-10-29)

Behind `Config.trace_host_calls`, default **off** (measured below). With it on,
a host call in a loop root records and tier-1a runs it.

- **Recording** (`RecordingSession.recHostCall`). A host native in a
  loop-anchored root at depth 0 records only when:
  - no multret operand or result is involved, and no link close is pending;
  - the native is below the disturb threshold (otherwise it aborts with
    `host_barrier`);
  - the recording is precise. An ordinary recording cancels with
    `.needs_precise` and re-records, as `tnew` does.
  Every shape it declines falls through to the existing paths, stitching
  included. The run is `guard_native` (S_B), `call_host` (C_B) and
  `guard_host_epoch` (C_B1). The native joins the pool without a `konst`, so
  the weak pool indexes it (F1).
- **Result typing.** `pending_host` lives in the session, so a cancelled
  recording discards it. The next instruction's prologue checks that the epoch
  is unchanged (otherwise it aborts with `host_barrier`), then emits one
  `host_result` per wanted result, typed from the registers tier-0 wrote, and
  binds them to their slots.
- **`A_rem`.** The recorder stores the allocation count at the site, and
  finalize rewrites it to the count remaining after the site.
- **Recording-time suspension.** `callHostNative` raises suspension while a
  recording is active, so a callback cannot feed it (§5.9).
- **Exec-log sessions** never record host ops. (Lifted by doc 89 §6.10,
  wire v7.)

**Tests** (`capi_hosttrace_test.zig`, "doc 63 2c"). Each traced run is paired
with a flag-off control and gets the same answer and the same host call count:
- a pure host in a loop (one call per iteration, and a precise trace with one
  site exists);
- a wide window with carried locals;
- a host that raises mid-loop under `pcall`;
- a host that calls back: it disturbs once, and no host trace survives.

Mutation-checked: disabling `recHostCall` fails the three traced tests.

**Measured** (§8.1 probe, `--iters 200000`, instructions per iteration, JIT on):

| Shape | tier-0 | flag off (today) | flag on (tier-1a) |
|---|---:|---:|---:|
| `min` | 498 | 527 | 1851 |
| `a4` | 559 | 588 | 2160 |
| `w8` | 810 | 840 | 3167 |
| `w16` | 1178 | 1208 | 4557 |
| `nestq` | 558 | 587 | 2047 |
| `nest` (one disturbing call, total) | 9.50M | 1.30M | 21.9M |

`wide`, `cb`, `tw`, `two` and `fail` are unchanged with the flag on: they do
not record a host trace (`cb`/`tw`/`two` disturb; `wide` and `fail` take a
declined shape).

- **Tier-1a is 3.5–3.9× slower than tier-0 on these bodies.** A profile of
  `min` shows the trace stays resident; the time is the IR interpreter itself
  (`executeCtx` 39%, `evalBinary` 32%, `flushPhiWriteback` 17%). The flag stays
  off until Phase 3 lowers the ops natively, where §8's ≤250 budget applies.
- **Flag off, the JIT costs ~29 instructions per host call** over tier-0 on
  every shape: these bodies are below `minstitch`, so nothing traces and only
  the JIT's overhead remains. Pre-existing, unchanged by this slice.
- **`nest` with the flag on: 21.9M**, against 9.5M in tier-0. The callback's
  long guest loop runs suspended, and a suspended VM dispatches in `.full`
  (§5.9.1), which costs about 2.3× `.fast` tier-0 here. This is §5.9's accepted
  once-per-native cost, but it is larger than "tier-0 speed" suggests. Phase 3
  should re-measure it.

### 5.10.5 As landed: Phase 2c, slice 3 — exactly-once, the funnel, the blacklist (2026-10-29)

**Exactly-once matrix** (`interp_hosttrace_test.zig`, "doc 63 §5.4"). Each
host logs its first argument, so a replayed or skipped call shows as a
repeated or missing entry, and counts the calls a trace made (the shim sets
`suspended_trace`). Every route runs under all ten legs:
- the loop-done exit;
- a guard failing before the call, and one failing after it;
- a helper exit after the call (`i // d[i]` with a zero divisor);
- an epoch exit (the host collects);
- a result-tag exit (the host returns a float once);
- a raising host under `pcall`.

The executing legs must make some call from a trace, except under GC stress:
a collection at every safepoint moves the epoch between the call and its
result, so the recorder refuses the call there (`host_barrier`) and no host
trace forms. Those legs still check exactly-once. Mutation checks:
- resuming a coherent exit one bytecode early fails the epoch and result-tag
  tests;
- a failing call exiting `.precise_resume` instead of `.precise_error` trips
  two asserts first (`irinterp`'s status fold, then the dispatcher's
  `in_flight` check).

§5.4's promised finalize check, that no exit-capable op after `call_host`
has `snap == 0`, needs no new code. Doc 45's rule already rejects any
snapshot-less exit-capable op after the prologue's `guard_gc`, and the call
is always after it.

**The `disturbs` re-measure** (§8.1 probe, tier-0, instructions per call,
against a build without the disturbance count and the recording-time
suspension):
- funnel as slice 2 left it: +20 on a pure call, +27 for `cb`/`tw`;
- with the recording case moved out of line (`callHostRecording`, taken only
  while a recording is active), so the common call keeps nothing extra live
  across the host: **+1** on a pure call, +8 for `cb`/`tw`.

The out-of-line version landed. On `bench/` (no embedder hosts), against
HEAD:
- tier-0: recursive-fib −2.2%, co_pingpong_d150 −2.0%, co_pingpong_d20
  −2.0%; nothing rose more than +0.03%;
- JIT on: co_pingpong −1.4%; nothing rose more than +0.02%.

The inlined funnel had been costing `opCall`'s ordinary Lua call path
registers. The doc's sticky-bit idea is not needed.

**The blacklist retirement** (§5.9) was missing from slice 2. A precise exit
at a `guard_native` whose native is over the threshold now retires the
trace (`nativeBlacklisted`; `TraceState.host_blacklists` counts it), through
the entry routine's dead list. The lease defers the physical half. Without it,
a disturbed native's trace paid an entry and an exit on every iteration.

**Deviation from slice 2:** a disturbed native no longer aborts the
recording with `host_barrier`. `recHostCall` declines it, so it falls back
to exactly what the recorder does without doc 63 (stitching, or the
barrier). That is §5.9's "the anchor falls back to tier-0 as today".

**§5.10 lifetime tests**, all ten legs. The common check is that the
deferred queue, `suspend_depth` and `entry_leases` are back to zero at the
end of the run.
- F1: a host native replaced and collected retires the trace that guards
  it, and the next run traces the replacement.
- Blacklist: a native that disturbs from a trace is retired from it, and no
  host trace remains.
- Recording-time callbacks collecting once, twice, and then failing: the
  retirement they cause waits on the deferred queue until the call lowers
  its suspension. The recording then aborts without entering a trace.
- A callback collection that dooms the executing trace (the host drops
  another host native the trace guards), followed by a return and,
  separately, a raise.

Mutation checks:
- disabling the blacklist fails its test;
- physical retirement under suspension fails the three recording-time tests
  and the Phase 2b unit tests;
- keeping natives out of `heap_consts` fails F1 and both doomed-trace tests.

**Where tier-1a's 1851 instructions go** (`min`, callgrind, per iteration).
The trace is 33 IR ops. Precise traces take the dupe finalize path, so the
ten entry `slot_load`s and the invariant guards re-run every iteration.

| Cost | instructions per iteration |
|---|---:|
| `executeCtx` dispatch, including a per-op prologue-skip test (~130) and S_B's flush (~70) | ~1200 |
| `flushPhiWriteback`, which scans every instruction for φs | ~200 |
| `evalBinary` and the comparisons | ~170 |
| the call itself: shim, `cHostCall`, the host | ~270 |

Tier-0's own call path is about 300 (`opCall` 215, `cHostCall` 71, the
host 12), so the host call is not where tier-1a loses. The loss is the
generic IR interpreter, which Phase 3 replaces. It is left untuned (Rule
Z-7: tier-1a is not the end state for these traces).

**Suspended callbacks** (`nest`, flag on: the one disturbing call's guest
loop, 100k iterations). Callgrind shows two costs:
- a suspended VM dispatches `.full`, about 50 instructions an iteration;
- every back-edge takes the JIT's slow path. While suspended, the hot slot
  stays 0 and nothing arms its skip window, so each one goes through the
  out-of-line `backEdgeEpilogue` only to be refused. That is about 45
  instructions an iteration.

Three options, measured on shadow builds (`nest` total, tier-0 9.5M,
current 21.9M), for Bart to choose from:
- **(a) Leave it.** It is once per native (threshold 1). Zero cost
  elsewhere.
- **(b) The suspension bit stops forcing `.full`.** `jitSuspended` becomes
  a runtime test in `.fast` too (the gates are all on trace-entry or
  slow-back-edge paths). A suspended back-edge returns to dispatch after
  the hot-slot skip. `nest` 11.6M. JIT-on `bench/` cost: binary-trees
  +0.20%, euler14-bit +0.11%, spectral-norm +0.10%, everything else under
  +0.1%. Tier-0 is unaffected. The likely source is the runtime test at
  patched call-head entries.
- **(c) A third dispatch mode for suspension.** The `.fast` handlers
  instantiated with the JIT gates folded to "suspended". Expected about
  10M with zero cost to `.fast`, paid for with one more handler
  instantiation (binary size and compile time). Not built.

### 5.10.6 As landed: Phase 3, part 1 — native lowering (2026-10-29)

**The four ops.** `nativegen_prove` types the callee load a `guard_native`
covers as `.heap`, `call_host` and `guard_host_epoch` as `.none`, and each
`host_result` from its recorded type. Admission takes a trace with host
sites only with the shim bound (`NativeSeedCtx.host_call_fn`) and
`trace_finalize.hostPlacementValid`. The lowering, per site:
- `guard_native`: the callee home against the constant header, then the
  native's `disturbs` byte against the threshold. Then the precise flush of
  S_B (the pre-call materialization, §5.5).
- `call_host`: `heap.host_epoch` saved to a reserved frame word
  (`Alloc.host_epoch_save`), the callout save, `host_call_fn(ctx, site)`,
  the restore, and an exit through C_B on a nonzero status (the exit stub
  stores it to `runtime_error`, as for `tnew`).
- `guard_host_epoch`: the epoch against the saved word, then `guard_gc`'s
  rule with the remaining bound.
- `host_result`: a tag check on the slab, then the payload load.

**The shim** (`Vm.nativeHostCallFn`) takes the site by index, not by
pointer: the page bakes the ctx and the index, and the shim finds the trace
through the published `executing` borrow and calls `traceHostCall`, the
same body tier-1a runs. The frame window is rebuilt from the top frame. A
traced call drops the funnel's recording branch (`callHostNative`'s
`traced` flag): no recording is active while a trace runs.
`tools/check-jit-boundaries.py` allowlists the shim with its soundness
argument (a precise loop-root page never emits frame motion, and a callback
leaves `frames[0..depth]` as it found them).

**Fixed on the way.**
- A pre-existing bug in `nativegen_prove.markBodyReads`: a slot-bound φ's
  `a` (zero when it has no steady association) counted as a read of `%0`,
  so a precise body whose first window load was dead failed the proof.
- `nativegen_alloc` accepts an invariant `.heap` slot covered by
  `guard_native` (it took only `guard_string`'s).
- The precise flush copies an invariant `.none` load captured for another
  slot slab to slab, instead of refusing.
- A doomed host trace (`ct.doomed` with host sites) resolves its own
  `final_trace_id`.
- **The callout save is live-only, for every body callout.** It saved all
  21 lanes. It now saves `rdi`/`rsi`/`rdx` and only the r8–r11 and
  xmm2–xmm15 the allocation places a value in
  (`Alloc.callout_gp_mask`/`callout_xmm_mask`): 28 instructions a call off
  `min`, and on `bench/` (JIT on) str_manip −8.8%, str_find_match −6.0%,
  array3d −5.0%, scalar −3.6%, nsieve-bit-fp −2.5%, nothing worse.

**The entry alias** (`RecordingSession.bindEntry`). `for i = 1, n do s = s
+ h(i) end` left the visible variable `R[a+3]` an untyped entry load: the
body only copies it into the argument register, and a precise snapshot
names it at every exit, so the flush could not store it and native refused
the trace. LuaJIT binds the visible variable to the index at a for-loop
root's entry (`rec_for_loop`), and so does the recorder now. Tier-0 makes
the two equal at both arrivals (`for_prep` and `for_loop`'s back-edge). It
is limited to precise recordings: on every root it moved `bench/` both ways
(TODO.md).

*The entry alias, on every root (2026-11-01).* What moved `bench/` both
ways was native code, not the binding. A bound visible variable has a
store and no load, so the allocator classed it write-only. A write-only
slot is stored to the slab, tag and payload, at every back-edge, and
keeps `rdi`/`rsi` pinned for that store: nsieve's inner loops paid both
for a variable they never read. The recorder now hands the pair to native
code (`TraceCode.for_alias`). When the body writes the visible variable
the index's own update, the allocator classes it `SlotClass.alias`: no
home, no prologue load, no back-edge store, and every exit writes it
exactly what it writes the index (`boundary.carriedWrites`, the exit
map's carried rows). Any other write keeps it write-only. A body that
reassigns `i` would probably be sound as an alias too (the snapshot
covers exits after the write, and the next iteration does not read it),
but that is not needed yet.

The binding also had a soundness gap, precise recordings included. A
trace anchors at (proto, pc), and a `while` that starts the `for` body
has its header at the same pc. Its back-edge arrives there with the
visible variable reassigned (`for i = 1, n do while i % 7 ~= 0 do i = i +
1 end ... end`), so binding it to the index there ran the loop forever.
`forBodyEntryExclusive` scans the body for a jump to its first
instruction and binds only when there is none. Without `goto` nothing
outside a loop's body jumps into it, so the body is enough; adding
`goto` must widen the scan to the proto.

*Follow-up (2026-11-01, Bart).* Doc 76 D6 then made `for` variables
read-only, so source can no longer reassign `i`, and a loop at the
body's start re-arrives with the two still equal. The jump scan refused
those bodies for nothing. `forBodyKeepsAlias` asks the property the
binding rests on instead: no instruction in the body may write the index
or the visible variable (`bc_liveness.mayWrite`). It refuses only bytecode
the compiler does not emit, and still runs once per recording, never at
run time. `goto` is no reason to widen it: Lua's cannot jump into a
block. `mayWrite` became `inline`: with the recorder as a second caller
LLVM stopped inlining it into `bc_names`, +0.37% on pcall_faults in
tier-0. `bench/` is neutral against HEAD with it.

`bench/` instruction counts against HEAD, JIT on: sieve_int −4.1%,
nsieve −3.9%, grid_matmul −3.4%, grid_matmul_f64 −3.2%, nsieve-bit
−2.6%, array3d −1.1%, nothing worse than +0.06% except proc_capture
+0.19% (process spawning). Tier-1a (`--trace`): repack −5.7%, nsieve
−5.4%, sieve_int −4.8%, worst nsieve-bit-fp +0.11%.

**Measured** (§8.1 probe, instructions per iteration, ReleaseFast, flag on
in a shadow build; the flag-off JIT column is today's):

| Shape | tier-0 | JIT, flag off | JIT, flag on | Budget |
|---|---:|---:|---:|---:|
| `min` | 479 | 508 | 369 | ≤ 250 |
| `minl` | 446 | | 369 | |
| `a0` / `a4` / `a8` | 447 / 540 / 664 | | 363 / 403 / 447 | |
| `s1` / `s4` | 539 / 818 | | 375 / 396 | |
| `w4` / `w8` / `w16` | 607 / 791 / 1159 | | 2431 / 3126 / 4517 | |
| `wide` | 1100 | 1129 | 1129 | ≤ 320 |
| `cb` / `tw` | 1095 / 858 | 1124 / 888 | 1124 / 888 | = today |
| `two` | 1196 | 1226 | 1235 | = today |
| `fail` | 4221 | | 4251 | = today |
| `nestq` | 539 | | 447 | |

The slopes: about 10 per argument and about 7 per global read, against
tier-0's 27 and 93. The disturbing shapes stay at today's numbers except
`two`, 9 instructions a call over (0.7%; instruction counts, so not
noise; not yet explained). `w4`–`w16` and `wide` do not compile (below).

*`two`, explained (2026-11-01).* The 9 are not per call. With the flag on
and off, the instruction counts at N = 100k and 1M give the same slope,
1228.46 a call, and callgrind's per-function slopes on a baseline-CPU
build match to the hundredth. The flag-on run instead carries a fixed
~1.7M instructions, all paid by call 2000. `tracecall.py` reports
`(count(N) − count(0)) / N`, and `count(0)` never reaches the calm
warm-up, so at N = 200k the fixed cost reads as 9 a call. The 1.7M is
the warm-up's two host traces on tier-1a (`irinterp.executeCtx`,
`flushPhiWriteback`): native refused both in `analyzeInner`. The host's
second argument slot is written with the bool `on` before every call and
never read, a write-dominated carried slot (doc 45 D6), and that case
refused `.bool`, as the [RV-1] tag switch had no TAG_BOOL row back then.
It has had one since doc 57. A bool's 8 payload bytes are a canonical
0/1, so the entry value re-boxes exactly, and the slot now takes the
store's kind like int, float and heap. Both traces compile, and the
warm-up drops from 5.50M to 4.18M instructions by call 2000 (3.80M with
the flag off). `bench/` is neutral: only precise recordings load a slot
they never read.

The steady state got worse, though: 1264 a call against 1228. All 36 are
in one lookup. Once the warm-up's traces compile they install entry
patches, so `EntryRegistry.code_images` is no longer empty. From then on,
`codeFor` hashes on every frame push (`interp.zig`'s call path), and
`two`'s host pushes a callback frame on every call after the 1,000th.
The callback's proto has no image; the probe misses after the hash. This
is not specific to host calls: binary-trees (JIT on) spends 12.5M of its
970M instructions in the same `get`, about 1.3%, while recursive-fib's
patched head takes doc 44 D9's image-first path and pays nothing. Doc 20
accepted "one map probe per call" when it put the images in a VM-local
map, to keep `Proto.code` canonical. Removing the probe means caching the
image pointer somewhere VM-local that a push already reads; the options
are for Bart (Outstanding).

*The per-closure memo (2026-11-01).* Bart picked a memo on the closure
over one on the proto: `Closure.code_memo` is the image's address,
`code_memo_gen` the `image_gen` it was read at. `Vm.closureCode` returns
`proto.code` while no image exists, as `codeFor` does; otherwise the memo
on a generation match and a `codeFor` fill (cold) on a miss. The `.call`
arm (`enterCallee`) and `pushFrameTrusted`, through which the host's
`callValue` pushes, both fill the new frame's doc 44 D9 cache from it, so
a callback no longer starts with an empty cache. The memo is sound because
an image keeps its address until `dropEntryPatchState` frees it, and that,
a new image and every patch install bump `image_gen`.
`EntryRegistry.bumpImageGen` skips the all-ones value, the "nothing
cached" sentinel of both the frame cache and the memo, so a matching
generation is always a fill. That also makes `cachedCodeFor`'s two
sentinel checks (doc 54 P0's wrap guard) dead, and they are gone. The
memo is transient; keyframes omit it, and a restored closure starts empty.

Measured (instruction counts, ReleaseFast): `two` 1262 → 1219 a call with
the flag on, `cb` 1124 → 1112, `min` unchanged (365.0 a call, slopes at 1M
and 3M). A probe that patches one loop, then runs recursive fib: tier-1a
3889 → 3861 a call, tier-0 unchanged. Suite, JIT on: binary-trees −0.60%,
co_pingpong_d20 −0.49%, spectral-norm −0.43%; `--trace`: co_pingpong_d150
−1.02%, binary-trees −0.81%, recursive-fib −0.71%; tier-0 worst +0.07%
(str_gmatch; `proc_pipe` swings ±3% run to run in both binaries). The
first attempts put more code on the call path and cost tier-0 2–8
instructions a call with no image at all, register allocation in
`enterCallee` rather than work: an inline hit with a cold inline fill,
plus the dead sentinel checks gone, is what came out even.

**Where `min`'s 369 go** (callgrind, a baseline-CPU build so valgrind runs):

| Cost | instructions |
|---|---:|
| the shim: `nativeHostCallFn` and `traceHostCall`, with the funnel inlined | ~192 |
| `cHostCall` | 71 |
| the host | 12 |
| the page: guards, flush (6 slots), callout save/restore (7 lanes), epoch and budget, loop | ~94 |

The shim is 177 straight-line instructions, each run once a call: frame
bookkeeping, suspension, the gather, the `host_out` reservation, the epoch
compare, the error union, the result copy, the nil fill, and the
prologue/epilogue. No one piece dominates, so tightening it in place saves
little (dropping the recording branch saved 4). §8.1 projected 45 for it.
The options, for Bart to choose from:
- **(a) Move the per-call protocol into the page.** The page knows `a`,
  `nargs`, `nwanted` and where each value lives, so it can set the frame's
  `pc` and `in_flight`, gather the arguments into the boundary scratch,
  and copy the results out, each in two or three instructions, leaving
  the shim suspension and the funnel. A deviation from §5.8 ("argument
  gathering stays in the shim"). Projected 60–80 less.
- **(b) A status-returning host binding.** `HostBinding.call` returns a
  C-ABI count-or-status instead of `anyerror!usize`, so neither the shim
  nor tier-0's host arm passes an error union through memory and maps it
  back. Every tier gains. Projected 15–25 less.
- **(c) Shrink the flush** (§8.1's two ways: skip slots dead at the resume
  pc, or a sparse snapshot). `min` 4–8 less, `wide` about 20.
- **(d) Hoist `guard_native`** to once per entry (TODO.md), and drop the
  loop-top `guard_gc` the post-call budget check already covers. About 11.

(a), (b) and (d) together project to about 270, still over 250; with (c),
about 262. These are projections from component costs, not measurements.

**Loops whose carried locals are only moved** (`w4`–`w16`, `wide`).
`a, b, c, d = b, c, d, a + h(i)` guards only `a`. The others are loop-carried
φs with no type, so their entry loads are neither typed nor boxed
pass-throughs (that admission is for `.terminal`/`.link` traces), and
`proveKinds` refuses. This is not host-specific: the same rotation with no
host call is `native_unsupported` today and gated to tier-0. The flag makes
it worse: the dispatcher's native safety net skips an unsupported trace only
when it is not precise, so a precise host trace runs on tier-1a at 3–4×
tier-0. The options, for Bart:
- **Typed entry loads.** The recorder type-guards an entry load that feeds
  a loop-carried φ, as LuaJIT's SLOAD typechecks, so the φ lives in a
  register. The fastest; one more entry check, and a trace exits if the
  rotated values' types ever change.
- **Boxed φs in native.** Carry both lanes, assume no type. No new guards
  or exits, but every carried value is two words.
- **Both:** typed where the recording saw a stable type, boxed otherwise.

Separately, the safety net could gate a precise host trace that native
refuses, as it does an ordinary one, since tier-0 already makes these calls
at its own cost.

### 5.10.7 As landed: typed carried loads (2026-10-30)

Bart chose typed entry loads, the first option above.

**The recorder** (`RecordingSession.typeCarriedLoads`, at a `.loop`
close with no peel, no link target and no inlined frame). It looks at
each anchor slot whose value at the back-edge is still an unguarded
anchor-window `slot_load` whose φ write-back is kept
(`trace_finalize.phiWritebackKept`). That load is a copy carried round
the loop. It gets `guard_int` or `guard_float` from the live value, which
is the value the copy holds. Native hoists a guard on a `slot_load` to an
entry tag check, as it does every other typed entry load, so the φ lives
in a register. A copy whose type changes fails the entry check, exits
before any effect, and the trace re-records.

**Tables and strings** (the same day). A table copy with no metatable gets
`guard_table`, and a string copy `guard_string`: the guards the body would
have emitted had it used the value (a copy already guarded by the body is
left alone). Native carries both as heap φs. A carried table is doc 22
§A.1's carried-heap slot, unchanged: its in-body table checks are the
per-iteration forms, and an array access rooted at it is still refused
(lifted the same day, below).
Native's carried-string slot (doc 30 c4b) took only a string producer as
its write-back. It now also takes a `guard_string`-pinned `slot_load`. That
load is a string at entry by its own pin and, if carried, by the same rule,
so every carried value is a string by induction. A `.heap` load that is
not string-pinned (the host callee's) still refuses.

**Bools.** The only bool guards on a load were doc 57's value pins
(`guard_is_true`/`guard_is_false`), LuaJIT's model: it has no bool type, and
a bool that changes unrolls (`instunroll`, our P3). Pinning bool copies was
measured first. A period-3 rotation unrolled and went from 282 to 10
instructions per iteration, but a copy of a compare result
(`a, b = b, i % 3 == 0`) failed its pin on every change: 280 → 805, and 337
→ 405 for a less regular one, against tier-0's 251 and 307. So a bool copy
gets a new type-only guard, `guard_bool` (IR op 100, entry fingerprint
`.boolean`): either value. Native types the load `.bool` with a TAG_BOOL
prologue check, and the guard lowers to nothing there (a carried `.bool`
slot is written back from a `.bool`, RV-3). Tier-1a checks the tag.

With copies no longer pinned, the close's pin check needed one more rule
(`pinCarried`). A body pin (`if a` pins the load `a` was copied from) is
stable only if the pinned slot's write-back is the same load or one pinned
to the same value. The live values matching on the recorded iteration is
not enough: in a period-3 rotation they match in one of the three states,
and a trace recorded there failed its pin every third iteration (901
instructions per iteration). A write-back that is another slot's load and
fails the rule now counts as a pin contradiction, so P3 unrolls. A pure
copy that a compare produced keeps today's behaviour.

**Carried tables used as arrays** (the same day). Doc 22 §A.1 refused an
`aref` or `guard_lane` rooted at a carried-heap slot, because the base
registers (`data`, `present`, `asize`) are entry facts. The per-iteration
forms already existed for doc 43 P3's per-iteration tables: `guard_lane`
compares the lane byte in the body, and with no base register every
consumer loads the base from the current table (`arrayFieldReg`). The gap
was the base-register reservation: it reserved registers for any slot,
but the prologue fills them only for an invariant `.ptr` table, so a
carried table's consumers would have read unfilled registers. The
reservation now uses the prologue's predicate, and the bail is down to
grid roots (their checks exist only in the prologue) and a `guard_lane`
placed before the preheader marker. A rotation that reads `a[1]` and
writes `a[2]` runs natively, and one whose tables change lane, lose a key
or turn into a string exits at the matching per-iteration check.

**Array access cleanups** (follow-ups Bart picked, in order: aref CSE,
constant keys as immediates, per-iteration base sharing). The
read-and-write rotation's 73 instructions per iteration (36 for `a[2]`)
broke down as a duplicate `aref` with its bounds check and presence-bit
set (~8), constant keys spilled to the stack (~8), and base reloads (~3).

1. *`aref` CSE* (LuaJIT's AREF CSE). An `aref` is the index and reads no
   memory, so tropt now CSEs two on the same (table, key, lane). Their
   duplicate `guard_bounds`/`guard_present` then dedup as ordinary
   guards, which is sound because a table's array facts only grow within
   a trace (asize never shrinks, presence is never cleared, the lane
   widens only off-trace, a host call that touches a table moves the
   epoch). An in-body scalar `astore` whose `aref` an earlier
   `guard_present` checks skips its presence-bit set and reserves no
   `present` register (`astorePresenceProven`). Exit-stub copies of a store
   keep the bit. The rotation went 73 → 65; on `bench/` nsieve-bit −6.6%,
   nbody −1.1%, scalar −0.66%, mean −0.19% (JIT on, instruction counts;
   nothing above +0.04%).
2. *Constant keys as immediates.* An `aref` whose key is an int constant
   in `[0, 2^24]` (`prove.arefConstIdx`) gets no register or spill cell,
   and its key konst, no longer read in the body, proves `.none` and
   emits nothing. Its consumers fold the key into the address:
   `[data + k*w]` for loads and stores (16-byte stride on the value
   lane), `cmp qword [tbl+asize], k` for `guard_bounds`, and the
   immediate `bt`/`bts qword [present + (k>>6)*8], k&63` for the presence
   bit. The exit map gets no row for the token, and exit adapters skip
   placing it. `astore_append` now shares `emitAStore`'s lane stores. The
   read-and-write rotation went 65 → 55 and the `a[1]` rotation 37 → 35.
   On `bench/`: nbody −1.6%, scalar −1.0%, binary-trees −0.06%, the rest
   within ±0.004% (the scimark rows exit at startup).
3. *Per-iteration base sharing.* A table no hoisted home covers (one read
   out of another table, or a slot whose base home lost to pressure) had
   its `data`/`present` loaded by every consumer. Consumers of one
   (table, field) now share a range, from the first to the last. The first
   loads the base into a register (`Alloc.sharedBase`), and the rest read
   that register. `arrayBaseUse` is the one table of which op reads which
   base, for the home reservation, the ranges and the lowering. A range
   never spans a body callout or the preheader marker. Exit stubs and
   adapters never share. A shared base is rematerializable, so a
   transient evicts one before any value spills. It takes the base with
   the furthest last consumer, but one the instruction itself reads goes
   last. The analysis also lost two scans it had: callouts are found once
   (the GC audit, the ranges and the save area read the one list), and
   the proven-present stores come from the reservation walk, where
   `astorePresenceProven` had rescanned the trace before every store
   (quadratic in trace length). Measured neutral: the suite within
   ±0.03% (nothing above +0.07%), nbody +0.01%, and the array-of-arrays
   probe at 89 instructions per iteration either way. Register pressure
   starves it. In that probe, homes hold 8 of the 9 allocatable GPRs, the
   element table itself spills, and the one free register goes to
   `present` until the next transient evicts it. The mechanism pays only
   once pressure drops. Compile cost on nbody is +~7k instructions per
   trace.

**Register pressure** (the three levers Bart picked after item 3, in
order: konsts as immediates, homes only the prologue and exits need, the
pinned GPRs). In the array-of-arrays probe, homes hold 8 of the 9
allocatable GPRs and each body konst took the ninth for a `movabs`.

1. *Konsts as immediates* (LuaJIT's `asm_isk32` and `ra_rematk`). An int,
   bool or nil konst whose payload sign-extends from 32 bits gets
   `Loc.imm`: no register or cell, run-once or not, and the konst emits
   nothing. `Place.imm` reaches every reader, and the exhaustive switches
   make each one decide. ALU ops take `op reg, imm32` (`mul` the
   three-operand `imul`), a compare `cmp reg, imm32`, a shift by a
   constant count resolves every leg at compile time, and stores, exit
   flushes and back-edge moves write the immediate. A reader that needs
   a register materializes it in its scratch. A konst some float op reads
   keeps its home: from a register its promotion is one `cvtsi2sd`, from
   an immediate a `mov` as well (partialsums went +0.43% before this
   rule). On `bench/` (instructions, JIT on): nsieve-bit −15.3%,
   sieve_int −3.0%, nsieve −2.9%, array3d −2.8%, euler14-bit −2.4%,
   spectral-norm −1.4%, scalar −0.8%, repack −0.7%, recursive-fib −0.6%,
   nothing above +0.05%. The probe went 89 → 87 instructions per
   iteration.
2. *Homes only the prologue needs* (`SlotInfo.prologue_only`,
   `HomeReads`, `evictPrologueOnly` in `nativegen_alloc.zig`). In a
   `.loop` trace, an invariant slot whose load no body instruction reads
   from its home is prologue-only. Hoisted guards don't count as reads,
   and neither do `aref` and the array ops that go through a seated base:
   they read the base, not the table. Run-once reads count (the run-once
   region runs per entry), and so does a `len` read when the trace
   appends. Such a slot still gets a register, but it is the first to
   give it up: when a slot home, computed home, base home, shared base or
   transient would spill, the slot's home moves to a frame cell instead.
   The prologue still loads it into the register and stores it to the
   cell, and exits read the cell. A table qualifies only once all the
   bases it needs have seated, because an evicted table whose base then
   fails to seat would be read from the cell in the body (nbody +0.5%
   before this rule). The prologue loads a cell-homed table together with
   its checks and base loads, so they read it from `rax`. One-shot traces
   don't take part: their prologue runs as often as their body. Spilling
   every prologue-only slot up front instead of on demand cost nsieve
   +0.49%. On `bench/` (instructions, JIT on, against item 1):
   nsieve-bit −9.5%, spectral-norm −7.6%, array3d −1.7%, str_manip
   −0.8%, scalar −0.7%, partialsums −0.5%, str_find_match −0.3%. The worst
   regression is nsieve-bit-fp at +0.05%, which grows with N: every
   chained entry re-runs the prologue, and the cell store is one more
   instruction per hop. Compile cost is about +27k instructions on nbody.
   The probe went 87 → 71 instructions per iteration.
3. *The pinned GPRs* (`AbiEvict`, `Alloc.abi_cell`/`abi_shadow`/
   `exitView` in `nativegen_alloc.zig`, `emitAbiPark`/`emitAbiRestore`/
   `abiBase` in `nativegen_emit.zig`). The native ABI pins rdi (tags),
   rsi (payloads), rdx (`*NativeResult`) and rbx (the completed
   counter). Bart scoped this to the first three, on demand. A `.loop`,
   non-precise trace may give them to body transients. A given-up value
   is stored to a frame cell at `body_entry` (one store per entry, after
   the prologue has read it), and every exit stub's head reloads it (one
   load per exit taken). Everything after the head (the flushes, the
   ledger, the doc 56 adapters, linked handoffs, the trampoline) sees the
   ABI it always did. Those adapters read exit-snapshot values where the
   body left them, so excluding exit-read values from the three registers
   left the probe's `p[2]`/`p[3]` spilling. Instead, a value an exit reads
   (`markExitReads`, or a φ's back-edge value) may take one: the head
   first saves the register to a shadow cell, and exit code reads it there
   through `Alloc.exitView`. The location map and page facts read that
   view too. A register goes when a transient or shared base would
   otherwise spill or evict a shared base, after the prologue-only homes.
   rdx goes up front when the body has an int `%` or `//`: the per-
   division park (two moves per iteration) becomes one store per entry.
   Two rules keep a value out of a register it would lose:
   - a body callout in its range, since argument staging writes all
     three registers;
   - for rdx, an int division in its range, since `idiv` clobbers it.
   rdi and rsi stay pinned when the back-edge flushes a write-only slot.
   rsi also stays when a body `href` or `uref` loads a seeded cell from
   the slab. A run-once one loads the cell (`abiBase`); a body one could
   too, so this rule is about cost, not correctness. Precise traces flush
   mid-iteration snapshots at their exits and keep all three.
   `-Dabi-stress=true` gives every eligible trace all three up front and
   hands them out first; the suite and the hashgate pass that way.
   Mutations caught: no shadow store, no reload, no callout rule (the new
   lowering test and the stress suite), no division rule, and no
   write-only rule. Dropping the `href`/`uref` rule keeps the suite
   green, as it should. On `bench/` (instructions, JIT on, against item
   2): grid_matmul −19.1%, grid_matmul_f64 −13.6%, array3d −12.1%,
   nsieve-bit −9.0%, scalar −2.3%, repack −1.6%, spectral-norm −1.6%,
   binary-trees −1.4%, nbody −1.3%. Every regression above noise (the
   scimark runs +1.2%, co_churn, io_lines, pairs_hash) shows the same
   delta in tier-0, from the `proc` module landing in between, not from
   this item. Compile cost is about +140k instructions per nbody trace,
   mostly the bigger exit-stub heads (`AbiEvict.init` about 21k). The
   probe went 71 → 65 instructions per iteration, with no body spills and
   no division park.

*Item 2's homes move to the slab* (`Loc.slab`, `Place.Mem` in
`nativegen_alloc.zig`). A memory place used to be a frame displacement.
It is now a base register and a displacement, and code that writes one
takes `Mem.frameDisp`, which asserts the base is rsp. An evicted
prologue-only slot no longer takes a frame cell: its home is its own
payload cell, `[rsi + slot*8]`. Nothing in the trace writes an invariant
slot, and the prologue's home load is a raw payload load for every kind,
so the cell holds the home's value for the whole run. The prologue skips
the cell store it made per entry, which was item 2's nsieve-bit-fp cost.
Exits record the place as `ExitPlaceTag.slab`, and the doc 56 adapters
read it from the slab, which they run with. Only the prologue and exit
code read such a home: by definition no body or run-once instruction
does. Both see rsi as the slab, also in a trace that gave rsi to body
values (item 3): the prologue runs before `body_entry` parks it, and
every exit stub's head reloads it first. A frame-cell fallback for those
traces was built, then dropped: without it the suite, the abi-stress
suite and the oracle comparison in the item 2 test (whose `.tight` and
`.pressure` modes give rsi up) all pass. Mutations caught: a slab place
one cell off (the suite, broadly), and no prologue skip for a slab home
(the `frameDisp` assertion). The bigger `locToPlace`/`placeOfRef` stopped
being inlined, costing about +64k instructions per nbody compile, so both
are `inline`; the remaining compile cost is about +7k (callgrind,
nbody 1000). On `bench/` (instructions, JIT on, against item 3):
nsieve-bit-fp −0.15%, nsieve-bit −0.08%, spectral-norm −0.04%, str_gmatch
−0.02%, array3d −0.01%. The worst regression is nbody at +0.008%
(compile cost). The tiny scimark runs and while_shortcircuit_probe move by
a few hundred to a thousand instructions. The probe is unchanged: it
evicts no prologue-only slot.

**Precise traces take the widen-eviction probe.** `wide` stores into an
array whose lane widens after the trace is recorded. An ordinary trace
whose prologue fails for that reason is evicted and re-recorded (the
widen probe on a zero exit). D6 had left the probe out for precise
traces. A precise trace has no side traces to grow past the narrow lane,
so it failed its entry check until the anchor gated. The precise
prologue-exit arm now runs the same probe, on zero iterations only (the
registers are then entry-coherent). The change was committed by mistake
in f5479e4 (a parallel commit that took `interp.zig` whole); the code and
its test are as described here.

**Measured** (`bench/embed/tracecall.py`, N = 1M, flag on in a shadow
build, checksums match; instructions per iteration):

| Shape | tier-0 | JIT, flag on, §5.10.6 | JIT, flag on, now |
|---|---:|---:|---:|
| `min` | 479 | 369 | 368 |
| `w4` / `w8` / `w16` | 607 / 791 / 1159 | 2431 / 3126 / 4517 | 392 / 420 / 501 |
| `wide` | 1096 | 1129 | 476 |

`cb`, `tw`, `two` and `fail` are unchanged. The pure-guest rotation
`a, b, … , k = b, c, … , a + i` over eight locals (10M iterations) took
450 instructions per iteration with the JIT on (gated to tier-0; tier-0
421) and now takes 23. On `bench/` the change is neutral: instruction
counts move at most +0.17% (JIT on) and −0.10% (tier-0), with means of
+0.008% and −0.002% over 47 programs.

Tables and strings, pure-guest, 10M iterations (instructions per
iteration):

| Shape | tier-0 | JIT before | JIT now |
|---|---:|---:|---:|
| tables rotated, unused | 223 | 252 | 29 |
| tables rotated, `a.x` read | 317 | 346 | 43 |
| strings rotated, unused | 223 | 252 | 17 |
| strings rotated, `#a` read | 274 | 303 | 15 |
| tables rotated, `a[1]` read | 331 | 360 | 37 |
| tables rotated, `a[1]` read, `a[2]` written | 561 | refused | 73 |
| bools rotated, `if a` (period 3) | 253 | 282 | 9 (unrolled ×3) |
| `a, b = b, (i % 3 == 0)` | 251 | 280 | 36 |
| `a, b = b, (i * 7919 % 13 < 6)` | 307 | 337 | 38 |

`bench/` is neutral again (tables and strings: means −0.003%, both tiers;
bools: +0.001% tier-0, +0.000% JIT; carried arrays: every program within
±0.01% JIT on, except three scimark rows that exit at startup, ~327k
instructions, within ±0.06%).

Tests: native rotation tests for ints, floats, tables and strings, and
8-mode equivalence tests that include type changes (a table with a
metatable joining the rotation, a string turning into a table)
(`interp_native_test.zig`), bool copies with the same (a copy turning into
a number and a string; a bool swapped with a number), and the period-3
rotation's unroll from all three starting states (`interp_bool_test.zig`).
Doc 30 c4b's `w ← w` fixture now compiles and
matches tier-1a, and a carried string whose write-back is the host callee's
load fails closed (`nativegen_lowering_test.zig`). Array reads through a
carried table match tier-1a through a size change, a lane change and an
entry type change; a `guard_lane` before the marker and a grid read
through a carried table both bail (`nativegen_carriedheap_test.zig`); a
read-and-write rotation compiles, and an 8-mode test includes a float
lane, a short table and a string (`interp_native_test.zig`). Also a precise host trace
whose array lane widens (`interp_hosttrace_test.zig`). Without the new
code, each test fails.

### 5.11 Tier-1a

The tier-1a precise executor gets the same four arms and the coherent
snapshot form. The flush, the shim, the statuses, the coherent exits and
the seed-span handling are shared code, so the root set and the
execute-once behaviour are identical between tiers. §5.7's proof covers
its unrooted `values` scratch.

### 5.12 Leaf host functions (Phase 4, Q3)

A host function registered as **leaf** (a new `mh_register_fn` flag)
promises no C API call other than reading its arguments and
`mh_error_set`. The promise is checked in every tier, so tiering stays
invisible. While a leaf runs, every other C API entry sees
`vm.leaf_call_active`, does not perform its operation, and latches
`vm.leaf_violation`. What it returns depends on its return type:

- `mh_status` functions return `MH_ERR_API` ("not allowed from a leaf
  host function");
- functions without a status (`mh_output`, `mh_last_error` and
  `mh_warnings` return `mh_str`; `mh_output_clear` and
  `mh_warnings_clear` return `void`, `capi.zig:555`–`:575`) return an
  empty string or nothing.

The value constructors and readers that need no VM (`mh_nil`,
`mh_int`, `mh_value_*`, …) are allowed, as they are pure.
`cHostCall` checks the latch after the callback returns. A violation
fails the call as `lua_error` ("leaf host function called a forbidden
API") even if the callback returned success, so a host that ignores the
refusal cannot hide it. Phase 4 tests that case. A leaf cannot move the
epoch, so it is never disturbing.

**What a leaf skips.** A leaf can neither re-enter nor allocate, and
cannot move the epoch or collect. So a leaf site has no
`guard_host_epoch`, raises no `suspend_depth`, and needs no budget
re-check. Its seeds are safe for the same reason as in §5.5: nothing
runs above `stack_top`.

**What it keeps: the preflush and the frame writes.** Revision 3 also
skipped the flush and marshalled arguments from SSA values. That left
the slab stale for every slot other than the results, so a result-tag
exit through `C_B1` would have resumed tier-0 over stale locals (carried
homes can be newer than the slab, `nativegen.zig:747`). The leaf path
therefore keeps §5.5's `S_B` preflush, and writes `frames[depth-1].pc =
B` and `in_flight`. That keeps every coherent exit legal under §5.2's
placement rule, and it locates an error at `B`: `cHostCall` locates
errors inside the call (`capi.zig:1130`, reading the frame pc,
`interp.zig:1761`), before any cold path could run. The placement rule
for a leaf site is `guard_native`, `call_host` (leaf), then the
`host_result` ops, with no epoch guard between them.

A partial materializer (flush everything but the results at a
result-tag exit, and skip the preflush) would save the flush. It is a
later optimization, measured against the Phase 0 numbers, not part of
Phase 4.

It still needs a precise trace, because the call remains execute-once.
Phase 4 compares caught error messages across tiers, and tests result
drift after several iterations with changing carried locals.

## 6. Determinism and replay

- **Tiering decisions.** Nothing new reads a clock, an address or host
  state to decide tiering. Admission depends on bytecode, observed types
  and `Native.disturbs`, a count of VM-boundary events (below).
- **Output equivalence.** Every tier keeps "each guest `.call` of a host
  function invokes it exactly once, with the same arguments, in the same
  order relative to every other observable effect". §5.4 keeps it
  through exits; §5.5 keeps the guest state and root set the host can
  observe identical to tier-0's.
- **GC timing.** A collection inside a callback runs at the same point
  and over the same roots as in tier-0 (§5.5, §5.10). After an exempt
  allocation the budget check sends the trace to tier-0 before a
  collection could fall due on trace (§5.6).
- **The epoch and the disturbance count are deterministic.** They count
  VM-boundary events the host caused, so they are functions of the
  host's behaviour, which the determinism envelope already treats as an
  input. Whether a trace exits or is retired after a call depends on
  them, but neither changes output.
- **Record/replay.** Still refused while host functions are registered
  (doc 59 E6). When E6 lands it logs in `callHostNative`, which the shim
  calls, so traces cannot bypass it.
- **The commitment this changes.** Doc 00 (`:710`, "Every host call is
  an effect and a trace barrier … the JIT does not trace through it")
  and doc 02 (`:28`, a native call is a trace barrier; host-mediated
  suspension depends on that). With this design a host call is an
  execute-once effect a precise trace may contain. Host-mediated
  suspension is not built; when it is, a suspending host call still ends
  the trace (a new status). Approved by Bart (Q1: yes).

## 7. Alternatives considered

### 7.1 Trace stitching (LuaJIT's answer for `lua_CFunction`)

End the trace before the call, let tier-0 make the call, and start a new
trace after it. It needs no flush, no epoch and no change to the barrier
commitment. But every iteration pays a trace exit, a tier-0 `.call` and
a trace entry, the seam cost docs 16, 17 and 56 spent months shaving. On
the callback loop the seams would dominate. It is the fallback for what
§5.3 refuses, not the main path.

### 7.2 Leaf-only, no callbacks (LuaJIT's FFI model)

§5.12 on its own. Cheapest per call, but it covers only host functions
that never touch the VM; the Rust crate's typed closures often do. A fast
path, not the whole answer.

### 7.3 A full optimizer barrier instead of the epoch guard

Revision 1's open question. In a precise trace there is no forwarding or
hoisting to barrier: the trace is dupe-only. What the epoch guard
protects is the seeds and the SSA values computed before the call; a
barrier would have to re-seed after every call. The epoch check is one
load and compare plus the budget compare. Moot until §7.4.

### 7.4 Ordinary (optimized) traces with forced resume-coherent exits

Revision 1's design: keep the trace ordinary and force every post-call
guard onto doc 56's resume-coherent path. Review round 1 showed why it
fails today: loop-done guards are refused by `exitAttachable`
(`trace_exit_attach.zig:351`); helper exits, ordinary arms, sibling
handoffs, region bridges, silent paths and ledger-cap yields each need
their own execute-once audit (`nativegen.zig:2574`); doc 56's sunk-store
replay would undo callback writes (`nativegen_adapter.zig:258`).
Precise mode has already done that work for one execute-once effect.
When doc 45's optimizer integration lands, host-calling traces get
optimized with it; that is the general path (Z-6), and it helps `tnew`
traces too.

### 7.5 Root the suspended trace's state instead of the epoch proof

Make every live machine value and seed a GC root during the call (a
stack map at the call site). It would let the trace continue after a
collection. But it keeps alive what tier-0 frees (§5.5), which breaks
doc 61's tier-identical root set, and the trace would still need the
epoch for everything else a callback changes. Rejected.

## 8. Performance budget (Rule #20)

Provisional until Phase 0 measures. Fixed costs per call: the call
itself (`cHostCall` plus the C function, about 80 instructions), the
callout save/restore (up to 21 lanes, `nativegen_emit.zig:1521`, about
40), the shim (about 40), the epoch and budget checks (about 6), and one
tag check per result. The flush is per window slot (two stores each).
Precise traces are not optimized, so the body costs more than an
ordinary trace's.

- **Minimal callback loop** (§1): at most 250 instructions per iteration
  with the JIT on (740 today).
- **Wide window** (8 live locals, one seeded global, one table store per
  iteration): at most 320. Phase 0 measures today's tier-0 number for
  the same shape. Phase 0 also varies the argument count, the window
  size and the number of seeds, and reports how the flush scales.
- **Disturbing hosts.** A host that calls back, or writes a table, on
  every call: one epoch exit, then a `guard_native` exit and a
  retirement per trace that calls it, then today's tier-0 path with the
  JIT on inside callbacks. Steady state must match today within noise.
  Phase 0 covers two cached traces calling the same native, and a host
  whose callback fails on every call and is caught by `pcall`.
- **Hot nested work under suspension.** A host whose first disturbing
  call runs a long guest loop: that one call runs on tier-0. Phase 0
  measures it against today, so the cost of threshold 1 (Q4) is a
  number, not a guess.
- **Tier-0 overhead.** `callHostNative`'s epoch compare (every host call,
  every tier), the `suspend_depth` check at the top of every patched
  handler (every patched back-edge) and in the cached-entry predicate,
  and the entry lease (every trace entry) are measured by the usual instruction-count A/B on
  `bench/` and the host-call benchmark, each in the phase that adds it
  (Phase 1 for the epoch and suspension checks, Phase 2b for the lease).
  None may cost more than noise on `bench/`.
- **No regression** in `bench/` (none of them call host functions): the
  usual A/B, tier-0 and JIT-on, plus native residency (`--jit-stats`) on
  the new benchmark.

The benchmark runs through the C API (a C runner like the one used for
4fed40b, or `embed/rust/mahina/examples/`), because only the C API
registers host functions. The coherent-exit ABI, the statuses and the
GC lifetime protocol (Phases 2a and 2b) land before any trace executes a
callback (Phase 2c).

### 8.1 Phase 0 measurements (2026-10-11)

The instrument is `bench/embed/tracecall_probe.c`, driven by
`bench/embed/tracecall.py`: one guest loop shape per run, user-space
instructions from `perf stat` at 0 and N = 1,000,000 iterations, tier-0
(`MH_NOJIT`) and JIT on, ReleaseFast, HEAD `ee13835`. Both modes print
the same checksum for every shape. Instructions per iteration (for `two`,
per host call; the `nest` row is a total):

| Shape | What it is | JIT off | JIT on | Budget |
|---|---|---:|---:|---:|
| `min` | §1's loop, `host_id` a global | 690 | 721 | ≤ 250 |
| `minl` | the same, `host_id` in a local | 657 | 688 | |
| `gid` | control: a guest function | 875 | 14 | |
| `a0` / `a4` / `a8` | 0 / 4 / 8 arguments | 694 / 778 / 938 | 725 / 809 / 969 | |
| `w4` / `w8` / `w16` | 4 / 8 / 16 carried locals | 825 / 1049 / 1497 | 856 / 1080 / 1528 | |
| `s1` / `s4` | 1 / 4 globals read | 768 / 1101 | 799 / 1132 | |
| `wide` | §8's shape: 8 carried locals, a global, a table store | 1540 | 1571 | ≤ 320 |
| `cb` | the host calls back every call | 1254 | 1285 | = today |
| `tw` | the host writes a guest table every call | 1025 | 1056 | = today |
| `two` | two loops calling one host, which starts calling back after 1,000 calls | 1373 | 1405 | = today |
| `fail` | the host's callback fails every call, `pcall` catches | 29,097 | 29,128 | = today |
| `nestq` | control for `nest`: a two-argument host, never disturbing | 759 | 790 | |
| `nest` | `nestq` plus one call, the 1,000th, that runs a 100,000-iteration guest loop: that call's total (both runs end right after it) | 33.8 M | 1.6 M | |

What the numbers say:

- **Today the JIT costs host-call loops about 31 instructions per
  iteration** and wins nothing: the loop never compiles, and the gated
  anchor is still paid on every back-edge.
- **The call itself is about 115 instructions; the rest is tier-0.** A
  callgrind run of `minl` (tier-0, a baseline-CPU build so valgrind
  runs, about 650 per iteration) splits the host-call funnel into
  `callHostNative` about 35, `cHostCall` 68 and the C function 12. The
  §8 estimate of 80 for `cHostCall` plus the C function holds. `opCall`'s
  host arm adds about 60 (frame bookkeeping and the result copy). The
  remaining ~475 is the dispatch around the call (register loads, the
  loop, the arithmetic), which a trace removes.
- **The targets stay, and the projection is at or over them.** A
  precise snapshot is full: it names every register of the anchor
  window, dead temporaries included (`trace_snapshot.zig`'s contract).
  The flush (`emitPreciseSnapshotFlush`, `nativegen.zig:723`) skips a
  slot only when its value is its own invariant load, which in these
  loops means a register the body never writes. A register written
  later in the iteration still holds the previous iteration's value at
  the call, in its home, and is flushed from there. A slot costs two
  instructions from a register home and three for a constant, a pinned
  value or a spilled payload. The bytecode (`compileNumericFor` lays out
  `idx, limit, step, var` contiguously; the expression temporaries sit
  above the locals) gives, at the call:
  - `minl`, 12 registers: `n h s idx limit step i`, then `r7` (the sum),
    `r8` (the copy of `s`), `r9` (the result), `r10` (the callee) and
    `r11` (the argument). Never written in the body, so skipped: `n`,
    `h`, `limit`, `step`. Flushed: the other 8. About 16–24
    instructions.
  - `wide`, 28 registers: `n h t a…k idx limit step i`, then `r15…r21`
    (the multiple assignment's `b…k`), `r22` (the new `k`), `r23`
    (`a + h(i)`), `r24` (the copy of `a`, then `G1`), `r25` (the
    result), `r26` (the callee) and `r27` (the argument). Skipped: `n`,
    `h`, `t`, `limit`, `step`. Flushed: the other 23. About 46–69
    instructions.

  Argument gathering stays in the shim (§5.8): `gatherScratch`
  rebuilds each argument's `Value` from the slab's two lanes and copies
  it into contiguous scratch. `cHostCall` passes that buffer to the C
  function as is (`mh_value` has `Value`'s layout), so there is no
  per-argument conversion. The gather for one argument is inside the
  shim row below. Projected per traced iteration:

  | Cost | `minl` | `wide` |
  |---|---:|---:|
  | Funnel: `callHostNative`, `cHostCall`, the C function | 115 | 115 |
  | Callout save and restore (21 lanes) | 42 | 42 |
  | Call setup and the shim, gathering included | ~45 | ~45 |
  | Epoch and budget checks | ~6 | ~6 |
  | Flush | 16–24 | 46–69 |
  | Result tag check and load | ~3 | ~3 |
  | Loop body (`wide`: shuffle, global, `%`, table store) | ~15 | ~50 |
  | **Total** | **~242–250** | **~307–330** |
  | Budget | ≤ 250 | ≤ 320 |

  `minl` meets its target across the range, with no margin at the top;
  `wide` may miss by up to ten. This is a projection from component
  costs, not a measurement. Phase 3 re-runs the probe, and a shape over
  budget is a Phase 3 failure to fix, not a number to revise. The flush
  is the term that grows with the window, and it flushes slots no one
  reads. Two ways to shrink it, for Phase 3 to choose between if the
  probe misses:
  - **Skip slots dead at the resume pc.** Tier-0 writes a dead register
    before it reads it, and doc 61 Phase 1's masked root walk already
    ignores and scrubs dead registers, so a dead slot's stale slab value
    is never observed. Any other reader of the slab (a debugger view,
    replay's keyframes) would have to accept the same rule. At the call,
    `minl` has 4 live flushed slots of 8 (`idx` and the call's three
    operands), for ~234–238 in total, and `wide` has 12 of 23 (`idx`,
    `i`, `r15…r21`, the copy of `a`, the callee and the argument), for
    ~285–297.
  - **A sparse snapshot form.** It records only the live slots, so the
    flush loop never sees the dead ones. `SnapshotSlot.slot` exists for
    this (the contract calls it a validation change, not a schema
    change). It saves the same instructions, and it also makes snapshot
    vectors smaller.
- **Scaling, today, in tier-0:** about 20–40 instructions per argument,
  56 per carried local and 110 per global read, mostly dispatch (each
  argument's `move` and the reads around it). Under a trace a carried
  local costs its flush (2–3). An argument also keeps its gather (the
  lane loads and the copy into scratch) and whatever the host does with
  it, provisionally 10–25 more. Phase 3 reports the measured slopes.
- **Disturbing hosts set the regression baseline.** `cb`, `tw`, `two`
  and `fail` must stay at today's JIT-on numbers within noise once
  Phase 2c lands (§5.9's exits and retirements are one-off).
- **The cost of threshold 1 (Q4), for this workload.** `nest`'s
  disturbing call comes after 999 quiet calls, so under this design the
  loop is a trace by then and the call is made from it, suspended: its
  100,000-iteration guest loop runs on tier-0. Today the same call runs
  with the JIT on inside the callback. Measured against `nestq`, with
  both runs ending right after that call, it costs 33.8 M instructions
  on tier-0 and 1.6 M with the JIT on. The projected price of suspension
  is the difference: about 32 M, or about 320 per callback-loop
  iteration, once per native (the native is then blacklisted, §5.9). It
  is a projection. The suspended call cannot be measured before
  Phase 2c, and the per-iteration figure is this loop's tier-0 to JIT
  ratio, not a constant: a callback loop with more work per iteration
  costs more. (Run on to N = 1,000,000 with the JIT on, `nest` costs
  another 1.4–2.6 M over `nestq` beyond the call itself, and the figure
  varies between identical runs. That is how the call changes the rest
  of today's loop, not the cost of the call; TODO.md, "A guest callback
  slows the host-calling loop that follows it".)
- **`fail` is dominated by a pre-existing bug**, not by the call:
  `compiler.lineFromOffset` rescans the source from byte 0 for every
  located error and backtrace frame, so each lookup is linear in the
  prefix it scans; about 76% of the 29,100 (TODO.md, "Every located
  runtime error rescans the source for its line").
- **Tier-0 overhead of the new machinery** cannot be measured before it
  exists. Phase 1 runs the A/B of the epoch compare and the
  `suspend_depth` checks, and Phase 2b the A/B of the entry lease, on
  `bench/` and this probe, against the numbers above.

## 9. Open questions for review (decided 2026-10-10)

- **Q1.** Amend doc 00 and doc 02 so a host call is an execute-once
  effect a precise trace may contain (§6)? **Bart: yes.**
- **Q2.** Callbacks from a trace-called or recorded host call run with
  the JIT suspended in v1 (§5.9)? **Bart: yes.**
- **Q3.** Leaf host functions (§5.12): in v1, as a later phase, or never?
  **Bart: part of this plan, as Phase 4.**
- **Q4.** A native stops being traced after its first disturbing call
  (LuaJIT's rule), or after a threshold (§5.9)? Threshold 1 bounds the
  suspended-callback cost; a higher one keeps tracing hosts that rarely
  disturb, at the price of more suspended calls and retire/re-record
  churn. **Bart: like LuaJIT, threshold 1.**
- **Q5.** `nwanted == all_results` and multret arguments (doc 27):
  deferred past v1? **Bart: deferred; tracked in TODO.md.**

Revision 2's Q4 (count trace-initiated calls against
`max_native_reentry`) is withdrawn: it would make the recursion limit
depend on the tier (§5.8, Codex round 2 #8).

## 10. References

- LuaJIT: `lj_ffrecord.c:162-195` (`recff_nyi`, stitching),
  `lj_record.c:794` (`rec_call_specialize`), `lj_crecord.c:1264-1332`
  (`crec_call`, the bool-result guard at `:1301`), `lj_asm_x86.h:757`
  (`asm_callx`), `lj_opt_mem.c:168`, `:839` (forwarding across calls),
  `lj_ccallback.c:716` ("bad callback"), `lj_ccall.c:1199` (callback
  blacklist), `lj_gc.c:668`, `:762` (on-trace GC).
- mahina docs: 00 (§Embedding), 01 (trace lifecycle), 02 (determinism),
  04 (snapshot/replay schema), 10 (cross-frame tracing), 17 (sibling
  handoff), 23 (body callouts), 27 (multret), 39 (peeling), 45 (precise
  deopt, D5, D6), 54 (inline frame motion), 56 (resume-coherent exits),
  59 (embedding API, E6), 60 (the hand-written host-call entry), 61
  (in-flight frames, GC liveness, Phase Q, F1/F3).
- mahina source: `trace_recorder.zig:4101` (`host_barrier`), `:1687`
  (`needs_precise`), `:1741` (precise snap stamping), `trace_snapshot.zig:247`
  (`validate`), `irinterp.zig:832` (`guard_gc`), `:845` (string helper
  failure), `:1388` (precise restore), `nativegen.zig:774` (flush kinds),
  `:2721` (precise materializers), `nativegen_alloc.zig:515`
  (write-dominated homes), `:659`, `:1626`, `:1743`,
  `nativegen_emit.zig:1521`, `interp.zig` `callHostNative`, `:1198`
  (seeding), `:1761` (error location), `:2314` (`callValue` reentry
  count), `:3237` (recording feed), `:4645` (`.precise_error`
  consumer), `:5980`, `:6081`, `:6158`, `:6259` (patched-entry bypass
  sets), `:6761` (tier-0 host
  dispatch), `:7702` (grid deflation in `indexGet`), `capi.zig:1130`
  (`raiseLocatedError`), `trace_ir.zig:854`, `:872`, `:887`
  (`isSideExitGuardOp`, `exitIsPreEffect`, `requiresPreciseSnapshot`),
  `trace_code.zig:162`, `:343`, `table_runtime.zig:30` (status
  ordinals), `gc.zig:757` (`willFree`).

## 11. Review round 1 (Codex and Antigravity, 2026-10-10): dispositions

Both CHANGES REQUESTED. Receipts: `docs/reviews/doc63/codex-rev1.md`,
`antigravity-rev1.md`. The central change: host calls force precise
recording (§5.3), which answers the execute-once findings with machinery
already built and tested for `tnew`, instead of auditing every exit
route of an ordinary trace (revision 1, now §7.4). Section numbers below
are revision 2's.

| Finding | Disposition |
|---|---|
| Codex 1, AG 1: loop-done guard not attachable, motivating loop aborts | Precise loop-done exit uses the resume materializer (§5.3). |
| Codex 2: helper exits outside the guard set | Precise snapshot required on every exit-capable op; Phase 2 extends the predicate and adds a finalize check (§5.3). |
| Codex 3, AG 2: armed exits, sibling handoff, `ordinary_guard` | Precise pages refuse links and patch windows; `call_host` in `isStateEffectOp` (§5.1, §5.3). |
| Codex 4: flush order; sunk stores replayed over callback writes | Precise traces sink no stores; the flush is the precise materializer in its own order; the epoch exit materializes nothing (§5.4, §5.5). |
| Codex 5, AG 4: `pc = B + 1` breaks doc 61 masking | `pc = B` during the call, `B + 1` on success, `in_flight` kept on error (§5.4). |
| Codex 6: seeds beyond the window; raw cell seeds | Protected span covers seeds; root-set equality argued and asserted (§5.4). |
| Codex 7, AG 6: episode state cannot be saved and restored | Nested execution runs with the JIT suspended (§5.8, Q2). |
| Codex 8: nested execution can retire the suspended trace | Suspension forbids retirement; Phase Q defers sweeps (§5.8). |
| Codex 9, AG 5: epoch misses deflation, `__index`, GC budget | Epoch drawn at the VM boundary, whitelist of pure accessors, GC budget re-checked (§5.5). |
| Codex 10: post-call `slot_load` is hoisted | `host_result` op with its own SSA identity (§5.1). |
| Codex 11: `guard_func` cannot guard a Native | `guard_native` (§5.1). |
| Codex 12: error ABI undefined | Status table and consumer contract (§5.7). |
| Codex 13, AG 3: leaf path reads stale slab, error state | Leaf args marshalled from SSA; cold materialize on error (§5.10). |
| Codex 14, AG 7: phasing and budget | Rooting and suspension in Phases 1–2; budget split and provisional (§8). |
| Codex 15: LuaJIT bool-result guard | Corrected (§2). |
| AG 8: epoch guard IR and snapshot | `guard_host_epoch` with an empty snapshot at `B + 1` (§5.1, §5.5). |

## 12. Review round 2 (Codex and Antigravity, 2026-10-10): dispositions

Codex CHANGES REQUESTED, Antigravity APPROVE WITH CHANGES. Receipts:
`docs/reviews/doc63/codex-rev2.md`, `antigravity-rev2.md`. Section
numbers below are revision 3's. The main changes: a named slab-coherent
snapshot form used for every exit after the call, including errors
(§5.2); protection of seeds separated from rooting (§5.5); a written
proof for values held across the call (§5.7); the callback blacklist
that bounds suspension (§5.9); Phase Q's F3 amended (§5.10).

| Finding | Disposition |
|---|---|
| Codex 1, AG 1: empty snapshot fails validation; no recorder minting | Coherent snapshot form with its own validation, placement rule, admission and executor handling; `C_B`/`C_B1` minted per site (§5.1, §5.2, Phase 2a). |
| Codex 2: host errors restore the pre-call snapshot over callback writes | Failure exits through `C_B`, writing nothing; test with mutation, collection and failure (§5.1, §5.8). |
| Codex 3: seed copies root what tier-0 frees | Seeds protected from overwrite but scrubbed, not rooted (`trace_seed_span`); test with `gc_stress` off (§5.5). |
| Codex 4: deferring retirement does not protect weak constants | Logical invalidation at sweep, deferred physical destruction, `Native` constants in F1, F3 restated; Prerequisite B (§5.10, Phase 2b). |
| Codex 5: recording-time callbacks feed the recorder; gates incomplete | `callHostNative` suspends while recording; a disturbing call aborts the recording; seven gates enumerated, each tested (§5.3, §5.9). |
| Codex 6: result-type failure loses the actual result | Tag checked before unboxing; mismatch exits through `C_B1` with the results in the slab; the four test shapes listed (§5.1). |
| Codex 7: precise traces do have heap homes | "No heap φs" replaced by the epoch proof and a call-site rule in `nativegen_alloc`; tests with a carried table and `tnew` (§3, §5.7). |
| Codex 8: Q4 changes the recursion limit by tier | The shim does not count reentry; `host_out` sizing argued without it; Q4 withdrawn and replaced (§5.8, §9). |
| Codex 9: leaf error located before cold materialization | Leaf path stores `pc = B` before the call (§5.12). |
| Codex 10: helper OOM retries | Confirmed pre-existing precise-mode bug; Prerequisite A, fixed first (§5.4). |
| Codex 11: callback performance bound vs suspension | Disturbing natives stop being traced (Q4), so suspension is bounded; Phase 0 measures hot nested work and varies args, window and seeds; Phases 2a/2b before 2c (§5.9, §8). |
| Codex 12, AG 2: whitelist contradiction; `mh_string_new`; `A_rem` | Exemption table with an argument per function; `A_rem` in `aux` from the `guard_gc` pass; the check's formula stated (§5.6). |
| Codex 13: precise ≠ loop-only | §3 separates precise limits from native admission; v1 admission policy stated in §5.3; head-anchored host calls a Later item. |
| AG 3: leaf results and cold-path frame writes | Leaf entry writes results to the slab; cold path sets `in_flight` and `stack_top` (§5.12). |
| AG 4: status ordinals | Pinned 0–4; ordinal test extended (§5.8). |
| AG 5: unguarded `host_result` | Every result is tag-checked, so its kind is concrete, never `.boxed` (§5.1). |

## 13. Review round 3 (Codex and Antigravity, 2026-10-10): dispositions

Codex CHANGES REQUESTED, Antigravity APPROVE WITH CHANGES. Receipts:
`docs/reviews/doc63/codex-rev3.md`, `antigravity-rev3.md`. Section
numbers below are revision 4's. Both found the round-2 dispositions
sound for the ordinary call path; the remaining gaps were trace
lifetime, the suspension gates' ordering, the blacklist's reach, and
the leaf path.

| Finding | Disposition |
|---|---|
| Codex 1: a logically retired trace panics in `traceById` before the precise consumer | Precise terminal results are handled through the entered-trace borrow before live-id resolution and post-run drains; `final_trace_id == ct.id` asserted; success and failure tests (§5.10). |
| Codex 2: release point ignores entry-patch borrows; Phase Q's transaction not isolated | Phase Q split into logical and physical work; physical batch (incl. patch drain) queued and run at the outermost entry wrapper after its last patch access; storage reserved at commit (§5.10). |
| Codex 3: seeds become gaps on error | Seed span scrubbed to nil before its descriptor is cleared on error; `xpcall`-handler collection test (§5.5). |
| Codex 4: leaf result exits through `C_B1` without a coherent slab | Leaf keeps the preflush and frame writes; skips only the epoch guard, suspension, seed span and budget check; leaf placement rule stated (§5.2, §5.12). |
| Codex 5: cached entry at `interp.zig:7088` and patched non-live recovery run before the gates | Suspension checked before any JIT decision or mutation: in the cached-entry predicate and at the top of each patched handler, before `unpatchSlot`; tests for both (§5.9). |
| Codex 6: blacklist reaches only one trace; failed calls skip it; funnel's early return | `guard_native` checks the disturbance count before every traced call; counting in a `defer` covers failure; Phase 0 benchmarks two callers and caught failures (§5.1, §5.9, §8). |
| Codex 7: `mh_error_set` justification wrong | Exemption re-argued (stages text, no guest state); staged-then-success test (§5.6). |
| AG 1: `site` lacks `S_B` and the callee; `guard_native` lacks its operand | `HostCallSite` with `preflush_snap` and `callee_k`; `guard_native callee, k` with `snap = S_B`; `call_host`'s `snap = C_B`; finalize links them (§5.1). |
| AG 2: per-call scratch in trace metadata; `Vm` may move | `host_epoch` on `Heap` (stable, baked); the pre-call value in a spill slot or tier-1a local; the site table is read-only (§5.1, §5.6). |
| AG 3: native code has no `*Vm` | Shim takes the baked `*NativeSeedCtx` (its `vm` is valid for the episode) and a baked site pointer (§5.8). |
| AG 4: F3 assertion needs the executing trace | `TraceState.suspended_trace`, set by the shim; at most one (§5.10). |

## 14. Review round 4 (Codex and Antigravity, 2026-10-10): dispositions

Codex CHANGES REQUESTED, Antigravity APPROVE WITH CHANGES. Receipts:
`docs/reviews/doc63/codex-rev4.md`, `antigravity-rev4.md`. Section
numbers below are revision 5's. The main change: seeds are no longer
protected by raising `stack_top`; the epoch proof covers them, which
keeps tier-0's stack limit and removes the error-path scrub.

| Finding | Disposition |
|---|---|
| Codex 1: raising `stack_top` over seeds changes the stack limit | `stack_top` exactly as tier-0's native arm sets it; seeds stay above it, unrooted, and are read only after an epoch-clean call, when nothing can have written there; debug check plus capacity-boundary tests (§5.5). |
| Codex 2: physical retirement gated only by suspension | Physical work needs `suspend_depth == 0` and no entry lease, for every retirement source including blacklist exits; `TraceState.entry_leases` (§5.10). |
| Codex 3, AG 2: no release point for recording-time suspension | Second release point: `callHostNative` lowering `suspend_depth` to 0 with no lease; tests for collections during recording and an aborted recording (§5.10). |
| Codex 4, AG 1: shim cannot name its trace | Dispatcher publishes the entered `ct` as `TraceState.executing` (a borrow, not a lookup); callee read from the slab; `callee_k` dropped from the site (§5.1, §5.8). |
| Codex 5: bypass provenance in head/continuation handlers | Head and continuation bypasses dispatch `&st.proto.code[cur_pc]`, loop handlers keep their virgin path; straight-line test (§5.9). |
| AG 3: tier-1a has no seed context | `ExecCtx.seed_ctx`, filled by the dispatcher (§5.8). |
| AG 4: `IrInstr` operand layout | Field table in §5.1; `host_result`'s expected type in `ty`. |

## 15. Review round 5 (Codex and Antigravity, 2026-10-10): dispositions

Both APPROVE WITH CHANGES. Receipts: `docs/reviews/doc63/codex-rev5.md`,
`antigravity-rev5.md`. Both audited §5.5's claim that an epoch-clean
host call writes nothing above `stack_top`, and found it holds.

| Finding | Disposition |
|---|---|
| Codex 1: leaf refusal for APIs without a status | Refusal by return type, a latched violation, and `cHostCall` failing the call even on a success return; test (§5.12). |
| Codex 2: wrong seed-context address for tier-1a | `self.trace.registry.native_seed_ctx`; a missing context refuses before any host call (§5.8). |
| AG 1: who raises `suspend_depth` | Exactly one owner per call: the shim for traced calls, `callHostNative` only for recording-time calls; the second release point applies only to the latter (§5.9, §5.10). |
| AG 2: `callHostNative` does not write registers | The shim copies the returned `host_out` slice and nil-pads (§5.8). |
| AG 3: site index operand | `call_host` carries the site in `a` like the others (§5.1). |
