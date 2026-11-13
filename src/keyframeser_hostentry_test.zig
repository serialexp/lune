//! Doc 86 §9.6 (P6c): a keyframe taken inside the outermost entry of an
//! embedding host. The entry is reified (`Vm.host_entry`): a capture
//! accepts its own reentry, the snapshot carries it (v28), and a restored
//! VM runs the entry to its boundary (`Vm.resumeHostEntry`) with the
//! results, output and final state of the live entry.

const std = @import("std");
const testing = std.testing;
const keyframeser = @import("keyframeser.zig");
const interp = @import("interp.zig");
const function = @import("function.zig");
const bytecode = @import("bytecode.zig");
const value = @import("value.zig");
const string = @import("string.zig");
const io = @import("io.zig");
const parser = @import("parser.zig");
const compiler = @import("compiler.zig");
const Diagnostics = @import("diag.zig").Diagnostics;
const schema = @import("gen/trace_schema.zig");
const util = @import("keyframeser_testutil.zig");

const Vm = interp.Vm;
const Value = value.Value;
const Proto = bytecode.Proto;
const Error = interp.Error;

/// The test's debug hooks: from step `at` on, the first prologue a keyframe
/// can be taken at (`Vm.canCaptureHere`) is captured, if `want` admits it.
const Capture = struct {
    gpa: std.mem.Allocator,
    hooks: interp.DebugHooks = undefined,
    at: u64,
    want: Where = .any,
    bytes: ?[]u8 = null,
    /// Prologues past `at` where a keyframe could not be taken.
    refused: usize = 0,
    /// A capture `canCaptureHere` refused did not fail by itself.
    leaked: bool = false,

    const Where = enum { any, in_coroutine, in_comparator };

    fn init(self: *Capture) void {
        self.hooks = .{
            .ctx = self,
            .next_event_step = self.at,
            .check = &check,
            .raise = &raise,
            .protect_enter = &protectEnter,
            .protect_leave = &protectLeave,
        };
    }

    fn deinit(self: *Capture) void {
        if (self.bytes) |b| self.gpa.free(b);
    }

    fn check(ctx: *anyopaque, vm: *Vm, proto: *const Proto, _: usize, _: u32) Error!void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        if (self.bytes != null or vm.safepoint_seq < self.at) return;
        switch (self.want) {
            .any => {},
            .in_coroutine => if (vm.current == null) return,
            // Inside `table.sort`'s comparator, a native's callback.
            .in_comparator => if (vm.native_reentry_depth < 2) return,
        }
        if (!vm.canCaptureHere(proto) or vm.pending_error != null) {
            self.refused += 1;
            // The capture refuses there too, by itself.
            if (keyframeser.encodeSnapshot(self.gpa, vm)) |b| {
                self.gpa.free(b);
                self.leaked = true;
            } else |e| if (e != error.CaptureInsideNativeActivation) {
                self.leaked = true;
            }
            return;
        }
        self.bytes = keyframeser.encodeSnapshot(self.gpa, vm) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => @panic("a capture canCaptureHere admits failed"),
        };
        self.hooks.next_event_step = std.math.maxInt(u64);
    }

    fn raise(_: *anyopaque, _: *Vm, _: Error, _: ?Value) void {}
    fn protectEnter(_: *anyopaque, _: *Vm) Error!void {}
    fn protectLeave(_: *anyopaque, _: *Vm) void {}
};

/// What an entry gave back: its results (rendered, so a string compares by
/// its bytes across two heaps) or its error, the output, and the VM's final
/// snapshot once the host has the stack back.
const Outcome = struct {
    results: std.ArrayList(u8) = .empty,
    err: ?Error = null,
    out: []const u8 = "",
    final: []u8 = &.{},

    fn deinit(self: *Outcome, gpa: std.mem.Allocator) void {
        self.results.deinit(gpa);
        gpa.free(self.final);
    }
};

fn render(gpa: std.mem.Allocator, list: *std.ArrayList(u8), v: Value) !void {
    if (v.isHeap() and v.heapType() == .string) {
        try list.print(gpa, "'{s}' ", .{string.String.fromHeader(v.asHeap()).bytes()});
    } else if (v.tag == .int) {
        try list.print(gpa, "{d} ", .{v.asInt()});
    } else try list.print(gpa, "{s} ", .{@tagName(v.tag)});
}

/// The host's side of an entry that returned `res` (or failed with `res`'s
/// error): copy out up to `want` results, then take the stack back.
fn finishEntry(gpa: std.mem.Allocator, vm: *Vm, e: interp.HostEntry, res: Error!interp.FrameResult, out: *Outcome) !void {
    if (res) |fr| {
        const n = @min(@as(usize, fr.count), e.want);
        for (0..n) |k| try render(gpa, &out.results, vm.regGet(e.base + fr.reg + k));
        vm.stack_top = e.entry_top;
    } else |err| {
        out.err = err;
        vm.pending_error = null;
        vm.unwindTo(0, e.entry_top);
    }
    out.final = try keyframeser.encodeSnapshot(gpa, vm);
}

