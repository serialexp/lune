# 95 — Process jobs, pipelines, redirection, and async waiting — Design

Status: Phases 0–5b + post-implementation review fixes complete in shadow (`/home/bart/Projects/lune-shadow-jobs-v2`, rebased onto `main` `bbe4c83c` after docs 93 & 94)
Owner: Bart
Last updated: 2026-12-29

Extends `docs/design/75-process-spawn-and-shell.md` (`proc`) and
`docs/design/73-coroutines.md` §7 (`async`/`await`, `aio`). Coordinated with
`docs/design/94-bytes.md` (`bytes`) on the binary-data contract (§3.5).

Format and `EffectKind` numbers below are finalized on top of docs 93 & 94
(`bbe4c83c`): `EffectFile` v16, `EffectKind` `proc_spawn = 29`, `proc_kill = 30`,
`aio_poll = 31`, `ErrorClass` `too_many_open_files = 14`, `same_output_file = 15`,
and `SnapshotFile` v35.

## Implementation status

Tracking the gap between this design and what's on `master`. Tick items as they
land; move whole phases to Done once everything inside them is checked.
Implementation begins with the doc-94-independent phases (Phases 0–3) so work
does not block on doc 94; streaming reads and the switch to `bytes` land last
(Phases 4–5).

### Done

- [x] **Baseline (doc 75 + doc 73 §7).** `proc.run`, `proc.pipe`, single-stage
  `proc.spawn` with `job:wait()`/`job:poll()`/`job:kill()`, `stdin = { file = path }`,
  `Tail` ring buffer, process groups, and `aio` (`aio.sleep`, `aio.read`,
  `aio.write`, `aio.append`, `AsyncHost`, `aio_complete`/`aio_result` effects,
  `Vm.aio_ops` keyframes).
- [x] **Design review & decisions (2026-12-28).** Q1–Q4 decided (§11):
  `proc.spawn_pipe`, index-only `aio.any`, CLI Ctrl-C abort-after-cleanup on
  background jobs, and default `"capture"` on `proc.spawn`/`proc.spawn_pipe`
  (verified matching `agent-ui`'s `proc.spawn` in
  `crates/mahina-script/src/spec.rs`).
- [x] **Phase 0 — OS wait wrapper and drain fixes (`380c888e`).** Single platform
  wrapper (`src/proc_wait.zig`, Rule Z-2): Linux `std.os.linux.pidfd_open` +
  `epoll_wait` (natively tested), macOS/BSD `kqueue` (`EVFILT.PROC`/`NOTE.EXIT`,
  cross-compiled only, not executed on macOS/BSD), and a cross-compiled-only
  Windows IOCP + Job Object skeleton (`WindowsJob`, unwired: no overlapped pipe
  I/O, `watch_sigint` ignored, and `proc_host.supported` remains `false` on
  Windows); CLI-only self-pipe `SIGINT` (never installed by `libmahina`); zero
  5 ms `reap()` sleep; fair 256 KiB/fd drain loop; clean `RLIMIT_NOFILE`
  failure handling (§5, §6, §9).
- [x] **Phase 1 — File redirection (`62b57b0b`).** `stdout = { file = path,
  append = false }` and `stderr = { file = path, append = false }` on
  `proc.run`, `proc.pipe`, `proc.spawn`, and `proc.spawn_pipe`; direct kernel
  fd redirection; refuses two separate `{ file }` tables targeting the same
  file (points to `"merge"`) (§3.2).
- [x] **Phase 2 — Background pipelines (`85acbc31`).** `proc.spawn_pipe`
  multi-stage pipelines in background jobs with shared process group,
  `pipefail`/`SIGPIPE` semantics, and `r.stages` in the result table (§3.1).
- [x] **Phase 3 — Unified async jobs, `aio.any`, record/replay, embedders, and
  LSP (`5d882504`, GC-rooting fix `49158b22`).** Background jobs backed by
  `AioHost`'s single lazy multiplexer thread and `task.pending()` awaitables
  (`await job`, Lua `job:wait()`, O(1) `job:poll()`, index-only
  `aio.any(list [, timeout])` with timer cancellation and loser waiter cleanup);
  `drain()` keep-alive distinction; `proc.spawn` default `"capture"`;
  `EffectKind` `proc_spawn = 29`, `proc_kill = 30`, `aio_poll = 31` (EffectFile
  v16, SnapshotFile v35, `ErrorClass` `too_many_open_files = 14`,
  `same_output_file = 15`, renumbered after docs 93–94) with
  refundable log reservations; `Vm.aio_ops` job kinds; updated embedding docs
  (`include/mahina.h`, `embed/rust/mahina/`, doc 59), Rust/C tests (incl.
  signal-disposition & PID-isolation test), `docs/lua-stdlib-inventory.csv`,
  and comptime `src/lsp/stdlib_db.zig` (§2, §4, §7, §8, §9).
- [x] **Phase 4 — Streaming output (`b4e5022b`).** `stdout = "stream"` and
  `stderr = "stream"` on background jobs; `await job:read_stdout([n])`,
  `await job:read_stderr([n])`, `job:close_stdout()`, `job:close_stderr()`,
  pull-based kernel back-pressure, and per-chunk recording/replay with
  refundable reservations and mid-stream keyframe restore (§3.3, §6).
- [x] **Phase 5a — Tool migration, shadow gates & before/after timings (`9002ab82`..`a0102d40`).**
  Migrated `tools/lib/pool.mah` to async worker tasks awaiting `proc.spawn` /
  `proc.spawn_pipe` directly (zero `aio.sleep` polling), factored
  `tools/lib/digest.mah` (`pipe_sha256_spec` / `finish_pipe_sha256`), migrated
  `tools/hashgate.mah` truncated reruns to parallel `proc.spawn_pipe` via
  `pool.run`, updated DAP golden transcripts for +4 startup heap object IDs
  (`8d1e54b8`), fixed Windows `OVERLAPPED` cross-compile (`0a2c9241`), and
  replaced per-spawn `std.Io.Threaded` init/deinit with a single lazy
  `gpa`-backed `AioHost.proc_io` (`35db043c`, `a0102d40`).
  All gates green in `/home/bart/Projects/lune-shadow-jobs`: `just embed-test`
  (full `just test` + 53/53 Rust integration tests + doctest), `just hashgate`
  (234/234 digests × ReleaseFast & Debug), `zig build wasm`, `viz` Vitest
  (12 files / 136 tests), `just fuzz 0-49 --variants` (550 programs × 9 modes ×
  3 binaries, 0 diffs/hangs/errors), and cross-compiles `aarch64-macos` &
  `x86_64-windows` *(cross-compiled on Linux only, not executed on macOS/Windows)*.
  ReleaseFast before/after timings vs `2ad95842`: 16 MiB `pool.run` capture
  555.6 ms → 27.6 ms (**20.11×**), 100 MiB `stdout={file}` 41.5 ms (~2.4 GiB/s),
  100 MiB `proc.spawn_pipe` → `sha256sum` 55.5 ms (~1.8 GiB/s), 16 MiB
  `stdout="stream"` 15.9 ms, `hashgate --filter io_write` (3 × 100 MiB)
  3,514.1 ms → 141.2 ms (**24.88×**), full `hashgate` (234 runs)
  10,104 ms → 8,693 ms (**1.16×**), 64 × `/bin/true` (`jobs=16`)
  16.1 ms → 20.3 ms (min 18.6 ms; +4 ms total across 64 spawns from
  `pidfd_open`/`epoll_ctl`/cross-thread wakeup).

