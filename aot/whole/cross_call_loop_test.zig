//! Unit & native-hardware execution tests for Phase 3 cross-call-loop-v1:
//! - Bit-exact AVX2 VEX2/VEX3 instruction encodings executed on CPU (`nativegen_mcode`)
//! - 4-wide AVX2 64-bit wrap mul (`3x vpmuludq`), narrow `vpmuldq`, `4x vpmuludq` `mulhi`,
//!   exact signed floor-div/mod across all signs & `INT64_MIN`/`INT64_MAX`, pow2 shifts
//! - Strict non-FMA AVX2 `f64` clamp/select (`-0.0`, `+0.0`, NaN payload polarity) +
//!   strictly ordered left-to-right `vaddsd` fold (zero reassociation)
//! - `recip_init_rt`, `fdiv_recip_scalar_rt`, `fdiv_var_scalar_rt`
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const x = @import("../../src/x64.zig");
const mcode = @import("../../src/nativegen_mcode.zig");
const avx2 = @import("cross_call_loop_avx2.zig");
const rt = @import("cli_print_rt.zig");
const Diagnostics = @import("../../src/diag.zig").Diagnostics;
const Heap = @import("../../src/gc.zig").Heap;
const parser = @import("../../src/parser.zig");
const compiler = @import("../../src/compiler.zig");
const cfg = @import("cross_call_loop_cfg.zig");
const ef = @import("cross_call_loop_effects.zig");
const plan = @import("cross_call_loop_plan.zig");
const ccl = @import("cross_call_loop.zig");
const Options = @import("passes.zig").Options;

fn mapCode(code: []const u8) !mcode.ExecPage {
    return mcode.mapExecutable(code);
}

fn floorDivRef(a: i64, d: i64) i64 {
    if (a == std.math.minInt(i64) and d == -1) return std.math.minInt(i64);
    const q = @divTrunc(a, d);
    const r = @rem(a, d);
    if (r != 0 and ((r ^ d) < 0)) return q - 1;
    return q;
}

fn floorModRef(a: i64, d: i64) i64 {
    if (a == std.math.minInt(i64) and d == -1) return 0;
    const q = floorDivRef(a, d);
    return a -% (q *% d);
}

test "cross_call_loop_avx2: 4-wide 64-bit wrap mul (3x vpmuludq) matches exact wrapping *" {
    if (!mcode.is_x64_linux) return;
    var a = x.Assembler.init(std.testing.allocator);
    defer a.deinit();

    // void fn(i64* dst, const i64* lhs, const i64* rhs) -> rdi, rsi, rdx
    try avx2.vmovdquLoad(&a, .ymm0, .rsi, 0);
    try avx2.vmovdquLoad(&a, .ymm1, .rdx, 0);
    try avx2.emitMul64Wrap(&a, .ymm2, .ymm0, .ymm1, .ymm3, .ymm4);
    try avx2.vmovdquStore(&a, .rdi, 0, .ymm2);
    try avx2.vzeroupper(&a);
    try a.ret();
    try a.resolve();

    var eb = try mapCode(a.code.items);
    defer eb.deinit();
    const Fn = *const fn ([*]i64, [*]const i64, [*]const i64) callconv(.c) void;
    const f: Fn = @ptrCast(@alignCast(eb.code.ptr));

    const lhs = [_]i64{
        std.math.minInt(i64),
        std.math.maxInt(i64),
        -0x1_0000_0007,
        0x1234_5678_9abc_def1,
    };
    const rhs = [_]i64{
        3,
        -7,
        0x7fff_ffff_0000_0003,
        -0x5555_5555_1111_1111,
    };
    var dst: [4]i64 = undefined;
    f(&dst, &lhs, &rhs);
    for (0..4) |i| {
        try expectEqual(lhs[i] *% rhs[i], dst[i]);
    }
}

