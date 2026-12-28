# Time-travel debugger over DAP — Design

Status: partial — P0 to P5, P6a and P6b landed; P6c landed but for a decision on the Rust epoch's cost; P7 and the P4 leftovers outstanding
Owner: Bart
Last updated: 2026-12-24

## Implementation status

Tracking the gap between this design and what's on the main branch.
Tick items as they land; move whole sections to "done" once
everything inside them is checked.

### Done

- [x] **Decisions D1–D14** (§2): settled with Bart, 2026-11-11.
- [x] **Review round 1** (§14): Codex and Antigravity, 2026-11-11. Every
  finding is applied or answered there.
- [x] **Review round 4** (§14): the P6b and P6c plan (§9.6), by Codex and
  a Claude agent, 2026-11-14. Every finding is taken or answered there.
- [x] **P0 — variable names in every Proto** (§4). The compiler emits
  `locals` rows (name, pc range, location: register or folded literal) and
  `upval_names` (`src/bytecode.zig` `LocalVar`, `Proto.localName`,
  `Proto.upvalName`). `bc_names` names locals and upvalues, so runtime
  errors read "(local 't')" / "(upvalue 'f')" as Lua 5.4 does; a traceback
  names a function expression from its call site; the viz replay labels
  registers with local names and lists folded `<const>`s
  (`wasm_entry.zig` `encodeLocals`, `viz/src/snapshot.ts`).
- [x] **P1 — exact resume from a keyframe** (§6.1). Landed 2026-11-11
  (ff05bca, 9af2266, 8156b59, 852e0e7, 3b825a7, a36c910, 824e821). How it
  differs from the plan is in §6.1's follow-up.
  - [x] The keyframe carries `VmState` (v22, v24): the Xoshiro state,
    `safepoint_seq`, `committed_effect_seq`, the effect cursor (the log's
    length in record mode), `warn_enabled`, `io_errors`, both pins, the
    system groups, `exit_status` and the last clock value
    (`keyframeser.zig` `restoreVmState`; v25 for the clock).
    The pins are stored, so the log-prefix scan is gone.
  - [x] Restore resumes inside the prologue without counting the step
    again (`Vm.resume_at`, `resumeEntry`).
  - [x] The host-ref table, its free list and the park are captured
    (`HostRoots`, v23).
  - [x] The `Vm` and `Heap` field audit. It found `exit_status`; the
    other fields are transient within an instruction, supplied by the
    host, rebuilt at init, or already carried.
  - [x] The effect log holds bytes and scalars only, a VM can record into
    and replay from a log it does not own (`Vm.shareEffectLog`), and a
    replay interns a string entry when it consumes it (`loggedValue`). The
    encoded-size count lives on the log (`EffectLog.encoded`).
  - [x] Gate: `src/keyframeser_corpus_test.zig`. Every `.lua`/`.mah`
    under `tests/` (embedded by `build.zig` as `program_corpus`) is
    recorded against a fake clock, seed and environment. Then, at nine
    cuts, the gate replays to the cut, restores, replays on, and compares
    the output, the final snapshot bytes and the effect cursor. It asserts
    that some program collects. `tests/programs/` holds the eight corpus
    programs.
- [x] **P2 — the debugger core, forward only** (§3, §5, §7). `src/debug/`
  covers the items below, and does no I/O.
  - [x] The session and its live VM (`src/debug/session.zig`). It
    attaches through `Vm.debug` (`interp.DebugHooks`), whose check runs in
    the dispatch prologue after the suspend point, and only in `.full`
    dispatch. A stop is in place: the driver's `stopped` callback runs on
    the VM's own stack, inside a native's activation frame as well. The
    session holds the JIT suspended while attached (`raiseSuspend`). This
    slice includes stop on entry, `pause`, requests taken while the
    program runs, `terminate` (`Error.DebugTerminated`, which `pcall`
    cannot catch and which leaves the VM idle and reusable), and the end
    stop (§5.5). Tests are in `src/debug/session_test.zig`. They show one
    stop per program step, and that a session with stops leaves the same
    step count and final snapshot bytes as a plain tier-0 run.
  - [x] Line breakpoints, including pending ones
    (`src/debug/breakpoints.zig`; how it differs from the plan is in
    §5.2's follow-up). Tests are in `src/debug/breakpoints_test.zig`.
  - [x] The pure-read evaluator (`src/debug/eval.zig`, §7.3), with
    `Session.evaluate` on the top frame, plus conditional breakpoints and
    hit counts (`N`, `>= N`, `% N`, counted where the condition holds).
    String literals go through `src/strlit.zig`, which is the compiler's
    decoder lifted out so the two cannot disagree. Tests are in
    `src/debug/eval_test.zig`; one shows that evaluating at every stop
    leaves the step count and the final snapshot bytes unchanged.
  - [x] Evaluate reads a folded `<const>` (§4 `literal` rows) from the
    chunk's source text (`Session.addSource`, or the VM's own loaded
    chunks). Without the source it refuses, naming that as the reason.
  - [x] Step in, over and out (`Resume.step`, `Session.stepDone`), with
    `granularity: "instruction"` as well as lines. How it differs from the
    plan is in §5.3's follow-up. Tests are in `src/debug/step_test.zig`.
  - [x] Evaluate in any frame (`Session.evaluateIn`), on any coroutine's
    stack, with the stack (below).
  - [x] Error stops at every site where an error is raised (§5.4),
    with the `uncaught` and `caught` filters
    (`Session.setExceptionFilters`), the error's text and value
    (`Stop.exception`), and `evaluate` in the raising frame. How it
    differs from the plan is in §5.4's follow-up. Tests are in
    `src/debug/error_test.zig`.
  - [x] Threads, the stack, scopes, and variables with slot-order paging
    (`src/debug/inspect.zig`; how it differs from the plan is in §5.5's
    and §7.2's follow-ups). Tests are in `src/debug/inspect_test.zig`.
    One shows that inspecting everything at every stop leaves the step
    count and the final snapshot bytes unchanged.

- [x] **P3 — `mahina dap`** (§8). `src/dap/`, with `mahina dap` in
  `main.zig`. How it differs from the plan is in §8.1's follow-up.
  - [x] The DAP envelope (`wire.zig`) and the message bodies (`types.zig`).
  - [x] The adapter (`adapter.zig`), which does no I/O: initialize,
    launch, `configurationDone`, breakpoints (conditions, hit counts,
    pending ones that bind at launch), exception filters, threads, pause,
    continue, the three steps with granularity, stack trace, scopes,
    variables, evaluate with expandable results, `exceptionInfo`,
    `disconnect` and `terminate`. Program output goes to `output` events.
    Tests are in `src/dap/adapter_test.zig`: a scripted client that reacts
    to each message.
  - [x] The stdio host (`stdio.zig`): a reader thread that wakes the
    running program through `Session.notifyRequests`, and the descriptors
    moved off fds 0 and 1 so a program cannot reach the protocol. The
    program's stdin is a file (`RealSystem.stdin_file`). A test runs the
    real `mahina dap` over pipes (`tests/cli_stdio_test.zig`).

- [x] **P4 — history and reverse** (§6). Landed 2026-11-13. How it
  differs from the plan is in §6.7's follow-up.
  - [x] The session records its run into a log it owns that the live VM
    and the scratch VMs share (`Session.startRecording`, `history.zig`),
    with count-based adaptive keyframes under one memory budget, thinned
    by gap over age, zoom keyframes first.
  - [x] Scratch VMs restored from keyframes replay history in
    `.replay` mode (`travel.zig`): `stepBack` (over, in, line or
    instruction), `reverseContinue` (breakpoints, error stops, then the
    start of history), forward steps and continue in history, the hand-off
    to the live VM at the frontier (prologue, raise and end), terminate
    in history, zoom-in keyframes, and output that prints once.
  - [x] The end of the program is a stop when history is on, so it can
    be stepped back from.
  - [x] The effect log is cut before the oldest keyframe when keyframes
    are dropped (`EffectLog.dropBefore`), so the budget holds for the log
    as well.
  - [x] Barriers: every `proc` call that cannot be recorded runs live
    (`Vm.beginBarrier`, `DebugHooks.barrier`), and history restarts at the
    next keyframe.
  - [x] DAP: `stepBack`, `reverseContinue`, `loadedSources`, the launch
    members `history`, `historyBudget`, `stepBackMode` and `verifyFrontier`,
    and `console` events for entering and leaving history, trimming and
    barriers. Tests: `history_test.zig`, `travel_test.zig`, the P4 tests of
    `adapter_test.zig`.
  - [x] `source`: a chunk with no file of its own (`load`ed text, a
    synthetic name such as `=stdin`) gets a `sourceReference` (its root
    proto's id + 1, the same in every VM of the session), and `source`
    serves its text. `loadedSources` lists every chunk of guest code the
    live run has loaded (P4 leftovers, 2026-11-13).
  - [x] Line visits are exact in history: `CallFrame.visit_pc`, carried by
    keyframes (snapshot v26), replaces `LineVisits` (§5.2 follow-up, P4
    leftovers, 2026-11-13). Tests: the one-line loop and the coroutine
    loop in `travel_test.zig`, at every keyframe interval up to 8 and 12.
  - [x] `restart` (§6.5): served when the host can rebuild the VM
    (`Host.renew`; `mahina dap` can). It ends the run however it is held,
    then reads, compiles and launches the program again with the last
    launch arguments (or the ones the request sends), empty history and
    the same breakpoints (P4 leftovers, 2026-11-13). Tests: the restart
    tests of `adapter_test.zig`.
- [x] **P5 — Zed** (§8.3, 2026-11-13). `editors/zed` registers
  `[debug_adapters.mahina]` (schema `debug_adapter_schemas/mahina.json`)
  and a debug locator over the "mahina: run" task; `get_dap_binary` starts
  `mahina dap` from the binary the language server uses. `tests/dap/`
  drives the real `mahina dap` through seven scripts and compares the
  transcripts (`tests/dap_test.zig`). Building it found and fixed two
  bugs: a breakpoint in a `require`d module never bound, and the adapter
  could abort on exit in Debug builds (§8.3, as built).

### Outstanding

- [ ] **P4 leftovers.**
  - Host functions without a pure or effect flag are barriers too (§6.2);
    that arrives with the embedded API (P6).
  - A barrier takes a keyframe at the next capturable prologue, so a
    program that polls `job:poll()` in a tight loop takes one per poll.
    Whether that needs a rate limit is for P7 to measure.
  - Keyframe and zoom overhead against the 15% budget, and the keyframe
    ratio (Q-B), are unmeasured (P7).
  - A stop past a barrier that cannot take a keyframe (inside a native
    activation, or at the end of the program) cannot be reversed from
    until the next one; the replay says so on the console.
- [ ] **P6 — embedded attach** (§9; the plan is §9.4 for P6a and §9.6
  for P6b and P6c, reviewed in rounds 3 and 4; the decisions open are in
  §9.5 and §9.6).
  - [x] **P6a — attach, forward only.** The byte pump and its queue,
    `mh_debug_*`, the TCP helper, DAP `attach`, `MH_TERMINATED`, the
    boundary raise hook, Zed's attach configuration, the Rust `Debugger`.
    - [x] `MH_TERMINATED` and the entries' exit funnel (`leave` in
      `capi.zig`); tests: `capi_debug_test.zig`'s terminate tests.
    - [x] The boundary raise hook (`entryFault`). Building it found that a
      value the host's own `mh_call` of `error` raised reached it as
      "LuaError"; fixed in `describeFault`.
    - [x] The adapter's attach mode (`Adapter.initAttach`, `pollOnce`,
      `Session.quiesce`, the output tee); tests: the "attach mode" tests
      of `adapter_test.zig`.
    - [x] The pump (`src/dap/pump.zig`), `mh_debug_*` and the header's
      debugging section, with the raw declarations in `mahina-sys`;
      tests: the pump tests of `capi_debug_test.zig`, the debug epoch
      test, and the C smoke test's initialize round trip.
    - [x] The TCP helper (`src/debug_tcp.zig`, `mh_debug_attach_tcp`);
      tests: the "tcp" tests of `capi_debug_test.zig` (a client, the
      newest-wins reconnect, five framings dropped, a reader waiting for
      room), and the C smoke test.
    - [x] The Rust `Debugger` and its feeder (`mahina::Debugger`,
      `Feeder`, `Transport`); tests: the debugger tests of
      `embed/rust/mahina/tests/integration.rs` (a breakpoint stop over
      the host's transport, a TCP client told on drop, a drop inside a
      callback), and `a_feeder_crosses_threads`.
    - [x] Zed's attach configuration (`editors/zed`: `request_kind`,
      `get_dap_binary` returning the host's connection, the schema's
      attach branch, `dap_config_to_scenario`, the README); tests:
      `an_attach_connects_to_the_hosts_port`.
  - [x] **P6b — host function flags** (planned in §9.6, reviewed in round 4;
    landed 2026-11-14, its Rust item moved to P6c).
    - [x] First: the Rust crate's leak of every VM that registered a
      function (`Weak` in `CallbackData`, 0bef94b). Test:
      `dropping_the_last_vm_frees_a_vm_that_registered_a_function`.
    - [x] `mh_register_fn` takes flags (`MH_FN_PURE`, `MH_FN_EFFECT`),
      and Rust's `register_fn` takes `FnKind`. Registrations
      (`capi.Registration`, `Registrations`) have slot-and-generation
      ids, and `HostBinding` carries the id and the kind
      (`function.HostKind`). Tests: the flags and registration-id tests
      of `capi_test.zig`.
    - [x] A pure registration's host side kept until history no longer
      reaches its Native's death. `cHostDestroy` offers it to the session
      (`DebugHooks.retain`, `interp.Retained`), and `History.retain` keeps
      it with the step it died at. `releaseRetained` (run by `trimLog`)
      lets it go once the oldest keyframe and any running scratch VM
      (`hold_step`) are past that step, or at detach. Its bytes count in
      `resident`. Tests: the two "swept pure registration" tests in
      `capi_scratch_test.zig`.
    - [x] Snapshot v27 `HeapHostNative { registration, flags }` (obj_type
      10), restored through `NativeRegistry.host` (`HostResolver`) with
      `Native.createHost`. Test: "doc 86 v27" in
      `keyframeser_restore_test.zig` (UnknownNative without a resolver or
      for an unknown registration; two registrations of one name restore
      as two).
    - [x] The session's host resolver, and the scratch binding
      (`capi.scratchBind`, `ScratchHost`). A pure registration must still
      be registered; an effect or plain one may be gone, since a replay
      never calls it. The binding's destroy frees only its own context.
    - [x] The pure contract, enforced always (`EntryBlock.pure`,
      `checkFatal`'s entry class, `callPure`, `Vm.host_flags.guest_calls_refused`
      and `Error.GuestCallRefused`). As built, `mh_debug_feed` and
      `mh_debug_close` stay allowed inside a pure function: a feeder may
      call them from another thread, and they touch only the pump's
      queue. Tests: `capi_pure_test.zig`, and Rust's
      `a_pure_function_cannot_run_guest_code`.
    - [x] `keyframeser.restoreInto` / `restoreSnapshotInto`, and the
      scratch box (`capi.scratchFor`, given to the history as
      `Options.scratch`). Travel restores and drops its scratch VMs through
      it. A scratch box's `live` names the live box; its `leave` returns
      the status unchanged, and pure calls go through the same `callIn` as
      live ones, with the scratch box as `mh_vm`. Test: "a replay calls a
      pure function again" in `capi_scratch_test.zig`.
    - [x] Rust: moved to P6c (2026-11-14, below). Only a recording
      session makes a scratch box, and until P6c an attach session keeps
      no history, so in P6b no Rust host can reach one. Built now, it would
      ship without an end-to-end test. Building it found a further case
      the plan did not name: `Handle` caches its raw `mh_value`, a pointer
      into the live heap, so in a scratch call a handle must resolve
      through its ref in the scratch box (`mh_ref_get`), not the cache.
    - [x] Effect, wait and plain functions are barriers while a session
      records; a pure one is not. They go through one funnel,
      `Vm.callHostNative` → `callHostBarrier` → `DebugHooks.host_barrier`,
      so every host binding gets the barrier, not only the C adapter's.
      Barriers coalesce (`History.markBarrier`): a second one while one is
      pending changes nothing, and none is due sooner than `min_steps`
      after the last cut (`History.last_cut`). A plain function's first
      call puts one console line naming it, once per registration. Without
      history the call runs as it would undebugged. Tests: "doc 86 §9.6"
      in `debug/history_test.zig` (1,000 plain calls take keyframes at the
      periodic rate, not one per call).
    - [x] Pure calls are made again in a replay; a replay that reaches a
      plain function stops there without calling it. Tests: the first two
      tests of `capi_scratch_test.zig`.
    - [x] The purity digest under `verify_frontier`. Every pure call goes
      through `Vm.callHostDebugged` under a session, which hands its results
      to `DebugHooks.host_returned`. The live run notes `(step, digest)`
      (`History.notePure`, `purityDigest`: a string's bytes, another heap
      object's id, a scalar's bits). A replay's call must match the next
      one (`travel.checkPure`, from `History.pureFrom` at the keyframe's
      step); one that does not fails the trip and names the function. The
      notes before the oldest keyframe are dropped with it. Building it
      found that travel's console dropped any message over 200 bytes; it
      now allocates instead. Test: "with verify_frontier, a replay names a
      pure function" in `capi_scratch_test.zig`.
  - [ ] **P6c — the host log and the synthetic driver** (planned in
    §9.6). History and reverse stepping in an attach session.
    - [x] The outermost host entry as a boundary a keyframe can carry
      (`Vm.host_entry`, the descriptor, `resumeHostEntry`): snapshot v28,
      `Vm.runHostEntry`/`resumeHostEntry`/`canCaptureHere`
      (`keyframeser_hostentry_test.zig`).
    - [x] `src/hostops.zig`: the entries rebuilt on host operations, which
      are logged in the session's effect log (begin/end pairs around guest
      code, `park_clear` per entry, statuses in every record). The codec
      is `src/hostrec.zig`, behind `EntryBlock.record`
      (`capi.setRecording`); tests `capi_hostrec_test.zig`. As built, three
      records differ from the table above: a task function is a call
      target (`Target.task`), so there is no `task_lib` record; `iter_new`
      is one record, not `table_new` + raw sets + `ref_create`; and
      `iter_new` deflates inside its own record.
    - [x] Values by object id, and the scratch id index (seeded by
      restore, kept exact by the sweep): `src/idindex.zig`,
      `keyframeser.restoreIntoIndexed`, `Heap.sweepWith(indexed)`.
    - [x] Positions as `(step, cursor)` (`history.Mark`); idle keyframes
      (`Session.idleKeyframe` at attach, `DebugHooks.idle` from
      `hostops.parkClear` when one is due), `keyframeser.Program.none`,
      and the box state kept next to each keyframe (`Keyframe.host_wait`).
      As built, the phase is not a third coordinate: a keyframe's kind is
      read from the restored VM (idle at depth 0, inside an entry when
      `host_entry` is set). Effect functions and the wait being logged is
      `Vm.host_flags.logged`, one packed byte with
      `guest_calls_refused`: a separate `bool` reordered the whole `Vm`
      and cost the embed bench's `table_set` about 10%.
    - [x] The driver: performing operations, effect and wait replay, and
      divergence (`src/hostreplay.zig`, `travel.driveHost`; tests
      `capi_hostreplay_test.zig`, `capi_history_test.zig`). The log mark
      counts the log's memory (`EffectLog.held`), §6.3's follow-up.
    - [x] The adapter: history in attach, on by default. The host offers
      it through `adapter.Recorder` (`Host.recorder`, which the pump
      passes on from `capi`'s debug handle): `attach` takes `history`,
      `historyBudget`, `stepBackMode` and `verifyFrontier`;
      `supportsStepBack` follows the recorder. An idle `attach` starts
      recording with an idle keyframe at once; one served while the host's
      call runs starts it at the outermost entry's exit (`Adapter.atIdle`,
      from `Pump.idle`), and a reverse request before then says so.
      Detaching turns the box's recording off and frees the history
      (`Session.stopRecording`). Tests: "doc 86 P6c" in
      `capi_debug_test.zig` (stepping back across the host's entries with
      `verifyFrontier`, an attach served while running, random and io used
      before the attach, an attach without history).
    - [x] Rust (moved from P6b): `VmInner`'s pointer becomes a `Cell`, and
      the trampoline swaps in the box it was called with for the length of
      the call. A handle from before the call resolves through its ref in
      the scratch box, not its cached raw value, and is freed in the box it
      was made in. A handle made during the call records the scratch epoch:
      used afterwards it is `Error::Api`, and its drop frees nothing (the
      scratch box is gone, or is about to be). Test, end to end over an
      attach with history: a pure closure runs against the scratch box, and
      a `Value` kept past the call is refused ("a replay calls a pure
      closure against the scratch VM" in `tests/integration.rs`; with the
      swap disabled the replay diverges). As built (`ScratchCall`,
      `VmInner::live`/`epoch`/`epochs`/`deferred`):
      - A handle or table iterator from the VM's own box dropped inside a
        scratch call cannot be freed there (that box is stopped in the
        debugger). Its ref is queued and freed at the next `Debugger::poll`,
        or when the `Debugger` drops.
      - `Str::as_bytes` and `Clone` have no error to return, so on a value
        kept past its scratch call they panic; the pure contract
        (`FnKind::Pure`) forbids keeping one.
      - The epoch is a `u32` beside the cached value's tag, so a `Handle`
        stays 32 bytes. A VM that replays more than 2^32 pure calls panics
        rather than reuse an epoch.
      - `Value` is `#[repr(u64)]`. With the default layout, moving one went
        through byte-offset pieces that stalled store forwarding; table
        iteration lost 5% to it.
      - Cost, `boundary_bench` against the commit before (instructions
        retired, then wall clock): guest→host callback +0.7% / +6%;
        host→guest `&[Value]` call +6% / +21%; table get +3% / +15%; table
        iteration −1.5% / −3%. The checks themselves are a few instructions
        an operation. The rest moves by ±10% with how LLVM lays out the
        moves in the caller: three equivalent layouts each traded these
        lines differently, and none matched the old numbers on all of them.
    - [x] The embedded corpus gate (`src/capi_corpus_test.zig`). As
      built:
      - The suites' host work is re-expressed as five gate programs
        (values, host functions, call shapes, coroutines, tasks), since
        those suites run boxes with no session and check other things.
      - The session keeps a keyframe due at every prologue (`min_steps =
        1`) and every 64 log bytes (`log_share`), so idle keyframes follow
        host work as well as guest steps.
      - Each keyframe is classified from its decoded bytes; the first of
        each place, plus nine spread over the run, are restored and
        replayed to the end. Restoring all of them (about 2,500) took 42 s
        in Debug, against 1.2 s now. The gate fails when a place is never
        reached.
      - A replay runs under debug hooks that are never due, as a session's
        replay runs with hooks: a frame's `visit_pc` is kept, and a
        keyframe encodes it, only while hooks are attached.
    - [x] The rest of §9.6's tests, in `capi_history_test.zig`: two
      nested entries raising from a native at the same step, reverse-
      continued from the second to the first; stepping back across a ref
      freed and made again in its slot; a coalesced barrier (keyframes at
      the periodic rate, and history starting at the keyframe the last
      barrier fell due at). The corpus gate restores in a vararg entry
      with surplus arguments and inside a coroutine. The raise test found
      a bug, fixed with it: a scan that met its end at a raise in the
      host's nested call left that call failing, and the effect
      function's replay then read past the end of the log. That read
      replaced the pending `scanned` with a divergence. `travel.rewind`
      now keeps the first reason.
    - [ ] **Rust per-operation cost of the scratch epoch** (above). Every
      handle use and drop compares its epoch with the VM's. To make the
      common path free, capi could do the routing instead: refs made in a
      scratch box carry a reserved bit, and `mh_ref_free` defers or drops
      them itself. Measure before building; Bart decides whether the cost
      above is acceptable.
