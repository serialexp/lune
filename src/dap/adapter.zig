//! The debug adapter (doc 86 §8.1): DAP requests in, responses and events
//! out, driving a `debug.Session`. It does no I/O of its own. A `Host`
//! supplies the transport (a blocking and a polling receive, a send), the
//! clock, the program's source and the VM's configuration, so the same
//! adapter runs under stdio (`host_stdio.zig`) and under a scripted test.
//!
//! One thread runs the adapter and the VM together. A request is handled in
//! one of three contexts:
//!
//! - **idle**, outside a run: before `launch` and `configurationDone`, and
//!   after the program ended. `serve` receives (blocking) and dispatches;
//! - **running**: between two instructions of the program, from
//!   `Driver.requests`. Only what is safe with the program live is served
//!   (breakpoints, pause, terminate, threads);
//! - **stopped**: from `Driver.stopped`, the program held in place. Every
//!   inspection and every resume request is served, and the VM waits for
//!   the one that resumes.
//!
//! A reader thread (the host's) queues the messages and, while a program
//! runs, calls `Session.notifyRequests` so the VM comes to take them.
//!
//! In **attach** mode (doc 86 §9.4) the program is an embedding host's, and
//! the adapter neither launches nor ends it. The host serves idle requests
//! with `pollOnce`; `attach` and `configurationDone` are served in any
//! context. A client that disconnects or goes away leaves the session
//! inert (`Session.quiesce`) and the host's code running; only `terminate`
//! ends anything, the host's current outermost call. The VM's writers stay
//! the host's, and the adapter tees them into `output` events.

const std = @import("std");
const wire = @import("wire.zig");
const types = @import("types.zig");
const debug = @import("../debug.zig");
const interp = @import("../interp.zig");
const parser = @import("../parser.zig");
const compiler = @import("../compiler.zig");
const ast = @import("../ast.zig");
const repl = @import("../repl.zig");
const coroutine = @import("../coroutine.zig");
const Diagnostics = @import("../diag.zig").Diagnostics;

const Allocator = std.mem.Allocator;
const Session = debug.Session;
const Stop = debug.session.Stop;
const Resume = debug.session.Resume;
const Breakpoint = debug.session.Breakpoint;
const BreakpointRequest = debug.session.BreakpointRequest;
const ExceptionFilters = debug.session.ExceptionFilters;
const Granularity = debug.session.Granularity;
const Vm = interp.Vm;
const inspect = debug.inspect;

/// What the host's receive found.
pub const Recv = union(enum) {
    /// One message body, allocated with the adapter's allocator (which
    /// frees it).
    body: []u8,
    /// Nothing queued (a non-blocking receive only).
    empty,
    /// The input is closed: the client is gone.
    eof,
};

/// DAP's `launch` arguments (§8.2) the adapter and its host act on. Members
/// the adapter does not know are ignored.
pub const LaunchConfig = struct {
    program: ?[]const u8 = null,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    stdin: ?[]const u8 = null,
    system: ?[]const u8 = null,
    stopOnEntry: bool = false,
    /// Record the run so it can be taken back (§6). On by default.
    history: bool = true,
    /// The history's memory budget (§6.3): a size such as "512MB" or "1GB".
    historyBudget: ?[]const u8 = null,
    /// `"over"` (default) or `"in"`: what `stepBack` goes back to (§6.5).
    stepBackMode: ?[]const u8 = null,
    /// Compare a scratch VM's state with the live VM's at the frontier
    /// (§6.4).
    verifyFrontier: bool = false,
    /// Optional path to a recorded `.mahinaeff` file (doc 96 §3.7). If a
    /// sibling `run.json` exists, its source hashes are verified and its
    /// execution environment is restored automatically.
    effectsFile: ?[]const u8 = null,
    /// Optional path to a `mahina test --record` recording directory
    /// containing `effects.mahinaeff` and `run.json`.
    recordingDir: ?[]const u8 = null,
    /// Optional one-shot safepoint to pause at during replay (defaults to
    /// `run.json.failed_cases[0].fail_safepoint` when replaying a test failure).
    stopAtSafepoint: ?u64 = null,
};

/// `text` as a byte count: digits, then an optional unit (`B`, `K`/`KB`,
/// `M`/`MB`, `G`/`GB`, powers of 1024, any case). Null when malformed or
/// when it overflows.
pub fn parseBytes(text: []const u8) ?usize {
    const t = std.mem.trim(u8, text, " ");
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == 0) return null;
    const n = std.fmt.parseInt(usize, t[0..i], 10) catch return null;
    const unit = std.mem.trim(u8, t[i..], " ");
    var buf: [2]u8 = undefined;
    if (unit.len > buf.len) return null;
    const u = std.ascii.lowerString(&buf, unit);
    const shift: u6 = if (u.len == 0 or std.mem.eql(u8, u, "b"))
        0
    else if (std.mem.eql(u8, u, "k") or std.mem.eql(u8, u, "kb"))
        10
    else if (std.mem.eql(u8, u, "m") or std.mem.eql(u8, u, "mb"))
        20
    else if (std.mem.eql(u8, u, "g") or std.mem.eql(u8, u, "gb"))
        30
    else
        return null;
    return std.math.shlExact(usize, n, shift) catch null;
}

/// Doc 86 §9.6: an embedding host that can log what it does to its VM, so
/// an attach session keeps history.
pub const Recorder = struct {
    ctx: *anyopaque,
    /// Log the host's operations on the VM, or stop. Called with the VM
    /// idle.
    record: *const fn (ctx: *anyopaque, on: bool) void,
    /// The maker of the VMs a replay restores keyframes into.
    scratch: debug.history.Scratch,
};

pub const Host = struct {
    ctx: *anyopaque,
    /// The next message from the client; `block` waits for one.
    recv: *const fn (ctx: *anyopaque, gpa: Allocator, block: bool) Recv,
    /// One message body to the client; the host frames it.
    send: *const fn (ctx: *anyopaque, body: []const u8) void,
    /// Which session to wake (`notifyRequests`) when a message arrives
    /// while the program runs; null stops waking. The host's reader thread
    /// calls it, so the host must serialise this against its own calls.
    watch: *const fn (ctx: *anyopaque, s: ?*Session) void,
    /// A monotonic clock, for coalescing output.
    now_ns: *const fn (ctx: *anyopaque) u64,
    /// The program's text, NUL-terminated and allocated with `gpa`, or null
    /// when it cannot be read. Launch mode only.
    read_file: ?*const fn (ctx: *anyopaque, gpa: Allocator, path: []const u8) ?[:0]u8 = null,
    /// Optional pre-configure hook to resolve `recordingDir`/`effectsFile`
    /// (verifying source hashes and filling `program`/`cwd`/`stopAtSafepoint`
    /// from sibling `run.json`). Null when ready, else why it was refused.
    resolve_launch: ?*const fn (ctx: *anyopaque, arena: Allocator, cfg: *LaunchConfig) ?[]const u8 = null,
    /// Apply the launch configuration to the VM: system groups, arguments,
    /// stdin, working directory. Null when done, else why it was refused.
    /// `program` is the resolved path. Launch mode only.
    configure: ?*const fn (ctx: *anyopaque, vm: *Vm, cfg: LaunchConfig) ?[]const u8 = null,
    /// For `restart` (§6.5): rebuild `vm` in place as a fresh, idle VM, and
    /// drop whatever the host keeps for the old run, so `configure` can
    /// apply a launch configuration to it again. Null when done, else why
    /// it could not, leaving `vm` as it was. A host that leaves this null
    /// does not offer `restart`.
    renew: ?*const fn (ctx: *anyopaque, vm: *Vm) ?[]const u8 = null,
    /// The working directory the program runs in, absolute and allocated
    /// with `gpa`, asked for once `configure` has applied `cwd`. A chunk
    /// named by a relative path (`require` finds `./mod.mah`) is resolved
    /// against it, so its breakpoints and frames use the path a client
    /// sends. Null, or a null answer, leaves such names as they are.
    cwd: ?*const fn (ctx: *anyopaque, gpa: Allocator) ?[]u8 = null,
    /// Attach mode: how the host records, or null when it cannot, and an
    /// attach session then keeps no history.
    recorder: ?Recorder = null,
};

