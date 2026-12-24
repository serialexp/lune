//! Bounded offline bridge to the production parser, not a second grammar.
const std = @import("std");
const parser = @import("src/parser.zig");
const Diagnostics = @import("src/diag.zig").Diagnostics;

pub fn main() !void {
    const gpa = std.heap.c_allocator;
    var buf: [32769]u8 = undefined;
    var used: usize = 0;
    while (used < buf.len) {
        const n = std.c.read(0, buf[used..].ptr, buf.len - used);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        used += @intCast(n);
    }
    if (used == buf.len) return error.SourceTooLarge;
    buf[used] = 0;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try parser.parse(gpa, buf[0..used :0], &diags);
    defer tree.deinit();
    if (diags.hasErrors()) return error.InvalidSource;
    // Enforce the compiler's binding rules and limits even in dead arms.
    var heap = @import("src/gc.zig").Heap.init(gpa);
    defer heap.deinit();
    var chunk = try @import("src/compiler.zig").compile(gpa, &heap, tree.source, tree.root, &diags);
    defer chunk.deinit();
    if (diags.hasErrors()) return error.InvalidSource;
    const data = try std.json.Stringify.valueAlloc(gpa, tree.root, .{});
    defer gpa.free(data);
    var pos: usize = 0;
    while (pos < data.len) {
        const n = std.c.write(1, data[pos..].ptr, data.len - pos);
        if (n <= 0) return error.WriteFailed;
        pos += @intCast(n);
    }
}
