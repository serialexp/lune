# 95 — Process jobs, pipelines, redirection, and async waiting — Design

Status: draft, not yet implemented
Owner: Bart
Last updated: 2026-12-28

Extends `docs/design/75-process-spawn-and-shell.md` (`proc`) and
`docs/design/73-coroutines.md` §7 (`async`/`await`, `aio`). Coordinated with
`docs/design/94-bytes.md` (`bytes`) on the binary-data contract (§3.5).

## Implementation status

Tracking the gap between this design and what's on `main`. Tick items as they
land; move whole phases to Done once everything inside them is checked.

### Done

- [x] **Baseline (doc 75 + doc 73 §7).** `proc.run`, `proc.pipe`, single-stage
  `proc.spawn` with `job:wait()`/`job:poll()`/`job:kill()`, `stdin = { file = path }`,
  `Tail` ring buffer, process groups, and `aio` (`aio.sleep`, `aio.read`,
  `aio.write`, `aio.append`, `AsyncHost`, `aio_complete`/`aio_result` effects,
  `Vm.aio_ops` keyframes).

### Outstanding

- [ ] **Phase 0 — OS wait wrapper and drain fixes.** Single platform wrapper
  (`src/proc_wait.zig`, Rule Z-2): `pidfd_open` + `epoll`/`poll` on Linux
  (with `SIGCHLD` self-pipe fallback on pre-5.3 kernels), `kqueue`
  (`EVFILT.PROC`/`NOTE.EXIT`) on macOS/BSD, IOCP + waitable process handles +
  Job Objects on Windows; self-pipe `SIGINT` replacing `Interrupt.check_ms = 50`;
  zero 5 ms `reap()` sleep; fair 256 KiB/fd drain loop fixing the 64 KiB/call
  `job:poll()` throttle (§5, §6).
- [ ] **Phase 1 — File redirection.** `stdout = { file = path, append = false }`
  and `stderr = { file = path, append = false }` on `proc.run`, `proc.pipe`,
  and `proc.spawn`; direct kernel fd redirection with zero parent copies (§3.2).
- [ ] **Phase 2 — Background pipelines.** Multi-stage pipelines in background
  jobs with shared process group, `pipefail`/`SIGPIPE` semantics, and per-stage
  `stages` in the result table (§3.1, Q1).
- [ ] **Phase 3 — Unified async jobs, `aio.any`, and record/replay.**
  Background jobs backed by `AioHost`'s single lazy multiplexer thread and
  `task.pending()` awaitables (`await job`, `job:wait()`, O(1) `job:poll()`,
  `aio.any(list [, timeout])`); `drain()` keep-alive distinction; `EffectKind`
  `proc_spawn` (24), `proc_kill` (25), `aio_poll` (26) (`effect_format_version`
  14 → 15) and `Vm.aio_ops` job kinds (`snapshot_format_version` 32 → 33);
  rewrite `tools/lib/pool.mah` without a sleep loop (§3.1, §4, §7, §8).
- [ ] **Phase 4 — Streaming output.** `stdout = "stream"` and `stderr = "stream"`
  on background jobs; `await job:read_stdout([n])`, `await job:read_stderr([n])`,
  `job:close_stdout()`, `job:close_stderr()`, pull-based kernel back-pressure,
  and per-chunk recording/replay (§3.3, §6).
- [ ] **Phase 5 — `bytes` convergence (doc 94).** Return `bytes` for captured
  streams and streaming chunks, accept `string | bytes` for `stdin`, drop
  plain-table byte arrays (§3.5).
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

**Design choice: spawned jobs are awaitables in `aio`. There is no separate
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
- **`job:wait()`** is equivalent to `await job` (kept so synchronous callers
  can write `job:wait()` without `await` syntax).
- **`job:poll()`** is a non-blocking check: it drains any already-settled
  completions from `AioHost` (`tryNext`, O(1), no syscalls) and returns the
  result table (or raises if `check = true`) if `job` has settled, else `nil`.
  It no longer drives pipe I/O.
