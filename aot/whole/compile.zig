//! Single source entry point. ONE unified AOT compiler pipeline, zero fallback arms.
const std = @import("std");
const Diagnostics = @import("../../src/diag.zig").Diagnostics;
const Heap = @import("../../src/gc.zig").Heap;
const parser = @import("../../src/parser.zig");
const compiler = @import("../../src/compiler.zig");
const Options = @import("passes.zig").Options;
const u_compile = @import("u_compile.zig");

pub const Failure = struct {
    line: u32 = 1,
    operation: []const u8 = "source",
    op_buf: [128]u8 = undefined,

    fn setOp(self: *Failure, line: u32, op: []const u8) void {
        self.line = line;
        const n = @min(op.len, self.op_buf.len);
        @memcpy(self.op_buf[0..n], op[0..n]);
        self.operation = self.op_buf[0..n];
    }

    fn report(self: *Failure, diags: *const Diagnostics) void {
        for (diags.list.items) |d| if (d.severity == .@"error") {
            self.setOp(d.line, @tagName(d.code));
            break;
        };
    }
};

pub fn compile(gpa: std.mem.Allocator, source: [:0]const u8, path: []const u8, options: *Options, failure: *Failure) ![]u8 {
    if (std.mem.findScalar(u8, source, 0) != null) return error.InvalidSource;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    errdefer failure.report(&diags);
    var tree = try parser.parse(gpa, source, &diags);
    defer tree.deinit();
    if (diags.hasErrors()) return error.InvalidSource;
    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    if (diags.hasErrors()) return error.InvalidSource;
    if (options.census) |*c| {
        try c.run(gpa, chunk.proto);
        return gpa.alloc(u8, 0);
    }
    var fail = u_compile.FailureInfo{};
    return u_compile.compile(gpa, chunk.proto, path, options, &fail) catch |err| {
        failure.setOp(fail.line, fail.op);
        return err;
    };
}

pub fn file(io: std.Io, gpa: std.mem.Allocator, path: []const u8, options: *Options) !void {
    if (comptime !@import("../../src/nativegen_mcode.zig").is_x64_linux) return error.UnsupportedTarget;
    const source = try @import("source_file.zig").read(io, gpa, path);
    defer gpa.free(source.allocation);
    var failure = Failure{};
    const code = compile(gpa, source.bytes, path, options, &failure) catch |err| {
        var msg: [4608]u8 = undefined;
        try std.Io.File.stderr().writeStreamingAll(io, try std.mem.print(&msg, "{s}:{d}: {s} ({s})\n", .{ path, failure.line, @errorName(err), failure.operation }));
        return err;
    };
    defer gpa.free(code);
    if (options.census) |c| return c.report(io);
    options.image_bytes = code.len;
    const ext = std.mem.endsWith(u8, path, ".lua") or std.mem.endsWith(u8, path, ".mah");
    const dest = if (ext) path[0 .. path.len - 4] else try std.mem.concat(gpa, u8, &.{ path, ".out" });
    defer if (!ext) gpa.free(dest);
    try @import("elf.zig").publish(io, dest, code);
}
