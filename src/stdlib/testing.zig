//! Built-in pure-mahina `testing` module bridge (doc 96 §3.3, §3.4).
//!
//! Pure, host-free, wasm32-freestanding clean (Rule Z-2).
//! - `@testing_config()` returns `(file, filters, list_only, fail_fast)` from
//!   `vm.test_config`.
//! - `@testing_emit(kind, name, location, message, traceback)` is a pure host
//!   observation sink: updates `vm.test_summary`, invokes `vm.test_event_sink`
//!   if installed, allocates zero VM heap objects, logs zero effects, and
//!   returns `nil`.
//! - Both natives are registered as `.manual = true` in `interp.base_natives`
//!   so `Vm.init` allocates zero bootstrap objects (zero `next_obj_id` shift for
//!   non-test programs) while keyframe restore can still rebind them by name.

const std = @import("std");
const value = @import("../value.zig");
const function = @import("../function.zig");
const interp = @import("../interp.zig");
const load = @import("load.zig");
const pkg_map = @import("../pkg_map.zig");

const Value = value.Value;
const Vm = interp.Vm;

pub const harness_chunk_name = "=[testing]";
pub const harness_source = @embedFile("../test_harness.mah");

pub const TestConfig = struct {
    file: []const u8 = "",
    filters: []const []const u8 = &.{},
    list_only: bool = false,
    fail_fast: bool = false,
};

pub const TestSummary = struct {
    passed: u64 = 0,
    failed: u64 = 0,
    skipped: u64 = 0,
    listed: u64 = 0,
};

pub const EventKind = enum {
    case_start,
    case_pass,
    case_fail,
    case_skip,
    case_list,

    pub fn fromBytes(s: []const u8) ?EventKind {
        if (std.mem.eql(u8, s, "case_start")) return .case_start;
        if (std.mem.eql(u8, s, "case_pass")) return .case_pass;
        if (std.mem.eql(u8, s, "case_fail")) return .case_fail;
        if (std.mem.eql(u8, s, "case_skip")) return .case_skip;
        if (std.mem.eql(u8, s, "case_list")) return .case_list;
        return null;
    }

    pub fn toBytes(self: EventKind) []const u8 {
        return switch (self) {
            .case_start => "case_start",
            .case_pass => "case_pass",
            .case_fail => "case_fail",
            .case_skip => "case_skip",
            .case_list => "case_list",
        };
    }
};

pub const TestEvent = struct {
    kind: EventKind,
    name: []const u8,
    location: []const u8,
    message: []const u8,
    traceback: []const u8,
    safepoint: u64,
};

pub const EventSink = struct {
    ctx: *anyopaque,
    emit: *const fn (ctx: *anyopaque, ev: TestEvent) void,
};

inline fn vmOf(ctx: *anyopaque) *Vm {
    return @ptrCast(@alignCast(ctx));
}

fn testingConfig1(ctx: *anyopaque, _: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    return vm.heap.internValue(vm.test_config.file);
}

fn testingConfigN(ctx: *anyopaque, _: []const Value, out: []Value) anyerror!usize {
    const vm = vmOf(ctx);
    const file_val = try vm.heap.internValue(vm.test_config.file);
    const filters_tbl = try vm.heap.newTable();
    for (vm.test_config.filters, 0..) |f, i| {
        try filters_tbl.set(vm.gpa, Value.int(@intCast(i + 1)), try vm.heap.internValue(f));
    }
    const vals = [_]Value{
        file_val,
        Value.heap(&filters_tbl.header),
        Value.boolean(vm.test_config.list_only),
        Value.boolean(vm.test_config.fail_fast),
    };
    const n = @min(out.len, vals.len);
    @memcpy(out[0..n], vals[0..n]);
    return n;
}