const want_results = 4;

/// Run `source` (which defines the global `name`), then call `name(args)`
/// as an embedding host's outermost entry, under `cap`. Then restore the
/// keyframe `cap` took inside the entry, resume it, and check the resumed
/// entry against the live one.
fn expectResumedEntry(source: [:0]const u8, name: []const u8, args: []const i64, cap: *Capture) !void {
    const gpa = testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    var buf: [1024]u8 = undefined;
    var sink = io.Writer.fixed(&buf);
    vm.out = &sink;
    vm.trace.raiseSuspend();
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    _ = try vm.run(chunk.proto);

    const callee = vm.globals.get(try vm.heap.internValue(name));
    try testing.expect(callee.isHeap() and callee.heapType() == .function);
    var argv: [8]Value = undefined;
    for (args, 0..) |a, i| argv[i] = Value.int(a);
    const out_mark = sink.buffered().len;

    // The live entry.
    cap.init();
    vm.debug = &cap.hooks;
    const entry_top = vm.stack_top;
    const base = try vm.pushHostCall(function.Closure.fromHeader(callee.asHeap()), argv[0..args.len]);
    const entry: interp.HostEntry = .{ .entry_top = entry_top, .base = base, .want = want_results, .begin = 0 };
    var live: Outcome = .{};
    defer live.deinit(gpa);
    const live_res = vm.runHostEntry(entry);
    vm.debug = null;
    try testing.expect(vm.host_entry == null and vm.native_reentry_depth == 0);
    try finishEntry(gpa, &vm, entry, live_res, &live);
    live.out = sink.buffered()[out_mark..];
    try testing.expect(!cap.leaked);
    const mid = cap.bytes orelse return error.TestNoKeyframeTaken;

    // The resumed entry.
    const vm_r = try keyframeser.restore(gpa, mid, .of(source), keyframeser.NativeRegistry.base());
    defer {
        vm_r.deinit();
        gpa.destroy(vm_r);
    }
    {
        // Restore is the inverse of capture inside an entry too. Under a
        // debug session, as the capture was: frames carry their visits then.
        vm_r.debug = &cap.hooks;
        defer vm_r.debug = null;
        const mid2 = try keyframeser.encodeSnapshot(gpa, vm_r);
        defer gpa.free(mid2);
        try testing.expectEqualSlices(u8, mid, mid2);
    }
    const e = vm_r.host_entry orelse return error.TestNoHostEntry;
    try testing.expectEqual(entry, e);
    var buf_r: [1024]u8 = undefined;
    var sink_r = io.Writer.fixed(&buf_r);
    vm_r.out = &sink_r;
    vm_r.trace.raiseSuspend();
    var resumed: Outcome = .{};
    defer resumed.deinit(gpa);
    const res_r = vm_r.resumeHostEntry();
    try testing.expect(vm_r.host_entry == null and vm_r.native_reentry_depth == 0);
    try finishEntry(gpa, vm_r, e, res_r, &resumed);

    try testing.expectEqualStrings(live.results.items, resumed.results.items);
    try testing.expectEqual(live.err, resumed.err);
    // What the live entry printed after the keyframe, the resumed one prints.
    try testing.expect(std.mem.endsWith(u8, live.out, sink_r.buffered()));
    try testing.expectEqualSlices(u8, live.final, resumed.final);
}

test "doc 86 §9.6: a keyframe inside a host entry resumes to the entry's boundary with its results and final state" {
    const source =
        \\local function scale(t, k)
        \\    local out = {}
        \\    for i = 1, #t do out[i] = t[i] * k end
        \\    return out
        \\end
        \\function work(n, k)
        \\    local t = {}
        \\    for i = 1, n do t[i] = i end
        \\    local s = scale(t, k)
        \\    local acc, text = 0, ""
        \\    for i = 1, #s do
        \\        acc = acc + s[i]
        \\        text = text .. i
        \\    end
        \\    print("work", acc)
        \\    return acc, text, #s
        \\end
    ;
    // Early (before `scale`), inside `scale`'s loop, and near the end.
    for ([_]u64{ 5, 60, 160 }) |extra| {
        var cap: Capture = .{ .gpa = testing.allocator, .at = 0 };
        defer cap.deinit();
        cap.at = try stepsBefore(source) + extra;
        try expectResumedEntry(source, "work", &.{ 12, 3 }, &cap);
    }
}

