//! Public practice runner. No oracle, hidden inputs, or judge dependencies.
const std = @import("std");
pub const debug = @import("jit_unwind").debug;
extern fn probe() u32;

pub export fn main() callconv(.c) c_int {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return 1;
    const start = now() orelse return 1;
    const result = probe();
    const end = now() orelse return 1;
    var buf: [96]u8 = undefined;
    const line = std.mem.print(&buf, "probe={d} cpu_ns={d}\n", .{ result, end - start }) catch return 1;
    return if (std.c.write(1, line.ptr, line.len) == line.len) 0 else 1;
}

fn now() ?u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return null;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}
