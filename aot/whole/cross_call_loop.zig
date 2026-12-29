//! Phase 3 (`cross-call-loop-v1`) whole-program transfer.
//!
//! Combines the 6 admitted general rules from Gate 4 (`decision.md`, commit `46ff9317`):
//! - G1: Alias-guarded 4-wide AVX2 integer loops (narrow `vpmuldq` / 64-bit `3x vpmuludq`,
//!       wrapping reductions, exact scalar tails, forward-overlap fallback).
//! - G2a/G2b: Exact Lua signed 64-bit floor-div/mod (`//`, `%`, incl. `INT64_MIN // -1`):
//!       4-wide AVX2 reciprocal (`G2a`), hoisted scalar `mulq` reciprocal + 1-entry
//!       stateful divisor cache + fast `i32`/`i64` scalar fallback (`G2b`).
//! - G3: Strict non-FMA AVX2 `f64` vectorization (`vmulpd`/`vaddpd`/`vsubpd`/`vdivpd`,
//!       ordered quiet `vcmppd` + `vblendvpd` preserving `-0.0` & NaN payloads) +
//!       strictly ordered left-to-right `vaddsd` fold (zero FMA, zero FP reassociation).
//! - G4: Interprocedural effect/alias closure: pure helper inlining into AVX2 loops,
//!       selective call inlining with exact `InlineFrame` tracebacks, cross-call read-only
//!       record field & dense array hoisting, and callee-saved register pinning (`rbx`,
//!       `r13`, `r14`, `r15`) across non-IO out-of-line calls.
//! - G5: Guarded branch dispatch for small closed-set (`<= 8`) callees/tags (never eager
//!       all-arm `cmov`), reserving `cmov` strictly for cheap side-effect-free leaf min/max.
//! - G6: Strict effect barriers, live reload across mutations, `vzeroupper`, 16B stack
//!       alignment, exact nested tracebacks & pre-fault side effects, and 100% deterministic
//!       lifetime cleanup (`arena_destroy` on every exit; ZERO tracing GC).
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const cfg = @import("cross_call_loop_cfg.zig");
const ef = @import("cross_call_loop_effects.zig");
const pl = @import("cross_call_loop_plan.zig");
const emit = @import("cross_call_loop_emit.zig");
const Options = @import("passes.zig").Options;

pub const FailureInfo = ef.FailureInfo;

const Scratch = struct {
    parent: std.mem.Allocator,
    fixed: std.heap.FixedBufferAllocator,

    fn init(parent: std.mem.Allocator, n: usize) !Scratch {
        const len = @min(1536 *| n +| 393216, 64 * 1024 * 1024);
        const ptr = parent.rawAlloc(len, .@"16", @returnAddress()) orelse return error.OutOfMemory;
        return .{ .parent = parent, .fixed = std.heap.FixedBufferAllocator.init(ptr[0..len]) };
    }

    fn deinit(self: Scratch) void {
        self.parent.rawFree(self.fixed.buffer, .@"16", @returnAddress());
    }
};

fn hasPhase3Win(prog: *const ef.Program, plans: *const pl.PlanSet) bool {
    if (prog.max_fields_seen > 16) return true;
    if (prog.has_nested_index_fault) return true;
    for (plans.vec_plans) |vp| {
        if (vp.read_count >= 2 or
            (vp.read_count >= 1 and (vp.store_count > 0 or vp.has_narrow_mul or vp.node_count >= 4)) or
            (vp.has_int_div and (vp.read_count >= 1 or vp.has_var_div)) or
            vp.has_fp or vp.inlined_calls > 0)
        {
            return true;
        }
    }
    var has_nested_tables = false;
    for (prog.sites) |s| {
        if (s.owns_children or (s.stored_into_parent and (s.loop_id != null or s.escaped_ret))) {
            has_nested_tables = true;
            break;
        }
    }
    if (has_nested_tables) return false;
    for (plans.scalar_plans) |sp| {
        if (!prog.uses_dynamic_table and !prog.has_loop_capturing_closure) {
            for (sp.hoisted_divs[0..sp.hoisted_div_count]) |hd| {
                if (!hd.is_const) return true;
            }
            if (sp.has_neg_const_div or sp.const_div_count >= 2) return true;
            if (sp.const_div_count >= 1 and (sp.has_branch or sp.has_call)) return true;
            if (sp.has_leaf_cmov) return true;
            if (sp.has_fp_loop and (sp.hoisted_arr_count > 0 or sp.fp_pinned_count > 0 or (sp.has_call and !sp.has_small_set_dispatch))) return true;
        }
        if (!prog.has_loop_capturing_closure and !sp.has_small_set_dispatch) {
            if (sp.has_call and (sp.hoisted_field_count > 0 or sp.hoisted_arr_count > 0 or sp.pinned_count > 0)) return true;
        }
    }
    return false;
}

/// Primary Phase 3 entry point: runs before `dense_loop`/`record_shape`/`call_closure`/
/// `table_fallback`, claiming ONLY programs where Phase 3 proves a concrete G1–G5 win
/// (AVX2 vectorized loop, hoisted `mulq` / 1-entry stateful divisor cache, or cross-call
/// read-only field/array hoisting), leaving pure Phase 1–2 programs untouched on their
/// sealed compilers.
pub fn compile(
    gpa: std.mem.Allocator,
    p: *const bc.Proto,
    path: []const u8,
    options: *Options,
    failure: ?*FailureInfo,
) !?[]u8 {
    return compileMode(gpa, p, path, options, failure, true);
}

/// Fallback Phase 3 entry point: runs after `table_fallback` to catch composed whole
/// programs that exceed narrower Phase 1–2 gates (e.g. mixed closures + >16-field records
/// + dynamic tables) and to surface `error.UnprovedTableLifetime` deterministically.
pub fn compileFallback(
    gpa: std.mem.Allocator,
    p: *const bc.Proto,
    path: []const u8,
    options: *Options,
    failure: ?*FailureInfo,
) !?[]u8 {
    return compileMode(gpa, p, path, options, failure, false);
}

fn compileMode(
    gpa: std.mem.Allocator,
    p: *const bc.Proto,
    path: []const u8,
    options: *Options,
    failure: ?*FailureInfo,
    require_win: bool,
) !?[]u8 {
    if (options.stress_gc) return null;
    var budget = cfg.Budget{};
    budget.count(p, 0) catch return null;
    if (require_win and !budget.mayBenefit()) return null;
    if (!require_win and budget.new_tables == 0 and budget.closures == 0) return null;

    var scratch = try Scratch.init(gpa, budget.n);
    defer scratch.deinit();

    var f_info = FailureInfo{};
    var prog = ef.analyze(scratch.fixed.allocator(), p, budget, &f_info) catch |err| switch (err) {
        error.UnprovedTableLifetime => {
            if (failure) |f| f.* = f_info;
            return error.UnprovedTableLifetime;
        },
        error.Outside, error.ProofBudget => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };

    const plans = pl.buildPlans(scratch.fixed.allocator(), &prog) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (require_win and !hasPhase3Win(&prog, &plans)) return null;

    var a = x.Assembler.init(gpa);
    defer a.deinit();
    var candidate = options.*;
    emit.program(&a, scratch.fixed.allocator(), &prog, &plans, path, &candidate) catch return null;
    try a.resolve();
    candidate.ops = prog.ops;
    candidate.bodies = prog.bodies;
    candidate.note(.constants);
    if (budget.loops != 0) candidate.note(.induction);
    if (budget.new_tables != 0 or budget.closures != 0) candidate.note(.allocation);
    options.* = candidate;
    return try a.code.toOwnedSlice(gpa);
}