test "cross_call_loop_avx2: recip_init_rt + 4-wide AVX2 & scalar floor-div match exact Lua //" {
    if (!mcode.is_x64_linux) return;
    var a = x.Assembler.init(std.testing.allocator);
    defer a.deinit();

    const recip_lbl = try a.label();
    const scalar_lbl = try a.label();
    const var_lbl = try a.label();
    const avx_off = a.code.items.len;
    // Entry 0: void avx_div4(i64* dst, const i64* src, i64 d)
    try a.push(.rbx);
    try a.push(.r12);
    try a.movRegReg(.rbx, .rdi); // dst
    try a.movRegReg(.r12, .rsi); // src
    try a.movRegReg(.rdi, .rdx); // d
    try rt.call(&a, recip_lbl); // rax=magic, rcx=shift, rdx=kind(0..3)

    try avx2.vmovdquLoad(&a, .ymm0, .r12, 0); // x
    try avx2.vpxor(&a, .ymm1, .ymm1, .ymm1); // vzero
    try avx2.vpbroadcastqGpr(&a, .ymm5, .rcx); // vshift

    const l_neg_pow2 = try a.label();
    const l_pos_gen = try a.label();
    const l_neg_gen = try a.label();
    const l_store = try a.label();

    try a.cmpRegImm32(.rdx, 2);
    try a.jcc(.e, l_pos_gen);
    try a.jcc(.a, l_neg_gen);
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.e, l_neg_pow2);

    try avx2.emitFloorDivPow2PosAvx2(&a, .ymm6, .ymm0, .ymm1, .ymm5, .ymm7);
    try a.jmp(l_store);

    a.bind(l_neg_pow2);
    try avx2.emitFloorDivPow2NegAvx2(&a, .ymm6, .ymm0, .ymm1, .ymm5, .ymm7);
    try a.jmp(l_store);

    a.bind(l_pos_gen);
    try a.movRegImm64(.r8, 0xffff_ffff);
    try avx2.vpbroadcastqGpr(&a, .ymm4, .r8); // vmask32
    try a.movRegReg(.r9, .rax);
    try a.andRegReg(.r9, .r8);
    try avx2.vpbroadcastqGpr(&a, .ymm2, .r9); // vml
    try a.shrRegImm8(.rax, 32);
    try avx2.vpbroadcastqGpr(&a, .ymm3, .rax); // vmh
    try avx2.emitFloorDivPosAvx2(&a, .ymm6, .ymm0, .ymm1, .ymm2, .ymm3, .ymm4, .ymm5, .ymm7, .ymm8, .ymm9, .ymm10, .ymm11);
    try a.jmp(l_store);

    a.bind(l_neg_gen);
    try a.movRegImm64(.r8, 0xffff_ffff);
    try avx2.vpbroadcastqGpr(&a, .ymm4, .r8);
    try a.movRegReg(.r9, .rax);
    try a.andRegReg(.r9, .r8);
    try avx2.vpbroadcastqGpr(&a, .ymm2, .r9);
    try a.shrRegImm8(.rax, 32);
    try avx2.vpbroadcastqGpr(&a, .ymm3, .rax);
    try avx2.emitFloorDivNegAvx2(&a, .ymm6, .ymm0, .ymm1, .ymm2, .ymm3, .ymm4, .ymm5, .ymm7, .ymm8, .ymm9, .ymm10, .ymm11);

    a.bind(l_store);
    try avx2.vmovdquStore(&a, .rbx, 0, .ymm6);
    try avx2.vzeroupper(&a);
    try a.pop(.r12);
    try a.pop(.rbx);
    try a.ret();

    // Entry 1: i64 scalar_div(i64 x, i64 d)
    const scalar_off = a.code.items.len;
    try a.push(.rbx);
    try a.movRegReg(.rbx, .rdi); // x
    try a.movRegReg(.rdi, .rsi); // d
    try rt.call(&a, recip_lbl); // rax=magic, rcx=shift, rdx=kind
    try a.movRegReg(.rdi, .rbx);
    try a.movRegReg(.rsi, .rax);
    try a.movRegReg(.r8, .rdx);
    try rt.call(&a, scalar_lbl);
    try a.pop(.rbx);
    try a.ret();

    // Entry 2: i64 var_divmod(i64 x, i64 d, i64* rem_out)
    const var_off = a.code.items.len;
    try a.push(.r12);
    try a.movRegReg(.r12, .rdx);
    try rt.call(&a, var_lbl);
    try a.movMemReg(.r12, 0, .rdx);
    try a.pop(.r12);
    try a.ret();

    try avx2.emitRecipInitRt(&a, recip_lbl);
    try avx2.emitFloorDivRecipScalarRt(&a, scalar_lbl);
    try avx2.emitFloorDivVarScalarRt(&a, var_lbl);
    try a.resolve();

    var eb = try mapCode(a.code.items);
    defer eb.deinit();

    const AvxFn = *const fn ([*]i64, [*]const i64, i64) callconv(.c) void;
    const ScalFn = *const fn (i64, i64) callconv(.c) i64;
    const VarFn = *const fn (i64, i64, *i64) callconv(.c) i64;
    const f_avx: AvxFn = @ptrCast(@alignCast(eb.code.ptr + avx_off));
    const f_scal: ScalFn = @ptrCast(@alignCast(eb.code.ptr + scalar_off));
    const f_var: VarFn = @ptrCast(@alignCast(eb.code.ptr + var_off));

    const xs = [_]i64{
        std.math.minInt(i64),
        std.math.minInt(i64) + 1,
        -1000003,
        -15,
        -8,
        -7,
        -1,
        0,
        1,
        7,
        8,
        15,
        1000003,
        std.math.maxInt(i64) - 7,
        std.math.maxInt(i64) - 1,
        std.math.maxInt(i64),
    };
    const ds = [_]i64{ -1024, -97, -16, -8, -7, -3, -2, 2, 3, 7, 8, 16, 97, 1024, (@as(i64, 1) << 30) + 7, -(@as(i64, 1) << 30) - 7 };

    for (ds) |d| {
        var i: usize = 0;
        while (i < xs.len) : (i += 4) {
            var out: [4]i64 = undefined;
            f_avx(&out, xs[i .. i + 4].ptr, d);
            for (0..4) |j| {
                const want_q = floorDivRef(xs[i + j], d);
                const want_r = floorModRef(xs[i + j], d);
                try expectEqual(want_q, out[j]);
                try expectEqual(want_q, f_scal(xs[i + j], d));
                var got_r: i64 = 0;
                const got_q = f_var(xs[i + j], d, &got_r);
                try expectEqual(want_q, got_q);
                try expectEqual(want_r, got_r);
            }
        }
    }
    // Also test var_divmod on d = 1 and d = -1 including INT64_MIN // -1
    for ([_]i64{ 1, -1 }) |d| {
        for (xs) |xv| {
            var got_r: i64 = 0;
            const got_q = f_var(xv, d, &got_r);
            try expectEqual(floorDivRef(xv, d), got_q);
            try expectEqual(floorModRef(xv, d), got_r);
        }
    }
}

