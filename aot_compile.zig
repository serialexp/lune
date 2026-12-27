//! Offline driver. Only this layer reads source and writes diagnostic reports.
pub const debug = @import("jit_unwind").debug;
pub const ring_v2_input_consumer = true;
const std = @import("std");
const compiler = @import("aot/compiler.zig");
const source = @import("aot/source_packed.zig");
const ir = @import("aot/packed_ir.zig");
const cost = @import("aot/score.zig");
const output = @import("aot/report.zig");
const eql = std.mem.eql;

fn now() u64 {
    var t: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &t) != 0) @panic("clock_gettime");
    return @intCast(t.sec * 1000000000 + t.nsec);
}

fn less(_: void, a: u64, b: u64) bool {
    return a < b;
}

/// Measure source in memory to callable executable, including W^X and unwind
/// registration. Neither execution nor destroying the result is on the clock.
fn benchmark(io: std.Io, gpa: std.mem.Allocator, text: [:0]const u8, model: cost.Model) !void {
    var times: [101]u64 = undefined;
    var check: ?u64 = null;
    var count: usize = 0;
    for (&times) |*elapsed| {
        const start = now();
        var exe = try compiler.compile(gpa, text, .{ .model = model });
        elapsed.* = now() - start;
        defer exe.deinit();
        const result = try exe.run(257);
        if (result != (check orelse result)) return error.UnstableResult;
        count = exe.ranking.len;
        check = result;
    }
    const first = times[0];
    std.mem.sortUnstable(u64, &times, {}, less);
    var buf: [256]u8 = undefined;
    const message = try std.mem.print(
        &buf,
        "{s}: {d} candidates, 101 compilations, ns first={d} min={d} median={d} p95={d} max={d}, check={d}\n",
        .{ @tagName(model), count, first, times[0], times[50], times[95], times[100], check.? },
    );
    try std.Io.File.stdout().writeStreamingAll(io, message);
}

// One fresh compiler process per sample. The harness owns repetition, image
// verification and aggregation. No timers or counters inside the proof loop.
const Sample = struct {
    const Stage = enum { derive, prove, emit, map, run };
    last: u64,
    ns: [5]u64 = undefined,
    strategy: @import("aot/grid.zig").Strategy,
    stats: @import("aot/grid.zig").Stats = .{},

    pub fn mark(self: *Sample, stage: Stage) void {
        const end = now();
        self.ns[@backingInt(stage)] = end - self.last;
        self.last = end;
    }
};

fn gridSample(io: std.Io, gpa: std.mem.Allocator, text: [:0]const u8, name: []const u8, limit: u32, n: u32, path: []const u8, strategy: @import("aot/grid.zig").Strategy) !void {
    var tracker = @import("src/mem.zig").TrackingAllocator.init(gpa);
    defer tracker.assertNoLeaks();
    const start = now();
    var sample = Sample{ .last = start, .strategy = strategy };
    var kernel = try @import("aot/source_grid.zig").compileObserved(tracker.allocator(), text, name, limit, 50_000_000, &sample);
    defer kernel.deinit();
    sample.mark(.map);
    const total = sample.last - start;
    const bits: u64 = @bitCast(try kernel.run(n));
    sample.mark(.run);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = kernel.page.code, .flags = .{ .exclusive = true } });
    var buf: [512]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "grid1 {x} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        bits,         kernel.corrections, kernel.page.code.len, tracker.stats.alloc_count, tracker.stats.peak_bytes,
        total,        sample.ns[0],       sample.ns[1],         sample.ns[2],              sample.ns[3],
        sample.ns[4],
    }));
    const s = sample.stats;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "work {d} {d} {d} {d} {d}\n", .{ s.scalar, s.exact, s.tie_blocks, s.attempted, s.replayed }));
}

