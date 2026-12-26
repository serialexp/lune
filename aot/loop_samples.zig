//! Cold observations for the two counted-loop paths. Keep diagnostic I/O
//! and result checking outside the timed stages, like grid1 and ring2.
const std = @import("std");
const Tracking = @import("../src/mem.zig").TrackingAllocator;
const compiler = @import("compiler.zig");

pub fn roundTrip(io: std.Io, gpa: std.mem.Allocator, text: [:0]const u8, rounds: u32, path: []const u8, model: @import("score.zig").Model, comptime now: fn () u64) !void {
    var tracker = Tracking.init(gpa);
    defer tracker.assertNoLeaks();
    const Stages = struct {
        derived: u64 = undefined,
        ranked: u64 = undefined,

        pub fn mark(self: *@This(), stage: enum { derive, rank }) void {
            switch (stage) {
                .derive => self.derived = now(),
                .rank => self.ranked = now(),
            }
        }
    };
    var stages: Stages = .{};
    const start = now();
    var exe = try compiler.compileObserved(tracker.allocator(), text, .{ .model = model }, &stages);
    defer exe.deinit();
    const mapped = now();
    const result = try exe.run(rounds);
    const end = now();
    const ranking = &exe.ranking;
    const derived = stages.derived;
    const ranked = stages.ranked;
    const code = exe.kernel.page.code;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = code, .flags = .{ .exclusive = true } });
    var buf: [384]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "packed1 {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {s}\n", .{
        result,            ranking.len,         code.len,         tracker.stats.alloc_count, tracker.stats.peak_bytes,
        mapped - start,    derived - start,     ranked - derived, mapped - ranked,           end - mapped,
        ranking.shortlist, ranking.at(0).key(),
    }));
}

pub fn scalar(io: std.Io, gpa: std.mem.Allocator, text: [:0]const u8, trips: u32, comptime now: fn () u64) !void {
    var tracker = Tracking.init(gpa);
    defer tracker.assertNoLeaks();
    const start = now();
    const loop = try @import("source_affine.zig").derive(tracker.allocator(), text);
    const derived = now();
    const result = loop.run(trips);
    const end = now();
    var buf: [256]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "affine1 {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        result,       loop.steps,           tracker.stats.alloc_count, tracker.stats.peak_bytes, derived - start, end - derived,
        loop.initial, loop.transform.scale, loop.transform.bias,       loop.modulus,
    }));
}
