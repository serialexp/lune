//! Phase 2B call-closure-v1 whole-program transfer.
//! Compiles proven lifetime-based closures, shared/detached capture cells
//! (stack-resident static cells & contiguous unboxed AoS cell slabs), guarded
//! small-set dispatch, register-packed multi-value returns, O(1)-stack direct
//! and mutual tail-call SCCs, and compact bounded non-tail recursion.
//! Never touches non-closure programs (requires `budget.closures > 0`); refuses
//! cleanly (returns null) when outside the proven domain.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const cfg = @import("call_closure_cfg.zig");
const proof = @import("call_closure_proof.zig");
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

pub fn compile(gpa: std.mem.Allocator, p: *const bc.Proto, path: []const u8, options: *Options) !?[]u8 {
    if (options.stress_gc) return null;
    var budget = cfg.Budget{};
    budget.count(p, 0) catch return null;
    if (budget.closures == 0 and !budget.has_dynamic_call) return null;

    var scratch = try Scratch.init(gpa, budget.n);
    defer scratch.deinit();

    var prog = proof.analyze(scratch.fixed.allocator(), p, budget) catch return null;

    var a = x.Assembler.init(gpa);
    defer a.deinit();
    var candidate = options.*;
    @import("call_closure_emit.zig").program(&a, &prog, path, &candidate) catch return null;
    try a.resolve();
    candidate.ops = prog.ops;
    candidate.bodies = prog.bodies;
    candidate.note(.constants);
    if (budget.loops != 0) candidate.note(.induction);
    if (prog.uses_arrays) candidate.note(.allocation);
    options.* = candidate;
    return try a.code.toOwnedSlice(gpa);
}