- **`await aio.any(list [, timeout])`** is the single race primitive for
  waiting on whichever of several awaitables (`proc.spawn` jobs, `aio.read`,
  `aio.sleep`, `job:read_stdout()`, or `async function` tasks) settles first,
  with an optional `timeout` in seconds (`false`/`nil` = no limit).
  - Returns `index, value` (1-based index into `list` of the first settled
    awaitable and its result), or `nil` if `timeout` expires first (see Q2 for
    error handling on a failing winner).
  - If one or more entries in `list` are already settled when called, returns
    the lowest-index settled entry immediately without blocking (deterministic
    tie-break).
  - Unsettled entries in `list` are **not** cancelled or detached from their
    underlying OS operations; the caller may race the remaining entries again
    or call `job:kill()`.
  - Passing an empty list with no timeout raises an error; an empty list with
    a timeout sleeps for `timeout` and returns `nil`.

### `job` handle and `task.lua` integration

A job handle stays a normal Lua table (`id`, `pid`, `pids` for pipelines,
`program`/`programs`, `check`, `timeout`, and methods via metatable) carrying
a private `[TASK]` entry pointing to its `task.pending()` table (unreachable
by string keys, no field-name collision). `task.lua`'s `wait(x)` unwraps
`rawget(x, TASK) or x`, so `await job` works directly on the handle.

**VM drain vs lingering jobs (doc 75 REQ-50.1).** `task.lua`'s `pending(keep_alive)`
distinguishes keep-alive operations (`aio.sleep`, `aio.read`, `aio.write`,
`mh_pending_new`, active `job:read_stdout`/`read_stderr`: `keep_alive = true`)
from background jobs (`proc.spawn`: `keep_alive = false`). `tick()` / `drain()`
keeps waiting while `keep_alive_inflight > 0` OR any coroutine task is
suspended on a `waiters` list. Consequence:

- If any `async` task is awaiting a job, `drain()` waits for it.
- If the main chunk spawns a background daemon and returns without anyone
  awaiting it, `drain()` finishes immediately and VM close kills the daemon's
  process group (§8), preserving doc 75 REQ-50.1.
- A background job that fails before anyone awaits it is **not** added to
  `task.lua`'s `unobserved` error list; its failure raises only if a caller
  observes it via `await job`, `job:wait()`, `job:poll()`, or `aio.any`.

### Rewriting `tools/lib/pool.mah` without a sleep loop

With awaitable jobs, a bounded worker pool needs neither `job:poll()` nor
`aio.sleep()` — and does not even need `aio.any`. `max_jobs` async workers pull
from the shared work index and `await` each job directly; `pool.run` remains
callable from synchronous callers because top-level `await` runs the scheduler:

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
            local t0 = os.nsclock()
            local ok, job_or_err = pcall(proc.spawn, req)
            local res
            if not ok then
                res = make_result(nil, job_or_err, os.nsclock() - t0)
            else
                -- `normalize_spec` sets `check = false`, so `await` only raises
                -- on host errors; `pcall` still guards callers passing `check = true`.
                local wok, raw = pcall(function() return await job_or_err end)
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

A caller that wants a pool-wide deadline or first-of-N race (e.g. racing two
mirror commands and killing the slower one) uses `aio.any`:

```lua
local jobs = { proc.spawn(cmd_a), proc.spawn(cmd_b) }
local winner, res = await aio.any(jobs, 10.0)
for i, j in ipairs(jobs) do
    if i ~= winner then j:kill("TERM") end
end
```

---

## 3. Process API additions

### 3.1 Background pipelines

`proc_host.start` already supports 1..64 pipeline stages in one process group
(`pgid = pids[0]`). Background pipelines expose that same capability
asynchronously (naming choice in Q1: `proc.spawn_pipe` vs overloaded
`proc.spawn`):

- All stages run in a single process group (`pgid = pids[0]`), connected by
  OS pipes (`CLOEXEC`).
- `job.pid` is stage 1's PID (= PGID); `job.pids` is the array of stage PIDs
  (for pipelines).
