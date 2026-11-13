//! Going back in history (doc 86 §3.1, §6.4, §6.5).
//!
//! The live VM never moves backwards: while the user is in history it stays
//! blocked in its own stop (the *frontier*), and the past is replayed in a
//! scratch VM restored from a keyframe. `go` is entered from that stop when
//! the driver answers `stepBack` or `reverseContinue`. It runs scratch VMs
//! until the client resumes forward to the frontier, and hands the live VM's
//! stop back to the session.
//!
//! A scratch VM's prologue check is `check` here, and its raise hook is
//! `raise`. They run in three modes:
//!
//! - *seek*: replay to a target position and stop there;
//! - *scan*: replay an interval, noting the latest candidate position (a
//!   line visit for `stepBack`, a breakpoint or error stop for
//!   `reverseContinue`);
//! - *run*: the client's forward step or continue, stopping as the live
//!   check does, and handing control back at the frontier.
//!
//! A scratch VM leaves its `exec` only by `Error.DebugRewind`, with the
//! reason in `Trip.pending`; `go` then reads that and builds the next one.
//!
//! An embedded VM (doc 86 §9.6) has no one `exec` to run: its host called
//! into it entry by entry. Its replay performs the host's records in order
//! (`hostreplay.zig`), each guest call running the checks as `exec` does,
//! from a keyframe taken idle between entries or inside one.

const std = @import("std");
const interp = @import("../interp.zig");
const bytecode = @import("../bytecode.zig");
const coroutine = @import("../coroutine.zig");
const keyframeser = @import("../keyframeser.zig");
const function = @import("../function.zig");
const history = @import("history.zig");
const hostreplay = @import("../hostreplay.zig");
const session_mod = @import("session.zig");

const Allocator = std.mem.Allocator;
const Vm = interp.Vm;
const Error = interp.Error;
const Proto = bytecode.Proto;
const Value = @import("../value.zig").Value;
const Session = session_mod.Session;
const Flags = session_mod.Flags;
const Stop = session_mod.Stop;
const Resume = session_mod.Resume;
const Reason = session_mod.Reason;
const Back = session_mod.Back;
const Position = session_mod.Position;
const Location = session_mod.Location;
const Granularity = session_mod.Granularity;

/// What `go` hands back to the live stop.
pub const Outcome = union(enum) {
    /// Report this stop at the frontier: the live stop is current again.
    /// Valid until the next call into the session.
    stop: Stop,
    /// The client resumed the program, so the live VM goes on from its stop.
    resumed: Resume,
};

/// Why a scratch VM left its `exec`.
const Pending = union(enum) {
    none,
    back: Back,
    reverse_continue,
    terminate,
    /// A scan reached its end.
    scanned,
    /// Forward in history reached the frontier: stop there with this stop,
    /// or, with none, go on from it.
    arrived: ?Stop,
    /// Something went wrong; the text is for the client's console.
    failed: []const u8,
};

const Candidate = struct { pos: Position, reason: Reason };

const Scan = struct {
    /// Candidates are positions before this one.
    until: Position,
    kind: enum { visit, stops },
    /// For `visit`: what counts (§6.5). `in` takes any line visit; else one
    /// in coroutine `co` at depth `depth` or less.
    in: bool = false,
    granularity: Granularity = .line,
    co: u32 = 0,
    depth: usize = 0,
    last: ?Candidate = null,
};

const Seek = struct {
    target: Position,
    reason: Reason,
    description: ?[]const u8 = null,
    /// Stop at the first prologue at or after `target`, which need not be
    /// one: the start of a history whose oldest keyframe is idle (doc 86
    /// §9.6).
    first: bool = false,
};

const Mode = union(enum) { seek: Seek, scan: Scan, run };

/// Where the user is: the position, and the stack they look at (§6.5).
const Here = struct {
    pos: Position,
    co: u32,
    /// Frames on that stack; unbounded at the end of the program.
    depth: usize,
};

/// What the live side had when history was entered, put back on leaving.
const Saved = struct {
    hits: std.ArrayList(history.HitCount) = .empty,
    protects: std.ArrayList(Session.Protect) = .empty,
    raise_seen: bool,
    raises: u64,
};