- [ ] **P7 — performance budgets** (§10). `zig build bench-debug` measures
  at the sizes in §10.
- [ ] **Q-B — the keyframe interval ratio** (§6.3). Measure tier-0 `.full`
  cost per step against capture cost per heap unit, and set the ratio that
  keeps keyframe overhead at about 10%.
- [ ] **Q-C — waking blocked waits** (§5.5). Confirm how an `aio` wait
  and a blocking file read observe a pause or terminate request, and wire
  them to the session's wake flag.
- [ ] **Defer — delta keyframes** (§6.7). Periodic full keyframes plus
  deltas of the objects written since the last one, found through a dirty
  bit. Build only once measured sessions show they are needed.
- [ ] **Equal step counts across tiers** (§6.1, Critical in TODO.md).
  Native and tier-1a code count steps as tier 0 does, and the cross-tier
  mask goes. It must land before the JIT runs in a debug session.
- [ ] **Defer — JIT in debug sessions** (§5.6). When a breakpoint is set,
  invalidate the traces whose span covers it. Until then a session runs
  tier 0.
- [ ] **Defer — typed arrays in keyframes** (§6.1). P1 planned to
  capture them, but no runtime path makes one: `object.TypedArray` has no
  constructor and the heap never allocates one (`gc.zig`, "Phase 9b"). So
  no keyframe can contain one, and a keyframe variant would have nothing to
  test it against. `keyframeser.zig` still refuses them with
  `UnsupportedObject`. Add the variant together with their constructor.
- [ ] **Defer — `setVariable` and side-effecting `evaluate`** (§7.3).
- [ ] **Defer — logpoints and function breakpoints** (§5.2).
- [ ] **Defer — `runInTerminal`** (§8.2). Interactive stdin for the
  debugged program.
- [ ] **Defer — viz breakpoints and stepping** (§11). The viz could use the
  same core through the wasm build.

## 1. Why this exists

mahina has a time-travel *visualiser* but no debugger. The viz replay
panel moves a slider over instruction or line steps. Each step re-runs the
program from step 0 at tier 0 (`wasm_entry.zig` `replayRun`), and the panel
has no breakpoints, step over or step out. Outside the browser there is
only `debug.traceback` (`stdlib/debug.zig`). You cannot stop a script in
Zed, look at its locals and step.

The runtime already has most of the pieces a reversible debugger needs:

- **A pause point.** The `.full` prologue (doc 42 §4.2, `interp.zig:5672`)
  runs on every instruction, and `SuspendCtl` (`interp.zig:792`) can stop
  there.
- **A clock.** `safepoint_seq` counts every instruction.
- **Whole-VM keyframes.** `keyframeser.encodeSnapshot` and `restore`, with
  resume (the F2c tests).
- **Deterministic replay.** An effect log (`EffectMode.record/replay`)
  replays every nondeterministic input byte for byte.
- **Located backtraces.** `backtraceFrames`, `FaultFrame` and
  `suspendedCoroutines`, the last written "for the step debugger".
- **A frame reader.** The LSP's sans-IO `Content-Length` reader
  (`lsp/jsonrpc.zig`), which DAP framing can reuse.

What is missing:

- runtime local and upvalue names (`bc_names.zig:14`);
- breakpoints and step conditions;
- keyframes taken during a run, and complete exact-resume state;
- a protocol server.

Doc 74 §7.7 deferred all of this to a debugger doc, which it called
"doc 75". That number went to process spawn, so the debugger doc is this
one.

## 2. Decisions

All decided by Bart, 2026-11-11.

- **D1 — scope.** Time travel from day one: forward and reverse stepping
  ship in v1.
- **D2 — clients.** DAP only, driven from Zed. There is never a VS Code
  extension (`CLAUDE.md`, Editors).
- **D3 — JIT.** Debug sessions run tier 0. Breakpoint-aware trace
  invalidation is deferred.
- **D4 — local names.** Always emitted, in every Proto.
- **D5 — reverse method.** Periodic keyframes plus re-running from the
  nearest one.
- **D6 — evaluate.** Pure reads only.
- **D7 — setVariable.** Not in v1.
- **D8 — breakpoints.** Line breakpoints with an optional condition and
  hit count. Error stops for uncaught errors and for errors caught by
  `pcall`.
- **D9 — unrecordable calls.** They run live and become history barriers.
- **D10 — history budget.** 1 GB by default, overridable in the launch
  configuration.
- **D11 — keyframe form.** Full keyframes with an adaptive interval and
  zoom-in. Delta keyframes are deferred.
- **D12 — embedding.** Attach is in v1, through a sans-IO core with an
  optional localhost TCP helper. Host functions declare pure or effect, and
  an unflagged one is a barrier.
- **D13 — debuggee stdio.** stdout and stderr become `output` events.
  stdin comes from a file, or is empty.
- **D14 — embedded history.** A full transaction log: every host API call
  that touches guest state is recorded, so reverse stepping works across
  host frames. Decided after review round 1.

## 3. Shape

```
 Zed ── DAP bytes ──▶ transport ──▶ debug.Session
                     stdio (CLI)      ├─ live VM   (tier 0, .full; paused in place at the frontier)
                     host pump        ├─ scratch VM (restored from a keyframe; replay only; disposable)
                     TCP helper       ├─ history   (session-owned effect + host-transaction log, keyframes)
                                      └─ breakpoints, evaluator, variable handles
```

`src/debug/` is the core. It does no I/O:

- `session.zig` owns the live VM pointer, the run state, the breakpoints
  and the history;
- `dap.zig` decodes requests into a tagged union and encodes responses and
  events;
- `history.zig` holds keyframes, barriers and the logs;
- `eval.zig` is the pure-read evaluator;
- `vars.zig` holds the variable handles.

The transports are thin:

- `mahina dap` links the core the way `mahina lsp` does;
- `capi.zig` exposes it to embedders.

The VM gains only a `debug: ?*DebugHooks` pointer, which is null in every
run that is not being debugged.

### 3.1 The live VM never moves backwards

The **live VM** is the program actually running. It owns the real file
handles, `aio` jobs, host bindings and host refs. It only ever runs
forward. When it stops, it stops **in place**: the prologue check, or a
raise hook, calls `session.stop(reason)`. That call runs the request loop
on the live VM's own stack until a request resumes it.

Because the stop is in place:

- it works inside a native's re-entry, a multret or a coroutine resumed
  from Zig, where `canSuspendHere` refuses (doc 68 §8);
- an error stop sees the raising frames before any handler unwinds them;
- an embedded host's own call stack is left as it is.

The furthest point the live VM has reached is the **frontier**. While the
live VM is stopped there, the user can go back. The session then restores
a keyframe into a **scratch VM** and replays to the target (§6.4). It
inspects, steps and continues within history, and the live VM stays
blocked in `session.stop`. When a forward operation in history reaches
the frontier, the session drops the scratch VM. The live VM's stop becomes
current again, and the operation continues there.

This means:

- nothing ever unwinds the live VM;
- no effect-mode switch is needed;
- external resources never have to be revived from a keyframe;
- the host's VM is never replaced.

A scratch VM never runs host code except leaf functions flagged
`MH_FN_PURE` (§9.2). Its files are detached as restored
(`keyframeser.zig:1183`), and its `aio` operations come back as restored
records (`stdlib/aio.zig:178`). Every effect it makes is fed from the log.

A scratch VM is discarded in one of two ways:

- **From its own stop**, for a further step back or a jump forward to the
  frontier. `stop` returns `Error.DebugRewind`, and the error unwinds
  scratch `exec` to the session driver. Two existing pieces of code need
  to know about it:
  - `catchable` lists it as not catchable;
  - the native error narrowing (`interp.zig:13112`) maps it through,
    as it does `Interrupted`, rather than to `HostError`.

  Coroutine propagation may tear down the scratch VM's stacks on the way
  out. That is fine, because the whole VM is dropped next.
- **From outside its exec**, by dropping it.

Restore errors, replay mismatches (`EffectKindMismatch` or
`EffectLogExhausted` before the frontier), OOM in a scratch VM, and any
other scratch failure all end the same way:

- the scratch VM is dropped;
- the error goes to the client as a `console` output event and a failed
  response;
- the session returns to the live VM's stop.

The live VM is never affected by these failures.

## 4. Variable names (P0, D4)

```zig
// in Proto
locals: []const LocalVar,        // sorted by start_pc
upval_names: []const []const u8,

pub const LocalVar = struct {
    name: []const u8,            // interned in the proto's string arena
    start_pc: u32,               // first pc where the binding is visible and initialised
    end_pc: u32,                 // first pc past its scope
    loc: union(enum) {
        reg: u16,
        constant: u32,           // a folded `<const>` binding: index into K (resolve.zig:86, compiler.zig:1230)
        none,                    // compiled away entirely
    },
};
```

The compiler already has the resolver's `Binding` for every local
(`compiler.zig` `Local.binding`). It writes a row when the local becomes
initialised, so `local x = x` shows the outer `x` during its own
initialiser. It closes the row at the end of the scope. Upvalue names
follow `UpvalDesc`.

The locals visible at pc p are the rows with `start_pc <= p < end_pc`.
When two visible rows share a name, the later row wins, which is how
shadowing works.

**Liveness.** A register-backed local is shown only if
`proto.reg_live` says its register is live at p. Otherwise it shows as
`<unavailable>`. The rule is the same for the live VM and for a scratch
VM, for two reasons:

- the GC already masks dead registers (doc 61), so an object in a dead
  register may have been collected, and reading it in the live VM would
  be unsound;
- keyframes tombstone dead registers (`keyframeser.zig:411`), and keeping
  them alive in a debug session would change GC timing and so diverge from
  the original run.

Memory is about 20 bytes per local plus the name, which is small next to
`spans`. Once P0 lands:

- `backtraceFrames` can name locals in faults;
- `bc_names.originOf` can say "local 'count'";
- the viz drops its `r0`, `r1` labels (`snapshot.ts:151`).

## 5. Forward debugging (P2)

### 5.1 The check, and when it runs

The check goes after `frame.pc` has been published for the instruction
(`interp.zig:5825`). That way a stop, a capture and an inspection all see
the current pc, never the previous one. It also stays inside the doc 42
ordering, after the line recorder and the suspend point:

```zig
if (self.debug) |d| if (self.safepoint_seq >= d.next_event_step or d.flags.load(.monotonic) != 0)
    try d.check(self, proto, pc);
```

**`next_event_step`** is the smallest of:

- the step a keyframe is next due at (§6.3);
- a scratch VM's target step;
- the frontier step, when running in a scratch VM.

**`flags`** is an atomic set by the session and the transport thread.
Its bits:

- *breakpoints present*: then `check` tests a per-proto bitset of
  breakpoint pcs, keyed by `proto.id` and built lazily;
- *stepping*;
- *pause requested*;
- *requests pending*: then `check` drains requests the client sent while
  the VM runs, such as `setBreakpoints`, `threads` and `disconnect`;
- *terminate requested*.

The check never allocates on the VM heap and never touches it, so it
cannot change GC timing or the step counter.

A session forces `ExecMode.full` and the canonical fallback at trace
entry (`interp.zig:8440`), so no trace runs (D3).

**Three predicates.** They are separate:

- *inspectable*: any prologue, or any raise site;
- *stoppable*: an inspectable point that is not in a `system` proto.
  Because stops are in place, a native re-entry is still stoppable;
- *capturable*: a point where `encodeSnapshot` holds a complete state.
  That means no native activation in flight, no pending multret
  (`interp.zig:949`), no error unwind in progress (`interp.zig:986`), and
  being in a prologue rather than at a raise site.

### 5.2 Breakpoints (D8)

**Binding a line.** `setBreakpoints` maps each line to the first stoppable
pc on that line, in every proto of that chunk, including nested
functions. A line with no code moves to the next line that has code. Each
breakpoint gets a stable `id`. The response carries the `line` actually
used and `verified`.

**Pending breakpoints.** A breakpoint for a chunk that is not loaded yet
stays `verified: false`. It binds when a chunk with that path compiles,
whether through `require`, `loadfile` or `load`, or through a keyframe
restore. Restore recompiles loaded chunks outside the ordinary load path
(`keyframeser.zig:1249`), so that path calls the same binding hook. When a
breakpoint binds, the session sends a `breakpoint` event with reason
`changed`, plus a `loadedSource` event for the chunk.

- **Conditions** use the pure-read evaluator (§7.3). A condition that
  fails to evaluate counts as false, and is reported once, as a `console`
  output event.
- **Hit counts** use `hitCondition` with `N`, `>= N` or `% N`. The count of
  a breakpoint is a function of the step: the number of times it was hit
  before that step. Each keyframe stores the counts at its step. A replay
  starts from those counts, and the session's own counts follow the
  current position, whether live or in history. A reverse scan computes
  candidate hits from the keyframe's counts without changing the
  session's counts (§6.5).
- **System code.** `system` protos, including `task.lua`, never take
  breakpoints and are stepped over.

**As built (P2, 2026-11-11).** `src/debug/breakpoints.zig`.

- **Sources.** A source is named by its chunk name (`Proto.chunk`): the
  main program's name, or `load`'s chunkname. Mapping a client's path to
  that name belongs to the transport (P3).
