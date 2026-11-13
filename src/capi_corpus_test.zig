//! Doc 86 §9.6 (P6c): the embedded corpus gate, the embedded counterpart of
//! `keyframeser_corpus_test.zig`. Each host program below drives a box
//! through the C API with a recording session attached, and a keyframe due
//! at nearly every prologue and idle entry. Once the program is done, the
//! session's keyframes are restored into scratch boxes: the first one taken
//! in each place below, and nine spread over the run. Each finishes
//! the host entry the keyframe was taken inside (if it was) and performs the
//! host's records from there to the end of the log (`hostreplay.zig`),
//! under debug hooks that are never due, as a session's replay runs. It
//! must end where the live box did:
//!   (a) every record is performed, none diverges;
//!   (b) the final snapshot is the live one's, byte for byte;
//!   (c) the park and the ref table (with its free list) are the live ones.
//!
//! The programs carry the host work of `capi_test.zig`,
//! `capi_task_test.zig` and `capi_hostcall_test.zig`, re-expressed as gate
//! programs (those suites run boxes with no session and check other
//! things). Together they must put keyframes in each place §9.6 names:
//! idle between entries; inside an outermost entry with nested guest
//! frames; in a vararg entry with surplus arguments; inside a coroutine;
//! just after the task library loaded; after a failed operation; after an
//! effect function returned. The gate counts the places it restored from
//! and fails when one was never reached, so a change that stops keyframes
//! landing somewhere cannot pass silently.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const session_mod = mahina.debug.session;
const Session = mahina.debug.Session;
const hostreplay = mahina.hostreplay;
const hostrec = mahina.hostrec;
const keyframeser = mahina.keyframeser;
const Vm = mahina.interp.Vm;
const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

fn lastError(box: *capi.VmBox) []const u8 {
    const e = capi.mh_last_error(box);
    if (e.ptr) |p| return p[0..e.len];
    return "";
}

/// Where a keyframe was taken, as §9.6's gate names the places.
const Place = enum {
    idle,
    nested,
    vararg_surplus,
    coroutine,
    task_lib,
    after_failure,
    after_effect,
};

const Places = std.EnumArray(Place, usize);
const PlaceSet = std.EnumSet(Place);

/// How many keyframes of each program are replayed besides the first of
/// each place, spread evenly over the run (the first and the last
/// included).
const cuts_per_program = 9;

/// The session's driver: no breakpoints are set, so it only keeps the
/// console, which must stay free of failures.
const Console = struct {
    text: std.ArrayList(u8) = .empty,

    fn driver(self: *Console) session_mod.Driver {
        return .{ .ctx = self, .stopped = &stopped, .console = &line };
    }

    fn stopped(_: *anyopaque, _: *Session, _: session_mod.Stop) session_mod.Resume {
        return .@"continue";
    }

    fn line(ctx: *anyopaque, _: *Session, text: []const u8) void {
        const self: *Console = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(testing.allocator, text) catch @panic("OOM in a test driver");
        self.text.append(testing.allocator, '\n') catch @panic("OOM in a test driver");
    }
};

/// Large enough that nothing is ever trimmed.
const gate_budget: usize = 256 << 20;

