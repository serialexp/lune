//! The CLI's `aio` host (doc 73 §7.6, doc 95 §4): runs the operations
//! `stdlib/aio.zig` and `stdlib/proc.zig` start while the program goes on.
//! The one file that owns worker threads (Rule Z-2):
//!   - 4 lazy file workers for `aio.read`/`aio.write`/`aio.append`;
//!   - 1 lazy process multiplexer thread (`proc_wait.Waiter`) for all
//!     background `proc.spawn` / `proc.spawn_pipe` jobs (zero threads when a
//!     script spawns no background jobs);
//!   - a min-heap of timers on the VM thread, with O(1) `tryNext()` and
//!     immediate `cancel(op_id)` for `aio.any` early wins.
//!
//! The allocator must be thread-safe (the process allocator, not a
//! `mem.TrackingAllocator`, so `--mem-stats` does not count these buffers).
//!
//! Never compiled into the wasm build.

const std = @import("std");
const builtin = @import("builtin");
const seam = @import("system.zig");
const gc = @import("gc.zig");
const mio = @import("io.zig");
const host_system = @import("host_system.zig");
const append_file = @import("append_file.zig");
const proc_host = @import("proc_host.zig");
const proc_wait = @import("proc_wait.zig");

const Io = std.Io;
const AsyncHost = seam.AsyncHost;

/// Shared grace window for VM close (`SIGTERM` → `SIGKILL`) and CLI Ctrl-C
/// (`SIGINT` → `SIGKILL`) across all active background jobs in parallel
/// (doc 95 §8).
const teardown_grace_ns: u64 = 200 * std.time.ns_per_ms;