pub const Trip = struct {
    gpa: Allocator,
    /// Messages for the client's console.
    arena: std.heap.ArenaAllocator,
    /// An error stop's text while a scratch VM raises (reset at each).
    raise_arena: std.heap.ArenaAllocator,
    frontier: Position,
    frontier_stop: Stop,
    here: Here,
    /// The scratch VM being replayed, or null between two.
    vm: ?*Vm = null,
    mode: Mode = .run,
    pending: Pending = .none,
    /// The scratch VM is unwinding: every check and raise ignores the rest.
    rewinding: bool = false,
    discard: std.Io.Writer.Discarding = .init(&.{}),
    /// How many of the scratch VM's loaded chunks the breakpoint table has.
    chunks_seen: usize = 0,
    /// The scratch VM's root chunk is in the breakpoint table too.
    indexed: bool = false,
    /// The roots of the scratch VM's chunks in the breakpoint table.
    roots: std.ArrayList(*const Proto) = .empty,
    /// Where a zoom keyframe is due (§6.4), next first.
    zoom: [3]u64 = .{ 0, 0, 0 },
    zoom_n: usize = 0,
    zoom_i: usize = 0,
    /// The absolute index (`History.pureAt`) of the live run's pure call
    /// the scratch VM's next one must match, while `verify_frontier` is on.
    pure_next: u64 = 0,
    saved: Saved,

    fn deinit(self: *Trip) void {
        self.arena.deinit();
        self.raise_arena.deinit();
        self.roots.deinit(self.gpa);
        self.saved.hits.deinit(self.gpa);
        self.saved.protects.deinit(self.gpa);
    }
};

/// Enter history from the live stop `live` at `at` (null at the end of the
/// program), serve the client there, and return to the frontier.
pub fn go(s: *Session, first: Resume, live: Stop, at: ?Location) Error!Outcome {
    const vm = s.vm;
    var trip: Trip = .{
        .gpa = s.gpa,
        .arena = .init(s.gpa),
        .raise_arena = .init(s.gpa),
        .frontier = .at(history.Mark.of(vm), if (live.reason == .ended) .ended else if (live.reason == .exception) .raise else .prologue),
        .frontier_stop = undefined,
        .here = undefined,
        .saved = .{ .raise_seen = s.hooks.raise_seen, .raises = s.hooks.raises },
    };
    defer trip.deinit();
    // In the session's stop arena, which outlives this call: the stop goes
    // back to the driver when history is left (no live raise resets it
    // meanwhile; scratch raises use `Trip.raise_arena`).
    trip.frontier_stop = try dupStop(s.stop_arena.allocator(), live);
    trip.here = .{
        .pos = trip.frontier,
        .co = if (at) |a| (if (a.thread) |t| t.header.id else 0) else 0,
        .depth = if (at) |a| (if (a.thread == vm.current) vm.depth else coroutine.savedOf(vm, a.thread).depth) else std.math.maxInt(usize),
    };
    try s.breakpoints.hitCounts(s.gpa, &trip.saved.hits);
    trip.saved.protects = s.protects;
    s.protects = .empty;
    s.trip = &trip;
    defer finish(s, &trip);
    console(s, "history: stepping back from step {d}", .{trip.frontier.step});

    var req = first;
    while (true) {
        const found: Found = switch (req) {
            .back => |b| try scanBack(s, &trip, .{
                .until = trip.here.pos,
                .kind = .visit,
                .in = b.in,
                .granularity = b.granularity,
                .co = trip.here.co,
                .depth = trip.here.depth,
            }),
            .reverse_continue => try scanBack(s, &trip, .{ .until = trip.here.pos, .kind = .stops }),
            .terminate => return .{ .resumed = .terminate },
            else => unreachable,
        };
        const target: Seek = switch (found) {
            .seek => |t| t,
            // Nothing earlier: the start of history.
            .none => .{ .target = .at(s.hist.?.start().?, .prologue), .reason = .entry, .description = startText(s), .first = true },
            .cut => switch (trip.pending) {
                .terminate => return .{ .resumed = .terminate },
                else => return failedOutcome(s, &trip),
            },
        };
        const p = try seek(s, &trip, target);
        switch (p) {
            .back => |b| req = .{ .back = b },
            .reverse_continue => req = .reverse_continue,
            .terminate => return .{ .resumed = .terminate },
            .arrived => |stop| {
                if (stop) |st| {
                    s.stepping = null;
                    _ = s.hooks.flags.fetchAnd(~Flags.step, .acq_rel);
                    return .{ .stop = st };
                }
                return .{ .resumed = .@"continue" };
            },
            .failed => return failedOutcome(s, &trip),
            .none, .scanned => unreachable,
        }
    }
}

