//! Single source entry point. No choice of benchmark, kernel, model or input.
const std = @import("std");
const Diagnostics = @import("../../src/diag.zig").Diagnostics;
const Heap = @import("../../src/gc.zig").Heap;
const parser = @import("../../src/parser.zig");
const compiler = @import("../../src/compiler.zig");
const Options = @import("passes.zig").Options;
const Output = @import("output.zig").Output;

pub const Failure = struct {
    line: u32 = 1,
    operation: []const u8 = "source",

    fn report(self: *Failure, diags: *const Diagnostics) void {
        for (diags.list.items) |d| if (d.severity == .@"error") {
            self.* = .{ .line = d.line, .operation = @tagName(d.code) };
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
    var out = Output{ .gpa = gpa };
    defer out.deinit();
    const lowering = @import("lower.zig");
    var at = lowering.Location{ .proto = chunk.proto };
    const evaluated = if (options.enabled(.constants)) lowering.lower(&out, chunk.proto, &at) else error.UnsupportedOperation;
    evaluated catch |err| {
        failure.* = .{ .line = at.proto.spans[at.pc].line, .operation = @tagName(at.proto.code[at.pc].op) };
        if (err != error.UnsupportedOperation) return err;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var builder = @import("lift.zig").Builder{ .graph = .{ .arena = arena.allocator(), .options = options }, .at = &at };
        builder.build(chunk.proto) catch |why| {
            failure.* = .{ .line = at.proto.spans[at.pc].line, .operation = @tagName(at.proto.code[at.pc].op) };
            return why;
        };
        @import("extent.zig").plan(&builder.graph) catch |why| {
            failure.* = .{ .line = builder.graph.proof_line, .operation = "storage proof" };
            return why;
        };
        try @import("identity.zig").check(&builder.graph);
        try @import("facts.zig").analyze(&builder.graph);
        failure.operation = "native emission";
        return @import("emit.zig").emit(gpa, &builder.graph, path);
    };
    options.note(.constants);
    return out.emit(path, options);
}

pub fn file(io: std.Io, gpa: std.mem.Allocator, path: []const u8, options: *Options) !void {
    if (comptime !@import("../../src/nativegen_mcode.zig").is_x64_linux) return error.UnsupportedTarget;
    var buf: [32769]u8 = undefined;
    const data = try std.Io.Dir.cwd().readFile(io, path, &buf);
    if (data.len == buf.len) return error.SourceTooLarge;
    buf[data.len] = 0;
    var failure = Failure{};
    const code = compile(gpa, buf[0..data.len :0], path, options, &failure) catch |err| {
        var msg: [4608]u8 = undefined;
        try std.Io.File.stderr().writeStreamingAll(io, try std.mem.print(&msg, "{s}:{d}: {s} ({s})\n", .{ path, failure.line, @errorName(err), failure.operation }));
        return err;
    };
    defer gpa.free(code);
    const ext = std.mem.endsWith(u8, path, ".lua") or std.mem.endsWith(u8, path, ".mah");
    const dest = if (ext) path[0 .. path.len - 4] else try std.mem.concat(gpa, u8, &.{ path, ".out" });
    defer if (!ext) gpa.free(dest);
    try @import("elf.zig").publish(io, dest, code);
}