/// A box recorded by a session that keeps a keyframe at almost every point
/// it can.
const Gate = struct {
    box: *capi.VmBox,
    session: Session = undefined,
    console: Console = .{},

    fn init(self: *Gate, config: capi.mh_config) !void {
        self.* = .{ .box = try capi.createVm(testing.allocator, config) };
        self.session.attach(testing.allocator, &self.box.vm, self.console.driver(), .{
            .history = .{
                .program = .none,
                .min_steps = 1,
                .ratio = 0,
                .zoom_steps = 1 << 20,
                .budget = gate_budget,
                // A keyframe falls due once the log grows by 64 bytes, so
                // the host's work between entries puts idle keyframes after
                // it (the log mark, §6.3), and not only after guest steps.
                .log_share = gate_budget / 64,
                .scratch = capi.scratchFor(self.box),
            },
        });
        capi.setRecording(self.box, true);
        try self.session.idleKeyframe();
    }

    fn deinit(self: *Gate) void {
        capi.setRecording(self.box, false);
        self.session.detach();
        std.debug.assert(capi.mh_vm_free(self.box) == .ok);
        self.console.text.deinit(testing.allocator);
    }

    fn expect(self: *Gate, want: Status, got: Status) !void {
        if (got != want) std.debug.print("want {s}, got {s} ({s})\n", .{ @tagName(want), @tagName(got), lastError(self.box) });
        try testing.expectEqual(want, got);
    }

    /// `mh_eval` of `src`, expecting `want`; its results land in `out`.
    fn evalInto(self: *Gate, src: []const u8, want: Status, out: []mh_value) !usize {
        var n: usize = 0;
        try self.expect(want, capi.mh_eval(self.box, s(src), s("gate"), out.ptr, out.len, &n));
        return n;
    }

    fn eval(self: *Gate, src: []const u8) !void {
        var out: [4]mh_value = undefined;
        _ = try self.evalInto(src, .ok, &out);
    }

    fn global(self: *Gate, name: []const u8) !mh_value {
        var v: mh_value = undefined;
        try self.expect(.ok, capi.mh_global_get(self.box, s(name), &v));
        return v;
    }

    fn str(self: *Gate, bytes: []const u8) !mh_value {
        var v: mh_value = undefined;
        try self.expect(.ok, capi.mh_string_new(self.box, s(bytes), &v));
        return v;
    }

    /// `mh_call` of global `name` with `args`, expecting `want`.
    fn callGlobal(self: *Gate, name: []const u8, args: []const mh_value, want: Status, max_results: usize) !void {
        const f = try self.global(name);
        var out: [8]mh_value = undefined;
        var n: usize = 0;
        try self.expect(want, capi.mh_call(self.box, f, if (args.len == 0) null else args.ptr, args.len, &out, @min(max_results, out.len), &n));
    }

    /// See where each of the session's keyframes was taken, from its
    /// decoded bytes. The first keyframe of each place, and
    /// `cuts_per_program` spread over the run, are restored, replayed to
    /// the end of the log and checked for (a)–(c) against the live box;
    /// `seen` counts the places replayed from. Restoring every keyframe
    /// costs a whole heap's allocations each, and replaying from every one
    /// is quadratic in the run.
    fn replayKeyframes(self: *Gate, seen: *Places) !void {
        errdefer std.debug.print("console: {s}\n", .{self.console.text.items});
        try testing.expect(std.mem.indexOf(u8, self.console.text.items, "history:") == null);
        const gpa = testing.allocator;
        const h = &self.session.hist.?;
        try testing.expect(!h.trimmed);
        try testing.expect(h.keyframes.items.len > 1);
        const live = &self.box.vm;
        const final = try keyframeser.encodeSnapshot(gpa, live);
        defer gpa.free(final);

        var had_task_lib = false;
        var replayed: PlaceSet = .empty;
        const count = h.keyframes.items.len;
        var next_cut: usize = 0;
        for (h.keyframes.items, 0..) |kf, i| {
            errdefer std.debug.print("keyframe {d} of {d}: step {d}, cursor {d} of {d}\n", .{ i, h.keyframes.items.len, kf.step, kf.cursor, h.log.len() });
            const places = try classify(h, kf, &had_task_lib);
            var cut = false;
            while (next_cut < cuts_per_program and (count - 1) * next_cut / (cuts_per_program - 1) <= i) : (next_cut += 1) cut = true;
            if (!cut and places.differenceWith(replayed).count() == 0) continue;
            replayed.setUnion(places);
            var pit = places.iterator();
            while (pit.next()) |place| seen.getPtr(place).* += 1;

            const sc = h.options.scratch.?;
            const vm = try sc.restore(sc.ctx, gpa, kf.bytes, h.options.program, h.options.natives);
            defer sc.drop(sc.ctx, vm);
            vm.shareEffectLog(&h.log);
            vm.effect_mode = .replay;
            vm.trace.raiseSuspend();
            var hooks = inertHooks();
            vm.debug = &hooks;
            try testing.expectEqual(kf.cursor, vm.effect_cursor);
            const host = sc.host.?(sc.ctx, vm);
            vm.host_wait = if (kf.host_wait) host.wait(host.ctx) else null;
            // The restored VM is where the decoded bytes said.
            try testing.expectEqual(places.contains(.idle), vm.depth == 0 and vm.current == null);
            try testing.expectEqual(places.contains(.coroutine), vm.host_entry != null and vm.current != null);

            if (vm.host_entry != null) {
                if (try hostreplay.resumeEntry(vm)) |why| {
                    std.debug.print("diverged finishing the entry: {s}\n", .{why});
                    return error.Diverged;
                }
            }
            while (true) switch (try hostreplay.next(vm, host)) { // (a)
                .performed => {},
                .exhausted => break,
                .diverged => |why| {
                    std.debug.print("diverged at log entry {d}: {s}\n", .{ vm.effect_cursor, why });
                    return error.Diverged;
                },
            };
            const got = try keyframeser.encodeSnapshot(gpa, vm);
            defer gpa.free(got);
            try testing.expectEqualSlices(u8, final, got); // (b)
            // (c)
            try testing.expectEqual(live.parked_inline_len, vm.parked_inline_len);
            try testing.expectEqual(live.parked_results.items.len, vm.parked_results.items.len);
            try testing.expectEqual(live.host_refs.items.len, vm.host_refs.items.len);
            try testing.expectEqualSlices(u32, live.host_ref_free_list.items, vm.host_ref_free_list.items);
        }
    }
};