- **No load hook.** Every chunk the VM compiles at runtime, including a
  restore's recompile, is appended through `Vm.appendLoadedChunk`, and
  proto ids are unique per VM. So the session needs no binding hook in
  `require`/`load` or the restore path. While any breakpoint is set, the
  check runs at every prologue and compares `vm.loaded_chunks.len` with
  the count it has indexed. A chunk is indexed before its first
  instruction runs, because a call's prologue comes first.
- **`loadedSource` events.** These cannot rely on that check, which runs
  only while a flag is set. P3 should sync at every stop and every
  request drain.
- **Indexing.** A chunk is indexed once: every pc with a line, sorted by
  line, in O(code log code). Binding a breakpoint is a binary search, and
  the dispatch-time test is one bitset probe in the current proto, cached
  by proto.
- **Ids.** A `setBreakpoints` that keeps a line keeps that breakpoint's id.
- **Breakpoint and pause together.** When a breakpoint and a pause fall
  on the same instruction, they make one stop, reported as the
  breakpoint.
- **A stop per line visit, not per line's first pc.** This changes the
  binding rule above (Bart, 2026-11-11), so that a breakpoint on a
  one-line loop (`for i = 1, 3 do f(i) end`) stops on every pass. A
  breakpoint binds to every pc of its line, and stops where a §5.3 line
  visit begins (`session.LineVisits`). The test compares the activation
  (`CallFrame.call_seq` and proto) and pc of the previous prologue the
  check saw: a new visit is a change of line, or a pc at or before the
  previous one (a back-edge). The tracker keeps the last pc of each of
  the 32 most recent activations, so a frame returned into (by a call,
  or by a comparison metamethod, whose return may jump) is judged by the
  instruction it really ran last. When the activation is not kept
  (entry, a coroutine resuming after its yield, one older than that),
  the instruction before this pc is taken as its predecessor. The tracker
  resets whenever every flag clears, since after that the check stops
  observing prologues. Stepping (§5.3) uses the same tracker.

  **Follow-up (2026-11-13): the tracker became a field of the frame.**
  The fallback was wrong after a keyframe restore, not only in rare
  cases: a scratch VM starts with an empty tracker, so the first prologue
  of each activation was judged by `pc - 1`. In a one-line loop the pass
  begins with a back-edge on the same line, so with keyframes inside the
  loop `stepBack` skipped every pass (from line 3 of
  `for i = 1, 6 do s = s + i end` it went straight to the first pass).
  Bart chose a field of the frame (2026-11-13): `CallFrame.visit_pc` is the
  pc of the last prologue the frame ran while a session is attached. The
  VM sets it at every prologue under `Vm.debug` (in `.full` dispatch,
  before the check, which gets the old value as `last`), whether or not
  the check runs there. Keyframes carry it (snapshot v26, `FrameRef.visit_pc`;
  `no_visit` for every frame of a VM no session debugs, so the bytes stay
  tier-identical), and the history keyframe keeps the top frame's value
  from before its prologue (`Keyframe.last`), since a restore resumes
  past that prologue and the replay runs its check itself. The test is
  now a pure function, `session.visitStarts(proto, last, pc)`: no 32-deep
  table, no fallback, exact across coroutine resumes and across stretches
  where no check ran. `CallFrame` grew from 80 to 88 bytes. On the
  call-heavy rows it costs no instructions (recursive-fib, binary-trees,
  call_small_fn, call_two_shapes, ray: 0.0 to 0.4% fewer at tier 0 and
  with `--jit-native`, instruction counts, 2026-11-13).

### 5.3 Stepping

A step starts at a stop. It records the coroutine `C`, frame depth `D`,
proto `P` and line `L` at its start. A *line visit* begins at a stoppable
pc where one of these holds:

- the (proto, line) differs from the previous stoppable pc in that frame;
- a back-edge jumped to an earlier pc, as in `for i = 1, 3 do f(i) end`,
  where each pass is a new visit;
- a call has returned into the frame.

The step kinds stop at:

- **step in**: the next line-visit start anywhere, in any coroutine or at
  any depth;
- **step over**: the next line-visit start in `C` at a depth of `D` or
  less;
- **step out**: the first stoppable pc in `C` after the frame at `D`
  returns.

Three transitions need defining:

- **Tail calls.** A tail call replaces the frame at the same depth with a
  different proto. That counts as a line-visit start for step in and step
  over, because the (proto, line) changed.
- **Leaving the coroutine.** If `C` yields, finishes or errors out to its
  resumer during step over or step out, the step stops at the first
  stoppable pc in the resuming coroutine. A step therefore never becomes a
  silent continue.
- **Errors.** If an error unwinds past `D`, the step stops at the
  handler's next stoppable pc, or at the uncaught-error stop.

**As built (P2, 2026-11-12).** The driver answers a stop with
`Resume.step` (`kind` in, over or out; `granularity` line or instruction),
and `Flags.step` keeps the check running at every prologue until the step
stops. Where it goes past the text above:

- **Leaving the frame, for every kind.** Once `D`'s frame is gone,
  whether it returned or an error unwound it, any step stops at the first
  stoppable pc in `C` below it. This is the rule for errors above, applied
  to returns and to step in as well, so step in on a `return` stops in the
  caller as step over does. That pc is on the line of the call when code
  is left there (`f(1) * 1`), and on the next line when nothing is
  (`local a = f(1)`).
- **Leaving the coroutine, for every kind.** `C` is named by its header
  id (0 for the main stack), never by a pointer, so a coroutine that dies
  and is collected during the step cannot dangle. `C` has left when it is
  no longer on the running chain (the running coroutine and its `resumer`
  links). While `C` is `normal`, waiting on a coroutine it resumed, that
  coroutine counts as a call deeper down: step in stops in it, and step
  over and step out do not.
- **"A call has returned into the frame"** is not a visit start of its
  own. A call that returns into `D`'s frame goes on with the visit it was
  made in, which is what `LineVisits` (now `visitStarts`, §5.2) does for
  breakpoints. Otherwise,
  step over on `x = f() + g()` would stop on the same line after each call.
- **Tail calls.** mahina has no tail-call instruction: `return f(x)` is a
  `call` then a `ret`, so the frame at `D` is never replaced in place. The
  tracker would still treat a proto change at the same activation as a
  new visit.
- **Precedence.** Any stop ends the step. A breakpoint at the pc where
  the step would stop reports `breakpoint`, and so does one reached
  first. A pause that comes first reports `pause`.
- **Instruction granularity** stops at the next stoppable pc under the
  same coroutine and depth rules. Step in by instruction from entry makes
  as many stops as pausing at every stop does.

### 5.4 Error stops (D8)

`setExceptionBreakpoints` takes two filters:

- `uncaught` (Uncaught errors, on by default);
- `caught` (Errors caught by pcall/xpcall).

Raise hooks go before each place that transforms or unwinds a catchable
error. Codex listed these sites, and P2 checks each one:

| Site | Where | Filter |
|---|---|---|
| The dispatch error path, for errors from an instruction or a native | `interp.zig` ~4052 | depends on whether a handler exists |
| A synchronous protected call: `pcall` or `xpcall`, before the message handler runs | `interp.zig` ~4761 | `caught` |
| Coroutine resume propagation | `interp.zig` ~5039, ~5103 | per the outer handler |
| An error in a `__close` handler while unwinding | the TBC close path | per the handler |
| An uncaught error at the top level | `exec` return (`interp.zig:2868`) | `uncaught` |

To decide the filter, the hook asks whether a protected-call frame
encloses the raise on the current chain. A raise whose coroutine has no
handler, inside a chain that has one, counts as caught. A stop has reason
`exception`. Its text is the rendered error, and the session supports
`exceptionInfo`, giving the error value and the raising frame.

During a replay in a scratch VM, a raise stops only if that replay is a
user step or continue in history. A replay that is only seeking a target
step, or scanning for a reverse continue, records the raise as a
candidate (§6.5) instead.

**As built (P2, 2026-11-12).** One hook, `DebugHooks.raise`
(`Vm.debug.onRaise`), is called where an error first exists with its
faulting frames still live. The table's five sites collapse to two:

- **`catchExec`.** Every error that leaves a dispatch passes through it
  before anything catches or unwinds it. That covers an instruction or a
  native called from one, a coroutine's error (resumed by an instruction
  or from Zig), a `__close` handler's error (it runs in a dispatch of its
  own), an `xpcall` handler's error, and an uncaught error in the main
  chunk.
- **`protectedCallSync`.** A native that `pcall` calls directly
  (`pcall(error, "x")`) raises outside any dispatch. The hook gets the
  error value the call already holds, and the stop is at the `pcall`'s
  line.

**Raises with no dispatch of their own (2026-11-13).** Three more places
stop, all reached through the same hook:

- **A native handler or `__close` that raises** (`xpcall(f, error)`,
  `__close = error`) is a raise of its own, though no guest code ran
  since the error that brought the site there. The three sites that call
  a handler (`catchProtected`, `protectedCallSync`, `callClose`) call
  `DebugHooks.onNativeRaise`, which fires when the callee is a native and
  `DebugHooks.raises` did not move across the call (if it did, guest code
  inside raised and was reported). The stop is in the frame that was
  running: a native has no frame of its own.
- **A coroutine whose body is a native** (`coroutine.create(error)`,
  `coroutine.wrap(error)`) has only the VM's own frame. The stop is on
  the nearest resumer's stack that has a frame of the program's, at the
  resume (or the wrap function's call). `Location.thread` names the
  stack, and a step from that stop is of that stack.

**One stop per raise.** An error passes `catchExec` once per dispatch it
propagates out of. `DebugHooks.raise_seen` is set when the hook sees a
raise and cleared at the next prologue, because an error raised after
guest code runs again is a new one. That keeps a handler's or a
`__close`'s own error a stop of its own. The two places that raise a
dead coroutine's error again through its `wrap` function
(`catchInCoroutine`, `wrapSync`) mark it seen first. Otherwise a `__close`
that runs as the coroutine dies would clear the bit, and the same error
would stop twice.

**Caught or uncaught** is a walk of the running chain, reading frames
only (`Session.raiseCaught`). From the raise down, each stack checks two
things: a protected frame (`ctl.protect`, a `pcall` or `xpcall` from an
instruction), and a protected call made in Zig. `protectedCallSync`
brackets the latter with `protect_enter` and `protect_leave`, because no
frame records it.

The doc's sentence "a raise whose coroutine has no handler, inside a
chain that has one, counts as caught" is read as follows:

- A coroutine's resume catches its death (it returns `false, err`, and the
  program goes on), so such a raise is caught even when nothing above
  has a handler.
- A `wrap` function raises the error again in the resumer, where the walk
  goes on.
- For a `wrap` called from Zig, `runSync` now sets `Thread.wrapped` as
  the instruction path does.

**What a stop holds.** `Stop.exception` holds the error's `text` (the
error value its catcher will see), `caught`, the `err` code and the raised
`value` when one exists. None of this touches the heap:

- `Vm.faultText` is `synthErrorValue` split into text and intern, and the
  stop takes the text without the intern.
- A raised table renders by type, because no `__tostring` may run.

**Stop location.** The stop is at the raising frame, or the topmost
frame of the program's own code when the error came from the VM's own
(`Location.frame`), and `evaluate` reads that frame.

**Terminate.** The hook cannot fail, so every catcher runs as it would
undebugged. A terminate chosen at an error stop sets the terminate flag:
the next prologue ends the run, or `Session.run` does when the error ends
it first, with no end stop either way.

**Not covered yet.** An error that leaves a host's own call through the
C API (`capi.guestFault`) is reported as uncaught, and is P6's to refine.
Scratch-VM replays are P4.

### 5.5 Threads, stack, pause, end of program

- **Threads.** DAP threads are VM threads. Id 1 is the main stack, and
  each coroutine that exists is a thread named by its header id.
  - Every `stopped` event sets `allThreadsStopped: true`, with `threadId`
    the running coroutine.
  - A step request aimed at a coroutine that is not running fails with
    the message "only the running coroutine can be stepped".
  - The `threads` list is built at each stop, so coroutines that came and
    went in between do not matter.
- **Stack.** `stackTrace` comes from `backtraceFrames(.chain)` with each
  frame's pc, so lines and columns come from `spans`.
- **Pause and terminate.** Both set flag bits and take effect at the next
  prologue. A blocking host call, such as a file read or an `aio` wait,
  must see them as well. Q-C covers how each wait gets woken.
- **End of program.** When the program returns or exits, and also after
  an uncaught error, the session stays in a final stop: reason `pause`,
  with a description of "program ended". Reverse stepping still works
  there. `terminated` is sent only on `disconnect` or `terminate`, or when
  no history exists.

**As built (P2, 2026-11-12).** `src/debug/inspect.zig`, through
`Session.threads`, `stackTrace`, `scopes`, `variables` and `evaluateIn`.

- **Thread ids.** The main stack is 1 and a coroutine is its header id
  plus 1, because header ids start at 0 (the globals table's) and a
  coroutine's could otherwise be 1. A dead coroutine that is not yet
  collected is not listed. `threads` walks the heap, so it costs the
  heap's object count, once per stop.
- **The stack.** It comes from `Vm.contextFrames`, one row per frame,
  deepest first, with `stackTrace` paging by `start` and `levels`. The
  running coroutine's stack continues into its resumers' (`.chain`); any
  other thread lists its own frames, read from its saved context, and
  evaluate works in those frames too. A frame's `column` counts bytes
  from the chunk's source and is 0 when the session does not hold it;
  `start` and `end` are the span's byte offsets.
- **References are per stop.** A frame, scope or variable reference is a
  handle that a resume clears. Numbers are never reissued, so a stale one
  is refused (`InvalidReference`) and cannot name a later stop's handle.
- **Frame pcs.** A frame below the top is placed at its call instruction
  (`pc - 1`), as a traceback places it, so liveness and names are those of
  the call. The earlier `Scope.ofFrame` used the return address there.
- **Not covered yet.** Typed arrays and grid rows list no children.

### 5.6 Why tier 0 (D3)

Traces have no per-instruction prologue. Stopping in one requires the
traces covering each breakpoint to be invalidated, and a deopt at a pause.
That is the deferred JIT phase. Until then, a debug session runs at tier-0
`.full` speed.

## 6. History and reverse (P1, P4)

### 6.1 Time and exact resume (P1)

A point in the run is a **position**, made of:

- the step (`safepoint_seq`);
- a phase: prologue, raise site, or ended;
- for embedded VMs, the host-transaction index (§9.3).

Stops, keyframes, barriers and the frontier are all positions. Reverse
execution depends on this property:

> Restoring the keyframe at position k and replaying the session log from
> its cursors reaches every later position in the same state as the
> original run.

A keyframe is taken in the prologue at step s, after `safepoint_seq` was
advanced to s and before the instruction runs. Restore resumes inside
that prologue at the check, with a `resume_counted` flag set, so
`safepoint_seq` is not advanced a second time. A target of `t == K.step`
is reached the moment restore completes.

P1 adds to `VmState` everything that feeds observable behaviour and is
not there today:

- `rng`, the Xoshiro state, not just the seed;
- `safepoint_seq` and `committed_effect_seq`;
- the effect cursor. In record mode the cursor is not advanced
  (`interp.zig:1072`), so the capture writes the session log's length
  instead;
- `warn_enabled` and `io_errors`, plus the configuration of the system
  groups (`interp.zig:1035`);
- the Unicode and I/O pin state, and the effect-size accounting
  (`interp.zig:1073`). The pins are rebuilt today by scanning the log
  prefix (`interp.zig:13338`). Log compaction (§6.3) drops that prefix,
  so the pins have to be stored;
- the host-ref table (`interp.zig:1247`), as ids. It is needed for
  embedded replay (§9);
- typed arrays, which are `UnsupportedObject` today
  (`keyframeser.zig:360`).

P1 also audits every other `Vm` field. `gc_target` and `next_obj_id` are
the precedent for what that audit looks for.

**The session log owns its payloads.** Today a log entry can hold a heap
string that belongs to the VM (`effectlog.zig:23`). Such an entry dies
with that VM. Decoding a whole log up front would intern strings early
and so shift allocation ids (`effectser.zig:234`). So:

- a debug session's VMs record into a session-owned log, which holds
  bytes and scalars only;
- a replay turns an entry into a value at the moment it consumes it,
  doing the same allocations, in the same order, as the recording did
  when it first produced the value.

The P1 gate checks both halves.

**As built (P1, 2026-11-11).** The design held, with these differences:

- Restore has no `resume_counted` flag. It sets `Vm.resume_at` to the top
  frame's activation (`call_seq`) and pc. The stop at the suspend check
  sets the same point. `execImpl` matches that point against the frame it
  enters, clears it, and enters through `resumeEntry`. That function runs
  the prologue from the step after the suspend check (the region
  observer), so the stopped step's GC check, step count, line record and
  suspend check are not repeated. A stale point cannot misfire, because it
  matches only the frame and pc it was taken at.
- `safepoint_seq` depends on the tier. Native traces do not pass the
  prologue, so the step counts of a JIT run and a tier-0 run differ.
  Tests that compare snapshots across tiers mask that one field
  (`keyframeser_testutil.expectSameStateAcrossTiers`), and every
  same-tier comparison keeps it. A debug session runs tier 0 (§5.6), so
  positions stay exact. Bart, 2026-11-12: the mask can hide other
  divergence, so the tiers must count steps alike. That is the Critical
  item at the top of TODO.md, and it must land before the JIT runs in a
  session.
- The effect-size count moved from `Vm` onto the log
  (`EffectLog.encoded`), so it is not keyframe state. Its value is a
  function of the log, so a recording and a replay of one log agree.
- Restore numbers the restored frames' activations from 0, so the
  activation ids after a restore differ from the original run's. They are
  identities only: nothing observable and no snapshot byte depends on
  them.
- The host's clock epoch (`Vm.clock`) is host state, a reading of a clock
  that means nothing in another process, so the keyframe does not carry
  it. It carries the last clock value the program got instead
  (`clock_last_ns`, v25), taken from the logged result so a recording and
  its replay agree. `setClockSource` places the zero that far before its
  own reading, so a restored VM that records again goes on from where
  the program's clock left off rather than starting at 0. (First built
  as an embedder's job; Bart, 2026-11-12: the restored VM continues from
  the last recorded value.)
- Typed arrays are deferred (Implementation status): nothing can make
  one yet.

### 6.2 Recording and output

The live VM records every effect into the session log through a sink. It
keeps no log of its own. The VM's fatal `effect_log_limit`, 1 MiB by
default (`interp.zig:200`), is off in a session, and the history budget
takes its place (§6.3).