pub const AioHost = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// Optional `RealSystem` to read sanitized `activeEnvForProc()` from on
    /// `procSpawn` (VM thread only).
    env_sys: ?*host_system.RealSystem = null,
    /// CLI-only Ctrl-C handling (`SIGINT` self-pipe on the multiplexer, armed
    /// only while at least one background job is unsettled): `false` in
    /// `libmahina` and tests so embedders' signal handlers are untouched.
    handle_signals: bool = false,
    /// Optional VM heap to flag on CLI Ctrl-C so a script busy-looping while
    /// background jobs run also unwinds at the next safepoint (doc 95 §8).
    interrupt_heap: ?*gc.Heap = null,
    /// OOM-free CLI `SIGINT` latch (protected by `mutex`): set when the
    /// multiplexer tears down active jobs on Ctrl-C, popped first by `next`/
    /// `tryNext`, and cleared by `clearInterrupt` on REPL line boundaries.
    interrupted_pending: bool = false,

    mutex: Io.Mutex = .init,
    /// Signalled when a file job is queued or the host closes; file workers wait on it.
    work: Io.Condition = .init,
    /// Signalled when any file job or process job finishes; `next` waits on it.
    finished: Io.Condition = .init,
    /// Queued file jobs, oldest first (under `mutex`).
    queued: Queue = .{},
    /// Finished file/process completions, oldest first (under `mutex`).
    done: Queue = .{},
    closing: bool = false,
    workers: [worker_count]std.Thread = undefined,
    nworkers: usize = 0,
    /// In-flight non-timer operations started and not yet returned by `next`/`tryNext` (VM thread only).
    outstanding: usize = 0,
    /// The sleeps, earliest deadline first (VM thread only).
    timers: Timers = .empty,
    /// Breaks deadline ties in start order (VM thread only).
    timer_seq: u64 = 0,
    /// The completion the last `next`/`tryNext` returned, freed on the next call.
    last: ?*Job = null,

    // ---- Lazy background-process multiplexer state (doc 95 §4) ----
    proc_thread: ?std.Thread = null,
    proc_waiter: ?proc_wait.Waiter = null,
    /// Lazy single-threaded `Io` backed by `self.gpa` for `proc_host.start`
    /// (`self.io` may be `mio.hostIo()` whose allocator is `failing_allocator`).
    proc_io: ?std.Io.Threaded = null,
    proc_closing: bool = false,
    /// Protected by `mutex`: set if `waiter.wait` ever fails fatally so future
    /// spawns/reads fail cleanly instead of queueing into a dead thread (M4).
    proc_dead: bool = false,
    proc_cmds: std.ArrayListUnmanaged(ProcCmd) = .empty,
    /// Active background jobs indexed by `OpId` (under `mutex`, for race-free `procKill`).
    proc_jobs: std.AutoHashMapUnmanaged(AsyncHost.OpId, *ProcEntry) = .empty,
    /// Cancelled in-flight non-timer op ids whose late host completions are dropped (under `mutex`).
    cancelled_ops: std.AutoHashMapUnmanaged(AsyncHost.OpId, void) = .empty,
    /// Unique monotonic prefix for `proc_wait.Token` (VM thread only).
    proc_uid_seq: u64 = 1,
    /// Backing slice for `ProcSpawned.job.pids` (VM thread only).
    last_pids: [seam.proc_max_stages]i32 = undefined,

    /// How many workers run file jobs at once. Started on the first one.
    pub const worker_count = 4;

    const Job = struct {
        next: ?*Job = null,
        id: AsyncHost.OpId,
        path: []u8,
        /// What a write writes (owned), or empty.
        data: []u8,
        op: enum { read, write, append, proc },
        outcome: AsyncHost.Outcome = .done,
        /// Owned bytes behind `outcome.bytes`, freed when `Job` is freed.
        bytes: ?[]u8 = null,
    };

    const Queue = struct {
        head: ?*Job = null,
        tail: ?*Job = null,

        fn push(q: *Queue, j: *Job) void {
            j.next = null;
            if (q.tail) |t| t.next = j else q.head = j;
            q.tail = j;
        }

        fn pop(q: *Queue) ?*Job {
            const j = q.head orelse return null;
            q.head = j.next;
            if (q.head == null) q.tail = null;
            return j;
        }

        fn removeById(q: *Queue, id: AsyncHost.OpId) ?*Job {
            var prev: ?*Job = null;
            var cur = q.head;
            while (cur) |j| {
                if (j.id == id) {
                    if (prev) |p| p.next = j.next else q.head = j.next;
                    if (q.tail == j) q.tail = prev;
                    j.next = null;
                    return j;
                }
                prev = j;
                cur = j.next;
            }
            return null;
        }
    };

    const Timer = struct { deadline: i96, seq: u64, id: AsyncHost.OpId };
    const Timers = std.PriorityQueue(Timer, void, struct {
        fn order(_: void, a: Timer, b: Timer) std.math.Order {
            return switch (std.math.order(a.deadline, b.deadline)) {
                .eq => std.math.order(a.seq, b.seq),
                else => |o| o,
            };
        }
    }.order);

    const ProcCmd = union(enum) {
        add: *ProcEntry,
        read_stream: struct { job_op_id: AsyncHost.OpId, read_op_id: AsyncHost.OpId, is_stderr: bool, max_len: usize, done_node: *Job },
        close_stream: struct { job_op_id: AsyncHost.OpId, is_stderr: bool },
    };

    const StreamPending = struct {
        read_op_id: AsyncHost.OpId,
        max_len: usize,
        done_node: *Job,
    };

    const ProcEntry = struct {
        op_id: AsyncHost.OpId,
        uid: u64,
        pgid: if (proc_host.supported) std.posix.pid_t else i32 = 0,
        /// Protected by `AioHost.mutex`: stays true while stage 0 (`pgid`
        /// leader) is un-reaped (even after direct stages exit if captured
        /// pipes are still held by descendants), so `procKill` can signal
        /// descendants and never signal a recycled PID/PGID (H4).
        alive: bool = true,
        /// Pre-allocated completion node so job settlement never drops on OOM (L4).
        done_node: ?*Job = null,
        job: proc_host.Job,
        cap: proc_host.Capture,
        /// Phase 4 streaming flags/state (kept on `ProcEntry` so stream fds
        /// outlive `job_settled` until EOF/`close_*`/VM close).
        stream_out: bool = false,
        stream_err: bool = false,
        stream_out_fd: ?proc_wait.Fd = null,
        stream_err_fd: ?proc_wait.Fd = null,
        pending_out_read: ?StreamPending = null,
        pending_err_read: ?StreamPending = null,
        job_settled: bool = false,
        /// Waiter registrations (owned exclusively by multiplexer thread).
        reg_stdin: bool = false,
        reg_out: bool = false,
        reg_errs: [proc_host.max_stages]bool = @splat(false),
        reg_stream_out: bool = false,
        reg_stream_err: bool = false,
        watches: [proc_host.max_stages]proc_wait.ProcessWatch = @splat(.{}),
    };

    /// `gpa` must be thread-safe; `io` must work from any thread.
    pub fn init(gpa: std.mem.Allocator, io: Io) AioHost {
        return .{ .gpa = gpa, .io = io };
    }

    /// Stop the process multiplexer (parallel SIGTERM → 200 ms grace → SIGKILL
    /// → reap all) and file workers, and drop everything still queued, finished,
    /// or timed.
    pub fn deinit(self: *AioHost) void {
        if (self.proc_thread) |t| {
            self.mutex.lockUncancelable(self.io);
            self.proc_closing = true;
            self.mutex.unlock(self.io);
            if (self.proc_waiter) |*w| w.wake();
            t.join();
            self.proc_thread = null;
        }
        if (self.proc_waiter) |*w| {
            w.deinit();
            self.proc_waiter = null;
        }
        if (self.proc_io) |*pio| {
            pio.deinit();
            self.proc_io = null;
        }
        // Any unprocessed stream-read commands left on early exit.
        for (self.proc_cmds.items) |cmd| {
            switch (cmd) {
                .read_stream => |rs| self.gpa.destroy(rs.done_node),
                else => {},
            }
        }
        // Any entries queued before the thread could drain them (should be empty
        // after clean join, but defensive against early errors).
        var pit = self.proc_jobs.valueIterator();
        while (pit.next()) |e| {
            for (0..e.*.job.n) |i| proc_wait.closeProcessWatch(&e.*.watches[i]);
            closeStreamFds(e.*);
            if (e.*.done_node) |n| self.gpa.destroy(n);
            if (e.*.pending_out_read) |p| self.gpa.destroy(p.done_node);
            if (e.*.pending_err_read) |p| self.gpa.destroy(p.done_node);
            e.*.job.terminate();
            e.*.job.deinit();
            e.*.cap.deinit(self.gpa);
            self.gpa.destroy(e.*);
        }
        self.proc_jobs.deinit(self.gpa);
        self.cancelled_ops.deinit(self.gpa);
        self.proc_cmds.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.work.broadcast(self.io);
        self.mutex.unlock(self.io);
        for (self.workers[0..self.nworkers]) |t| t.join();
        while (self.queued.pop()) |j| self.free(j);
        while (self.done.pop()) |j| self.free(j);
        if (self.last) |j| self.free(j);
        self.timers.deinit(self.gpa);
    }

    pub fn host(self: *AioHost) AsyncHost {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: AsyncHost.VTable = .{
        .start = &start,
        .next = &next,
        .tryNext = &tryNext,
        .cancel = &cancel,
        .procSpawn = if (proc_host.supported) &procSpawn else null,
        .procKill = if (proc_host.supported) &procKill else null,
        .procCloseStream = if (proc_host.supported) &procCloseStream else null,
        .clearInterrupt = &clearInterrupt,
    };

    fn of(ctx: *anyopaque) *AioHost {
        return @ptrCast(@alignCast(ctx));
    }

    fn free(self: *AioHost, j: *Job) void {
        if (j.path.len > 0) self.gpa.free(j.path);
        if (j.data.len > 0) self.gpa.free(j.data);
        if (j.bytes) |b| self.gpa.free(b);
        self.gpa.destroy(j);
    }

    fn now(self: *AioHost) i96 {
        return Io.Clock.awake.now(self.io).nanoseconds;
    }

    fn start(ctx: *anyopaque, id: AsyncHost.OpId, request: AsyncHost.Request) bool {
        const self = of(ctx);
        switch (request) {
            .sleep => |ns| {
                const deadline = self.now() +| @as(i96, ns);
                self.timers.push(self.gpa, .{ .deadline = deadline, .seq = self.timer_seq, .id = id }) catch return false;
                self.timer_seq += 1;
                return true;
            },
            .read => |path| return self.queue(id, .read, path, ""),
            .write => |w| return self.queue(id, if (w.append) .append else .write, w.path, w.data),
            .proc_read => |pr| {
                if (comptime !proc_host.supported) return false;
                if (self.proc_thread == null) return false;
                const done_node = self.gpa.create(Job) catch return false;
                self.mutex.lockUncancelable(self.io);
                if (self.proc_dead) {
                    self.mutex.unlock(self.io);
                    self.gpa.destroy(done_node);
                    return false;
                }
                self.cancelled_ops.ensureTotalCapacity(self.gpa, @intCast(self.outstanding + 1)) catch {
                    self.mutex.unlock(self.io);
                    self.gpa.destroy(done_node);
                    return false;
                };
                self.proc_cmds.append(self.gpa, .{ .read_stream = .{
                    .job_op_id = pr.job_op_id,
                    .read_op_id = id,
                    .is_stderr = pr.is_stderr,
                    .max_len = pr.max_len,
                    .done_node = done_node,
                } }) catch {
                    self.mutex.unlock(self.io);
                    self.gpa.destroy(done_node);
                    return false;
                };
                self.mutex.unlock(self.io);
                self.outstanding += 1;
                if (self.proc_waiter) |*w| w.wake();
                return true;
            },
        }
    }

    fn cancel(ctx: *anyopaque, id: AsyncHost.OpId) void {
        const self = of(ctx);
        for (self.timers.items, 0..) |t, idx| {
            if (t.id == id) {
                _ = self.timers.popIndex(idx);
                return;
            }
        }
        self.mutex.lockUncancelable(self.io);
        const removed = self.done.removeById(id);
        if (removed == null) {
            if (self.cancelled_ops.count() < self.cancelled_ops.capacity()) {
                self.cancelled_ops.putAssumeCapacity(id, {});
            } else {
                self.cancelled_ops.put(self.gpa, id, {}) catch {};
            }
        }
        self.mutex.unlock(self.io);
        if (removed) |j| self.free(j);
        if (self.outstanding > 0) self.outstanding -= 1;
    }

    fn queue(self: *AioHost, id: AsyncHost.OpId, op: @FieldType(Job, "op"), path: []const u8, data: []const u8) bool {
        if (self.nworkers == 0 and !self.spawnWorkers()) return false;
        const j = self.gpa.create(Job) catch return false;
        const p = self.gpa.dupe(u8, path) catch {
            self.gpa.destroy(j);
            return false;
        };
        const d = self.gpa.dupe(u8, data) catch {
            self.gpa.free(p);
            self.gpa.destroy(j);
            return false;
        };
        j.* = .{ .id = id, .path = p, .data = d, .op = op };
        self.mutex.lockUncancelable(self.io);
        self.cancelled_ops.ensureTotalCapacity(self.gpa, @intCast(self.outstanding + 1)) catch {
            self.mutex.unlock(self.io);
            self.free(j);
            return false;
        };
        self.queued.push(j);
        self.work.signal(self.io);
        self.mutex.unlock(self.io);
        self.outstanding += 1;
        return true;
    }

    /// Start the file workers; false if not even one would start.
    fn spawnWorkers(self: *AioHost) bool {
        while (self.nworkers < worker_count) : (self.nworkers += 1) {
            self.workers[self.nworkers] = std.Thread.spawn(.{}, worker, .{self}) catch break;
        }
        return self.nworkers > 0;
    }

    fn worker(self: *AioHost) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            while (self.queued.head == null and !self.closing) self.work.waitUncancelable(self.io, &self.mutex);
            if (self.closing) return;
            const j = self.queued.pop().?;
            self.mutex.unlock(self.io);
            self.run(j);
            self.mutex.lockUncancelable(self.io);
            self.done.push(j);
            self.finished.signal(self.io);
        }
    }

    /// Do file job `j` (on a worker, outside the lock).
    fn run(self: *AioHost, j: *Job) void {
        const cwd = Io.Dir.cwd();
        switch (j.op) {
            .read => {
                const bytes = cwd.readFileAlloc(self.io, j.path, self.gpa, .unlimited) catch |e| {
                    j.outcome = .{ .fail = host_system.RealSystem.classOf(e) };
                    return;
                };
                j.bytes = bytes;
                j.outcome = .{ .bytes = bytes };
            },
            .write, .append => {
                const file = (if (j.op == .append)
                    append_file.open(self.io, j.path, .one_shot, true)
                else
                    cwd.createFile(self.io, j.path, .{})) catch |e| {
                    j.outcome = .{ .fail = host_system.RealSystem.classOf(e) };
                    return;
                };
                defer file.close(self.io);
                (if (j.op == .append)
                    append_file.writeAll(self.io, file, j.data)
                else
                    file.writePositionalAll(self.io, j.data, 0)) catch |e| {
                    j.outcome = .{ .fail = host_system.RealSystem.classOf(e) };
                    return;
                };
                j.outcome = .done;
            },
            .proc => unreachable,
        }
    }

    /// O(1) non-blocking completion pop (zero syscalls unless checking a timer).
    fn clearInterrupt(ctx: *anyopaque) void {
        const self = of(ctx);
        self.mutex.lockUncancelable(self.io);
        self.interrupted_pending = false;
        self.mutex.unlock(self.io);
    }

    fn tryNext(ctx: *anyopaque) ?AsyncHost.Completion {
        const self = of(ctx);
        if (self.last) |j| self.free(j);
        self.last = null;
        self.mutex.lockUncancelable(self.io);
        if (self.interrupted_pending) {
            self.interrupted_pending = false;
            self.mutex.unlock(self.io);
            return .{ .id = 0, .outcome = .interrupted };
        }
        if (self.interrupt_heap) |h| {
            if (h.interruptPending()) {
                self.mutex.unlock(self.io);
                return .{ .id = 0, .outcome = .interrupted };
            }
        }
        const popped = self.done.pop();
        self.mutex.unlock(self.io);
        if (popped) |j| {
            if (j.outcome != .interrupted) self.outstanding -= 1;
            self.last = j;
            return .{ .id = j.id, .outcome = j.outcome };
        }
        if (self.timers.peek()) |t| {
            if (t.deadline <= self.now()) {
                _ = self.timers.pop();
                return .{ .id = t.id, .outcome = .done };
            }
        }
        return null;
    }

    fn next(ctx: *anyopaque) AsyncHost.Completion {
        const self = of(ctx);
        if (self.last) |j| self.free(j);
        self.last = null;
        std.debug.assert(self.outstanding > 0 or self.timers.count() > 0);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.interrupted_pending) {
                self.interrupted_pending = false;
                return .{ .id = 0, .outcome = .interrupted };
            }
            if (self.interrupt_heap) |h| {
                if (h.interruptPending()) return .{ .id = 0, .outcome = .interrupted };
            }
            if (self.done.pop()) |j| {
                if (j.outcome != .interrupted) self.outstanding -= 1;
                self.last = j;
                return .{ .id = j.id, .outcome = j.outcome };
            }
            const wake_cap: ?i96 = if (self.interrupt_heap != null)
                self.now() + 50 * std.time.ns_per_ms
            else
                null;
            if (self.timers.peek()) |t| {
                if (t.deadline <= self.now()) {
                    _ = self.timers.pop();
                    return .{ .id = t.id, .outcome = .done };
                }
                const target = if (wake_cap) |cap| @min(t.deadline, cap) else t.deadline;
                const deadline: Io.Clock.Timestamp = .{ .raw = .{ .nanoseconds = target }, .clock = .awake };
                self.finished.waitTimeout(self.io, &self.mutex, .{ .deadline = deadline }) catch {};
            } else if (wake_cap) |cap| {
                const deadline: Io.Clock.Timestamp = .{ .raw = .{ .nanoseconds = cap }, .clock = .awake };
                self.finished.waitTimeout(self.io, &self.mutex, .{ .deadline = deadline }) catch {};
            } else {
                self.finished.waitUncancelable(self.io, &self.mutex);
            }
        }
    }

    // -----------------------------------------------------------------------
    // Background process jobs & single lazy multiplexer thread (doc 95 §4–§8)
    // -----------------------------------------------------------------------

    fn ensureProcMux(self: *AioHost) bool {
        if (comptime !proc_host.supported) return false;
        if (self.proc_thread != null) return true;
        // Start with watch_sigint=false; procMuxMain arms SIGINT dynamically
        // only while at least one background job is unsettled (H1).
        self.proc_waiter = proc_wait.Waiter.init(false) catch return false;
        // Signal-safe single-threaded Io: never touches SIGIO/SIGPIPE (M5).
        self.proc_io = mio.signalSafeThreaded(self.gpa);
        self.proc_closing = false;
        self.proc_dead = false;
        self.proc_thread = std.Thread.spawn(.{}, procMuxMain, .{self}) catch {
            self.proc_io.?.deinit();
            self.proc_io = null;
            self.proc_waiter.?.deinit();
            self.proc_waiter = null;
            return false;
        };
        return true;
    }

    fn procSpawn(ctx: *anyopaque, id: AsyncHost.OpId, req: seam.ProcRequest) seam.ProcSpawned {
        if (comptime !proc_host.supported) return .{ .fail = .{ .class = .other } };
        const self = of(ctx);
        if (!self.ensureProcMux()) return .{ .fail = .{ .class = .other } };

        const env = if (self.env_sys) |rs|
            (rs.activeEnvForProc() catch return .{ .fail = .{ .class = .other } })
        else
            null;

        const done_node = self.gpa.create(Job) catch return .{ .fail = .{ .class = .other } };
        const entry = self.gpa.create(ProcEntry) catch {
            self.gpa.destroy(done_node);
            return .{ .fail = .{ .class = .other } };
        };
        entry.* = .{
            .op_id = id,
            .uid = self.proc_uid_seq,
            .done_node = done_node,
            .job = undefined,
            .cap = .{},
            .stream_out = req.stdout == .stream,
            .stream_err = req.stderr == .stream,
        };
        entry.job = proc_host.Job.init(self.gpa, &entry.cap);

        if (proc_host.start(&entry.job, self.proc_io.?.io(), env, req, true)) |fail| {
            self.gpa.destroy(done_node);
            entry.job.deinit();
            entry.cap.deinit(self.gpa);
            self.gpa.destroy(entry);
            return .{ .fail = fail };
        }

        // Open per-stage process watches up front (Linux: pidfd_open) BEFORE
        // returning `.job` so EMFILE/ENFILE fails `proc.spawn_pipe` cleanly
        // with `.too_many_open_files` and zero zombie children (doc 95 §6, H3).
        for (0..entry.job.n) |i| {
            entry.watches[i] = proc_wait.openProcessWatch(entry.job.pids[i]) catch |e| {
                for (0..i) |k| proc_wait.closeProcessWatch(&entry.watches[k]);
                entry.job.terminate();
                entry.job.deinit();
                entry.cap.deinit(self.gpa);
                self.gpa.destroy(done_node);
                self.gpa.destroy(entry);
                return .{ .fail = .{ .stage = @intCast(i), .class = proc_host.startClass(e) } };
            };
        }

        // Detach stream fds from `job.pipes` so `job.pipes` tracks only
        // `"capture"` / `stdin` pipes (which gate job settlement) while
        // `"stream"` fds stay pull-driven until EOF / `close_*` / VM close.
        if (entry.stream_out) {
            entry.stream_out_fd = entry.job.pipes.out;
            entry.job.pipes.out = null;
        }
        if (entry.stream_err) {
            entry.stream_err_fd = entry.job.pipes.errs[0];
            entry.job.pipes.errs[0] = null;
        }

        self.proc_uid_seq += 1;
        entry.pgid = entry.job.pid();
        const pids = entry.job.stagePids(&self.last_pids);

        self.mutex.lockUncancelable(self.io);
        if (self.proc_dead) {
            self.mutex.unlock(self.io);
            for (0..entry.job.n) |i| proc_wait.closeProcessWatch(&entry.watches[i]);
            closeStreamFds(entry);
            entry.job.terminate();
            entry.job.deinit();
            entry.cap.deinit(self.gpa);
            self.gpa.destroy(done_node);
            self.gpa.destroy(entry);
            return .{ .fail = .{ .class = .other } };
        }
        self.cancelled_ops.ensureTotalCapacity(self.gpa, @intCast(self.outstanding + 1)) catch {
            self.mutex.unlock(self.io);
            for (0..entry.job.n) |i| proc_wait.closeProcessWatch(&entry.watches[i]);
            closeStreamFds(entry);
            entry.job.terminate();
            entry.job.deinit();
            entry.cap.deinit(self.gpa);
            self.gpa.destroy(done_node);
            self.gpa.destroy(entry);
            return .{ .fail = .{ .class = .other } };
        };
        self.proc_jobs.put(self.gpa, id, entry) catch {
            self.mutex.unlock(self.io);
            for (0..entry.job.n) |i| proc_wait.closeProcessWatch(&entry.watches[i]);
            closeStreamFds(entry);
            entry.job.terminate();
            entry.job.deinit();
            entry.cap.deinit(self.gpa);
            self.gpa.destroy(done_node);
            self.gpa.destroy(entry);
            return .{ .fail = .{ .class = .other } };
        };
        self.proc_cmds.append(self.gpa, .{ .add = entry }) catch {
            _ = self.proc_jobs.remove(id);
            self.mutex.unlock(self.io);
            for (0..entry.job.n) |i| proc_wait.closeProcessWatch(&entry.watches[i]);
            closeStreamFds(entry);
            entry.job.terminate();
            entry.job.deinit();
            entry.cap.deinit(self.gpa);
            self.gpa.destroy(done_node);
            self.gpa.destroy(entry);
            return .{ .fail = .{ .class = .other } };
        };
        self.mutex.unlock(self.io);

        self.outstanding += 1;
        self.proc_waiter.?.wake();
        return .{ .job = .{ .pid = @intCast(entry.pgid), .pids = pids } };
    }

    fn procKill(ctx: *anyopaque, id: AsyncHost.OpId, signal: []const u8) seam.ProcKill {
        if (comptime !proc_host.supported) return .gone;
        const self = of(ctx);
        const sig = proc_host.parseSignal(signal) orelse return .bad_signal;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const entry = self.proc_jobs.get(id) orelse return .finished;
        if (!entry.alive) return .finished;
        _ = std.posix.system.kill(-entry.pgid, sig);
        return .sent;
    }

    fn procCloseStream(ctx: *anyopaque, id: AsyncHost.OpId, is_stderr: bool) void {
        if (comptime !proc_host.supported) return;
        const self = of(ctx);
        if (self.proc_thread == null) return;
        self.mutex.lockUncancelable(self.io);
        self.proc_cmds.append(self.gpa, .{ .close_stream = .{ .job_op_id = id, .is_stderr = is_stderr } }) catch {};
        self.mutex.unlock(self.io);
        if (self.proc_waiter) |*w| w.wake();
    }

    fn closeStreamFds(entry: *ProcEntry) void {
        if (comptime !proc_host.supported) return;
        if (entry.stream_out_fd) |fd| proc_host.closeFd(fd);
        entry.stream_out_fd = null;
        if (entry.stream_err_fd) |fd| proc_host.closeFd(fd);
        entry.stream_err_fd = null;
    }

    // Token layout inside `proc_wait.Waiter` (bit 63 reserved by `proc_wait`):
    //   bits 16..62 = entry.uid (u47, unique monotonic id)
    //   bits  0..15 = sub-kind:
    //     0         = stdin write pipe
    //     1         = stdout capture pipe
    //     2..65     = stderr[0..63] capture pipe
    //     70        = stdout stream pipe (watched only while pending_out_read != null)
    //     71        = stderr stream pipe (watched only while pending_err_read != null)
    //     100..163  = stage[0..63] process exit
    const tok_stdin: u16 = 0;
    const tok_stdout: u16 = 1;
    const tok_stderr_base: u16 = 2;
    const tok_stream_out: u16 = 70;
    const tok_stream_err: u16 = 71;
    const tok_stage_base: u16 = 100;

    fn packToken(uid: u64, sub: u16) proc_wait.Token {
        return (uid << 16) | sub;
    }

    fn unpackUid(tok: proc_wait.Token) u64 {
        return tok >> 16;
    }

    fn unpackSub(tok: proc_wait.Token) u16 {
        return @truncate(tok & 0xffff);
    }

    fn unregisterEntry(waiter: *proc_wait.Waiter, entry: *ProcEntry) void {
        if (entry.reg_stdin) {
            if (entry.job.pipes.stdin) |fd| waiter.removeFd(fd);
            entry.reg_stdin = false;
        }
        if (entry.reg_out) {
            if (entry.job.pipes.out) |fd| waiter.removeFd(fd);
            entry.reg_out = false;
        }
        for (0..entry.job.n) |i| {
            if (entry.reg_errs[i]) {
                if (entry.job.pipes.errs[i]) |fd| waiter.removeFd(fd);
                entry.reg_errs[i] = false;
            }
            waiter.removeProcess(&entry.watches[i]);
        }
        if (entry.reg_stream_out) {
            if (entry.stream_out_fd) |fd| waiter.removeFd(fd);
            entry.reg_stream_out = false;
        }
        if (entry.reg_stream_err) {
            if (entry.stream_err_fd) |fd| waiter.removeFd(fd);
            entry.reg_stream_err = false;
        }
    }

    /// Push a completion using a pre-allocated `Job` node: never allocates and
    /// therefore can never drop a job or stream settlement on OOM (L4).
    fn pushCompletionNode(self: *AioHost, node: *Job, id: AsyncHost.OpId, outcome: AsyncHost.Outcome, owned_bytes: ?[]u8) void {
        node.* = .{
            .id = id,
            .path = &.{},
            .data = &.{},
            .op = .proc,
            .outcome = outcome,
            .bytes = owned_bytes,
        };
        self.mutex.lockUncancelable(self.io);
        if (id != 0 and self.cancelled_ops.remove(id)) {
            self.mutex.unlock(self.io);
            self.free(node);
            return;
        }
        self.done.push(node);
        self.finished.signal(self.io);
        self.mutex.unlock(self.io);
    }

    fn encodeJobResult(self: *AioHost, entry: *ProcEntry) ?[]u8 {
        var buf: std.ArrayList(u8) = .empty;
        // `toOwnedSlice` empties `buf` on success; `defer` frees on every
        // `return null` (an `errdefer` never runs on an optional return, L4).
        defer buf.deinit(self.gpa);
        switch (entry.job.result()) {
            .done => |done| seam.encodeProcDone(self.gpa, done, &buf) catch return null,
            .fail => |fail| seam.encodeProcFailure(self.gpa, fail, &buf) catch return null,
        }
        return buf.toOwnedSlice(self.gpa) catch null;
    }

    fn hasOpenStreams(entry: *const ProcEntry) bool {
        return entry.stream_out_fd != null or entry.stream_err_fd != null;
    }

    fn destroyEntry(self: *AioHost, waiter: *proc_wait.Waiter, entry: *ProcEntry) void {
        unregisterEntry(waiter, entry);
        closeStreamFds(entry);
        if (entry.done_node) |n| self.gpa.destroy(n);
        if (entry.pending_out_read) |p| self.gpa.destroy(p.done_node);
        if (entry.pending_err_read) |p| self.gpa.destroy(p.done_node);
        entry.job.deinit();
        entry.cap.deinit(self.gpa);
        self.gpa.destroy(entry);
    }

    /// Parallel teardown of every active background job: batch-signal
    /// `sig_first` (`SIGTERM` on VM close, `SIGINT` on CLI Ctrl-C), wait up to
    /// one shared 200 ms grace deadline using `waiter`, then batch-`SIGKILL`
    /// survivors and reap all remaining stages (doc 95 §8).
    fn hasUnsettledJobs(items: []const *ProcEntry) bool {
        for (items) |e| {
            if (!e.job_settled) return true;
        }
        return false;
    }

    fn entryDoneForTeardown(entry: *const ProcEntry) bool {
        return entry.job_settled or (entry.job.allStagesExited() and !entry.job.pipesOpen());
    }

    fn teardownAll(
        self: *AioHost,
        waiter: *proc_wait.Waiter,
        active: *std.ArrayListUnmanaged(*ProcEntry),
        by_uid: *std.AutoHashMapUnmanaged(u64, *ProcEntry),
        sig_first: std.posix.SIG,
        settle_ops: bool,
        latch_interrupt: bool,
        force_fail: ?seam.ErrorClass,
    ) void {
        // 1. Batch-signal all unsettled process groups (stage 0 is still
        //    un-reaped on every unsettled entry, so `-entry.pgid` cannot have
        //    been recycled even when direct children already exited while
        //    grandchildren still hold capture pipes open, H4).
        var any_live = false;
        for (active.items) |entry| {
            if (!entry.job_settled) {
                if (entry.reg_stdin) {
                    if (entry.job.pipes.stdin) |fd| waiter.removeFd(fd);
                    entry.reg_stdin = false;
                }
                if (entry.job.pipes.stdin) |fd| {
                    proc_host.closeFd(fd);
                    entry.job.pipes.stdin = null;
                }
                _ = std.posix.system.kill(-entry.pgid, sig_first);
                any_live = true;
            }
        }

        // 2. Single shared 200 ms grace window via OS waiter (skipped when
        //    `sig_first == .KILL`, e.g. fatal waiter error M4). Monitors BOTH
        //    process exits and captured pipe EOFs so grandchildren dying on
        //    SIGTERM exit immediately while TERM-ignoring ones escalate (H4).
        if (any_live and sig_first != .KILL) {
            const give_up = proc_host.nowNs() + teardown_grace_ns;
            var evs: [32]proc_wait.Event = undefined;
            while (true) {
                var remaining_live = false;
                for (active.items) |entry| {
                    if (!entryDoneForTeardown(entry)) {
                        remaining_live = true;
                        break;
                    }
                }
                if (!remaining_live) break;
                const now_ns = proc_host.nowNs();
                if (now_ns >= give_up) break;
                const n_ev = waiter.wait(&evs, give_up - now_ns) catch break;
                for (evs[0..n_ev]) |ev| {
                    if (ev.wakeup or ev.sigint) continue;
                    const uid = unpackUid(ev.token);
                    const sub = unpackSub(ev.token);
                    const entry = by_uid.get(uid) orelse continue;
                    if (ev.exited) {
                        if (sub >= tok_stage_base) {
                            const idx: usize = sub - tok_stage_base;
                            if (idx < entry.job.n and !entry.job.stage_exited[idx]) {
                                waiter.removeProcess(&entry.watches[idx]);
                                entry.job.noteStageExited(idx);
                            }
                        }
                        continue;
                    }
                    if (sub == tok_stdout) {
                        if (entry.job.pipes.out) |fd| {
                            if (!proc_host.drainDiscardQuantum(fd, proc_host.max_fd_quantum)) {
                                waiter.removeFd(fd);
                                entry.reg_out = false;
                                proc_host.closeFd(fd);
                                entry.job.pipes.out = null;
                            }
                        }
                    } else if (sub >= tok_stderr_base and sub < tok_stderr_base + entry.job.n) {
                        const sidx: usize = sub - tok_stderr_base;
                        if (entry.job.pipes.errs[sidx]) |fd| {
                            if (!proc_host.drainDiscardQuantum(fd, proc_host.max_fd_quantum)) {
                                waiter.removeFd(fd);
                                entry.reg_errs[sidx] = false;
                                proc_host.closeFd(fd);
                                entry.job.pipes.errs[sidx] = null;
                            }
                        }
                    }
                }
            }
        }

        // 3. Batch-SIGKILL survivors (including TERM-ignoring grandchildren
        //    still holding pipes open) BEFORE reaping stage 0 (so pgid is still
        //    pinned), then mark `alive = false` under `mutex`, reap every stage
        //    blocking, and settle ops using their pre-allocated nodes (OOM-free).
        for (active.items) |entry| {
            if (!entryDoneForTeardown(entry)) {
                _ = std.posix.system.kill(-entry.pgid, .KILL);
            }
        }
        var pending_done: Queue = .{};
        for (active.items) |entry| {
            self.mutex.lockUncancelable(self.io);
            entry.alive = false;
            _ = self.proc_jobs.remove(entry.op_id);
            self.mutex.unlock(self.io);

            for (0..entry.job.n) |i| {
                entry.job.reapStageBlocking(i);
            }
            if (settle_ops) {
                if (!entry.job_settled) {
                    entry.job.finished = true;
                    entry.job_settled = true;
                    const j = entry.done_node.?;
                    entry.done_node = null;
                    if (force_fail) |fc| {
                        j.* = .{ .id = entry.op_id, .path = &.{}, .data = &.{}, .op = .proc, .outcome = .{ .fail = fc }, .bytes = null };
                    } else {
                        const rec = self.encodeJobResult(entry);
                        const outcome: AsyncHost.Outcome = if (rec) |b| .{ .bytes = b } else .{ .fail = .other };
                        j.* = .{ .id = entry.op_id, .path = &.{}, .data = &.{}, .op = .proc, .outcome = outcome, .bytes = rec };
                    }
                    pending_done.push(j);
                }
                if (entry.pending_out_read) |pend| {
                    entry.pending_out_read = null;
                    const outcome: AsyncHost.Outcome = if (force_fail) |fc| .{ .fail = fc } else .done;
                    pend.done_node.* = .{ .id = pend.read_op_id, .path = &.{}, .data = &.{}, .op = .proc, .outcome = outcome, .bytes = null };
                    pending_done.push(pend.done_node);
                }
                if (entry.pending_err_read) |pend| {
                    entry.pending_err_read = null;
                    const outcome: AsyncHost.Outcome = if (force_fail) |fc| .{ .fail = fc } else .done;
                    pend.done_node.* = .{ .id = pend.read_op_id, .path = &.{}, .data = &.{}, .op = .proc, .outcome = outcome, .bytes = null };
                    pending_done.push(pend.done_node);
                }
            }
            self.destroyEntry(waiter, entry);
        }
        active.clearRetainingCapacity();
        by_uid.clearRetainingCapacity();

        // Publish the SIGINT latch and any torn-down job completions together
        // under one lock AFTER all children are reaped and SIGINT is ready to
        // disarm, so `next()` always observes `.interrupted` first.
        if (latch_interrupt or pending_done.head != null) {
            if (latch_interrupt) waiter.setWatchSigInt(false);
            self.mutex.lockUncancelable(self.io);
            if (latch_interrupt) self.interrupted_pending = true;
            while (pending_done.pop()) |j| {
                if (j.id != 0 and self.cancelled_ops.remove(j.id)) {
                    self.free(j);
                    continue;
                }
                self.done.push(j);
            }
            self.finished.signal(self.io);
            self.mutex.unlock(self.io);
        }
    }

    fn tryFulfillStreamRead(self: *AioHost, waiter: *proc_wait.Waiter, entry: *ProcEntry, is_stderr: bool) void {
        const fd_ptr = if (is_stderr) &entry.stream_err_fd else &entry.stream_out_fd;
        const pend_ptr = if (is_stderr) &entry.pending_err_read else &entry.pending_out_read;
        const reg_ptr = if (is_stderr) &entry.reg_stream_err else &entry.reg_stream_out;
        const tok_sub: u16 = if (is_stderr) tok_stream_err else tok_stream_out;

        const pend = pend_ptr.* orelse return;
        const fd = fd_ptr.* orelse {
            pend_ptr.* = null;
            self.pushCompletionNode(pend.done_node, pend.read_op_id, .done, null);
            return;
        };

        const want = @min(pend.max_len, 64 * 1024);
        const buf = self.gpa.alloc(u8, want) catch {
            pend_ptr.* = null;
            self.pushCompletionNode(pend.done_node, pend.read_op_id, .{ .fail = .other }, null);
            return;
        };
        while (true) {
            const rc = std.posix.system.read(fd, buf.ptr, want);
            switch (std.posix.errno(rc)) {
                .SUCCESS => {
                    const got: usize = @intCast(rc);
                    if (got == 0) {
                        // EOF
                        self.gpa.free(buf);
                        if (reg_ptr.*) {
                            waiter.removeFd(fd);
                            reg_ptr.* = false;
                        }
                        proc_host.closeFd(fd);
                        fd_ptr.* = null;
                        pend_ptr.* = null;
                        self.pushCompletionNode(pend.done_node, pend.read_op_id, .done, null);
                        return;
                    }
                    // Shrink buffer to exact length; if realloc fails, keep full buffer
                    // as the owned allocation so `free` always receives the allocated size.
                    var owned = buf;
                    if (got < buf.len) {
                        if (self.gpa.realloc(buf, got)) |shrunk| {
                            owned = shrunk;
                        } else |_| {}
                    }
                    if (reg_ptr.*) {
                        waiter.removeFd(fd);
                        reg_ptr.* = false;
                    }
                    pend_ptr.* = null;
                    self.pushCompletionNode(pend.done_node, pend.read_op_id, .{ .bytes = owned[0..got] }, owned);
                    return;
                },
                .AGAIN => {
                    self.gpa.free(buf);
                    // Watch fd for readability only while a read is pending (kernel back-pressure).
                    if (!reg_ptr.*) {
                        waiter.addFd(fd, packToken(entry.uid, tok_sub), .{ .read = true }) catch |e| {
                            proc_host.closeFd(fd);
                            fd_ptr.* = null;
                            pend_ptr.* = null;
                            self.pushCompletionNode(pend.done_node, pend.read_op_id, .{ .fail = proc_host.startClass(e) }, null);
                            return;
                        };
                        reg_ptr.* = true;
                    }
                    return;
                },
                .INTR => continue,
                else => {
                    self.gpa.free(buf);
                    if (reg_ptr.*) {
                        waiter.removeFd(fd);
                        reg_ptr.* = false;
                    }
                    proc_host.closeFd(fd);
                    fd_ptr.* = null;
                    pend_ptr.* = null;
                    self.pushCompletionNode(pend.done_node, pend.read_op_id, .{ .fail = .other }, null);
                    return;
                },
            }
        }
    }

    /// Clean up and settle an entry whose registration in `procMuxMain` failed
    /// (OOM or waiter error): kill `-pgid`, reap all stages, settle `op_id`
    /// with its pre-allocated node (OOM-free), and destroy `entry` (H3/M4/L4).
    fn failAddEntry(
        self: *AioHost,
        waiter: *proc_wait.Waiter,
        active: *std.ArrayListUnmanaged(*ProcEntry),
        by_uid: *std.AutoHashMapUnmanaged(u64, *ProcEntry),
        by_op: *std.AutoHashMapUnmanaged(AsyncHost.OpId, *ProcEntry),
        entry: *ProcEntry,
        in_active: bool,
        fail_class: seam.ErrorClass,
    ) void {
        if (in_active) {
            for (active.items, 0..) |e, idx| {
                if (e == entry) {
                    _ = active.swapRemove(idx);
                    break;
                }
            }
        }
        _ = by_uid.remove(entry.uid);
        _ = by_op.remove(entry.op_id);
        _ = std.posix.system.kill(-entry.pgid, .KILL);
        self.mutex.lockUncancelable(self.io);
        entry.alive = false;
        _ = self.proc_jobs.remove(entry.op_id);
        self.mutex.unlock(self.io);
        for (0..entry.job.n) |k| entry.job.reapStageBlocking(k);
        const node = entry.done_node.?;
        entry.done_node = null;
        self.pushCompletionNode(node, entry.op_id, .{ .fail = fail_class }, null);
        self.destroyEntry(waiter, entry);
    }

    fn procMuxMain(self: *AioHost) void {
        if (comptime !proc_host.supported) return;
        const waiter = &self.proc_waiter.?;
        var active: std.ArrayListUnmanaged(*ProcEntry) = .empty;
        defer active.deinit(self.gpa);
        var by_uid: std.AutoHashMapUnmanaged(u64, *ProcEntry) = .empty;
        defer by_uid.deinit(self.gpa);
        var by_op: std.AutoHashMapUnmanaged(AsyncHost.OpId, *ProcEntry) = .empty;
        defer by_op.deinit(self.gpa);
        var local_cmds: std.ArrayListUnmanaged(ProcCmd) = .empty;
        defer local_cmds.deinit(self.gpa);
        var rr_cursor: usize = 0;
        var evs: [64]proc_wait.Event = undefined;

        while (true) {
            // 1. Drain commands from VM thread under short lock.
            self.mutex.lockUncancelable(self.io);
            const closing = self.proc_closing;
            local_cmds.clearRetainingCapacity();
            std.mem.swap(std.ArrayListUnmanaged(ProcCmd), &local_cmds, &self.proc_cmds);
            self.mutex.unlock(self.io);

            for (local_cmds.items) |cmd| {
                switch (cmd) {
                    .add => |entry| {
                        active.append(self.gpa, entry) catch {
                            self.failAddEntry(waiter, &active, &by_uid, &by_op, entry, false, .other);
                            continue;
                        };
                        var reg_err: ?seam.ErrorClass = null;
                        by_uid.put(self.gpa, entry.uid, entry) catch {
                            reg_err = .other;
                        };
                        if (reg_err == null) {
                            by_op.put(self.gpa, entry.op_id, entry) catch {
                                reg_err = .other;
                            };
                        }
                        if (reg_err == null) {
                            if (entry.job.pipes.stdin) |fd| {
                                if (waiter.addFd(fd, packToken(entry.uid, tok_stdin), .{ .write = true })) {
                                    entry.reg_stdin = true;
                                } else |e| reg_err = proc_host.startClass(e);
                            }
                        }
                        if (reg_err == null) {
                            if (entry.job.pipes.out) |fd| {
                                if (waiter.addFd(fd, packToken(entry.uid, tok_stdout), .{ .read = true })) {
                                    entry.reg_out = true;
                                } else |e| reg_err = proc_host.startClass(e);
                            }
                        }
                        if (reg_err == null) {
                            for (0..entry.job.n) |i| {
                                if (entry.job.pipes.errs[i]) |fd| {
                                    if (waiter.addFd(fd, packToken(entry.uid, tok_stderr_base + @as(u16, @intCast(i))), .{ .read = true })) {
                                        entry.reg_errs[i] = true;
                                    } else |e| {
                                        reg_err = proc_host.startClass(e);
                                        break;
                                    }
                                }
                                if (waiter.registerProcessWatch(&entry.watches[i], packToken(entry.uid, tok_stage_base + @as(u16, @intCast(i))))) {
                                    if (entry.watches[i].already_exited) {
                                        waiter.removeProcess(&entry.watches[i]);
                                        entry.job.noteStageExited(i);
                                    }
                                } else |e| {
                                    reg_err = proc_host.startClass(e);
                                    break;
                                }
                            }
                        }
                        if (reg_err) |fc| {
                            self.failAddEntry(waiter, &active, &by_uid, &by_op, entry, true, fc);
                        }
                    },
                    .read_stream => |rs| {
                        if (by_op.get(rs.job_op_id)) |entry| {
                            if (rs.is_stderr) {
                                entry.pending_err_read = .{ .read_op_id = rs.read_op_id, .max_len = rs.max_len, .done_node = rs.done_node };
                            } else {
                                entry.pending_out_read = .{ .read_op_id = rs.read_op_id, .max_len = rs.max_len, .done_node = rs.done_node };
                            }
                            self.tryFulfillStreamRead(waiter, entry, rs.is_stderr);
                        } else {
                            // Job already gone/closed → EOF.
                            self.pushCompletionNode(rs.done_node, rs.read_op_id, .done, null);
                        }
                    },
                    .close_stream => |cs| {
                        if (by_op.get(cs.job_op_id)) |entry| {
                            const fd_ptr = if (cs.is_stderr) &entry.stream_err_fd else &entry.stream_out_fd;
                            const reg_ptr = if (cs.is_stderr) &entry.reg_stream_err else &entry.reg_stream_out;
                            const pend_ptr = if (cs.is_stderr) &entry.pending_err_read else &entry.pending_out_read;
                            if (fd_ptr.*) |fd| {
                                if (reg_ptr.*) {
                                    waiter.removeFd(fd);
                                    reg_ptr.* = false;
                                }
                                proc_host.closeFd(fd);
                                fd_ptr.* = null;
                            }
                            if (pend_ptr.*) |pend| {
                                pend_ptr.* = null;
                                self.gpa.destroy(pend.done_node);
                                self.mutex.lockUncancelable(self.io);
                                _ = self.cancelled_ops.remove(pend.read_op_id);
                                self.mutex.unlock(self.io);
                            }
                        }
                    },
                }
            }

            if (closing) {
                self.teardownAll(waiter, &active, &by_uid, .TERM, false, false, null);
                by_op.clearRetainingCapacity();
                waiter.setWatchSigInt(false);
                return;
            }

            // Arm SIGINT as soon as any newly added job is live.
            waiter.setWatchSigInt(self.handle_signals and hasUnsettledJobs(active.items));

            // 2. Step deadlines, settle finished jobs, and retire fully-closed entries.
            const now_ns = proc_host.nowNs();
            var earliest: ?u64 = null;
            var i: usize = 0;
            while (i < active.items.len) {
                const entry = active.items[i];
                if (!entry.job_settled) {
                    entry.job.stepDeadline(now_ns);
                    if (entry.job.giveUpPipes() and entry.job.pipesOpen()) {
                        if (entry.reg_stdin) {
                            if (entry.job.pipes.stdin) |fd| waiter.removeFd(fd);
                            entry.reg_stdin = false;
                        }
                        if (entry.reg_out) {
                            if (entry.job.pipes.out) |fd| waiter.removeFd(fd);
                            entry.reg_out = false;
                        }
                        for (0..entry.job.n) |s| {
                            if (entry.reg_errs[s]) {
                                if (entry.job.pipes.errs[s]) |fd| waiter.removeFd(fd);
                                entry.reg_errs[s] = false;
                            }
                        }
                        entry.job.closeAllPipes();
                    }
                    if (!entry.job.pipesOpen() and entry.job.allStagesExited()) {
                        // Flip `alive = false` under `mutex` BEFORE reaping
                        // stage 0 so `procKill` can never signal a recycled pgid (H4).
                        self.mutex.lockUncancelable(self.io);
                        entry.alive = false;
                        if (!hasOpenStreams(entry)) _ = self.proc_jobs.remove(entry.op_id);
                        self.mutex.unlock(self.io);
                        for (0..entry.job.n) |s| entry.job.reapStageBlocking(s);
                        entry.job.finished = true;
                        entry.job_settled = true;
                        const rec = self.encodeJobResult(entry);
                        const outcome: AsyncHost.Outcome = if (rec) |b| .{ .bytes = b } else .{ .fail = .other };
                        // Disarm SIGINT before waking the VM thread if no live
                        // jobs remain, so post-await Lua sees SIG_DFL immediately (H1).
                        waiter.setWatchSigInt(self.handle_signals and hasUnsettledJobs(active.items));
                        const node = entry.done_node.?;
                        entry.done_node = null;
                        self.pushCompletionNode(node, entry.op_id, outcome, rec);
                    } else if (entry.job.nextDeadlineNs(now_ns)) |rem| {
                        earliest = if (earliest) |e| @min(e, rem) else rem;
                    }
                }
                if (entry.job_settled and !hasOpenStreams(entry)) {
                    _ = by_uid.remove(entry.uid);
                    _ = by_op.remove(entry.op_id);
                    self.mutex.lockUncancelable(self.io);
                    _ = self.proc_jobs.remove(entry.op_id);
                    self.mutex.unlock(self.io);
                    self.destroyEntry(waiter, entry);
                    _ = active.swapRemove(i);
                    continue;
                }
                i += 1;
            }

            // 3. Sync SIGINT disposition and block in OS waiter.
            waiter.setWatchSigInt(self.handle_signals and hasUnsettledJobs(active.items));
            const n_ev = waiter.wait(&evs, earliest) catch {
                // Fatal waiter error (M4): mark multiplexer dead under `mutex`,
                // drain any commands queued before the flip, tear down and
                // settle every active job and pending stream read cleanly.
                self.mutex.lockUncancelable(self.io);
                self.proc_dead = true;
                local_cmds.clearRetainingCapacity();
                std.mem.swap(std.ArrayListUnmanaged(ProcCmd), &local_cmds, &self.proc_cmds);
                self.mutex.unlock(self.io);
                for (local_cmds.items) |cmd| {
                    switch (cmd) {
                        .add => |entry| self.failAddEntry(waiter, &active, &by_uid, &by_op, entry, false, .other),
                        .read_stream => |rs| self.pushCompletionNode(rs.done_node, rs.read_op_id, .{ .fail = .other }, null),
                        .close_stream => {},
                    }
                }
                self.teardownAll(waiter, &active, &by_uid, .KILL, true, false, .other);
                by_op.clearRetainingCapacity();
                waiter.setWatchSigInt(false);
                return;
            };
            if (n_ev == 0) continue;

            // Check for CLI Ctrl-C first (doc 95 §8 Q3a): tear down active jobs,
            // disarm SIGINT, latch interruption, and keep the multiplexer alive (H2).
            var got_sigint = false;
            for (evs[0..n_ev]) |ev| {
                if (ev.sigint) got_sigint = true;
            }
            if (got_sigint) {
                self.teardownAll(waiter, &active, &by_uid, .INT, true, true, null);
                by_op.clearRetainingCapacity();
                if (self.interrupt_heap) |h| h.requestInterrupt();
                continue;
            }

            // Process events starting at a rotating cursor so no flooder starves quiet jobs.
            const start_idx = rr_cursor % n_ev;
            rr_cursor +%= 1;
            for (0..n_ev) |k| {
                const ev = evs[(start_idx + k) % n_ev];
                if (ev.wakeup) continue;
                const uid = unpackUid(ev.token);
                const sub = unpackSub(ev.token);
                const entry = by_uid.get(uid) orelse continue;

                if (ev.exited) {
                    if (sub >= tok_stage_base) {
                        const sidx: usize = sub - tok_stage_base;
                        if (sidx < entry.job.n and !entry.job.stage_exited[sidx]) {
                            waiter.removeProcess(&entry.watches[sidx]);
                            entry.job.noteStageExited(sidx);
                        }
                    }
                    continue;
                }

                if (sub == tok_stdin) {
                    if (entry.job.pipes.stdin) |fd| {
                        if (ev.err or ev.hup or !proc_host.feedStdinQuantum(fd, entry.job.input, &entry.job.fed, proc_host.max_fd_quantum)) {
                            waiter.removeFd(fd);
                            entry.reg_stdin = false;
                            proc_host.closeFd(fd);
                            entry.job.pipes.stdin = null;
                        }
                    }
                } else if (sub == tok_stdout) {
                    if (entry.job.pipes.out) |fd| {
                        const stay = proc_host.drainFdQuantum(self.gpa, fd, &entry.cap.out, proc_host.max_fd_quantum) catch blk: {
                            entry.job.failed = true;
                            break :blk false;
                        };
                        if (!stay) {
                            waiter.removeFd(fd);
                            entry.reg_out = false;
                            proc_host.closeFd(fd);
                            entry.job.pipes.out = null;
                        }
                    }
                } else if (sub >= tok_stderr_base and sub < tok_stderr_base + entry.job.n) {
                    const sidx: usize = sub - tok_stderr_base;
                    if (entry.job.pipes.errs[sidx]) |fd| {
                        const stay = proc_host.drainFdQuantum(self.gpa, fd, &entry.cap.errs.items[sidx], proc_host.max_fd_quantum) catch blk: {
                            entry.job.failed = true;
                            break :blk false;
                        };
                        if (!stay) {
                            waiter.removeFd(fd);
                            entry.reg_errs[sidx] = false;
                            proc_host.closeFd(fd);
                            entry.job.pipes.errs[sidx] = null;
                        }
                    }
                } else if (sub == tok_stream_out) {
                    self.tryFulfillStreamRead(waiter, entry, false);
                } else if (sub == tok_stream_err) {
                    self.tryFulfillStreamRead(waiter, entry, true);
                }
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Tests: the real OS, in a scratch directory under `.zig-cache/tmp`.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn scratchPath(buf: []u8, tmp: *const testing.TmpDir, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache{c}tmp{c}{s}{c}{s}", .{ std.fs.path.sep, std.fs.path.sep, &tmp.sub_path, std.fs.path.sep, name }) catch unreachable;
}

test "aio host: sleeps finish in deadline order, ties in start order" {
    var h = AioHost.init(testing.allocator, mio.hostIo());
    defer h.deinit();
    const ah = h.host();
    try testing.expect(ah.vtable.start(ah.ctx, 1, .{ .sleep = 20 * std.time.ns_per_ms }));
    try testing.expect(ah.vtable.start(ah.ctx, 2, .{ .sleep = 0 }));
    try testing.expect(ah.vtable.start(ah.ctx, 3, .{ .sleep = 0 }));
    for ([_]AsyncHost.OpId{ 2, 3, 1 }) |want| {
        const c = ah.vtable.next(ah.ctx);
        try testing.expectEqual(want, c.id);
        try testing.expect(c.outcome == .done);
    }
}

test "aio host: cancel removes timer immediately" {
    var h = AioHost.init(testing.allocator, mio.hostIo());
    defer h.deinit();
    const ah = h.host();
    try testing.expect(ah.vtable.start(ah.ctx, 1, .{ .sleep = 60 * std.time.ns_per_s }));
    try testing.expect(ah.vtable.start(ah.ctx, 2, .{ .sleep = 0 }));
    try testing.expectEqual(@as(usize, 2), h.timers.count());
    ah.vtable.cancel.?(ah.ctx, 1);
    try testing.expectEqual(@as(usize, 1), h.timers.count());
    const c = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 2), c.id);
    try testing.expectEqual(@as(usize, 0), h.timers.count());
}

test "aio host: write, append and read a file; failures are classes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var h = AioHost.init(testing.allocator, mio.hostIo());
    defer h.deinit();
    const ah = h.host();
    var buf: [256]u8 = undefined;
    const f = scratchPath(&buf, &tmp, "f.txt");
    try testing.expect(ah.vtable.start(ah.ctx, 1, .{ .write = .{ .path = f, .data = "hello", .append = false } }));
    try testing.expectEqual(@as(AsyncHost.OpId, 1), ah.vtable.next(ah.ctx).id);
    try testing.expect(ah.vtable.start(ah.ctx, 2, .{ .write = .{ .path = f, .data = ", world", .append = true } }));
    try testing.expectEqual(@as(AsyncHost.OpId, 2), ah.vtable.next(ah.ctx).id);
    try testing.expect(ah.vtable.start(ah.ctx, 3, .{ .read = f }));
    const r = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 3), r.id);
    try testing.expectEqualStrings("hello, world", r.outcome.bytes);
    var mbuf: [256]u8 = undefined;
    const missing = scratchPath(&mbuf, &tmp, "missing.txt");
    try testing.expect(ah.vtable.start(ah.ctx, 4, .{ .read = missing }));
    const m = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 4), m.id);
    try testing.expectEqual(seam.ErrorClass.not_found, m.outcome.fail);
}

