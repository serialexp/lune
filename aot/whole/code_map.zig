//! Optional byte ranges for attributing sampled native PCs. Offsets are
//! relative to the ELF entry, not the runtime address or file start.
const std = @import("std");
pub const Part = enum { startup, body, prologue, normalize, dispatch, roots, location, args, checks, call, results, give, faults, shared, maps, messages, traces, data, leaves };
const Range = struct { part: Part, end: usize };
pub const Map = struct {
    arena: ?std.mem.Allocator = null,
    ranges: std.ArrayList(Range) = .empty,
    pub fn end(m: *Map, part: Part, offset: usize) !void {
        const arena = m.arena orelse return;
        const rows = m.ranges.items;
        if (rows.len != 0) {
            const prev = &rows[rows.len - 1];
            if (offset == prev.end) return;
            if (prev.part == part) {
                prev.end = offset;
                return;
            }
        } else if (offset == 0) return;
        try m.ranges.append(arena, .{ .part = part, .end = offset });
    }
    pub fn report(m: Map, io: std.Io) !void {
        var start: usize = 0;
        var buf: [8192]u8 = undefined;
        var used: usize = 0;
        const file = std.Io.File.stdout();
        for (m.ranges.items) |r| {
            if (buf.len - used < 96) {
                try file.writeStreamingAll(io, buf[0..used]);
                used = 0;
            }
            const line = try std.mem.print(buf[used..], "range {d} {d} {s}\n", .{ start, r.end, @tagName(r.part) });
            used += line.len;
            start = r.end;
        }
        try file.writeStreamingAll(io, buf[0..used]);
    }
};
