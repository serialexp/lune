const std = @import("std");
const common = @import("common.zig");
pub fn main(init: std.process.Init) !void {
    const n = try common.input(init, 244, 4096);
    const cost = try init.gpa.alloc(u32, n * n);
    defer init.gpa.free(cost);
    var state: u32 = 39;
    for (0..n) |i| for (0..n) |j| {
        state = (state * 89 + 51) % 65521;
        cost[i * n + j] = if (i == j) 0 else if (state % 6 < 2) 1 + state / 6 % 190 else 1000000;
    };
    for (0..n) |k| {
        const via = cost[k * n ..][0..n];
        for (0..n) |i| {
            if (i == k) continue;
            const row = cost[i * n ..][0..n];
            const to_k = row[k];
            for (row, via) |*curr, leg| curr.* = @min(curr.*, to_k + leg);
        }
    }
    var total: u64 = 0;
    var missing: u64 = 0;
    for (cost, 1..) |v, p| {
        if (v == 1000000) missing += 1 else total += v * (1 + p % 7);
    }
    try common.output(init, total, missing);
}