/// The client's request could not be served: say so, and report the live
/// stop again (§3.1).
fn failedOutcome(s: *Session, trip: *Trip) Outcome {
    switch (trip.pending) {
        .failed => |msg| console(s, "{s}", .{msg}),
        else => {},
    }
    s.stepping = null;
    _ = s.hooks.flags.fetchAnd(~Flags.step, .acq_rel);
    return .{ .stop = trip.frontier_stop };
}

/// Leave history: the live side is as it was at the frontier.
fn finish(s: *Session, trip: *Trip) void {
    dropScratch(s, trip);
    s.breakpoints.setHitCounts(trip.saved.hits.items);
    s.protects.deinit(s.gpa);
    s.protects = trip.saved.protects;
    trip.saved.protects = .empty;
    s.hooks.raise_seen = trip.saved.raise_seen;
    s.hooks.raises = trip.saved.raises;
    _ = s.hooks.flags.fetchAnd(~Flags.scan, .acq_rel);
    s.armHistory();
    s.trip = null;
    s.inspector.clear();
    console(s, "history: back at step {d}", .{trip.frontier.step});
}

/// A message for the client's console. One too long for the stack buffer
/// is allocated, never dropped: a failure's text (a replay that differed, a
/// function named) is often the longest message there is.
fn console(s: *Session, comptime fmt: []const u8, args: anytype) void {
    const f = s.driver.console orelse return;
    var buf: [256]u8 = undefined;
    if (std.fmt.bufPrint(&buf, fmt, args)) |text| return f(s.driver.ctx, s, text) else |_| {}
    const text = std.fmt.allocPrint(s.gpa, fmt, args) catch return f(s.driver.ctx, s, "history: a message could not be shown (out of memory)");
    defer s.gpa.free(text);
    f(s.driver.ctx, s, text);
}

fn dupStop(a: Allocator, st: Stop) Allocator.Error!Stop {
    var out = st;
    out.hits = try a.dupe(u32, st.hits);
    if (st.exception) |e| {
        var ex = e;
        ex.text = try a.dupe(u8, e.text);
        out.exception = ex;
    }
    if (st.description) |d| out.description = try a.dupe(u8, d);
    return out;
}

// ---- finding a target (§6.5) ------------------------------------------------

/// What a scan found.
const Found = union(enum) {
    /// The latest candidate before the position.
    seek: Seek,
    /// None, back to the oldest keyframe.
    none,
    /// A scan could not run to its end; `trip.pending` says why.
    cut,
};

fn startText(s: *Session) []const u8 {
    const h = &s.hist.?;
    if (h.barrier) return "the start of the history kept: a call that cannot be recorded ran just before it, and earlier steps were dropped";
    return if (h.trimmed) "the start of the history kept; earlier steps were dropped" else "the start of the program";
}

/// Scan keyframe intervals from the one before `first.until` back to the
/// oldest, until one holds a candidate.
fn scanBack(s: *Session, trip: *Trip, first: Scan) Error!Found {
    const h = &s.hist.?;
    var scan = first;
    while (true) {
        var ki = h.at(scan.until.mark()) orelse return .none;
        // The keyframe is the prologue at `until`: nothing lies between.
        if (h.keyframes.items[ki].mark().order(scan.until.mark()) == .eq and scan.until.phase == .prologue) {
            if (ki == 0) return .none;
            ki -= 1;
        }
        scan.last = null;
        const kmark = h.keyframes.items[ki].mark();
        const p = try drive(s, trip, ki, .{ .scan = scan });
        switch (p) {
            .scanned => {},
            else => {
                // The scan was cut short: the client's request is lost with it.
                trip.pending = p;
                return .cut;
            },
        }
        if (trip.mode.scan.last) |c| return .{ .seek = .{ .target = c.pos, .reason = c.reason } };
        if (ki == 0) return .none;
        scan.until = .at(kmark, .prologue);
    }
}

