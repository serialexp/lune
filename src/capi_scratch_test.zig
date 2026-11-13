//! Doc 86 §9.6 (P6b): a session recording a C API VM replays in scratch
//! boxes. A pure host function is called again there, with the scratch box
//! as its `mh_vm`, so what it makes lands in the scratch heap; a replay
//! stops at any other host function (a barrier). A pure registration whose
//! Native the live run swept keeps its host side while history reaches
//! back before the sweep. Embedded runs record only here until P6c: the
//! session drives the box's VM with `Session.run`, and the guest calls the
//! host's functions.

const std = @import("std");
const testing = std.testing;
const capi = @import("capi.zig");
const mahina = @import("mahina");

const session_mod = mahina.debug.session;
const Session = mahina.debug.Session;
const Stop = session_mod.Stop;
const Resume = session_mod.Resume;
const Vm = mahina.interp.Vm;
const mh_value = capi.mh_value;
const mh_str = capi.mh_str;
const Status = capi.mh_status;

fn s(bytes: []const u8) mh_str {
    return .{ .ptr = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
}

/// A compiled program, kept alive for the run (as `debug/testutil.zig`'s).
const Program = struct {
    tree: mahina.ast.Ast,
    chunk: mahina.compiler.Chunk,

    fn init(gpa: std.mem.Allocator, vm: *Vm, source: [:0]const u8) !Program {
        var diags = mahina.diag.Diagnostics.init(gpa);
        defer diags.deinit();
        var tree = try mahina.parser.parse(gpa, source, &diags);
        errdefer tree.deinit();
        try testing.expect(!diags.hasErrors());
        const chunk = try mahina.compiler.compile(gpa, vm.heap, source, tree.root, &diags);
        try testing.expect(!diags.hasErrors());
        return .{ .tree = tree, .chunk = chunk };
    }

    fn deinit(self: *Program) void {
        self.chunk.deinit();
        self.tree.deinit();
    }
};

/// The driver: stops are answered from `plan` (then `continue`), and the
/// console is kept.
const Script = struct {
    plan: []const Resume = &.{},
    n: usize = 0,
    stops: usize = 0,
    history_stops: usize = 0,
    console: std.ArrayList(u8) = .empty,

    fn driver(self: *Script) session_mod.Driver {
        return .{ .ctx = self, .stopped = &stopped, .console = &consoleLine };
    }

    fn stopped(ctx: *anyopaque, _: *Session, stop: Stop) Resume {
        const self: *Script = @ptrCast(@alignCast(ctx));
        self.stops += 1;
        if (stop.in_history) self.history_stops += 1;
        if (self.n >= self.plan.len) return .@"continue";
        defer self.n += 1;
        return self.plan[self.n];
    }

    fn consoleLine(ctx: *anyopaque, _: *Session, text: []const u8) void {
        const self: *Script = @ptrCast(@alignCast(ctx));
        self.console.appendSlice(testing.allocator, text) catch @panic("OOM in a test driver");
        self.console.append(testing.allocator, '\n') catch @panic("OOM in a test driver");
    }

    fn has(self: *const Script, needle: []const u8) bool {
        return std.mem.indexOf(u8, self.console.items, needle) != null;
    }

    /// No replay differed from the live run (`verify_frontier`) or failed
    /// (a restore, a barrier).
    fn expectNoFailure(self: *const Script) !void {
        errdefer std.debug.print("console: {s}\n", .{self.console.items});
        try testing.expect(!self.has("differs"));
        try testing.expect(!self.has("failed"));
        try testing.expect(!self.has("cannot"));
    }
};

/// Counts the calls of a host function by the box they were made with.
const Calls = struct {
    live: *capi.VmBox,
    in_live: usize = 0,
    in_scratch: usize = 0,
    /// A box that is neither the live one nor a scratch box of it.
    elsewhere: usize = 0,
    destroyed: usize = 0,

    fn count(self: *Calls, box: *capi.VmBox) void {
        if (box == self.live) {
            self.in_live += 1;
        } else if (box.live == self.live) {
            self.in_scratch += 1;
        } else self.elsewhere += 1;
    }

    fn destroy(userdata: ?*anyopaque) callconv(.c) void {
        const self: *Calls = @ptrCast(@alignCast(userdata.?));
        self.destroyed += 1;
    }
};

/// `tag(i)`: the string of `i`, made with the box it was called with.
fn tagFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    const c: *Calls = @ptrCast(@alignCast(userdata.?));
    const box = vm.?;
    c.count(box);
    if (nargs < 1 or max_results < 1) return .err_runtime;
    var i: i64 = 0;
    if (capi.mh_value_int(args.?[0], &i) != .ok) return .err_runtime;
    var buf: [24]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
    if (capi.mh_string_new(box, s(text), &results.?[0]) != .ok) return .err_runtime;
    nresults.* = 1;
    return .ok;
}

