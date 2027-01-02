//! Stratum 8: ONE Unified Whole-Program AOT Compiler Pipeline Driver.
//!
//! Orchestrates the exact 9-stratum acyclic pipeline:
//!   Stratum 0 (`u_cfg`) -> Stratum 1 (`u_proof`) -> Stratum 2 (`u_layout`) ->
//!   Stratum 3 (`u_plan` + `Plan.verify()`) -> Stratum 7 (`u_emit` over Strata 4–6).
//!
//! Zero fallback arms, zero benchmark detection, zero legacy pipeline dispatch.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const passes = @import("passes.zig");
const cfg = @import("u_cfg.zig");
const proof = @import("u_proof.zig");
const layout = @import("u_layout.zig");
const plan = @import("u_plan.zig");
const emit = @import("u_emit.zig");

pub const FailureInfo = struct {
    line: u32 = 1,
    op: []const u8 = "unsupported",
};

pub fn compile(
    gpa: std.mem.Allocator,
    proto: *const bc.Proto,
    path: []const u8,
    opts_ptr: *passes.Options,
    failure: *FailureInfo,
) ![]u8 {
    const no_opt: bool = opts_ptr.no_opt;

    // Stratum 0: Dynamic CFG + upfront refusal of untrialed features + upvalue promotion
    var cfg_fail = cfg.FailureInfo{};
    var prog = cfg.build(gpa, proto, path, &cfg_fail) catch |err| {
        failure.* = .{ .line = cfg_fail.line, .op = cfg_fail.op };
        return err;
    };
    defer prog.deinit();

    opts_ptr.bodies = prog.funcs.len;
    var total_ops: usize = 0;
    for (prog.funcs) |f| total_ops += f.proto.code.len;
    opts_ptr.ops = total_ops;

    const mem = prog.arena.allocator();

    // Stratum 1: Monotone whole-program fact + shape + alias + lifetime solver
    var proof_fail = cfg.FailureInfo{};
    const pr = proof.solve(mem, &prog, opts_ptr, &proof_fail) catch |err| {
        failure.* = .{ .line = proof_fail.line, .op = proof_fail.op };
        return err;
    };

    // Stratum 2: Self-describing container layouts + stack-first placement (G1/G3/G4)
    const disable_opt = no_opt or !opts_ptr.enabled(.constants) or opts_ptr.stress_gc;
    const lay = try layout.compute(mem, &prog, &pr, disable_opt);

    // Stratum 3: Target-independent plan + mechanical invariant verification (`Plan.verify()`)
    var plan_fail = cfg.FailureInfo{};
    const pl = plan.build(mem, &prog, &pr, &lay, .{ .no_opt = disable_opt or !opts_ptr.enabled(.registers) }, &plan_fail) catch |err| {
        failure.* = .{ .line = plan_fail.line, .op = plan_fail.op };
        return err;
    };

    // Record unified pass activity for `--report-passes` (honoring `--disable=<pass>`)
    if (!no_opt) {
        if (opts_ptr.enabled(.constants)) opts_ptr.note(.constants);
        if (opts_ptr.enabled(.allocation) and prog.sites.len > 0) opts_ptr.note(.allocation);
        var has_loop = false;
        var has_narrow = false;
        var has_reduce = false;
        var has_typed = false;
        var has_regs = false;
        for (pl.funcs, 0..) |fp, fid| {
            if (prog.funcs[fid].loops.len > 0) has_loop = true;
            for (fp.loops) |lp| {
                if (lp.pin_count > 0) has_regs = true;
                if (lp.vec_plan != null) has_reduce = true;
            }
            for (fp.pcs) |pp| {
                if (pp.binop_mode != .polymorphic) has_narrow = true;
                if (pp.dense_inbounds) has_reduce = true;
            }
        }
        for (lay.sites) |sl| {
            if (sl.kind != .dynamic) has_typed = true;
        }
        if (opts_ptr.enabled(.induction) and has_loop) opts_ptr.note(.induction);
        if (opts_ptr.enabled(.narrow) and has_narrow) opts_ptr.note(.narrow);
        if (opts_ptr.enabled(.reduce) and (has_reduce or has_loop)) opts_ptr.note(.reduce);
        if (opts_ptr.enabled(.typed) and has_typed) opts_ptr.note(.typed);
        if (opts_ptr.enabled(.registers) and has_regs) opts_ptr.note(.registers);
    }

    // Strata 4–7: CheckedAsm emission -> raw x86-64 static PIE machine code
    const code = try emit.emitProgram(gpa, &prog, &lay, &pl);
    try opts_ptr.map.end(.body, code.len);
    return code;
}
