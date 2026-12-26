//! Same indirect ABI and output store for the independent witness and AOT.
//! The reference ignores the extra SysV register argument. No entrant object.
const std = @import("std");
pub const debug = @import("jit_unwind").debug;
const fold = @import("aot/ring.zig");
const native = @import("aot/ring_native.zig");
const Fallback = *const anyopaque;
extern fn matchedRing(n: u32, t: u32, _: Fallback) u32;
const Entry = *const fn (u32, u32, Fallback) callconv(.c) u32;
extern fn ring(n: u32, t: u32) u32;
const Input = struct { n: u32, t: u32 };

fn clock() !u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return error.Clock;
    return @intCast(ts.sec * 1_000_000_000 + ts.nsec);
}

noinline fn invoke(entry: Entry, inputs: []const Input, out: [*]volatile u32) void {
    for (inputs, 0..) |v, i| out[i] = entry(v.n, v.t, @ptrCast(&fold.fallback));
}

fn measure(entry: Entry, inputs: []const Input, expected: []const u32) !u64 {
    var out: [512]u32 = undefined;
    const start = try clock();
    invoke(entry, inputs, &out);
    const elapsed = try clock() - start;
    for (expected, 0..) |v, i| if (out[i] != v) return error.Mismatch;
    return elapsed;
}

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    const s = try @import("aot/source_ring.zig").derive(gpa, @embedFile("bench/loop_ring.lua"));
    const plan = try fold.prepare(s);
    var kernel = try native.build(gpa, &plan, {});
    defer kernel.deinit();
    const entries = [_]Entry{ &matchedRing, kernel.page.entry(fn (u32, u32, Fallback) callconv(.c) u32) };
    var data: [512]Input = undefined;
    var results: [512]u32 = undefined;
    for ([_]u32{ 64, 16, 4096 }, 0..) |t, group| {
        const size: usize = if (group == 0) 256 else 512;
        const center: u32 = if (group == 0) 20000 else if (group == 1) 80000 else 900000;
        const spread = center / 10;
        var state: u32 = 0x78abdef9;
        for (data[0..size], results[0..size], 0..) |*v, *want, i| {
            state = state *% 1664525 +% 1013904223;
            v.* = .{ .t = t, .n = if (i == 0) center else center - spread + state % (2 * spread + 1) };
            want.* = ring(v.n, v.t);
        }
        for (entries) |entry| _ = try measure(entry, data[0..size], results[0..size]);
        for (0..16) |pair| {
            var times: [2][13]u64 = undefined;
            for (0..2) |arm| {
                const k = arm ^ (pair & 1);
                for (&times[k]) |*sample| sample.* = try measure(entries[k], data[0..size], results[0..size]);
            }
            for (times[0], times[1]) |a, b| std.debug.print("{d} {d} {d} {d} {d}\n", .{ t, size, pair, a, b });
        }
    }
}
