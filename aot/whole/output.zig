//! Ordered output effects. Local copies of immutable values never materialize.
//! Adjacent known bytes share one write; argv remains a run-time input.
const std = @import("std");
const ir = @import("ir.zig");
const Piece = union(enum) { bytes: struct { start: usize, len: usize }, argument: u16, boundary: u32 };
const limit = 1024 * 1024;

pub const Output = struct {
    gpa: std.mem.Allocator,
    data: std.ArrayList(u8) = .empty,
    pieces: std.ArrayList(Piece) = .empty,

    pub fn deinit(self: *Output) void {
        self.data.deinit(self.gpa);
        self.pieces.deinit(self.gpa);
    }

    pub fn literal(self: *Output, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const start = self.data.items.len;
        if (bytes.len > limit - start) return error.OutputBudget;
        try self.data.appendSlice(self.gpa, bytes);
        if (self.pieces.items.len != 0) {
            const last = &self.pieces.items[self.pieces.items.len - 1];
            if (last.* == .bytes) {
                last.bytes.len += bytes.len;
                return;
            }
        }
        try self.pieces.append(self.gpa, .{ .bytes = .{ .start = start, .len = bytes.len } });
    }

    pub fn argument(self: *Output, index: u16) !void {
        if (self.pieces.items.len >= 4096) return error.OutputBudget;
        try self.pieces.append(self.gpa, .{ .argument = index });
    }

    pub fn boundary(self: *Output, line: u32) !void {
        try self.pieces.append(self.gpa, .{ .boundary = line });
    }

    pub fn emit(self: *const Output, path: []const u8, options: *@import("passes.zig").Options) ![]u8 {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var graph = ir.Graph{ .arena = arena.allocator(), .options = options };
        var first: usize = 0;
        for (self.pieces.items) |piece| switch (piece) {
            .bytes => |b| try graph.add(.{ .text = self.data.items[b.start..][0..b.len] }),
            .argument => |i| try graph.add(.{ .argument = i }),
            .boundary => |line| {
                const i = try graph.reserve(1);
                graph.blocks.items[i] = .{ .first = first, .end = graph.ops.items.len, .line = line, .term = .{ .jump = i + 1 } };
                first = graph.ops.items.len;
            },
        };
        const i = try graph.reserve(1);
        graph.blocks.items[i].term = .exit;
        return @import("emit.zig").emit(self.gpa, &graph, path);
    }
};