const Context = enum { idle, running, stopped };

/// Whose program it is: the adapter's, which `launch` names and runs to its
/// end, or an embedding host's, which `attach` joins (doc 86 §9.4).
pub const Mode = enum { launch, attach };

/// A `restart` the adapter serves once the run has unwound: the request's
/// seq, and its new launch arguments as JSON (owned), if it sent any.
const PendingRestart = struct { seq: i64, args: ?[]u8 };

const Command = enum {
    initialize,
    launch,
    attach,
    configurationDone,
    setBreakpoints,
    setExceptionBreakpoints,
    threads,
    pause,
    @"continue",
    next,
    stepIn,
    stepOut,
    stackTrace,
    scopes,
    variables,
    evaluate,
    exceptionInfo,
    disconnect,
    terminate,
    stepBack,
    reverseContinue,
    loadedSources,
    source,
    restart,
};

/// How the program is compiled, here and again when a keyframe restores it.
fn compile_options(name: []const u8) compiler.Options {
    return .{ .known_globals = &interp.builtin_global_names, .chunk_name = name };
}

/// The program, compiled and kept for the run: the session borrows its
/// source until detach.
const Program = struct {
    name: []u8,
    source: [:0]u8,
    tree: ast.Ast,
    chunk: compiler.Chunk,

    fn deinit(self: *Program, gpa: Allocator) void {
        self.chunk.deinit();
        self.tree.deinit();
        gpa.free(self.source);
        gpa.free(self.name);
    }
};

/// Where `print` and `io.write` go: the program's output as `output` events.
/// Writes coalesce, since a program may print a million lines and a client
/// cannot take an event for each: pending text goes out when it is large,
/// when it has waited `flush_interval_ns`, and at every stop and at the end.
/// In attach mode each write goes to the host's writer (`downstream`)
/// first, so the host captures its output as it did undebugged.
const Sink = struct {
    adapter: *Adapter,
    category: []const u8,
    writer: std.Io.Writer,
    downstream: ?*std.Io.Writer = null,
    pending: std.ArrayList(u8) = .empty,
    /// When the oldest pending byte was written.
    since_ns: u64 = 0,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn init(adapter: *Adapter, category: []const u8) Sink {
        return .{ .adapter = adapter, .category = category, .writer = .{ .vtable = &vtable, .buffer = &.{} } };
    }

    /// The writer has no buffer of its own, so everything arrives here.
    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Sink = @fieldParentPtr("writer", w);
        const a = self.adapter;
        if (self.downstream) |d| {
            for (data[0 .. data.len - 1]) |bytes| try d.writeAll(bytes);
            try d.splatBytesAll(data[data.len - 1], splat);
            // An inert session has no client to send the text to.
            if (a.done) {
                var total: usize = data[data.len - 1].len * splat;
                for (data[0 .. data.len - 1]) |bytes| total += bytes.len;
                return total;
            }
        }
        // Text of the other stream goes out first, so the two keep their
        // order; so at most one of them has anything pending.
        const other = if (self == &a.out) &a.err else &a.out;
        if (other.pending.items.len != 0) a.emitPending(other);
        if (self.pending.items.len == 0) self.since_ns = a.host.now_ns(a.host.ctx);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            self.pending.appendSlice(a.gpa, d) catch return error.WriteFailed;
            n += d.len;
        }
        const last = data[data.len - 1];
        var i: usize = 0;
        while (i < splat) : (i += 1) self.pending.appendSlice(a.gpa, last) catch return error.WriteFailed;
        n += last.len * splat;
        a.outputWritten(self);
        return n;
    }
};

/// Bytes of pending output that go out at once.
const max_pending = 8192;
/// The most text one `output` event carries.
const max_event_text = 32 * 1024;

