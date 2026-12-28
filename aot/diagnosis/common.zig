const std = @import("std");

// Diagnostic contract: the open cases (missing or finite decimal within bounds).
pub fn input(init: std.process.Init, default: usize, max: usize) !usize {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return default;
    const n = @floor(try std.fmt.parseFloat(f64, args[1]));
    if (!(n >= 0 and n <= @as(f64, @floatFromInt(max)))) return error.OutsideDiagnosticRange;
    return @intFromFloat(n);
}
pub fn output(init: std.process.Init, first: u64, second: u64) !void {
    var buf: [64]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&buf, "{d}\t{d}\n", .{ first, second }));
}