- [x] **Post-implementation review fixes (`1cfb8286`, `6e843f0a`, `e038ce2a`).**
  Addressed all findings from the doc 95 review (H1–H6, M1–M5, L1–L6, and test
  gaps):
  - **H1 + H2 + M5 + L3 (`1cfb8286`):** Unified ref-counted `SIGINT` hub
    (`proc_wait.SigIntHub`) shared by `repl.zig` and `AioHost`; dynamic
    `setWatchSigInt(hasUnsettledJobs)` disarmed before waking the VM on last
    job settlement; multiplexer stays alive after `SIGINT` and publishes
    `interrupted_pending` + torn-down job completions atomically under one lock;
    `mio.signalSafeThreaded` removes `SIGIO`/`SIGPIPE` handler clobbering in
    `proc.run`/`AioHost`; BSD `removeFd` passes a 2-slot receipt buffer to
    `kevent`; Rust embedder test checks `SIGINT`/`SIGCHLD`/`SIGPIPE`/`SIGIO`.
  - **H3 + H4 + H6 + M1 + M4 + L4 (`6e843f0a`):** Up-front Linux `pidfd_open`
    in `procSpawn` (`EMFILE`/`ENFILE` returns `.too_many_open_files` with zero
    zombies) and `failAddEntry` on any mux watch/map failure; leader stage 0
    held un-reaped until all pipes reach EOF and all stages exit (`alive=false`
    under mutex before final blocking reap), guaranteeing PGID non-recycling
    while `kill(-pgid)` or `teardownAll` can still run; blocking `waitpid(pid, 0)`
    after OS exit notifications (H6 macOS XNU, verified by reading and
    `aarch64-macos` cross-compile only); `driveBlocking` polls `WUNTRACED`
    under `watch_stop` even with a timeout and kills `-pgid` cleanly (M1);
    `waiter.wait` error marks `proc_dead` and tears down/settles all ops (M4);
    pre-allocated OOM-free completion nodes (`done_node`) and `encodeJobResult`
    `defer` fix (L4).
  - **H5 + M2 + M3 + L1 + L2 + L4 + L6 (`e038ce2a`):** Deterministic portable
    POSIX signal validation (`system.isValidSignalName`) before replay and
    `proc_tag_no_async_host` spawn recording/replay (H5); pre-spawn op
    registration and object allocation with `abortUnstarted` rollback (M2, L4);
    immutable private `meta_rec` in `Vm.aio_ops[id][3]` and protected
    metatable (`__metatable = "job"`) so mutating or wiping a job handle never
    corrupts settlement or host methods (M3); raw length + `rawget` in
    `aio.any` / `task.race` (L1); `defer`-patched `aio_poll` count on midway
    error/interrupt (L2); off-heap `EffectLog.aio_reserved` so `Vm.aio_ops`
    records stay 3-slot across off/record/replay (L6).

- [x] **Phase 5b — `bytes` convergence & rebase onto `main` (`bbe4c83c`).**
  Captured `stdout`/`stderr`/`stages[i].stderr` and streaming
  `read_stdout`/`read_stderr` chunks return `bytes` (via `io.byteArray`);
  `stdin` accepts `string | bytes | { file = path } | { inherit = true }`
  (copied eagerly at spawn) and rejects plain byte-array tables (§3.5);
  `tools/lib/pool.mah`, `tools/lib/digest.mah`, `tools/hashgate.mah`,
  `tools/test_hashgate.mah`, `tools/fuzz/runner.mah`, and `tools/test_fuzz_jit.mah`
  switched to `bytes` and `SNAPSHOT_VERSION = 35`; renumbered `EffectFile` v16,
  `SnapshotFile` v35, `EffectKind` 29–31, `ErrorClass` 14–15; regenerated
  `src/asm/offsets_x64.inc` for both safety modes and updated DAP golden
  transcripts.

### Outstanding
- [ ] **Windows process spawning.** `src/proc_wait.zig` currently holds only a
  cross-compiled IOCP + Job Object skeleton (`WindowsJob`); `proc_host.supported`
  remains `false` on Windows until spawning, overlapped pipe I/O, and
  `SetConsoleCtrlHandler` wiring are implemented and tested on a Windows runner.
- [ ] **Defer.** Interactive `stdin = "stream"` (`job:write_stdin`/`close_stdin`),
  PTY allocation, and `docs/design/75-process-spawn-and-shell.md` Phase 5 shell
  ergonomics.

---

## 1. Why this exists

Rewriting the repo's Python tools in mahina (`tools/lib/pool.mah`,
`tools/hashgate.mah`, `tools/fuzz/runner.mah`, `bench/run.mah`) exposed five
gaps in `proc` (recorded in `TODO.md`):

1. **No event-driven wait across multiple jobs.** `pool.mah` polls every active
   job in a loop and calls `await aio.sleep(0.002)`.
2. **64 KiB/call `job:poll()` throttle.** `src/proc_host.zig` `pump(false)`
   returns after a single 64 KiB `read(2)`. Under a 2 ms poll interval, a child
   producing 100 MiB (`bench/stdlib/io_write.lua`) is throttled to ~32 MiB/s
   (6.7 s in `pool.run` vs 0.51 s for six runs in `proc.pipe`).
3. **No background pipelines.** `proc.pipe` is synchronous only; `proc.spawn`
   accepts one stage. `hashgate.mah` has to re-run every truncated >1 MiB
   benchmark sequentially through `proc.pipe` into `sha256sum`.
4. **No output file redirection.** `stdin = { file = path }` exists, but
   `stdout`/`stderr` have no `{ file = path, append = ... }` form.
5. **No streaming reads.** Reading a child's output incrementally while it runs
   (e.g. feeding chunks straight into a streaming SHA-256 hasher) is impossible.

Along with these, `src/proc_host.zig` currently sleeps in two places where the
OS can wake us directly: a 5 ms `posix.poll(&.{}, 5)` loop in `reap()` when a
timeout is set after pipes close, and a 50 ms `Interrupt.check_ms` cap for
`SIGINT` polling.

## 2. One waiting mechanism, not two

**Settled: spawned jobs are awaitables in `aio`. There is no separate
`proc.wait_any`.**

Mahina already has `async function`, `await`, `src/stdlib/task.lua`, `aio`,
`AsyncHost`, deterministic completion logging (`aio_complete`/`aio_result`),
and keyframe persistence (`Vm.aio_ops`) from doc 73 §7. Adding a separate
`proc.wait_any` would create a second blocking event loop parallel to
`AioHost`, prevent waiting on a job alongside `aio.sleep` or `aio.read`, and
duplicate record/replay machinery.

