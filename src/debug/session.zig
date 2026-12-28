//! A debug session over one live VM (doc 86 §3, §3.1, §5).
//!
//! The session attaches to a VM through `Vm.debug`. From then on every
//! dispatch prologue may call the session's check, and a stop happens in
//! place: the check calls the driver's `stopped` on the VM's own stack and
//! returns when the driver says how to go on. Nothing unwinds the VM to
//! stop it, so a stop works inside a native's re-entry, a coroutine and an
//! embedded host's own call, all of which a keyframe suspend refuses.
//!
//! The session does no I/O. Its driver, the transport, is a pair of
//! callbacks: `stopped` while the program is stopped, and `requests` when
//! the transport has flagged requests that arrived while the program ran.
//! A transport on another thread signals through `requestPause`,
//! `requestTerminate` and `notifyRequests`, which only set atomic bits.
//!
//! A session holds the JIT suspended for as long as it is attached (D3,
//! §5.6): every dispatch then runs `.full`, where the check sits, and no
//! trace runs.

const std = @import("std");
const interp = @import("../interp.zig");
const bytecode = @import("../bytecode.zig");
const coroutine = @import("../coroutine.zig");
const compiler = @import("../compiler.zig");
const breakpoints = @import("breakpoints.zig");
const eval = @import("eval.zig");
const inspect = @import("inspect.zig");
const history = @import("history.zig");
const function = @import("../function.zig");
const travel = @import("travel.zig");

const Vm = interp.Vm;
const Proto = bytecode.Proto;
const Error = interp.Error;
const Value = @import("../value.zig").Value;

/// The bits of `DebugHooks.flags`. Any set bit makes every prologue call
/// the check, so a bit stays set only while its event is outstanding.
pub const Flags = struct {
    /// Stop at the next stoppable point (a `pause` request, or the entry
    /// stop).
    pub const pause: u32 = interp.DebugHooks.flag_pause;
    /// End the program at the next prologue (`terminate`, `disconnect`).
    pub const terminate: u32 = interp.DebugHooks.flag_terminate;
    /// The transport holds requests that arrived while the program ran.
    pub const requests: u32 = interp.DebugHooks.flag_requests;
    /// Some breakpoint is set, bound or pending: test every prologue's pc,
    /// and watch for chunks loading.
    pub const breakpoints: u32 = 1 << 3;
    /// A step is under way (`Session.stepping`).
    pub const step: u32 = 1 << 4;
    /// A scratch VM is scanning history for a line visit or a stop (§6.5):
    /// look at every prologue.
    pub const scan: u32 = 1 << 6;
    /// The error in flight was seen (`DebugHooks.raise_seen`); the next
    /// prologue clears both.
    pub const raise_seen: u32 = interp.DebugHooks.flag_raise_seen;
};

/// Why the program stopped: DAP's `stopped` reasons the session produces.
pub const Reason = enum {
    /// The first stoppable point, with `Options.stop_on_entry`.
    entry,
    /// A `pause` request.
    pause,
    /// A line breakpoint (§5.2); `Stop.hits` names it.
    breakpoint,
    /// A step finished (§5.3).
    step,
    /// An error was raised that the exception filters admit (§5.4);
    /// `Stop.exception` describes it.
    exception,
    /// The program has returned, exited or died of an uncaught error
    /// (§5.5). The VM is idle; nothing runs after this stop.
    ended,
};

/// A point in the run (§6.1, §9.6): the step, the effect log's length
/// there (`history.Mark`), and where in the step. Positions order by step,
/// then cursor, then phase: the step stands still while the host works
/// between entries, or while two entries in a row raise from natives, and
/// the cursor tells those points apart.
pub const Position = struct {
    step: u64,
    cursor: usize,
    phase: Phase,

    pub const Phase = enum { prologue, raise, ended };

    pub fn at(m: history.Mark, phase: Phase) Position {
        return .{ .step = m.step, .cursor = m.cursor, .phase = phase };
    }

    pub fn mark(self: Position) history.Mark {
        return .{ .step = self.step, .cursor = self.cursor };
    }

    pub fn order(a: Position, b: Position) std.math.Order {
        return switch (a.mark().order(b.mark())) {
            .eq => std.math.order(@intFromEnum(a.phase), @intFromEnum(b.phase)),
            else => |o| o,
        };
    }
};

pub const Stop = struct {
    reason: Reason,
    /// How the program ended, for `.ended`: null when it returned.
    err: ?Error = null,
    /// For `.breakpoint`, the ids of the breakpoints bound at this pc.
    /// Valid during the stop only.
    hits: []const u32 = &.{},
    /// For `.exception`, the error. Valid during the stop only.
    exception: ?Exception = null,
    /// Words for the client when the reason alone does not say enough: a
    /// stop at the start of history says whether that is the start of the
    /// program. Valid during the stop only.
    description: ?[]const u8 = null,
    /// The stop is in history, not at the live frontier (§3.1).
    in_history: bool = false,
};

/// An error stop's error (DAP's `exceptionInfo`).
pub const Exception = struct {
    /// The error as its catcher will see it: the message of a raised
    /// string, or the text of a runtime fault with its location. A raised
    /// table is rendered by type, since no `__tostring` may run.
    text: []const u8,
    /// Something will catch it (§5.4 `caught`), or nothing will.
    caught: bool,
    err: Error,
    /// The raised value, when one exists already (`error(v)`); a runtime
    /// fault's value is made by its catcher.
    value: ?Value,
};

/// `setExceptionBreakpoints`' two filters (§5.4).
pub const ExceptionFilters = struct {
    /// Uncaught errors, on by default.
    uncaught: bool = true,
    /// Errors something catches: `pcall`, `xpcall`, a coroutine's resume.
    caught: bool = false,
};

/// What the driver says to do when a stop returns.
pub const Resume = union(enum) {
    @"continue",
    /// Run until the step stops (§5.3). A breakpoint or a pause that comes
    /// first stops instead, and ends the step.
    step: Step,
    /// End the program, as `terminate` or `disconnect` does.
    terminate,
    /// Go back (§6.5): to the latest earlier line visit, over calls unless
    /// `Back.in`. Only a session with history.
    back: Back,
    /// Go back to the latest earlier breakpoint or error stop (§6.5), or
    /// to the start of history.
    reverse_continue,
};

/// DAP's `stepBack`.
pub const Back = struct {
    /// Reverse step in (`stepBackMode: "in"`): the latest earlier line
    /// visit of any depth and coroutine.
    in: bool = false,
    granularity: Granularity = .line,
};