**Output** has one sink. `print`, `io.write` and stdout and stderr writes
all go through host stdout and stderr that the session installs. In the
live VM the sink sends `output` events. In a scratch VM it discards
everything, because the original run already printed that output once. A
`console` event marks when the user enters history and when they leave
it.

**A barrier** is a call that cannot be recorded:

- any `proc` operation that `recordable()` rejects, or that is refused in
  record mode outright, such as `spawn`, pipes and job waits
  (`stdlib/proc.zig:532, 610, 700–718`);
- a host function with no pure or effect flag (§9.2).

In a session such a call runs live, in the live VM only. The session
then takes a keyframe at the next capturable position. Only once that
keyframe exists does history move to start there: the earlier keyframes
and log entries are dropped, and a `console` event says why. Until the
keyframe is taken, the old history stays reachable up to the barrier.

### 6.3 Keyframe policy and budget (D10, D11)

The live VM takes a keyframe when both of these hold:

- the steps since the last keyframe are at least
  `max(min_steps, ratio × heap_units)`. `heap_units` is the object, hash
  entry and cell count of the last keyframe, which is how `bench-keyframe`
  sizes capture. Q-B sets `ratio`;
- the position is capturable. A keyframe that is due waits for the next
  capturable one.

The policy uses counts only, so keyframe placement does not depend on the
machine. Capture reads the heap and never runs a GC, so it does not
perturb the run. Scratch VMs do not take periodic keyframes; they only
take zoom-in keyframes (§6.4).

**Budget accounting.** The resident cost counts:

- the encoded keyframe bytes;
- the session log, both the effect log and the host-transaction log;
- breakpoint hit-count tables.

At its peak the session uses the budget plus one capture's workspace,
because `encodeSnapshot` builds schema intermediates and the encoded bytes
together (`keyframeser.zig:516, 597`). `bench-debug` reports that peak.

**Over budget.** The session thins keyframes by age. It keeps the newest
ones dense, keeps older ones at doubling gaps, and always keeps the
oldest one. If the log alone pushes the total over the budget, the oldest
keyframe moves forward to the next one, and the log before the new oldest
keyframe is dropped. Log offsets are absolute, so the cursors of the
remaining keyframes stay valid. A `console` event reports the new start
of history. A single keyframe larger than the budget replaces all the
others, so history then starts at the newest keyframe. That is reported
too.

Follow-up (P4 review, 2026-11-13). Two gaps in the above, both found by
Codex:

- **The log can outgrow the budget between keyframes.** The budget was
  checked only when a keyframe was added, so a run that recorded a large
  read and then ended kept all of it. Bart chose an early keyframe: once
  the log grows `budget / log_share` encoded bytes (`log_share` 4) past
  the newest keyframe, the next capturable prologue takes one, and the
  thinning above can then drop the log before it. Recording past the mark
  drops `DebugHooks.next_event_step` to 0 (`chargeEffectLog`); the
  undebugged VM pays one null check per logged effect. A single entry
  larger than the budget still exceeds it until that keyframe.
- **The log is counted by what it holds allocated**, not by its length,
  since a cut used to leave the lists at their high-water mark (Bart's
  choice). `EffectLog.dropBefore` gives memory back when a list is left
  under a quarter full.

Follow-up (P6c, 2026-11-14). The early keyframe's mark now counts the
log's memory (`EffectLog.held`: each entry's `Effect` plus its content),
not its encoded size. The budget it serves is memory, and a small host
record (§9.6) takes about four times its encoded size in memory, so an
encoded mark let a host's log of API calls reach the whole budget before
its keyframe. One gap remains, for Bart to decide: thinning runs only when
a keyframe is added, and between two keyframes one growth step of the log
lists (1.5×, counted by capacity as above) can overshoot the budget by up
to half the log. A loop of 40 000 host calls under a 1 MB budget peaked at
1.53 MB (`capi_history_test.zig`). The options put to him: a segmented
log (fixed-size chunks, so the overshoot is at most a chunk and a cut
moves nothing), thinning with headroom for the growth, or a documented
peak of the budget plus one growth step.

### 6.4 Re-execution and the frontier

To reach position t, which is earlier than the current position:

1. If a scratch VM exists and is at or before t, keep running it forward
   to t.
2. Otherwise restore the newest keyframe K with `K <= t` into a new
   scratch VM, in `.replay` mode. Its effect and host-transaction cursors
   come from K. The session's hooks are attached, and its breakpoint hit
   counts are set from K.
3. Run with `next_event_step = t`. Breakpoints and error stops are only
   counted on the way (§5.4).
4. **Zoom-in.** When the replay distance `t − K.step` exceeds
   `zoom_steps`, the scratch VM takes keyframes on the way, at quarter
   points, under the same budget. Each one is marked as a zoom keyframe,
   and zoom keyframes are thinned first. A stepBack repeated near the
   same place then replays at most `zoom_steps`.

**Moving forward in history.** Step, next and continue in a scratch VM run
it forward. If the operation would go past the frontier, the scratch VM
stops at the frontier position and is dropped. The live VM's stop then
becomes current, and the rest of the operation continues live. For
example, continue resumes the live VM's request loop with a continue.

The frontier position has an exact step and phase, so the hand-off is
exact. A `verifyFrontier` launch option, also used in the tests, compares
a state hash of the scratch VM at the frontier with the live VM's state
hash.

### 6.5 Reverse operations

**Step back.** DAP has `stepBack` and `reverseContinue`, but no reverse
step in or reverse step out. `granularity` only selects the unit size
(statement, line or instruction).

- `stepBack` means **reverse step over** by default.
- A launch option, `stepBackMode: "over" | "in"`, selects reverse step in
  instead.
- `granularity: "instruction"` steps back one stoppable instruction.

For a target, reverse step over finds the latest position `s` before the
current one where all of these hold:

- `s` is a line-visit start (§5.3);
- `s` is in the current coroutine;
- `s` is at a depth less than or equal to the current depth.

If the current position is the first line visit of a function, the
target is instead the caller's line-visit start that made the call.
Reverse step in finds the latest line-visit start of any kind.

The search runs one replay from the keyframe K before the current
position to the current position, and keeps the latest candidate seen.
It then moves to that candidate, which is cheap because the replay
already took zoom-in keyframes.

**Reverse continue.**

1. Replay the interval from the keyframe K before the current position up
   to that position. Record every breakpoint hit, counted from K's hit
   counts, and every error stop that the filters admit, as a candidate.
   The session's own counts are not changed.
2. If any candidates exist, go to the latest one.
3. If not, repeat with the previous keyframe interval.
4. At the oldest keyframe, stop there with reason `entry`. Its description
   says whether that is the start of the program or the start of history
   after a barrier or trimming.

**Restart.** For `mahina dap`, restart relaunches the program with a fresh
live VM and empty history. It is not a restore of the oldest keyframe,
which may not be the start of the program. Embedded sessions report
`supportsRestartRequest: false`.

As built (2026-11-13): the adapter asks its host to rebuild the VM in
place (`Host.renew`). A host without it reports `supportsRestartRequest:
false` and refuses the request, which is how embedded sessions stay out.
`mahina dap` builds a new VM first, so a failure leaves the old one, and
then replaces the system and `aio` host behind it, so no file, process or
job of the old run reaches the new one. A `restart` while the program is
stopped or running ends that run as `terminate` would, without `exited`
or `terminated`; one after the program has ended starts it again. The
program is read and compiled again, so edits take effect, and the run
uses the last launch arguments unless the request sends its own. The
breakpoints are kept with their ids; one that now binds elsewhere gets a
`breakpoint` event with reason `changed`. A restart that cannot start the
program (no VM, or it no longer compiles) fails and sends `terminated`.

### 6.6 Latency

A reverse operation that cannot keep running the current scratch VM
forward pays for one full restore. That costs 273–434 ms per million
units (doc 61 §9a) plus the replay. Budgets are therefore heap-dependent
(§10). Delta keyframes (§6.7) and reusing a scratch VM in place are what
would cut the restore cost.

### 6.7 Delta keyframes (deferred)

On a 1M-object heap a full keyframe is about 44 MB, and capture takes
165 ms (`bench-keyframe`, 2026-11-11). That gives about 23 keyframes in
1 GB. A delta would keep only the objects written since the last keyframe,
found through a dirty bit in the write paths. Restore would apply a chain
of deltas on top of a full keyframe. Build it only once measured sessions
show the full form falls short.

**As built (P4, 2026-11-13).** `history.zig` holds the log, the keyframes
and the budget; `travel.zig` goes back; `session.zig` dispatches to it.

- **Live side.** The live VM never moves backwards. It stays blocked in
  its stop (the frontier) while scratch VMs, restored from keyframes in
  `.replay` mode over the shared log, serve the client. A scratch VM leaves
  `exec` only through `Error.DebugRewind`, with the reason in `Trip.pending`.
- **Keyframes.** One is taken at the start of `Session.check`, before the
  line visit is observed and breakpoints are admitted, at a stoppable
  prologue that `canSuspendHere` and has no `pending_error`. A restored VM
  resumes past that check, so the scratch driver runs it once itself before
  `exec`. The interval is `max(min_steps, ratio × units)` steps with
  `units = bytes / 16`; the defaults (20000, 32, zoom at 20000) are
  provisional until Q-B. Breakpoint hit counts are stored per keyframe.
- **Thinning.** Over budget, the keyframe whose loss widens the gap least
  per step of age goes, zoom keyframes first; the oldest and newest stay
  while another can go. Two left: the oldest goes. A keyframe larger than
  the budget replaces all the others. Dropping the oldest cuts the log
  before the next one's cursor, unless a scratch VM still reads it
  (`History.hold`).
- **Positions.** `Position{step, phase}`; stops, the frontier and replay
  targets are all positions. Reverse scans replay keyframe intervals
  backwards and keep the latest candidate. `stepBack` candidates are line
  visits in the same coroutine at depth ≤ the current one (`stepBackMode:
  "in"` lifts both). With no candidate the target is the oldest keyframe,
  reason `entry`, and its description says whether that is the start of the
  program, of the history kept, or of the history after a barrier.
- **Barriers.** `Vm.beginBarrier` is the entry of a native no recording
  can replay. Without a session that records it refuses the call as before
  (`ProcNotRecordable`). With one, the VM's effect mode is `off` until the
  call ends, and the session cuts history at the next keyframe: older
  keyframes and the log before the new one go. A scratch VM that reaches
  such a call stops the replay with a message.
- **`verifyFrontier`.** Compares the snapshots of the scratch VM and the
  live VM at each hand-off and reports a difference on the console. Every
  history test runs with it on and fails on a difference.
- **Output.** A scratch VM's output goes to a discarding writer.
- **Approximation.** After a replay's line-visit reset the scratch VM's
  `fresh` test falls back on the static predecessor, which is not always
  what the live run saw.

## 7. Inspecting state

### 7.1 Scopes

For each frame, `scopes` returns:

- **Locals**: the visible rows from §4, read from `frame.base + reg`, or
  from `K`, or shown as `<unavailable>`. Varargs show as `...`.
- **Upvalues**: `upval_names` paired with the closure's cells.
- **Globals**: the globals table, marked `expensive`.

### 7.2 Variables

- **References.** A table, function, coroutine or userdata gets a
  variables reference. That is a session handle onto the object in the VM
  currently being inspected, which is the live VM or the scratch VM. The
  handle table is cleared on every resume, as DAP requires, and is never
  carried across one.
- **Arrays.** A table's array part is reported as `indexedVariables`, and
  `start`/`count` page it directly.
- **Hash parts.** These are listed in slot order, which is deterministic
  (keyed by ids). Nothing is sorted. `next` does not use this order: it
  walks the keys sorted (tag, id, payload), which costs a sort per change
  to the key set, so slot order is what makes a page O(page). A
  hash part over 100 entries is shown as synthetic group children, for
  example `[slots 0–99]`, each a slot range. Expanding a group reads only
  its slots, so a page costs O(page) with no index to build.
- **Metatables** show as a `[metatable]` child.
- **Rendering** uses `io.zig`'s renderer with a length cap, and never calls
  `__tostring` or `__name` (D6).

**As built (P2, 2026-11-12).**

- **Scopes** are Locals, Upvalues and Globals (`expensive`). The locals
  are the rows visible at the frame's pc, the later row winning a shared
  name. A register that is dead there shows as `<unavailable>`, and so
  does a folded `<const>` whose chunk source is not held (with the
  reason). `...` is a variable with the varargs as its children,
  `[1]`, `[2]`, and so on.
- **Arrays.** `indexedVariables` counts positions 1 and up of the array
  part (a grid's rows); a hole shows as `nil`. Key 0, when the array part
  holds it, is the first named child after `[metatable]`.
- **Groups.** A hash part with more than 100 slots lists as groups,
  `[slots 0–99]` and so on, counted in slots, so a group may hold fewer
  than 100 entries. Expanding one reads only its slots.
- **Functions** list their upvalues. A coroutine, userdata, file and typed
  array list nothing, and a grid row shows as a `table` with no children.
- **Rendering.** A string is quoted and cut at 200 bytes at a character
  boundary, with an ellipsis. Everything else is `io.writeValue`. Neither
  `__tostring` nor `__name` runs.
- **Folded `<const>`s** are read by the evaluator from the literal at the
  span, so a string decodes as the compiler decodes it. The session holds
  no source text itself: `Session.addSource(chunk, text)` lends it, and a
  chunk the VM compiled carries its own.

### 7.3 Evaluate and conditions (D6)

`eval.zig` parses the expression with the real parser and walks the AST.
It accepts:

- literals;
- names, resolved as locals (§4), then upvalues, then globals;
- `.field` and `[index]` as raw gets;
- arithmetic, comparison, `not`, `and` and `or` on primitive values;
- `#` on strings, and on tables without `__len`;
- `..` on strings and numbers.

It refuses calls, method calls, assignment, and any operation where a
metamethod would apply. Each refusal comes with a message.

**As built (P2, 2026-11-11).** The evaluator also accepts `??`,
bitwise operators, and backtick templates whose holes are not
`__tostring` values. Its outcome has three kinds:

- `ok`: a value, or a scratch byte string;
- `refused`: the expression would run code or apply a metamethod, or it
  does not parse;
- `failed`: the program would fault (`nil + 1`), worded as the VM words
  it.

A local whose register is dead at the pc is refused as unavailable.
Arithmetic and comparison go through the VM's own `arith` routines.
Before each operation where the VM would dispatch a metamethod, the
evaluator checks for that metamethod with a raw get on the metatable, and
refuses if it is there. A string key is looked up through
`Heap.internedLookup`, which only reads: bytes that are not interned
cannot be any table's key.

It works in the session's arena, never on the VM heap. A concatenation
produces a scratch byte string, and nothing is interned. So evaluating
never changes the heap, the step counter or the logs. The `watch`,
`hover` and `repl` contexts all use this evaluator.

## 8. `mahina dap` (P3, P5)

### 8.1 Transport and lifecycle

- **Transport.**
  - Frames use `jsonrpc.FrameReader` and `writeFrame` unchanged.
  - DAP's own envelope (`seq`, `type`, `command`, `arguments`) is handled
    in `dap.zig`.
  - A reader thread queues requests and sets the flag bits.
  - The session thread runs the live VM, or a scratch VM, and serves the
    queue. While a VM runs, it serves the queue at `check` (§5.1). During
    a stop, it serves it from `session.stop`.
- **Lifecycle.**
  1. `initialize`: the response lists the capabilities.
  2. The `initialized` event follows.
  3. The client sends `setBreakpoints`, `setExceptionBreakpoints` and
     `configurationDone`.
  4. `launch`: the run starts, or stops with reason `entry` when
     `stopOnEntry` is set.
  5. `disconnect` or `terminate` ends the session: it sets the terminate
     flag, sends `exited` with the exit status, then `terminated`.
- **Capabilities.**
  - `supportsConfigurationDoneRequest`;
  - `supportsConditionalBreakpoints` and
    `supportsHitConditionalBreakpoints`;
  - `supportsEvaluateForHovers`;
  - `supportsStepBack`;
  - `supportsSteppingGranularity`;
  - `supportsRestartRequest`;
  - `supportsTerminateRequest`;
  - `supportsExceptionInfoRequest`;
  - `supportsLoadedSourcesRequest`;
  - `exceptionBreakpointFilters` (§5.4).
- **Debugger notices** use output category `console`. Program output uses
  `stdout` and `stderr`.

**As built (P3, 2026-11-13).** `src/dap.zig` is the hub. `adapter.zig` does
no I/O: a `Host` supplies the receive, the send, the clock, the program's
text and the VM's configuration, so the same adapter runs under
`stdio.zig` and under the scripted client of `adapter_test.zig`.

- **Three contexts, one thread.** The adapter and the VM share a thread.
  Outside a run (before the run starts, and after the program ended) it
  receives and dispatches. While the program runs, `Driver.requests` serves
  `setBreakpoints`, `setExceptionBreakpoints`, `threads`, `pause`,
  `configurationDone`, `disconnect` and `terminate`, and answers anything
  else with "the program is running". At a stop, `Driver.stopped` serves
  everything and waits for the request that resumes.
- **When the run starts.** The run starts when both `launch` and
  `configurationDone` have arrived, in either order. `launch` compiles the
  program and loads its chunk into the session (`Session.load`), so
  breakpoints set earlier are verified in `launch`'s wake, with a
  `breakpoint` event of reason `changed`, before any code runs.
- **Wakeups.** The reader thread calls `Session.notifyRequests` while it
  holds the queue's lock, and `Host.watch` sets and clears the session under
  the same lock, so the reader never touches a session that was let go.
- **Descriptors.** `isolate` duplicates fds 0 and 1 to private
  close-on-exec descriptors for the protocol, then makes fd 1 a copy of
  stderr and fd 0 the empty device. A child of `proc.run` cannot write into
  or read from the protocol. On Windows the protocol stays on the standard
  handles.
- **Output.** `Vm.out` and `Vm.err` are sinks that turn writes into `output`
  events. A write goes out at once past 8 KiB, otherwise after 10 ms: the
  sink sets `Flags.requests` and the request hook sends what has waited long
  enough, so a program that prints and then loops does not hold its output
  back. Everything goes out at each stop and at the end, a write to one
  stream sends the other's pending text first so their order holds, and
  bytes that are not UTF-8 become U+FFFD.
- **Stdin.** The `stdin` launch member names a file, else the empty device.
  A read goes through the recorded effects, so a replay sees the same bytes
  and the program reads each only once (P4).
- **End of the program.** With history on, the end is a stop (reason
  `pause`, description "The program has ended", or "...exited" or "...ended
  with an error"), so the client can step back from it; the uncaught error
  is reported on stderr before that stop. `exited` follows the continue,
  with the program's status (`os.exit`'s, 1 for an uncaught error, else 0;
  0 when the client ended it), then `terminated`. Without history (`"history":
  false`) there is no such stop and `exited` follows the run. A `disconnect`
  is answered first and the two events follow when the program has unwound.
- **Capabilities.** The response lists `supportsConfigurationDoneRequest`,
  conditional and hit-conditional breakpoints, `supportsEvaluateForHovers`,
  `supportsSteppingGranularity`, `supportsTerminateRequest`,
  `supportsExceptionInfoRequest`, `supportsStepBack`,
  `supportsLoadedSourcesRequest` and the two exception filters, plus
  `supportsRestartRequest` when the host can rebuild the VM (§6.5).
- **Sources.** A frame of a chunk that names a file carries its `path`. A
  chunk whose name is not a file (`=name`, `[string ...]`, `<...>`)
  carries a `sourceReference` instead, and `source` serves its text;
  `loadedSources` lists both kinds. No `loadedSource` event is sent when a
  chunk loads: the client asks.
- **Launch members.** `program`, `args`, `cwd` (the process changes to it),
  `stdin`, `system` and `stopOnEntry` are acted on. A relative `program` is
  joined to `cwd` and otherwise used as given, and the breakpoints match
  it as the chunk name, so a client should send absolute paths. The history
  members are `history` (default true), `historyBudget` (a size such as
  "512MB"; a malformed one fails the launch), `stepBackMode` and
  `verifyFrontier`. Unknown members are ignored.
- **Not covered.** A pause or terminate does not wake a blocking host call
  (Q-C). `variables` and `stackTrace` take client-supplied paging numbers;
  the one arithmetic that could overflow on them (`varargs` paging) now
  saturates.

### 8.2 Launch configuration (D13)

```json
{
  "type": "mahina",
  "request": "launch",
  "program": "${file}",
  "args": [],
  "cwd": "${workspaceFolder}",
  "stdin": "input.txt",
  "system": "default",
  "historyBudget": "1GB",
  "stopOnEntry": false,
  "stepBackMode": "over",
  "verifyFrontier": false
}
```

- `system` maps to `--system` (doc 65 §5.2).
- `stdin` names a file, read through the recorded `file_read_op` effect.
  With no `stdin`, reads see EOF.

### 8.3 Zed (P5)

- **Registration.** The extension declares `[debug_adapters.mahina]` in
  `extension.toml`. It implements `get_dap_binary`, returning `mahina dap`
  over stdio with no TCP connection, from the same binary it already finds
  for `mahina lsp`. It also implements the config-to-scenario hooks for a
  default launch of the current file.
- **API version.** Zed's debugger extension API has changed quickly, so P5
  first checks the trait signatures in the `zed_extension_api` version
  that `editors/zed` pins.
- **Toolbar.** Zed shows Step Back and Reverse Continue when an adapter
  advertises `supportsStepBack`.

The tests drive the protocol, not the editor. `tests/dap/` replays
scripted request sequences against `mahina dap` and compares responses
and events, with `seq` numbers and paths normalised. The sequences cover:

- the lifecycle;
- breakpoints, including pending ones that bind later;
- each step kind, including a one-line loop, a tail call and a yield
  during step over;
- every error stop site;
- `stepBack` and `reverseContinue` across keyframes, hit counts and a
  barrier;
- the post-exit stop;
- `verifyFrontier`;
- variables paging and groups.

**As built (P5, 2026-11-13).**

- **Extension.** `zed_extension_api` 0.7.0 (the pinned version) has the
  debugger hooks: `get_dap_binary`, `dap_request_kind`,
  `dap_config_to_scenario`, `dap_locator_create_scenario` and
  `run_dap_locator`. The adapter is the binary from
  `lsp.mahina.binary.path`, else `mahina` on `PATH`, run as `mahina dap`.
  The configuration's `env` goes over Zed's shell environment and `cwd`
  defaults to the worktree root; both are the adapter process's, which
  the program inherits, so a `restart` keeps them. `attach` is refused
  until P6. The language's `config.toml` names the debugger, and its
  `tasks.json` gives the "mahina: run" task the locator turns into a
  scenario.
- **The harness.** `tests/dap_test.zig` forks `./mahina dap`, sends each
  `*.dap` script's requests and waits for the responses and events it
  names. It writes every received message, without `seq` and with the
  directory as `$DIR`, to a transcript compared with `<name>.out`. A
  script names fields of earlier messages (`$stackTrace.body...`,
  `$stopped.body.threadId`) and can keep the adapter's stdin open after
  `disconnect`. On a difference or a failure it writes
  `<name>.out.actual` to be read. The scripts are lifecycle, breakpoints,
  stepping, errors, history (with `verifyFrontier`), barrier and
  variables.
- **The programs are formatted.** `just test` checks every `.mah` under
  `tests/` with `mahina fmt`, which has no one-line loop form and no
  ignore directive (doc 83). So the scripts step through a multi-line
  loop, and the one-line loop stays pinned by the session's tests
  (`step_test.zig`, `breakpoints_test.zig`, `travel_test.zig`). mahina
  has no tail-call instruction (§5.3), so the "tail call" case is
  `return f(x)`, whose caller's frame stays.
- **Not corpus programs.** The fixtures need the system groups their
  scripts launch with (`files`, `proc`), and `errors.mah` ends in an
  uncaught error on purpose, so the keyframe corpus gate
  (`keyframeser_corpus_test.zig`) skips `tests/dap/`.
- **Found: module breakpoints never bound.** `require` names a module's
  chunk by its search-path candidate (`./bp_mod.mah`), while a client
  sets breakpoints on the absolute path, so a pending breakpoint in a
  module never bound, and frames of it carried a relative `path`. The
  breakpoint table now compares through `breakpoints.Names`, which the
  transport supplies as `Driver.source_name`. The adapter resolves a file
  chunk name against the program's working directory (`Host.cwd`, asked
  for after `configure`) and normalises a client's path the same way. The
  chunk names themselves are unchanged, so error messages and replay are
  too. A program that changes its working directory while running would
  resolve later modules against the old one; mahina has no `chdir`.
