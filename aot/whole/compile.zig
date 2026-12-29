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
    if (options.census) |*c| {
        try c.run(gpa, chunk.proto);
        return gpa.alloc(u8, 0);
    }
    if (try @import("cli_startup.zig").compile(gpa, chunk.proto, options)) |code| return code;
    if (options.enabled(.constants)) {
        if (try @import("cli_print.zig").compile(gpa, chunk.proto, options)) |image| return image;
        if (try @import("cli_number.zig").compile(gpa, chunk.proto, path, options)) |image| return image;
        if (try @import("cli_arith.zig").compile(gpa, chunk.proto, path, options)) |image| return image;
        {
            var ccl_fail = @import("cross_call_loop.zig").FailureInfo{};
            const ccl_res = @import("cross_call_loop.zig").compile(gpa, chunk.proto, path, options, &ccl_fail) catch |err| {
                if (err == error.UnprovedTableLifetime) failure.* = .{ .line = ccl_fail.line, .operation = ccl_fail.op };
                return err;
            };
            if (ccl_res) |image| return image;
        }
        if (try @import("record_shape.zig").compilePureRecords(gpa, chunk.proto, path, options)) |image| return image;
        if (try @import("dense_loop.zig").compile(gpa, chunk.proto, path, options)) |image| return image;
        if (try @import("record_shape.zig").compile(gpa, chunk.proto, path, options)) |image| return image;
        if (try @import("call_closure.zig").compile(gpa, chunk.proto, path, options)) |image| return image;
        {
            var tf_fail = @import("table_fallback_proof.zig").FailureInfo{};
            const tf_res = @import("table_fallback.zig").compile(gpa, chunk.proto, path, options, &tf_fail) catch |err| {
                if (err == error.UnprovedTableLifetime) failure.* = .{ .line = tf_fail.line, .operation = tf_fail.op };
                return err;
            };
            if (tf_res) |image| return image;
        }
    }
    var out = Output{ .gpa = gpa };
    defer out.deinit();
    const lowering = @import("lower.zig");
    var at = lowering.Location{ .proto = chunk.proto };
    const evaluated = if (options.enabled(.constants)) lowering.lower(&out, chunk.proto, &at) else error.UnsupportedOperation;
    evaluated catch |err| {
        failure.* = .{ .line = at.proto.spans[at.pc].line, .operation = @tagName(at.proto.code[at.pc].op) };
        if (err != error.UnsupportedOperation and err != error.ProofBudget) return err;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var builder = @import("lift.zig").Builder{ .graph = .{ .arena = arena.allocator(), .options = options }, .at = &at };
        builder.build(chunk.proto) catch |why| {
            if (options.enabled(.constants)) {
                var ccl_fail = @import("cross_call_loop.zig").FailureInfo{};
                const ccl_res = @import("cross_call_loop.zig").compileFallback(gpa, chunk.proto, path, options, &ccl_fail) catch |ccl_err| {
                    if (ccl_err == error.UnprovedTableLifetime) failure.* = .{ .line = ccl_fail.line, .operation = ccl_fail.op };
                    return ccl_err;
                };
                if (ccl_res) |image| return image;
            }
            failure.* = .{ .line = at.proto.spans[at.pc].line, .operation = @tagName(at.proto.code[at.pc].op) };
            return why;
        };
        @import("extent.zig").plan(&builder.graph) catch |why| {
            if (options.enabled(.constants)) {
                var ccl_fail = @import("cross_call_loop.zig").FailureInfo{};
                const ccl_res = @import("cross_call_loop.zig").compileFallback(gpa, chunk.proto, path, options, &ccl_fail) catch |ccl_err| {
                    if (ccl_err == error.UnprovedTableLifetime) failure.* = .{ .line = ccl_fail.line, .operation = ccl_fail.op };
                    return ccl_err;
                };
                if (ccl_res) |image| return image;
            }
            failure.* = .{ .line = builder.graph.proof_line, .operation = "storage proof" };
            return why;
        };
        options.bodies = @max(1, builder.graph.bodies.len);
        options.ops = if (builder.graph.bodies.len == 0) builder.graph.ops.items.len else 0;
        for (builder.graph.bodies) |body| options.ops += body.graph.ops.items.len;
        try @import("roots.zig").trimArguments(&builder.graph);
        try @import("summaries.zig").solve(builder.graph.bodies);
        try @import("facts.zig").analyze(&builder.graph);
        try @import("registers.zig").select(&builder.graph);
        for (builder.graph.bodies) |body| if (body.graph.body != 0) {
            try @import("roots.zig").trimArguments(body.graph);
            try @import("extent.zig").plan(body.graph);
            try @import("facts.zig").analyze(body.graph);
        };
        try @import("order_flow.zig").plan(&builder.graph);
        failure.operation = "native emission";
        return @import("emit.zig").emit(gpa, &builder.graph, path);
    };
    options.note(.constants);
    return out.emit(path, options);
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