test "aio host: concurrent appends preserve every record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = mio.hostIo();
    var h = AioHost.init(testing.allocator, io);
    defer h.deinit();
    const ah = h.host();
    var path_buf: [256]u8 = undefined;
    const path = scratchPath(&path_buf, &tmp, "appends.txt");
    const n = 512;
    const width = 16;
    for (0..n) |i| {
        var buf: [width]u8 = undefined;
        const record = try std.fmt.bufPrint(&buf, "{d:0>15}\n", .{i});
        try testing.expect(ah.vtable.start(ah.ctx, i + 1, .{ .write = .{ .path = path, .data = record, .append = true } }));
    }
    for (0..n) |_| try testing.expect(ah.vtable.next(ah.ctx).outcome == .done);
    const bytes = try tmp.dir.readFileAlloc(io, "appends.txt", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    try testing.expectEqual(n * width, bytes.len);
    var seen: [n]bool = @splat(false);
    for (0..n) |i| {
        const record = bytes[i * width ..][0..width];
        try testing.expectEqual(@as(u8, '\n'), record[width - 1]);
        const id = try std.fmt.parseInt(usize, record[0 .. width - 1], 10);
        try testing.expect(id < n and !seen[id]);
        seen[id] = true;
    }
}

test "aio host: many reads in flight all come back once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(mio.hostIo(), .{ .sub_path = "x", .data = "x" });
    var h = AioHost.init(testing.allocator, mio.hostIo());
    defer h.deinit();
    const ah = h.host();
    var buf: [256]u8 = undefined;
    const x = scratchPath(&buf, &tmp, "x");
    const n = 64;
    var seen: [n]bool = @splat(false);
    for (0..n) |i| try testing.expect(ah.vtable.start(ah.ctx, i, .{ .read = x }));
    for (0..n) |_| {
        const c = ah.vtable.next(ah.ctx);
        try testing.expect(!seen[c.id]);
        seen[c.id] = true;
        try testing.expectEqualStrings("x", c.outcome.bytes);
    }
}