/// A host function with no result: `gc()` collects, `plain()` does nothing.
fn gcFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const c: *Calls = @ptrCast(@alignCast(userdata.?));
    c.count(vm.?);
    nresults.* = 0;
    return capi.mh_collect(vm);
}

fn plainFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, _: ?[*]const mh_value, _: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const c: *Calls = @ptrCast(@alignCast(userdata.?));
    c.count(vm.?);
    nresults.* = 0;
    return .ok;
}

fn register(box: *capi.VmBox, name: []const u8, flags: u32, f: capi.mh_host_fn, c: *Calls) !void {
    try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s(name), flags, f, c, &Calls.destroy));
}

fn recording(box: *capi.VmBox, source: []const u8, min_steps: u64) mahina.debug.history.Options {
    return .{
        .program = mahina.keyframeser.Program.of(source),
        .min_steps = min_steps,
        .ratio = 0,
        .zoom_steps = 12,
        .budget = 64 << 20,
        .verify_frontier = true,
        .scratch = capi.scratchFor(box),
    };
}

fn breakAt(sess: *Session, line: u32) !void {
    var out: [1]session_mod.Breakpoint = undefined;
    try sess.setBreakpoints("main", &.{.{ .line = line }}, &out);
}

test "doc 86 §9.6: a replay calls a pure function again, with the scratch box, and its results are made in the scratch heap" {
    const gpa = testing.allocator;
    const box = try capi.createVm(gpa, .{});
    defer std.debug.assert(capi.mh_vm_free(box) == .ok);
    var tag: Calls = .{ .live = box };
    try register(box, "tag", capi.MH_FN_PURE, &tagFn, &tag);
    const source =
        \\local acc = ""
        \\for i = 1, 6 do
        \\    acc = acc .. tag(i)
        \\end
        \\return acc == "123456"
    ;
    var prog = try Program.init(gpa, &box.vm, source);
    defer prog.deinit();
    var script: Script = .{ .plan = &.{ .@"continue", .@"continue", .@"continue", .reverse_continue, .reverse_continue } };
    defer script.console.deinit(gpa);
    var sess: Session = undefined;
    sess.attach(gpa, &box.vm, script.driver(), .{ .history = recording(box, source, 3) });
    defer sess.detach();
    try breakAt(&sess, 3);
    try testing.expect((try sess.run(prog.chunk.proto)).asBool());

    try testing.expect(script.history_stops >= 2);
    try testing.expectEqual(@as(usize, 6), tag.in_live);
    try testing.expect(tag.in_scratch > 0);
    try testing.expectEqual(@as(usize, 0), tag.elsewhere);
    try script.expectNoFailure();
}

test "doc 86 §9.6: a replay that reaches a plain host function stops there, without calling it" {
    const gpa = testing.allocator;
    const box = try capi.createVm(gpa, .{});
    defer std.debug.assert(capi.mh_vm_free(box) == .ok);
    var plain: Calls = .{ .live = box };
    try register(box, "plain", 0, &plainFn, &plain);
    // The second call's barrier keyframe is not due before the end
    // (`min_steps` after the first's), so stepping back after it replays
    // from the first's, and meets the call.
    const source =
        \\local n = 0
        \\plain()
        \\for i = 1, 40 do n = n + i end
        \\plain()
        \\local m = n + 1
        \\return m
    ;
    var prog = try Program.init(gpa, &box.vm, source);
    defer prog.deinit();
    var script: Script = .{ .plan = &.{.{ .back = .{} }} };
    defer script.console.deinit(gpa);
    var sess: Session = undefined;
    sess.attach(gpa, &box.vm, script.driver(), .{ .history = recording(box, source, 100_000) });
    defer sess.detach();
    try breakAt(&sess, 5);
    try testing.expectEqual(@as(i64, 821), (try sess.run(prog.chunk.proto)).asInt());

    try testing.expectEqual(@as(usize, 2), plain.in_live);
    try testing.expectEqual(@as(usize, 0), plain.in_scratch);
    try testing.expect(script.has("cannot be replayed"));
    try testing.expect(script.has("host function 'plain'"));
}