test "cross_call_loop_avx2: strict non-FMA f64 clamp (-0.0, +0.0, NaN) and ordered vaddsd fold" {
    if (!mcode.is_x64_linux) return;
    var a = x.Assembler.init(std.testing.allocator);
    defer a.deinit();

    // double fn(double* dst, const double* src, const double* lo_hi_init)
    // lo_hi_init[0] = lo, [1] = hi, [2] = init_acc
    try avx2.vmovupdLoadIdx(&a, .ymm0, .rsi, .rax, .x1, 0); // dummy? Wait: rax not 0! Use base+disp via xor rax,rax
    a.code.clearRetainingCapacity();

    try a.xorRegReg(.rax, .rax);
    try avx2.vmovupdLoadIdx(&a, .ymm0, .rsi, .rax, .x8, 0); // x[0..4]
    try a.movRegMem(.rcx, .rdx, 0);
    try avx2.vmovqFromGpr(&a, .ymm1, .rcx);
    try avx2.vbroadcastsd(&a, .ymm1, .ymm1); // vlo
    try a.movRegMem(.rcx, .rdx, 8);
    try avx2.vmovqFromGpr(&a, .ymm2, .rcx);
    try avx2.vbroadcastsd(&a, .ymm2, .ymm2); // vhi

    // if (x < lo) x = lo
    try avx2.vcmppd(&a, .ymm3, .ymm0, .ymm1, .lt_oq);
    try avx2.vblendvpd(&a, .ymm0, .ymm0, .ymm1, .ymm3);
    // if (x > hi) x = hi
    try avx2.vcmppd(&a, .ymm3, .ymm0, .ymm2, .gt_oq);
    try avx2.vblendvpd(&a, .ymm0, .ymm0, .ymm2, .ymm3);

    try avx2.vmovupdStoreIdx(&a, .rdi, .rax, .x8, 0, .ymm0);

    // Ordered left-to-right sum into init_acc (returned in xmm0)
    try a.movRegMem(.rcx, .rdx, 16);
    try avx2.vmovqFromGpr(&a, .ymm4, .rcx);
    try avx2.emitOrderedSumFoldF64(&a, .ymm4, .ymm0, .ymm5, .ymm6);
    try avx2.vmovdqa(&a, .ymm0, .ymm4);
    try avx2.vzeroupper(&a);
    try a.ret();
    try a.resolve();

    var eb = try mapCode(a.code.items);
    defer eb.deinit();
    const Fn = *const fn ([*]f64, [*]const f64, [*]const f64) callconv(.c) f64;
    const f: Fn = @ptrCast(@alignCast(eb.code.ptr));

    // Test 1: -0.0 preservation & NaN payload preservation
    const qnan_payload: u64 = 0x7ff8_0000_0000_1234;
    const neg_zero: f64 = @bitCast(@as(u64, 0x8000_0000_0000_0000));
    const src1 = [_]f64{ neg_zero, -5.0, 10.0, @bitCast(qnan_payload) };
    const cfg1 = [_]f64{ 0.0, 2.5, 0.0 };
    var dst1: [4]f64 = undefined;
    _ = f(&dst1, &src1, &cfg1);
    try expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(dst1[0]))); // -0.0 preserved!
    try expectEqual(@as(u64, @bitCast(@as(f64, 0.0))), @as(u64, @bitCast(dst1[1]))); // clamped to +0.0
    try expectEqual(@as(u64, @bitCast(@as(f64, 2.5))), @as(u64, @bitCast(dst1[2]))); // clamped to 2.5
    try expectEqual(qnan_payload, @as(u64, @bitCast(dst1[3]))); // NaN payload preserved!

    // Test 2: Non-associative catastrophic cancellation (1e16 + 1.0 - 1e16 + 1.0 == 1.0, NOT 2.0!)
    const src2 = [_]f64{ 1.0e16, 1.0, -1.0e16, 1.0 };
    const cfg2 = [_]f64{ -1.0e20, 1.0e20, 0.0 };
    var dst2: [4]f64 = undefined;
    const sum = f(&dst2, &src2, &cfg2);
    var ref_sum: f64 = 0.0;
    for (src2) |v| ref_sum = ref_sum + v;
    try expectEqual(@as(u64, @bitCast(ref_sum)), @as(u64, @bitCast(sum)));
    try expectEqual(@as(f64, 1.0), sum);
}

