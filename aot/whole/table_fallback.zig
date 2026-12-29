//! Phase 2C table-fallback-v1 whole-program transfer.
//! Compiles proven lifetime-based generic dynamic Lua tables (100% deterministic
//! lifetimes, ZERO tracing GC):
//! - Stable 64 B TableHeader handles (identity `==`, tables as keys, growth-safe).
//! - Split 9 B/entry dense array part + cap=8 inline hash + 18 B/slot SSE2 SwissTable.
//! - Deterministic lifetimes: loop-local scratch reuse (`table_clear_reuse`),
//!   unique owned children (`HDR_OWNS_CHILDREN` automatic drop), unique variable
//!   replacement (`transfer_drop_dst`), and bulk `arena_destroy` on every exit.
//! - Explicitly refuses cyclic table reference graphs (`error.UnprovedTableLifetime`)
//!   with exact source line rather than falling back to legacy lowering or GC.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const cfg = @import("table_fallback_cfg.zig");
const proof = @import("table_fallback_proof.zig");
const Options = @import("passes.zig").Options;

const Scratch = struct {
    parent: std.mem.Allocator,
    fixed: std.heap.FixedBufferAllocator,

    fn init(parent: std.mem.Allocator, n: usize) !Scratch {
        const len = @min(1024 *| n +| 262144, 64 * 1024 * 1024);
        const ptr = parent.rawAlloc(len, .@"16", @returnAddress()) orelse return error.OutOfMemory;
        return .{ .parent = parent, .fixed = std.heap.FixedBufferAllocator.init(ptr[0..len]) };
    }

    fn deinit(self: Scratch) void {
        self.parent.rawFree(self.fixed.buffer, .@"16", @returnAddress());
    }
};

pub fn compile(gpa: std.mem.Allocator, p: *const bc.Proto, path: []const u8, options: *Options, failure: ?*proof.FailureInfo) !?[]u8 {
    if (options.stress_gc) return null;
    var budget = cfg.Budget{};
    budget.count(p, 0) catch return null;
    if (budget.new_tables == 0 or !budget.needs_dynamic_table) return null;

    var scratch = try Scratch.init(gpa, budget.n);
    defer scratch.deinit();

    var f_info = proof.FailureInfo{};
    var prog = proof.analyze(scratch.fixed.allocator(), p, budget, &f_info) catch |err| switch (err) {
        error.UnprovedTableLifetime => {
            if (failure) |f| f.* = f_info;
            return error.UnprovedTableLifetime;
        },
        error.Outside => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };

    var a = x.Assembler.init(gpa);
    defer a.deinit();
    var candidate = options.*;
    @import("table_fallback_emit.zig").program(&a, scratch.fixed.allocator(), &prog, path, &candidate) catch return null;
    try a.resolve();
    candidate.ops = prog.ops;
    candidate.bodies = prog.bodies;
    candidate.note(.constants);
    if (budget.loops != 0) candidate.note(.induction);
    candidate.note(.allocation);
    options.* = candidate;
    return try a.code.toOwnedSlice(gpa);
}
