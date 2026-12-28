//! Development controls are compiler inputs, never executable inputs.
const std = @import("std");
pub const Pass = enum { constants, allocation, induction, flags, narrow, fill, reduce, typed, pack };
pub const Options = struct {
    disabled: ?Pass = null,
    stress_gc: bool = false,
    load_eighths: u8 = 4,
    slab_bytes: i32 = 128 * 1024,
    changed: [std.enums.values(Pass).len]bool = @splat(false),
    pub fn enabled(self: *const Options, p: Pass) bool {
        return self.disabled != p;
    }
    pub fn note(self: *Options, p: Pass) void {
        self.changed[@backingInt(p)] = true;
    }
    pub fn report(self: *const Options, io: std.Io) !void {
        for (std.enums.values(Pass)) |p| {
            var buf: [96]u8 = undefined;
            const line = try std.mem.print(&buf, "pass {s} {d}\n", .{ @tagName(p), @intFromBool(self.changed[@backingInt(p)]) });
            try std.Io.File.stdout().writeStreamingAll(io, line);
        }
    }
};