/// Debug hooks that are never due: the scratch VM runs as it does under a
/// session's replay (a frame's `visit_pc` is kept, and a keyframe carries
/// it), with no stops, scans or seeks. A raise is only marked seen, as the
/// session's own check clears it at the next prologue.
fn inertHooks() mahina.interp.DebugHooks {
    const Inert = struct {
        var ctx: u8 = 0;
        fn check(_: *anyopaque, vm: *Vm, _: *const mahina.bytecode.Proto, _: usize, _: u32) mahina.interp.Error!void {
            const d = vm.debug.?;
            d.raise_seen = false;
            _ = d.flags.fetchAnd(~mahina.interp.DebugHooks.flag_raise_seen, .acq_rel);
        }
        fn raise(_: *anyopaque, _: *Vm, _: mahina.interp.Error, _: ?mahina.Value) void {}
        fn protectEnter(_: *anyopaque, _: *Vm) mahina.interp.Error!void {}
        fn protectLeave(_: *anyopaque, _: *Vm) void {}
    };
    return .{
        .ctx = &Inert.ctx,
        .check = &Inert.check,
        .raise = &Inert.raise,
        .protect_enter = &Inert.protectEnter,
        .protect_leave = &Inert.protectLeave,
    };
}

/// The places keyframe `kf` was taken in, read from its decoded bytes
/// (`frames` are the running stack's; `current_id` and `task_lib_id` are an
/// object id plus one, 0 for none).
fn classify(h: *const mahina.debug.history.History, kf: mahina.debug.history.Keyframe, had_task_lib: *bool) !PlaceSet {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const snap = (try keyframeser.schema.SnapshotFile.decode(arena.allocator(), kf.bytes)).keyframe;
    var set: PlaceSet = .empty;
    if (snap.frames.len == 0 and snap.current_id == 0) set.insert(.idle);
    if (snap.host_entry.len != 0) {
        if (snap.current_id != 0) {
            set.insert(.coroutine);
        } else {
            if (snap.frames.len >= 2) set.insert(.nested);
            // A vararg entry's surplus arguments sit below its frame.
            if (snap.frames[0].base != 0) set.insert(.vararg_surplus);
        }
    }
    if (snap.task_lib_id != 0 and !had_task_lib.*) set.insert(.task_lib);
    had_task_lib.* = snap.task_lib_id != 0;
    // The newest host record before the keyframe, past the idle clears.
    var i = kf.cursor;
    while (i > 0) {
        i -= 1;
        const e = h.log.at(i);
        if (e.kind != .host) break;
        const rec = hostrec.decode(h.log.bytesOf(e.result.bytes)) catch break;
        const failed = switch (rec) {
            .park_clear => continue,
            .call_end => |r| r.status != .ok,
            .index_get_end => |r| r.status != .ok,
            .index_set_end => |r| r.status != .ok,
            .compile => |r| r.status != .ok,
            .register => |r| r.status != .ok,
            .host_return => {
                set.insert(.after_effect);
                break;
            },
            else => false,
        };
        if (failed) set.insert(.after_failure);
        break;
    }
    return set;
}