const sweep_source =
    \\local function use() return tmp(1) end
    \\local x = use()
    \\tmp = nil
    \\gc()
    \\local y = x .. "!"
    \\return y == "1!"
;

test "doc 86 §9.6: a swept pure registration is kept while history reaches back before the sweep, and released at detach" {
    const gpa = testing.allocator;
    const box = try capi.createVm(gpa, .{});
    defer std.debug.assert(capi.mh_vm_free(box) == .ok);
    var tmp: Calls = .{ .live = box };
    var gc: Calls = .{ .live = box };
    try register(box, "tmp", capi.MH_FN_PURE, &tagFn, &tmp);
    try register(box, "gc", capi.MH_FN_PURE, &gcFn, &gc);
    var prog = try Program.init(gpa, &box.vm, sweep_source);
    defer prog.deinit();
    // At line 5, back to the start of history, from before the sweep, then
    // forward again: the replay calls `tmp` again.
    var script: Script = .{ .plan = &.{.reverse_continue} };
    defer script.console.deinit(gpa);
    var sess: Session = undefined;
    sess.attach(gpa, &box.vm, script.driver(), .{ .history = recording(box, sweep_source, 100_000) });
    try breakAt(&sess, 5);
    const ok = sess.run(prog.chunk.proto);
    const h = &sess.hist.?;
    const retained = h.retained.items.len;
    const destroyed_before = tmp.destroyed;
    sess.detach();
    try testing.expect((try ok).asBool());

    // Swept live, kept for the history, released at detach.
    try testing.expectEqual(@as(usize, 1), retained);
    try testing.expectEqual(@as(usize, 0), destroyed_before);
    try testing.expectEqual(@as(usize, 1), tmp.destroyed);
    try testing.expectEqual(@as(usize, 1), tmp.in_live);
    try testing.expect(tmp.in_scratch > 0);
    try testing.expectEqual(@as(usize, 0), tmp.elsewhere);
    try testing.expect(script.history_stops > 0);
    try script.expectNoFailure();
    try testing.expectEqual(@as(usize, 0), gc.destroyed);
}

test "doc 86 §9.6: a swept pure registration is released once history is cut past the sweep" {
    const gpa = testing.allocator;
    const box = try capi.createVm(gpa, .{});
    defer std.debug.assert(capi.mh_vm_free(box) == .ok);
    var tmp: Calls = .{ .live = box };
    var gc: Calls = .{ .live = box };
    var plain: Calls = .{ .live = box };
    try register(box, "tmp", capi.MH_FN_PURE, &tagFn, &tmp);
    try register(box, "gc", capi.MH_FN_PURE, &gcFn, &gc);
    try register(box, "plain", 0, &plainFn, &plain);
    const source =
        \\local function use() return tmp(1) end
        \\local x = use()
        \\tmp = nil
        \\gc()
        \\plain()
        \\local y = x .. "!"
        \\return y == "1!"
    ;
    var prog = try Program.init(gpa, &box.vm, source);
    defer prog.deinit();
    var script: Script = .{};
    defer script.console.deinit(gpa);
    var sess: Session = undefined;
    sess.attach(gpa, &box.vm, script.driver(), .{ .history = recording(box, source, 100_000) });
    defer sess.detach();
    try testing.expect((try sess.run(prog.chunk.proto)).asBool());
    // The barrier after the sweep cut history at a keyframe after it.
    try testing.expect(sess.hist.?.barrier);
    try testing.expectEqual(@as(usize, 0), sess.hist.?.retained.items.len);
    try testing.expectEqual(@as(usize, 0), sess.hist.?.retained_bytes);
    try testing.expectEqual(@as(usize, 1), tmp.destroyed);
}

/// `ticks()`: how many times it was called, anywhere. Marked pure, which it
/// is not: it reads host state that changes.
fn ticksFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, _: ?[*]const mh_value, _: usize, results: ?[*]mh_value, max_results: usize, nresults: *usize) callconv(.c) Status {
    const c: *Calls = @ptrCast(@alignCast(userdata.?));
    c.count(vm.?);
    if (max_results < 1) return .err_runtime;
    results.?[0] = capi.mh_int(@intCast(c.in_live + c.in_scratch));
    nresults.* = 1;
    return .ok;
}

