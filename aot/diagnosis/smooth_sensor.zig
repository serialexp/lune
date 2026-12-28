const std = @import("std");
const common = @import("common.zig");
pub fn main(init: std.process.Init) !void {
    const n = try common.input(init, 1234200, 1_000_000_000);
    var history: [7]i32 = @splat(0);
    const weights = [_]i32{ -2, 3, 6, 7, 6, 3, -2 };
    var h: usize = 0;
    var residuals: u64 = 0;
    var rejected: u64 = 0;
    for (1..n + 1) |i| {
        const sample: i32 = @intCast(i * 71 % 53 + i / 29 % 117 + 80 * @as(usize, @intFromBool(i % 23 == 0)));
        history[h] = sample;
        var sum: i32 = 0;
        inline for (weights, 0..) |w, t| sum += w * history[(h + 7 - t) % 7];
        const delta = sample - @divFloor(sum, 21);
        rejected += @intFromBool(delta > 55);
        residuals += @intCast(delta * delta);
        h = (h + 1) % 7;
    }
    try common.output(init, residuals, rejected);
}