fn rankSample(io: std.Io, gpa: std.mem.Allocator, text: [:0]const u8, name: []const u8, args: anytype) !void {
    const n = try std.fmt.parseInt(i64, args.next() orelse return error.ExpectedLimit, 10);
    const path = args.next() orelse return error.ExpectedOutput;
    if (args.next() != null) return error.ExtraArgument;
    var tracker = @import("src/mem.zig").TrackingAllocator.init(gpa);
    defer tracker.assertNoLeaks();
    const start = now();
    var sample = Sample{ .last = start, .strategy = .scalar };
    const effects = try @import("aot/source_rank.zig").derive(tracker.allocator(), text, name);
    sample.mark(.derive);
    var kernel = try @import("aot/rank_native.zig").build(tracker.allocator(), effects, &sample);
    defer kernel.deinit();
    sample.mark(.map);
    const total = sample.last - start;
    const result = try kernel.run(n);
    sample.mark(.run);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = kernel.image, .flags = .{ .exclusive = true } });
    var buf: [256]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "rank1 {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        result,       @import("aot/rank.zig").rows, kernel.image.len, tracker.stats.alloc_count, tracker.stats.peak_bytes,
        total,        sample.ns[0],                 sample.ns[1],     sample.ns[2],              sample.ns[3],
        sample.ns[4],
    }));
}

fn ringSample(io: std.Io, gpa: std.mem.Allocator, text: [:0]const u8, args: anytype, batch: bool) !void {
    const seed = if (batch) try @import("ring_common").parseSeed(args.next() orelse return error.MissingSeed) else null;
    const n = if (batch) 0 else try std.fmt.parseInt(u32, args.next() orelse return error.ExpectedRounds, 10);
    const t = if (batch) 0 else try std.fmt.parseInt(u32, args.next() orelse return error.ExpectedLength, 10);
    const path = if (batch) "" else args.next() orelse return error.ExpectedOutput;
    if (args.next() != null) return error.ExtraArgument;
    var tracker = @import("src/mem.zig").TrackingAllocator.init(gpa);
    defer tracker.assertNoLeaks();
    const start = now();
    var sample = Sample{ .last = start, .strategy = .scalar };
    const fold = try @import("aot/source_ring.zig").derive(tracker.allocator(), text);
    sample.mark(.derive);
    const plan = try @import("aot/ring.zig").prepare(fold);
    sample.mark(.prove);
    var kernel = try @import("aot/ring_native.zig").build(tracker.allocator(), &plan, &sample);
    defer kernel.deinit();
    sample.mark(.map);
    const total = sample.last - start;
    if (seed) |value| {
        const entry = kernel.page.entry(fn (u32, u32) callconv(.c) u32);
        return @import("aot/blind/ring-v2/judge.zig").measure(entry, value);
    }
    const result = try kernel.run(n, t);
    sample.mark(.run);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = kernel.page.code, .flags = .{ .exclusive = true } });
    var buf: [256]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "ring2 {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        result,       plan.rows.len, kernel.page.code.len, tracker.stats.alloc_count, tracker.stats.peak_bytes,
        total,        sample.ns[0],  sample.ns[1],         sample.ns[2],              sample.ns[3],
        sample.ns[4],
    }));
}