/// Pure host observation sink: zero VM heap allocations, zero effects.
fn testingEmit(ctx: *anyopaque, args: []const Value) anyerror!Value {
    const vm = vmOf(ctx);
    const kind_s = if (args.len >= 1) (interp.strBytes(args[0]) orelse "") else "";
    const kind = EventKind.fromBytes(kind_s) orelse return Value.nil();
    const name = if (args.len >= 2) (interp.strBytes(args[1]) orelse "") else "";
    const location = if (args.len >= 3) (interp.strBytes(args[2]) orelse "") else "";
    const message = if (args.len >= 4) (interp.strBytes(args[3]) orelse "") else "";
    const traceback = if (args.len >= 5) (interp.strBytes(args[4]) orelse "") else "";

    switch (kind) {
        .case_pass => vm.test_summary.passed += 1,
        .case_fail => vm.test_summary.failed += 1,
        .case_skip => vm.test_summary.skipped += 1,
        .case_list => vm.test_summary.listed += 1,
        .case_start => {},
    }

    if (vm.test_event_sink) |sink| {
        sink.emit(sink.ctx, .{
            .kind = kind,
            .name = name,
            .location = location,
            .message = message,
            .traceback = traceback,
            .safepoint = vm.safepoint_seq,
        });
    }
    return Value.nil();
}

/// Internal manual natives concatenated into `interp.base_natives` so keyframe
/// restoration can rebind them by name without shifting bootstrap `next_obj_id`.
pub const natives = [_]function.BaseNative{
    .{ .name = "@testing_config", .func = &testingConfig1, .multi = &testingConfigN, .manual = true },
    .{ .name = "@testing_emit", .func = &testingEmit, .manual = true },
};

/// Compile and evaluate `src/test_harness.mah` on first `require("testing")`,
/// passing `@testing_config` and `@testing_emit` as chunk varargs (same pattern
/// as `Vm.loadTaskLib`).
pub fn loadTestingModule(vm: *Vm) anyerror!Value {
    var chunk_out: [2]Value = undefined;
    const n = load.compileToClosure(vm, harness_source, harness_chunk_name, pkg_map.project_owner, &chunk_out) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return vm.raiseLocatedError("testing: failed to compile built-in test harness", 0),
    };
    if (n != 1) return vm.raiseLocatedError("testing: failed to compile built-in test harness", 0);

    const cfg_nat = try vm.heap.newNativeFrom(interp.templateOf("@testing_config"));
    const emit_nat = try vm.heap.newNativeFrom(interp.templateOf("@testing_emit"));
    var args = [_]Value{
        Value.heap(&cfg_nat.header),
        Value.heap(&emit_nat.header),
    };
    var out: [1]Value = .{Value.nil()};
    _ = try vm.callValue(chunk_out[0], &args, &out);
    return out[0];
}

// ---------------------------------------------------------------------------
// Unit tests (in-process VM)
// ---------------------------------------------------------------------------

const parser = @import("../parser.zig");
const compiler = @import("../compiler.zig");
const diag = @import("../diag.zig");

const CapturedEvent = struct {
    kind: EventKind,
    name: []u8,
    location: []u8,
    message: []u8,
    traceback: []u8,
    safepoint: u64,
};

const CaptureSink = struct {
    gpa: std.mem.Allocator,
    events: std.ArrayList(CapturedEvent) = .empty,

    fn deinit(self: *CaptureSink) void {
        for (self.events.items) |ev| {
            self.gpa.free(ev.name);
            self.gpa.free(ev.location);
            self.gpa.free(ev.message);
            self.gpa.free(ev.traceback);
        }
        self.events.deinit(self.gpa);
    }

    fn sink(self: *CaptureSink) EventSink {
        return .{ .ctx = self, .emit = &emitFn };
    }

    fn emitFn(ctx: *anyopaque, ev: TestEvent) void {
        const self: *CaptureSink = @ptrCast(@alignCast(ctx));
        self.events.append(self.gpa, .{
            .kind = ev.kind,
            .name = self.gpa.dupe(u8, ev.name) catch return,
            .location = self.gpa.dupe(u8, ev.location) catch return,
            .message = self.gpa.dupe(u8, ev.message) catch return,
            .traceback = self.gpa.dupe(u8, ev.traceback) catch return,
            .safepoint = ev.safepoint,
        }) catch {};
    }
};