/// Replay to `target` and serve the client there.
fn seek(s: *Session, trip: *Trip, target: Seek) Error!Pending {
    const h = &s.hist.?;
    const ki = h.at(target.target.mark()) orelse return .{ .failed = "history: there is no saved state to go back to" };
    return drive(s, trip, ki, .{ .seek = target });
}

// ---- the scratch VM --------------------------------------------------------

/// Restore keyframe `ki` into a scratch VM and run it in `mode`, until it
/// leaves through `Error.DebugRewind` (or its program ends). Returns why.
fn drive(s: *Session, trip: *Trip, ki: usize, mode: Mode) Error!Pending {
    const h = &s.hist.?;
    trip.mode = mode;
    trip.pending = .none;
    trip.rewinding = false;
    const kf = h.keyframes.items[ki];
    const restored = if (h.options.scratch) |sc|
        sc.restore(sc.ctx, s.gpa, kf.bytes, h.options.program, h.options.natives)
    else
        keyframeser.restore(s.gpa, kf.bytes, h.options.program, h.options.natives);
    const vm = restored catch |e| switch (e) {
        error.OutOfMemory => return Error.OutOfMemory,
        else => return .{ .failed = try std.fmt.allocPrint(trip.arena.allocator(), "history: restoring the state at step {d} failed: {s}", .{ kf.step, @errorName(e) }) },
    };
    trip.vm = vm;
    h.holdLog(kf);
    trip.pure_next = h.pureFrom(kf.mark());
    defer {
        dropScratch(s, trip);
        h.releaseLog();
        s.hooks.flags.store(s.hooks.flags.load(.acquire) & ~Flags.scan, .release);
    }
    vm.shareEffectLog(&h.log);
    vm.effect_mode = .replay;
    vm.out = &trip.discard.writer;
    vm.err = &trip.discard.writer;
    vm.debug = &s.hooks;
    vm.trace.raiseSuspend();
    s.breakpoints.setHitCounts(kf.hits);
    trip.chunks_seen = 0;
    trip.indexed = false;
    if (!s.breakpoints.isEmpty()) try syncChunks(s, trip, vm);
    planZoom(trip, kf.step, h.options.zoom_steps);
    switch (mode) {
        .scan => _ = s.hooks.flags.fetchOr(Flags.scan, .acq_rel),
        else => {},
    }
    arm(s, trip);
    // Doc 86 §9.6: the host side of an embedded VM's scratch box, which
    // performs its records. The wait it had set is the one piece of box
    // state the keyframe does not hold.
    const host: ?hostreplay.Host = if (h.options.scratch) |sc| if (sc.host) |f| f(sc.ctx, vm) else null else null;
    if (host) |hst| vm.host_wait = if (kf.host_wait) hst.wait(hst.ctx) else null;
    // Idle between host entries: no frame, so no prologue of its own.
    if (vm.depth == 0) return driveHost(trip, vm, host);
    const top_proto = vm.frames[vm.depth - 1].closure.proto;
    const top_pc = vm.frames[vm.depth - 1].pc;
    // The keyframe's own prologue: the check there ran in the live VM after
    // the capture, and a restored VM resumes past it, so it runs here, with
    // the frame's last visit from before that prologue.
    check(s, trip, vm, top_proto, top_pc, kf.last) catch |e| switch (e) {
        Error.DebugRewind => return trip.pending,
        else => return e,
    };
    if (vm.host_entry != null) return driveHost(trip, vm, host);
    const outcome = vm.exec() catch |e| switch (e) {
        Error.DebugRewind => return trip.pending,
        Error.OutOfMemory => return e,
        // The program ended in an error: the live run's error, replayed.
        else => return if (trip.rewinding) trip.pending else ended(s, trip),
    };
    _ = outcome;
    return if (trip.rewinding) trip.pending else ended(s, trip);
}