test "doc 86 §9.6: a vararg entry given surplus arguments sits above them, and resumes there" {
    const source =
        \\function sum(first, ...)
        \\    local s = first
        \\    for i = 1, select("#", ...) do
        \\        s = s + select(i, ...)
        \\    end
        \\    return s, select("#", ...), ...
        \\end
    ;
    var cap: Capture = .{ .gpa = testing.allocator, .at = 0 };
    defer cap.deinit();
    cap.at = try stepsBefore(source) + 12;
    try expectResumedEntry(source, "sum", &.{ 1, 2, 3, 4, 5 }, &cap);
}

test "doc 86 §9.6: a keyframe inside a coroutine the entry resumed restores it able to yield" {
    const source =
        \\function gen(n)
        \\    local co = coroutine.create(function(m)
        \\        for i = 1, m do coroutine.yield(i * i) end
        \\        return "end"
        \\    end)
        \\    local total = 0
        \\    local ok, v = coroutine.resume(co, n)
        \\    while coroutine.status(co) ~= "dead" do
        \\        total = total + v
        \\        ok, v = coroutine.resume(co)
        \\    end
        \\    return total, v, coroutine.isyieldable()
        \\end
    ;
    var cap: Capture = .{ .gpa = testing.allocator, .at = 0, .want = .in_coroutine };
    defer cap.deinit();
    cap.at = try stepsBefore(source) + 30;
    try expectResumedEntry(source, "gen", &.{6}, &cap);
}

test "doc 86 §9.6: no keyframe is taken inside a native's callback within the entry" {
    const source =
        \\function sorted(n)
        \\    local t = {}
        \\    for i = 1, n do t[i] = (i * 7) % n end
        \\    -- A native `pcall` calls runs under a Zig frame (`Vm.callValue`), and
        \\    -- so does its comparator.
        \\    assert(pcall(table.sort, t, function(a, b) return a > b end))
        \\    local first = t[1]
        \\    for i = 1, 300 do first = first + 0 end
        \\    return first, t[n]
        \\end
    ;
    var cap: Capture = .{ .gpa = testing.allocator, .at = 0, .want = .in_comparator };
    defer cap.deinit();
    cap.at = try stepsBefore(source);
    // Every comparator prologue is refused, and no keyframe is taken.
    try testing.expectError(error.TestNoKeyframeTaken, expectResumedEntry(source, "sorted", &.{9}, &cap));
    try testing.expect(cap.refused > 0);

    // Past the sort, at the entry's own reentry, one is.
    var after: Capture = .{ .gpa = testing.allocator, .at = 0 };
    defer after.deinit();
    after.at = try stepsBefore(source) + 400;
    try expectResumedEntry(source, "sorted", &.{9}, &after);
}

test "doc 86 §9.6: an entry that raises after the keyframe raises the same error when resumed" {
    const source =
        \\function boom(n)
        \\    local acc = 0
        \\    for i = 1, n do acc = acc + i end
        \\    if acc > 10 then error("too big: " .. acc) end
        \\    return acc
        \\end
    ;
    var cap: Capture = .{ .gpa = testing.allocator, .at = 0 };
    defer cap.deinit();
    cap.at = try stepsBefore(source) + 6;
    try expectResumedEntry(source, "boom", &.{8}, &cap);
}

test "doc 86 §9.6: restore refuses a host entry whose window is not the main stack's bottom frame" {
    const gpa = testing.allocator;
    const source =
        \\function work(n)
        \\    local s = 0
        \\    for i = 1, n do s = s + i end
        \\    return s
        \\end
    ;
    var cap: Capture = .{ .gpa = gpa, .at = 0 };
    defer cap.deinit();
    cap.at = try stepsBefore(source) + 6;
    try expectResumedEntry(source, "work", &.{20}, &cap);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var file = try schema.SnapshotFile.decode(arena.allocator(), cap.bytes.?);
    const good = file.keyframe.host_entry[0];
    var bad = good;
    bad.base += 1;
    file.keyframe.host_entry = (&bad)[0..1];
    try util.expectRestoreError(file, .of(source), error.InvalidHostEntry);
    bad = good;
    bad.entry_top = good.base + 1;
    try util.expectRestoreError(file, .of(source), error.InvalidHostEntry);
    const two = [_]schema.HostEntry{ good, good };
    file.keyframe.host_entry = &two;
    try util.expectRestoreError(file, .of(source), error.InvalidHostEntry);
    file.keyframe.host_entry = (&good)[0..1];
}

/// The steps the chunk `source` takes to run: the entry's start.
fn stepsBefore(source: [:0]const u8) !u64 {
    const gpa = testing.allocator;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.trace.raiseSuspend();
    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    _ = try vm.run(chunk.proto);
    return vm.safepoint_seq;
}