/// DAP's `stepIn`, `next` and `stepOut`.
pub const StepKind = enum { in, over, out };

/// DAP's `granularity`. A statement is a line here.
pub const Granularity = enum {
    /// Stop where a line visit begins (`visitStarts`).
    line,
    /// Stop at the next stoppable instruction, under the same rules.
    instruction,
};

pub const Step = struct {
    kind: StepKind,
    granularity: Granularity = .line,
};

/// The transport's side of the session.
pub const Driver = struct {
    ctx: *anyopaque,
    /// The program is stopped in place. Inspect it through the session,
    /// then say how to go on; the VM waits until this returns.
    stopped: *const fn (ctx: *anyopaque, s: *Session, stop: Stop) Resume,
    /// `notifyRequests` was called while the program ran: take the
    /// requests that came in meanwhile. The program is between two
    /// instructions; nothing here may run guest code.
    requests: ?*const fn (ctx: *anyopaque, s: *Session) void = null,
    /// A breakpoint's binding changed without a `setBreakpoints`: a chunk
    /// with its source loaded, so a pending breakpoint is now verified
    /// (DAP's `breakpoint` event, reason `changed`).
    breakpoint_changed: ?*const fn (ctx: *anyopaque, s: *Session, bp: Breakpoint) void = null,
    /// A message for the client's console (DAP's `output` event, category
    /// `console`): a breakpoint condition that cannot be evaluated.
    console: ?*const fn (ctx: *anyopaque, s: *Session, text: []const u8) void = null,
    /// The source name breakpoints are set under for a chunk named
    /// `chunk`, allocated with `gpa` (`breakpoints.Names`): a transport
    /// whose client names sources by file path resolves a relative chunk
    /// name (`require`'s `./mod.mah`) to that path. Null keeps the chunk
    /// name. It runs while the program is held, so it runs no guest code.
    source_name: ?*const fn (ctx: *anyopaque, gpa: std.mem.Allocator, chunk: []const u8) std.mem.Allocator.Error![]u8 = null,
};

pub const BreakpointRequest = breakpoints.Request;
pub const Breakpoint = breakpoints.Breakpoint;

pub const Options = struct {
    /// Stop at the first stoppable point (DAP's `stopOnEntry`).
    stop_on_entry: bool = false,
    /// Record the run and keep keyframes (§6), so the program can be taken
    /// back. Null runs forward only. The VM then records every effect into
    /// the session's log, and must not have run yet.
    history: ?history.Options = null,
};

/// A stopped program's position: the instruction about to run, or the
/// one that raised, in a frame of the running coroutine.
pub const Location = struct {
    proto: *const Proto,
    pc: usize,
    /// The stack the frame is on: the running coroutine (null is the main
    /// stack), or, for an error a native coroutine body raised with no
    /// frame of the program's of its own, the nearest resumer that has one.
    thread: ?*coroutine.Thread,
    /// The frame's index in that stack's frames: the top one, except at an
    /// error raised inside the VM's own code, where it is the topmost frame
    /// of the program's.
    frame: u32,

    /// The source line, or 0 for an instruction with no span.
    pub fn line(self: Location) u32 {
        return if (self.pc < self.proto.spans.len) self.proto.spans[self.pc].line else 0;
    }
};

/// Doc 86 §5.3: where a *line visit* begins. A pc with a line starts one
/// when the previous prologue its activation ran was on another line, or
/// was a back-edge (at or past this pc, as in `for i = 1, 3 do f(i) end`,
/// where each pass is a new visit), or when the activation has run none.
/// A breakpoint stops at the start of a visit to its line, and so does a
/// step.
///
/// `last` is the frame's `CallFrame.visit_pc` before this prologue: the VM
/// keeps it at every prologue while a session is attached, whether or not
/// the check runs there, and keyframes carry it. So a frame returned into (by a call, by
/// a coroutine's resume, or by a comparison metamethod, whose return may
/// jump) is judged by the prologue it really ran last, in the live VM and
/// in a VM restored from history alike.
pub fn visitStarts(proto: *const Proto, last: u32, pc: usize) bool {
    const line = lineOf(proto, pc);
    if (line == 0) return false;
    if (last == interp.CallFrame.no_visit) return true;
    return pc <= last or lineOf(proto, last) != line;
}

fn lineOf(proto: *const Proto, pc: usize) u32 {
    return if (pc < proto.spans.len) proto.spans[pc].line else 0;
}

