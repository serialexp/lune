//! Generate normalized 125-bit powers for the standalone assembly. No std tables.
const std = @import("std");
pub fn main() void {
    var p: u1024 = 1;
    for (0..326) |i| {
        const n: usize = 1024 - @clz(p);
        const scaled: u1024 = if (n < 125) p << @intCast(125 - n) else p >> @intCast(n - 125);
        if (i != 0) emit(scaled);
        p *= 5;
    }
    std.debug.print(".Linv:\n", .{});
    p = 1;
    for (0..292) |_| {
        const n: usize = 1024 - @clz(p);
        emit((@as(u1024, 1) << @intCast(n + 124)) / p + 1);
        p *= 5;
    }
}
fn emit(value: u1024) void {
    std.debug.print("    .quad 0x{x},0x{x}\n", .{ @as(u64, @truncate(value)), @as(u64, @intCast(value >> 64)) });
}
