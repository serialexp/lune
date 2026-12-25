//! Offline driver. Only this layer reads source and writes diagnostic reports.
pub const debug = @import("jit_unwind").debug;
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

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    defer args.deinit();
    _ = args.next();
    const action = args.next() orelse return error.ExpectedAction;
    const audit = eql(u8, action, "audit");
    const bench = eql(u8, action, "bench");
    const run = eql(u8, action, "run");
    if (!audit and !bench and !run and !eql(u8, action, "source")) return error.ExpectedAction;
    const wanted = args.next() orelse return error.ExpectedModel;
    const both = eql(u8, wanted, "both");
    if (!both and !eql(u8, wanted, "count") and !eql(u8, wanted, "dependency")) return error.ExpectedModel;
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
    const rounds = if (bench or audit) 1 else try std.fmt.parseInt(u32, args.next() orelse return error.ExpectedRounds, 10);
    if (rounds == 0) return error.InvalidCountdown;
    const root = if (bench or run) "" else args.next() orelse return error.ExpectedOutput;
    if (args.next() != null) return error.ExtraArgument;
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