pub const Session = struct {
    gpa: std.mem.Allocator,
    vm: *Vm,
    driver: Driver,
    hooks: interp.DebugHooks,
    /// The position while the program is stopped, else null.
    stopped_at: ?Location = null,
    /// The next stop for `Flags.pause` reports `.entry`.
    entry_pending: bool = false,
    /// Optional one-shot safepoint target (`LaunchConfig.stopAtSafepoint`,
    /// doc 96 §3.7): stops the run with `.pause` at the first stoppable
    /// prologue with `vm.safepoint_seq >= target`.
    stop_at_safepoint: ?u64 = null,
    breakpoints: breakpoints.Table,
    /// How many of `vm.loaded_chunks` the breakpoint table has indexed.
    /// Every chunk the VM compiles at runtime, a keyframe restore's
    /// included, is appended there (`Vm.appendLoadedChunk`), so a longer
    /// list is the signal that a chunk loaded.
    chunks_seen: usize = 0,
    /// The evaluator's scratch, reset at every evaluation.
    eval_arena: std.heap.ArenaAllocator,
    /// The ids of the breakpoints that stop at this pc.
    passing: std.ArrayList(u32) = .empty,
    /// The step under way, while `Flags.step` is set.
    stepping: ?Stepping = null,
    exception_filters: ExceptionFilters = .{},
    /// The protected calls made in Zig that are running
    /// (`DebugHooks.protect_enter`), innermost last.
    protects: std.ArrayList(Protect) = .empty,
    /// An error stop's text, reset at each one.
    stop_arena: std.heap.ArenaAllocator,
    /// The references handed out while stopped, and the sources held.
    inspector: inspect.Inspector,
    /// The log and keyframes (§6), when the session records.
    hist: ?history.History = null,
    /// Going back in history (§3.1), while the live VM waits in its stop.
    trip: ?*travel.Trip = null,
    /// The VM's effect mode and log limit before `attach`, which `detach`
    /// puts back.
    saved_effects: struct { mode: interp.EffectMode, limit: usize } = undefined,
    /// The registrations of the unflagged host functions the console has
    /// been told about (doc 86 §9.6): once each per session.
    warned: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// A protected call made in Zig: on coroutine `co` (a header id, 0 for
    /// the main stack), entered at frame depth `depth`.
    pub const Protect = struct { co: u32, depth: u32 };

    /// Where a step started (§5.3): the coroutine `C` and the depth `D` of
    /// its frame. `C` is named by its header id, 0 for the main stack, so
    /// the step never holds a pointer to a coroutine that may die and be
    /// collected before the step ends.
    const Stepping = struct {
        step: Step,
        co: u32,
        depth: usize,
    };

    /// The VM the client is looking at: a scratch VM replaying history while
    /// the user is back in it (§3.1), else the live one.
    pub fn cur(self: *Session) *Vm {
        if (self.trip) |t| if (t.vm) |v| return v;
        return self.vm;
    }

    /// Attach to `vm`, which must be idle and not already debugged. The
    /// session must stay where it is until `detach` (the VM points at it).
    /// `gpa` holds the session's own tables, never the VM heap.
    pub fn attach(self: *Session, gpa: std.mem.Allocator, vm: *Vm, driver: Driver, opts: Options) void {
        std.debug.assert(vm.debug == null);
        self.* = .{
            .gpa = gpa,
            .vm = vm,
            .driver = driver,
            .hooks = .{
                .ctx = self,
                .check = &check,
                .raise = &raise,
                .protect_enter = &protectEnter,
                .protect_leave = &protectLeave,
                .barrier = &barrier,
                .host_barrier = &hostBarrier,
                .retain = &retainHost,
                .host_returned = &hostReturned,
                .diverged = &diverged,
                .idle = &idle,
                .native_poll = &nativePoll,
            },
            .entry_pending = opts.stop_on_entry,
            .breakpoints = .init(gpa),
            .eval_arena = .init(gpa),
            .stop_arena = .init(gpa),
            .inspector = .init(gpa),
            .saved_effects = .{ .mode = vm.effect_mode, .limit = vm.effect_log_limit },
        };
        if (driver.source_name) |f| self.breakpoints.names = .{ .ctx = driver.ctx, .of = f };
        if (opts.stop_on_entry) self.hooks.flags.store(Flags.pause, .release);
        if (opts.history) |ho| self.startRecording(ho);
        vm.trace.raiseSuspend();
        vm.debug = &self.hooks;
    }

    /// For a restart (§6.5): let go of the VM, which the host rebuilds, and
    /// of everything that belonged to its run: the history, the chunks the
    /// breakpoints were bound in, their hit counts, the sources and
    /// references. The breakpoints themselves (ids, lines, conditions) and
    /// the exception filters stay, unbound until `adopt` and `load`. Not
    /// while the program is stopped or in history.
    pub fn release(self: *Session) void {
        std.debug.assert(self.stopped_at == null and self.trip == null);
        self.letGo();
        self.breakpoints.forgetAll();
        self.breakpoints.setHitCounts(&.{});
        self.inspector.reset();
        self.chunks_seen = 0;
        self.passing.clearRetainingCapacity();
        std.debug.assert(self.protects.items.len == 0);
        self.endOfRun();
        self.hooks.next_event_step = std.math.maxInt(u64);
        self.hooks.log_mark = std.math.maxInt(usize);
    }

    /// Debug `vm`, the host's rebuilt VM, after `release`. Like `attach`,
    /// it must be idle and not already debugged.
    pub fn adopt(self: *Session, vm: *Vm) void {
        std.debug.assert(vm.debug == null and self.hist == null);
        self.vm = vm;
        self.saved_effects = .{ .mode = vm.effect_mode, .limit = vm.effect_log_limit };
        vm.trace.raiseSuspend();
        vm.debug = &self.hooks;
    }

    /// Every breakpoint as the client sees it, appended to `out`.
    pub fn breakpointViews(self: *const Session, out: *std.ArrayList(Breakpoint)) Error!void {
        try self.breakpoints.views(self.gpa, out);
    }

    /// Undo what `attach` and `startRecording` did to the VM.
    fn letGo(self: *Session) void {
        std.debug.assert(self.vm.debug == &self.hooks);
        self.vm.debug = null;
        self.vm.trace.lowerSuspend();
        if (self.hist != null) self.stopRecording();
    }

    /// Stop recording and free the history (`startRecording`'s undo). The
    /// VM must be idle, and not in history.
    pub fn stopRecording(self: *Session) void {
        std.debug.assert(self.trip == null);
        const h = &self.hist.?;
        // The VM gets a log of its own back before the session's goes.
        // Failing to allocate one leaves it sharing a log that is freed,
        // so it must not run again.
        self.vm.unshareEffectLog() catch @panic("out of memory detaching a recording session");
        self.vm.effect_mode = self.saved_effects.mode;
        self.vm.effect_log_limit = self.saved_effects.limit;
        h.deinit();
        self.hist = null;
        self.hooks.next_event_step = std.math.maxInt(u64);
        self.hooks.log_mark = std.math.maxInt(usize);
    }

    /// Begin recording the run (§6): every effect goes into the session's
    /// log, with no cap, since the history budget takes the cap's place
    /// (§6.2). For a host that learns the program after `attach` (the
    /// adapter at `launch`), or that attaches to a VM that has run (doc 86
    /// §9.6: an embedded VM, whose history then starts at an idle keyframe,
    /// `idleKeyframe`). The VM must be idle and the session must not
    /// already record.
    pub fn startRecording(self: *Session, opts: history.Options) void {
        std.debug.assert(self.hist == null);
        const replaying = self.vm.effect_mode == .replay;
        self.hist = .init(self.gpa, opts);
        if (replaying) {
            // Preserve the pre-loaded replay EffectLog so time-travel history
            // (keyframes + stepBack + reverseContinue) replays over the saved
            // recording without touching external host effects (doc 96 §3.7).
            self.hist.?.log = self.vm.effect_log.*;
            self.vm.effect_log.* = .{};
            self.vm.shareEffectLog(&self.hist.?.log);
            self.vm.effect_mode = .replay;
            self.hist.?.log_mark = std.math.maxInt(usize);
        } else {
            self.vm.shareEffectLog(&self.hist.?.log);
            self.vm.effect_mode = .record;
        }
        self.vm.effect_log_limit = 0;
        self.vm.pkg_map_locked = true;
        // Borrow the now-immutable map into the session's shared log so
        // time-travel replays (`driveHost` / `beginTopLevelEpoch`) see the
        // same package map as the live run (session outlives `hist`, VM
        // outlives session).
        self.hist.?.log.pkg_map = self.vm.pkg_map;
        self.armHistory();
    }

    /// Ask the live VM for the next keyframe: at its step, or as soon as
    /// the log has grown its share of the budget (§6.3).
    pub fn armHistory(self: *Session) void {
        const h = &self.hist.?;
        self.hooks.next_event_step = if (self.stop_at_safepoint) |s| @min(h.next_due, s) else h.next_due;
        self.hooks.log_mark = if (self.vm.effect_mode == .replay) std.math.maxInt(usize) else h.log_mark;
    }

    /// Schedule a one-shot stop at or after `step` (`LaunchConfig.stopAtSafepoint`).
    pub fn setStopAtSafepoint(self: *Session, step: u64) void {
        self.stop_at_safepoint = step;
        self.hooks.next_event_step = @min(self.hooks.next_event_step, step);
    }

    /// Detach from the VM, which then runs undebugged again. Not while the
    /// program is stopped.
    pub fn detach(self: *Session) void {
        std.debug.assert(self.stopped_at == null);
        self.letGo();
        self.breakpoints.deinit();
        self.eval_arena.deinit();
        self.passing.deinit(self.gpa);
        std.debug.assert(self.protects.items.len == 0);
        self.protects.deinit(self.gpa);
        self.stop_arena.deinit();
        self.inspector.deinit();
        self.warned.deinit(self.gpa);
    }

    /// Doc 86 §9.4: the client is gone, but the VM may be inside a host's
    /// call, under protected calls the session tracks, so it cannot detach
    /// yet. Nothing stops from here on: the flags clear, and with them
    /// breakpoints and stepping, and no error is reported. A terminate
    /// already asked for stays, since it ends the host's entry, not the
    /// session. `protect_leave` still pops, so the session is in step with
    /// the VM when the host detaches it, once the VM is idle.
    pub fn quiesce(self: *Session) void {
        _ = self.hooks.flags.fetchAnd(Flags.terminate, .acq_rel);
        self.hooks.raise_seen = false;
        self.stepping = null;
        self.entry_pending = false;
        self.stop_at_safepoint = null;
        self.exception_filters = .{ .uncaught = false, .caught = false };
    }

    /// Set which errors stop (`setExceptionBreakpoints`). While stopped, or
    /// from `Driver.requests`.
    pub fn setExceptionFilters(self: *Session, filters: ExceptionFilters) void {
        self.exception_filters = filters;
    }

    /// Evaluate `expression` in the stopped program's frame (§7.3): the
    /// stop's, or the top one while a breakpoint's condition is tested.
    /// The outcome's text lives until the next evaluation.
    pub fn evaluate(self: *Session, expression: []const u8) Error!eval.Outcome {
        return self.evaluateWith(.{ .text = expression });
    }

    const Expression = union(enum) { text: []const u8, parsed: *const eval.Condition };

    pub fn evaluateWith(self: *Session, expression: Expression) Error!eval.Outcome {
        // At the end stop no frame is left to read (after an error, the
        // VM's frames are the host's for its traceback, not the program's).
        const vm = self.cur();
        if (self.inspector.ended or (self.stopped_at == null and vm.depth == 0))
            return .{ .refused = "the program has ended" };
        _ = self.eval_arena.reset(.retain_capacity);
        const scope: eval.Scope = if (self.stopped_at) |at|
            self.inspector.scopeAt(vm, .{ .thread = at.thread, .index = at.frame })
        else blk: {
            var sc: eval.Scope = .top(vm);
            sc.source = self.inspector.sourceOf(vm, sc.proto.id);
            break :blk sc;
        };
        const arena = self.eval_arena.allocator();
        return switch (expression) {
            .text => |t| eval.evaluate(arena, vm, scope, t),
            .parsed => |p| eval.evaluateCondition(arena, vm, scope, p),
        };
    }

    // ---- inspecting the stopped program (§5.5, §7) ----------------------
    //
    // Results are allocated in `arena`, which the caller owns. References
    // (`StackFrame.id`, `ScopeInfo.ref`, `Variable.ref`) stand until the
    // program resumes.

    /// Hold the source text of `chunk`, borrowed until detach: it gives
    /// stack frames their columns, and evaluate its folded `<const>`s.
    /// Chunks the VM compiled itself already carry theirs.
    pub fn addSource(self: *Session, chunk: *const compiler.Chunk, text: []const u8) Error!void {
        try self.inspector.addSource(chunk, text);
    }

    /// The chunk that compiled proto `id`, as the client sees the program:
    /// the scratch VM's while in history, else the live one's. The live VM
    /// has loaded every chunk a scratch VM has (it is ahead), so it answers
    /// for the rest.
    pub fn chunkOf(self: *Session, id: u32) ?inspect.ChunkSource {
        if (self.inspector.chunkOf(self.cur(), id)) |c| return c;
        return self.inspector.chunkOf(self.vm, id);
    }

    /// Every chunk of guest code the live run has loaded, oldest first.
    pub fn chunks(self: *Session, arena: std.mem.Allocator) std.mem.Allocator.Error![]inspect.ChunkSource {
        return self.inspector.chunks(self.vm, arena);
    }

    /// The main stack, and every coroutine that has not died.
    pub fn threads(self: *Session, arena: std.mem.Allocator) Error![]inspect.ThreadInfo {
        return self.inspector.threads(self.cur(), arena);
    }

    /// One page of a thread's stack, deepest frame first (§5.5).
    pub fn stackTrace(self: *Session, arena: std.mem.Allocator, thread_id: u32, start: u32, levels: u32) inspect.Error!inspect.StackPage {
        return self.inspector.stackTrace(self.cur(), arena, thread_id, start, levels);
    }

    /// A frame's scopes: locals, upvalues and globals (§7.1).
    pub fn scopes(self: *Session, arena: std.mem.Allocator, frame: u32) inspect.Error![]inspect.ScopeInfo {
        return self.inspector.scopes(self.cur(), arena, frame);
    }

    /// The children of a scope or variable reference, paged (§7.2).
    pub fn variables(self: *Session, arena: std.mem.Allocator, ref: u32, filter: inspect.Filter, start: u32, count: u32) inspect.Error![]inspect.Variable {
        return self.inspector.variables(self.cur(), arena, ref, filter, start, count);
    }

    /// An evaluation's result as a variable, expandable like any other
    /// (§7.3: `evaluate` hands back a reference when the value has children).
    pub fn describe(self: *Session, arena: std.mem.Allocator, name: []const u8, val: eval.Val) inspect.Error!inspect.Variable {
        return switch (val) {
            .value => |v| self.inspector.variable(self.cur(), arena, name, v),
            .text => |t| .{ .name = name, .value = try arena.dupe(u8, t) },
        };
    }

    /// `evaluate` in the frame `frame` names (DAP's `frameId`), on any
    /// stack, not only the running one.
    pub fn evaluateIn(self: *Session, frame: u32, expression: []const u8) inspect.Error!eval.Outcome {
        const scope = try self.inspector.scopeOf(self.cur(), frame);
        _ = self.eval_arena.reset(.retain_capacity);
        return eval.evaluate(self.eval_arena.allocator(), self.cur(), scope, expression);
    }

    /// Run `proto` as the program, to its end, then make the end stop
    /// (§5.5). Returns what `Vm.run` returned, so a host can report it the
    /// way an undebugged run would; `Error.DebugTerminated` when the client
    /// ended the program, which makes no end stop.
    pub fn run(self: *Session, proto: *const Proto) Error!Value {
        try self.addChunk(proto);
        const result = self.vm.run(proto);
        // A terminate the client chose at an error stop (`raise`) that no
        // prologue came to act on: the error ended the run first.
        const terminated = if (result) |_| false else |err| err == Error.DebugTerminated;
        if (terminated or self.hooks.flags.load(.acquire) & Flags.terminate != 0) {
            // The terminate is spent. The run's own frames may be all that
            // is left of an error, so leave the VM idle, as a host does
            // after an error it has handled: it may run again.
            self.vm.abandonRun();
            self.endOfRun();
            return Error.DebugTerminated;
        }
        if (result) |_| {
            _ = self.stopAtEnd(null);
        } else |err| {
            _ = self.stopAtEnd(err);
        }
        return result;
    }

    /// Ask the program to stop at its next stoppable point. Safe from any
    /// thread.
    pub fn requestPause(self: *Session) void {
        _ = self.hooks.flags.fetchOr(Flags.pause, .acq_rel);
    }

    /// Ask the program to end at its next prologue. Safe from any thread.
    pub fn requestTerminate(self: *Session) void {
        _ = self.hooks.flags.fetchOr(Flags.terminate, .acq_rel);
    }

    /// Tell the session the transport holds requests for it, which it
    /// takes at the next prologue (`Driver.requests`). Safe from any
    /// thread.
    pub fn notifyRequests(self: *Session) void {
        _ = self.hooks.flags.fetchOr(Flags.requests, .acq_rel);
    }

    /// Replace the line breakpoints of `source` (a chunk name, §5.2) and
    /// write each one's binding to `out`, which is as long as `requests`.
    /// While stopped, or from `Driver.requests`.
    pub fn setBreakpoints(self: *Session, source: []const u8, requests: []const BreakpointRequest, out: []Breakpoint) Error!void {
        try self.syncChunks();
        try self.breakpoints.set(source, requests, out);
        if (self.breakpoints.isEmpty())
            _ = self.hooks.flags.fetchAnd(~Flags.breakpoints, .acq_rel)
        else
            _ = self.hooks.flags.fetchOr(Flags.breakpoints, .acq_rel);
    }

    /// Index `root`'s chunk for the breakpoint table now, so a host that
    /// compiled the program before running it binds pending breakpoints
    /// (and reports them verified) before the run starts. `run` does the
    /// same for the chunk it runs, if this has not.
    pub fn load(self: *Session, root: *const Proto) Error!void {
        try self.addChunk(root);
    }

    /// Index one chunk for the breakpoint table, and report the
    /// breakpoints it binds.
    fn addChunk(self: *Session, root: *const Proto) Error!void {
        if (self.breakpoints.hasChunk(root)) return;
        // A local list: a callback may call `setBreakpoints`, which reaches
        // here again and must not disturb the one being walked.
        var changed: std.ArrayList(Breakpoint) = .empty;
        defer changed.deinit(self.gpa);
        try self.breakpoints.addChunk(root, &changed);
        if (self.driver.breakpoint_changed) |f| {
            for (changed.items) |bp| f(self.driver.ctx, self, bp);
        }
    }

    /// Index the chunks the VM has compiled since the last call.
    pub fn syncChunks(self: *Session) Error!void {
        if (self.vm.root_chunk) |rc| try self.addChunk(rc.chunk.proto);
        const loaded = self.vm.loaded_chunks.items;
        while (self.chunks_seen < loaded.len) {
            const root = loaded[self.chunks_seen].chunk.proto;
            // Counted first: a callback may sync again from inside.
            self.chunks_seen += 1;
            try self.addChunk(root);
        }
    }

    /// The run is over, so a pause, terminate or step asked for late has
    /// nothing left to act on. What belongs to the session, not the run (the
    /// breakpoints, requests the transport holds), stays.
    fn endOfRun(self: *Session) void {
        _ = self.hooks.flags.fetchAnd(Flags.breakpoints | Flags.requests, .acq_rel);
        self.hooks.raise_seen = false;
        self.stepping = null;
        self.entry_pending = false;
    }

    fn stopAtEnd(self: *Session, err: ?Error) Resume {
        self.endOfRun();
        self.inspector.ended = true;
        defer {
            self.inspector.ended = false;
            self.inspector.clear();
        }
        const s: Stop = .{ .reason = .ended, .err = err };
        var r = self.driver.stopped(self.driver.ctx, self, s);
        // The end is the frontier: going back from it explores history as
        // from any stop (§6.5), and a way forward returns to it.
        while ((r == .back or r == .reverse_continue) and self.hist != null) {
            self.inspector.ended = false;
            self.inspector.clear();
            const out = travel.go(self, r, s, null) catch |e| switch (e) {
                // A terminate the client chose in history.
                Error.DebugTerminated => return .terminate,
                else => return .@"continue",
            };
            self.inspector.ended = true;
            switch (out) {
                .stop => |again| r = self.driver.stopped(self.driver.ctx, self, again),
                .resumed => |next| r = next,
            }
        }
        return r;
    }

    /// A point the program may stop at (§5.1): any prologue outside the
    /// VM's own code. A native's re-entry is stoppable, because a stop is
    /// in place; a keyframe suspend's `canSuspendHere` is not the test.
    pub fn stoppable(proto: *const Proto) bool {
        return !proto.system and proto.id != coroutine.native_body_proto_id;
    }

    fn check(ctx: *anyopaque, vm: *Vm, proto: *const Proto, pc: usize, last: u32) Error!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.trip) |t| if (t.vm != null) return travel.check(self, t, vm, proto, pc, last);
        std.debug.assert(vm == self.vm);
        var f = self.hooks.flags.load(.acquire);
        if (f & Flags.raise_seen != 0) {
            // Guest code runs again: an error raised from here on is new.
            self.hooks.raise_seen = false;
            _ = self.hooks.flags.fetchAnd(~Flags.raise_seen, .acq_rel);
            f &= ~Flags.raise_seen;
        }
        if (f & Flags.requests != 0) {
            // Cleared before the drain, so a request that arrives during it
            // sets the bit again and is taken at the next prologue.
            _ = self.hooks.flags.fetchAnd(~Flags.requests, .acq_rel);
            if (self.driver.requests) |take| take(self.driver.ctx, self);
            f = self.hooks.flags.load(.acquire);
        }
        if (f & Flags.terminate != 0) {
            self.stepping = null;
            return Error.DebugTerminated;
        }
        std.debug.assert(vm.depth > 0 and vm.frames[vm.depth - 1].closure.proto == proto);
        const fresh = visitStarts(proto, last, pc);
        if (!stoppable(proto)) return;
        if (self.hist) |*h| if (h.due(vm.safepoint_seq)) try self.takeKeyframe(vm, proto, last);
        var hits: ?[]const u32 = null;
        if (f & Flags.breakpoints != 0) {
            if (self.chunks_seen != vm.loaded_chunks.items.len) try self.syncChunks();
            if (fresh) if (try self.breakpoints.at(proto, pc)) |ids| {
                hits = try self.admit(ids);
            };
        }
        const stepped = f & Flags.step != 0 and self.stepDone(fresh);
        const hit_safepoint = if (self.stop_at_safepoint) |target| blk: {
            if (vm.safepoint_seq >= target) {
                self.stop_at_safepoint = null;
                if (self.hist != null) self.armHistory() else self.hooks.next_event_step = std.math.maxInt(u64);
                break :blk true;
            }
            break :blk false;
        } else false;
        // One stop per prologue: a breakpoint here also answers a pause or
        // ends a step, and a pause ends a step.
        if (hits != null or f & Flags.pause != 0 or stepped or hit_safepoint) {
            if (f & Flags.pause != 0) _ = self.hooks.flags.fetchAnd(~Flags.pause, .acq_rel);
            const reason: Reason = if (hits != null)
                .breakpoint
            else if (f & Flags.pause != 0)
                (if (self.entry_pending) .entry else .pause)
            else if (hit_safepoint)
                .pause
            else
                .step;
            self.entry_pending = false;
            try self.stop(.{ .reason = reason, .hits = hits orelse &.{} }, .{ .proto = proto, .pc = pc, .thread = vm.current, .frame = vm.depth - 1 });
        }
    }

    /// `DebugHooks.native_poll` (doc 96 §1.3): called periodically from long-
    /// running natives (`Vm.pollInterrupt`) to drain pending requests, honor
    /// terminate, and pause in place without touching the heap, `safepoint_seq`,
    /// keyframes, stepping, or breakpoints.
    fn nativePoll(ctx: *anyopaque, vm: *Vm) Error!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.trip) |t| if (t.vm != null) return;
        std.debug.assert(vm == self.vm);
        var f = self.hooks.flags.load(.acquire);
        if (f & Flags.requests != 0) {
            _ = self.hooks.flags.fetchAnd(~Flags.requests, .acq_rel);
            if (self.driver.requests) |take| take(self.driver.ctx, self);
            f = self.hooks.flags.load(.acquire);
        }
        if (f & Flags.terminate != 0) {
            self.stepping = null;
            return Error.DebugTerminated;
        }
        if (f & Flags.pause != 0) {
            _ = self.hooks.flags.fetchAnd(~Flags.pause, .acq_rel);
            // Find the innermost stoppable Lua frame so the debugger stops at
            // the call site (`frame.pc -| 1`) rather than an internal activation.
            var idx = vm.depth;
            while (idx > 0) {
                idx -= 1;
                const fr = vm.frames[idx];
                if (stoppable(fr.closure.proto)) {
                    self.entry_pending = false;
                    try self.stop(.{ .reason = .pause }, .{
                        .proto = fr.closure.proto,
                        .pc = fr.pc -| 1,
                        .thread = vm.current,
                        .frame = idx,
                    });
                    return;
                }
            }
        }
    }

    /// `Vm.beginBarrier`: an unrecordable native is about to run live.
    fn barrier(ctx: *anyopaque, vm: *Vm) Error!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.trip) |t| if (t.vm == vm) return travel.barrier(t);
        const h = if (self.hist) |*h| h else return Error.ProcNotRecordable;
        h.markBarrier();
        self.armHistory();
    }

    /// `DebugHooks.host_barrier` (doc 86 §9.6): a host function a replay
    /// cannot call again is about to run, `binding` null for the host's
    /// wait function. While the session records it is a barrier, as an
    /// unrecordable native is. The first call of each unflagged function
    /// tells the console to flag it.
    fn hostBarrier(ctx: *anyopaque, vm: *Vm, binding: ?*const function.HostBinding) Error!bool {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.trip) |t| if (t.vm == vm) return travel.barrier(t);
        const h = if (self.hist) |*h| h else return false;
        h.markBarrier();
        self.armHistory();
        if (binding) |b| if (b.kind == .plain) try self.warnUnflagged(b);
        return true;
    }

    /// `DebugHooks.retain` (doc 86 §9.6): the live VM is releasing a host
    /// resource a replay may still use. The history keeps it while it
    /// reaches back before now; a scratch VM's own resources go at once.
    fn retainHost(ctx: *anyopaque, vm: *Vm, res: interp.Retained) bool {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.trip) |t| if (t.vm == vm) return false;
        const h = if (self.hist) |*h| h else return false;
        return h.retain(history.Mark.of(vm), res);
    }

    /// `DebugHooks.host_returned` (doc 86 §9.6): with `verify_frontier` on,
    /// the live run's pure calls are noted, and a replay's are checked
    /// against them (`travel.checkPure`).
    fn hostReturned(ctx: *anyopaque, vm: *Vm, b: *const function.HostBinding, results: []const Value) Error!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const h = if (self.hist) |*h| h else return;
        if (!h.options.verify_frontier) return;
        const digest = history.purityDigest(results);
        const here = history.Mark.of(vm);
        if (self.trip) |t| if (t.vm == vm) return travel.checkPure(self, t, b, here, digest);
        try h.notePure(here, digest);
    }

    /// `DebugHooks.diverged` (doc 86 §9.6): a scratch VM's replay of the
    /// host's records met something else than the record says, inside
    /// guest code. Only a replay performs records.
    fn diverged(ctx: *anyopaque, vm: *Vm, what: []const u8) Error {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.trip) |t| if (t.vm == vm) return travel.diverged(t, vm, what);
        return Error.EffectKindMismatch;
    }

    /// `DebugHooks.idle` (doc 86 §9.6): the embedded VM is idle at the
    /// start of a recorded host entry. The keyframe due is taken here, so
    /// a host that works between entries with little guest code still
    /// trims its log (the log mark, §6.3).
    fn idle(ctx: *anyopaque, vm: *Vm) std.mem.Allocator.Error!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        std.debug.assert(vm == self.vm);
        const h = if (self.hist) |*h| h else return;
        if (h.due(vm.safepoint_seq)) try self.keyframeNow(vm, interp.CallFrame.no_visit);
    }

    /// Take a keyframe of the live VM now, idle (doc 86 §9.6), which the
    /// host's attach does to start history where it attached. The VM must
    /// be idle and record.
    pub fn idleKeyframe(self: *Session) std.mem.Allocator.Error!void {
        std.debug.assert(self.vm.depth == 0 and self.vm.native_reentry_depth == 0 and self.hist != null);
        try self.keyframeNow(self.vm, interp.CallFrame.no_visit);
    }

    fn warnUnflagged(self: *Session, b: *const function.HostBinding) Error!void {
        const gop = try self.warned.getOrPut(self.gpa, b.registration);
        if (gop.found_existing) return;
        const f = self.driver.console orelse return;
        var buf: [320]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "history: host function '{s}' is neither MH_FN_PURE nor MH_FN_EFFECT, so history cannot reach back past a call of it; flag it to keep history across its calls", .{b.name}) catch "history: a host function without MH_FN_PURE or MH_FN_EFFECT ran; flag it to keep history across its calls";
        f(self.driver.ctx, self, text);
    }

    /// Take the periodic keyframe (§6.3) if this prologue can carry one
    /// (`Vm.canCaptureHere`: also inside an embedded host's outermost
    /// entry, doc 86 §9.6); else the next prologue is asked again, since
    /// `next_event_step` stays due.
    fn takeKeyframe(self: *Session, vm: *Vm, proto: *const Proto, last: u32) Error!void {
        if (!vm.canCaptureHere(proto) or vm.pending_error != null) return;
        try self.keyframeNow(vm, last);
    }

    /// Take the keyframe at a point that can carry one: a capturable
    /// prologue whose frame's last visit was `last`, or idle.
    fn keyframeNow(self: *Session, vm: *Vm, last: u32) std.mem.Allocator.Error!void {
        const h = &self.hist.?;
        const was_pending = h.barrier_pending;
        var counts: std.ArrayList(history.HitCount) = .empty;
        defer counts.deinit(self.gpa);
        try self.breakpoints.hitCounts(self.gpa, &counts);
        h.capture(vm, counts.items, last) catch |e| switch (e) {
            error.CaptureInsideNativeActivation => return,
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // Not worth ending the program for: try again later.
                h.postpone(vm.safepoint_seq +| h.options.min_steps);
                var buf: [160]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "history: no keyframe at step {d}: {s}", .{ vm.safepoint_seq, @errorName(e) }) catch "history: a keyframe could not be taken";
                if (self.driver.console) |f| f(self.driver.ctx, self, text);
            },
        };
        self.armHistory();
        if (was_pending and !h.barrier_pending) {
            var buf: [200]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "history: a call that cannot be recorded ran; history now starts at step {d}", .{vm.safepoint_seq}) catch "history: a call that cannot be recorded ran; history now starts after it";
            if (self.driver.console) |f| f(self.driver.ctx, self, text);
        }
    }

    /// The header id of the running coroutine, 0 for the main stack.
    pub fn runningId(vm: *const Vm) u32 {
        return if (vm.current) |t| t.header.id else 0;
    }

    /// Whether coroutine `id` is on the running chain: it runs, or it is
    /// `normal`, waiting on a coroutine it resumed. Walks the live chain
    /// only, so it never touches a coroutine that has died.
    pub fn onChain(vm: *const Vm, id: u32) bool {
        if (id == 0) return true; // the main stack is the chain's root
        var t = vm.current;
        while (t) |th| : (t = th.resumer) {
            if (th.header.id == id) return true;
        }
        return false;
    }

    /// Whether the step under way stops at this stoppable pc (§5.3).
    /// `fresh` says whether the pc starts a line visit.
    pub fn stepDone(self: *Session, fresh: bool) bool {
        const s = self.stepping orelse return false;
        const vm = self.cur();
        const visit = fresh or s.step.granularity == .instruction;
        if (runningId(vm) != s.co) {
            // C yielded, finished or died out to its resumer: stop at the
            // first stoppable pc, so a step never turns into a continue.
            if (!onChain(vm, s.co)) return true;
            // C waits on a coroutine it resumed, as a call deeper down.
            return s.step.kind == .in and visit;
        }
        // The step's frame returned, or an error unwound past it: stop at
        // the first stoppable pc in the frame below.
        if (vm.depth < s.depth) return true;
        return switch (s.step.kind) {
            .in => visit,
            .over => visit and vm.depth == s.depth,
            .out => false,
        };
    }

    /// The breakpoints among `ids` that stop: those whose condition holds
    /// and whose hit condition admits this hit. Null for none.
    pub fn admit(self: *Session, ids: []const u32) Error!?[]const u32 {
        self.passing.clearRetainingCapacity();
        for (ids) |id| {
            const e = self.breakpoints.entry(id) orelse continue;
            if (e.condition) |c| {
                if (e.compiled == null) {
                    e.compiled = try eval.Condition.init(self.gpa, c);
                    e.parses += 1;
                }
                const holds = switch (try self.evaluateWith(.{ .parsed = e.compiled.? })) {
                    .ok => |v| v.truthy(),
                    .refused, .failed => |msg| blk: {
                        // Counts as false, and is reported once (§5.2).
                        if (!e.condition_reported) {
                            e.condition_reported = true;
                            if (self.driver.console) |f| {
                                const text = try std.fmt.allocPrint(self.eval_arena.allocator(), "breakpoint condition `{s}`: {s}", .{ c, msg });
                                f(self.driver.ctx, self, text);
                            }
                        }
                        break :blk false;
                    },
                };
                if (!holds) continue;
            }
            e.hits += 1;
            if (e.hit_condition) |hc| if (!hc.admits(e.hits)) continue;
            try self.passing.append(self.gpa, id);
        }
        return if (self.passing.items.len == 0) null else self.passing.items;
    }

    fn protectEnter(ctx: *anyopaque, vm: *Vm) Error!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        try self.protects.append(self.gpa, .{ .co = runningId(vm), .depth = vm.depth });
    }

    fn protectLeave(ctx: *anyopaque, _: *Vm) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        _ = self.protects.pop().?;
    }

    /// §5.4: a catchable error is leaving an instruction or a native, its
    /// frames still live. Stop if the filters admit it.
    fn raise(ctx: *anyopaque, vm: *Vm, err: Error, value: ?Value) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.trip) |t| if (t.vm != null) return travel.raise(self, t, vm, err, value);
        std.debug.assert(vm == self.vm);
        _ = self.stop_arena.reset(.retain_capacity);
        const site = self.raiseSite(vm, self.stop_arena.allocator(), err, value) orelse return;
        self.stop(.{ .reason = .exception, .exception = site.ex }, site.at) catch |e| {
            // The client ended the program. The catchers run as they would
            // undebugged; the next prologue, or `run`, ends it.
            std.debug.assert(e == Error.DebugTerminated);
            self.requestTerminate();
        };
    }

    /// An error stop's site: what `exceptionInfo` says, and where it stops.
    pub const RaiseStop = struct { ex: Exception, at: Location };

    /// Whether the exception filters admit the error `err` that is leaving
    /// an instruction or a native in `vm`, and where it would stop. The
    /// text is allocated in `a`.
    pub fn raiseSite(self: *Session, vm: *Vm, a: std.mem.Allocator, err: Error, value: ?Value) ?RaiseStop {
        const filters = self.exception_filters;
        if (!filters.caught and !filters.uncaught) return null;
        const caught = self.raiseCaught(vm);
        if (!(if (caught) filters.caught else filters.uncaught)) return null;
        // The topmost frame of the program's own code: an error a native
        // raises from inside the VM's code stops at its caller. A
        // coroutine whose body is a native has no frame of the program's
        // of its own, so the stop is in the resumer's, at the resume that
        // meets the error (or the wrap function's call). With none on the
        // chain, there is nowhere to stop.
        var owner: ?*coroutine.Thread = vm.current;
        const fi: u32 = blk: {
            while (true) {
                const frames: []const interp.CallFrame = if (owner == vm.current)
                    vm.frames[0..vm.depth]
                else blk2: {
                    const sv = coroutine.savedOf(vm, owner);
                    break :blk2 sv.frames[0..sv.depth];
                };
                var i = frames.len;
                while (i > 0) {
                    i -= 1;
                    if (stoppable(frames[i].closure.proto)) break :blk @intCast(i);
                }
                const t = owner orelse return null;
                owner = t.resumer;
            }
        };
        const fr = if (owner == vm.current) &vm.frames[fi] else &coroutine.savedOf(vm, owner).frames[fi];
        // A resumer is inside its call: at the call, as `Scope.ofStack`
        // places it, unless it is in flight.
        const pc: usize = if (owner == vm.current or fr.in_flight) fr.pc else fr.pc -| 1;
        const text = (if (value) |v| Vm.renderErrorValue(v, a) else vm.faultText(err, a)) catch "(out of memory describing the error)";
        const ex: Exception = .{ .text = text, .caught = caught, .err = err, .value = value orelse vm.pending_error };
        return .{ .ex = ex, .at = .{ .proto = fr.closure.proto, .pc = pc, .thread = owner, .frame = fi } };
    }

    /// Whether something will catch the error in flight (§5.4). It walks
    /// the running chain from the running coroutine to the main stack:
    /// a protected frame (`pcall`/`xpcall` from an instruction) or a
    /// protected call made in Zig on a stack catches it. A coroutine with
    /// neither dies of it, and its resume returns it, which is a catch;
    /// a `wrap` function raises it again in the resumer, where the walk
    /// goes on. Reads frames only.
    fn raiseCaught(self: *Session, vm: *Vm) bool {
        var ctx: ?*coroutine.Thread = vm.current;
        while (true) {
            const id: u32 = if (ctx) |t| t.header.id else 0;
            const frames: []const interp.CallFrame = if (ctx == vm.current)
                vm.frames[0..vm.depth]
            else blk: {
                const sv = coroutine.savedOf(vm, ctx);
                break :blk sv.frames[0..sv.depth];
            };
            // From the raise down, so the nearest catcher ends the walk.
            var i = frames.len;
            while (i > 0) {
                i -= 1;
                if (frames[i].ctl.protect != .none) return true;
            }
            var k = self.protects.items.len;
            while (k > 0) {
                k -= 1;
                const pr = self.protects.items[k];
                if (pr.co == id and pr.depth <= frames.len) return true;
            }
            const t = ctx orelse return false;
            if (!t.wrapped) return true;
            ctx = t.resumer;
        }
    }

    fn stop(self: *Session, s: Stop, at: Location) Error!void {
        // Any stop ends the step under way.
        self.stepping = null;
        _ = self.hooks.flags.fetchAnd(~Flags.step, .acq_rel);
        self.stopped_at = at;
        var r = self.driver.stopped(self.driver.ctx, self, s);
        // Going back leaves this stop standing: its frames stay live while
        // history is explored, and it is the frontier (§3.1).
        while (r == .back or r == .reverse_continue) {
            if (self.hist == null) {
                r = .@"continue";
                break;
            }
            self.stopped_at = null;
            self.inspector.clear();
            const out = try travel.go(self, r, s, at);
            self.stopped_at = at;
            switch (out) {
                .stop => |again| r = self.driver.stopped(self.driver.ctx, self, again),
                .resumed => |next| r = next,
            }
        }
        self.stopped_at = null;
        self.inspector.clear();
        switch (r) {
            .@"continue" => {},
            .back, .reverse_continue => unreachable,
            .step => |st| {
                // The step is of the stack the stop is on, which an error a
                // native coroutine body raised puts in its resumer.
                const depth = if (at.thread == self.vm.current) self.vm.depth else coroutine.savedOf(self.vm, at.thread).depth;
                self.stepping = .{ .step = st, .co = if (at.thread) |t| t.header.id else 0, .depth = depth };
                _ = self.hooks.flags.fetchOr(Flags.step, .acq_rel);
            },
            .terminate => return Error.DebugTerminated,
        }
    }
};