- On start failure of stage `k`, stages `0..k-1` are `SIGKILL`ed and reaped
  before returning, raising `cannot run '<prog>': <class>` just like
  `proc.pipe`.
- Completion result matches `proc.pipe`: `pipefail` semantics, `SIGPIPE` on
  non-final stages is not a failure, and `r.stages[i]` holds each stage's
  `code`/`signal`/`ok`/`stderr` (no top-level `r.stderr`).
- `hashgate.mah` can spawn `{ bench_cmd, sha256_cmd }` pipelines in parallel
  via `pool.run` with zero sequential fallback.

### 3.2 Output and input file redirection

Matching agent-ui's `proc` option names verbatim:

- **`stdin`**: `string` | `bytes` | `{ file = path }` | `{ inherit = true }` |
  `nil` (empty closed stdin).
- **`stdout`**: `"capture"` | `"null"` | `"inherit"` | `"stream"` (spawn only)
  | `{ file = path, append = false }`.
- **`stderr`**: `"capture"` | `"null"` | `"inherit"` | `"merge"` | `"stream"`
  (spawn only, single-stage) | `{ file = path, append = false }`.

Rules for `{ file = path, append = bool }`:

- `file` is a required non-empty string with no NUL bytes. `append` is an
  optional boolean (default `false`). Unknown keys raise an option error.
- **Path resolution:** relative `stdout.file` and `stderr.file` resolve
  against the **parent's** working directory, never against `cwd` — identical
  to `stdin.file` (doc 75 §3.1).
- **Open flags:** `append = false` opens write-only, create, truncate
  (`O_WRONLY | O_CREAT | O_TRUNC`, mode `0o666` masked by umask); `append = true`
  opens write-only, create, append (`O_WRONLY | O_CREAT | O_APPEND`). Always
  opened `CLOEXEC` in the parent and `dup2`'d onto fd 1/2 in the child, then
  closed in the parent immediately after spawn.
- **Zero copy:** bytes flow straight from the child to the kernel file
  descriptor; `max_bytes` does not apply and `r.stdout` / `r.stderr` is `nil`.
- **Pipelines:** `stdout = { file = path }` redirects the last stage's stdout.
  `stderr = { file = path }` opens the file **once** (using `O_TRUNC | O_APPEND`
  when `append = false` so it truncates once and concurrent stage writes append
  atomically) and shares that open file description across all stages. Combining
  `stdout = { file = p }` with `stderr = "merge"` shares
  the same fd directly.
- **Errors:** a file that cannot be opened fails before spawning any child,
  raising the same start failure (`cannot run '<prog>': <class>`) as
  `stdin.file`.

### 3.3 Streaming reads while a job runs

`stdout = "stream"` and `stderr = "stream"` are valid on `proc.spawn` (and
background pipelines for `stdout`; `stderr = "stream"` on multi-stage pipelines
is an option error because interleaving loses stage identity — use
`stderr = "merge"` with `stdout = "stream"` or per-stage capture instead).
They are rejected on blocking `proc.run` and `proc.pipe`.

Methods on a job handle:

- **`await job:read_stdout([n])`** / **`await job:read_stderr([n])`**:
  - Returns an awaitable (a `task.pending(true)` op registered in `Vm.aio_ops`).
  - Resolves to a non-empty `bytes` chunk of at most `n` bytes (default 64 KiB;
    `n` must be an integer `>= 1`, otherwise raises an argument error) or `nil`
    at EOF.
  - Raises if the stream was not opened in `"stream"` mode, or if another read
    on the same stream is already in flight (single reader per stream keeps
    ordering deterministic and buffer ownership simple).
  - Once EOF is reached (or after `close_*`), subsequent reads return `nil`
    immediately without blocking.
- **`job:close_stdout()`** / **`job:close_stderr()`**:
  - Closes the parent's read end of the stream pipe immediately (delivering
    `SIGPIPE`/`EPIPE` to a child still writing to it, like `head`), and settles
    any in-flight read on that stream with `nil`. Idempotent; raises if the
    stream was not opened in `"stream"` mode.