- **Found: an abort on exit.** The stdio reader was a detached thread
  holding a reference to the shared queue. When the adapter returned
  before the reader had seen the end of stdin, the Debug build's leak
  check aborted the process (3 in 420 script runs, and every time when a
  client keeps the pipe open). The reader is now a concurrent task on
  the process's `Io`. At the end it is stopped, canceled (which
  interrupts a blocked `read`) and joined, so nothing outlives
  `stdio.run`. `lifecycle.dap` keeps stdin open to pin it.

## 9. Embedded attach (P6, D12, D14)

### 9.1 The byte pump

```c
mh_debug *mh_debug_attach(mh_vm *vm, const mh_debug_opts *opts);
void      mh_debug_feed(mh_debug *d, const uint8_t *bytes, size_t len);
size_t    mh_debug_drain(mh_debug *d, uint8_t *out, size_t cap);
void      mh_debug_detach(mh_debug *d);
/* opts->wait(userdata, timeout_ms): block until feed has bytes; opts->write(userdata, bytes, len):
   send replies. Both are called only while the VM is stopped in place (§3.1). */
mh_status mh_debug_serve_tcp(mh_debug *d, uint16_t port);   /* optional helper */
```

While the VM is running, the host calls `feed` and `drain` from its own
loop. A `pause` takes effect at the VM's next prologue. While the VM is
stopped in place inside the host's `mh_call`, the core calls `wait` and
`write` itself.

`mh_debug_serve_tcp` runs a localhost listener on a background thread
that does all of the feeding, draining and waiting. Networking stays in
that helper, in its own file next to `viz_server.zig` (Rule Z-2). The Rust
crate wraps the same calls.

History starts at attach, with a keyframe taken at the first capturable
position.

The sketch above is the original design. §9.4 replaces its API: no
`drain`, a `wait` with no timeout, `close` and `poll`, a separate TCP
constructor, and no history in an attach session until P6c.

### 9.2 Host functions (D12)

`mh_register_fn` gains a flags argument:

- **`MH_FN_PURE`.** A leaf function whose result depends only on its
  arguments. It makes no API calls that touch guest state. A scratch VM
  calls it again.
- **`MH_FN_EFFECT`.** Its whole interaction with the guest is recorded as
  one host-call record: its result or failure, plus the nested host
  transactions it made (§9.3), including any re-entry into guest code
  through `mh_call`. A scratch VM never calls the function. It replays the
  record: it applies the nested transactions in order, runs the guest
  code of nested calls, and returns the recorded result.
- **Neither flag.** The call is a barrier (§6.2) while a session is
  attached, and costs nothing otherwise.

Scratch VMs get the host's registrations through the `NativeRegistry` that
`restore` takes (`keyframeser.zig:1213`; round 4 corrects this to
`restoreSnapshot`, ~1139, and `NativeRegistry`, ~733). The session owns that registry
for as long as the session lives. Dropping a scratch VM never runs a
host's destroy callbacks (`function.zig:613`). Those run only when the
live VM dies.

### 9.3 The host-transaction log (D14)

While a session is attached, every C or Rust API call that can change
guest state or allocate in the guest heap is recorded, in order. That
covers:

- `mh_call` and the other entries into the VM;
- compiling and loading chunks;
- setting globals and table fields, both raw and with metamethods;
- creating values;
- making and freeing refs;
- settling pending operations;
- task driving.

Read-only calls are not recorded.

Each record holds the operation, its arguments and its result. Values are
encoded as scalars, as bytes, or as guest object ids. Host refs are
encoded by their slot and generation, which the keyframe's host-ref table
makes resolvable. A record is ordered by position: the step plus the
transaction index. Several host transactions can happen between two guest
instructions, and the transaction index is what orders them.

**Replay.** The scratch VM has no host to drive it, so the session runs a
**synthetic driver**. When guest execution returns to the top level, with
the live host sitting between host calls in history, the driver applies
the next recorded transactions until the next entry into the VM, and
enters it. It continues until it reaches the target position. Results
that went back to the host are checked against the record, which catches
divergence, and are not delivered.

**Frontier.** The frontier is a position in the live host's real call
stack. Reaching it hands control back to the live VM, as in §6.4, and the
host continues from its current `mh_call`.

### 9.4 The plan (P6, 2026-11-13)

P6 lands in three slices, each a part of the design above:

- **P6a — attach, forward only.** The byte pump, the TCP helper, DAP
  `attach` in the adapter and the Zed extension, the Rust wrapper, a
  terminate that unwinds instead of poisoning the VM, and the boundary
  raise hook for natives called from the API. History is refused in an
  attach session until P6c.
- **P6b — host function flags** (§9.2). `mh_register_fn` takes
  `MH_FN_PURE`/`MH_FN_EFFECT`, an unflagged host function is a barrier, and
  the session carries a native registry so a keyframe that holds a host
  function restores.
- **P6c — the host-transaction log and the synthetic driver** (§9.3), so
  an attach session records and goes back.

The review findings each part answers are cited as C*n* (Codex) and S*n*
(Sonnet), numbered as in §14's round 3.

#### The pump

```c
typedef struct mh_debug_opts {
    int (*wait)(void *userdata);   /* required: block until fed or closed; nonzero = gone */
    void (*write)(void *userdata, const uint8_t *bytes, size_t len); /* required */
    void *userdata;
    mh_str source_root;            /* relative chunk names resolve against it (§8.3) */
} mh_debug_opts;
mh_status mh_debug_attach(mh_vm *vm, const mh_debug_opts *opts, mh_debug **out);
mh_status mh_debug_attach_tcp(mh_vm *vm, uint16_t port, mh_str source_root,
                              uint16_t *bound, mh_debug **out);
mh_status mh_debug_feed(mh_debug *d, const uint8_t *bytes, size_t len); /* any thread */
mh_status mh_debug_close(mh_debug *d);                                  /* any thread */
mh_status mh_debug_poll(mh_debug *d);                                   /* VM thread, VM idle */
mh_status mh_debug_detach(mh_debug *d);                                 /* VM thread, VM idle */
```

What changed from §9.1, and why:

- **No `drain`.** `write` is the one path out. The core calls it on the
  VM's thread whenever it has bytes for the client, running or stopped. A
  second path that only works while the VM runs adds surface and no case.
- **`wait(userdata)` takes no timeout.** It blocks until it has fed bytes
  or closed the input, and returns nonzero when the client is gone.
  Nothing in a stop needs waking on a clock. A `close` from another
  thread does not wake the host's `wait`; the host wakes its own.
- **`close` ends a connection** (C5, S1). It may be called from any
  thread. Queued messages of that connection are dropped, the frame reader
  is reset, and the next `feed` starts a new connection. So no byte of an
  old client reaches the next one.
- **`poll` serves what was fed while the VM is idle** (no guest frames, no
  API entry running). `feed` only queues. While a session is attached and
  guest code runs, queued requests are also taken at the next prologue,
  as in `mahina dap`. `poll` returns `MH_OK`. On a VM that is not idle it
  returns `MH_ERR_API` and changes nothing, and so does `detach`.
- **The TCP helper is its own constructor** (S7), with its own `wait` and
  `write`. There is no order of calls to get wrong, and an attach with a
  null `wait` or `write` is refused (`MH_ERR_API`).
- **A second handle on one VM is refused** (`MH_ERR_API`, S7).

**The first client is served at a poll** (C1). Before a client's first
message is served there is no session, so nothing in the VM looks for it:
the JIT runs, and the hostcall fast path admits calls by `fast_block`
alone. The first message is therefore served only by `poll` (or dropped by
`detach`). A host that wants to be debuggable polls from its loop.

A host that runs its whole application inside one `mh_call` never polls
and cannot be attached to (S9). That is a limit of P6a, recorded in §9.5:
lifting it needs a way to start a session from inside a callback, under
protected calls the session never saw.

**The queue** (C7, C11, S7). The inbound queue has its own lock and
takes its memory from the box's backing allocator, never the VM's
tracking allocator, which is not thread-safe. It is bounded (16 MB by
default):

- `feed` past the bound takes no bytes and returns `MH_ERR_API` with "the
  debug queue is full". It never blocks, because it may run on the VM's
  own thread inside `wait`.
- The TCP helper's reader is not on the VM's thread, so it waits for
  room instead.
- No lock is held across `wait` or `write`.
- The session pointer is published, notified and withdrawn under the
  queue's lock, as in `stdio.zig`, so a feeding thread never wakes a
  session that has gone.
- `write` is synchronous, so a slow client slows the VM's thread, as with
  `mahina dap`.

**Callbacks** (C6, S5). While the core runs `wait` or `write`, the host
may call only `feed` and `close`. A `servicing` flag on the box refuses
everything else that runs guest code or changes the VM. It is folded into
the existing fatal check (`checkFatal` becomes one load of a state byte),
so it adds no load to any entry.

**Allocation.** The handle, the adapter and the session all allocate from
the box's backing allocator (S8). `mh_mem_stats` keeps measuring the VM
alone, and nothing races the tracking allocator.

**The epoch** (doc 63 §5.6, S6). `poll` and `detach` change the VM's
suspend depth, `fast_block`, `vm.debug` and its writers, so both bump
`host_epoch`. `feed` and `close` touch nothing of the VM, since they run
on any thread. They join the exempt list, and `capi_epoch_test.zig`
checks them.

**Lifetime** (C6, S7). `mh_vm_free` refuses (`MH_ERR_API`) while a debug
handle is attached. `detach` ends the session if one is attached (the
client is sent `terminated`), stops and joins the TCP helper's thread, and
frees the handle. A `feed` racing the detach is the host's to prevent in
C; the Rust wrapper prevents it (below).

**As built** (2026-11-14). `feed` past the bound returns `MH_ERR_API`
but sets no last error: `mh_last_error` belongs to the VM's thread, and
`feed` may run on any other. `checkFatal` reads one `EntryBlock` byte
(`fatal`, `terminate`, `servicing`). The VM's writers are restored by the
adapter's `deinit`, which every way a session ends goes through.

`detach` on a busy VM no longer refuses (2026-11-14, built for the Rust
`Drop` below, which has no other way not to leak). With no session
attached, nothing in the VM refers to the handle, so it is freed at once.
With a session in use (inside a callback, or inside the host's own `wait`
or `write`), the session cannot be torn down under its own frames. It
ends as if its client had gone: the TCP helper is stopped, the connection
closed, and `wait` and `write` are never called again. The outermost
entry's exit (`leaveDebugged`, which runs because a session is attached)
then frees the handle. A client is told `terminated` only by a detach on
an idle VM.

#### A client is a session

`mh_debug_attach` makes the handle and nothing else, and the VM runs as it
did, with the JIT. A poll that serves a client's first message makes an
adapter, which attaches a session to the VM; the JIT is held off from
then on. Since polls run only while the VM is idle, a session never
attaches under an enclosing protected call (C2).

**Ending a session** (C2, S3, S10). A `disconnect`, a `close`, or `wait`
reporting the client gone makes the session *inert*:

- the stop being served returns, as a `continue`;
- the flags clear;
- breakpoints, exception stops and stepping are off;
- `raise` and `barrier` do nothing;
- `protect_leave` still pops the session's stack.

In attach mode, end of input and `disconnect` never terminate the program,
unlike `mahina dap`, where both do (`adapter.zig`'s `onRequests`,
`onStopped` and `end`). Only `terminate` does.

An inert session is detached at the end of the poll that made it inert,
once the adapter's stack has unwound. If it went inert while guest code
ran, it is detached by the next poll, or by the outermost entry's exit
(below). Either way the VM is idle, so nothing still uses the session,
and the JIT runs again. A new client's messages wait in the queue until
then.

**Output** (C8, S8). An attach session leaves the VM's writers to the
host: `mh_output` and `mh_warnings` capture as before. The adapter tees
them: each write goes to the host's writer and out as an `output` event,
coalesced as in `mahina dap`. Pending output is flushed at every stop,
at every poll and at the outermost entry's exit, so the tail of a `print`
never waits for the next entry. Detach puts the host's writers back.

**Requests** (C9, S3, S10). The adapter gets a non-blocking `pollOnce`
beside `serve`, and an attach mode:

- `initialize` is served at a poll.
- `attach` and `configurationDone` are served in any context, running
  too, because the host may call into guest code between them. The host
  does not wait for `configurationDone`, so breakpoints set after the
  host's code has passed them are missed, as with any attach debugger.
- `attach` takes `stopOnEntry`, applied at `configurationDone`: the next
  prologue stops, whichever entry of the host's runs it. That is intended.
- `pause` at a poll arms the pause flag, so the next entry stops at its
  first prologue.