pub const Adapter = struct {
    gpa: Allocator,
    host: Host,
    vm: *Vm,
    session: Session = undefined,
    /// One message's scratch: reset when a message is taken.
    arena: std.heap.ArenaAllocator,
    /// One outgoing event's scratch.
    events: std.heap.ArenaAllocator,
    seq: i64 = 0,
    lines_from_1: bool = true,
    columns_from_1: bool = true,
    launched: bool = false,
    configured: bool = false,
    /// The program has run (and ended, or been ended).
    ran: bool = false,
    /// `disconnect` or `terminate` came, or the client is gone.
    done: bool = false,
    program: ?Program = null,
    /// How the program ended, when it ended in an error.
    end_err: ?interp.Error = null,
    /// The stop being served, during a stopped context.
    cur_stop: ?Stop = null,
    out: Sink = undefined,
    err: Sink = undefined,
    /// How long output may wait before it goes out, or null for never: only
    /// size, stops and the end flush it (tests).
    flush_interval_ns: ?u64 = 10 * std.time.ns_per_ms,
    exit_code: u8 = 0,
    /// `stepBackMode` is `"in"`.
    step_back_in: bool = false,
    /// The program records its run, so it can be taken back.
    recording: bool = false,
    /// The stop being served is in history, not at the frontier.
    in_history: bool = false,
    /// The uncaught error was reported on the program's stderr.
    fault_reported: bool = false,
    /// The client ended the program at its end stop.
    client_ended: bool = false,
    /// The launch arguments as JSON (owned): what a `restart` without
    /// arguments of its own relaunches with.
    launch_args: ?[]u8 = null,
    /// A `restart` request waiting for the run to unwind.
    pending_restart: ?PendingRestart = null,
    /// `breakpoint` events are held back: a restart reports only the
    /// bindings it changed.
    quiet_breakpoints: bool = false,
    /// The program's working directory (`Host.cwd`), owned. In attach mode,
    /// the host's source root.
    base_dir: ?[]u8 = null,
    mode: Mode = .launch,
    /// `attach` came (attach mode).
    attached: bool = false,
    /// The `attach` request asked to stop at the first prologue after
    /// `configurationDone`.
    attach_stop_on_entry: bool = false,
    /// An `attach` served while the program ran asked for history, which
    /// starts once the host's VM is idle again (`atIdle`, `pollOnce`), so
    /// a history never begins inside an entry whose start it lacks.
    pending_history: ?debug.history.Options = null,

    /// Build the adapter in place (the session points back at it, so it must
    /// not move) and attach to `vm`, which must be idle.
    pub fn init(self: *Adapter, gpa: Allocator, vm: *Vm, host: Host) void {
        self.setUp(gpa, vm, host, .launch);
        vm.out = &self.out.writer;
        vm.err = &self.err.writer;
    }

    /// Build the adapter in place in attach mode (doc 86 §9.4) and attach to
    /// `vm`, an embedding host's, which must be idle. Relative chunk names
    /// resolve against `source_root`. The host serves idle requests with
    /// `pollOnce`, and its writers are teed, then put back at `deinit`.
    pub fn initAttach(self: *Adapter, gpa: Allocator, vm: *Vm, host: Host, source_root: ?[]const u8) Allocator.Error!void {
        const root = if (source_root) |r| try gpa.dupe(u8, r) else null;
        self.setUp(gpa, vm, host, .attach);
        self.base_dir = root;
        self.out.downstream = vm.out;
        self.err.downstream = vm.err;
        vm.out = &self.out.writer;
        vm.err = &self.err.writer;
        host.watch(host.ctx, &self.session);
    }

    fn setUp(self: *Adapter, gpa: Allocator, vm: *Vm, host: Host, mode: Mode) void {
        self.* = .{
            .gpa = gpa,
            .host = host,
            .vm = vm,
            .arena = .init(gpa),
            .events = .init(gpa),
            .mode = mode,
        };
        self.out = .init(self, "stdout");
        self.err = .init(self, "stderr");
        self.session.attach(gpa, vm, .{
            .ctx = self,
            .stopped = &onStopped,
            .requests = &onRequests,
            .breakpoint_changed = &onBreakpointChanged,
            .console = &onConsole,
            .source_name = &sourceName,
        }, .{});
    }

    /// Detach. The VM must be idle. In attach mode the host's writers are
    /// put back; a client still connected is told the session ended.
    pub fn deinit(self: *Adapter) void {
        if (self.mode == .attach) {
            self.endSession();
            self.host.watch(self.host.ctx, null);
            // The host stops logging before the history it logs into goes.
            if (self.recording) self.host.recorder.?.record(self.host.recorder.?.ctx, false);
        }
        self.vm.out = self.out.downstream;
        self.vm.err = self.err.downstream;
        self.session.detach();
        if (self.program) |*p| p.deinit(self.gpa);
        if (self.launch_args) |b| self.gpa.free(b);
        if (self.pending_restart) |r| if (r.args) |b| self.gpa.free(b);
        if (self.base_dir) |b| self.gpa.free(b);
        self.out.pending.deinit(self.gpa);
        self.err.pending.deinit(self.gpa);
        self.arena.deinit();
        self.events.deinit();
    }

    /// Serve the client until it disconnects or goes away. Returns the
    /// adapter's exit code.
    pub fn serve(self: *Adapter) u8 {
        self.host.watch(self.host.ctx, &self.session);
        defer self.host.watch(self.host.ctx, null);
        while (!self.done) {
            if (self.pending_restart != null) {
                self.relaunch();
                continue;
            }
            if (self.launched and self.configured and !self.ran) {
                self.runProgram();
                continue;
            }
            switch (self.host.recv(self.host.ctx, self.gpa, true)) {
                .body => |b| {
                    defer self.gpa.free(b);
                    _ = self.handleBody(b, .idle);
                },
                .empty => {},
                .eof => self.done = true,
            }
        }
        return self.exit_code;
    }

    /// Attach mode: serve what the client has sent, without waiting, while
    /// the host's VM is idle; then send the output still pending.
    pub fn pollOnce(self: *Adapter) void {
        std.debug.assert(self.mode == .attach);
        self.startPendingHistory();
        while (!self.done) {
            switch (self.host.recv(self.host.ctx, self.gpa, false)) {
                .body => |b| {
                    defer self.gpa.free(b);
                    _ = self.handleBody(b, .idle);
                },
                .empty => break,
                .eof => self.quiesce(),
            }
        }
        self.flushOutput();
    }

    /// Attach mode: the session is over (the client disconnected, went
    /// away, or ended the host's call), and the host detaches it once its
    /// VM is idle.
    pub fn inert(self: *const Adapter) bool {
        return self.done;
    }

    /// Attach mode: the host's outermost call returned, so its VM is idle.
    /// A history an `attach` asked for while the program ran starts here,
    /// and the output still pending goes out, so a `print`'s tail does not
    /// wait for the next call.
    pub fn atIdle(self: *Adapter) void {
        self.startPendingHistory();
        self.flushOutput();
    }

    fn startPendingHistory(self: *Adapter) void {
        const opts = self.pending_history orelse return;
        self.pending_history = null;
        if (self.done) return;
        self.startHistory(opts) catch
            self.emitText("console", "history: out of memory starting the history; this session keeps none\n");
    }

    /// Attach mode, the VM idle (doc 86 §9.6): record from here on, with a
    /// keyframe of the VM as it is now, the history's start. On failure
    /// nothing records.
    fn startHistory(self: *Adapter, opts: debug.history.Options) Allocator.Error!void {
        const r = self.host.recorder.?;
        self.session.startRecording(opts);
        r.record(r.ctx, true);
        self.session.idleKeyframe() catch |e| {
            r.record(r.ctx, false);
            self.session.stopRecording();
            return e;
        };
        self.recording = true;
    }

    /// Attach mode: the client is gone or done, and the host's code goes on
    /// undebugged until the host detaches the session.
    fn quiesce(self: *Adapter) void {
        if (self.done) return;
        self.done = true;
        // Text no client will read; the host's writers have it all.
        self.out.pending.clearRetainingCapacity();
        self.err.pending.clearRetainingCapacity();
        self.session.quiesce();
        self.host.watch(self.host.ctx, null);
    }

    /// Attach mode: the host ends a session the client still holds.
    fn endSession(self: *Adapter) void {
        if (self.done) return;
        self.flushOutput();
        self.event("terminated", {});
        self.quiesce();
    }

    // ---- running ---------------------------------------------------------

    fn runProgram(self: *Adapter) void {
        self.ran = true;
        const result = self.session.run(self.program.?.chunk.proto);
        self.flushOutput();
        var status: u8 = 0;
        if (result) |_| {} else |err| switch (err) {
            // The client ended the program.
            error.DebugTerminated => {},
            error.Exit => status = @truncate(@as(u32, @bitCast(self.vm.exit_status))),
            // Reported at the end stop (`onStopped`).
            else => status = 1,
        }
        if (self.client_ended) status = 0;
        self.flushOutput();
        // A restart unwound the run: the session goes on with a new one.
        if (self.pending_restart != null) return;
        self.event("exited", types.ExitedEvent{ .exitCode = status });
        self.event("terminated", {});
    }

    /// Serve the pending `restart` (§6.5): the old run has unwound. The
    /// host rebuilds the VM, the program is read and compiled again (so
    /// edits since the launch take effect), and the run starts over with
    /// empty history and the same breakpoints. On failure the request
    /// fails and the session ends.
    /// Forget the pending restart: the session ends instead.
    fn dropRestart(self: *Adapter) void {
        const p = self.pending_restart orelse return;
        if (p.args) |b| self.gpa.free(b);
        self.pending_restart = null;
    }

    fn relaunch(self: *Adapter) void {
        const pending = self.pending_restart.?;
        self.pending_restart = null;
        _ = self.arena.reset(.retain_capacity);
        const req: wire.Request = .{ .seq = pending.seq, .command = "restart", .arguments = null };
        // The client's new launch arguments replace the old ones.
        if (pending.args) |text| {
            if (self.launch_args) |old| self.gpa.free(old);
            self.launch_args = text;
        }
        self.restartRun(req) catch {
            self.fail(req, "out of memory") catch {};
            self.ran = true;
            self.event("terminated", {});
        };
    }

    fn restartRun(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const a = self.arena.allocator();
        const cfg_value = std.json.parseFromSliceLeaky(std.json.Value, a, self.launch_args.?, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Written by `launch` or taken from the client's `restart`.
            else => return self.failRestart(req, "restart: the arguments are malformed"),
        };
        const cfg = wire.decodeArgs(LaunchConfig, a, .{ .seq = req.seq, .command = "launch", .arguments = cfg_value }) catch
            return self.failRestart(req, "restart: the arguments are malformed");

        var before: std.ArrayList(Breakpoint) = .empty;
        defer before.deinit(self.gpa);
        self.session.breakpointViews(&before) catch return error.OutOfMemory;
        self.session.release();
        if (self.program) |*p| p.deinit(self.gpa);
        self.program = null;
        self.vm.out = null;
        self.vm.err = null;
        if (self.host.renew.?(self.host.ctx, self.vm)) |why| {
            // The old VM stays, idle, but its program is gone.
            self.session.adopt(self.vm);
            return self.failRestart(req, why);
        }
        self.vm.out = &self.out.writer;
        self.vm.err = &self.err.writer;
        self.session.adopt(self.vm);
        self.launched = false;
        self.ran = false;
        self.recording = false;
        self.in_history = false;
        self.end_err = null;
        self.fault_reported = false;
        self.client_ended = false;
        self.exit_code = 0;

        self.quiet_breakpoints = true;
        const why = self.prepare(cfg) catch |e| {
            self.quiet_breakpoints = false;
            return e;
        };
        self.quiet_breakpoints = false;
        if (why) |w| return self.failRestart(req, w);
        // Only the bindings that changed (the program may have been edited).
        var after: std.ArrayList(Breakpoint) = .empty;
        defer after.deinit(self.gpa);
        self.session.breakpointViews(&after) catch return error.OutOfMemory;
        for (after.items) |bp| {
            const same = for (before.items) |old| {
                if (old.id == bp.id) break std.meta.eql(old, bp);
            } else false;
            if (!same) self.event("breakpoint", types.BreakpointEvent{ .reason = "changed", .breakpoint = self.toBreakpoint(bp) });
        }
        try self.respond(req, {});
    }

    /// A restart that could not start the program: the request fails, and
    /// the session ends, since there is nothing left to debug.
    fn failRestart(self: *Adapter, req: wire.Request, why: []const u8) Allocator.Error!void {
        try self.fail(req, why);
        self.ran = true;
        self.event("terminated", {});
    }

    /// The uncaught error as the CLI prints it, on the program's stderr.
    fn reportFault(self: *Adapter, err: interp.Error) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var aw: std.Io.Writer.Allocating = .init(arena.allocator());
        if (self.vm.describeFault(err, arena.allocator())) |fault| {
            repl.writeFault(&aw.writer, fault, "mahina: runtime error: ") catch return;
        } else |_| {
            aw.writer.print("mahina: runtime error: {s}\n", .{@errorName(err)}) catch return;
        }
        self.emitText("stderr", aw.writer.buffered());
    }

    // ---- the session's callbacks -----------------------------------------

    fn onStopped(ctx: *anyopaque, _: *Session, stop: Stop) Resume {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        self.flushOutput();
        if (stop.reason == .ended) {
            self.end_err = stop.err;
            if (stop.err) |err| if (!self.fault_reported) switch (err) {
                error.Exit, error.DebugTerminated => {},
                else => {
                    self.fault_reported = true;
                    self.reportFault(err);
                },
            };
            // Without history there is nothing to go back to: the end is
            // not a stop, and the run's result is what `runProgram` reports.
            if (!self.recording) return .@"continue";
        }
        self.cur_stop = stop;
        defer self.cur_stop = null;
        if (stop.in_history != self.in_history) {
            self.in_history = stop.in_history;
            self.emitText("console", if (stop.in_history)
                "history: the program is at an earlier point; continue or step to return to the present\n"
            else
                "history: back at the present\n");
        }
        self.sendStopped(stop);
        while (true) {
            switch (self.host.recv(self.host.ctx, self.gpa, true)) {
                .body => |b| {
                    defer self.gpa.free(b);
                    if (self.handleBody(b, .stopped)) |r| return r;
                },
                .empty => {},
                .eof => {
                    if (self.mode == .attach) {
                        self.quiesce();
                        return .@"continue";
                    }
                    self.done = true;
                    self.dropRestart();
                    return .terminate;
                },
            }
        }
    }

    fn onRequests(ctx: *anyopaque, s: *Session) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        self.flushDue();
        while (true) {
            switch (self.host.recv(self.host.ctx, self.gpa, false)) {
                .body => |b| {
                    defer self.gpa.free(b);
                    _ = self.handleBody(b, .running);
                },
                .empty => return,
                .eof => {
                    if (self.mode == .attach) return self.quiesce();
                    self.done = true;
                    self.dropRestart();
                    s.requestTerminate();
                    return;
                },
            }
        }
    }

    fn onBreakpointChanged(ctx: *anyopaque, _: *Session, bp: Breakpoint) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        if (self.quiet_breakpoints) return;
        self.event("breakpoint", types.BreakpointEvent{ .reason = "changed", .breakpoint = self.toBreakpoint(bp) });
    }

    fn onConsole(ctx: *anyopaque, _: *Session, text: []const u8) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        self.emitText("console", text);
        self.emitText("console", "\n");
    }

    // ---- output ----------------------------------------------------------

    /// A sink took bytes: send them on if they are many or old, else make
    /// sure the program comes back to look (`Flags.requests`).
    fn outputWritten(self: *Adapter, sink: *Sink) void {
        if (sink.pending.items.len >= max_pending or self.isDue(sink)) {
            self.emitPending(sink);
        } else if (self.flush_interval_ns != null) {
            self.session.notifyRequests();
        }
    }

    fn isDue(self: *Adapter, sink: *const Sink) bool {
        const interval = self.flush_interval_ns orelse return false;
        return self.host.now_ns(self.host.ctx) -% sink.since_ns >= interval;
    }

    /// From the request hook: send what has waited long enough, and ask to
    /// be called again while something still waits.
    fn flushDue(self: *Adapter) void {
        var waiting = false;
        for ([_]*Sink{ &self.out, &self.err }) |sink| {
            if (sink.pending.items.len == 0) continue;
            if (self.isDue(sink)) self.emitPending(sink) else waiting = true;
        }
        if (waiting) self.session.notifyRequests();
    }

    /// Send all pending output.
    fn flushOutput(self: *Adapter) void {
        self.emitPending(&self.out);
        self.emitPending(&self.err);
    }

    fn emitPending(self: *Adapter, sink: *Sink) void {
        if (sink.pending.items.len == 0) return;
        self.emitText(sink.category, sink.pending.items);
        sink.pending.clearRetainingCapacity();
    }

    /// An `output` event per `max_event_text` of `text`, which may be any
    /// bytes: invalid UTF-8 is replaced, since JSON cannot carry it.
    fn emitText(self: *Adapter, category: []const u8, text: []const u8) void {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const clean = lossy(scratch.allocator(), text) catch return;
        var rest = clean;
        while (rest.len != 0) {
            var n = @min(rest.len, max_event_text);
            if (n < rest.len) while (n > 0 and rest[n] & 0xC0 == 0x80) : (n -= 1) {};
            if (n == 0) n = @min(rest.len, max_event_text);
            self.event("output", types.OutputEvent{ .category = category, .output = rest[0..n] });
            rest = rest[n..];
        }
    }

    // ---- sending ---------------------------------------------------------

    fn event(self: *Adapter, name: []const u8, body: anytype) void {
        // Attach mode: an inert session's client is gone, and the next
        // client is another session's.
        if (self.mode == .attach and self.done) return;
        _ = self.events.reset(.retain_capacity);
        self.seq += 1;
        const bytes = wire.encodeEvent(self.events.allocator(), self.seq, name, body) catch return;
        self.host.send(self.host.ctx, bytes);
    }

    fn respond(self: *Adapter, req: wire.Request, body: anytype) Allocator.Error!void {
        self.seq += 1;
        const bytes = try wire.encodeResponse(self.arena.allocator(), self.seq, req.seq, req.command, body);
        self.host.send(self.host.ctx, bytes);
    }

    fn fail(self: *Adapter, req: wire.Request, message: []const u8) Allocator.Error!void {
        self.seq += 1;
        const bytes = try wire.encodeFailure(self.arena.allocator(), self.seq, req.seq, req.command, message);
        self.host.send(self.host.ctx, bytes);
    }

    // ---- requests --------------------------------------------------------

    /// Handle one message in `ctx`. Returns how to go on when it was a
    /// request that resumes the stopped program.
    fn handleBody(self: *Adapter, body: []const u8, ctx: Context) ?Resume {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const req = wire.parse(a, body) catch |e| {
            self.emitText("console", switch (e) {
                error.OutOfMemory => "mahina dap: out of memory\n",
                error.NotARequest => "mahina dap: ignored a message that is not a request\n",
                error.Malformed => "mahina dap: ignored a malformed message\n",
            });
            return null;
        };
        return self.dispatch(req, ctx) catch {
            self.fail(req, "out of memory") catch {};
            return null;
        };
    }

    fn dispatch(self: *Adapter, req: wire.Request, ctx: Context) Allocator.Error!?Resume {
        const cmd = std.meta.stringToEnum(Command, req.command) orelse {
            const msg = try std.fmt.allocPrint(self.arena.allocator(), "unsupported request '{s}'", .{req.command});
            try self.fail(req, msg);
            return null;
        };
        // What a running program cannot serve (§8.1).
        if (ctx == .running) switch (cmd) {
            .setBreakpoints, .setExceptionBreakpoints, .threads, .pause, .disconnect, .terminate, .attach, .configurationDone, .restart => {},
            else => {
                try self.fail(req, "the program is running");
                return null;
            },
        };
        switch (cmd) {
            .initialize => try self.initialize(req),
            .launch => try self.launch(req, ctx),
            .attach => try self.attach(req, ctx),
            .configurationDone => {
                self.configured = true;
                // Doc 86 §9.4: whichever of the host's calls runs the next
                // prologue stops there.
                if (self.mode == .attach and self.attach_stop_on_entry) {
                    self.attach_stop_on_entry = false;
                    self.session.entry_pending = true;
                    self.session.requestPause();
                }
                try self.respond(req, {});
            },
            .setBreakpoints => try self.setBreakpoints(req),
            .setExceptionBreakpoints => try self.setExceptionBreakpoints(req),
            .threads => try self.threads(req),
            .pause => {
                // Attach mode, idle: the host's next call stops at its first
                // prologue.
                if (ctx == .running or (ctx == .idle and self.mode == .attach)) self.session.requestPause();
                try self.respond(req, {});
            },
            .loadedSources => try self.loadedSources(req),
            .source => try self.sourceText(req),
            .disconnect, .terminate => return self.end(req, ctx),
            .restart => return self.restart(req, ctx),
            .@"continue", .next, .stepIn, .stepOut, .stepBack, .reverseContinue, .stackTrace, .scopes, .variables, .evaluate, .exceptionInfo => {
                if (ctx != .stopped) {
                    try self.fail(req, if (self.ran) "the program has ended" else "the program is not running");
                    return null;
                }
                return self.stopped(req, cmd);
            },
        }
        return null;
    }

    fn initialize(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const Args = struct { linesStartAt1: bool = true, columnsStartAt1: bool = true };
        const args = wire.decodeArgs(Args, self.arena.allocator(), req) catch Args{};
        self.lines_from_1 = args.linesStartAt1;
        self.columns_from_1 = args.columnsStartAt1;
        // An attach session keeps history when its host can record (doc 86
        // §9.6), and cannot restart the host's program.
        try self.respond(req, types.Capabilities{
            .supportsStepBack = self.mode == .launch or self.host.recorder != null,
            .supportsRestartRequest = self.mode == .launch and self.host.renew != null,
        });
        self.event("initialized", {});
    }

    /// `attach` (doc 86 §9.4): join the host's program where it is.
    /// `stopOnEntry` is acted on at `configurationDone`. History (§9.6), on
    /// by default when the host can record, starts now if the VM is idle,
    /// else once the host's call returns.
    fn attach(self: *Adapter, req: wire.Request, ctx: Context) Allocator.Error!void {
        if (self.mode != .attach) return self.fail(req, "attach: this adapter launches its program; use launch");
        if (self.attached) return self.fail(req, "attach: already attached");
        const Args = struct {
            stopOnEntry: bool = false,
            history: bool = true,
            historyBudget: ?[]const u8 = null,
            stepBackMode: ?[]const u8 = null,
            verifyFrontier: bool = false,
        };
        const args = wire.decodeArgs(Args, self.arena.allocator(), req) catch return self.fail(req, "attach: the arguments are malformed");
        const budget = if (args.historyBudget) |b|
            parseBytes(b) orelse return self.fail(req, "attach: `historyBudget` is not a size such as \"1GB\"")
        else
            debug.history.default_budget;
        if (args.history) if (self.host.recorder) |r| {
            const opts: debug.history.Options = .{
                .program = .none,
                .budget = budget,
                .verify_frontier = args.verifyFrontier,
                .scratch = r.scratch,
            };
            if (ctx == .idle) try self.startHistory(opts) else self.pending_history = opts;
        };
        self.attached = true;
        self.attach_stop_on_entry = args.stopOnEntry;
        self.step_back_in = if (args.stepBackMode) |m| std.mem.eql(u8, m, "in") else false;
        try self.respond(req, {});
    }

    fn launch(self: *Adapter, req: wire.Request, ctx: Context) Allocator.Error!void {
        if (self.mode == .attach) return self.fail(req, "launch: this session is attached to a host's program, which it cannot launch");
        if (self.launched or ctx != .idle) return self.fail(req, "the program was already launched");
        const cfg = wire.decodeArgs(LaunchConfig, self.arena.allocator(), req) catch return self.fail(req, "launch: the arguments are malformed");
        if (try self.prepare(cfg)) |why| return self.fail(req, why);
        // Kept for a `restart` that sends no arguments of its own.
        const text = try std.json.Stringify.valueAlloc(self.gpa, req.arguments orelse std.json.Value{ .object = .empty }, .{});
        if (self.launch_args) |old| self.gpa.free(old);
        self.launch_args = text;
        try self.respond(req, {});
    }

    /// `restart` (§6.5): end the run however it is held, then start it over
    /// (`relaunch`, once it has unwound). Only after `launch`, and only when
    /// the host can rebuild the VM.
    fn restart(self: *Adapter, req: wire.Request, ctx: Context) Allocator.Error!?Resume {
        if (self.mode == .attach) {
            try self.fail(req, "restart: this session is attached to a host's program, which it cannot restart");
            return null;
        }
        if (self.host.renew == null) {
            try self.fail(req, "restart: this host cannot restart the program");
            return null;
        }
        if (!self.launched) {
            try self.fail(req, "restart: the program was not launched");
            return null;
        }
        if (self.pending_restart != null) {
            try self.fail(req, "restart: a restart is already under way");
            return null;
        }
        if (self.done) {
            try self.fail(req, "restart: the session is ending");
            return null;
        }
        if (ctx == .idle and !self.ran) {
            try self.fail(req, "restart: the program has not started");
            return null;
        }
        // Kept past this message, whose arena is reset at the next one.
        const Args = struct { arguments: ?std.json.Value = null };
        const args = wire.decodeArgs(Args, self.arena.allocator(), req) catch Args{};
        const text = if (args.arguments) |v| try std.json.Stringify.valueAlloc(self.gpa, v, .{}) else null;
        self.pending_restart = .{ .seq = req.seq, .args = text };
        switch (ctx) {
            .stopped => return .terminate,
            .running => self.session.requestTerminate(),
            .idle => {},
        }
        return null;
    }

    /// Resolve, configure and compile the program `cfg` names, and arm its
    /// run. Null when ready, else why not (diagnostics are on stderr).
    fn prepare(self: *Adapter, cfg_in: LaunchConfig) Allocator.Error!?[]const u8 {
        const a = self.arena.allocator();
        var cfg = cfg_in;
        if (self.host.resolve_launch) |resolve| {
            if (resolve(self.host.ctx, a, &cfg)) |why| return why;
        }
        const given = cfg.program orelse return "launch needs a `program`";
        const path = if (cfg.cwd != null and !std.fs.path.isAbsolute(given))
            try std.fs.path.join(a, &.{ cfg.cwd.?, given })
        else
            given;
        cfg.program = path;
        const budget = if (cfg.historyBudget) |b|
            parseBytes(b) orelse return "launch: `historyBudget` is not a size such as \"1GB\""
        else
            debug.history.default_budget;
        const configure = self.host.configure orelse return "this host cannot launch a program";
        const read_file = self.host.read_file orelse return "this host cannot launch a program";
        if (configure(self.host.ctx, self.vm, cfg)) |why| return why;
        if (self.base_dir) |b| self.gpa.free(b);
        self.base_dir = if (self.host.cwd) |f| f(self.host.ctx, self.gpa) else null;
        const source = read_file(self.host.ctx, self.gpa, path) orelse
            return try std.fmt.allocPrint(a, "cannot read {s}", .{path});
        if (self.compile(path, source)) |why| {
            self.emitText("stderr", why);
            return "the program does not compile; see the output";
        }
        const program = &self.program.?;
        self.step_back_in = if (cfg.stepBackMode) |m| std.mem.eql(u8, m, "in") else false;
        if (cfg.history) {
            self.session.startRecording(.{
                .program = .{ .source = .{ .text = program.source, .options = compile_options(program.name) } },
                .budget = budget,
                .verify_frontier = cfg.verifyFrontier,
            });
            self.recording = true;
        }
        self.session.addSource(&program.chunk, program.source) catch return error.OutOfMemory;
        // Bind the breakpoints set so far: they are verified before the run.
        self.session.load(program.chunk.proto) catch return error.OutOfMemory;
        if (cfg.stopOnEntry) {
            self.session.entry_pending = true;
            self.session.requestPause();
        } else if (cfg.stopAtSafepoint) |sp| {
            self.session.setStopAtSafepoint(sp);
        }
        self.launched = true;
        return null;
    }

    /// Parse and compile `source` as the program. Null on success, else the
    /// diagnostics as text; takes ownership of `source` either way.
    fn compile(self: *Adapter, path: []const u8, source: [:0]u8) ?[]const u8 {
        var owned = true;
        defer if (owned) self.gpa.free(source);
        var diags = Diagnostics.init(self.gpa);
        defer diags.deinit();
        var tree = parser.parse(self.gpa, source, &diags) catch return "mahina: parse failed\n";
        var kept = false;
        defer if (!kept) tree.deinit();
        if (diags.hasErrors()) return self.diagnosticsText(path, &diags) orelse "mahina: parse failed\n";
        const name = self.gpa.dupe(u8, path) catch return "mahina: out of memory\n";
        errdefer self.gpa.free(name);
        var chunk = compiler.compileWithOptions(self.gpa, self.vm.heap, source, tree.root, &diags, compile_options(name)) catch return self.diagnosticsText(path, &diags) orelse "mahina: compile failed\n";
        if (diags.hasErrors()) {
            chunk.deinit();
            return self.diagnosticsText(path, &diags) orelse "mahina: compile failed\n";
        }
        // Warnings do not stop the run, as in the CLI.
        if (diags.count() > 0) if (self.diagnosticsText(path, &diags)) |text| self.emitText("stderr", text);
        owned = false;
        kept = true;
        self.program = .{ .name = name, .source = source, .tree = tree, .chunk = chunk };
        return null;
    }

    fn diagnosticsText(self: *Adapter, path: []const u8, diags: *const Diagnostics) ?[]const u8 {
        const a = self.arena.allocator();
        var aw: std.Io.Writer.Allocating = .init(a);
        for (diags.list.items) |d| {
            aw.writer.print("{s}:{d}: {s}: {s}\n", .{ path, d.line, @tagName(d.severity), d.message }) catch return null;
        }
        return aw.writer.buffered();
    }

    /// `disconnect` and `terminate`: end the program, however it is held.
    fn end(self: *Adapter, req: wire.Request, ctx: Context) Allocator.Error!?Resume {
        if (self.mode == .attach) return self.endAttached(req, ctx);
        // An end wins over a restart still waiting for the run to unwind.
        if (self.pending_restart) |p| {
            self.dropRestart();
            try self.fail(.{ .seq = p.seq, .command = "restart", .arguments = null }, "restart: the session ended before the restart");
        }
        try self.respond(req, {});
        self.done = true;
        switch (ctx) {
            .stopped => {
                if (self.cur_stop) |s| if (s.reason == .ended) {
                    self.client_ended = true;
                };
                return .terminate;
            },
            .running => self.session.requestTerminate(),
            .idle => {},
        }
        return null;
    }

    /// Attach mode (doc 86 §9.4): `disconnect` lets the host go on, stopped
    /// or not (`terminateDebuggee` is not honoured: the host owns its
    /// program). `terminate` ends the host's current outermost call, if one
    /// is running, and the session with it. Either way the session is
    /// inert from here.
    fn endAttached(self: *Adapter, req: wire.Request, ctx: Context) Allocator.Error!?Resume {
        self.flushOutput();
        try self.respond(req, {});
        const terminate = std.mem.eql(u8, req.command, "terminate");
        if (terminate) {
            self.event("terminated", {});
            // Asked before the session quiesces, which keeps it.
            if (ctx == .running) self.session.requestTerminate();
        }
        self.quiesce();
        return switch (ctx) {
            .stopped => if (terminate) .terminate else .@"continue",
            .running, .idle => null,
        };
    }

    fn setBreakpoints(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const SourceBreakpoint = struct { line: u32, condition: ?[]const u8 = null, hitCondition: ?[]const u8 = null };
        const Args = struct { source: types.Source = .{}, breakpoints: []const SourceBreakpoint = &.{} };
        const a = self.arena.allocator();
        const args = wire.decodeArgs(Args, a, req) catch return self.fail(req, "setBreakpoints: the arguments are malformed");
        const source = if (args.source.path) |p|
            try self.clientPath(a, p)
        else
            args.source.name orelse return self.fail(req, "setBreakpoints needs a source");
        const reqs = try a.alloc(BreakpointRequest, args.breakpoints.len);
        for (args.breakpoints, reqs) |b, *r| r.* = .{
            .line = self.toLine(b.line),
            .condition = b.condition,
            .hit_condition = b.hitCondition,
        };
        const out = try a.alloc(Breakpoint, reqs.len);
        self.session.setBreakpoints(source, reqs, out) catch return error.OutOfMemory;
        const body = try a.alloc(types.Breakpoint, out.len);
        for (out, body) |bp, *dst| dst.* = self.toBreakpoint(bp);
        try self.respond(req, types.BreakpointsBody{ .breakpoints = body });
    }

    fn setExceptionBreakpoints(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const Args = struct { filters: []const []const u8 = &.{} };
        const args = wire.decodeArgs(Args, self.arena.allocator(), req) catch return self.fail(req, "setExceptionBreakpoints: the arguments are malformed");
        var filters: ExceptionFilters = .{ .uncaught = false, .caught = false };
        for (args.filters) |f| {
            if (std.mem.eql(u8, f, "uncaught")) filters.uncaught = true;
            if (std.mem.eql(u8, f, "caught")) filters.caught = true;
        }
        self.session.setExceptionFilters(filters);
        try self.respond(req, {});
    }

    fn threads(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const a = self.arena.allocator();
        const list = self.session.threads(a) catch return error.OutOfMemory;
        const body = try a.alloc(types.Thread, list.len);
        for (list, body) |t, *dst| dst.* = .{ .id = t.id, .name = try lossy(a, t.name) };
        try self.respond(req, types.ThreadsBody{ .threads = body });
    }

    /// The requests only a stopped program serves.
    fn stopped(self: *Adapter, req: wire.Request, cmd: Command) Allocator.Error!?Resume {
        switch (cmd) {
            .@"continue" => {
                try self.respond(req, types.ContinueBody{});
                return .@"continue";
            },
            .next, .stepIn, .stepOut => return self.step(req, cmd),
            .stepBack, .reverseContinue => return self.reverse(req, cmd),
            else => try self.inspection(req, cmd),
        }
        return null;
    }

    /// The requests that read the stopped program.
    fn inspection(self: *Adapter, req: wire.Request, cmd: Command) Allocator.Error!void {
        const a = self.arena.allocator();
        switch (cmd) {
            .stackTrace => {
                const Args = struct { threadId: u32 = 1, startFrame: u32 = 0, levels: u32 = 0 };
                const args = wire.decodeArgs(Args, a, req) catch return self.malformed(req);
                const page = self.session.stackTrace(a, args.threadId, args.startFrame, args.levels) catch |e| return self.inspectFailure(req, e);
                const frames = try a.alloc(types.StackFrame, page.frames.len);
                for (page.frames, frames) |f, *dst| dst.* = try self.toFrame(f);
                try self.respond(req, types.StackTraceBody{ .stackFrames = frames, .totalFrames = page.total });
            },
            .scopes => {
                const Args = struct { frameId: u32 };
                const args = wire.decodeArgs(Args, a, req) catch return self.malformed(req);
                const list = self.session.scopes(a, args.frameId) catch |e| return self.inspectFailure(req, e);
                const body = try a.alloc(types.Scope, list.len);
                for (list, body) |s, *dst| dst.* = .{ .name = s.name, .variablesReference = s.ref, .expensive = s.expensive };
                try self.respond(req, types.ScopesBody{ .scopes = body });
            },
            .variables => {
                const Args = struct { variablesReference: u32, filter: ?[]const u8 = null, start: u32 = 0, count: u32 = 0 };
                const args = wire.decodeArgs(Args, a, req) catch return self.malformed(req);
                const filter: inspect.Filter = if (args.filter) |f|
                    (if (std.mem.eql(u8, f, "indexed")) .indexed else if (std.mem.eql(u8, f, "named")) .named else .all)
                else
                    .all;
                const list = self.session.variables(a, args.variablesReference, filter, args.start, args.count) catch |e| return self.inspectFailure(req, e);
                const body = try a.alloc(types.Variable, list.len);
                for (list, body) |v, *dst| dst.* = try toVariable(a, v);
                try self.respond(req, types.VariablesBody{ .variables = body });
            },
            .evaluate => try self.evaluate(req),
            .exceptionInfo => {
                const ex = (self.cur_stop orelse return self.fail(req, "the program is not stopped")).exception orelse
                    return self.fail(req, "the program did not stop on an error");
                const text = try lossy(a, ex.text);
                try self.respond(req, types.ExceptionInfoBody{
                    .exceptionId = if (ex.caught) "caught" else "uncaught",
                    .description = text,
                    .breakMode = if (ex.caught) "always" else "unhandled",
                    .details = .{ .message = text },
                });
            },
            else => unreachable,
        }
    }

    /// `stepBack` and `reverseContinue` (§6.5).
    fn reverse(self: *Adapter, req: wire.Request, cmd: Command) Allocator.Error!?Resume {
        if (!self.recording) {
            try self.fail(req, if (self.mode == .attach)
                (if (self.pending_history != null)
                    "history starts once the host's call returns"
                else if (self.host.recorder == null)
                    "this host cannot record, so the session keeps no history"
                else
                    "the session was attached without history")
            else
                "the program was launched without history");
            return null;
        }
        if (cmd == .reverseContinue) {
            try self.respond(req, {});
            return .reverse_continue;
        }
        const Args = struct { threadId: u32 = 1, granularity: ?[]const u8 = null };
        const args = wire.decodeArgs(Args, self.arena.allocator(), req) catch {
            try self.malformed(req);
            return null;
        };
        const granularity: Granularity = if (args.granularity) |g|
            (if (std.mem.eql(u8, g, "instruction")) .instruction else .line)
        else
            .line;
        try self.respond(req, {});
        return .{ .back = .{ .in = self.step_back_in, .granularity = granularity } };
    }

    fn loadedSources(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const a = self.arena.allocator();
        const chunks = try self.session.chunks(a);
        const sources = try a.alloc(types.Source, chunks.len);
        for (chunks, sources) |c, *s| s.* = try self.toSource(c);
        try self.respond(req, types.LoadedSourcesBody{ .sources = sources });
    }

    /// The text of a chunk named by the `sourceReference` a stack frame or
    /// `loadedSources` gave (§8.1). A source with a path is the client's to
    /// read.
    fn sourceText(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const Ref = struct { sourceReference: u32 = 0 };
        const Args = struct { sourceReference: u32 = 0, source: ?Ref = null };
        const args = wire.decodeArgs(Args, self.arena.allocator(), req) catch return self.malformed(req);
        // The reference inside `source` wins, as the protocol says.
        const ref = if (args.source) |s| (if (s.sourceReference != 0) s.sourceReference else args.sourceReference) else args.sourceReference;
        if (ref == 0) return self.fail(req, "source: only a source with a sourceReference is served; it has a path to read");
        const chunk = self.session.chunkOf(ref - 1) orelse return self.fail(req, "source: no such source");
        // A reference names a chunk by its root proto, never by a proto
        // inside it.
        if (chunk.first != ref - 1) return self.fail(req, "source: no such source");
        try self.respond(req, types.SourceBody{ .content = try lossy(self.arena.allocator(), chunk.text) });
    }

    /// How the client names a chunk: by its path, or, when its name is not
    /// a file (`=stdin`, `[string "..."]`, `<...>`), by a reference it
    /// reads with `source`.
    fn toSource(self: *Adapter, c: inspect.ChunkSource) Allocator.Error!types.Source {
        const a = self.arena.allocator();
        const clean = try lossy(a, c.name);
        if (!namesFile(clean)) return .{ .name = clean, .sourceReference = c.first + 1 };
        const path = try self.clientPath(a, clean);
        return .{ .name = std.fs.path.basename(path), .path = path };
    }

    /// Whether a chunk name is a file's path, not `=stdin`,
    /// `[string "..."]` or `<...>`.
    fn namesFile(name: []const u8) bool {
        return !(name.len == 0 or name[0] == '=' or name[0] == '[' or name[0] == '<');
    }

    /// A file name as the client names it: absolute (against the program's
    /// working directory) and normalised. Any other name is kept.
    fn clientPath(self: *const Adapter, gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
        if (!namesFile(name)) return gpa.dupe(u8, name);
        if (std.fs.path.isAbsolute(name)) return std.fs.path.resolveAlloc(gpa, &.{name});
        const base = self.base_dir orelse return gpa.dupe(u8, name);
        return std.fs.path.resolveAlloc(gpa, &.{ base, name });
    }

    /// `Driver.source_name`: breakpoints are set under client paths.
    fn sourceName(ctx: *anyopaque, gpa: Allocator, chunk: []const u8) Allocator.Error![]u8 {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        return self.clientPath(gpa, chunk);
    }

    fn step(self: *Adapter, req: wire.Request, cmd: Command) Allocator.Error!?Resume {
        const Args = struct { threadId: u32 = 1, granularity: ?[]const u8 = null };
        const args = wire.decodeArgs(Args, self.arena.allocator(), req) catch {
            try self.malformed(req);
            return null;
        };
        const at = self.session.stopped_at orelse {
            try self.fail(req, "the program is not stopped");
            return null;
        };
        if (args.threadId != threadIdOf(at.thread)) {
            try self.fail(req, "only the running coroutine can be stepped");
            return null;
        }
        const granularity: Granularity = if (args.granularity) |g|
            (if (std.mem.eql(u8, g, "instruction")) .instruction else .line)
        else
            .line;
        try self.respond(req, {});
        return .{ .step = .{
            .kind = switch (cmd) {
                .next => .over,
                .stepIn => .in,
                else => .out,
            },
            .granularity = granularity,
        } };
    }

    fn evaluate(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const Args = struct { expression: []const u8, frameId: ?u32 = null };
        const a = self.arena.allocator();
        const args = wire.decodeArgs(Args, a, req) catch return self.malformed(req);
        const outcome = blk: {
            if (args.frameId) |f| break :blk self.session.evaluateIn(f, args.expression) catch |e| return self.inspectFailure(req, e);
            break :blk self.session.evaluate(args.expression) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // The evaluator runs no guest code, so no other error comes out.
                else => return self.fail(req, "the expression could not be evaluated"),
            };
        };
        switch (outcome) {
            .ok => |val| {
                const v = self.session.describe(a, "", val) catch |e| return self.inspectFailure(req, e);
                const shown = try toVariable(a, v);
                try self.respond(req, types.EvaluateBody{
                    .result = shown.value,
                    .type = shown.type,
                    .variablesReference = shown.variablesReference,
                    .namedVariables = shown.namedVariables,
                    .indexedVariables = shown.indexedVariables,
                });
            },
            .refused, .failed => |why| try self.fail(req, try lossy(a, try a.dupe(u8, why))),
        }
    }

    fn malformed(self: *Adapter, req: wire.Request) Allocator.Error!void {
        const msg = try std.fmt.allocPrint(self.arena.allocator(), "{s}: the arguments are malformed", .{req.command});
        try self.fail(req, msg);
    }

    fn inspectFailure(self: *Adapter, req: wire.Request, e: inspect.Error) Allocator.Error!void {
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidReference => try self.fail(req, "the reference is stale: the program has run since it was given"),
            error.ReferencesExhausted => try self.fail(req, "too many references were handed out"),
            error.UnknownThread => try self.fail(req, "unknown thread"),
        }
    }

    // ---- conversions -----------------------------------------------------

    fn toLine(self: *const Adapter, client: u32) u32 {
        return if (self.lines_from_1) client else client + 1;
    }

    fn fromLine(self: *const Adapter, line: u32) u32 {
        return if (self.lines_from_1 or line == 0) line else line - 1;
    }

    fn fromColumn(self: *const Adapter, column: u32) u32 {
        return if (self.columns_from_1 or column == 0) column else column - 1;
    }

    fn toBreakpoint(self: *const Adapter, bp: Breakpoint) types.Breakpoint {
        return .{ .id = bp.id, .verified = bp.verified, .line = self.fromLine(bp.line), .message = bp.message };
    }

    fn toFrame(self: *Adapter, f: inspect.StackFrame) Allocator.Error!types.StackFrame {
        const a = self.arena.allocator();
        var src: ?types.Source = null;
        if (!f.native and f.chunk.len != 0) {
            src = if (self.session.chunkOf(f.proto_id)) |c|
                try self.toSource(c)
            else
                .{ .name = std.fs.path.basename(try lossy(a, f.chunk)) };
        }
        return .{
            .id = f.id,
            .name = try lossy(a, f.name),
            .source = src,
            .line = self.fromLine(f.line),
            .column = self.fromColumn(f.column),
            .presentationHint = if (f.native) "subtle" else null,
        };
    }

    fn sendStopped(self: *Adapter, stop: Stop) void {
        // The end of the program has no location: it is on the main stack.
        const thread: ?*coroutine.Thread = if (self.session.stopped_at) |at| at.thread else null;
        if (self.session.stopped_at == null and stop.reason != .ended) return;
        var body: types.StoppedEvent = .{ .reason = @tagName(stop.reason), .threadId = threadIdOf(thread) };
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        switch (stop.reason) {
            .breakpoint => body.hitBreakpointIds = stop.hits,
            .exception => if (stop.exception) |ex| {
                const text = lossy(scratch.allocator(), ex.text) catch "";
                body.description = "Paused on exception";
                body.text = text;
            },
            .entry => body.description = "Paused on entry",
            .pause => body.description = "Paused",
            .step => {},
            .ended => {
                // DAP has no reason for this; the client shows the words.
                body.reason = "pause";
                body.description = if (stop.err) |e| switch (e) {
                    error.Exit => "The program exited",
                    else => "The program ended with an error",
                } else "The program has ended";
            },
        }
        if (stop.description) |d| body.description = d;
        self.event("stopped", body);
    }
};

/// DAP's `threadId` for a stack: 1 is the main stack, a coroutine its header
/// id plus 1 (`inspect.ThreadInfo`).
fn threadIdOf(thread: ?*coroutine.Thread) u32 {
    return if (thread) |t| t.header.id + 1 else 1;
}

fn toVariable(a: Allocator, v: inspect.Variable) Allocator.Error!types.Variable {
    return .{
        .name = try lossy(a, v.name),
        .value = try lossy(a, v.value),
        .type = if (v.type_name.len == 0) null else v.type_name,
        .variablesReference = v.ref,
        .namedVariables = if (v.ref != 0 and v.named != 0) v.named else null,
        .indexedVariables = if (v.ref != 0 and v.indexed != 0) v.indexed else null,
    };
}

/// `bytes` as valid UTF-8: each byte that is not part of a well-formed
/// sequence becomes U+FFFD. Returns `bytes` itself when it is valid.
pub fn lossy(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + n])) {
            try out.appendSlice(a, bytes[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}
