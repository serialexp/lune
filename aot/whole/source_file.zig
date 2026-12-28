//! The file size is a capacity hint, not a promise. Read through EOF even
//! on growth; a short read after truncation defines the actual source.
const std = @import("std");
const cap = 1024 * 1024;
const Source = struct { allocation: []u8, bytes: [:0]const u8 };

pub fn read(io: std.Io, gpa: std.mem.Allocator, path: []const u8) !Source {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const hint = file.length(io) catch 0;
    var reader = file.reader(io, &.{});
    return consume(gpa, &reader.interface, hint, cap) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => return err,
    };
}

fn consume(gpa: std.mem.Allocator, r: *std.Io.Reader, hint: u64, limit: usize) !Source {
    // One extra byte distinguishes a complete file at the limit from a prefix.
    var buf = try gpa.alloc(u8, @as(usize, @intCast(@min(limit, hint))) + 1);
    errdefer gpa.free(buf);
    var n: usize = 0;
    while (true) {
        n += try r.readSliceShort(buf[n..]);
        if (n < buf.len) {
            buf[n] = 0;
            return .{ .allocation = buf, .bytes = buf[0..n :0] };
        }
        if (n > limit) return error.SourceTooLarge;
        buf = try gpa.realloc(buf, @min(limit + 1, @max(4096, n * 2)));
    }
}

test "aot.source reads past a stale size hint and terminates only the bytes read" {
    const gpa = std.testing.allocator;
    for ([_]u64{ 0, 2, 5, 5000 }) |hint| {
        for ([_][]const u8{ "", "abc", "ab\x00cd" }) |bytes| {
            var r = std.Io.Reader.fixed(bytes);
            const source = try consume(gpa, &r, hint, 5);
            defer gpa.free(source.allocation);
            try std.testing.expectEqualStrings(bytes, source.bytes);
            try std.testing.expectEqual(0, source.bytes[source.bytes.len]);
        }
        var over = std.Io.Reader.fixed("abcdef");
        try std.testing.expectError(error.SourceTooLarge, consume(gpa, &over, hint, 5));
    }
}