- Capabilities follow the mode. An attach session advertises no step back
  (until P6c) and no restart, and refuses `stepBack`, `reverseContinue`,
  `launch` and `restart` with a message.
- There is no end stop, because the host owns the program and it never
  ends.
- Chunks the host compiles (`mh_compile`, `mh_eval`) are bound as
  `require`d ones are, and their sources come from `vm.loaded_chunks`.
- `disconnect` makes the session inert and lets the host go on, stopped
  or not (`terminateDebuggee` is ignored). `terminate` ends the current
  outermost entry (below), and the session.

#### Terminate

`MH_TERMINATED = 7` is a new status (`mahina.h`, the Rust `Error`).

- **The outermost entry** is the one that began with the VM idle. One
  nested in a callback begins with guest frames below it, or with a
  native re-entry running, since `callValue` counts a native the host
  called directly. `guestFault` already decides an `os.exit`'s nesting
  this way (ea38254, which fixed the depth-only test C3 and S4 found), so
  no entry counter is needed.
- **Pending.** The terminate is pending on the box until the outermost
  entry ends. A nested entry returns `MH_TERMINATED`. When its callback
  returns, whatever it returns, `cHostCall` raises the terminate again,
  and so does `cWait`. An entry that begins while it is pending (a
  callback that swallowed the status and calls again) returns
  `MH_TERMINATED` at once, without running anything (S4). It outlives the
  session.
- **One exit funnel** (C4, S4). A terminate chosen at an exception stop
  only sets a flag, which no later prologue may come to read. So every
  entry checks it on its way out, success or error, through one funnel
  that also flushes output and detaches an inert session. The success
  returns that go through it are `runProtected`, `callClosure`,
  `hostcallChain`, `runTask` and both phases of `runImage`.
- **Not fatal.** `guestFault` gives `DebugTerminated` its own arm ahead of
  the non-catchable one, so the VM is not poisoned. The outermost entry
  unwinds as for a catchable fault, the VM is restored and reusable, and
  it returns `MH_TERMINATED`. `mahina.h`'s ERRORS paragraph says so.
- **The fast path.** The hostcall assembly path is off while a session is
  attached, since `jit_suspended` is in `fast_block`. An entry beginning
  with a terminate pending goes through H1, which refuses it.
- Outside any entry there is nothing to end, and only the session ends.

Tests: terminate at a prologue, at an exception stop, in a nested entry
whose callback ignores the status, in a coroutine, and in a task.

#### The boundary raise hook

§14 leaves "`runProtected` natives have no boundary raise hook" to P6
(C10). An entry that calls a native which fails reports the error through
`DebugHooks.onRaise` before `guestFault` unwinds it, as the VM's own
native boundary does. A stop needs a frame of the program's. With no guest
frame on the stack (the host called a failing native directly) there is
none, so no stop is made and the host gets the error as before.

#### Zed