/// Replay an embedded VM (doc 86 §9.6): finish the host entry the keyframe
/// was taken inside, if it was, then perform the host's records one by
/// one until the replay leaves through `Error.DebugRewind` (a stop, the
/// end of a scan, the frontier). The log always holds the frontier, a stop
/// inside the host's entry, so running out of records is a divergence.
fn driveHost(trip: *Trip, vm: *Vm, host: ?hostreplay.Host) Error!Pending {
    const hst = host orelse return .{ .failed = "history: this keyframe was taken between a host's calls, which only a host that logs its operations can replay" };
    if (vm.host_entry != null) {
        const why = hostreplay.resumeEntry(vm) catch |e| return hostFailed(trip, e);
        if (trip.rewinding) return trip.pending;
        if (why) |w| return divergedAt(trip, vm, w);
    }
    while (true) {
        const step = hostreplay.next(vm, hst) catch |e| return hostFailed(trip, e);
        // A raise hook that met the scan's end or the frontier inside a
        // call the operation settled: the rewind is due now.
        if (trip.rewinding) return trip.pending;
        switch (step) {
            .performed => {},
            .exhausted => return divergedAt(trip, vm, "the log ends before the position the replay was going to"),
            .diverged => |w| return divergedAt(trip, vm, w),
        }
    }
}

/// A host operation the replay performed failed itself.
fn hostFailed(trip: *Trip, e: hostreplay.OpError) Error!Pending {
    return switch (e) {
        error.DebugRewind => trip.pending,
        error.OutOfMemory => Error.OutOfMemory,
        // A replay appends nothing to the log.
        error.EffectLogLimit => .{ .failed = "history: the replay tried to add to the log" },
    };
}

/// The replay of an embedded VM's host records met something else than a
/// record says (doc 86 §9.6), at the driver's level: the trip ends there.
fn divergedAt(trip: *Trip, vm: *Vm, what: []const u8) Error!Pending {
    return .{ .failed = try divergenceText(trip, vm, what) };
}

fn divergenceText(trip: *Trip, vm: *Vm, what: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(trip.arena.allocator(), "history: the replay diverged from the recording at step {d}: {s}. The replay stops here", .{ vm.safepoint_seq, what });
}

/// `DebugHooks.diverged`: the same, met inside guest code (an effect
/// function's call, the host's wait), which unwinds to the driver.
pub fn diverged(trip: *Trip, vm: *Vm, what: []const u8) Error {
    const text = divergenceText(trip, vm, what) catch return Error.OutOfMemory;
    return rewind(trip, .{ .failed = text });
}

/// The replay ran to the end of the program.
fn ended(s: *Session, trip: *Trip) Error!Pending {
    switch (trip.mode) {
        .run => if (trip.frontier.phase == .ended) {
            if (s.hist.?.options.verify_frontier) verifyFrontier(s, trip);
            return .{ .arrived = trip.frontier_stop };
        },
        .scan => |sc| if (sc.until.phase == .ended) return .scanned,
        .seek => {},
    }
    return .{ .failed = "history: the replay ended before the position it was going to" };
}

fn dropScratch(s: *Session, trip: *Trip) void {
    const vm = trip.vm orelse return;
    s.breakpoints.forgetChunks(trip.roots.items) catch {};
    trip.roots.clearRetainingCapacity();
    s.protects.clearRetainingCapacity();
    s.inspector.clear();
    s.stopped_at = null;
    trip.vm = null;
    if (s.hist.?.options.scratch) |sc| return sc.drop(sc.ctx, vm);
    vm.deinit();
    s.gpa.destroy(vm);
}

/// Where a replay of `from` to its end takes zoom keyframes (§6.4): at
/// quarter points, when the distance is long.
fn planZoom(trip: *Trip, from: u64, zoom_steps: u64) void {
    trip.zoom_n = 0;
    trip.zoom_i = 0;
    const end = switch (trip.mode) {
        .seek => |sk| sk.target.step,
        .scan => |sc| sc.until.step,
        .run => return,
    };
    if (end <= from or end - from <= zoom_steps) return;
    const d = end - from;
    for (1..4) |q| {
        trip.zoom[trip.zoom_n] = from + d / 4 * q;
        trip.zoom_n += 1;
    }
}