test "aio host: closing with jobs queued and timers set drops them" {
    var h = AioHost.init(testing.allocator, mio.hostIo());
    const ah = h.host();
    try testing.expect(ah.vtable.start(ah.ctx, 1, .{ .sleep = std.time.ns_per_s * 3600 }));
    try testing.expect(ah.vtable.start(ah.ctx, 2, .{ .read = "does-not-exist" }));
    h.deinit();
}

test "doc 95 §4: AioHost multiplexer runs concurrent background jobs, pipelines, kill, timeout, and parallel teardown" {
    if (!proc_host.supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var h = AioHost.init(testing.allocator, mio.hostIo());
    defer h.deinit();
    const ah = h.host();

    // No multiplexer thread before first procSpawn.
    try testing.expect(h.proc_thread == null);

    // 1. Spawn a pipeline + a quick job with stdin + a sleeping job.
    const sp1 = ah.vtable.procSpawn.?(ah.ctx, 1, .{
        .stages = &.{
            &.{ "/bin/sh", "-c", "printf 'hello'" },
            &.{ "/bin/sh", "-c", "tr a-z A-Z" },
        },
        .stdout = .capture,
        .stderr = .capture,
        .max_bytes = 256,
    });
    try testing.expect(sp1 == .job);
    try testing.expectEqual(@as(usize, 2), sp1.job.pids.len);
    try testing.expect(h.proc_thread != null);

    const sp2 = ah.vtable.procSpawn.?(ah.ctx, 2, .{
        .stages = &.{&.{ "/bin/sh", "-c", "read x; echo got $x; exit 2" }},
        .stdin = .{ .bytes = "in\n" },
        .stdout = .capture,
        .stderr = .capture,
        .max_bytes = 64,
    });
    try testing.expect(sp2 == .job);

    const sp3 = ah.vtable.procSpawn.?(ah.ctx, 3, .{
        .stages = &.{&.{ "/bin/sh", "-c", "sleep 30" }},
        .stdout = .discard,
        .stderr = .discard,
        .max_bytes = 64,
    });
    try testing.expect(sp3 == .job);

    // Collect completions for jobs 1 and 2 in whichever order they finish.
    var got1 = false;
    var got2 = false;
    while (!got1 or !got2) {
        const c = ah.vtable.next(ah.ctx);
        try testing.expect(c.outcome == .bytes);
        if (c.id == 1) got1 = true;
        if (c.id == 2) got2 = true;
    }

    // Kill job 3 and wait for its completion; killing finished job 1 returns .finished.
    try testing.expectEqual(seam.ProcKill.finished, ah.vtable.procKill.?(ah.ctx, 1, "TERM"));
    try testing.expectEqual(seam.ProcKill.bad_signal, ah.vtable.procKill.?(ah.ctx, 3, "NOPE"));
    try testing.expectEqual(seam.ProcKill.sent, ah.vtable.procKill.?(ah.ctx, 3, "SIGTERM"));
    const c3 = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 3), c3.id);
    try testing.expect(c3.outcome == .bytes);

    // Job with timeout settles as timed out even while idle.
    const sp4 = ah.vtable.procSpawn.?(ah.ctx, 4, .{
        .stages = &.{&.{ "/bin/sh", "-c", "sleep 30" }},
        .stdout = .discard,
        .stderr = .discard,
        .max_bytes = 64,
        .timeout_ns = 50 * std.time.ns_per_ms,
    });
    try testing.expect(sp4 == .job);
    const c4 = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 4), c4.id);
    try testing.expect(c4.outcome == .bytes);
    // flags byte is at offset 2; bit 3 (8) is timed_out.
    try testing.expect((c4.outcome.bytes[2] & seam.proc_flag_timed_out) != 0);
}