// ---- the host side ---------------------------------------------------------

/// What the host keeps: its pending operations, held by ref, and counts of
/// its effect calls (a replay never makes them).
const Host = struct {
    live: *capi.VmBox,
    fetches: usize = 0,
    ops: [8]u64 = undefined,
    nops: usize = 0,
    next_open: usize = 0,
    waits: usize = 0,
    in_scratch: usize = 0,

    fn destroy(_: ?*anyopaque) callconv(.c) void {}

    fn release(self: *Host) void {
        for (self.ops[0..self.nops]) |r| _ = capi.mh_ref_free(self.live, r);
        self.nops = 0;
    }

    fn of(userdata: ?*anyopaque) *Host {
        return @ptrCast(@alignCast(userdata.?));
    }
};

/// `fetch(i)` (effect): makes a string with the API, calls the guest's
/// `shape` with it (a nested entry), and returns what that returned, plus
/// a count only the host knows.
fn fetchFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    const host = Host.of(userdata);
    if (vm.? != host.live) {
        host.in_scratch += 1;
        return .err_runtime;
    }
    host.fetches += 1;
    if (nargs < 1 or max_results < 2) return .err_runtime;
    var item: mh_value = undefined;
    if (capi.mh_string_new(vm, s("item"), &item) != .ok) return .err_runtime;
    var shape: mh_value = undefined;
    if (capi.mh_global_get(vm, s("shape"), &shape) != .ok) return .err_runtime;
    const cargs = [_]mh_value{ item, args.?[0] };
    var n: usize = 0;
    if (capi.mh_call(vm, shape, &cargs, cargs.len, results.?, 1, &n) != .ok) return .err_runtime;
    results.?[1] = capi.mh_int(@intCast(host.fetches * 100));
    nresults.* = 2;
    return .ok;
}

/// `refuse(msg)` (effect): fails with `msg`, a catchable guest error.
fn refuseFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, _: ?[*]mh_value, _: usize, _: *usize) callconv(.c) Status {
    const host = Host.of(userdata);
    if (vm.? != host.live) {
        host.in_scratch += 1;
        return .err_runtime;
    }
    var msg: mh_str = s("refused");
    if (nargs >= 1) _ = capi.mh_value_str(vm, args.?[0], &msg);
    capi.mh_error_set(vm, msg);
    return .err_runtime;
}

/// `sq(x)` (pure): x * x. A replay calls it on the scratch box.
fn sqFn(_: ?*capi.VmBox, _: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    if (nargs < 1) return .err_runtime;
    var x: i64 = 0;
    if (capi.mh_value_int(args.?[0], &x) != .ok) return .err_runtime;
    results.?[0] = capi.mh_int(x * x);
    nresults.* = 1;
    return .ok;
}

/// `start_op()` (effect): a new pending operation, held by ref.
fn startOpFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, _: ?[*]const mh_value, _: usize, results: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const host = Host.of(userdata);
    if (vm.? != host.live) {
        host.in_scratch += 1;
        return .err_runtime;
    }
    var op: mh_value = undefined;
    if (capi.mh_pending_new(vm, &op) != .ok) return .err_api;
    if (capi.mh_ref_create(vm, op, &host.ops[host.nops]) != .ok) return .err_api;
    host.nops += 1;
    results.?[0] = op;
    nresults.* = 1;
    return .ok;
}