/// The step at which the scratch VM's check is next due when no flag asks
/// for every prologue.
fn arm(s: *Session, trip: *Trip) void {
    var n: u64 = switch (trip.mode) {
        .seek => |sk| sk.target.step,
        .scan => |sc| sc.until.step,
        .run => trip.frontier.step,
    };
    if (trip.zoom_i < trip.zoom_n) n = @min(n, trip.zoom[trip.zoom_i]);
    s.hooks.next_event_step = n;
}

/// Index the chunks the scratch VM has compiled since the last call, for
/// the breakpoint table (the live VM's protos are other objects).
fn syncChunks(s: *Session, trip: *Trip, vm: *Vm) Error!void {
    if (vm.root_chunk) |rc| try addChunk(s, trip, rc.chunk.proto);
    trip.indexed = true;
    const loaded = vm.loaded_chunks.items;
    while (trip.chunks_seen < loaded.len) {
        const root = loaded[trip.chunks_seen].chunk.proto;
        trip.chunks_seen += 1;
        try addChunk(s, trip, root);
    }
}

fn addChunk(s: *Session, trip: *Trip, root: *const Proto) Error!void {
    if (root.system or s.breakpoints.hasChunk(root)) return;
    // Tracked first: the table may keep the chunk even when `addChunk`
    // fails, and `dropScratch` must still take it out.
    try trip.roots.append(s.gpa, root);
    try s.breakpoints.addChunk(root, null);
}

fn zoomKeyframe(s: *Session, trip: *Trip, vm: *Vm, proto: *const Proto, last: u32) Error!void {
    if (trip.zoom_i >= trip.zoom_n or vm.safepoint_seq < trip.zoom[trip.zoom_i]) return;
    if (!vm.canCaptureHere(proto) or vm.pending_error != null) return;
    var counts: std.ArrayList(history.HitCount) = .empty;
    defer counts.deinit(s.gpa);
    try s.breakpoints.hitCounts(s.gpa, &counts);
    s.hist.?.captureZoom(vm, counts.items, last) catch |e| switch (e) {
        error.CaptureInsideNativeActivation => return,
        error.OutOfMemory => return error.OutOfMemory,
        // A zoom keyframe is a convenience: skip the rest of them.
        else => trip.zoom_i = trip.zoom_n,
    };
    trip.zoom_i += 1;
    arm(s, trip);
}

/// A scratch VM reached an unrecordable call: history ends here, for what
/// this replay was going to (§6.2).
/// The scratch VM's call of pure host function `b` returned results of
/// `digest` at `here` (doc 86 §9.6, `verify_frontier`): it must be the live
/// run's next call, and have returned the same. A function marked
/// `MH_FN_PURE` that reads changing host state fails here, by name, before
/// the replay shows the client a history that never happened.
pub fn checkPure(s: *Session, trip: *Trip, b: *const function.HostBinding, here: history.Mark, digest: u64) Error!void {
    const step = here.step;
    const want = s.hist.?.pureAt(trip.pure_next);
    trip.pure_next += 1;
    if (want) |w| if (w.at.order(here) == .eq and w.digest == digest) return;
    const text = try std.fmt.allocPrint(trip.arena.allocator(), "history: the host function '{s}' is marked MH_FN_PURE, but called again in a replay it returned something else than in the live run (step {d}); it must not read host state that changes. The replay stops here", .{ b.name, step });
    return rewind(trip, .{ .failed = text });
}

pub fn barrier(trip: *Trip) Error {
    return rewind(trip, .{ .failed = "history: the replay reached a call that cannot be replayed (a barrier); the program is past it" });
}