test "doc 95 §8: AioHost.deinit reaps lingering jobs in parallel" {
    if (!proc_host.supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var pids: [4]i32 = undefined;
    {
        var h = AioHost.init(testing.allocator, mio.hostIo());
        defer h.deinit();
        const ah = h.host();
        for (0..4) |i| {
            const sp = ah.vtable.procSpawn.?(ah.ctx, i + 1, .{
                .stages = &.{&.{ "/bin/sh", "-c", "sleep 30" }},
                .stdout = .discard,
                .stderr = .discard,
                .max_bytes = 64,
            });
            pids[i] = sp.job.pid;
        }
    }
    for (pids) |pid| {
        try testing.expect(processGroupGone(pid));
    }
}

test "doc 95 review H1/H2: SIGINT disarms when idle and multiplexer stays alive after SIGINT" {
    if (!proc_host.supported or builtin.os.tag == .windows) return error.SkipZigTest;
    var before_int: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &before_int);

    var h = AioHost.init(testing.allocator, mio.hostIo());
    h.handle_signals = true;
    defer h.deinit();
    const ah = h.host();

    // H1: spawn a short job, wait for it, and verify prior SIGINT disposition is restored immediately.
    const sp1 = ah.vtable.procSpawn.?(ah.ctx, 1, .{
        .stages = &.{&.{ "/bin/sh", "-c", "exit 0" }},
        .stdout = .discard,
        .stderr = .discard,
        .max_bytes = 64,
    });
    try testing.expect(sp1 == .job);
    const c1 = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 1), c1.id);
    try testing.expect(c1.outcome == .bytes);

    var after_idle: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &after_idle);
    try testing.expectEqual(before_int.handler.handler, after_idle.handler.handler);

    // H2: spawn a long job, wait until the multiplexer arms SIGINT, send SIGINT,
    // verify .interrupted + teardown + SIGINT disarmed + subsequent spawn succeeds.
    const sp2 = ah.vtable.procSpawn.?(ah.ctx, 2, .{
        .stages = &.{&.{ "/bin/sh", "-c", "sleep 30" }},
        .stdout = .discard,
        .stderr = .discard,
        .max_bytes = 64,
    });
    try testing.expect(sp2 == .job);

    // Wait for procMuxMain to arm SIGINT (observable via sigaction).
    var armed = false;
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        var cur: std.posix.Sigaction = undefined;
        std.posix.sigaction(.INT, null, &cur);
        if (cur.handler.handler != before_int.handler.handler) {
            armed = true;
            break;
        }
        var ts = std.posix.timespec{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
        _ = std.posix.system.nanosleep(&ts, null);
    }
    try testing.expect(armed);

    _ = std.posix.system.kill(std.posix.system.getpid(), .INT);
    const c_intr = ah.vtable.next(ah.ctx);
    try testing.expect(c_intr.outcome == .interrupted);

    // Drain the settled completion of torn-down job 2 (keeps outstanding balanced).
    const c2 = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 2), c2.id);

    // SIGINT must be restored again now that 0 jobs are active.
    var after_sigint: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, null, &after_sigint);
    try testing.expectEqual(before_int.handler.handler, after_sigint.handler.handler);

    // Clear interrupt latch (REPL boundary) and spawn a fresh job on the SAME multiplexer.
    ah.vtable.clearInterrupt.?(ah.ctx);
    const sp3 = ah.vtable.procSpawn.?(ah.ctx, 3, .{
        .stages = &.{&.{ "/bin/sh", "-c", "printf after-sigint" }},
        .stdout = .capture,
        .stderr = .discard,
        .max_bytes = 64,
    });
    try testing.expect(sp3 == .job);
    const c3 = ah.vtable.next(ah.ctx);
    try testing.expectEqual(@as(AsyncHost.OpId, 3), c3.id);
    try testing.expect(c3.outcome == .bytes);
    try testing.expect(std.mem.indexOf(u8, c3.outcome.bytes, "after-sigint") != null);
}

