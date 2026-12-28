//! Joint dense-loop / dense-alloc transfer. Never publish a partly solved plan.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const cfg = @import("dense_loop_cfg.zig");
const proof = @import("dense_loop_proof.zig");
const x = @import("../../src/x64.zig");
const Options = @import("passes.zig").Options;
// The parent owns one raw region, not a second slice of live bytes.
// FixedBufferAllocator initializes each typed request; avoid touching the
// whole optional budget (including unused pages) at acquisition and release.
const Scratch = struct {
    parent: std.mem.Allocator,
    fixed: std.heap.FixedBufferAllocator,
    fn init(parent: std.mem.Allocator, n: usize) !Scratch {
        const len = @min(512 *| n +| 65536, 64 * 1024 * 1024);
        const ptr = parent.rawAlloc(len, .@"16", @returnAddress()) orelse return error.OutOfMemory;
        return .{ .parent = parent, .fixed = std.heap.FixedBufferAllocator.init(ptr[0..len]) };
    }
    fn deinit(self: Scratch) void {
        self.parent.rawFree(self.fixed.buffer, .@"16", @returnAddress());
    }
};
pub fn compile(gpa: std.mem.Allocator, p: *const bc.Proto, path: []const u8, options: *Options) !?[]u8 {
    var budget = cfg.Budget{};
    budget.count(p, 0) catch return null;
    if (budget.loops == 0) return null;
    var scratch = try Scratch.init(gpa, budget.n);
    defer scratch.deinit();
    var ctx = proof.Context{ .mem = scratch.fixed.allocator(), .budget = budget };
    const plan = proof.Plan.build(&ctx, p, true) catch return null;
    plan.solve(&ctx, true) catch return null;
    if (ctx.loops == 0) return null;
    var a = x.Assembler.init(gpa);
    defer a.deinit();
    var candidate = options.*;
    @import("dense_loop_emit.zig").program(&a, &ctx, plan, path, &candidate) catch return null;
    try a.resolve();
    candidate.ops = ctx.ops;
    candidate.bodies = ctx.bodies;
    candidate.note(.constants);
    candidate.note(.induction);
    if (ctx.count != 0) candidate.note(.allocation);
    options.* = candidate;
    return try a.code.toOwnedSlice(gpa);
}