With one mechanism:

- **`await job`** suspends the current task (or drives the scheduler at top
  level, doc 73 A2) until the job finishes, returning the result table (or
  raising the failure table when `check = true`).
- **`job:wait()`** is a compiled Lua method on the job metatable
  (`function(self) return await self end`), **not** a blocking Zig native:
  - Called inside an `async function` (directly, from a plain Lua helper
    function called by an `async function`, or inside `pcall(job.wait, job)`):
    `running() == current.co` holds across plain Lua frames and yieldable
    `pcall` continuations (doc 68), so it yields **only** that task and never
    stops the scheduler; sibling tasks keep running.
  - Called outside a task's own coroutine (top-level script, or inside a user
    `coroutine.create` coroutine nested under an async task): drives
    `task.lua`'s scheduler loop (`runReady()` / `host_wait()`) until `job`
    settles — identical to `await job` (doc 73 §7.2 A2).
- **`job:poll()`** is a non-blocking check: it drains any already-settled
  completions from `AioHost` (`tryNext`, O(1), no syscalls) and returns the
  result table (or raises if `check = true`) if `job` has settled, else `nil`.
  It no longer drives pipe I/O.
- **`await aio.any(list [, timeout])`** is the single race primitive for
  waiting on whichever of several awaitables (`proc.spawn`/`proc.spawn_pipe`
  jobs, `aio.read`, `aio.sleep`, `job:read_stdout()`, or `async function`
  tasks) settles first, with an optional `timeout` in seconds (`false`/`nil` =
  no limit):
  - **Return value (Q2, decided):** returns **only the 1-based index `i`** into
    `list` of the first settled awaitable, or **`nil`** if `timeout` expires
    first. The caller then runs `await list[i]`, which returns immediately with
    all result values or raises the error exactly as `await` always does.
    Nothing is lost and no new result shape is needed.
  - **Already-settled tie-break:** if one or more entries in `list` are already
    settled when `aio.any` is called, returns the lowest-index settled entry
    immediately without blocking and **without starting a timeout timer**.
  - **Non-destructive on losers:** unsettled entries in `list` are not
    cancelled; the caller may race the remaining entries again or call
    `job:kill()`.
  - **Empty list:** passing `{}` with no timeout raises an error; passing `{}`
    with `timeout` sleeps for `timeout` and returns `nil`.

### `aio.any` cleanup invariants (required tests)

`aio.any` must leave **zero** stale state behind once it settles:

1. **Timeout cancellation (live and replay):** when `aio.any(list, timeout)` is
   won by an entry in `list` before `timeout` fires (e.g. 1 ms into a 10 s
   timeout), the internal timer is **cancelled immediately**:
   - Live (`off`/`record`): `AsyncHost.cancel(timer_op_id)` removes the timer
     from `AioHost.timers` and marks it cancelled so any already-queued
     completion packet for that `OpId` is dropped before `next()` can return
     it; `Vm.aio_ops[timer_op_id]` is cleared, `aio_inflight` and
     `task.lua`'s `keep_alive_inflight` are decremented immediately, so the
     script does **not** stay alive for the remaining 10 s.
   - Replay: `aio.any` never logs a separate cancellation effect because the
     cancelled timer never produces an `aio_complete` record in the log; on
     replay, when the winner's `aio_complete` settles the race, `aio.any`
     clears `Vm.aio_ops[timer_op_id]` and decrements `aio_inflight` /
     `keep_alive_inflight` identically, leaving zero dangling ops.
2. **Loser waiter removal:** `aio.any` attaches an internal race waiter to each
   unsettled entry in `list` and **removes that waiter entry from every loser's
   `waiters` list** the moment the race resolves (winner or timeout). Racing
   the same long-running job in a loop keeps its `waiters` list bounded at
   O(1) (0 after each `aio.any` returns).
3. **Unobserved failing losers:** `aio.any` does **not** mark any entry in
   `list` as observed (only `await list[i]` observes it). If a losing `async
   function` task later fails and nobody ever awaits it, it is reported as an
   unobserved task error when the scheduler goes idle, exactly as today (doc 73
   §7). (A losing `proc.spawn` job follows the job rule below: its failure
   raises only if observed.)

All three are tested: (1) and (2) by **countable proxies** (Rule #22: active
timer / `aio_inflight` count == 0 after early win, and loser `waiters` length
== 0 after repeated loop races, never wall-clock assertions), and (3) by
verifying the unobserved task error is raised at idle.

### `job` handle and `task.lua` integration

A job handle stays a normal Lua table (`id`, `pid`, `pids` for pipelines,
`program`/`programs`, `check`, `timeout`, and methods via metatable) carrying
a private `[TASK]` entry pointing to its `task.pending(false)` table
(unreachable by string keys, no field-name collision). `task.lua`'s `wait(x)`
unwraps `rawget(x, TASK) or x`, so `await job` works directly on the handle.

**VM drain vs lingering jobs (doc 75 REQ-50.1).** `task.lua`'s
`pending(keep_alive)` distinguishes keep-alive operations (`aio.sleep`,
`aio.read`, `aio.write`, `mh_pending_new`, active `job:read_stdout`/`read_stderr`:
`keep_alive = true`) from background jobs (`proc.spawn`, `proc.spawn_pipe`:
`keep_alive = false`). `tick()` / `drain()` keeps waiting while
`keep_alive_inflight > 0` OR any coroutine task is suspended on a `waiters`
list:

- If any `async` task is awaiting a job, `drain()` waits for it.
- If the main chunk spawns a background daemon and returns without anyone
  awaiting it, `drain()` finishes immediately and VM close kills the daemon's
  process group (§8), preserving doc 75 REQ-50.1.
- A background job that fails before anyone awaits it is **not** added to
  `task.lua`'s `unobserved` error list; its failure raises only if observed via
  `await job`, `job:wait()`, or `job:poll()`.

### Rewriting `tools/lib/pool.mah` without a sleep loop

With awaitable jobs, a bounded worker pool needs neither `job:poll()` nor
`aio.sleep()` — and does not even need `aio.any`. `max_jobs` async workers pull
from the shared work index and `await` each job directly. `pcall` inside an
`async function` yields cleanly through doc 68 continuation frames (verified on
the current binary: sibling tasks run concurrently while a task awaits inside
`pcall`), and `pool.run` stays callable from synchronous callers because
top-level `await` runs the scheduler:

```lua
function M.run(tasks, opts)
    opts = opts or {}
    local max_jobs = math.max(1, opts.jobs or 4)
    local on_done = opts.on_done

    local parallel_idx, exclusive_idx = {}, {}
    for i = 1, #tasks do
        if tasks[i].exclusive then
            exclusive_idx[#exclusive_idx + 1] = i
        else
            parallel_idx[#parallel_idx + 1] = i
        end
    end

    local results = {}
    local next_pos = 1

    local async function worker()
        while next_pos <= #parallel_idx do
            local idx = parallel_idx[next_pos]
            next_pos = next_pos + 1
            local task = tasks[idx]
            local req = normalize_spec(task.spec)
            local spawn_fn = type(req[1]) == "table" and proc.spawn_pipe or proc.spawn
            local t0 = os.nsclock()
            local ok, job_or_err = pcall(spawn_fn, req)
            local res
            if not ok then
                res = make_result(nil, job_or_err, os.nsclock() - t0)
            else
                local wok, raw = pcall(job_or_err.wait, job_or_err)
                local elapsed = os.nsclock() - t0
                if wok then
                    res = make_result(raw, nil, elapsed)
                else
                    res = make_result(nil, raw, elapsed)
                end
            end
            results[idx] = res
            if on_done then
                on_done(idx, task, res)
            end
        end
    end

    local workers = {}
    local n = math.min(max_jobs, #parallel_idx)
    for i = 1, n do
        workers[i] = worker()
    end
    for i = 1, n do
        await workers[i]
    end

    for _, idx in ipairs(exclusive_idx) do
        local task = tasks[idx]
        local res = M.run_one(task.spec)
        results[idx] = res
        if on_done then
            on_done(idx, task, res)
        end
    end

    return results
end
```

A caller that wants a first-of-N race with a deadline uses `aio.any`:

```lua
local jobs = { proc.spawn(cmd_a), proc.spawn(cmd_b) }
local winner = await aio.any(jobs, 10.0)
for i, j in ipairs(jobs) do
    if i ~= winner then j:kill("TERM") end
end
local res = winner and await jobs[winner] or nil
```

Every example in this document will be executed in the test suite once
implemented.

---

## 3. Process API additions

### 3.1 Background jobs and pipelines (`proc.spawn`, `proc.spawn_pipe`)

- **`proc.spawn(argv_and_options)`** (single stage) and
  **`proc.spawn_pipe(stages_and_options)`** (pipeline, Q1 decided): mirror
  `proc.run` and `proc.pipe`, keeping single-stage (`r.stderr`) vs pipeline
  (`r.stages`) result shapes visually explicit and catching `{ { "ls" } }`
  typos at the call site.
- **Default `stdout`/`stderr` (Q4, decided):** `"capture"` on both `proc.spawn`
  and `proc.spawn_pipe`, matching `proc.run`, `proc.pipe`, `pool.mah`, and
  `agent-ui`'s `proc.spawn` (`crates/mahina-script/src/spec.rs:274-292`).
  Because the multiplexer thread drains captured pipes continuously (§4),
  background jobs cannot stall on a full pipe even if the caller does not poll,
  and bare `proc.spawn({ "cmd" })` is recordable out of the box.
- **Pipeline semantics:** `proc_host.start` already supports 1..64 stages in a
  single process group (`pgid = pids[0]`), connected by `CLOEXEC` pipes.
  `job.pid` is stage 1's PID (= PGID); `job.pids` is the array of stage PIDs
  on `proc.spawn_pipe`. On start failure of stage `k`, stages `0..k-1` are
  `SIGKILL`ed and reaped before raising `cannot run '<prog>': <class>`.
  Completion matches `proc.pipe`: `pipefail` semantics, `SIGPIPE` on non-final
  stages is not a failure, and `r.stages[i]` holds each stage's
  `code`/`signal`/`ok`/`stderr`.
- **Grandchild holding a captured pipe (`sh -c "sleep 1000 & echo hi"`):**
  Today `proc.run` (`src/proc_host.zig:476-501`) waits for every captured pipe
  to reach EOF before finishing, unless `timeout` fires (`SIGTERM` to `-pgid`
  → 500 ms `term_grace_ns` → `SIGKILL` to `-pgid` → 1000 ms `drain_grace_ns`
  before closing pipes still held by a descendant that left the process group).
  `await job` / `job:wait()` does the **exact same thing**: a job settles only
  when **both** all stages are reaped **and** all `"capture"` pipes have
  reached EOF (or `drain_grace_ns` after a timeout `SIGKILL`). With no timeout,
  a grandchild holding the pipe keeps the captured stream open until it closes
  it; with `timeout`, killing `-pgid` kills the grandchild and closes the pipe.

### 3.2 Output and input file redirection

Matching `agent-ui`'s `proc` option names verbatim:

- **`stdin`**: `string` | `bytes` | `{ file = path }` | `{ inherit = true }` |
  `nil` (empty closed stdin).
- **`stdout`**: `"capture"` | `"null"` | `"inherit"` | `"stream"` (spawn only)
  | `{ file = path, append = false }`.
- **`stderr`**: `"capture"` | `"null"` | `"inherit"` | `"merge"` | `"stream"`
  (spawn only, single-stage) | `{ file = path, append = false }`.

Rules for `{ file = path, append = bool }`:

- `file` is a required non-empty string with no NUL bytes. `append` is an
  optional boolean (default `false`). Unknown keys raise an option error.
- **Same-file refusal:** passing `{ file = ... }` to **both** `stdout` and
  `stderr` targeting the same file would overwrite offsets. Refuse it with an
  error pointing to `"merge"` (`stdout and stderr cannot redirect to the same
  file; use stderr = "merge" instead`), checked both by path equality before
  opening (works in replay too) and by `(dev, ino)` (`fstat` on POSIX, file
  index on Windows) after opening on live hosts to catch symlinks and relative
  aliases, closing and failing before spawning any child.
- **Path resolution:** relative `stdout.file` and `stderr.file` resolve
  against the **parent's** working directory, never against `cwd` — identical
  to `stdin.file` (doc 75 §3.1).
- **Open flags:** `append = false` opens write-only, create, truncate
  (`O_WRONLY | O_CREAT | O_TRUNC`, mode `0o666` masked by umask); `append = true`
  opens write-only, create, append (`O_WRONLY | O_CREAT | O_APPEND`). Always
  opened `CLOEXEC` in the parent, `dup2`'d onto fd 1/2 in the child, and closed
  in the parent immediately after spawn.
- **Zero copy:** bytes flow straight from the child to the kernel file
  descriptor; `max_bytes` does not apply and `r.stdout` / `r.stderr` is `nil`.
- **Pipelines:** `stdout = { file = path }` redirects the last stage's stdout.
  `stderr = { file = path }` opens the file **once** (using `O_TRUNC | O_APPEND`
  when `append = false` so it truncates once and concurrent stage writes append
  atomically) and shares that open file description across all stages.
  Combining `stdout = { file = p }` with `stderr = "merge"` shares the same fd.
- **Errors:** a file that cannot be opened fails before spawning any child,
  raising `cannot run '<prog>': <class>` just like `stdin.file`.

### 3.3 Streaming reads while a job runs

`stdout = "stream"` and `stderr = "stream"` are valid on `proc.spawn` (and
`stdout = "stream"` on `proc.spawn_pipe`; `stderr = "stream"` on multi-stage
pipelines is an option error because interleaving loses stage identity — use
`stderr = "merge"` with `stdout = "stream"` or per-stage capture). They are
rejected on blocking `proc.run` and `proc.pipe`.

Methods on a job handle:

- **`await job:read_stdout([n])`** / **`await job:read_stderr([n])`**:
  - Returns an awaitable (`task.pending(true)` op registered in `Vm.aio_ops`).
  - Resolves to a non-empty `bytes` chunk of at most `n` bytes (default 64 KiB;
    `n` must be an integer `>= 1`, else argument error) or `nil` at EOF.
  - Raises if the stream was not opened in `"stream"` mode, or if another read
    on the same stream is already in flight (single reader per stream).
  - Once EOF is reached (or after `close_*`), subsequent reads return `nil`
    immediately without blocking.
- **`job:close_stdout()`** / **`job:close_stderr()`**:
  - Closes the parent's read end of the stream pipe immediately (delivering
    `SIGPIPE`/`EPIPE` to a child still writing, like `head`), and settles any
    in-flight read on that stream with `nil`. Idempotent; raises if not in
    `"stream"` mode.

**Lifecycle with `await job`:** `await job` settles once all stages are reaped
and all `"capture"` streams reach EOF (matching `proc.run` above). Open
`"stream"` fds stay alive on the host's `JobBox` until EOF, `close_*()`, or VM
close, so both sequential (`read` loop then `await job`, or `await job` then
drain remaining buffered pipe bytes) and concurrent (reader task alongside
`await job`) patterns work without losing buffered bytes. Calling `await job`
with no reader while a child fills its `"stream"` pipe deadlocks the child
until `timeout` expires; `"capture"` is the deadlock-free mode when output is
not read concurrently.

### 3.4 `job:kill([signal])`

Unchanged surface (`"TERM"` default; `"INT"`, `"SIGKILL"`, etc. — signals
`-pgid` on POSIX, `TerminateJobObject` on Windows once wired). Non-leader
stages (`idx > 0`) are reaped immediately on OS exit notification, while the
process-group leader (`pids[0] == pgid`) is held un-reaped until all captured
pipes reach EOF and all stages have exited, then `alive` is cleared under the
multiplexer lock before the final blocking reap. That keeps `pgid` pinned so
`job:kill()` and `teardownAll()` can signal surviving descendants even after
the leader exits, and never signals a recycled PID.

### 3.5 Shared byte buffer contract (with `docs/design/94-bytes.md`)

Agreed verbatim with `docs/design/94-bytes.md` (updated for mutable `bytes`,
no `b:bytes()`, and `bytes` refused as table keys):

1. **Captured streams (`r.stdout`, `r.stderr`, `r.stages[i].stderr`)** from
   `proc.run`, `proc.pipe`, and finished background jobs (`await job` /
   `job:wait()` / `job:poll()`): return **`bytes`** (`type(x) == "bytes"`), or
   `nil` when the stream was not captured (`"null"`, `"inherit"`, `"merge"` on
   `stderr`, `"stream"`, or `{ file = path }`).
2. **Streaming reads** (`stdout = "stream"` / `stderr = "stream"`, read via
   `await job:read_stdout([n])` / `await job:read_stderr([n])`): each awaited
   read returns a non-empty **`bytes`** chunk (up to `n` bytes when positive
   integer `n` is given, default read quantum 64 KiB) or **`nil`** at EOF
   (`n < 1` raises an argument error so a chunk is never empty and `nil`
   unambiguously means EOF).
3. **Input (`stdin`)**: accepts **`string`** (its UTF-8 bytes), **`bytes`**
   (copied into `JobBox` at the call because `bytes` is mutable, so later guest
   mutations cannot race with or alter what the child reads),
   `{ file = path }`, or `{ inherit = true }` (omitted/`nil` = empty closed
   stdin). Plain byte-array tables are no longer accepted (Rule #8). Deferred
   interactive `stdin = "stream"` / `job:write_stdin` will accept `string` or
   `bytes` identically when added.
4. **Effect-log wire**: returning `bytes` instead of a byte-array table does
   not change `proc_run`'s wire format (`proc_run` already carries raw
   length-prefixed bytes).

---

## 4. Multiplexer architecture (`AioHost` + `proc_wait.zig`)

One event loop owns all background processes, avoiding both a second waiting
mechanism and thread-per-job overhead:

- **One lazy multiplexer thread inside `AioHost`** (spawned on the first
  background job, joined on `AioHost.deinit()`). Scripts that never call
  `proc.spawn`/`proc.spawn_pipe` pay zero threads.
- **Ownership:** the multiplexer thread exclusively owns every live `JobBox`
  (fds, `Tail` capture rings, stdin buffers, active stream read buffers, and
  per-job timeout / kill-grace / drain-grace deadlines). No lock is held during
  OS waits or pipe I/O.
- **VM ↔ multiplexer seam:**
  - VM → multiplexer: short-locked command queue (`add_job`, `kill_job`,
    `read_stream`, `close_stream`, `cancel_timer`, `shutdown`) + OS wakeup
    signal (`eventfd` / `EVFILT.USER` / IOCP post) so the multiplexer wakes
    immediately.
  - Multiplexer → VM: pushes settled job completions and stream-read chunks
    onto the existing `AioHost.done` queue and signals `AioHost.finished` — the
    exact same path file workers already use.
- **Why a dedicated multiplexer thread instead of pumping inside `AioHost.next()`:**
  1. `"capture"` pipes drain continuously even while Lua runs CPU-heavy work
     between `await`s, so a noisy child never stalls on a full 64 KiB pipe.
  2. Job `timeout` deadlines fire on time even while the VM is busy or awaiting
     a different job.
  3. Exited children are reaped immediately on OS notification (zero zombies).
  4. `job:poll()` (`AsyncHost.tryNext()`) is O(1) — pop from `AioHost.done`
     under the mutex, zero syscalls, zero 64 KiB/call throttle.
- **Synchronous `proc.run` / `proc.pipe`** reuse the exact same `proc_wait.zig`
  platform wrapper on the calling thread (no background thread needed for a
  single blocking call), inheriting zero 5 ms `reap()` sleeps and CLI-only
  self-pipe `SIGINT` wakeup automatically.

---

## 5. OS-native waiting without sleep loops (Rule Z-2)

All OS wait primitives live in one wrapper module (`src/proc_wait.zig`),
keeping `src/proc_host.zig` and `src/aio_host.zig` free of per-OS syscalls.
Every platform waits only on our own spawned PIDs/handles (never `waitpid(-1)`),
and installs **no** `SIGCHLD` handler anywhere:

| Platform | Pipe I/O | Process exit | Wakeup / CLI Ctrl-C | Process group |
|---|---|---|---|---|
| **Linux** | `epoll_wait` (`EPOLLIN`/`EPOLLOUT`) | `std.os.linux.pidfd_open(pid, 0)` (syscall 434) opened at spawn and watched in `epoll` (`EPOLLIN`), then blocking `waitpid(pid, 0)` | `eventfd` for VM commands; CLI-only non-blocking self-pipe written in `SIGINT` handler | `pgid = pids[0]`, `kill(-pgid, sig)` |
| **macOS / BSD** | `std.c.kqueue()` + `std.posix.system.kevent` (`EVFILT.READ` / `EVFILT.WRITE`) | `EVFILT.PROC` with `NOTE.EXIT \| EV_ONESHOT` per stage PID (`ESRCH` at register → blocking `waitpid(pid, 0)`) | `EVFILT.USER` for VM commands; CLI-only non-blocking self-pipe for `SIGINT` | `pgid = pids[0]`, `kill(-pgid, sig)` |
| **Windows** *(skeleton only; `proc_host.supported = false`)* | Target design: overlapped pipes on an IOCP (`CreateIoCompletionPort` / `GetQueuedCompletionStatus`, not yet wired) | `RegisterWaitForSingleObject` posting to IOCP (`proc_wait.zig` skeleton, unwired) | `PostQueuedCompletionStatus` wakeup (`watch_sigint` / `SetConsoleCtrlHandler` not yet wired) | Per-job Windows Job Object (`WindowsJob` skeleton in `proc_wait.zig`, unwired) |

Notes verified against pinned Zig 0.17.0 stdlib (Rule Z-1):

- **No pre-5.3 Linux fallback:** `lib/std/Target.zig:456` sets Zig 0.17.0's
  minimum Linux kernel version to **5.10.0** (`pidfd_open` arrived in 5.3). We
  call `std.os.linux.pidfd_open(pid, 0)` (`lib/std/os/linux.zig:3305`) directly
  with no untestable fallback and no `SIGCHLD` handler.
- **macOS/BSD:** `std.c.kqueue()`, `std.posix.system.kevent`,
  `std.c.EVFILT.PROC`, and `std.c.NOTE.EXIT` are in `lib/std/c.zig`.
- **Windows:** `std.process.Child.id` is `std.os.windows.HANDLE`
  (`lib/std/process/Child.zig:14`); Windows Job Object and IOCP `kernel32`
  externs not declared in `std.os.windows.kernel32` live exclusively in
  `src/proc_wait.zig`'s Windows branch.

**Platform status and testing:**

- **Today on `main`:** POSIX (Linux + macOS) works via `poll` + `wait4` with
  the 5 ms `reap()` sleep and 50 ms `Interrupt.check_ms`; Windows is disabled
  (`proc_host.supported = false`).
- **After doc 95:** Linux runs the full test, `RLIMIT_NOFILE`, stress, and
  fuzz suites natively. macOS (`aarch64-macos`) is implemented and
  **cross-compiled** from Linux (`zig build -Dtarget=aarch64-macos`), and
  remains **unexecuted on macOS** until run on a macOS runner. On Windows
  (`x86_64-windows`), `proc_host.supported` remains `false`; `src/proc_wait.zig`
  holds only a cross-compiled IOCP + Job Object skeleton with overlapped pipe
  I/O and `watch_sigint` not yet wired, and remains **unexecuted on Windows**.

**Zero sleep loops:**

- The 5 ms `posix.poll(&.{}, 5)` loop in `proc_host.zig:692` (`reap()`) is
  deleted: the wrapper blocks in `epoll_wait`/`kevent`/IOCP until either a
  `pidfd`/`EVFILT.PROC`/process handle signals exit or the exact deadline
  expires.
- The 50 ms `Interrupt.check_ms` polling cap (`proc_host.zig:270`) is deleted:
  in the CLI, the async-signal-safe `SIGINT` handler writes 1 byte to a
  non-blocking self-pipe watched by the multiplexer, waking it in microseconds
  while idle waits sleep for the full exact timeout.

---

## 6. Fairness, back pressure, FD exhaustion, and memory limits

### Drain loop and fairness across many noisy jobs

The current 64 KiB/call throttle (`proc_host.zig:582`: `if (!block) return;`)
is replaced with a bounded non-blocking drain loop in the multiplexer:

- Each ready pipe fd is drained (or fed, for `stdin`) in a loop of 64 KiB
  reads/writes until `EAGAIN`, `EOF`, or a **256 KiB per-fd byte quantum** per
  multiplexer turn.
- A round-robin starting cursor across active jobs prevents a single flooder
  (`yes`) from starving a quiet job's exit notification or another job's stdin.
- For a single job printing 100 MiB, 400 loop turns complete in ~30–60 ms
  instead of 6.7 s.

### FD exhaustion (`RLIMIT_NOFILE`)

If opening pipes, redirected files, `pidfd_open`, or spawning hits `EMFILE` /
`ENFILE`, `proc_host.start` closes every descriptor opened for the failing
call, `SIGKILL`s and reaps any earlier stages of that call, **leaves all
already-running jobs untouched**, and returns a clean start failure
(`cannot run '<prog>': too many open files`, `ErrorClass.too_many_open_files`).
Tested explicitly under a lowered `RLIMIT_NOFILE` proving the failing spawn
errors cleanly while already-running jobs finish and settle normally.

### Memory limits and behavior past `max_bytes`

| Output mode | Back pressure | Peak host memory / stream | Behavior past `max_bytes` |
|---|---|---|---|
| `"capture"` | None (eagerly drained so child never blocks on a full pipe) | `min(produced, max_bytes)` (default 64 KiB; lazy growth, 0 B if silent) | `Tail` ring buffer overwrites earliest bytes in place; `truncated = true`; zero further allocations |
| `"stream"` | Kernel pipe back-pressure: fd is watched for `POLLIN` **only** while a `read_stdout`/`read_stderr` is pending; slow consumer pauses child in `write(2)` | 1 chunk (`min(n, 64 KiB)`, adopted via `Bytes.fromOwned`) | `max_bytes` does not apply to streamed pipes (still applies to the sibling stream if captured) |
| `{ file = path }` | Direct kernel file write | 0 B | `max_bytes` does not apply |
| `"null"` | Direct `/dev/null` | 0 B | `max_bytes` does not apply |

`stdin` bytes passed to `proc.spawn`/`proc.spawn_pipe` are copied once into the
`JobBox` at spawn and freed as soon as the write end closes (EOF or `EPIPE`).

---

## 7. Determinism, record/replay, and keyframes

Background jobs become **first-class recordable and replayable operations**,
using the same model as `aio` (doc 73 §7.6) and `proc.run` (doc 75 §5).

### Recordability rule

Checked at `proc.spawn`/`proc.spawn_pipe` before anything runs (doc 75 §5.1):

- **Recordable:** `"capture"`, `"null"`, `"merge"`, `"stream"`,
  `{ file = path, append = ... }`, and `stdin` of empty, `string`, `bytes`, or
  `{ file = path }`.
- **Non-recordable (fatal in `record`/`replay`, or history barrier in debug
  sessions):** `"inherit"` on any stream (`stdin = { inherit = true }`,
  `stdout = "inherit"`, `stderr = "inherit"`).

### Effect log (`effect_format_version` 15 → 16)