/// The wait: settles the oldest open operation with 20 + its index.
fn waitFn(vm: ?*capi.VmBox, userdata: ?*anyopaque) callconv(.c) Status {
    const host = Host.of(userdata);
    if (vm.? != host.live) {
        host.in_scratch += 1;
        return .err_runtime;
    }
    host.waits += 1;
    if (host.next_open >= host.nops) {
        capi.mh_error_set(vm, s("nothing to wait for"));
        return .err_runtime;
    }
    var op: mh_value = undefined;
    if (capi.mh_ref_get(vm, host.ops[host.next_open], &op) != .ok) return .err_api;
    const v = capi.mh_int(@intCast(20 + host.next_open));
    host.next_open += 1;
    return capi.mh_pending_settle(vm, op, 1, &[_]mh_value{v}, 1);
}

fn settle(g: *Gate, host: *Host, i: usize, ok: bool, v: mh_value) !void {
    var op: mh_value = undefined;
    try g.expect(.ok, capi.mh_ref_get(g.box, host.ops[i], &op));
    try g.expect(.ok, capi.mh_pending_settle(g.box, op, @intFromBool(ok), &[_]mh_value{v}, 1));
}

// ---- the programs ----------------------------------------------------------

/// `capi_test.zig`'s host work: evaluation and its failures, compile once
/// and run twice, globals, strings, refs across collections, the park,
/// tables, metatables, iteration and calls.
fn valuesProgram(g: *Gate, _: *Host) !void {
    var out: [4]mh_value = undefined;
    _ = try g.evalInto("return 1 + 2 * 3", .ok, &out);
    _ = try g.evalInto("return 1, 'two', 3.5, true, nil", .ok, out[0..2]);
    _ = try g.evalInto("return 1 +", .err_compile, &out);
    _ = try g.evalInto(
        \\local function inner(x) error("boom " .. x) end
        \\local function outer(x) return inner(x) end
        \\return outer(7)
    , .err_runtime, &out);
    _ = try g.evalInto("local t = nil return t.x", .err_runtime, &out);
    // The VM stays usable after each failure.
    try g.eval(
        \\counter = { n = 0 }
        \\function bump(k) counter.n = counter.n + k return counter.n end
        \\function add(a, b) return a + b, tostring(a) .. "+" .. tostring(b) end
        \\function boom(x) error("boom " .. x) end
        \\print("hello from the guest")
    );

    var script: *capi.ScriptBox = undefined;
    try g.expect(.ok, capi.mh_compile(g.box, s("return bump(2)"), s("inc"), &script));
    var n: usize = 0;
    try g.expect(.ok, capi.mh_run(g.box, script, &out, out.len, &n));
    try g.expect(.ok, capi.mh_run(g.box, script, &out, out.len, &n));
    capi.mh_script_free(script);

    // Globals and strings both ways.
    const greeting = try g.str("hello");
    try g.expect(.ok, capi.mh_global_set(g.box, s("greeting"), greeting));
    _ = try g.evalInto("return greeting .. ', world'", .ok, &out);
    try g.expect(.ok, capi.mh_global_set(g.box, s("limit"), capi.mh_int(5)));

    // A table rooted by a ref across a collection, and the park.
    var t: mh_value = undefined;
    try g.expect(.ok, capi.mh_table_new(g.box, &t));
    const k = try g.str("name");
    try g.expect(.ok, capi.mh_table_set(g.box, t, k, try g.str("value")));
    try g.expect(.ok, capi.mh_table_set(g.box, t, capi.mh_int(1), capi.mh_int(10)));
    try g.expect(.ok, capi.mh_table_set(g.box, t, capi.mh_int(2), capi.mh_int(20)));
    var r1: u64 = 0;
    var r2: u64 = 0;
    try g.expect(.ok, capi.mh_ref_create(g.box, t, &r1));
    try g.expect(.ok, capi.mh_collect(g.box));
    var got: mh_value = undefined;
    try g.expect(.ok, capi.mh_ref_get(g.box, r1, &t));
    try g.expect(.ok, capi.mh_table_get(g.box, t, capi.mh_int(1), &got));
    var len: i64 = 0;
    try g.expect(.ok, capi.mh_table_len(g.box, t, &len));
    try g.expect(.ok, capi.mh_global_set(g.box, s("config"), t));

    // A metatable whose __index runs guest code from a host read.
    _ = try g.evalInto(
        \\meta = { __index = function(t, k) return "missing " .. tostring(k) end }
        \\return 0
    , .ok, &out);
    const meta = try g.global("meta");
    try g.expect(.ok, capi.mh_table_metatable_set(g.box, t, meta));
    try g.expect(.ok, capi.mh_table_metatable_get(g.box, t, &got));
    try g.expect(.ok, capi.mh_table_get(g.box, t, try g.str("absent"), &got));

    // Refs freed and reused, by slot and generation.
    try g.expect(.ok, capi.mh_ref_create(g.box, meta, &r2));
    try g.expect(.ok, capi.mh_ref_free(g.box, r2));
    try g.expect(.ok, capi.mh_ref_create(g.box, greeting, &r2));

    // Iteration.
    var it: *capi.IterBox = undefined;
    try g.expect(.ok, capi.mh_table_iter_new(g.box, t, &it));
    var done: c_int = 0;
    var kk: mh_value = undefined;
    var vv: mh_value = undefined;
    while (true) {
        try g.expect(.ok, capi.mh_table_iter_next(g.box, it, &kk, &vv, &done));
        if (done != 0) break;
    }
    try g.expect(.ok, capi.mh_table_iter_free(g.box, it));

    // Calls: results, truncation, a fault, a builtin that raises.
    try g.callGlobal("add", &.{ capi.mh_int(2), capi.mh_int(3) }, .ok, 2);
    try g.callGlobal("add", &.{ capi.mh_int(2), capi.mh_int(3) }, .ok, 1);
    try g.callGlobal("boom", &.{capi.mh_int(1)}, .err_runtime, 1);
    try g.callGlobal("error", &.{try g.str("raised by a builtin")}, .err_runtime, 1);
    try g.callGlobal("bump", &.{capi.mh_int(1)}, .ok, 1);
    try g.expect(.ok, capi.mh_ref_free(g.box, r1));
    try g.expect(.ok, capi.mh_ref_free(g.box, r2));
    try g.expect(.ok, capi.mh_collect(g.box));
    // A hot loop through the API.
    _ = try g.evalInto("local acc = 0 for i = 1, 25 do acc = acc + bump(0) end return acc", .ok, &out);
}