fn runTestScript(
    gpa: std.mem.Allocator,
    source: [:0]const u8,
    cfg: TestConfig,
    cap: *CaptureSink,
) !TestSummary {
    var diags = diag.Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    if (diags.hasErrors()) return error.ParseError;

    var vm = try Vm.init(gpa);
    defer vm.deinit();
    vm.test_config = cfg;
    vm.test_event_sink = cap.sink();

    var chunk = try compiler.compile(gpa, vm.heap, source, tree.root, &diags);
    defer chunk.deinit();
    if (diags.hasErrors()) return error.CompileError;

    _ = try vm.run(chunk.proto);
    return vm.test_summary;
}

test "testing: immediate execution order and assertions" {
    const t = std.testing;
    var cap = CaptureSink{ .gpa = t.allocator };
    defer cap.deinit();

    const summary = try runTestScript(t.allocator,
        \\local t = require("testing")
        \\local log = {}
        \\log[#log + 1] = "setup"
        \\t.test("first", function()
        \\    log[#log + 1] = "first"
        \\    t.ok(1 == 1)
        \\    t.eq({ a = 1, b = { 2, 3 } }, { a = 1, b = { 2, 3 } })
        \\    t.ne(1, 2)
        \\    t.ne({ 1, 2 }, { 1, 3 })
        \\    t.near(0.1 + 0.2, 0.3, 1e-9)
        \\    t.err(function() error("boom 42") end, "boom")
        \\    local re = require("regex")
        \\    t.err(function() error("code E1234 failed") end, re.compile("E\\d{4}"))
        \\end)
        \\log[#log + 1] = "between"
        \\t.test("second", function()
        \\    log[#log + 1] = "second"
        \\    t.eq(log, { "setup", "first", "between", "second" })
        \\end)
        \\log[#log + 1] = "cleanup"
        \\assert(#log == 5 and log[5] == "cleanup")
    , .{ .file = "unit_test.mah" }, &cap);

    try t.expectEqual(@as(u64, 2), summary.passed);
    try t.expectEqual(@as(u64, 0), summary.failed);
    try t.expectEqual(@as(u64, 0), summary.skipped);
}

test "testing: failures, table/multiline/cyclic diffs, NaN, and skip forms" {
    const t = std.testing;
    var cap = CaptureSink{ .gpa = t.allocator };
    defer cap.deinit();

    const summary = try runTestScript(t.allocator,
        \\local t = require("testing")
        \\t.test("table diff", function()
        \\    t.eq({ a = 1, b = 2 }, { a = 1, b = 99 })
        \\end)
        \\t.test("cyclic eq ok", function()
        \\    local a = {}
        \\    a.self = a
        \\    local b = {}
        \\    b.self = b
        \\    t.eq(a, b)
        \\end)
        \\t.test("nan not equal", function()
        \\    t.eq(0 / 0, 0 / 0)
        \\end)
        \\t.test("multiline diff", function()
        \\    t.eq("line1\nline2\nline3", "line1\nDIFF\nline3")
        \\end)
        \\t.test("t.fail", function()
        \\    t.fail("explicit fail")
        \\end)
        \\t.skip("skip outer", function()
        \\    t.fail("must not run")
        \\end)
        \\t.test("skip inner", function()
        \\    t.skip("needs network")
        \\    t.fail("must not run")
        \\end)
        \\t.test("nested disallowed", function()
        \\    t.test("inner", function() end)
        \\end)
    , .{ .file = "unit_test.mah" }, &cap);

    try t.expectEqual(@as(u64, 1), summary.passed);
    try t.expectEqual(@as(u64, 5), summary.failed);
    try t.expectEqual(@as(u64, 2), summary.skipped);

    var saw_table_diff = false;
    var saw_multiline_diff = false;
    var saw_nested_err = false;
    for (cap.events.items) |ev| {
        if (ev.kind == .case_fail) {
            if (std.mem.eql(u8, ev.name, "table diff")) {
                try t.expect(std.mem.indexOf(u8, ev.message, "key b") != null);
                try t.expect(ev.traceback.len > 0);
                saw_table_diff = true;
            }
            if (std.mem.eql(u8, ev.name, "multiline diff")) {
                try t.expect(std.mem.indexOf(u8, ev.message, "line 2") != null);
                saw_multiline_diff = true;
            }
            if (std.mem.eql(u8, ev.name, "nested disallowed")) {
                try t.expect(std.mem.indexOf(u8, ev.message, "nested") != null);
                saw_nested_err = true;
            }
        }
    }
    try t.expect(saw_table_diff);
    try t.expect(saw_multiline_diff);
    try t.expect(saw_nested_err);
}

test "testing: filter, list_only, and fail_fast config" {
    const t = std.testing;
    const src =
        \\local t = require("testing")
        \\ran = 0
        \\t.test("alpha", function() ran = ran + 1; t.fail("bad") end)
        \\t.test("beta", function() ran = ran + 1 end)
        \\t.test("gamma", function() ran = ran + 1 end)
    ;

    // --list: runs zero bodies, emits case_list for matched names
    {
        var cap = CaptureSink{ .gpa = t.allocator };
        defer cap.deinit();
        const flt = [_][]const u8{ "alpha", "gamma" };
        const summary = try runTestScript(t.allocator, src, .{
            .file = "f_test.mah",
            .filters = &flt,
            .list_only = true,
        }, &cap);
        try t.expectEqual(@as(u64, 2), summary.listed);
        try t.expectEqual(@as(u64, 0), summary.passed);
        try t.expectEqual(@as(u64, 0), summary.failed);
    }

    // --fail-fast: stops after alpha fails
    {
        var cap = CaptureSink{ .gpa = t.allocator };
        defer cap.deinit();
        const summary = try runTestScript(t.allocator, src, .{
            .file = "f_test.mah",
            .fail_fast = true,
        }, &cap);
        try t.expectEqual(@as(u64, 1), summary.failed);
        try t.expectEqual(@as(u64, 0), summary.passed);
    }
}

test "testing: async test body and async error traceback" {
    const t = std.testing;
    var cap = CaptureSink{ .gpa = t.allocator };
    defer cap.deinit();

    const summary = try runTestScript(t.allocator,
        \\local t = require("testing")
        \\local function helper_assert()
        \\    t.eq(1, 2)
        \\end
        \\local function helper_fail()
        \\    error("async boom")
        \\end
        \\t.test("async pass", async function()
        \\    local f = async function(x) return x * 2 end
        \\    local v = await f(21)
        \\    t.eq(v, 42)
        \\end)
        \\t.test("async assert fail", async function()
        \\    helper_assert()
        \\end)
        \\t.test("async error fail", async function()
        \\    helper_fail()
        \\end)
        \\t.test("async t.err", async function()
        \\    t.err(async function() error("expected async err") end, "expected async")
        \\end)
    , .{ .file = "async_test.mah" }, &cap);

    try t.expectEqual(@as(u64, 2), summary.passed);
    try t.expectEqual(@as(u64, 2), summary.failed);

    var saw_assert_tb = false;
    var saw_error_msg = false;
    for (cap.events.items) |ev| {
        if (ev.kind == .case_fail and std.mem.eql(u8, ev.name, "async assert fail")) {
            try t.expect(std.mem.indexOf(u8, ev.traceback, "helper_assert") != null);
            saw_assert_tb = true;
        }
        if (ev.kind == .case_fail and std.mem.eql(u8, ev.name, "async error fail")) {
            try t.expect(std.mem.indexOf(u8, ev.message, "async boom") != null);
            try t.expect(ev.traceback.len > 0);
            saw_error_msg = true;
        }
    }
    try t.expect(saw_assert_tb);
    try t.expect(saw_error_msg);
}
