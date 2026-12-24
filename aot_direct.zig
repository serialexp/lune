//! Bounded offline plan protocol. No input bytes are ever executed as code.
pub const debug = @import("jit_unwind").debug;
const std = @import("std");
const native = @import("aot/packed_native.zig");
const enc = @import("aot/machine_x64.zig");

fn read(buf: []u8) !void {
    var pos: usize = 0;
    while (pos < buf.len) {
        const n = std.c.read(0, buf[pos..].ptr, buf.len - pos);
        if (n <= 0) return error.ShortRequest;
        pos += @intCast(n);
    }
}
fn write(buf: []const u8) !void {
    var pos: usize = 0;
    while (pos < buf.len) {
        const n = std.c.write(1, buf[pos..].ptr, buf.len - pos);
        if (n <= 0) return error.WriteFailed;
        pos += @intCast(n);
    }
}

fn parse(b: [11]u8) !native.Plan {
    if (b[5] > 7 or b[6] > 2) return error.InvalidPlan;
    return .{ .count = b[0], .first = b[1], .last = b[2], .patch = b[3], .checksum = b[4], .rebuild = b[5] & 1 != 0, .mask = b[5] & 2 != 0, .clean = b[5] & 4 != 0, .reduction = @fromBackingInt(@intCast(b[6])), .modulus = std.mem.readInt(u32, b[7..11], .little) };
}

// RUN1 accepts one checked plan, followed by the private loop's initial state.
// Echo the generated image so the selector can verify its identity.
fn run(plan: native.Plan, kernel: native.Kernel) !void {
    var state: [12]u8 = undefined;
    try read(&state);
    var left = std.mem.readInt(u32, state[0..4], .little);
    var sum = std.mem.readInt(u64, state[4..12], .little);
    var wire: [66]u8 = undefined;
    var values: [16]u32 = undefined;
    var out: [66]u8 = undefined;
    try read(wire[0 .. 2 + 4 * plan.count]);
    if (left == 0 or sum >= plan.modulus or wire[0] != 0 or wire[1] != plan.count) return error.InvalidState;
    const entry = kernel.entry();
    while (left != 0) : (left -= 1) {
        if (entry(&wire, &values, &out, left, &sum) != 1) return error.UnexpectedExit;
    }
    std.mem.writeInt(u64, state[0..8], sum, .little);
    try write(state[0..8]);
    try write(kernel.page.code);
}

pub fn main() !void {
    var header: [5]u8 = undefined;
    try read(&header);
    if (std.mem.eql(u8, &header, "RUN1\x01")) {
        var b: [11]u8 = undefined;
        try read(&b);
        const plan = try parse(b);
        var kernel = try native.build(std.heap.c_allocator, plan);
        defer kernel.deinit();
        return run(plan, kernel);
    }
    if (!std.mem.eql(u8, header[0..4], "AOT1") or header[4] == 0 or header[4] > 64) return error.InvalidRequest;
    for (0..header[4]) |_| {
        var b: [11]u8 = undefined;
        try read(&b);
        const plan = try parse(b);
        var kernel = try native.build(std.heap.c_allocator, plan);
        defer kernel.deinit();
        try native.verify(kernel, plan);
        var result: [6]u8 = undefined;
        std.mem.writeInt(u16, result[0..2], enc.start, .little);
        std.mem.writeInt(u16, result[2..4], @intCast(kernel.end), .little);
        std.mem.writeInt(u16, result[4..6], @intCast(kernel.page.code.len), .little);
        try write(&result);
        try write(kernel.page.code);
    }
}