**Lifecycle with `await job`:** `await job` settles once all stages are reaped
and all `"capture"` streams reach EOF. Open `"stream"` fds stay alive on the
host's `JobBox` until EOF, `close_*()`, or VM close, so both sequential
(`read` loop then `await job`, or `await job` then drain remaining buffered
pipe bytes) and concurrent (a reader `async` task alongside `await job`)
patterns work without dropping buffered pipe bytes. Calling `await job` with no
reader while a child fills its `"stream"` pipe will deadlock the child until
its `timeout` expires (just like `Popen.wait` with `PIPE`); `"capture"` is the
deadlock-free mode when output is not read concurrently.

### 3.4 `job:kill([signal])`

Unchanged surface (`"TERM"` default; `"INT"`, `"SIGKILL"`, etc. — signals the
whole process group `-pgid` on POSIX, `TerminateJobObject` on Windows). Because
the multiplexer reaps exited stages immediately on exit notification (§5),
`job:kill()` returns `false` as soon as the process group has exited and never
signals a recycled PID.

### 3.5 Shared byte buffer contract (with `docs/design/94-bytes.md`)

Agreed verbatim with `docs/design/94-bytes.md`:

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
3. **Input (`stdin`)**: accepts **`string`** (its UTF-8 bytes), **`bytes`**,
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
  `proc.spawn` pay zero threads.
- **Ownership:** the multiplexer thread exclusively owns every live `JobBox`
  (fds, `Tail` capture rings, stdin buffers, active stream read buffers, and
  per-job timeout / kill-grace deadlines). No lock is held during OS waits or
  pipe I/O.
- **VM ↔ multiplexer seam:**
  - VM → multiplexer: short-locked command queue (`add_job`, `kill_job`,
    `read_stream`, `close_stream`, `shutdown`) + OS wakeup signal (`eventfd` /
    `EVFILT.USER` / IOCP post) so the multiplexer wakes immediately.
  - Multiplexer → VM: pushes settled job completions and stream-read chunks
    onto the existing `AioHost.done` queue and signals `AioHost.finished` — the
    exact same path file workers already use.
- **Why a dedicated multiplexer thread instead of pumping inside `AioHost.next()`:**
  1. `"capture"` pipes drain continuously even while Lua runs CPU-heavy work
     between `await`s, so a noisy child never stalls on a full 64 KiB pipe.
  2. Job `timeout` deadlines fire on time even while the VM is busy or awaiting
     a different job.
  3. Exited children are reaped immediately on OS notification (zero zombies).
  4. `job:poll()` (`AsyncHost.tryNext()`) is O(1) — just pop from `AioHost.done`
     under the mutex, zero syscalls, zero 64 KiB/call throttle.
- **Synchronous `proc.run` / `proc.pipe`** reuse the exact same `proc_wait.zig`
  platform wrapper on the calling thread (no background thread needed for a
  single blocking call), inheriting zero 5 ms `reap()` sleeps and self-pipe
  `SIGINT` wakeup automatically.

---

## 5. OS-native waiting without sleep loops (Rule Z-2)

All OS wait primitives live in one wrapper module (`src/proc_wait.zig`),
keeping `src/proc_host.zig` and `src/aio_host.zig` free of per-OS syscalls:

| Platform | Pipe I/O | Process exit | Wakeup / Ctrl-C | Process group |
|---|---|---|---|---|
| **Linux** | `epoll_wait` (`EPOLLIN`/`EPOLLOUT`) | `std.os.linux.pidfd_open(pid, 0)` (syscall 434, Linux >= 5.3) watched in `epoll` (`EPOLLIN`), then `waitpid(pid, WNOHANG)`; fallback on `ENOSYS`: `SIGCHLD` self-pipe | `eventfd` for VM commands; non-blocking self-pipe written in `SIGINT` handler | `pgid = pids[0]`, `kill(-pgid, sig)` |
| **macOS / BSD** | `std.c.kqueue()` + `std.posix.system.kevent` (`EVFILT.READ` / `EVFILT.WRITE`) | `EVFILT.PROC` with `NOTE.EXIT \| EV_ONESHOT` per stage PID (`ESRCH` at register → immediate `waitpid(WNOHANG)`) | `EVFILT.USER` for VM commands; non-blocking self-pipe (or `EVFILT.SIGNAL` for `SIGINT`) | `pgid = pids[0]`, `kill(-pgid, sig)` |
| **Windows** | Overlapped pipes on an I/O Completion Port (`CreateIoCompletionPort` / `GetQueuedCompletionStatus`) | Process `HANDLE` (`std.process.Child.id`) registered via `RegisterWaitForSingleObject` posting an exit packet to the IOCP (no 64-handle `WaitForMultipleObjects` cap) | `PostQueuedCompletionStatus` for VM commands and `SetConsoleCtrlHandler` Ctrl-C | Per-job Windows Job Object (`JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, `TerminateJobObject`) |

Notes verified against pinned Zig 0.17.0 stdlib (Rule Z-1):

- `std.os.linux.pidfd_open(pid: pid_t, flags: u32) usize` exists in
  `lib/std/os/linux.zig`.
- `std.c.kqueue()`, `std.posix.system.kevent`, `std.c.EVFILT.PROC`, and
  `std.c.NOTE.EXIT` exist in `lib/std/c.zig`.
- `std.process.Child.id` is `std.os.windows.HANDLE` on Windows; Windows Job
  Object and IOCP `kernel32` externs not declared in `std.os.windows.kernel32`
  live exclusively inside `src/proc_wait.zig`'s Windows branch.

**Zero sleep loops:**

- The 5 ms `posix.poll(&.{}, 5)` loop in `proc_host.zig:692` (`reap()`) is
  deleted: after pipes close, the wrapper sleeps in `epoll_wait`/`kevent`/IOCP
  until either the `pidfd`/`EVFILT.PROC`/process handle signals exit or the
  exact `timeout` / `kill_grace_ns` deadline expires.
- The 50 ms `Interrupt.check_ms` polling cap (`proc_host.zig:270`) is deleted:
  the async-signal-safe `SIGINT` handler writes 1 byte to a non-blocking
  self-pipe watched by the multiplexer, waking it in microseconds while idle
  waits sleep for the full exact timeout.

---

## 6. Fairness, back pressure, and memory limits

### Drain loop and fairness across many noisy jobs

The current 64 KiB/call throttle (`proc_host.zig:582`: `if (!block) return;`)
is replaced with a bounded non-blocking drain loop in the multiplexer:

- Each ready pipe fd is drained (or fed, for `stdin`) in a loop of 64 KiB
  reads/writes until `EAGAIN`, `EOF`, or a **256 KiB per-fd byte quantum** per
  multiplexer turn.
- The multiplexer advances a round-robin starting cursor across active jobs
  between passes so 64 noisy jobs share bandwidth evenly and a single flooder
  (`yes`) cannot starve a quiet job's exit notification or another job's stdin.
- For a single job printing 100 MiB, 400 loop turns complete in ~30–60 ms
  instead of 6.7 s.

### Memory limits and behavior past `max_bytes`

| Output mode | Back pressure | Peak host memory / stream | Behavior past `max_bytes` |
|---|---|---|---|
| `"capture"` | None (eagerly drained so child never blocks on a full pipe) | `min(produced, max_bytes)` (default 64 KiB; lazy growth, 0 B if silent) | `Tail` ring buffer overwrites earliest bytes in place; `truncated = true`; zero further allocations |
| `"stream"` | Kernel pipe back-pressure: fd is watched for `POLLIN` **only** while a `read_stdout`/`read_stderr` is pending; slow consumer pauses child in `write(2)` | 1 chunk (`min(n, 64 KiB)`, adopted via `Bytes.fromOwned`) | `max_bytes` does not apply to streamed pipes (still applies to the sibling stream if captured) |
| `{ file = path }` | Direct kernel file write | 0 B | `max_bytes` does not apply |
| `"null"` | Direct `/dev/null` | 0 B | `max_bytes` does not apply |

`stdin` bytes passed to `proc.spawn` are copied once into the `JobBox` at spawn
and freed as soon as the write end closes (EOF or `EPIPE`).

---

## 7. Determinism, record/replay, and keyframes

Background jobs become **first-class recordable and replayable operations**,
using the same model as `aio` (doc 73 §7.6) and `proc.run` (doc 75 §5).

### Recordability rule

Checked at `proc.spawn` before anything runs (doc 75 §5.1):

- **Recordable:** `"capture"`, `"null"`, `"merge"`, `"stream"`,
  `{ file = path, append = ... }`, and `stdin` of empty, `string`, `bytes`, or
  `{ file = path }`.
- **Non-recordable (fatal in `record`/`replay`, or history barrier in debug
  sessions):** `"inherit"` on any stream (`stdin = { inherit = true }`,
  `stdout = "inherit"`, `stderr = "inherit"`).

### Effect log (`effect_format_version` 14 → 15)

`lune-packages` currently sits at `effect_format_version = 14`, with highest
`EffectKind` = `file_exists` (23). This design adds three `EffectKind` values
(values are never renumbered) and reuses existing `aio_complete` (17) and
`aio_result` (18):

- **`proc_spawn` (24)** (`bytes`): logged at `proc.spawn`. On success, encodes
  `tag = 0`, stage count `n`, and the `n` real OS PIDs (`i32` LE each) so
  `job.pid` / `job.pids` replay byte-identically without spawning. On start
  failure (missing executable, permission denied, failed redirect file open),
  encodes `tag = 1`, `stage`, `ErrorClass`.
- **Job completion:** reuses `aio_complete` (17, deterministic `OpId` from
  `Vm.aio_next_id`) followed by `aio_result` (18, `bytes` payload using
  `proc_run`'s exact binary encoding of stage statuses, flags, captured
  `stdout`, and per-stage `stderr`). In `replay`, `AioHost.start` is never
  called; `stdaio.wait` reads `(aio_complete, aio_result)` from the log and
  settles that exact job, reproducing the exact completion order, `aio.any`
  winners, and task wakeups.
- **Streaming reads:** each `job:read_stdout`/`read_stderr` allocates an `OpId`
  from `Vm.aio_next_id` and logs `aio_complete` (17) + `aio_result` (18):
  `bytes` for a chunk, `nil` for EOF, or `ErrorClass` on I/O failure.
- **`proc_kill` (25)** (`bool`): logged at `job:kill(sig)` (`true` = signal
  sent, `false` = already finished). Replay returns the logged boolean without
  signaling anything.
- **`aio_poll` (26)** (`int`): logged at `job:poll()`. Records the count `k` of
  ready completions drained non-blockingly by `tryNext()`, followed immediately
  in the log by those `k` `(aio_complete, aio_result)` pairs. Replay reads `k`
  and settles exactly `k` completions before reading the job's state, so a
  polling loop sees the exact same `nil` count in record and replay.
- **`job:close_stdout()` / `job:close_stderr()`:** logs no effect; closes the
  stream state locally (settling any in-flight read on that stream with `nil`,
  dropping any late host packet for that `OpId`), while the child's resulting
  exit status (`SIGPIPE` or otherwise) replays from its logged job completion.

**File redirection in record/replay:** in `record`, the host opens and writes
`stdout.file`/`stderr.file` (and reads `stdin.file`), logging only start
failure or the child's exit status (`stdout_captured = false`). In `replay`,
**no file is opened, created, truncated, or read, and no process is spawned**;
if the recorded script later reads the redirected output file via `io`/`aio`,
that read replays from its own logged file effect.

**Log budget reservation (doc 75 §5.2):**

- For captured streams on `proc.spawn`, worst-case `recordOverhead(n) +
  captured * max_bytes` is reserved at `proc.spawn` against `--effect-log-limit`.
- For `"stream"` reads, total output length is unknown at spawn time, so each
  `job:read_stdout([n])` / `read_stderr([n])` reserves `min(n, 64 KiB)` before
  reading (failing with `EffectLogLimit` cleanly before reading past the cap).

### Keyframes (`snapshot_format_version` 32 → 33)

No new top-level keyframe fields are needed:

- Every in-flight job and stream read already lives in `Vm.aio_ops` (serialized
  since format v18), with extended `aio.Kind` discriminants (`.proc_job`,
  `.proc_read_out`, `.proc_read_err`).
- Job handles are plain Lua tables (`HeapTable`) referencing their `pending`
  task; no new GC heap type is introduced for jobs.
- `snapshot_format_version` bumps 32 → 33 (shared with doc 94's `HeapByteBuffer`
  bump if landed together, or sequential) so older binaries reject keyframes
  containing the new `aio.Kind` values cleanly.
- **Restoring with jobs in flight** follows doc 73 §7.6 (`Vm.aio_restored`):
  - Restore itself succeeds (it cannot yet know whether the caller will replay).
  - **Replay** from the keyframe continues cleanly from the effect log,
    settling restored jobs and stream reads with zero OS processes started.
  - **Live** continuation refuses any wait/poll/kill/read on a restored job
    (`the job is gone: the host does not know it (a restored VM cannot follow one)`
    / `aio: an operation in flight at the keyframe cannot continue live`).

---

## 8. Ctrl-C, process groups, timeouts, zombies, and VM close

- **Process groups:** every spawned job (1..64 stages) runs in its own process
  group (`pgid = pids[0]` on POSIX; its own Windows Job Object with
  `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`). Background `proc.spawn` jobs **never**
  call `tcsetpgrp` / steal the controlling terminal (only synchronous
  `proc.run`/`proc.pipe` with `stdin = { inherit = true }` do).
- **Timeouts:** each job's `timeout` is stored as an exact monotonic deadline
  in the multiplexer's timer heap. At expiry, the multiplexer sends `SIGTERM`
  to `-pgid` (Windows: `TerminateJobObject`), sets `timed_out = true`, and
  schedules a non-blocking `kill_grace_ns` (200 ms) escalation deadline in the
  same heap. Any stage still alive at `deadline + 200 ms` receives `SIGKILL`.
  Other jobs keep running unaffected during the grace window.
- **Zombies:** every stage PID is reaped with `waitpid(pid, WNOHANG)` as soon
  as `pidfd`/`EVFILT.PROC` reports exit — even if Lua has not yet awaited the
  job — so zero zombie entries accumulate and `job:kill()` never touches a
  recycled PID.
- **Ctrl-C (`SIGINT`) with several jobs:** synchronous `proc.run`/`proc.pipe`
  keeps doc 75 Q12 (forward `SIGINT` to the foreground job's group and keep
  waiting). While background jobs are running, the self-pipe `SIGINT` handler
  is active so Ctrl-C never kills `mahina` with orphaned child process groups
  still alive; exact policy for background jobs (abort VM after killing all
  groups vs forward and keep waiting) is Q3 below.
- **Closing a VM with jobs still running:** `AioHost.deinit()` signals
  `SIGTERM` to **every** live job's process group in one batch, waits up to a
  **single shared** 200 ms grace deadline in parallel (at most 200 ms total for
  64 lingering jobs, rather than 64 × 200 ms = 12.8 s sequentially), sends
  `SIGKILL` to any remaining groups, reaps every stage PID, and joins the
  multiplexer thread. Zero zombies, zero orphan descendants.

---

## 9. Embedding hosts, hosts without processes, and wasm

- **Embedding hosts installing their own `proc` (e.g. `agent-ui`):**
  - `agent-ui` disables `HostSystem`'s `proc` group and registers its own
    `proc` functions via the C API.
  - This design intentionally matches `agent-ui`'s option surface
    (`stdin = string | bytes | { file }`, `stdout = "capture" | "null" | { file, append }`,
    `stderr = "capture" | "null" | "merge" | { file, append }`, `max_bytes`,
    `timeout`, `check`, `cwd`, `env`).
  - Because `await job` and `aio.any` work on any `task.pending()` table, an
    embedder can implement its own async `proc.spawn` with `mh_pending_new` /
    `mh_pending_settle` (doc 73 §7.5) and interoperate seamlessly with `await`
    and `aio.any`.
- **Hosts without processes (`Groups.proc == false`):** `proc` is not installed
  (`proc == nil`), unchanged from doc 75 §3.7.
- **Hosts with `Groups.proc == true` but no `AsyncHost` (default C API):**
  `proc.run` and `proc.pipe` work synchronously via `HostSystem.vtable.proc`
  (backed by `proc_host.run` + `proc_wait.zig`). Calling `proc.spawn` without
  an `AsyncHost` (and not in replay mode) raises
  `"proc.spawn: this host runs no asynchronous operations"` — matching `aio`'s
  exact rule (doc 73 §7.6) so there is only one background job implementation.
- **Wasm (`wasm32-freestanding`):** `proc_host.supported` is `false`; live
  `proc` and `aio` are absent, and `src/proc_wait.zig` is not compiled into
  wasm. **Replay still works in wasm (`mahina viz`)**: a recorded CLI session
  that spawned background jobs, pipelines, file redirects, and streaming reads
  replays and time-travels in the browser from the effect log with zero OS
  calls.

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

## 11. Questions

Only items that are genuinely a matter of taste:

1. **Q1 — Background pipeline spelling.**
   - **(a) `proc.spawn_pipe({ { argv1 }, { argv2 }, ...opts })`:** mirrors the
     synchronous `proc.run` / `proc.pipe` split, keeps single-stage (`r.stderr`)
     vs pipeline (`r.stages`) result shapes visually explicit, and rejects an
     accidental `{ { "ls" } }` typo at the call site.
   - **(b) Overload `proc.spawn(spec)`** (string at `[1]` = single program;
     table at `[1]` = pipeline): one function for all background spawning, so
     wrappers like `pool.mah` pass single commands and pipelines through the
     same call without branching.

2. **Q2 — `aio.any(list [, timeout])` when the winning awaitable failed.**
   - **(a) Raise the winning error** (returning `index, value` on success and
     `nil` on timeout): matches `await x` directly; callers racing `check = true`
     jobs wrap in `pcall` if they want to inspect failures.
   - **(b) Return `index, ok, value_or_err`** (and `nil` on timeout): never
     raises on a failing winner, so callers can tell which index failed without
     extra wrapping, at the cost of differing from `await x`'s return shape.

3. **Q3 — Ctrl-C (`SIGINT`) while waiting on background `proc.spawn` jobs.**
   - **(a) Abort the VM after cleaning up:** forward `SIGINT` to every active
     background job's process group, wait up to the shared 200 ms grace window,
     `SIGKILL` survivors, reap all, and exit with interrupt status (prevents
     pool loops from launching further waves after Ctrl-C, and leaves zero
     orphans).
   - **(b) Forward and keep waiting (as `proc.run`, doc 75 Q12):** forward
     `SIGINT` to every active background job's process group and keep waiting;
     a second Ctrl-C escalates to `SIGKILL` and aborts the VM (lets scripts
     observe interrupted children and run cleanup before exiting).

4. **Q4 — Default `stdout`/`stderr` on `proc.spawn`.**
   - **(a) Keep `"inherit"` (doc 75 Phase 3):** background jobs write to the
     parent's terminal unless opted into `"capture"`, `"stream"`, `"null"`, or
     `{ file = path }`; bare `proc.spawn({ "cmd" })` remains non-recordable in
     `--record`.
   - **(b) Switch to `"capture"`:** matches `proc.run`, `proc.pipe`, and
     `pool.mah`, and makes bare `proc.spawn({ "cmd" })` recordable out of the
     box; the background multiplexer thread drains pipes continuously so
     unawaited jobs cannot stall on a full pipe.