fn testAnalyze(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    max_steps: usize,
) !struct {
    arena: std.heap.ArenaAllocator,
    prog: ef.Program,
    plans: plan.PlanSet,
} {
    var diags = Diagnostics.init(allocator);
    defer diags.deinit();
    var tree = try parser.parse(allocator, source, &diags);
    defer tree.deinit();
    if (diags.hasErrors()) return error.TestUnexpectedResult;
    var heap = Heap.init(allocator);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(allocator, &heap, source, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    if (diags.hasErrors()) return error.TestUnexpectedResult;

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const mem = arena.allocator();

    var budget = cfg.Budget{ .max_steps = max_steps };
    try budget.count(chunk.proto, 0);
    var fail = ef.FailureInfo{};
    var prog = try ef.analyze(mem, chunk.proto, budget, &fail);
    const plans = try plan.buildPlans(mem, &prog);
    for (prog.strings) |*s| {
        s.* = try mem.dupe(u8, s.*);
    }
    return .{ .arena = arena, .prog = prog, .plans = plans };
}

test "cross_call_loop_effects: cyclic table graph explicitly refused with UnprovedTableLifetime" {
    const src: [:0]const u8 =
        \\local a = {}
        \\local b = {}
        \\a.next = b
        \\b.next = a
        \\print(a.next)
    ;
    var diags = Diagnostics.init(std.testing.allocator);
    defer diags.deinit();
    var tree = try parser.parse(std.testing.allocator, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(std.testing.allocator);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(std.testing.allocator, &heap, src, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var budget = cfg.Budget{};
    try budget.count(chunk.proto, 0);
    var fail = ef.FailureInfo{};
    const res = ef.analyze(arena.allocator(), chunk.proto, budget, &fail);
    try expectEqual(error.UnprovedTableLifetime, res);
    try expect(fail.line >= 1);
}

test "cross_call_loop_effects: Tarjan SCC marks mutual recursion and 24-field record fits" {
    const src: [:0]const u8 =
        \\local f, g
        \\f = function(n)
        \\  if n <= 0 then return 1 end
        \\  return g(n - 1) + 1
        \\end
        \\g = function(n)
        \\  if n <= 0 then return 2 end
        \\  return f(n - 1) + 2
        \\end
        \\local r = {
        \\  f1=1, f2=2, f3=3, f4=4, f5=5, f6=6, f7=7, f8=8,
        \\  f9=9, f10=10, f11=11, f12=12, f13=13, f14=14, f15=15, f16=16,
        \\  f17=17, f18=18, f19=19, f20=20, f21=21, f22=22, f23=23, f24=24,
        \\}
        \\print(f(4), r.f24)
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();
    var rec_count: usize = 0;
    for (r.prog.protos) |pr| {
        if (pr.id > 0 and pr.effect.is_recursive) rec_count += 1;
    }
    try expectEqual(@as(usize, 2), rec_count);
    var max_f: usize = 0;
    for (r.prog.sites) |s| max_f = @max(max_f, s.field_count);
    try expectEqual(@as(usize, 24), max_f);
}

test "cross_call_loop_plan: pure helper inlining & f64 clamp vectorization + Gate 6 budget" {
    const src: [:0]const u8 =
        \\local function clamp(x, lo, hi)
        \\  if x < lo then x = lo end
        \\  if x > hi then x = hi end
        \\  return x
        \\end
        \\local a = {}
        \\local b = {}
        \\for i = 1, 16 do
        \\  a[i] = i * 1.5
        \\end
        \\local sum = 0.0
        \\for i = 1, 16 do
        \\  local v = clamp(a[i] * 2.0 + 1.0, 0.0, 10.0)
        \\  b[i] = v
        \\  sum = sum + v
        \\end
        \\print(sum, b[16])
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();
    try expect(r.plans.vec_plans.len >= 1);
    try expect(r.prog.analysis_steps > 0);
    try expect(r.prog.analysis_steps < 10000);

    // Budget-zero must cleanly refuse with ProofBudget
    try expectEqual(error.ProofBudget, testAnalyze(std.testing.allocator, src, 0));
}

test "cross_call_loop_avx2: emitVecFloorDivModRt & emitCvtI64ToF64Avx2 exact hardware parity" {
    if (!mcode.is_x64_linux) return;
    {
        var a = x.Assembler.init(std.testing.allocator);
        defer a.deinit();
        const recip_init = try a.label();
        const recip_store = try a.label();
        const vec_divmod = try a.label();

        // void run(const i64* x, i64 d, i64* q_out, i64* r_out) -> rdi, rsi, rdx, rcx
        try a.subRegImm32(.rsp, 72);
        try a.movMemReg(.rsp, 0, .rdi);
        try a.movMemReg(.rsp, 8, .rdx);
        try a.movMemReg(.rsp, 16, .rcx);
        try a.movRegReg(.rdi, .rsi);
        try a.movRegReg(.rsi, .rsp);
        try a.addRegImm32(.rsi, 32);
        try rt.call(&a, recip_store);

        try a.movRegMem(.rax, .rsp, 0);
        try avx2.vmovdquLoad(&a, .ymm0, .rax, 0);
        try a.movRegReg(.rdi, .rsp);
        try a.addRegImm32(.rdi, 32);
        try rt.call(&a, vec_divmod);

        try a.movRegMem(.rax, .rsp, 8);
        try avx2.vmovdquStore(&a, .rax, 0, .ymm0);
        try a.movRegMem(.rax, .rsp, 16);
        try avx2.vmovdquStore(&a, .rax, 0, .ymm1);
        try avx2.vzeroupper(&a);
        try a.addRegImm32(.rsp, 72);
        try a.ret();

        try avx2.emitRecipInitRt(&a, recip_init);
        try avx2.emitRecipStoreRt(&a, recip_store, recip_init);
        try avx2.emitVecFloorDivModRt(&a, vec_divmod);
        try a.resolve();

        var eb = try mapCode(a.code.items);
        defer eb.deinit();
        const Fn = *const fn ([*]const i64, i64, [*]i64, [*]i64) callconv(.c) void;
        const f: Fn = @ptrCast(@alignCast(eb.code.ptr));

        const xs = [_][4]i64{
            .{ std.math.minInt(i64), std.math.maxInt(i64), 0, -1 },
            .{ -100, -7, 7, 100 },
            .{ -0x1_0000_0001, 0x1_0000_0001, -1234567890123, 9876543210987 },
        };
        const ds = [_]i64{ 1, -1, 2, -2, 8, -8, 1024, -1024, 3, -3, 7, -7, 13, -13, 1000003, -1000003, std.math.minInt(i64), std.math.maxInt(i64) };
        for (ds) |d| {
            for (xs) |xv| {
                var q: [4]i64 = undefined;
                var r: [4]i64 = undefined;
                f(&xv, d, &q, &r);
                for (0..4) |i| {
                    try expectEqual(floorDivRef(xv[i], d), q[i]);
                    try expectEqual(floorModRef(xv[i], d), r[i]);
                }
            }
        }
    }

    {
        var a = x.Assembler.init(std.testing.allocator);
        defer a.deinit();
        try avx2.vmovdquLoad(&a, .ymm0, .rdi, 0);
        try avx2.emitCvtI64ToF64Avx2(&a, .ymm0, .ymm0, .ymm1, .ymm2, .ymm3);
        try avx2.vmovdquStore(&a, .rsi, 0, .ymm0);
        try avx2.vzeroupper(&a);
        try a.ret();
        try a.resolve();

        var eb = try mapCode(a.code.items);
        defer eb.deinit();
        const Fn = *const fn ([*]const i64, [*]f64) callconv(.c) void;
        const f: Fn = @ptrCast(@alignCast(eb.code.ptr));

        const src = [_]i64{ 0, -1, 9007199254740991, std.math.minInt(i64) };
        var dst: [4]f64 = undefined;
        f(&src, &dst);
        for (0..4) |i| {
            const want: f64 = @floatFromInt(src[i]);
            try expectEqual(@as(u64, @bitCast(want)), @as(u64, @bitCast(dst[i])));
        }
    }
}

test "cross_call_loop_effects: Gate 6 adversarial CFG joins, 48-field record, 3-way SCC & 16 aliased tables" {
    const src: [:0]const u8 =
        \\local a, b, c
        \\a = function(n) if n <= 0 then return 1 end return b(n - 1) + 1 end
        \\b = function(n) if n <= 0 then return 2 end return c(n - 1) + 2 end
        \\c = function(n) if n <= 0 then return 3 end return a(n - 1) + 3 end
        \\local rec = {
        \\  f1=1, f2=2, f3=3, f4=4, f5=5, f6=6, f7=7, f8=8,
        \\  f9=9, f10=10, f11=11, f12=12, f13=13, f14=14, f15=15, f16=16,
        \\  f17=17, f18=18, f19=19, f20=20, f21=21, f22=22, f23=23, f24=24,
        \\  f25=25, f26=26, f27=27, f28=28, f29=29, f30=30, f31=31, f32=32,
        \\  f33=33, f34=34, f35=35, f36=36, f37=37, f38=38, f39=39, f40=40,
        \\  f41=41, f42=42, f43=43, f44=44, f45=45, f46=46, f47=47, f48=48,
        \\}
        \\local t1, t2, t3, t4 = {x=1}, {x=2}, {x=3}, {x=4}
        \\local t5, t6, t7, t8 = {x=5}, {x=6}, {x=7}, {x=8}
        \\local t9, t10, t11, t12 = {x=9}, {x=10}, {x=11}, {x=12}
        \\local t13, t14, t15, t16 = {x=13}, {x=14}, {x=15}, {x=16}
        \\local acc = 0
        \\for i = 1, 24 do
        \\  local u = t1
        \\  if i == 1 then u = t1 elseif i == 2 then u = t2 elseif i == 3 then u = t3 elseif i == 4 then u = t4
        \\  elseif i == 5 then u = t5 elseif i == 6 then u = t6 elseif i == 7 then u = t7 elseif i == 8 then u = t8
        \\  elseif i == 9 then u = t9 elseif i == 10 then u = t10 elseif i == 11 then u = t11 elseif i == 12 then u = t12
        \\  elseif i == 13 then u = t13 elseif i == 14 then u = t14 elseif i == 15 then u = t15 elseif i == 16 then u = t16
        \\  elseif i == 17 then acc = acc + 1 elseif i == 18 then acc = acc + 2 elseif i == 19 then acc = acc + 3
        \\  elseif i == 20 then acc = acc + 4 elseif i == 21 then acc = acc + 5 elseif i == 22 then acc = acc + 6
        \\  elseif i == 23 then acc = acc + 7 else acc = acc + 8 end
        \\  for j = 1, 4 do acc = acc + u.x + j end
        \\end
        \\print(a(5), rec.f48, acc)
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();
    var rec_cnt: usize = 0;
    for (r.prog.protos) |pr| {
        if (pr.id > 0 and pr.effect.is_recursive) rec_cnt += 1;
    }
    try expectEqual(@as(usize, 3), rec_cnt);
    try expectEqual(@as(u8, 48), r.prog.max_fields_seen);
    try expect(r.prog.sites.len >= 17);
    try expect(r.prog.type_iters >= 1 and r.prog.type_iters <= 16);
    try expect(r.prog.analysis_steps > 0 and r.prog.analysis_steps < 30000);
    var saw_48_flat = false;
    for (r.prog.sites) |s| {
        if (s.field_count == 48 and s.is_flat_record) saw_48_flat = true;
    }
    try expect(saw_48_flat);
}

test "cross_call_loop: pure small-set closure dispatch defers to Phase 2B call_closure" {
    const src: [:0]const u8 =
        \\local n = math.floor(tonumber(arg[1]) or 0)
        \\local st = { s0 = 0, s1 = 0, s2 = 0, s3 = 0 }
        \\local ops = {
        \\    function(x) st.s0 = st.s0 + x; return x * 3 + 1 end,
        \\    function(x) st.s1 = st.s1 + (x >> 1); return x * 5 - 2 end,
        \\    function(x) st.s2 = st.s2 + (x & 255); return (x ~ 17) + 4 end,
        \\    function(x) st.s3 = st.s3 + 1; return x + 9 end,
        \\}
        \\local sum = 0
        \\for i = 1, n do
        \\    local fn = ops[(i & 3) + 1]
        \\    sum = sum + fn(i)
        \\end
        \\print(sum, st.s0, st.s1, st.s2, st.s3)
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();
    const plans = r.plans;
    try expect(!r.prog.has_nested_index_fault);
    try expectEqual(@as(usize, 0), plans.vec_plans.len);
    try expectEqual(@as(usize, 1), plans.scalar_plans.len);
    try expect(plans.scalar_plans[0].has_small_set_dispatch);
    try expect(!plans.scalar_plans[0].has_fp_loop);
    try expect(!plans.scalar_plans[0].has_leaf_cmov);
}

test "cross_call_loop: call-arg flat record preserves fields in callee" {
    const src: [:0]const u8 =
        \\local function step(p, k)
        \\    local mid = { a = p.x + k, b = p.y * 0.5 + 1.25 }
        \\    if p.flip then mid.b = -mid.b end
        \\    return mid.a + p.x, mid.b
        \\end
        \\local n = math.floor(tonumber(arg[1]) or 10)
        \\local sa = 0
        \\local sb = 0.0
        \\for i = 1, n do
        \\    local a, b = step({ x = i, y = i * 1.5, flip = (i % 2 == 0) }, i % 5)
        \\    sa = sa + a
        \\    sb = sb + b
        \\end
        \\print(sa, sb)
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();
    // Every caller-constructed flat record site must reach callee param 0 even on multi-return calls!
    try expect(r.prog.sites.len >= 2);
    // Callee param 0 (`p`) must receive the caller's record site!
    try expect(r.prog.protos[1].reg_sites[0] != 0);
    // Site 0 (the caller's `{x, y, flip}` record) must have all 3 fields!
    var has_3 = false;
    for (r.prog.sites) |s| {
        if (s.proto_id == 0 and s.field_count == 3) has_3 = true;
    }
    try expect(has_3);
}

test "cross_call_loop: stencil loop vectorizes and claims program" {
    const src: [:0]const u8 =
        \\local n = tonumber(arg[1]) or 131072
        \\local reps = tonumber(arg[2]) or 30
        \\local a = {}
        \\for i = 1, n do a[i] = (i * 17 + 5) % 1021 end
        \\local out = {}
        \\local b = {}
        \\for i = 1, n do b[i] = 0 end
        \\local acc = 0
        \\for r = 1, reps do
        \\  out[1] = a[1]
        \\  for i = 2, n - 1 do
        \\    out[i] = a[i - 1] + 2 * a[i] + a[i + 1]
        \\  end
        \\  out[n] = a[n]
        \\  b[1] = out[1]
        \\  for i = 2, n do
        \\    b[i] = ((b[i - 1] + out[i]) % 1000003)
        \\  end
        \\  acc = acc + b[n]
        \\end
        \\print(acc, out[1], out[n], b[n])
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();
    const plans = r.plans;
    try expect(plans.vec_plans.len >= 1);
    var diags = Diagnostics.init(std.testing.allocator);
    defer diags.deinit();
    var tree = try parser.parse(std.testing.allocator, src, &diags);
    defer tree.deinit();
    var heap = Heap.init(std.testing.allocator);
    defer heap.deinit();
    var chunk = try compiler.compileWithOptions(std.testing.allocator, &heap, src, tree.root, &diags, .{
        .known_globals = &@import("globals.zig").reserved,
    });
    defer chunk.deinit();
    var opts: Options = .{};
    const code = try ccl.compile(std.testing.allocator, chunk.proto, "stencil.lua", &opts, null);
    defer if (code) |c| std.testing.allocator.free(c);
    try expect(code != null);
}

test "cross_call_loop: flow-sensitive pc_call_fns & flat-record survival across temp reuse" {
    const src: [:0]const u8 =
        \\local n = tonumber(arg[1]) or 64
        \\local a = {}
        \\local b = {}
        \\for i = 1, n do a[i] = i * 3; b[i] = i * 5 end
        \\local cfg = { a = a, b = b, m = 13, scale = 3, bias = 7 }
        \\local function f1(x, c) return x * c.scale + c.bias end
        \\local function f2(x, y, c) return x + y + c.bias end
        \\local function f3(x, c) return (x // c.m) + (x % c.m) end
        \\local acc = 0
        \\for i = 1, n do
        \\    local u = f1(cfg.a[i], cfg)
        \\    local v = f2(u, cfg.b[i], cfg)
        \\    acc = acc + f3(v, cfg)
        \\end
        \\print(acc)
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();
    const main_pr = &r.prog.protos[0];
    var user_calls: usize = 0;
    for (main_pr.pc_call_fns) |fm| {
        if (fm != 0) {
            user_calls += 1;
            try expectEqual(@as(u7, 1), @popCount(fm));
        }
    }
    try expectEqual(@as(usize, 3), user_calls);
    var flat_cfg = false;
    var unboxed_arrs: usize = 0;
    for (r.prog.sites) |s| {
        if (s.field_count == 5 and s.is_flat_record) flat_cfg = true;
        if (s.array_kind == .unboxed_i64) unboxed_arrs += 1;
    }
    try expect(flat_cfg);
    try expect(unboxed_arrs >= 2);
}

test "cross_call_loop: void leaf store helper vectorizes and small nested nil-field claims traceback" {
    const vec_src: [:0]const u8 =
        \\local n = tonumber(arg[1]) or 64
        \\local a = {}
        \\local b = {}
        \\for i = 1, n do a[i] = i * 7 + 1; b[i] = i * 3 end
        \\local function update_one(dst, i, v) dst[i] = v end
        \\local function sweep(dst, src, len, k)
        \\    local s = 0
        \\    for i = 2, len - 1 do
        \\        local v = (src[i - 1] + src[i] * k + src[i + 1]) % 1000003
        \\        update_one(dst, i, v)
        \\        s = s + v
        \\    end
        \\    return s
        \\end
        \\print(sweep(b, a, n, 3), sweep(a, a, n, 2))
    ;
    var rv = try testAnalyze(std.testing.allocator, vec_src, 65536);
    defer rv.arena.deinit();
    try expect(rv.plans.vec_plans.len >= 1);

    const tb_src: [:0]const u8 =
        \\local flag = tonumber(arg[1]) or 0
        \\local function leaf(r) return r.val + 1 end
        \\local function mid(r) return leaf(r) * 2 end
        \\local rec = nil
        \\if flag == 1 then rec = { val = 10 } end
        \\print(mid(rec))
    ;
    var rtb = try testAnalyze(std.testing.allocator, tb_src, 65536);
    defer rtb.arena.deinit();
    try expect(rtb.prog.has_nested_index_fault);
}

test "cross_call_loop: Freeze #4 exactRetCount, union-schema tag merging, print(finish(rec)), multiret & const fields" {
    // 1. exactRetCount ignores unreachable compiler-appended trailing `ret 0` & print(..., finish(ctx.st)) preserves flat record
    const src1: [:0]const u8 =
        \\local function update(c, s, i)
        \\    local v = (i * c.a + c.b + s.cur) % c.m
        \\    s.cur = v
        \\    s.sum = s.sum + v
        \\    return v
        \\end
        \\local ctx = { cfg = { a = 19, b = 31, m = 1000003 }, st = { cur = 7, sum = 0 }, step = update }
        \\local total = 0
        \\for i = 1, 10 do total = total + ctx.step(ctx.cfg, ctx.st, i) end
        \\local function finish(st) return st.sum, st.cur end
        \\print(total, finish(ctx.st))
    ;
    var r1 = try testAnalyze(std.testing.allocator, src1, 65536);
    defer r1.arena.deinit();
    // Both `update` (proto 1) and `finish` (proto 2) must report exact reachable return counts (1 and 2)
    try expectEqual(@as(?u16, 1), r1.prog.protos[1].exactRetCount());
    try expectEqual(@as(?u16, 2), r1.prog.protos[2].exactRetCount());
    // All 3 record sites (`ctx`, `cfg`, `st`) must remain `is_flat_record` (print(..., finish(ctx.st)) must NOT poison `st`!)
    var flat_cnt: usize = 0;
    var saw_const_m = false;
    var saw_nonconst_cur = false;
    const m_sid = r1.prog.internString("m").?;
    const cur_sid = r1.prog.internString("cur").?;
    for (r1.prog.sites, 0..) |s, si| {
        if (s.is_flat_record) flat_cnt += 1;
        const mask = @as(u128, 1) << @intCast(si);
        if (r1.prog.flatFieldConstI64(mask, m_sid)) |mv| {
            try expectEqual(@as(i64, 1000003), mv);
            saw_const_m = true;
        }
        if (s.getField(cur_sid) != null) {
            try expectEqual(@as(?i64, null), r1.prog.flatFieldConstI64(mask, cur_sid));
            saw_nonconst_cur = true;
        }
    }
    try expectEqual(@as(usize, 3), flat_cnt);
    try expect(saw_const_m);
    try expect(saw_nonconst_cur);

    // 2. Union-schema unification merges tags across sites: guaranteed `val` stays single-tag `i64`, optional `bonus` includes `m_nil`
    const src2: [:0]const u8 =
        \\local rows = {}
        \\for i = 1, 10 do
        \\    if i % 2 == 0 then
        \\        rows[i] = { val = i * 2, bonus = i % 5 }
        \\    else
        \\        rows[i] = { val = i + 1 }
        \\    end
        \\end
        \\local acc = 0
        \\for i = 1, 10 do
        \\    local r = rows[i]
        \\    acc = acc + r.val + (r.bonus or 0)
        \\end
        \\print(acc)
    ;
    var r2 = try testAnalyze(std.testing.allocator, src2, 65536);
    defer r2.arena.deinit();
    const val_sid = r2.prog.internString("val").?;
    const bonus_sid = r2.prog.internString("bonus").?;
    var checked_sites: usize = 0;
    for (r2.prog.sites, 0..) |s, si| {
        if (s.is_flat_record and s.getField(val_sid) != null) {
            const mask = @as(u128, 1) << @intCast(si);
            try expectEqual(@as(?u8, ef.tag_i64), r2.prog.flatFieldSingleTag(mask, val_sid));
            // Site A ({val, bonus}) and Site B ({val}) were unified -> BOTH must report null single-tag for `bonus`!
            try expectEqual(@as(?u8, null), r2.prog.flatFieldSingleTag(mask, bonus_sid));
            checked_sites += 1;
        }
    }
    try expectEqual(@as(usize, 2), checked_sites);

    // 3. Per-return-position monomorphic summaries `(i64, f64, table)`
    const src3: [:0]const u8 =
        \\local st = { iv = 1, fv = 0.5 }
        \\local function step(i, s)
        \\    s.iv = s.iv + i
        \\    s.fv = s.fv + 0.25
        \\    return s.iv, s.fv, s
        \\end
        \\local a, b, c = step(3, st)
        \\print(a, b, c.iv)
    ;
    var r3 = try testAnalyze(std.testing.allocator, src3, 65536);
    defer r3.arena.deinit();
    try expectEqual(ef.m_i64, r3.prog.protos[1].retSlotTags(0));
    try expectEqual(ef.m_f64, r3.prog.protos[1].retSlotTags(1));
    try expectEqual(ef.m_table, r3.prog.protos[1].retSlotTags(2));
    try expect(r3.prog.protos[1].retSlotSites(2) != 0);
}

test "freeze5: field-array set hoisting, 160-op inline cap, table pinning, and const upvalue folding" {
    const src =
        \\local n = math.floor(tonumber(arg[1]) or 100)
        \\local m = 256
        \\local mut = 8
        \\local a = {}
        \\local b = {}
        \\for i = 1, m do
        \\    a[i] = i * 3
        \\    b[i] = i * 5
        \\end
        \\local ctx = { a = a, b = b, k = 7 }
        \\local function big_step(c, idx, acc)
        \\    local p = (idx % m) + 1
        \\    local q = ((idx * 3 + c.k) % m) + 1
        \\    local x = c.a[p]
        \\    local y = c.b[q]
        \\    local t1 = (x * 3 + y) % 1000003
        \\    local t2 = (t1 + x * 2 + idx) % 1000003
        \\    local t3 = (t2 * 5 - y + 17) % 1000003
        \\    local t4 = (t3 ~ x) + (t1 & 255)
        \\    local t5 = (t4 + t2 - t1) % 1000003
        \\    local t6 = (t5 * 3 + t3) % 1000003
        \\    local t7 = (t6 - t4 + x) % 1000003
        \\    local t8 = (t7 + t5 * 2 - t2) % 1000003
        \\    local t9 = (t8 ~ t3) + (t6 & 511)
        \\    c.a[p] = (x + t8) % 1000003
        \\    c.b[q] = (y + t9) % 1000003
        \\    return acc + t7 + t9
        \\end
        \\local function touch_mut()
        \\    mut = mut + 1
        \\    return mut
        \\end
        \\local acc = 0
        \\for i = 1, n do
        \\    acc = big_step(ctx, i, acc)
        \\end
        \\print(acc, touch_mut())
    ;
    var r = try testAnalyze(std.testing.allocator, src, 65536);
    defer r.arena.deinit();

    // `m = 256` is an immutable constant upvalue of `big_step`, while `mut` in `touch_mut` is mutated -> null
    try expect(r.prog.protos.len >= 3);
    var found_m_const = false;
    for (r.prog.protos[1].upval_const_i64) |uc| {
        if (uc != null and uc.? == 256) found_m_const = true;
    }
    try expect(found_m_const);
    for (r.prog.protos[2].upval_const_i64) |uc| {
        try expect(uc == null);
    }

    // Second loop (`for i = 1, n`) calls `big_step` (>96 ops, <=160 ops): must NOT mark has_out_of_line_call,
    // must hoist BOTH `ctx.a` and `ctx.b` as written field-arrays, and pin invariant `ctx` (m_table)!
    try expect(r.plans.scalar_plans.len >= 2);
    const sp = r.plans.scalar_plans[r.plans.scalar_plans.len - 1];
    try expect(!sp.has_out_of_line_call);
    var written_field_arrs: usize = 0;
    for (sp.hoisted_arrs[0..sp.hoisted_arr_count]) |ha| {
        if (ha.field_str_id != 0 and ha.is_written) written_field_arrs += 1;
    }
    try expectEqual(@as(usize, 2), written_field_arrs);
    // Verify invariant table pinning when a free GPR pin slot is available (e.g. `st.s = st.s + i`)
    const src_tbl_pin =
        \\local st = { s = 0 }
        \\for i = 1, 100 do
        \\    st.s = st.s + i
        \\end
        \\print(st.s)
    ;
    var r2 = try testAnalyze(std.testing.allocator, src_tbl_pin, 65536);
    defer r2.arena.deinit();
    try expect(r2.plans.scalar_plans.len >= 1);
    const sp2 = r2.plans.scalar_plans[0];
    var pinned_tbl = false;
    for (0..sp2.pinned_count) |pi| {
        if (sp2.pinned_tags[pi] == ef.tag_table) pinned_tbl = true;
    }
    try expect(pinned_tbl);
}

test "freeze6: loop versioning, alias disqualification, dead arg temps, spine const fold" {
    // 1. Spine-dominator const fold after `tonumber(arg[1]) or ...` into `{ m = m }`,
    //    plus loop versioning (`ver_arr_mask != 0`, `ver_checks` non-empty) across inlined helper
    //    with a forward if/else between index computation and array writes, and dead arg temps
    //    excluded from pinned GPRs so versioned buf pointers get r14/r15.
    const src_ver =
        \\local n = math.floor(tonumber(arg[1]) or 200)
        \\local m = 256
        \\local a = {}
        \\local b = {}
        \\for i = 1, m do
        \\    a[i] = i * 3
        \\    b[i] = i * 5
        \\end
        \\local ctx = { a = a, b = b, m = m, k = 7 }
        \\local function step(c, idx, acc)
        \\    local p = (idx % c.m) + 1
        \\    local q = ((idx * 3 + c.k) % c.m) + 1
        \\    local x = c.a[p]
        \\    local y = c.b[q]
        \\    local adj = 0
        \\    if (idx & 1) == 0 then
        \\        adj = x + y
        \\    else
        \\        adj = x - y
        \\    end
        \\    c.a[p] = adj + c.k
        \\    c.b[q] = adj - c.k
        \\    return acc + adj
        \\end
        \\local acc = 0
        \\for i = 1, n do
        \\    acc = step(ctx, i, acc)
        \\end
        \\print(acc, a[1], b[m])
    ;
    var r = try testAnalyze(std.testing.allocator, src_ver, 65536);
    defer r.arena.deinit();

    // `ctx.m` must fold to exact constant 256 via spine-dominator `imm_const_i64`
    var found_ctx_m = false;
    for (r.prog.sites) |ts| {
        for (ts.fields) |f| {
            if (f.const_state == .exact_i64 and f.const_i64 == 256) found_ctx_m = true;
        }
    }
    try expect(found_ctx_m);

    // Hot loop must version BOTH hoisted field arrays `ctx.a` and `ctx.b`
    try expect(r.plans.scalar_plans.len >= 2);
    const sp = r.plans.scalar_plans[r.plans.scalar_plans.len - 1];
    try expect(sp.ver_arr_mask != 0);
    try expect(sp.ver_check_count >= 2);
    var ver_count: usize = 0;
    for (sp.hoisted_arrs[0..sp.hoisted_arr_count]) |ha| {
        if (ha.ver_mode != 0) ver_count += 1;
    }
    try expectEqual(@as(usize, 2), ver_count);
    // Dead pre-inline arg temp slots must not consume all 3 GPR pin slots (leaving >= 1 for buf_gp)
    try expect(sp.pinned_count <= 2);

    // 2. Alias disqualification: when an unversioned write aliases a hoisted array, it must NOT be versioned.
    const src_alias =
        \\local a = {}
        \\for i = 1, 32 do a[i] = i end
        \\local b = a
        \\local s = 0
        \\for i = 1, 32 do
        \\    s = s + a[i]
        \\    b[i + 1] = i * 2.5
        \\end
        \\print(s, a[32])
    ;
    var ra = try testAnalyze(std.testing.allocator, src_alias, 65536);
    defer ra.arena.deinit();
    try expect(ra.plans.scalar_plans.len >= 2);
    const spa = ra.plans.scalar_plans[ra.plans.scalar_plans.len - 1];
    // `a` shares table site with `b`, and `b[i + 1] = i * 2.5` is a dynamic/float unversioned write
    // that can reallocate/demote the array -> `a` must not be versioned.
    for (spa.hoisted_arrs[0..spa.hoisted_arr_count]) |ha| {
        if (ha.ver_mode == 1) {
            return error.UnexpectedVersionedAliasedArray;
        }
    }
}