An attach configuration (`"request": "attach"`) names `tcp_connection`
(the host's port), and `get_dap_binary` returns that connection and no
command. `request_kind`, `dap_config_to_scenario` and the adapter schema
all admit attach (C13): the schema gets an attach branch with
`stopOnEntry` and no `program`. A launch configuration with
`tcp_connection` is still refused. The README says what a failed connect
looks like: Zed reports the refused connection, or times out on
`initialize` when the host is not polling.

**As built** (2026-11-14). `tcp_connection.host` defaults to 127.0.0.1
(`0x7f000001`, Zed's `Ipv4Addr::to_bits` packing), and its `timeout`
passes through. The schema is a `oneOf` of a launch branch (unchanged)
and an attach branch (`request: "attach"` required, `stopOnEntry`). Zed's
new-session dialog attaches by process, which means nothing here, so
`dap_config_to_scenario` turns its attach into an attach scenario whose
`tcp_connection` has no port; starting it says to set one.

#### The TCP helper

- **Address.** It binds 127.0.0.1 only. Port 0 asks the OS for one,
  returned in `*bound`.
- **Threads.** Its thread accepts, reads and feeds. The VM's thread
  writes and waits through the helper's own `write` and `wait`.
- **Newest client wins** (S1). A new connection closes the current one
  (`close`), so a restarted editor whose old socket never saw a FIN still
  gets in.
- **Strict framing** (S2). A connection must begin with
  `Content-Length:`, and a header block may hold `Content-Length` only.
  Anything else, such as a browser's `POST / HTTP/1.1`, drops the
  connection before a byte is fed. Any local process can still connect,
  as with any localhost debug port; the README says so.
- **Where it lives.** `src/debug_tcp.zig` is the library's one user of
  `std.Io.net` (Rule Z-2), with its own `Io.Threaded`. It is not built for
  wasm.

**As built** (2026-11-14). Five points differ from the plan above:

- **No `Io.Threaded` of its own.** `Io.Threaded.init` installs SIGIO and
  SIGPIPE handlers for the whole process, which a library has no business
  doing in its host's. Every net call goes through `io.hostIo()`, the
  process's single-threaded `Io`. Blocking syscalls work from any thread,
  and sends pass `MSG_NOSIGNAL`, so a closed socket raises no SIGPIPE.
  Nothing is cancelled through `Io`. A blocked read is woken by shutting
  its socket down, and a blocked `accept` by a connection to the listener
  (or, failing that, shutting the listener down, which wakes it on Linux).
- **Two threads.** One accepts. Each connection gets a reader that frames
  and feeds; the acceptor joins the old reader before starting the next.
  Connections are refcounted (the slot, the reader, a write in flight), so
  the VM's thread never writes to a socket handle that was closed and
  reused.
- **Waiting for room.** The pump gained a `RoomHook`. A `feed` refused for
  want of room marks the pump starved, and the next pop calls the hook,
  with no lock held. A close calls nothing: what a closed connection
  waits to feed is not wanted, and the helper wakes its own reader when
  it ends a connection. Feeds happen under the helper's lock (taken before
  the pump's), so a superseded connection can never feed into its
  successor's. A frame the bound could never hold drops the connection.
- **The handle refuses `feed` and `close`.** On a TCP handle the helper
  is the only feeder, so both return `MH_ERR_API`.
- **`SO_REUSEADDR`.** Without it, a fixed port stays in TIME_WAIT for
  about a minute after every connection the helper closes, so a host
  restarted right after a session could not bind its port. std's
  `reuse_address` also sets `SO_REUSEPORT` where there is one, which lets
  a second process of the same user bind the same port. This follows
  `viz_server.zig`; `mahina.h` says so.

#### Rust

- **Ownership** (C12). `mahina::Debugger` borrows the `Vm`, so the VM
  cannot be dropped while a debugger is attached.
- **Drop** (S7). Dropping the debugger detaches. If the VM is not idle
  (dropped inside a callback), it still stops the TCP thread and marks the
  handle for detach at the next idle entry exit, so nothing leaks or
  dangles.
- **Feeder.** `feeder()` is a `Send` handle for another thread, sharing
  an `Arc` with the debugger. Detaching takes the feeder's lock and marks
  it dead, so a late `feed` returns an error instead of touching a freed
  handle.
- **API.** `MH_TERMINATED` maps to `Error::Terminated`, and `attach_tcp`
  returns the bound port.

**As built** (2026-11-14). `Debugger::attach(vm, transport, root)` takes
a `Transport` (`wait`, `write`), and `Debugger::attach_tcp(vm, port,
root)` returns `(Debugger, u16)`. A TCP debugger has no feeder:
`feeder()` returns `Error::Api`. A panic in the transport is contained at
the boundary: in `wait` it counts as the client gone, in `write` the
bytes are lost. `Drop` takes the feeder's lock to mark it dead, then
calls `mh_debug_detach`, which defers on its own when the VM is busy
(§9.4's pump, "As built"), so the wrapper keeps no list of handles to
retry.

#### Tests and budget

`adapter_test.zig`, in attach mode with a scripted host:

- `initialize` at a poll;
- `attach` and `configurationDone` while running;
- `stopOnEntry`;
- disconnect while stopped, and end of input, neither of which
  terminates;
- the capabilities, and the refused history requests.

`capi_debug_test.zig`:

- a stop inside `mh_call` served through `wait`;
- a stop inside a nested `mh_call` inside a callback, then disconnect;
- terminate at a prologue, at an exception stop, in a nested entry whose
  callback ignores the status, in a coroutine and in a task;
- an entry begun while a terminate is pending;
- the first client during a warmed loop, served at the next poll;
- a second client while a session is inert;
- `close` before the first poll;
- `feed` after `close`, which starts a clean connection;
- a full queue;
- `mh_vm_free` and a second attach refused;
- output teed, flushed at the entry's exit, and restored;
- the boundary raise hook;
- `poll` and `detach` on a busy VM refused.

Other tests:

- a loopback test of the TCP helper: a client, the newest-wins
  reconnect, and an HTTP request dropped;
- the C smoke test and the Rust integration test for the wrapper.

Budget, asserted as counts (Rule #22):

- With a handle attached and no client, an API entry does no more work.
  `checkFatal`'s one load already covers `servicing`; a test counts
  `hostcall_counts` to show the fast path is still taken.
- Serving 10k small requests allocates a bounded number of times per
  request; a test counts the queue's allocations.
- With a client, the session's costs are §10's.

### 9.5 Decisions waiting on Bart

Asked on 2026-11-13 and unanswered. P6a builds the first option of each;
both are cheap to change until P6a is reviewed.

- **What `terminate` does in an attach session.** (1) Unwind the current
  outermost entry, which returns a new `MH_TERMINATED`; (2) unwind it as
  `os.exit` does, returning `MH_EXIT`; (3) attach sessions do not offer
  `terminate`, only `disconnect`.
- **When an idle host answers.** (1) `mh_debug_poll`, called from the
  host's loop, plus the next prologue; (2) every capi entry checks a flag
  and serves first, with no poll call; (3) both. None of the three lets a
  host that runs its whole application in one `mh_call` be attached to
  (S9). That needs a session started from inside a callback, a follow-up
  if such a host turns up.

### 9.6 The plan for P6b and P6c (2026-11-14)

§9.2 and §9.3 are the design. This section is the plan for building
them, written after P6a landed. Codex and a Claude agent reviewed it
(§14, round 4), and this text has both reviews applied.

Three choices were put to Bart on 2026-11-14. He was away, so the plan
takes the option below for each. All three are cheap to change until P6b
lands:

- **What a pure function may do: a strict leaf**, as §9.2 (D12) says. The
  other option was to let a pure function call back into the guest, as
  long as it is deterministic. That is more general, but it needs a
  record-or-run-again mode for each callback level, so that effects nested
  inside the function still replay.
- **History in an attach session is on by default**, as it is for launch.
  A host that cannot afford the log sends `history: false`. Barriers are
  coalesced (below), so a host whose functions are all unflagged still
  gets a history, if a short one.
- **§9.5's two decisions stay at option 1**, as built.

Waiting on Bart: **object ids can wrap** (TODO.md, found in round 4).
`Heap.next_obj_id` is a `u32` with no exhaustion check, so two live
objects can share an id after 2^32 allocations. There are three ways to
fix it:

- widen the id, which costs 8 bytes per header;
- reuse the ids a collection frees, which stays deterministic;
- fail the VM when the ids run out.

The id index below stays exact under each of them, because a sweep
removes the ids it frees.

#### What must replay

A scratch VM has to reach every position the live run passed through, in
the same state. In an embedded VM, guest code is not the only thing that
moves the state. The host does too, in three ways: its API calls, its
host functions, and its wait. Each one is either applied from the log or
run again:

| What | Live VM, while the session records | Scratch VM |
|---|---|---|
| An API call that changes the VM | logged as host operations | the operations performed from the log |
| An `MH_FN_PURE` function | runs; its API calls are not logged | runs again, on the scratch box |
| An `MH_FN_EFFECT` function | runs; logged as `host_call`, its API calls, then `host_return` | not called: the records are performed and the recorded outcome returned |
| A host function with neither flag | a barrier (§6.2), coalesced | the replay stops there (`travel.barrier`) |
| The wait function (`mh_set_wait_fn`) | as an effect function | as an effect function |
| System effects (clock, `io`, …) | the effect log, as now | as now |

#### P6b — host function flags

P6b changes no history a user can see. An attach session still keeps
none until P6c, and in P6b only tests record an embedded run.

- **First, a bug fix: the Rust crate leaks every VM that registered a
  function** (TODO.md, round 4, C12). `CallbackData` holds a strong
  `Rc<VmInner>` (`lib.rs` ~1076), and the VM owns the callback, so
  neither is ever freed. It becomes a `Weak`, as the wait callback's
  already is. This lands on its own, before the rest of P6b.
- **The API.** The signature becomes `mh_register_fn(vm, name, flags,
  cfn, userdata, destroy)`, with `MH_FN_PURE = 1` and `MH_FN_EFFECT = 2`.
  - 0 means neither flag.
  - Both flags together, or any other bit, are refused with `MH_ERR_API`.
  - Nothing is kept for compatibility (global Rule #8).
  - In Rust it is `Vm::register_fn(name, FnKind, f)`, with
    `FnKind::{Pure, Effect, Plain}`.
- **Registrations.** `CHostCtx` becomes a box-owned `Registration` that
  holds `cfn`, `userdata`, `destroy`, the flags and the name. It has an id
  made of a slot and a generation, so slots are reused and nothing grows
  while no session records (S6). `HostBinding` gains the registration id,
  so capture can read it without the VM core reaching into capi
  (Rule Z-2, S7).
- **Keyframes name a registration, not a name (snapshot v27).** Two
  registrations can share a name: registering a name again replaces the
  global, and the old Native lives on while anything holds it.
  - A host Native is encoded as `HeapHostNative { registration, flags }`.
  - Restore makes it with a constructor of its own, because
    `Native.createBound` refuses a host template (`function.zig:588`, S7).
  - Restore resolves the registration through `NativeRegistry.host`, a
    resolver the session supplies.
  - Without a resolver (a `.replay` file, the viz), a keyframe that holds
    a host Native fails with `UnknownNative`, as it does today.
- **Only a pure function's host side has to outlive its Native** (S6, C13).
  A scratch VM calls only pure functions again. For an effect or plain
  one, the flags in the keyframe are enough.
  - While a session records, the death of a pure registration's Native
    is noted at its log position, and its destroy callback is deferred.
  - The callback runs once trimming has dropped every keyframe and record
    from before that position, or when the session ends.
  - So what a session keeps alive is bounded by what its history reaches,
    and the bytes count against the history budget.
  - Effect and plain registrations are destroyed at their Native's sweep,
    as today.
- **The scratch binding** (C11, S7) has its own name copy, and a context
  that names the registration and the scratch box. Its destroy frees that
  context and never calls the host's destroy, so `Native.destroy` frees
  only memory the scratch VM owns (`function.zig:613`).
- **The scratch box.** A pure callback receives an `mh_vm*` and uses it,
  for example `mh_string_new` for its result. In a scratch VM that
  pointer must lead to the scratch VM.
  - `keyframeser.restoreInto` restores into a `Vm` the caller has placed.
  - The session builds a scratch `VmBox` around it, with discarding
    output sinks, clear entry bits, its own park, and its own `leave`
    that never consults the session's hooks or the live debug handle
    (S8).
  - It keeps the restored system-group mask, so `io.lines` and the like
    still reach the replay boundary instead of raising (`io.zig:235`,
    C10). Only the real OS resources are left out.
- **Rust: the handle points at the scratch box for the call** (C2, S9).
  A borrowed or rebuilt `Vm` is unsound:
  - `VmInner::drop` frees the VM;
  - safe code can clone the handle or keep a `Value` past the call;
  - a fresh `Rc` breaks `Rc::ptr_eq`, the check that a value belongs to
    this VM.

  So `VmInner.raw` becomes a `Cell`. The trampoline gets the pointer it
  was called with. When that is not the pointer in `VmInner`, it swaps
  that pointer in for the length of the call and swaps it back on every
  exit.
  - The handle's identity does not change, and there is no allocation.
  - Values the closure captured resolve through their refs in the scratch
    box, and those refs existed at the keyframe.
  - `VmInner` gains a scratch epoch, which a `Value` made during the call
    records. Using such a value after the call returns `Error::Api`
    instead of resolving against the wrong box.
  - The trampoline stops capturing `inner` for anything but the wait
    function.
- **The live call.** `cHostCall` dispatches on the registration's flags:
  - **Pure:** the box is in pure mode for the length of the call (saved
    and restored, error exits included). The API calls it makes are not
    logged.
  - **Effect:** in P6b, a barrier. Replaying it needs the log, which is
    P6c's.
  - **The wait function:** also a barrier in P6b (S, minor).
  - **Neither flag:** a barrier, coalesced (below). Its API calls are not
    logged, since the barrier drops everything before the next keyframe
    anyway.
- **Coalesced barriers** (S3). Today a barrier asks for a keyframe at the
  next prologue (`markBarrier` sets `next_due = 0`), and nothing limits
  that. Every existing host function is unflagged, so a host calling one
  60 times a frame would take up to 60 captures a frame, each
  proportional to the heap. Instead:
  - a barrier while one is already pending changes nothing;
  - a barrier keyframe is taken no sooner than `min_steps` after the
    previous barrier's;
  - the first call of each unflagged function in a session prints a
    console line that names it and says to flag it.

  History then reaches back to the latest barrier keyframe, and capture
  costs no more than the periodic rate.
- **A pure function is held to its contract**, live or in a scratch VM,
  attached or not (C9). A mislabelled function then fails the same way
  everywhere, not only once a debugger records.
  - The pure bit sits in `EntryBlock`. `checkFatal` tests the byte under
    a mask that each entry's class passes at comptime, so an entry still
    costs one load (S, minor).
  - **Refused with `MH_ERR_API`** while it runs: every entry that runs
    guest code (`mh_call`, `mh_run`, `mh_eval`, the task and pending
    entries), and a metamethod reached from `mh_table_get` or
    `mh_table_set` (refused on the metamethod path only, through
    `Vm.host_flags.guest_calls_refused`). Also refused: `mh_register_fn`,
    `mh_set_wait_fn` and the `mh_debug_*` entries, which change
    box-level state a scratch VM does not repeat (S8).
  - **Reads of box state** a scratch box cannot reproduce (C8):
    `mh_output` and `mh_warnings` read as empty, `mh_last_error` shows
    only failures from inside the call (the box's own is saved and put
    back), and `mh_mem_stats_get` is refused.
  - **Allowed:** reading values, allocating, setting fields and refs, and
    `mh_collect`. Each of these is a deterministic function of the
    arguments and the guest state, which the scratch VM reproduces.
  - `mahina.h` says that a pure function's calls are all made again in
    every replay, so it must keep nothing on the host side from one call
    to the next, and that a replay costs another call each time.
- **Checking purity** (S8). A function marked pure that reads changing
  host state (`entity_pos(id)`) makes history silently wrong. With
  `verifyFrontier` on, each pure call's results are recorded as a
  digest, and a replay compares them. A mismatch fails the trip and names
  the function.
- **Cost with no session: none new.** The registration replaces
  `CHostCtx` one for one, and an unflagged function is a barrier only
  while a session records.

P6b's tests:

- The Rust leak: dropping the last `Vm` of a VM with a registered
  function frees it (a destroy counter).
- The flags are validated.
- A keyframe that holds a host Native restores through the resolver, and
  fails with `UnknownNative` without one. Two registrations of one name
  restore as two different functions.
- A scratch box restored from a keyframe calls a pure function again (a
  counter shows the call), and its result is made in the scratch heap. A
  plain function in the scratch VM is a barrier.
- Every refusal inside a pure function, and the reads that come back
  empty. A table get or set that meets no metamethod succeeds there.
- A pure registration whose Native was swept keeps its host side until
  history no longer reaches the sweep. The test drops and sweeps the
  Native first (C16), then checks that the destroy callback runs after
  the trim, or at detach.
- Barrier coalescing: 1,000 plain calls take at most one keyframe per
  `min_steps`, counted.
- Rust: a pure closure runs against the scratch box, and a `Value` kept
  past the call is refused.
- The purity digest catches a function that reads a counter.

#### P6c — the host log and the synthetic driver

- **The host entry becomes a boundary a keyframe can carry** (C1, S1).
  Today no keyframe can be taken inside `mh_call`, `mh_eval`, `mh_run` or
  a task entry: `callValue` and `runPushedFrame` raise
  `native_reentry_depth` for the whole entry, and both `canSuspendHere`
  and `encodeSnapshot` refuse when it is not zero
  (`keyframeser.zig:539`). With only idle keyframes, a long `mh_eval`
  could not be stepped back through in bounded time, and a host that
  stays in one entry could never trim its log. So:
  - **The outermost entry is reified.** An entry that begins with the VM
    idle and calls a closure records its boundary in `Vm.host_entry`: the
    callee and arguments (they live in the frame), the entry's
    `entry_top` and base, the results wanted, the entry's kind (call,
    run, task, or task tick), and the position of its `call_begin`.
  - **Capture accepts exactly that one activation.** It requires
    `native_reentry_depth == 1` with `host_entry` set, and no native
    activation above it. A native callee, `__call`, and every nested
    entry inside a callback still cannot be captured.
  - **What is kept beside the keyframe.** The keyframe carries the
    boundary descriptor, and the session keeps the open `call_begin`
    record with it, so trimming the log cannot take them away.
  - **Vararg entries.** Restore accepts `frames[0].base != 0` for a
    vararg entry with surplus arguments, which `restoreContext` refuses
    today (`keyframeser.zig:1033`).
  - **Resume.** `Vm.resumeHostEntry(descriptor)` sets
    `native_reentry_depth = 1` and runs the restored stack to the
    boundary, through the same `execWithEntry` path `runPushedFrame`
    uses. It never calls `exec`, whose task drain and `closeUncaught` the
    live entry never ran (S2). It returns the `FrameResult` that
    `call_end` reads.
    *Follow-up (2026-12-24):* a live entry now runs the pending `__close`
    handlers of an error that leaves it, and an error object's
    `__tostring` (which it ran before too, but a replay did not, and so
    diverged). Both are in `hostops.settle` (`Vm.escapeHostEntry`), which a
    replay goes through for a resumed entry as for a whole one, so
    `resumeHostEntry` itself still closes nothing. No keyframe is taken
    inside them: the entry has ended by then.
- **What is logged: host operations, not C calls.** A replay can now
  begin halfway through an `mh_eval`: after the compile, inside the guest
  call, and before the task tick and the park of the results. A record of
  the whole C call cannot express that.

  So `capi.zig`'s entries are rebuilt on host operations in a new
  `src/hostops.zig`. Each operation is one VM-level step. When the box
  records, the step is logged, and the driver performs the same function
  when it replays, as `loggedValue` does for effects (§6.1). The C entry
  only translates outcomes into statuses. The driver calls the operations
  directly, never through a C entry, so `Error.DebugRewind` passes
  through as an error instead of reaching `guestFault`'s fatal branch
  (C3).
- **Records.**
  - **An operation that cannot run guest code is one record**, appended
    after it completes, with its result.
  - **An operation that can run guest code is a pair** (C4, S4): `*_begin`
    is appended before it starts, and `*_end`, with the status and the
    result, after. The records the guest code makes in between, system
    effects or nested operations, belong to it. This covers calls, table
    gets and sets, settling pending operations, running tasks, and
    loading the task library.
  - **A keyframe's cursor** inside one of these is after its `*_begin`.
  - **Parks are part of the entry, not the operation** (C5, S5). The
    idle clear is the record `park_clear`, logged once by the C entry
    that clears. `mh_collect`, the iterator, `mh_ref_create` and
    `mh_table_metatable_get` do not clear, as today. An operation parks
    its own arguments and results the same way in both directions, so
    parks need no other records.

  | Operation | From | The record holds |
  |---|---|---|
  | `park_clear` | an idle entry that clears | nothing |
  | `intern` | `mh_string_new`, names | bytes; the id checked |
  | `table_new` | `mh_table_new`, iterators | the id, checked |
  | `raw_set` | iterator key tables | table, key, value |
  | `global_get` / `global_set` | the global entries (a get parks, C/S5) | name, value; the result checked |
  | `index_get` / `index_set` (begin/end) | `mh_table_get` / `mh_table_set` | table, key, value / status, result |
  | `metatable_get` / `metatable_set` | the metatable entries | table, metatable |
  | `deflate` | `tableOf` on a grid, only when it deflates one | table |
  | `iter_next` | `mh_table_iter_next` (it parks) | the two refs, the index |
  | `ref_create` / `ref_free` | the ref entries | value / ref; the ref checked |
  | `compile` | `mh_compile`, `mh_eval` | name and source bytes; the chunk index or the failure, checked |
  | `closure` | running a chunk | chunk index; the id checked |
  | `task_lib` (begin/end) | the first use of the task library (C7) | nothing; runs `loadTaskLib` both ways |
  | `call` (begin/end) | entries, ticks, task functions, settling | callee, arguments, results wanted / status, results checked |
  | `register` | `mh_register_fn` | registration id, flags, name |
  | `set_wait` | `mh_set_wait_fn` | whether a wait function is set |
  | `collect` | `mh_collect` | nothing |
  | `host_call` / `host_return` | an effect function, the wait function | registration, arguments / outcome |

  A C call is logged when it can change the VM: allocate, park, mutate or
  run guest code. A call that only reads is not logged: the value
  functions, `mh_value_str`, `mh_ref_get`, and `mh_table_len` when it
  deflates nothing.
- **Failures** (C15, S4). Every record carries its status, and a failed
  operation is replayed and its failure compared. The operation is the
  same function both ways, so the state a deterministic failure leaves
  half-done matches as well.
  - **Allocation failure is not deterministic.** An out-of-memory failure
    inside a recorded operation, or while appending a record, is treated
    as a barrier: history restarts at the next keyframe, and the console
    says so.
  - **`host_return` records the outcome `cHostCall` settles on.** `Exit`
    first, then terminate, then the callback's status with its results or
    its message. A replay raises a failure through the same
    `raiseLocatedError(msg, 1)`, so its allocations and ids match.
- **Values in records.** A scalar is written as itself, and a heap value
  as its object id (`GcHeader.id`).
  - **Why an id.** Every heap value the host passes in was handed out by
    the VM, parked, held by a ref, or an argument of the callback it is
    in, so it exists with the same id in the scratch VM at the same
    point. S10 suggested encoding where the value is rooted instead (a
    park slot, a ref slot, an argument index). That needs no index, but
    it needs a reverse lookup from value to ref slot in the live VM on
    every recorded operation. An id costs the live VM one header read.
  - **The scratch box's index.** `restoreSnapshot` hands its id map back
    to seed the index (today it frees it, S10), which costs about 16
    bytes per restored object per scratch VM.
    - A miss walks the sweep list from its head, which is the newest
      object, back to where the last walk stopped.
    - A sweep in the scratch VM removes the ids it frees (one test per
      collection, then a scratch-only loop). The index is never rebuilt
      from scratch, and a freed object can never be resolved.
    - An id the index cannot find is a divergence.
  - **Refs** are encoded by slot and generation. `ref_create` and
    `ref_free` are operations, and the keyframe carries the ref table and
    its free list (P1), so the scratch VM hands out the same refs.
- **One log.** A host record goes into the session's effect log as a new
  effect kind, whose result is a byte span holding the encoded record.
  Host records and system effects then sit in one sequence, in the order
  the begin/end rule above gives. That means one cursor per keyframe, one
  cut, and one budget (§6.3), and the encoded size counts both. A
  session's log is never written to a `.replay` file, as is already true
  of a cut log, and `effectser` refuses the new kind.
- **Positions** (C6, S2). Today `Position` is the step plus the phase.
  `History.add` keeps one keyframe per step, and `History.at` and
  `scanBack` look keyframes up by step. The step does not move while the
  host works between entries, so idle keyframes, or two entries that
  raise at the same step, would collide.
  - A position becomes `(step, cursor, phase)`, where `cursor` is the
    log's length at that point. It is a total order, and `Position`,
    keyframes and `Trip.frontier` all use it.
  - `add` keeps one keyframe per `(step, cursor)`.
  - `at` and `scanBack` take a position, not a step.
  - `drive` no longer assumes a keyframe is at a prologue. It runs a
    keyframe's own prologue check only for a keyframe taken at one.
- **Keyframes** are taken:
  - inside an outermost entry, at prologues, as in launch;
  - while the VM is idle. The first is taken at attach, in the serving
    poll. Later ones are taken at the start of an entry once one is due,
    which the log mark (§6.3) sets when the host works between entries
    with little guest code.

  An embedded VM has no root program: all its code is in `loaded_chunks`,
  which keyframes carry (L-2). So it restores with a new `Program.none`.
  Next to each keyframe the session keeps the one piece of box state the
  VM does not hold: whether a wait function is set.
- **History starts at an idle point.** An `attach` served while running
  starts recording at the outermost entry's exit, so a history never
  begins inside an entry whose `call_begin` it lacks.
  - `startRecording`'s "the VM must not have run" (`session.zig` ~203,
    ~395) is rewritten for that (S, minor).
  - The pins, the random state and the effect cursor are all in the
    keyframe (P1), so a program that ran before attach restores as it
    was.
  - The start of a history whose oldest keyframe is idle is the first
    prologue after it, which a replay reaches by running forward.
- **The driver.** A scratch replay is `drive` (`travel.zig`) with a host
  loop around it:
  1. Restore the keyframe. If it falls inside an outermost entry,
     `resumeHostEntry` runs that entry to its boundary.
  2. Read the next record. A host operation is performed on the scratch
     box, and its result is checked against the record. Results that went
     back to the host are checked, not delivered.
     - A `call_begin` runs guest code, which runs the prologue checks
       (stops, scans, seeks) as it does now.
     - Its `call_end` checks the status and the results.
     - A system effect is consumed only by guest code. If the driver
       itself reads one, that is a divergence.
  3. Continue until `Error.DebugRewind` or the frontier.

  Inside a scratch guest call, the three kinds of host function behave
  differently:
  - **Effect:** its binding reads the `host_call` and checks the
    registration and the arguments. It then performs the records up to
    the matching `host_return`, where a nested `call_begin` runs guest
    code re-entrantly. Finally it gives the recorded outcome.
  - **Pure:** `cfn` is called on the scratch box.
  - **Neither flag:** a barrier.

  The scratch box's wait function does the same with its own `host_call`.
  Any mismatch ends the trip with "history: the replay diverged from the
  recording at …" on the console, as other trip failures do.
- **The frontier** is a stop of the live VM, inside the host's entry.
  - It is always a prologue or a raise, because an attach session has no
    end stop.
  - Run mode hands back there, as §6.4 describes.
  - A replay that reads past the last record without reaching the
    frontier has diverged.
  - A stop inside the nested guest code of a barrier function cannot be
    stepped back from until the next keyframe. `stepBack` says so, as it
    does today past a barrier (S, minor).
- **The adapter.** `attach` takes `history` (true by default, above),
  `historyBudget`, `stepBackMode` and `verifyFrontier`.
  - `supportsStepBack` follows `history`.
  - `stepBack` and `reverseContinue` are served.
  - `restart` is still refused.
  - Detaching frees the history, which runs any deferred destroy
    callbacks.
- **Cost.**
  - With history on, an attached session no longer passes through the
    hostcall assembly path: `jit_suspended` is in `fast_block` (P6a).
  - The record bit sits in the same `EntryBlock` byte, under the same
    comptime mask, so an entry with no session recording loads nothing
    new.
  - Appending a record does no allocation beyond the log's amortized
    growth (global Rule #20).
  - Budgets, measured by P7 (C16):
    - a fixed-size operation costs at most 50 ns more than in an attached
      session without history;
    - payload bytes (sources, strings, arguments) are copied at no less
      than 1 GB/s;
    - the bench also covers registration churn and id-index misses after
      a collection.
  - A host that calls `mh_eval` every frame keeps every chunk, as doc 59
    §3.2 specifies, so its keyframes grow with them (S, minor). That is
    the VM's own growth, which the budget bounds, and P6c does not change
    it.

P6c's tests:

- **The embedded corpus gate**, the embedded counterpart of
  `keyframeser_corpus_test.zig`. Every host program of `capi_test.zig`,
  `capi_task_test.zig` and the hostcall tests is recorded with history.
  The gate restores at cuts in each of these places, replays to the end,
  and compares the final snapshot bytes, the park and the ref table
  (C16):
  - idle between entries;
  - inside an outermost entry, with nested guest frames;
  - in a vararg entry with surplus arguments;
  - inside a coroutine;
  - just after the task library has loaded;
  - after a failed operation;
  - after an effect function returned.
- Stepping back across each of these:
  - an entry's boundary;
  - a compile;
  - an effect function with a nested `mh_call`, and a rewind from inside
    that nested call and from inside a metamethod (C3);
  - the wait function settling operations;
  - a ref freed and reused;
  - a pure call (a counter shows it made again);
  - a coalesced barrier.
- A clock read inside a metamethod reached from `mh_table_get` replays in
  order (C4).
- A corrupted record, and an id the index cannot find (including one
  that a scratch collection freed), are reported as divergences, not
  crashes.
- History started at attach while idle, at an `attach` served while
  running, and after the program used `random` and `io` before attach.
- Two entries in a row that each raise from a native at the same step,
  stepped back between (S2).
- Idle keyframes keep a loop of API calls with no guest code under the
  budget. The test counts history bytes.
- The adapter's attach tests gain `stepBack` and `reverseContinue`, and
  the Rust integration test steps back over its transport.

Questions only building can answer:

- **The bytes per operation** on the 60-calls-a-frame host, which is
  §10's row.
- **How often the id index misses** when hosts mostly pass back recent
  values. The bench counts the walks.

## 10. Budgets (P7, global Rule #20)

`zig build bench-debug` (ReleaseFast) measures these. It is informational
and not a gate (Rule #22).

| What | Size | Budget |
|---|---|---|
| Session check with no event due | per step | ≤ 5% over `suspend_ctl` tier-0 `.full` |
| Keyframe overhead on a forward run | 1M-object heap; 5k-line script | ≤ 15% of tier-0 time |
| Warm `stepBack` (zoom done; scratch reusable) | any heap | ≤ 50 ms |
| Warm `stepBack` that needs a restore | 100k units / 1M units | ≤ 100 ms / ≤ restore + 50 ms (~0.5 s) |
| Cold `stepBack` | 1M units | ≤ restore + one keyframe interval of replay |
| History memory | any run | ≤ budget + one capture workspace |
| `variables`, one page or group of 100 | 1M-entry table | ≤ 5 ms, O(page) |
| Host-transaction log | 60 calls a frame for 10k frames | reported bytes per transaction |

The tests assert the countable form of these:

- history bytes stay at or under the budget;
- a warm `stepBack` replays no more than `zoom_steps`;
- a variables page reads only its own slots;
- a scratch replay of every `tests/dap/` program matches the frontier
  state hash.

## 11. Non-goals (v1)

- JIT execution in a debug session (D3, deferred).
- Changing state: `setVariable`, evaluate with side effects, hot code
  replacement.
- Logpoints, function breakpoints and data breakpoints.
- Debugging in the viz or the browser.
- A VS Code extension, ever.
- Debugging `proc` child processes.

## 12. Questions only building can answer

- **Q-B — the keyframe ratio** (§6.3). Set from measurement.
- **Q-C — waking blocked waits** (§5.5). Which waits need a wake path, and
  how each one observes the session flags.

## 13. References

- Design docs:
  - Doc 04: snapshot and replay schema.
  - Doc 42 §4.2: the prologue order.
  - Doc 59: the embedding API.
  - Doc 61 Phase K and §9a: keyframe cost.
  - Doc 65 §4.2: host effects.
  - Doc 68: nested suspension.
  - Doc 74 §7.7.
  - Doc 75 §5: `proc` recordability.
- Code:
  - `src/interp.zig`: the prologue, `SuspendCtl`, `catchable` and the error
    narrowing, `backtraceFrames`, `suspendedCoroutines`, `host_refs`.
  - `src/keyframeser.zig`, `src/effectlog.zig`, `src/effectser.zig`.
  - `src/wasm_entry.zig` `replayRun`.
  - `src/capi.zig`.
- External:
  - The Debug Adapter Protocol specification.
  - Zed's `zed_extension_api` debugger traits.
  - rr: checkpoints plus deterministic replay, and the real process kept
    at the frontier.

## 14. Review

Round 1, 2026-11-11. Codex and Antigravity both reviewed. Antigravity's
first run timed out at 15 minutes, and it answered on a narrower retry.

**Codex** (17 findings). The structural answer to blockers 3, 6 and 8 and
to major 7 is §3.1. The live VM never moves backwards and history is
explored in scratch VMs, so:

- nothing unwinds through host or C frames;
- the host's VM is never replaced;
- restored files and `aio` never have to become live;
- the frontier is the live VM's exact position.

The rest:

1. **Effect payloads die with their VM.** Applied (§6.1): the session log
   owns its payloads and replay turns them into values at consumption.
2. **The pc is not published when the check runs, and capture and resume
   phases are undefined.** Applied (§5.1, §6.1): the check runs after the
   pc is published, and restore resumes with `resume_counted`.
3. **`DebugRewind` through natives and C.** Answered by §3.1: it is
   needed only inside scratch VMs. The native error narrowing is updated.
4. **Host callbacks can mutate the guest and re-enter it.** Applied (§9.2):
   an effect callback is replayed as its recorded nested transactions plus
   its result. Bart chose a full log (D14).
5. **`mh_call` is not the only input.** Applied (§9.3): the log covers
   every host call that touches guest state, ordered by a transaction
   index.
6. **VM ownership in embedding.** Answered by §3.1, plus §9.2: the
   session owns the registry and destroy callbacks never run on a scratch
   VM.
7. **Log exhaustion does not mark the frontier.** Applied: positions
   (§6.1) and the hand-off at the frontier (§6.4).
8. **External resources after restore.** Answered by §3.1.
9. **Missing VM state.** Applied (§6.1).
10. **One predicate for inspect, stop and capture.** Applied (§5.1): three
    predicates. The barrier's new start is published only after a capture,
    and every `proc` refusal is a barrier (§6.2).
11. **Error sites.** Applied (§5.4): a table of sites, behaviour during
    replay, and failure handling (§3.1).
12. **Locals without registers, and dead registers.** Applied (§4):
    locations are register, constant or none, and the `reg_live` rule is
    the same in the live VM and in scratch VMs.
13. **Breakpoint binding on restore, hit counts, and tail calls or
    coroutine returns.** Applied (§5.2, §5.3).
14. **The 1 MiB effect-log limit and capture workspace.** Applied (§6.2,
    §6.3).
15. **Sorted paging.** Applied differently (§7.2): slot order, which is
    already deterministic, with slot-range groups. No index is built.
16. **The latency bound ignores restore.** Applied (§6.6, §10):
    heap-dependent budgets.
17. **Arming and requests while running.** Applied (§5.1, §8.1): the
    event step plus flags, requests drained at `check`, and Q-C for
    blocking waits.

**Antigravity** (11 findings):

- **Lifecycle, disconnect and terminate, post-exit stop.** Applied (§5.5,
  §8.1).
- **`stepBack` granularity.** Applied (§6.5): granularity is the unit
  size, and `stepBackMode` selects over or in.
- **Breakpoint ids, `breakpoint changed` and `loadedSource` events.**
  Applied (§5.2).
- **`allThreadsStopped` and steps on a coroutine that is not running.**
  Applied (§5.5).
- **Exception filters and `exceptionInfo`.** Applied (§5.4, §8.1).
- **Handles do not carry across a resume, restart after trimming, and a
  `console` category for notices.** Applied (§6.5, §7.2, §8.1).
- **The reverse-step algorithm fails on one-line loops and across
  frames.** Applied (§5.3, §6.5): line-visit starts, and the caller target
  at function entry.
- **Hit counts in `reverseContinue`.** Applied (§5.2, §6.5): counts per
  keyframe, and a scan never changes the session's counts.
- **A yield during step over.** Applied (§5.3).
- **Embedded replay across host frames.** Applied (§9.3): the synthetic
  driver.
- **Output while stepping forward through history.** Answered (§6.2):
  scratch output is discarded because the original run already printed it
  once, and `console` events mark entering and leaving history. Showing it
  again would print it twice.
- **Zed API.** Recorded (§8.3), with a check of the API version first.

Round 2, 2026-11-12: a code review of P2 (`src/debug/`, six slices).
Codex reviewed all of it (11 findings). Antigravity reviewed session,
breakpoints and stepping (11 findings); its runs on the error-stop and
inspection/evaluation code died on connection errors and an exhausted
quota, so **nobody but Codex has reviewed those two**. Each finding was
reproduced with a test or probe before it was fixed, except where noted.

Fixed (`ce657fc`, `4f584c4`):

- **Terminate at an uncaught-error stop left the VM dirty.** The frames and
  `pending_error` stayed, so the next run failed with `DirtyTopLevelEntry`.
  A terminate while a multiple-result call was pending also left
  `reg_top_pending` set. `Vm.abandonRun()` is the one reset (the host's
  `pending_error = null; unwindTo(0, 0)` plus that flag), used by `run` and
  by `runLine`.
- **The end stop and terminate wiped `Flags.breakpoints`**, so a second run
  through one session lost its breakpoints. `endOfRun()` keeps what belongs
  to the session.
- **`evaluate` at the end stop asserted on an empty stack, and `stackTrace`
  after an uncaught error listed the dead frames.** Now refused / empty.
- **`threads()` listed the main-thread object** (the value of
  `coroutine.running()` on the main stack, with no saved context) as a
  second thread.
- **Breakpoint table OOM ownership.** `addChunk` and `set` left a dangling
  chunk or a double free on a failed allocation; checked with
  `checkAllAllocationFailures`.
- **`idsAt` scanned every bound pc** (now a binary search), and **a condition
  was parsed again at every hit** (now parsed once, kept while the text is
  unchanged; a parse counter, not a clock, pins it).
- **An empty or blank `condition` is no condition** (clients send `""`).
- **A re-sent line that a breakpoint moved to keeps that breakpoint**, its
  hits and its once-only condition report.
- **Chunk loading shared one scratch list across re-entrant callbacks.**
  `addChunk` now uses a local list and `syncChunks` counts a chunk before
  indexing it. The test covers a callback that calls `setBreakpoints`; it
  does not load a second chunk from inside the callback.
- **`evaluate` on a grid row** (`g[1][1]`) failed, and `t[g[1]]` hit the
  hash-key assertion. Rows now read through `rowViewGet`, a row is no
  table's key, and the grid is never deflated by an evaluation.
- **The reference counter wrapped** after 2^32 references and could name a
  stale handle (or 0). It now fails with `ReferencesExhausted`.
- **A generic `for` stepped wrongly.** Its entry jump, step and back-edge
  took the span of the body's last statement, so a loop that ran no body
  stopped inside it. They carry the header's span now: the header stops
  once per pass.
- **Weak tests.** The hash-group test now checks the group tiling and that
  every entry is in exactly one group (the O(page) bound is the loop's
  `lo..hi` range, so no counter was added). The step tests now cover generic
  `for`, `while` and a call that ends its statement. Not covered: which
  coroutine stopped (`Want.co` is a flag), and `repeat`.

Fixed without a failing run first: the empty-condition, re-sent-line and
`idsAt` changes, the epoch and group-test changes. They were written
together with their tests.

Decided by Bart and fixed afterwards (2026-11-13):

- **A Lua comparison metamethod could miss a line visit.** `LineVisits`
  judged a frame it re-entered by the static predecessor `pc - 1`, but a
  comparison metamethod returns into a branch that may jump. Bart chose
  an activation stack: `LineVisits` keeps the last pc of the 32 most
  recent activations (§5.2). Replaced on 2026-11-13 by the frame's own
  `visit_pc`, which a keyframe carries (§5.2 follow-up).
- **A native-bodied raise made no exception stop** (`xpcall(f, error)`,
  `coroutine.resume(coroutine.create(error), x)`, `coroutine.wrap(error)(x)`).
  Bart chose a boundary hook (§5.4, "Raises with no dispatch of their
  own"). A `__close` that is a native and raises while an error unwinds
  stops too.

Open (in TODO.md):

- **P6:** `capi.zig` treats `DebugTerminated` as fatal, and `runProtected`
  natives have no boundary raise hook.
- **Seen, not changed:** `repeat` stops on its `repeat` line every pass,
  because the loop marker instruction carries it.

Nothing found by either reviewer in: `protect_enter`/`protect_leave`
pairing, the resume-versus-wrap `raiseCaught` walk, frame stability across a
stop, ordinary array and hash paging, attach/detach, prologue ordering,
coroutine liveness while stepping, or tail calls. The snapshot-equivalence
tests do not force a collection.

Round 2, P4 code, 2026-11-13. Codex only: Antigravity's quota was
exhausted for the next five days, and Bart chose to go on with one
review. Codex reviewed `920b842..09237c3` and found eight issues; all
eight were confirmed against the code and fixed, each with a regression
test that fails without the fix where one could be written.

1. **A keyframe insert that failed freed its bytes twice** (`History.take`
   and `add` both cleaned up). Fixed: `add` owns them from the call on.
   Test: every failing allocation of three captures.
2. **A scratch chunk could be in the breakpoint table but not in the
   trip's roots** after an allocation failure, so the table kept pointing
   into a freed VM. Fixed: the root is tracked before the table takes it.
3. **The first breakpoint set while in history did not stop the replay**:
   with none at the restore, the scratch VM's root chunk was never
   indexed. Fixed (`Trip.indexed`). Test: back from the end, set a
   breakpoint, continue.
4. **`restart` then `terminate` while running left the restart
   unanswered and sent no `exited`/`terminated`.** Bart chose that the end
   wins: the restart fails with "the session ended before the restart".
   Test in `adapter_test.zig`.
5. **The log could outgrow the budget between keyframes.** Fixed by an
   early keyframe (§6.3 follow-up). Test: with no periodic keyframe due,
   the log's growth alone takes them.
6. **A cut log kept its allocated capacity, which the budget did not
   count.** Fixed (§6.3 follow-up); `effectlog.zig`'s test checks the
   capacity goes.
7. **A barrier's cut moved the log once per dropped keyframe**, O(K × L).
   Fixed: the keyframes go together and the log is cut once. The same
   holds for an oversize keyframe and for thinning.
8. **`verifyFrontier` skipped the raise and end hand-offs, and the "from
   the end after an uncaught error" test started at the exception stop.**
   Fixed: both hand-offs verify, the test now starts from the end, and the
   old plan is kept as its own test of reversing from the exception stop.

Nothing found by Codex in: restored-keyframe prologue accounting,
coroutine `visit_pc` capture and restore, scratch output suppression, the
replay's refusal at barriers, and restart's release, adopt and renew
lifetimes.

Round 3, the P6 plan (§9.4), 2026-11-13. Antigravity's quota was still
exhausted (about 116 hours left), and Bart chose one review plus a Sonnet
agent's. Codex found 13 issues. All were confirmed against the code, and
§9.4 takes each in:

1. **No path for the first client while the VM runs.** Taken: the first
   message is served at a poll, and a test pins it.
2. **Detaching from inside a check, a stop or a protected call.** Taken:
   detach is deferred to idle, and the session is inert until then.
3. **Frame depth does not find the outermost entry.** Taken: a box-level
   entry counter.
4. **A terminate at an exception stop is only a flag.** Taken: every
   entry checks it on the way out.
5. **The pump had no way to report a disconnect while running**, and
   `stdio.closeInput` did not wake a running program. Taken:
   `mh_debug_close`. The stdio bug was fixed at once (7747ca2, with
   `tests/dap/client_gone`).
6. **Handle lifetime and callback reentrancy.** Taken: `mh_vm_free`
   refuses while attached, and a `servicing` guard limits callbacks to
   `feed` and `close`.
7. **Feeding from another thread.** Taken: the queue's own lock and
   allocator, and session publication under that lock.
8. **The adapter took over the host's output writers.** Taken: a tee,
   and the writers are restored.
9. **Attach needs more than idle, running and stopped.** Taken: which
   requests are served in which context, and capabilities by mode.
10. **The boundary raise hook was left unassigned.** Taken into P6a.
11. **An unbounded queue, and a blocking feed that deadlocks.** Taken: a
    bounded queue, a non-blocking feed, and a budget line.
12. **Rust ownership.** Taken: `Debugger` borrows the `Vm`, and a `Send`
    feeder shares an `Arc`.
13. **Zed's request gates and schema.** Taken.

Bart then asked for a second review by a Sonnet agent, which found 10
more. All were confirmed against the code and taken in:

1. **Bytes of an old client could reach the next one**, and a half-open
   old client blocked new ones. Taken: `close` drops the connection's
   queue and frame state, and the TCP helper lets the newest client win.
2. **A browser's request could frame as DAP** on the TCP port. Taken:
   strict framing.
3. **End of input and `disconnect` terminate the program in today's
   adapter**, against the inert scheme; `serve` cannot be a poll, and
   there is no `attach` command. Taken: attach mode, `pollOnce`.
4. **Entries begun while a terminate is pending, the full list of success
   returns, the fatal carve-out, the new status, and the same depth-only
   flaw in `os.exit`.** Taken; the `os.exit` bug was fixed at once
   (ea38254, with a test that fails without it). Codex's finding 3 had
   proposed an entry counter; the idle test that fix uses is enough.
5. **`servicing` against the entry budget.** Taken: folded into the fatal
   check's one load.
6. **The doc 63 epoch rule.** Taken.
7. **Undefined pump results** (`poll` and `detach` on a busy VM, a second
   attach, a null `wait`, the TCP call order, a full queue under the TCP
   reader, Rust drop). Taken.
8. **Output stranded after the last instruction, and allocation from the
   VM's allocator.** Taken: flush at poll and at the entry's exit, and the
   backing allocator.
9. **A host in one long `mh_call` cannot be attached to.** Recorded as a
   limit of P6a (§9.4, §9.5).
10. **Smaller gaps** (detach at the end of the serving poll, inert `raise`
    and `barrier`, capabilities, `pause` at idle, `stopOnEntry` timing,
    §9.1 contradicting §9.4, Zed's failed connect, test gaps). Taken.
Round 4, the P6b and P6c plan (§9.6), 2026-11-14. Bart asked for Codex
and a separate Claude agent. Codex found 3 blockers, 11 majors and 2
minors. The Claude agent found 3 blockers, 7 majors and 8 minors, most of
them the same issues reached independently. Every finding was checked
against the code before it was taken, and §9.6 now has them.

**Codex:**

1. **No keyframe can be taken inside a host entry** (`callValue` and
   `runPushedFrame` raise `native_reentry_depth`, and
   `keyframeser.zig:539` refuses). Confirmed. Taken: the outermost entry
   becomes a boundary a keyframe can carry, with a descriptor and
   `resumeHostEntry`.
2. **A borrowed `&Vm` in the Rust trampoline is unsound.** Taken
   differently: the handle's raw pointer is swapped for the call, and
   values made during it carry a scratch epoch.
3. **`guestFault` turns `DebugRewind` into a fatal error.** Taken: the
   driver calls `hostops` directly, and rewind tests cover a metamethod
   and a nested call.
4. **Where records go for operations that run guest code.** Taken:
   begin/end pairs.
5. **Clearing the park per operation breaks root lifetimes**
   (`mh_collect`, `runImage`'s tick). Taken: `park_clear` belongs to the
   entry.
6. **Idle keyframes collide with one keyframe per step.** Taken:
   positions are `(step, cursor, phase)`.
7. **The task library's lazy load has no operation.** Taken: `task_lib`.
8. **A pure function can read box state a scratch box does not
   reproduce.** Taken: those reads come back empty or are refused.
9. **Pure enforcement was gated on recording.** Taken: it is always on.
10. **"No system groups" in the scratch box breaks `io`.** Taken: the
    mask is kept.
11. **The scratch binding's cleanup and name ownership.** Taken.
12. **The Rust crate leaks every VM that registered a function.**
    Confirmed (`lib.rs` ~1076): a pre-existing bug. Taken as P6b's first
    item, and noted in TODO.md.
13. **Registrations kept for the whole session escape the budget.**
    Taken: only pure ones are kept, until the trim passes their death.
14. **Object ids can wrap.** Confirmed (`gc.zig` ~296): a pre-existing
    bug. In TODO.md, waiting on Bart (§9.6).
15. **No failure contract.** Taken: statuses in every record, OOM as a
    barrier, and `host_return`'s precedence.
16. **Vague gates and budget.** Taken: a payload throughput budget
    separate from the per-operation one, named cut categories, and a
    destroy test that sweeps the Native first.

**The Claude agent:**

1. **No in-entry keyframes.** As Codex 1. Its additions are taken: the
   descriptor carries the callee and arguments, restore accepts a vararg
   entry's base, and resume never goes through `exec`.
2. **Step-keyed positions; two raises at one step; `drive` assumes a
   prologue.** Taken, as Codex 6, with the two-raises test.
3. **Barrier storm.** With history on by default and every existing host
   function unflagged, a host calling one 60 times a frame would take up
   to 60 heap-sized captures a frame. Taken: barriers are coalesced,
   barrier keyframes are rate-limited to one per `min_steps`, and a
   console line names each unflagged function.
4. **Begin/end pairs, and `Exit` in `host_return`.** Taken, as Codex 4
   and 15.
5. **Per-operation park clearing; `mh_global_get` parks.** Taken. The
   plan's change to make `mh_global_get` stop interning is dropped: it
   still parks, so it is logged either way.
6. **Registrations grow without bound, even without a session, and
   deferred destroys hold host resources.** Taken: registration ids are
   slot plus generation, and only pure registrations are deferred.
7. **The scratch binding:** its context leaks, `createBound` refuses
   host templates, and capture needs the registration id. Taken.
8. **Refusals the pure contract missed, the scratch box's `leave`, and a
   check for a function wrongly marked pure.** Taken: `mh_register_fn`,
   `mh_set_wait_fn` and `mh_debug_*` are refused, the scratch box gets
   its own `leave`, and a digest is recorded under `verifyFrontier`.
9. **Rust trampoline.**
   - Taken: the `Rc` leak, and no allocation per call.
   - Superseded by Codex 2's swap: building a `Vm` from the pointer, and
     a no-free `VmInner`.
   - Answered by the swap: a captured live `Vm` points at the scratch box
     for the call.
10. **The id index.**
    - Taken: seeding needs restore to return its map, the index must
      survive a collection without rebuilding (a sweep now removes ids),
      and wrapping (as Codex 14).
    - Rejected: encoding values by where they are rooted. The live VM
      would need a reverse lookup from value to ref slot on every
      operation, while an id costs it one header read. The index cost
      falls on scratch VMs only.

Minors:

- **Taken:**
  - the masked `checkFatal`;
  - the wait function as a barrier in P6b;
  - `startRecording`'s precondition, with a test of a program that ran
    before attach;
  - a stop inside a barrier's nested code;
  - the stale citation (§9.2's `keyframeser.zig:1213` means
    `restoreSnapshot`, ~1139, and `NativeRegistry`, ~733).
- **Recorded, not changed:**
  - per-frame `mh_eval` growth, which is doc 59 §3.2's design;
  - the cost of pure calls made again, now in `mahina.h`'s contract.
- **Taken by the rest of the plan:** the corpus gate needing in-entry
  keyframes, now that Codex 1 is taken.

Both reviewers found these sound:

- registration ids over names;
- the host roots in keyframes;
- walking the newest prefix of the sweep list;
- one shared log with absolute cursors;
- loaded-chunk restore;
- `callHostNative` as the single funnel of host calls;
- logging VM-level operations rather than C calls.