/// Leave the scratch VM's run for `p`. Once a rewind is due its reason
/// stands: what the replay meets on its way out is past the position it
/// was going to. A raise hook that met the scan's end or the frontier
/// inside a host's nested call (doc 86 §9.6) leaves that call failing, and
/// the effect function's replay then reads past the end of the log, which
/// would otherwise read as a divergence.
fn rewind(trip: *Trip, p: Pending) Error {
    if (!trip.rewinding) {
        trip.pending = p;
        trip.rewinding = true;
    }
    return Error.DebugRewind;
}

/// The scratch VM's prologue check.
pub fn check(s: *Session, trip: *Trip, vm: *Vm, proto: *const Proto, pc: usize, last: u32) Error!void {
    std.debug.assert(vm == trip.vm.?);
    if (trip.rewinding) return Error.DebugRewind;
    var f = s.hooks.flags.load(.acquire);
    if (f & Flags.raise_seen != 0) {
        s.hooks.raise_seen = false;
        _ = s.hooks.flags.fetchAnd(~Flags.raise_seen, .acq_rel);
        f &= ~Flags.raise_seen;
    }
    if (f & Flags.requests != 0) {
        _ = s.hooks.flags.fetchAnd(~Flags.requests, .acq_rel);
        if (s.driver.requests) |take| take(s.driver.ctx, s);
        f = s.hooks.flags.load(.acquire);
    }
    if (f & Flags.terminate != 0) return rewind(trip, .terminate);
    const fresh = session_mod.visitStarts(proto, last, pc);
    if (!Session.stoppable(proto)) return;
    const pos: Position = .at(history.Mark.of(vm), .prologue);
    try zoomKeyframe(s, trip, vm, proto, last);
    var hits: ?[]const u32 = null;
    if (f & Flags.breakpoints != 0) {
        // Also after a first breakpoint set while stopped here: the scratch
        // VM was restored with none, so nothing of it is indexed yet.
        if (!trip.indexed or trip.chunks_seen != vm.loaded_chunks.items.len) try syncChunks(s, trip, vm);
        if (fresh) if (try s.breakpoints.at(proto, pc)) |ids| {
            hits = try s.admit(ids);
        };
    }
    const here: Location = .{ .proto = proto, .pc = pc, .thread = vm.current, .frame = vm.depth - 1 };
    switch (trip.mode) {
        .scan => |*sc| {
            if (pos.order(sc.until) != .lt) return rewind(trip, .scanned);
            switch (sc.kind) {
                .visit => {
                    const visit = fresh or sc.granularity == .instruction;
                    if (visit and (sc.in or (Session.runningId(vm) == sc.co and vm.depth <= sc.depth)))
                        sc.last = .{ .pos = pos, .reason = .step };
                },
                .stops => if (hits != null) {
                    sc.last = .{ .pos = pos, .reason = .breakpoint };
                },
            }
        },
        .seek => |sk| {
            const o = pos.order(sk.target);
            if (o == .lt or (o == .gt and !sk.first)) return;
            try stopHere(s, trip, vm, .{
                .reason = sk.reason,
                .hits = if (sk.reason == .breakpoint) hits orelse &.{} else &.{},
                .description = sk.description,
            }, here, pos);
        },
        .run => {
            const stepped = f & Flags.step != 0 and s.stepDone(fresh);
            const pause = f & Flags.pause != 0;
            if (hits == null and !pause and !stepped) {
                if (pos.order(trip.frontier) == .eq) return arrive(s, trip, null);
                return;
            }
            if (pause) _ = s.hooks.flags.fetchAnd(~Flags.pause, .acq_rel);
            const reason: Reason = if (hits != null) .breakpoint else if (pause) .pause else .step;
            const st: Stop = .{ .reason = reason, .hits = hits orelse &.{} };
            if (pos.order(trip.frontier) == .eq) return arrive(s, trip, try dupStop(s.stop_arena.allocator(), st));
            try stopHere(s, trip, vm, st, here, pos);
        },
    }
}

/// Forward in history reached the frontier: leave through `rewind`, with
/// the stop the client should see there, if any.
fn arrive(s: *Session, trip: *Trip, stop: ?Stop) Error {
    if (s.hist.?.options.verify_frontier) verifyFrontier(s, trip);
    return rewind(trip, .{ .arrived = stop });
}