test "doc 95 review M5: AioHost and RealSystem.procRun leave SIGINT/SIGCHLD/SIGPIPE/SIGIO untouched" {
    if (!proc_host.supported or builtin.os.tag == .windows) return error.SkipZigTest;
    const dummy = struct {
        fn handle(_: std.posix.SIG) callconv(.c) void {}
    }.handle;
    const sigs = [_]std.posix.SIG{ .INT, .CHLD, .PIPE, .IO };
    var saved: [sigs.len]std.posix.Sigaction = undefined;
    const custom: std.posix.Sigaction = .{
        .handler = .{ .handler = &dummy },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (sigs, 0..) |s, idx| std.posix.sigaction(s, &custom, &saved[idx]);
    defer for (sigs, 0..) |s, idx| std.posix.sigaction(s, &saved[idx], null);

    // 1. RealSystem.procRun with handle_signals=false
    var real_sys = host_system.RealSystem.init(testing.allocator, mio.hostIo(), null);
    defer real_sys.deinit();
    const sys = real_sys.system();
    const r = sys.vtable.proc.?(sys.ctx, .{
        .stages = &.{&.{ "/bin/sh", "-c", "printf ok" }},
        .max_bytes = 64,
    });
    try testing.expect(r == .done);
    for (sigs) |s| {
        var cur: std.posix.Sigaction = undefined;
        std.posix.sigaction(s, null, &cur);
        try testing.expectEqual(@as(?*const fn (std.posix.SIG) callconv(.c) void, &dummy), cur.handler.handler);
    }

    // 2. AioHost.procSpawn with handle_signals=false
    var h = AioHost.init(testing.allocator, mio.hostIo());
    defer h.deinit();
    const ah = h.host();
    const sp = ah.vtable.procSpawn.?(ah.ctx, 1, .{
        .stages = &.{&.{ "/bin/sh", "-c", "printf ok" }},
        .max_bytes = 64,
    });
    try testing.expect(sp == .job);
    const c = ah.vtable.next(ah.ctx);
    try testing.expect(c.outcome == .bytes);
    for (sigs) |s| {
        var cur: std.posix.Sigaction = undefined;
        std.posix.sigaction(s, null, &cur);
        try testing.expectEqual(@as(?*const fn (std.posix.SIG) callconv(.c) void, &dummy), cur.handler.handler);
    }
}

test "doc 95 review H3: EMFILE on multi-stage spawn_pipe and sync pipe returns too_many_open_files with zero zombies" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // Start multiplexer BEFORE lowering RLIMIT_NOFILE so its epoll/eventfd are already open.
    var h = AioHost.init(testing.allocator, mio.hostIo());
    defer h.deinit();
    const ah = h.host();
    const warmup = ah.vtable.procSpawn.?(ah.ctx, 1, .{
        .stages = &.{&.{ "/bin/sh", "-c", "exit 0" }},
        .stdout = .discard,
        .stderr = .discard,
        .max_bytes = 64,
    });
    try testing.expect(warmup == .job);
    _ = ah.vtable.next(ah.ctx);

    // Count currently open fds by opening a probe fd (gets lowest free fd) and
    // set a tight soft RLIMIT_NOFILE so a 12-stage pipeline runs out of fds
    // either during pipe/spawn or during pidfd_open.
    const probe = try std.posix.openat(std.posix.AT.FDCWD, "/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    proc_host.closeFd(probe);

    const orig = try std.posix.getrlimit(.NOFILE);
    // Allow enough fds for pipeline pipes (stderr=.discard) + spawn, but not
    // 12 pidfds on top: probe + 8 guarantees hitting EMFILE on spawn or pidfd_open.
    const tight: std.posix.rlimit = .{
        .cur = @min(orig.max, @as(std.posix.rlim_t, @intCast(probe)) + 8),
        .max = orig.max,
    };
    try std.posix.setrlimit(.NOFILE, tight);
    defer std.posix.setrlimit(.NOFILE, orig) catch {};

    var stages: [12][]const []const u8 = undefined;
    const first_stage = [_][]const u8{ "/bin/sh", "-c", "echo hi" };
    const cat_stage = [_][]const u8{"/bin/cat"};
    stages[0] = &first_stage;
    for (1..12) |i| stages[i] = &cat_stage;

    const sp = ah.vtable.procSpawn.?(ah.ctx, 2, .{
        .stages = &stages,
        .stdout = .capture,
        .stderr = .discard,
        .max_bytes = 64,
    });
    try testing.expect(sp == .fail);
    try testing.expectEqual(seam.ErrorClass.too_many_open_files, sp.fail.class);

    // Sync proc_host.run under the same tight limit must also report too_many_open_files.
    var threaded = mio.signalSafeThreaded(testing.allocator);
    defer threaded.deinit();
    var cap: proc_host.Capture = .{};
    defer cap.deinit(testing.allocator);
    const sr = proc_host.run(testing.allocator, threaded.io(), null, .{
        .stages = &stages,
        .stdout = .capture,
        .stderr = .discard,
        .max_bytes = 64,
    }, &cap);
    try testing.expect(sr == .fail);
    try testing.expectEqual(seam.ErrorClass.too_many_open_files, sr.fail.class);
}

fn processGroupGone(pgid: i32) bool {
    var tries: usize = 0;
    while (tries < 60) : (tries += 1) {
        if (std.posix.system.kill(-@as(std.posix.pid_t, @intCast(pgid)), @fromBackingInt(@intCast(0))) != 0) return true;
        var ts = std.posix.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = std.posix.system.nanosleep(&ts, null);
    }
    return false;
}

test "doc 95 review H4: grandchild holding capture pipe stays killable after leader exits and leaves zero survivors on close (gk2/oc2/ot2)" {
    if (!proc_host.supported or builtin.os.tag == .windows) return error.SkipZigTest;

    // 1. gk2: direct child exits while grandchild holds captured pipe open.
    //    j:kill("KILL") must return .sent, kill the grandchild, settle the job,
    //    and return .finished afterward.
    {
        var h = AioHost.init(testing.allocator, mio.hostIo());
        defer h.deinit();
        const ah = h.host();
        const sp = ah.vtable.procSpawn.?(ah.ctx, 1, .{
            .stages = &.{&.{ "/bin/sh", "-c", "sleep 48 & echo hi; exit 0" }},
            .stdout = .capture,
            .stderr = .capture,
            .max_bytes = 256,
        });
        try testing.expect(sp == .job);
        const pgid = sp.job.pid;
        // Let `sh` exit while `sleep 48` holds the pipe open.
        var ts = std.posix.timespec{ .sec = 0, .nsec = 150 * std.time.ns_per_ms };
        _ = std.posix.system.nanosleep(&ts, null);

        try testing.expect(ah.vtable.tryNext.?(ah.ctx) == null);
        try testing.expectEqual(seam.ProcKill.sent, ah.vtable.procKill.?(ah.ctx, 1, "KILL"));
        const c = ah.vtable.next(ah.ctx);
        try testing.expectEqual(@as(AsyncHost.OpId, 1), c.id);
        try testing.expect(c.outcome == .bytes);
        try testing.expectEqual(seam.ProcKill.finished, ah.vtable.procKill.?(ah.ctx, 1, "TERM"));
        try testing.expect(processGroupGone(pgid));
    }

    // 2. oc2: direct child exits while grandchild holds captured pipe open, then VM closes.
    {
        var pgid: i32 = 0;
        {
            var h = AioHost.init(testing.allocator, mio.hostIo());
            defer h.deinit();
            const ah = h.host();
            const sp = ah.vtable.procSpawn.?(ah.ctx, 1, .{
                .stages = &.{&.{ "/bin/sh", "-c", "sleep 48 & exit 0" }},
                .stdout = .capture,
                .stderr = .capture,
                .max_bytes = 64,
            });
            try testing.expect(sp == .job);
            pgid = sp.job.pid;
            var ts = std.posix.timespec{ .sec = 0, .nsec = 150 * std.time.ns_per_ms };
            _ = std.posix.system.nanosleep(&ts, null);
        }
        try testing.expect(processGroupGone(pgid));
    }

    // 3. ot2: TERM-ignoring grandchild holding pipe open, then VM closes (escalates to SIGKILL).
    {
        var pgid: i32 = 0;
        {
            var h = AioHost.init(testing.allocator, mio.hostIo());
            defer h.deinit();
            const ah = h.host();
            const sp = ah.vtable.procSpawn.?(ah.ctx, 1, .{
                .stages = &.{&.{ "/bin/sh", "-c", "sh -c 'trap \"\" TERM; sleep 48' & wait" }},
                .stdout = .capture,
                .stderr = .capture,
                .max_bytes = 64,
            });
            try testing.expect(sp == .job);
            pgid = sp.job.pid;
            var ts = std.posix.timespec{ .sec = 0, .nsec = 150 * std.time.ns_per_ms };
            _ = std.posix.system.nanosleep(&ts, null);
        }
        try testing.expect(processGroupGone(pgid));
    }
}

test "aio host: vm aio.write and aio.append copy mutable bytes at call time (doc 94 §2.4)" {
    const gpa = testing.allocator;
    const interp = @import("interp.zig");
    const parser = @import("parser.zig");
    const compiler = @import("compiler.zig");
    const diag = @import("diag.zig");

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pbuf: [256]u8 = undefined;
    const dir_prefix = scratchPath(&pbuf, &tmp, "");

    var h = AioHost.init(gpa, mio.hostIo());
    defer h.deinit();

    var out_buf: [256]u8 = undefined;
    var sink = mio.Writer.fixed(&out_buf);
    var vm = try interp.Vm.init(gpa);
    defer vm.deinit();
    vm.out = &sink;
    try vm.enableSystem(.{ .files = true, .clock = true });
    try vm.enableAio(h.host());

    // Pass temp directory prefix via a global so the Lua script writes real
    // files through the real AioHost worker pool. Queue 8 concurrent writes
    // (> worker_count = 4) and mutate every guest `bytes` buffer immediately
    // after `aio.write` / `aio.append` before awaiting any of them.
    try vm.globals.set(gpa, try vm.heap.internValue("TMP_DIR"), try vm.heap.internValue(dir_prefix));
    const source =
        \\local n = 8
        \\local payload_len = 8192
        \\local wops = {}
        \\for i = 1, n do
        \\    local b = bytes.new(payload_len, 64 + i)
        \\    wops[i] = aio.write(TMP_DIR .. "f" .. i .. ".bin", b)
        \\    b:fill(0x58) -- overwrite immediately after queueing
        \\end
        \\for i = 1, n do assert(await(wops[i]) == true) end
        \\
        \\local aops = {}
        \\for i = 1, n do
        \\    local b = bytes.new(1024, 96 + i)
        \\    aops[i] = aio.append(TMP_DIR .. "f" .. i .. ".bin", b)
        \\    b:fill(0x59) -- overwrite immediately after queueing
        \\end
        \\for i = 1, n do assert(await(aops[i]) == true) end
        \\
        \\for i = 1, n do
        \\    local got = await aio.read(TMP_DIR .. "f" .. i .. ".bin", "b")
        \\    assert(type(got) == "bytes")
        \\    assert(#got == payload_len + 1024)
        \\    assert(got:slice(1, payload_len) == bytes.new(payload_len, 64 + i))
        \\    assert(got:slice(payload_len + 1, #got) == bytes.new(1024, 96 + i))
        \\end
        \\print("aio_host_copy_ok")
    ;

    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    _ = try vm.run(chunk.proto);
    try testing.expectEqualStrings("aio_host_copy_ok\n", sink.buffered());
}