Adds three `EffectKind` values (`29`–`31`, after doc 93's `24`–`28`) and reuses
existing `aio_complete` (17) and `aio_result` (18):

- **`proc_spawn` (29)** (`bytes`): logged at `proc.spawn`/`proc.spawn_pipe`.
  On success, encodes `tag = 0`, stage count `n`, and the `n` real OS PIDs
  (`i32` LE each) so `job.pid`/`job.pids` replay byte-identically without
  spawning. On start failure, encodes `tag = 1`, `stage`, `ErrorClass`.
- **Job completion:** reuses `aio_complete` (17, deterministic `OpId` from
  `Vm.aio_next_id`) followed by `aio_result` (18, `bytes` payload using
  `proc_run`'s exact binary encoding). In `replay`, `AioHost.start` is never
  called; `stdaio.wait` reads `(aio_complete, aio_result)` from the log and
  settles that exact job, reproducing exact completion order, `aio.any`
  winners, and task wakeups.
- **Streaming reads:** each `job:read_stdout`/`read_stderr` allocates an `OpId`
  from `Vm.aio_next_id` and logs `aio_complete` (17) + `aio_result` (18):
  `bytes` for a chunk, `nil` for EOF, or `ErrorClass` on I/O failure.
- **`proc_kill` (30)** (`bool`): logged at `job:kill(sig)` (`true` = signal
  sent, `false` = already finished). Replay returns the logged boolean without
  signaling anything.
- **`aio_poll` (31)** (`int`): logged at `job:poll()`. Records the count `k` of
  ready completions drained non-blockingly by `tryNext()`, followed immediately
  in the log by those `k` `(aio_complete, aio_result)` pairs. Replay reads `k`
  and settles exactly `k` completions before checking the job's state.
- **`job:close_stdout()` / `job:close_stderr()`:** logs no effect; closes the
  stream state locally (settling any in-flight read on that stream with `nil`
  and dropping any late host packet for that `OpId`), while the child's
  resulting exit status replays from its logged job completion.

**File redirection in record/replay:** in `record`, the host opens and writes
`stdout.file`/`stderr.file` (and reads `stdin.file`), logging only start
failure or the child's exit status (`stdout_captured = false`). In `replay`,
**no file is opened, created, truncated, or read, and no process is spawned**;
a later `io`/`aio` read of that file replays from its own logged file effect.

**Refundable log budget reservation:**

- Track `Vm.effect_log_reserved: usize` for in-flight background jobs.
- At `proc.spawn`/`proc.spawn_pipe` in `record` mode, compute worst-case
  `need = recordOverhead(n) + captured_streams * max_bytes`. If
  `vm.effect_log.encoded +| vm.effect_log_reserved +| need > vm.effect_log_limit`,
  fail **before starting any child** with an error naming the limit and the
  option that raises it (`--effect-log-limit`). Otherwise add `need` to
  `vm.effect_log_reserved`.
- **Refund at settlement:** when the job settles and its actual encoded
  `aio_result` bytes are appended to `vm.effect_log`, subtract `need` from
  `vm.effect_log_reserved` (and subtract immediately on start failure). Unused
  worst-case headroom returns to the budget at once, so running dozens of
  small-output jobs in a pool fits comfortably within the default 1 MiB limit
  while still guaranteeing a started child can never be refused after finishing.
- For `"stream"` reads, each `read_stdout([n])`/`read_stderr([n])` reserves
  `min(n, 64 KiB)` before reading and refunds unused bytes on settlement.

### Keyframes (`snapshot_format_version` 34 → 35)

No new top-level keyframe fields are needed:

- Every in-flight job and stream read lives in `Vm.aio_ops` (serialized since
  format v18), with extended `aio.Kind` discriminants (`.proc_job`,
  `.proc_read_out`, `.proc_read_err`).
- Job handles are plain Lua tables (`HeapTable`) referencing their `pending`
  task; no new GC heap type is introduced for jobs.
- Restoring a keyframe with jobs in flight follows doc 73 §7.6
  (`Vm.aio_restored`): restore succeeds, **replay** settles restored jobs and
  stream reads from the effect log with zero OS processes started, and **live**
  continuation refuses any wait/poll/kill/read on a restored job (`the job is
  gone: the host does not know it (a restored VM cannot follow one)` / `aio: an
  operation in flight at the keyframe cannot continue live`).

---

## 8. Ctrl-C, process groups, timeouts, zombies, and VM close

- **Process groups:** every spawned job (1..64 stages) runs in its own process
  group (`pgid = pids[0]` on POSIX; its own Windows Job Object with
  `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`). Background `proc.spawn`/`proc.spawn_pipe`
  jobs **never** call `tcsetpgrp` / steal the controlling terminal (only
  synchronous CLI `proc.run`/`proc.pipe` with `stdin = { inherit = true }` do).
- **Timeouts:** each job's `timeout` is stored as an exact monotonic deadline
  in the multiplexer's timer heap. At expiry, the multiplexer sends `SIGTERM`
  to `-pgid` (Windows: `TerminateJobObject`), sets `timed_out = true`, and
  schedules a non-blocking `term_grace_ns` (500 ms, matching `proc.run`)
  escalation deadline in the same heap; any stage still alive receives `SIGKILL`
  (followed by `drain_grace_ns` if a `setsid` descendant holds a captured pipe).
  Other jobs run unaffected during the grace window.
- **Zombies:** every stage PID is reaped with `waitpid(pid, WNOHANG)` as soon
  as `pidfd`/`EVFILT.PROC` reports exit — even if Lua has not yet awaited the
  job — so zero zombie entries accumulate and `job:kill()` never touches a
  recycled PID.
- **Ctrl-C (`SIGINT`) in the CLI (Q3, decided = a):**
  - Synchronous `proc.run`/`proc.pipe`: keeps doc 75 Q12 (forward `SIGINT` to
    the foreground job's group and keep waiting).
  - Background `proc.spawn`/`proc.spawn_pipe` jobs: when Ctrl-C arrives while
    background jobs are active, forward `SIGINT` to every active background
    job's process group, wait up to a single shared 200 ms grace window,
    `SIGKILL` any survivors, reap all, and terminate the VM with interrupt
    status (130 on POSIX). Scripts like `pool.mah` stop immediately instead of
    launching further waves, and zero orphan process groups survive.
- **Closing a VM with jobs still running:** `AioHost.deinit()` sends `SIGTERM`
  to every live job's process group in one batch, waits up to a **single
  shared** 200 ms grace deadline in parallel (≤200 ms total for 64 lingering
  jobs, rather than 64 × 200 ms = 12.8 s sequentially), sends `SIGKILL` to any
  survivors, reaps every stage PID, and joins the multiplexer thread. Zero
  zombies, zero orphan descendants.

---

## 9. Embedding hosts, signal isolation, LSP, and wasm

### Signals belong to the CLI, not the library

`libmahina` (C and Rust embedding APIs) **must never install a `SIGINT`,
`SIGCHLD`, or `SIGTTOU` handler** in the embedding host's process, must never
call `tcsetpgrp`, and must only ever `waitpid` on its own spawned child PIDs
(never `-1`).

- `RealSystem` and `AioHost` take an explicit `handle_signals: bool` option:
  `true` only in `src/main.zig` (the CLI), `false` everywhere else (`capi.zig`,
  `libmahina`, tests unless explicitly testing CLI signal forwarding).
- Because Linux uses `pidfd_open` directly (no `SIGCHLD` fallback) and macOS
  uses `kqueue` `EVFILT.PROC`, `SIGCHLD` is never touched even in the CLI.
- Tested from the Rust/C embedding suite: spawn an unrelated host child and
  install custom `SIGINT`/`SIGCHLD` handlers in the test host, run `proc.run`
  through `libmahina`, and assert the host's signal handlers are unchanged and
  the unrelated host child was not reaped by mahina.

### Embedding hosts and `proc.spawn` without `AsyncHost`

- **Embedding hosts installing their own `proc` (e.g. `agent-ui`):**
  `agent-ui` disables `HostSystem`'s `proc` group and registers its own `proc`
  functions via the C API. Option names and defaults match verbatim (`stdin`,
  `stdout`/`stderr` defaulting to `"capture"`, `{ file, append }`, `"merge"`,
  `max_bytes`, `timeout`, `check`, `cwd`, `env`). Because `await job` and
  `aio.any` work on any `task.pending()` table, an embedder can build async
  `proc.spawn` on `mh_pending_new`/`mh_pending_settle` (doc 73 §7.5) and
  interoperate seamlessly.
- **Hosts without processes (`Groups.proc == false`):** `proc` is not installed
  (`proc == nil`), unchanged from doc 75 §3.7.
- **Hosts with `Groups.proc == true` (`MH_SYSTEM_PROC` / `System::PROC`) and no
  `AsyncHost` (default C/Rust API):**
  - `proc.run` and `proc.pipe` work synchronously via `HostSystem.vtable.proc`.
  - Calling `proc.spawn` or `proc.spawn_pipe` without an `AsyncHost` (and not
    in replay mode) now raises
    `"proc.spawn: this host runs no asynchronous operations"` — matching `aio`
    (doc 73 §7.6) so there is only one background-job engine.
  - **Documented and tested** in `include/mahina.h` (`MH_SYSTEM_PROC`),
    `embed/rust/mahina/src/lib.rs` (`System::PROC`),
    `docs/design/59-rust-embedding-api.md`, and
    `embed/rust/mahina/tests/integration.rs`.

### Language server (`src/lsp`) and stdlib inventory (Rule Z-5)

`src/lsp/stdlib_db.zig` compiles `docs/lua-stdlib-inventory.csv` directly into
the LSP's hover, completion, and signature-help database (and cross-checks
every native in `interp.base_natives`). Updating the CSV and `src/lsp/` tests
in lockstep with implementation teaches the LSP:

- New entries: `proc.spawn_pipe`, `aio.any`, `job:wait`, `job:poll`,
  `job:kill`, `job:read_stdout`, `job:read_stderr`, `job:close_stdout`,
  `job:close_stderr`.
- Updated entries: `proc.run`, `proc.pipe`, `proc.spawn` (file redirection
  `{ file, append }`, `"stream"`, default `"capture"`, and `bytes` streams).

### Wasm (`wasm32-freestanding`)

`proc_host.supported` is `false`; live `proc` and `aio` are absent, and
`src/proc_wait.zig` is not compiled into wasm. **Replay still works in wasm
(`mahina viz`)**: a recorded CLI session that spawned background jobs,
pipelines, file redirects, and streaming reads replays and time-travels in the
browser from the effect log with zero OS calls.

---

## 10. Cost analysis at 64 jobs and 100 MB output (Rule #20)

| Workload | File descriptors | Host + VM peak memory | Parent syscalls & CPU | Expected throughput / wall time |
|---|---|---|---|---|
| **64 concurrent jobs, quiet / ≤64 KiB capture** | 3 fds/job (1 `pidfd` + 2 pipes on Linux; 2 pipes on macOS) → **192 fds** (2-stage pipelines: 320 fds; well within `RLIMIT_NOFILE = 1024`) | `JobBox` ~512 B × 64 = 32 KiB + lazy `Tail` up to 64 KiB/stream = **0–8 MiB** host; with doc 94 `bytes`, **≤8 MiB** VM (vs 64 MiB with legacy `Value` tables) | 1 multiplexer thread; O(ready) `epoll_wait`/`kevent`; **0** idle timer wakes (down from 500 wakes/s in `pool.mah`) | Backfill latency < 100 µs on process exit (down from 0–2 ms sleep jitter) |
| **1 job, 100 MB stdout → `{ file = path }`** | 1 fd (closed in parent right after spawn) | **0 B** host, **0 B** VM | **0** read/write syscalls in parent | Kernel file speed (~2–5 GB/s; ~20–50 ms) |
| **1–64 jobs, 100 MB stdout → background pipeline (`cmd \| sha256sum`)** | 5 fds/job (Linux) | **0 B** for inter-stage stdout; only 64 B hex digest captured | **0** parent syscalls for stdout data | Kernel pipe speed (~0.08 s for `io_write`, parallel across cores) |
| **1 job, 100 MB stdout → `stdout = "stream"` (64 KiB chunks)** | 3 fds | **64 KiB** live per job (4 MiB for 64 simultaneous 100 MB streams; prior chunks GC'd) | 1,600 `read(2)` calls; 1,600 `Bytes.fromOwned` zero-copy adoptions | ~1–2 GB/s (~50–100 ms per 100 MB; ~60–100× faster than 32 MiB/s `job:poll()` throttle) |
| **1 job, 100 MB stdout → `stdout = "capture"` (`max_bytes = 64 KiB`)** | 3 fds | **64 KiB** constant (`Tail` ring overwritten in place; **0** heap allocs after initial 64 KiB) | 1,600 `read(2)` calls in ~400 turns (256 KiB quantum) | ~30–60 ms (vs 6.7 s today in `pool.run`) |
| **VM close with 64 lingering jobs ignoring `SIGTERM`** | — | — | Parallel `kill(-pgid, TERM)` → 1 shared 200 ms timer → parallel `SIGKILL` | **≤200 ms total** (vs 12.8 s sequential) |

Locking: the multiplexer thread acquires `AioHost.mutex` once per command or
completion (never during pipe reads/writes or OS waits). At 64 jobs × 1,600
chunks, mutex acquisitions are ~100k short critical sections (<2 ms total CPU).

---

## 11. Decisions (2026-12-28)

- **Q1 — Background pipeline spelling:** `(a)` `proc.spawn_pipe({ { argv1 }, { argv2 }, ...opts })`, mirroring `proc.run`/`proc.pipe`.
- **Q2 — `aio.any(list [, timeout])` return value:** returns **only the 1-based index `i`**, or `nil` on timeout; the caller then does `await list[i]`, which returns immediately with the value(s) or raises as `await` always does.
- **Q3 — CLI Ctrl-C while waiting on background jobs:** `(a)` forward `SIGINT` to all active background job process groups, parallel 200 ms grace → `SIGKILL`, reap all, and terminate the VM with interrupt status.
- **Q4 — Default `stdout`/`stderr` on `proc.spawn`/`proc.spawn_pipe`:** `(b)` `"capture"` (confirmed matching `agent-ui`'s `proc.spawn` in `crates/mahina-script/src/spec.rs:274-292`).
