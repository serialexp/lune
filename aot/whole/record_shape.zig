//! Phase 2A record-shape-v1 whole-program transfer.
//! Compiles proven closed-shape records, retained record arrays (AoS / hot-cold
//! split + packed ctrl bits), short-lived scalar-replaced record churn, single
//! and shallow nested records, and pure/mutating non-recursive local helpers.
//! Never publishes a partially solved plan; refuses cleanly (returns null) when
//! outside the proven closed-shape domain.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const cfg = @import("record_shape_cfg.zig");
const proof = @import("record_shape_proof.zig");
const Options = @import("passes.zig").Options;

const Scratch = struct {
    parent: std.mem.Allocator,
    fixed: std.heap.FixedBufferAllocator,

    fn init(parent: std.mem.Allocator, n: usize) !Scratch {
        const len = @min(768 *| n +| 131072, 64 * 1024 * 1024);
        const ptr = parent.rawAlloc(len, .@"16", @returnAddress()) orelse return error.OutOfMemory;
        return .{ .parent = parent, .fixed = std.heap.FixedBufferAllocator.init(ptr[0..len]) };
    }

    fn deinit(self: Scratch) void {
        self.parent.rawFree(self.fixed.buffer, .@"16", @returnAddress());
    }
};

pub fn compile(gpa: std.mem.Allocator, p: *const bc.Proto, path: []const u8, options: *Options) !?[]u8 {
    return compileMode(gpa, p, path, options, false);
}

pub fn compilePureRecords(gpa: std.mem.Allocator, p: *const bc.Proto, path: []const u8, options: *Options) !?[]u8 {
    return compileMode(gpa, p, path, options, true);
}

fn compileMode(gpa: std.mem.Allocator, p: *const bc.Proto, path: []const u8, options: *Options, pure_only: bool) !?[]u8 {
    var budget = cfg.Budget{};
    budget.count(p, 0) catch return null;
    if (budget.tables == 0 or budget.record_ops == 0) return null;

    var scratch = try Scratch.init(gpa, budget.n);
    defer scratch.deinit();

    var ctx = proof.Context{ .mem = scratch.fixed.allocator(), .budget = budget };
    const plan = proof.Plan.build(&ctx, p, true) catch return null;
    plan.solve(&ctx, true) catch return null;
    plan.finalize(&ctx) catch return null;
    if (pure_only) {
        if (!ctx.has_records) return null;
        for (ctx.sites[0..ctx.site_count]) |s| {
            if (s.kind == .prim_array) return null;
        }
    }

    var a = x.Assembler.init(gpa);
    defer a.deinit();
    var candidate = options.*;
    @import("record_shape_emit.zig").program(&a, &ctx, plan, path, &candidate) catch return null;
    try a.resolve();
    candidate.ops = ctx.ops;
    candidate.bodies = ctx.bodies;
    candidate.note(.constants);
    if (ctx.loops != 0) candidate.note(.induction);
    candidate.note(.allocation);
    options.* = candidate;
    return try a.code.toOwnedSlice(gpa);
}