fn gridAction(io: std.Io, gpa: std.mem.Allocator, text: [:0]const u8, name: []const u8, args: anytype, bench: bool, sample: bool) !void {
    const grid = @import("aot/source_grid.zig");
    const limit = try std.fmt.parseInt(u32, args.next() orelse return error.ExpectedLimit, 10);
    const n = try std.fmt.parseInt(u32, args.next() orelse return error.ExpectedRounds, 10);
    const path = if (bench) "" else args.next() orelse return error.ExpectedOutput;
    if (sample) {
        const mode = args.next() orelse "filtered";
        if (args.next() != null) return error.ExtraArgument;
        inline for (.{ .scalar, .exact, .filtered }) |strategy| {
            if (eql(u8, mode, @tagName(strategy))) return gridSample(io, gpa, text, name, limit, n, path, strategy);
        }
        return error.ExpectedStrategy;
    }
    if (args.next() != null) return error.ExtraArgument;
    var times: [11]u64 = undefined;
    var check: ?u64 = null;
    var events: usize = 0;
    for (times[0..if (bench) @as(usize, 11) else 1]) |*elapsed| {
        const start = now();
        var kernel = try grid.compile(gpa, text, name, limit, 50_000_000);
        elapsed.* = now() - start;
        defer kernel.deinit();
        const bits: u64 = @bitCast(try kernel.run(n));
        if (bits != (check orelse bits)) return error.UnstableResult;
        check = bits;
        events = kernel.corrections;
        if (!bench) try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = kernel.page.code, .flags = .{ .exclusive = true } });
    }
    var buf: [256]u8 = undefined;
    if (bench) {
        std.mem.sortUnstable(u64, &times, {}, less);
        try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "compile_ns min={d} median={d} max={d}\n", .{ times[0], times[5], times[10] }));
    }
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "bits={x} corrections={d}\n", .{ check.?, events }));
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    defer args.deinit();
    _ = args.next();
    const action = args.next() orelse return error.ExpectedAction;
    const audit = eql(u8, action, "audit");
    const bench = eql(u8, action, "bench");
    const run = eql(u8, action, "run");
    const grid_bench = eql(u8, action, "grid-bench");
    const sample = eql(u8, action, "grid-sample");
    const grid = sample or grid_bench or eql(u8, action, "grid");
    const batch = eql(u8, action, "ring-batch");
    const ring = batch or eql(u8, action, "ring-sample");
    const packed_sample = eql(u8, action, "packed-sample");
    const affine = eql(u8, action, "affine-sample");
    const rank = eql(u8, action, "rank-sample");
    if (!rank and !affine and !packed_sample and !ring and !grid and !audit and !bench and !run and !eql(u8, action, "source")) return error.ExpectedAction;
    const wanted = if (ring or affine) "" else args.next() orelse return error.ExpectedModel;
    const both = eql(u8, wanted, "both");
    if (!rank and !affine and !ring and !grid and !both and !eql(u8, wanted, "count") and !eql(u8, wanted, "dependency")) return error.ExpectedModel;
    const io = init.io;
    const gpa = std.heap.c_allocator;
    var buf: [32769]u8 = undefined;
    const text: ?[:0]const u8 = if (!audit) blk: {
        const path = args.next() orelse return error.ExpectedSource;
        const data = try std.Io.Dir.cwd().readFile(io, path, &buf);
        if (data.len == buf.len) return error.SourceTooLarge;
        buf[data.len] = 0;
        break :blk buf[0..data.len :0];
    } else null;
    if (rank) return rankSample(io, gpa, text.?, wanted, &args);
    if (ring) return ringSample(io, gpa, text.?, &args, batch);
    if (grid) return gridAction(io, gpa, text.?, wanted, &args, grid_bench, sample);
    const rounds = if (bench or audit) 1 else try std.fmt.parseInt(u32, args.next() orelse return error.ExpectedRounds, 10);
    if (rounds == 0) return error.InvalidCountdown;
    if (affine) {
        if (args.next() != null) return error.ExtraArgument;
        return @import("aot/loop_samples.zig").scalar(io, gpa, text.?, rounds, now);
    }
    const root = if (bench or run) "" else args.next() orelse return error.ExpectedOutput;
    if (args.next() != null) return error.ExtraArgument;
    if (packed_sample) {
        if (both) return error.ExpectedModel;
        return @import("aot/loop_samples.zig").roundTrip(io, gpa, text.?, rounds, root, if (eql(u8, wanted, "count")) .count else .dependency, now);
    }
    const loop: source.Loop = if (bench or run) undefined else if (text) |src| try source.derive(gpa, src) else .{
        .program = try ir.roundTrip(10, 2, 0, 1000000007),
        .checksum = 0,
        .steps = 0,
        .wire = [_]u8{ 0, 10 } ++ @as([64]u8, @splat(0)),
    };
    if (both and !bench and !run) try output.mkdir(io, root);
    for ([_]cost.Model{ .dependency, .count }) |model| {
        if (!both and !eql(u8, wanted, @tagName(model))) continue;
        var path: [4096]u8 = undefined;
        if (bench) {
            try benchmark(io, gpa, text.?, model);
        } else if (run) {
            var exe = try compiler.compile(gpa, text.?, .{ .model = model });
            defer exe.deinit();
            try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&path, "{d}\n", .{try exe.run(rounds)}));
        } else {
            const dir = if (both) try std.mem.print(&path, "{s}/{s}", .{ root, @tagName(model) }) else root;
            try output.report(io, gpa, dir, model, text, &loop, rounds, audit);
        }
    }
}