/// Host functions (`capi_test.zig`'s, flagged): an effect function that
/// makes a nested call into the guest, one that fails, a pure one, and a
/// module field.
fn hostFnProgram(g: *Gate, host: *Host) !void {
    try g.expect(.ok, capi.mh_register_fn(g.box, s("fetch"), capi.MH_FN_EFFECT, &fetchFn, host, &Host.destroy));
    try g.expect(.ok, capi.mh_register_fn(g.box, s("refuse"), capi.MH_FN_EFFECT, &refuseFn, host, &Host.destroy));
    try g.expect(.ok, capi.mh_register_fn(g.box, s("sq"), capi.MH_FN_PURE, &sqFn, null, null));
    try g.expect(.ok, capi.mh_register_fn(g.box, s("hostmath.sq"), capi.MH_FN_PURE, &sqFn, null, null));
    try g.eval(
        \\function shape(s, i) return s .. "#" .. i end
        \\local function label(name, count) return name .. "@" .. count end
        \\function gather(n)
        \\    local acc = {}
        \\    for i = 1, n do
        \\        local name, count = fetch(i)
        \\        acc[#acc + 1] = label(name, count + sq(i) + hostmath.sq(i))
        \\    end
        \\    return table.concat(acc, ",")
        \\end
    );
    try g.callGlobal("gather", &.{capi.mh_int(3)}, .ok, 1);
    // A failing effect function, caught and not.
    try g.eval(
        \\local ok, err = pcall(refuse, "caught")
        \\caught = err
    );
    var out: [1]mh_value = undefined;
    _ = try g.evalInto("local function f() return refuse('uncaught') end return f()", .err_runtime, &out);
    try g.callGlobal("gather", &.{capi.mh_int(2)}, .ok, 1);
    try testing.expect(host.fetches == 5);
}

/// `capi_hostcall_test.zig`'s call shapes: argument counts, vararg callees
/// with surplus arguments, result truncation, natives and `__call`, guest
/// errors and the depth limit, and repeated hot calls.
fn callsProgram(g: *Gate, _: *Host) !void {
    try g.eval(
        \\local function id(x) return x end
        \\function p0() return 0 end
        \\function p3(a, b, c) return id(a), b, c end
        \\function va(a, ...) local n = select("#", ...) return id(a), n, ... end
        \\function vonly(...) local t = { ... } return id(#t), ... end
        \\function r4() return 1, 2, 3, 4 end
        \\function wide(a, b, c, d, e, f, g, h, i) return id(a), i end
        \\function deep(n) if n == 0 then return 0 end return deep(n - 1) + 1 end
        \\function hot(n) local acc = 0 for i = 1, n do acc = acc + id(i) end return acc end
        \\function fresh(n) local t = {} for i = 1, n do t[i] = function() return i end end return t end
        \\callable = setmetatable({}, { __call = function(self, x) return id(x), "via __call" end })
        \\gs = "rooted-global-string"
        \\gt = { 1, 2, 3 }
    );
    const ints = [_]mh_value{ capi.mh_int(1), capi.mh_int(2), capi.mh_int(3), capi.mh_int(4), capi.mh_int(5), capi.mh_int(6), capi.mh_int(7), capi.mh_int(8), capi.mh_int(9) };
    for ([_]usize{ 0, 2, 3, 5, 9 }) |n| {
        try g.callGlobal("p3", ints[0..n], .ok, 3);
        try g.callGlobal("wide", ints[0..n], .ok, 2);
    }
    // Vararg callees with and without surplus arguments.
    try g.callGlobal("va", &.{}, .ok, 8);
    try g.callGlobal("va", ints[0..1], .ok, 8);
    try g.callGlobal("va", &.{ capi.mh_int(1), capi.mh_int(2), try g.global("gt"), try g.str("v4"), capi.mh_int(5) }, .ok, 8);
    try g.callGlobal("vonly", &.{ try g.global("gs"), capi.mh_int(2), try g.str("surplus-fresh") }, .ok, 4);
    // Result counts.
    for ([_]usize{ 0, 1, 4, 6 }) |m| try g.callGlobal("r4", &.{}, .ok, m);
    // Natives, __call, a value that cannot be called.
    try g.callGlobal("type", &.{try g.global("gt")}, .ok, 1);
    try g.callGlobal("tostring", &.{capi.mh_int(42)}, .ok, 1);
    try g.callGlobal("callable", &.{capi.mh_int(5)}, .ok, 2);
    try g.callGlobal("gt", &.{capi.mh_int(5)}, .err_runtime, 1);
    // Guest errors and the depth limit, catchable.
    try g.callGlobal("deep", &.{capi.mh_int(20)}, .ok, 1);
    try g.callGlobal("deep", &.{capi.mh_int(mahina.interp.max_call_depth + 5)}, .err_runtime, 1);
    try g.callGlobal("deep", &.{capi.mh_int(5)}, .ok, 1);
    // Hot callees and fresh closures.
    for (0..6) |i| try g.callGlobal("hot", &.{capi.mh_int(@intCast(10 + i))}, .ok, 1);
    try g.callGlobal("fresh", &.{capi.mh_int(4)}, .ok, 1);
}

/// Guest coroutines inside a host's entries: a generator resumed across
/// calls, and one that dies in an error.
fn coroutineProgram(g: *Gate, _: *Host) !void {
    try g.eval(
        \\local function step(i) return i * 2 end
        \\gen = coroutine.wrap(function()
        \\    for i = 1, 6 do coroutine.yield(step(i)) end
        \\    return -1
        \\end)
        \\function pull(k)
        \\    local acc = 0
        \\    for _ = 1, k do acc = acc + gen() end
        \\    return acc
        \\end
        \\function failing()
        \\    local co = coroutine.create(function(x) local y = step(x) error("in the coroutine " .. y) end)
        \\    return coroutine.resume(co, 3)
        \\end
    );
    try g.callGlobal("pull", &.{capi.mh_int(2)}, .ok, 1);
    try g.callGlobal("failing", &.{}, .ok, 2);
    try g.callGlobal("pull", &.{capi.mh_int(3)}, .ok, 1);
}

/// `capi_task_test.zig`'s host work: awaits that hand `MH_WAITING` back,
/// operations settled between calls and failed, a task started by
/// `mh_call`, and a wait that settles in place.
fn tasksProgram(g: *Gate, host: *Host) !void {
    try g.expect(.ok, capi.mh_register_fn(g.box, s("start_op"), capi.MH_FN_EFFECT, &startOpFn, host, &Host.destroy));
    var out: [2]mh_value = undefined;
    _ = try g.evalInto("local function inc(v) return v + 1 end local v = await start_op() result = inc(v) return v", .waiting, &out);
    try settle(g, host, 0, true, capi.mh_int(41));
    try g.expect(.ok, capi.mh_tasks_run(g.box));

    // A failed operation raises in the task awaiting it.
    var task: u64 = 0;
    {
        const n = try g.evalInto("return await start_op()", .waiting, &out);
        try testing.expect(n >= 1);
        try g.expect(.ok, capi.mh_ref_create(g.box, out[0], &task));
    }
    try settle(g, host, 1, false, try g.str("disk on fire"));
    try g.expect(.ok, capi.mh_tasks_run(g.box));
    var t: mh_value = undefined;
    try g.expect(.ok, capi.mh_ref_get(g.box, task, &t));
    var n: usize = 0;
    try g.expect(.err_runtime, capi.mh_task_result(g.box, t, &out, out.len, &n));
    try g.expect(.ok, capi.mh_ref_free(g.box, task));

    // mh_call runs as a task once the library is loaded.
    try g.eval("function get() local function twice(v) return v * 2 end return twice(await start_op()) end");
    const get = try g.global("get");
    try g.expect(.waiting, capi.mh_call(g.box, get, null, 0, &out, 1, &n));
    try settle(g, host, 2, true, capi.mh_int(21));
    try g.expect(.ok, capi.mh_tasks_run(g.box));

    // With a wait, an await waits in place.
    host.next_open = 3;
    try g.expect(.ok, capi.mh_set_wait_fn(g.box, &waitFn, host));
    _ = try g.evalInto("local a = await start_op() local b = await start_op() return a + b + result", .ok, &out);
    try testing.expectEqual(@as(usize, 2), host.waits);
    host.release();
}

const Program = struct {
    name: []const u8,
    run: *const fn (*Gate, *Host) anyerror!void,
    config: capi.mh_config = .{},
};

const programs = [_]Program{
    .{ .name = "values", .run = &valuesProgram },
    .{ .name = "host functions", .run = &hostFnProgram },
    .{ .name = "calls", .run = &callsProgram },
    .{ .name = "coroutines", .run = &coroutineProgram },
    .{ .name = "tasks", .run = &tasksProgram },
};

test "doc 86 P6c: every embedded corpus program replays exactly from keyframes in every place a session takes them" {
    var seen: Places = .initFill(0);
    for (programs) |p| {
        errdefer std.debug.print("program: {s}\n", .{p.name});
        var g: Gate = undefined;
        try g.init(p.config);
        defer g.deinit();
        var host: Host = .{ .live = g.box };
        try p.run(&g, &host);
        try g.replayKeyframes(&seen);
        try testing.expectEqual(@as(usize, 0), host.in_scratch);
    }
    errdefer {
        var it = seen.iterator();
        while (it.next()) |e| std.debug.print("{s}: {d}\n", .{ @tagName(e.key), e.value.* });
    }
    for (std.enums.values(Place)) |place| try testing.expect(seen.get(place) > 0);
}