/// `verifyFrontier` (§6.4): the replay and the live run, at the same
/// position, must have the same state. A position that cannot be captured
/// (a raise in a native) is not compared.
fn verifyFrontier(s: *Session, trip: *Trip) void {
    const replayed = keyframeser.encodeSnapshot(s.gpa, trip.vm.?) catch return;
    defer s.gpa.free(replayed);
    const live = keyframeser.encodeSnapshot(s.gpa, s.vm) catch return;
    defer s.gpa.free(live);
    if (!std.mem.eql(u8, replayed, live)) {
        console(s, "history: the replay differs from the live run at step {d} (this is a bug in the debugger)", .{trip.frontier.step});
    }
}

/// Stop in the scratch VM, serve the client, and carry out its answer.
fn stopHere(s: *Session, trip: *Trip, vm: *Vm, st: Stop, at: Location, pos: Position) Error!void {
    s.stepping = null;
    _ = s.hooks.flags.fetchAnd(~Flags.step, .acq_rel);
    // After a stop the program runs forward in history, as the client says.
    trip.mode = .run;
    trip.here = .{
        .pos = pos,
        .co = if (at.thread) |t| t.header.id else 0,
        .depth = if (at.thread == vm.current) vm.depth else coroutine.savedOf(vm, at.thread).depth,
    };
    s.stopped_at = at;
    var stop = st;
    stop.in_history = true;
    const r = s.driver.stopped(s.driver.ctx, s, stop);
    s.stopped_at = null;
    s.inspector.clear();
    arm(s, trip);
    switch (r) {
        .@"continue" => {},
        .step => |sp| {
            s.stepping = .{ .step = sp, .co = trip.here.co, .depth = trip.here.depth };
            _ = s.hooks.flags.fetchOr(Flags.step, .acq_rel);
        },
        .terminate => return rewind(trip, .terminate),
        .back => |b| return rewind(trip, .{ .back = b }),
        .reverse_continue => return rewind(trip, .reverse_continue),
    }
}

/// The scratch VM's raise hook: an error leaves an instruction or a native.
pub fn raise(s: *Session, trip: *Trip, vm: *Vm, err: Error, value: ?Value) void {
    std.debug.assert(vm == trip.vm.?);
    if (trip.rewinding) return;
    const pos: Position = .at(history.Mark.of(vm), .raise);
    // The hook cannot unwind: the rewind is carried out at the next
    // prologue, or when the scratch VM's `exec` fails.
    switch (trip.mode) {
        .scan => |*sc| {
            if (pos.order(sc.until) != .lt) {
                trip.pending = .scanned;
                trip.rewinding = true;
                return;
            }
            if (sc.kind != .stops) return;
            _ = trip.raise_arena.reset(.retain_capacity);
            if (s.raiseSite(vm, trip.raise_arena.allocator(), err, value) != null)
                sc.last = .{ .pos = pos, .reason = .exception };
        },
        .seek => |sk| {
            if (pos.order(sk.target) != .eq) return;
            _ = trip.raise_arena.reset(.retain_capacity);
            const site = s.raiseSite(vm, trip.raise_arena.allocator(), err, value) orelse return;
            stopHere(s, trip, vm, .{ .reason = .exception, .exception = site.ex, .description = sk.description }, site.at, pos) catch {};
        },
        .run => {
            _ = trip.raise_arena.reset(.retain_capacity);
            const site = s.raiseSite(vm, trip.raise_arena.allocator(), err, value) orelse {
                if (pos.order(trip.frontier) == .eq) {
                    if (s.hist.?.options.verify_frontier) verifyFrontier(s, trip);
                    trip.pending = .{ .arrived = null };
                    trip.rewinding = true;
                }
                return;
            };
            if (pos.order(trip.frontier) == .eq) {
                if (s.hist.?.options.verify_frontier) verifyFrontier(s, trip);
                trip.pending = .{ .arrived = trip.frontier_stop };
                trip.rewinding = true;
                return;
            }
            stopHere(s, trip, vm, .{ .reason = .exception, .exception = site.ex }, site.at, pos) catch {};
        },
    }
}