test "doc 86 §9.6: with verify_frontier, a replay names a pure function that returned something else than in the live run" {
    const gpa = testing.allocator;
    const box = try capi.createVm(gpa, .{});
    defer std.debug.assert(capi.mh_vm_free(box) == .ok);
    var ticks: Calls = .{ .live = box };
    try register(box, "ticks", capi.MH_FN_PURE, &ticksFn, &ticks);
    const source =
        \\local t = 0
        \\for i = 1, 5 do
        \\    t = t + ticks()
        \\end
        \\return t
    ;
    var prog = try Program.init(gpa, &box.vm, source);
    defer prog.deinit();
    var script: Script = .{ .plan = &.{ .@"continue", .@"continue", .reverse_continue } };
    defer script.console.deinit(gpa);
    var sess: Session = undefined;
    sess.attach(gpa, &box.vm, script.driver(), .{ .history = recording(box, source, 100_000) });
    defer sess.detach();
    try breakAt(&sess, 3);
    _ = try sess.run(prog.chunk.proto);

    try testing.expectEqual(@as(usize, 5), ticks.in_live);
    try testing.expect(ticks.in_scratch > 0);
    errdefer std.debug.print("console: {s}\n", .{script.console.items});
    try testing.expect(script.has("the host function 'ticks' is marked MH_FN_PURE, but called again in a replay it returned something else"));
}

/// `probe(t)`: in a scratch box, whether its id index resolves `t`'s id to
/// `t`. The live box has no index.
const Probe = struct {
    live: *capi.VmBox,
    in_live: usize = 0,
    resolved: usize = 0,
    unresolved: usize = 0,

    fn destroy(_: ?*anyopaque) callconv(.c) void {}
};

fn probeFn(vm: ?*capi.VmBox, userdata: ?*anyopaque, args: ?[*]const mh_value, nargs: usize, _: ?[*]mh_value, _: usize, nresults: *usize) callconv(.c) Status {
    const p: *Probe = @ptrCast(@alignCast(userdata.?));
    const box = vm.?;
    nresults.* = 0;
    if (nargs < 1) return .err_runtime;
    if (box == p.live) {
        if (box.vm.heap.id_index != null) return .err_runtime;
        p.in_live += 1;
        return .ok;
    }
    const ix = box.vm.heap.id_index orelse return .err_runtime;
    const h: *mahina.object.GcHeader = @ptrFromInt(args.?[0].payload);
    const found = ix.resolve(box.vm.heap, h.id) catch return .err_runtime;
    if (found == h) p.resolved += 1 else p.unresolved += 1;
    return .ok;
}

test "doc 86 §9.6: a scratch box's id index resolves both restored objects and ones its replay made" {
    const gpa = testing.allocator;
    const box = try capi.createVm(gpa, .{});
    defer std.debug.assert(capi.mh_vm_free(box) == .ok);
    var probe: Probe = .{ .live = box };
    try testing.expectEqual(Status.ok, capi.mh_register_fn(box, s("probe"), capi.MH_FN_PURE, &probeFn, &probe, &Probe.destroy));
    // `kept` exists at every keyframe; each `{}` is made after it.
    const source =
        \\local kept = {}
        \\for i = 1, 6 do
        \\    probe(kept)
        \\    probe({ i })
        \\end
        \\return true
    ;
    var prog = try Program.init(gpa, &box.vm, source);
    defer prog.deinit();
    var script: Script = .{ .plan = &.{ .@"continue", .@"continue", .@"continue", .reverse_continue, .reverse_continue } };
    defer script.console.deinit(gpa);
    var sess: Session = undefined;
    sess.attach(gpa, &box.vm, script.driver(), .{ .history = recording(box, source, 3) });
    defer sess.detach();
    try breakAt(&sess, 3);
    try testing.expect((try sess.run(prog.chunk.proto)).asBool());

    try testing.expectEqual(@as(usize, 12), probe.in_live);
    try testing.expect(probe.resolved >= 2);
    try testing.expectEqual(@as(usize, 0), probe.unresolved);
    try script.expectNoFailure();
}
