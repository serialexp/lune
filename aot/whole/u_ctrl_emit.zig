//! Stratum 6f: Control Flow, Compare-and-Branch, Exact Numeric `for`, and Returns.
//!
//! Zero horizontal imports within Stratum 6 (imports only Strata 0..4).
//! Implements:
//!   * `jmp`, `jmp_if_false`, `jmp_if_true`, `jmp_if_not_nil`, `loop`.
//!   * `jeq`, `jeq_p`, `jeq_s`, `jeq_n`, `jlt`, `jle`, `jgt`, `jge`,
//!     `jlt_k`, `jle_k`, `jgt_k`, `jge_k` (exact Lua 5.4 / IEEE-754 NaN polarity).
//!   * G8 exact numeric `for_prep` / `for_loop` matching `src/arith.zig` and
//!     `src/interp.zig` (`forStepIsZero`, `forFirstIndex`, `forWithin`,
//!     overflow-safe signed int step, mixed int/float, NaN, `-0.0`).
//!   * `ret` / `halt` (fixed count & open `all_results`, plus main-chunk `exit_ok`).

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const value = @import("../../src/value.zig");
const String = @import("../../src/string.zig").String;
const cfg = @import("u_cfg.zig");
const proof = @import("u_proof.zig");
const layout = @import("u_layout.zig");
const plan = @import("u_plan.zig");
const cache = @import("u_cache.zig");

const CheckedAsm = cache.CheckedAsm;
const Reg = cache.Reg;
const Label = cache.Label;
const RtLabels = cache.RtLabels;
const Ctx = layout.Ctx;

fn jumpTarget(pc: u32, aux: i32) u32 {
    const next_pc: i64 = @as(i64, @intCast(pc)) + 1 + @as(i64, aux);
    return @intCast(next_pc);
}

fn loadConstVal(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    rtl: *const RtLabels,
    v: value.Value,
    dst_val: Reg,
    dst_tag: Reg,
) !void {
    switch (v.tag) {
        .nil => {
            try a.xorRegReg(dst_val, dst_val);
            try a.xorRegReg(dst_tag, dst_tag);
        },
        .boolean => {
            try a.movRegImm32(dst_val, if (v.asBool()) 1 else 0);
            try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.boolean));
        },
        .int => {
            try a.movRegImm64(dst_val, v.asInt());
            try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.int));
        },
        .float => {
            const bits: u64 = @bitCast(v.asFloat());
            try a.movRegImm64(dst_val, @bitCast(bits));
            try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.float));
        },
        .heap_ref => {
            if (v.heapType() != .string) {
                try a.xorRegReg(dst_val, dst_val);
                try a.xorRegReg(dst_tag, dst_tag);
                return;
            }
            const s = String.fromHeader(v.asHeap());
            const sid = prog.string_map.get(s.bytes()) orelse 0;
            try a.leaRip(dst_val, rtl.str_labels[sid]);
            try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.string));
        },
        .row_view => {
            try a.xorRegReg(dst_val, dst_val);
            try a.xorRegReg(dst_tag, dst_tag);
        },
    }
}

fn emitPolyCmpBranch(
    a: *CheckedAsm,
    rtl: *RtLabels,
    f: *const cfg.FuncCfg,
    pc: u32,
    rel_code: u32, // 0=eq, 1=lt, 2=le
    on_true: bool,
    target: Label,
) !void {
    const line = cfg.Program.lineOf(f.proto, pc);
    try a.movRegImm32(.rdi, rel_code);
    try a.callLabelPreserveXmm8To11(rtl.poly_cmp);
    // poly_cmp returns: rax = 0/1, r9 = 0 ok / 1 bad comparison
    if (rel_code != 0) {
        const cmp_ok = try a.preserveLabel();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, cmp_ok);
        try a.movRegReg(.rdi, .rdx);
        try a.movRegReg(.rsi, .r8);
        const f_lbl = try rtl.addCmpFaultStub(a, line, f.id);
        try a.jmp(f_lbl);
        try a.bindLabel(cmp_ok);
    }
    try a.testRegReg(.rax, .rax);
    try a.jcc(if (on_true) .ne else .e, target);
}

fn emitForPrep(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
    pc_labels: []const Label,
) !void {
    const line = cfg.Program.lineOf(f.proto, pc);
    const skip_pc = jumpTarget(pc, ins.aux) + 1;
    const skip_lbl = pc_labels[skip_pc];

    // Fast path: static pure-int (init, limit, step) with proven non-zero constant step
    if (pp.binop_mode == .int_fast) {
        if (pp.rhs_fact.const_kind == .int) {
            const step_const = pp.rhs_fact.const_i64;
            if (step_const != 0) {
                try cache.loadRegVal(a, f, fl, ins.a, .rax);
                try cache.loadRegVal(a, f, fl, ins.a + 1, .rcx);
                try a.cmpRegReg(.rax, .rcx);
                try a.jcc(if (step_const > 0) .g else .l, skip_lbl);
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .int, .r11);
                return;
            }
        }
    }

    // General exact Lua 5.4 / Mahina numeric `for_prep` (matches src/arith.zig + src/interp.zig)
    const err_init = try rtl.addFaultStub(a, "'for' initial value must be a number", line, f.id);
    const err_limit = try rtl.addFaultStub(a, "'for' limit must be a number", line, f.id);
    const err_step = try rtl.addFaultStub(a, "'for' step must be a number", line, f.id);
    const err_zero = try rtl.addFaultStub(a, "'for' step is zero", line, f.id);

    // 1. Validate init, limit, step are numbers (tag == int or tag == float)
    try cache.loadReg(a, f, fl, ins.a, .rax, .rcx);
    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
    const init_ok = try a.label();
    try a.jcc(.e, init_ok);
    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
    try a.jcc(.ne, err_init);
    try a.bindRawLabel(init_ok);

    try cache.loadReg(a, f, fl, ins.a + 1, .r8, .r9);
    try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.int));
    const lim_ok = try a.label();
    try a.jcc(.e, lim_ok);
    try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.float));
    try a.jcc(.ne, err_limit);
    try a.bindRawLabel(lim_ok);

    try cache.loadReg(a, f, fl, ins.a + 2, .rsi, .rdx);
    const step_is_float = try a.label();
    const step_checked = try a.label();
    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, step_is_float);
    // step is int: check != 0, record asc = (step > 0) in r10
    try a.testRegReg(.rsi, .rsi);
    try a.jcc(.e, err_zero);
    try a.xorRegReg(.r10, .r10);
    try a.cmpRegImm32(.rsi, 0);
    try a.setcc(.g, .r10);
    try a.jmp(step_checked);

    try a.bindRawLabel(step_is_float);
    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
    try a.jcc(.ne, err_step);
    // step is float: check step == 0.0 (zero or -0.0; NaN is NOT zero!)
    try a.movqXmmReg(cache.xmm0, .rsi);
    try a.xorpdRegReg(cache.xmm1, cache.xmm1);
    try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
    const fstep_nz = try a.label();
    try a.jcc(.p, fstep_nz); // NaN: not zero, asc = false (0)
    try a.jcc(.e, err_zero); // +0.0 or -0.0 -> step is zero!
    try a.bindRawLabel(fstep_nz);
    // asc = (step > 0.0) -> true iff a (above: CF=0, ZF=0, PF=0)!
    // Note: ucomisd sets ZF=1,PF=1,CF=1 on NaN, so `seta` is 0 on NaN and 1 iff step > 0.0!
    try a.xorRegReg(.r10, .r10);
    try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
    try a.setcc(.a, .r10);

    // If init is int and step is float -> promote init to float (`forFirstIndex`)
    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, step_checked);
    try a.cvtsi2sdRegReg(cache.xmm2, .rax);
    try a.movqRegXmm(.rax, cache.xmm2);
    try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.float));

    try a.bindRawLabel(step_checked);
    // Normalize float limit to exact i64 ONLY when `u_proof`/`u_plan` proved `for_norm_limit`
    // (init & step int, limit slot uncaptured). Keeps proof facts and runtime tags in 1-to-1 lockstep.
    if (pp.for_norm_limit) {
        const norm_done = try a.preserveLabel();
        const norm_desc = try a.preserveLabel();
        const asc_in_range = try a.preserveLabel();
        const desc_in_range = try a.preserveLabel();
        const norm_set_int = try a.preserveLabel();

        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, norm_done);
        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, norm_done);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, norm_done);

        try a.movqXmmReg(cache.xmm0, .r8);
        try a.ucomisdRegReg(cache.xmm0, cache.xmm0);
        try a.jcc(.p, skip_lbl); // NaN limit never enters

        try a.movRegImm64(.r11, @bitCast(@as(u64, 0x43E0_0000_0000_0000))); // +2^63
        try a.movqXmmReg(cache.xmm1, .r11);
        try a.movRegImm64(.rdi, @bitCast(@as(u64, 0xC3E0_0000_0000_0000))); // -2^63
        try a.movqXmmReg(cache.xmm2, .rdi);

        try a.testRegReg(.r10, .r10);
        try a.jcc(.e, norm_desc);

        // Ascending (step > 0): i <= L iff i <= floor(L)
        try a.ucomisdRegReg(cache.xmm0, cache.xmm2);
        try a.jcc(.b, skip_lbl); // L < -2^63 -> no i64 <= L
        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
        try a.jcc(.b, asc_in_range); // -2^63 <= L < +2^63
        try a.movRegImm64(.r8, std.math.maxInt(i64)); // L >= +2^63 -> every i64 <= L
        try a.jmp(norm_set_int);

        try a.bindLabel(asc_in_range);
        try a.roundsdRegReg(cache.xmm0, cache.xmm0, 9); // floor
        try a.cvttsd2siRegReg(.r8, cache.xmm0);
        try a.jmp(norm_set_int);

        // Descending (step < 0): L <= i iff ceil(L) <= i
        try a.bindLabel(norm_desc);
        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
        try a.jcc(.ae, skip_lbl); // L >= +2^63 -> no i64 >= L
        try a.ucomisdRegReg(cache.xmm0, cache.xmm2);
        try a.jcc(.a, desc_in_range); // -2^63 < L < +2^63
        try a.movRegImm64(.r8, std.math.minInt(i64)); // L <= -2^63 -> every i64 >= L
        try a.jmp(norm_set_int);

        try a.bindLabel(desc_in_range);
        try a.roundsdRegReg(cache.xmm0, cache.xmm0, 10); // ceil
        try a.cvttsd2siRegReg(.r8, cache.xmm0);

        try a.bindLabel(norm_set_int);
        try a.movRegImm32(.r9, @backingInt(cfg.ValTag.int));
        try cache.storeRegTagged(a, f, fl, ins.a + 1, .r8, .int, .r11);

        try a.bindLabel(norm_done);
    }
    // Normalize int limit to exact f64 (`f_floor` for asc / `f_ceil` for desc) when `for_norm_flt_limit`
    // is proved (float init or float step, limit slot uncaptured). Exact for ALL 2^64 i64 limits!
    if (pp.for_norm_flt_limit) {
        const flim_done = try a.preserveLabel();
        const not_2p63 = try a.preserveLabel();
        const flim_desc = try a.preserveLabel();
        const asc_neg = try a.preserveLabel();
        const desc_neg = try a.preserveLabel();
        const set_flim = try a.preserveLabel();

        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
        try a.jcc(.ne, flim_done);
        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, flim_done);

        try a.cvtsi2sdRegReg(cache.xmm0, .r8);
        try a.movqRegXmm(.r11, cache.xmm0);
        try a.movRegImm64(.rdi, @bitCast(@as(u64, 0x43E0_0000_0000_0000))); // +2^63
        try a.cmpRegReg(.r11, .rdi);
        try a.jcc(.ne, not_2p63);
        try a.testRegReg(.r10, .r10);
        try a.jcc(.e, set_flim);
        try a.subRegImm32(.r11, 1);
        try a.jmp(set_flim);

        try a.bindLabel(not_2p63);
        try a.cvttsd2siRegReg(.rdi, cache.xmm0);
        try a.cmpRegReg(.rdi, .r8);
        try a.jcc(.e, set_flim);
        try a.testRegReg(.r10, .r10);
        try a.jcc(.e, flim_desc);

        // Ascending (`step > 0`): want largest f64 <= r8 (`f_floor`)
        try a.cmpRegReg(.rdi, .r8);
        try a.jcc(.le, set_flim);
        try a.testRegReg(.r11, .r11);
        try a.jcc(.s, asc_neg);
        try a.subRegImm32(.r11, 1);
        try a.jmp(set_flim);
        try a.bindLabel(asc_neg);
        try a.addRegImm32(.r11, 1);
        try a.jmp(set_flim);

        // Descending (`step <= 0`): want smallest f64 >= r8 (`f_ceil`)
        try a.bindLabel(flim_desc);
        try a.cmpRegReg(.rdi, .r8);
        try a.jcc(.ge, set_flim);
        try a.testRegReg(.r11, .r11);
        try a.jcc(.s, desc_neg);
        try a.addRegImm32(.r11, 1);
        try a.jmp(set_flim);
        try a.bindLabel(desc_neg);
        try a.subRegImm32(.r11, 1);

        try a.bindLabel(set_flim);
        try a.movRegReg(.r8, .r11);
        try a.movRegImm32(.r9, @backingInt(cfg.ValTag.float));
        try cache.storeRegTagged(a, f, fl, ins.a + 1, .r8, .float, .r11);
        try a.bindLabel(flim_done);
    }
    // Now: (rax, rcx) = first, (r8, r9) = limit, r10 = asc (1 if step > 0 else 0).
    // Save first (rax, rcx) on stack across poly_cmp call!
    try a.push(.rax);
    try a.push(.rcx);
    const cmp_desc = try a.label();
    const do_cmp = try a.label();
    try a.testRegReg(.r10, .r10);
    try a.jcc(.e, cmp_desc);
    // Ascending: test first <= limit (rel = 2)
    try a.movRegReg(.rsi, .rax);
    try a.movRegReg(.rdx, .rcx);
    try a.movRegReg(.rcx, .r8);
    try a.movRegReg(.r8, .r9);
    try a.jmp(do_cmp);

    try a.bindRawLabel(cmp_desc);
    // Descending: test limit <= first (rel = 2)
    try a.movRegReg(.rsi, .r8);
    try a.movRegReg(.rdx, .r9);
    try a.movRegReg(.r8, .rcx);
    try a.movRegReg(.rcx, .rax);

    try a.bindRawLabel(do_cmp);
    try a.movRegImm32(.rdi, 2); // <=
    try a.callLabel(rtl.poly_cmp);
    try a.pop(.rcx); // first tag
    try a.pop(.r11); // first val
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, skip_lbl);

    // Publish first to R[a] and R[a+3]
    try cache.storeReg(a, f, fl, ins.a, .r11, .rcx, .r10);
    try cache.storeReg(a, f, fl, ins.a + 3, .r11, .rcx, .r10);
}

fn emitForLoop(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
    pc_labels: []const Label,
) !void {
    const body_pc = jumpTarget(pc, ins.aux);
    const body_lbl = pc_labels[body_pc];

    // Fast path: static pure-int (idx, limit, step) with proven non-zero constant step
    if (pp.binop_mode == .int_fast) {
        if (pp.rhs_fact.const_kind == .int) {
            const step_const = pp.rhs_fact.const_i64;
            if (step_const != 0 and step_const >= std.math.minInt(i32) and step_const <= std.math.maxInt(i32)) {
                if (pp.for_idx_unmodified and pp.for_idx_dead_on_exit and !f.reg_captured[ins.a + 3]) {
                    if (a.findCachedGpr(ins.a + 3)) |iv_idx| {
                        const lim_idx = if (!f.reg_captured[ins.a + 1]) a.findCachedGpr(ins.a + 1) else null;
                        const no_ovf_hoisted = (rtl.hoisted_fast_active and rtl.hoisted_fast_no_ovf_latch_pc != null and
                            rtl.hoisted_fast_no_ovf_latch_pc.? == pc and step_const >= -(1 << 30) and step_const <= (1 << 30));
                        const no_ovf_const = (pp.val_fact.const_kind == .int and
                            ((step_const > 0 and pp.val_fact.const_i64 <= std.math.maxInt(i64) - step_const) or
                                (step_const < 0 and pp.val_fact.const_i64 >= std.math.minInt(i64) - step_const)));
                        if (no_ovf_hoisted or no_ovf_const) {
                            // 3-instruction / 1-branch macro-fused backedge: `iv + step` is provably overflow-free.
                            try a.opPinnedGprImm32(iv_idx, 0, @intCast(step_const));
                            if (lim_idx) |li| {
                                try a.cmpRegReg(cache.physGpr(iv_idx), cache.physGpr(li));
                            } else {
                                try cache.loadRegVal(a, f, fl, ins.a + 1, .rcx);
                                try a.cmpRegReg(cache.physGpr(iv_idx), .rcx);
                            }
                            try a.jcc(if (step_const > 0) .le else .ge, body_lbl);
                            return;
                        }
                        const done_lbl = try a.preserveLabel();
                        if (step_const == 1 or step_const == -1) {
                            // For unit step ±1: `iv < limit` implies `iv + 1 <= limit <= INT64_MAX` (cannot overflow!);
                            // `iv > limit` implies `iv - 1 >= limit >= INT64_MIN` (cannot overflow!).
                            if (lim_idx) |li| {
                                try a.cmpRegReg(cache.physGpr(iv_idx), cache.physGpr(li));
                            } else {
                                try cache.loadRegVal(a, f, fl, ins.a + 1, .rcx);
                                try a.cmpRegReg(cache.physGpr(iv_idx), .rcx);
                            }
                            try a.jcc(if (step_const > 0) .ge else .le, done_lbl);
                            try a.opPinnedGprImm32(iv_idx, 0, @intCast(step_const));
                            try a.jmp(body_lbl);
                            try a.bindLabel(done_lbl);
                            return;
                        }
                        try a.opPinnedGprImm32(iv_idx, 0, @intCast(step_const));
                        try a.jcc(.o, done_lbl);
                        if (lim_idx) |li| {
                            try a.cmpRegReg(cache.physGpr(iv_idx), cache.physGpr(li));
                        } else {
                            try cache.loadRegVal(a, f, fl, ins.a + 1, .rcx);
                            try a.cmpRegReg(cache.physGpr(iv_idx), .rcx);
                        }
                        try a.jcc(if (step_const > 0) .le else .ge, body_lbl);
                        try a.bindLabel(done_lbl);
                        return;
                    }
                }
                const done_lbl = try a.preserveLabel();
                const src_idx: u16 = if (pp.for_idx_unmodified) ins.a + 3 else ins.a;
                try cache.loadRegVal(a, f, fl, src_idx, .rax);
                try a.addRegImm32(.rax, @intCast(step_const));
                try a.jcc(.o, done_lbl);
                try cache.loadRegVal(a, f, fl, ins.a + 1, .rcx);
                try a.cmpRegReg(.rax, .rcx);
                try a.jcc(if (step_const > 0) .g else .l, done_lbl);
                if (!pp.for_idx_unmodified) {
                    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                }
                try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .int, .r11);
                try a.jmp(body_lbl);
                try a.bindLabel(done_lbl);
                return;
            }
        }
        // Pure-int variable step (guaranteed non-zero by `for_prep`)
        const done_lbl = try a.preserveLabel();
        const desc_lbl = try a.preserveLabel();
        const src_idx: u16 = if (pp.for_idx_unmodified) ins.a + 3 else ins.a;
        try cache.loadRegVal(a, f, fl, src_idx, .rax);
        try cache.loadRegVal(a, f, fl, ins.a + 2, .rsi);
        try a.addRegReg(.rax, .rsi);
        try a.jcc(.o, done_lbl);
        try cache.loadRegVal(a, f, fl, ins.a + 1, .rcx);
        try a.testRegReg(.rsi, .rsi);
        try a.jcc(.l, desc_lbl);
        try a.cmpRegReg(.rax, .rcx);
        try a.jcc(.g, done_lbl);
        if (!pp.for_idx_unmodified) {
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
        }
        try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .int, .r11);
        try a.jmp(body_lbl);
        try a.bindLabel(desc_lbl);
        try a.cmpRegReg(.rcx, .rax);
        try a.jcc(.g, done_lbl);
        if (!pp.for_idx_unmodified) {
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
        }
        try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .int, .r11);
        try a.jmp(body_lbl);
        try a.bindLabel(done_lbl);
        return;
    }

    // Fast path 2: static pure-float `(idx, limit)` with pure float/int `step` (100% NaN-safe SSE2!).
    if (pp.binop_mode == .float_fast) {
        const const_step_f64: ?f64 = blk_csf: {
            if (pp.rhs_fact.const_kind == .float) {
                const sf = pp.rhs_fact.const_f64;
                if (std.math.isFinite(sf) and sf != 0.0) break :blk_csf sf;
            } else if (pp.rhs_fact.const_kind == .int) {
                const si = pp.rhs_fact.const_i64;
                if (si != 0 and si >= -(1 << 53) and si <= (1 << 53)) break :blk_csf @floatFromInt(si);
            }
            break :blk_csf null;
        };
        if (const_step_f64) |step_f| {
            const step_k = try a.constF64(@bitCast(step_f));
            if (pp.for_idx_unmodified and pp.for_idx_dead_on_exit and !f.reg_captured[ins.a + 3]) {
                if (a.findCachedXmm(ins.a + 3)) |iv_x| {
                    try a.movsdRegRip(cache.xmm0, step_k);
                    try a.opPinnedXmm(iv_x, 0, cache.xmm0);
                    const lim_xmm: cache.Reg = if (!f.reg_captured[ins.a + 1]) blk_lx: {
                        if (a.findCachedXmm(ins.a + 1)) |lx| break :blk_lx cache.physXmm(lx);
                        try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm1, .r11);
                        break :blk_lx cache.xmm1;
                    } else blk_lx2: {
                        try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm1, .r11);
                        break :blk_lx2 cache.xmm1;
                    };
                    // On NaN, `ucomisd` sets CF=1 so `jae` (CF==0) is NEVER taken -> 100% NaN-safe!
                    if (step_f > 0.0) {
                        try a.ucomisdRegReg(lim_xmm, cache.physXmm(iv_x));
                    } else {
                        try a.ucomisdRegReg(cache.physXmm(iv_x), lim_xmm);
                    }
                    try a.jcc(.ae, body_lbl);
                    return;
                }
            }
            const done_lbl = try a.preserveLabel();
            const src_idx: u16 = if (pp.for_idx_unmodified) ins.a + 3 else ins.a;
            try cache.loadRegF64(a, f, fl, src_idx, cache.xmm0, .r11);
            try a.movsdRegRip(cache.xmm1, step_k);
            try a.addsdRegReg(cache.xmm0, cache.xmm1);
            try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm2, .r11);
            if (step_f > 0.0) {
                try a.ucomisdRegReg(cache.xmm2, cache.xmm0);
            } else {
                try a.ucomisdRegReg(cache.xmm0, cache.xmm2);
            }
            try a.jcc(.b, done_lbl);
            try a.movqRegXmm(.rax, cache.xmm0);
            if (!pp.for_idx_unmodified) {
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
            }
            try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .float, .r11);
            try a.jmp(body_lbl);
            try a.bindLabel(done_lbl);
            return;
        }
        // Pure-float variable step (`step` is pure float or pure int)
        const done_lbl = try a.preserveLabel();
        const desc_lbl = try a.preserveLabel();
        const src_idx: u16 = if (pp.for_idx_unmodified) ins.a + 3 else ins.a;
        try cache.loadRegF64(a, f, fl, src_idx, cache.xmm0, .r11);
        if (pp.rhs_fact.isPureFloat()) {
            try cache.loadRegF64(a, f, fl, ins.a + 2, cache.xmm1, .r11);
        } else {
            try cache.loadRegVal(a, f, fl, ins.a + 2, .rax);
            try a.cvtsi2sdRegReg(cache.xmm1, .rax);
        }
        try a.addsdRegReg(cache.xmm0, cache.xmm1);
        try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm2, .r11);
        try a.xorpdRegReg(cache.xmm3, cache.xmm3);
        try a.ucomisdRegReg(cache.xmm1, cache.xmm3);
        try a.jcc(.be, desc_lbl); // step <= 0.0 or NaN
        try a.ucomisdRegReg(cache.xmm2, cache.xmm0);
        try a.jcc(.b, done_lbl);
        try a.movqRegXmm(.rax, cache.xmm0);
        if (!pp.for_idx_unmodified) {
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
        }
        try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .float, .r11);
        try a.jmp(body_lbl);
        try a.bindLabel(desc_lbl);
        try a.ucomisdRegReg(cache.xmm0, cache.xmm2);
        try a.jcc(.b, done_lbl);
        try a.movqRegXmm(.rax, cache.xmm0);
        if (!pp.for_idx_unmodified) {
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
        }
        try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .float, .r11);
        try a.jmp(body_lbl);
        try a.bindLabel(done_lbl);
        return;
    }

    // General exact Lua 5.4 / Mahina numeric `for_loop`
    const done_lbl = try a.preserveLabel();
    const flt_step = try a.preserveLabel();
    const int_limit_poly = try a.preserveLabel();

    try cache.loadReg(a, f, fl, ins.a, .rax, .rcx); // idx
    try cache.loadReg(a, f, fl, ins.a + 2, .rsi, .rdx); // step
    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, flt_step);
    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, flt_step);

    // Int idx + Int step (overflow-safe!)
    try a.addRegReg(.rax, .rsi);
    try a.jcc(.o, done_lbl); // signed overflow ends loop cleanly
    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);

    try cache.loadReg(a, f, fl, ins.a + 1, .r8, .r9); // limit
    try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, int_limit_poly);
    // All-int comparison
    const int_desc = try a.preserveLabel();
    try a.cmpRegImm32(.rsi, 0);
    try a.jcc(.le, int_desc);
    try a.cmpRegReg(.rax, .r8);
    try a.jcc(.g, done_lbl);
    try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .int, .r11);
    try a.jmp(body_lbl);

    try a.bindLabel(int_desc);
    try a.cmpRegReg(.r8, .rax);
    try a.jcc(.g, done_lbl);
    try cache.storeRegTagged(a, f, fl, ins.a + 3, .rax, .int, .r11);
    try a.jmp(body_lbl);

    // Int idx with float limit: use exact poly_cmp!
    try a.bindLabel(int_limit_poly);
    try a.push(.rax); // save new int idx
    const ilp_desc = try a.label();
    const ilp_call = try a.label();
    try a.cmpRegImm32(.rsi, 0);
    try a.jcc(.le, ilp_desc);
    // asc: idx <= limit
    try a.movRegReg(.rsi, .rax);
    try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
    try a.movRegReg(.rcx, .r8);
    try a.movRegReg(.r8, .r9);
    try a.jmp(ilp_call);
    try a.bindRawLabel(ilp_desc);
    // desc: limit <= idx
    try a.movRegReg(.rsi, .r8);
    try a.movRegReg(.rdx, .r9);
    try a.movRegReg(.rcx, .rax);
    try a.movRegImm32(.r8, @backingInt(cfg.ValTag.int));
    try a.bindRawLabel(ilp_call);
    try a.movRegImm32(.rdi, 2);
    try a.callLabel(rtl.poly_cmp);
    try a.pop(.r11);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, done_lbl);
    try cache.storeRegTagged(a, f, fl, ins.a + 3, .r11, .int, .r10);
    try a.jmp(body_lbl);

    // Float idx (or mixed float idx + int step): idx += float(step)
    try a.bindLabel(flt_step);
    // Convert idx (rax, rcx) to xmm0
    const idx_already_f = try a.label();
    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
    try a.jcc(.e, idx_already_f);
    try a.cvtsi2sdRegReg(cache.xmm0, .rax);
    const idx_ready = try a.label();
    try a.jmp(idx_ready);
    try a.bindRawLabel(idx_already_f);
    try a.movqXmmReg(cache.xmm0, .rax);
    try a.bindRawLabel(idx_ready);

    // Convert step (rsi, rdx) to xmm1
    const stp_already_f = try a.label();
    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
    try a.jcc(.e, stp_already_f);
    try a.cvtsi2sdRegReg(cache.xmm1, .rsi);
    const stp_ready = try a.label();
    try a.jmp(stp_ready);
    try a.bindRawLabel(stp_already_f);
    try a.movqXmmReg(cache.xmm1, .rsi);
    try a.bindRawLabel(stp_ready);

    // idx = idx + step
    try a.addsdRegReg(cache.xmm0, cache.xmm1);
    try a.movqRegXmm(.rax, cache.xmm0);
    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);

    // asc = (step > 0.0) in r10
    try a.xorpdRegReg(cache.xmm2, cache.xmm2);
    try a.xorRegReg(.r10, .r10);
    try a.ucomisdRegReg(cache.xmm1, cache.xmm2);
    try a.setcc(.a, .r10);

    // Compare new float idx (rax) vs limit (r8, r9) via poly_cmp (exact for float/int limit & NaN!)
    try cache.loadReg(a, f, fl, ins.a + 1, .r8, .r9);
    try a.push(.rax);
    const flt_desc = try a.label();
    const flt_call = try a.label();
    try a.testRegReg(.r10, .r10);
    try a.jcc(.e, flt_desc);
    // asc: idx <= limit
    try a.movRegReg(.rsi, .rax);
    try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
    try a.movRegReg(.rcx, .r8);
    try a.movRegReg(.r8, .r9);
    try a.jmp(flt_call);
    try a.bindRawLabel(flt_desc);
    // desc: limit <= idx
    try a.movRegReg(.rsi, .r8);
    try a.movRegReg(.rdx, .r9);
    try a.movRegReg(.rcx, .rax);
    try a.movRegImm32(.r8, @backingInt(cfg.ValTag.float));
    try a.bindRawLabel(flt_call);
    try a.movRegImm32(.rdi, 2);
    try a.callLabel(rtl.poly_cmp);
    try a.pop(.r11);
    try a.testRegReg(.rax, .rax);
    try a.jcc(.e, done_lbl);
    try cache.storeRegTagged(a, f, fl, ins.a + 3, .r11, .float, .r10);
    try a.jmp(body_lbl);

    try a.bindLabel(done_lbl);
}

fn emitRet(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *const RtLabels,
    pc: u32,
    ins: bc.Instr,
    saves_callee_regs: bool,
) !void {
    _ = saves_callee_regs;
    // Main chunk return exits cleanly (flushes stdout & releases all arenas/mmaps)
    if (f.id == 0) {
        try a.flushAll();
        try a.jmp(rtl.exit_ok);
        return;
    }

    if (ins.b != bc.all_results) {
        const nres: u32 = ins.b;
        if (nres == 0) {
            a.discardAllForReturn();
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            if (rtl.cur_needs_all_res) {
                try a.movMemImm32(.r12, Ctx.ALL_RES_COUNT, 0);
            }
        } else if (nres == 1) {
            // Read directly from live eph_xmm/eph_gpr/pins BEFORE discarding dead frame state (zero spill+reload stall!).
            switch (rtl.cur_direct_ret_kind) {
                1 => {
                    try cache.loadRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                    a.discardAllForReturn();
                },
                3 => {
                    try cache.loadRegVal(a, f, fl, ins.a, .rax);
                    a.discardAllForReturn();
                },
                else => {
                    // `_start` guarantees `ALL_RES_CAP >= 16` forever -> zero call, zero reload stall!
                    try cache.loadRegTyped(a, f, fl, ins.a, pp.lhs_fact.singleTag(), .rax, .rdx);
                    a.discardAllForReturn();
                    if (rtl.cur_needs_all_res) {
                        try a.movRegMem(.r10, .r12, Ctx.ALL_RES_PTR);
                        try a.movMemReg(.r10, 0, .rax);
                        try a.movMemReg(.r10, 8, .rdx);
                        try a.movMemImm32(.r12, Ctx.ALL_RES_COUNT, 1);
                    }
                },
            }
        } else if (nres == 2 and rtl.cur_direct_ret_kind == 2) {
            // Direct 2-float return in `(xmm0, xmm1)` with ZERO `ALL_RES_PTR` traffic!
            try cache.loadRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
            try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm1, .r11);
            a.discardAllForReturn();
        } else {
            if (nres > 16) {
                try a.flushAll();
                try a.movRegImm32(.rdi, nres);
                try a.callLabel(rtl.ensure_all_res);
                try a.movRegReg(.r10, .rax);
            } else {
                try a.movRegMem(.r10, .r12, Ctx.ALL_RES_PTR);
            }
            var k: u16 = 1;
            while (k < ins.b) : (k += 1) {
                try cache.loadReg(a, f, fl, ins.a + k, .rax, .rcx);
                const off: i32 = @intCast(@as(u32, k) * 16);
                try a.movMemReg(.r10, off, .rax);
                try a.movMemReg(.r10, off + 8, .rcx);
            }
            // Load result 0 last directly into `(rax, rdx)` (zero store-to-load reload stall!)
            try cache.loadReg(a, f, fl, ins.a, .rax, .rdx);
            a.discardAllForReturn();
            try a.movMemReg(.r10, 0, .rax);
            try a.movMemReg(.r10, 8, .rdx);
            try a.movMemImm32(.r12, Ctx.ALL_RES_COUNT, @intCast(nres));
        }
    } else if (!rtl.cur_needs_all_res and pc > 0 and plan.isZeroPrefixOpenTailCall(f, fl, pc - 1)) {
        // Zero-prefix open tail-call return (`return f(...)`) when caller only wants `<= 1` result:
        // skip `ALL_RES_PTR`/`ALL_RES_COUNT`/`SCRATCH_0` entirely and return slot 0 directly!
        switch (rtl.cur_direct_ret_kind) {
            1 => {
                try cache.loadRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                a.discardAllForReturn();
            },
            3 => {
                try cache.loadRegVal(a, f, fl, ins.a, .rax);
                a.discardAllForReturn();
            },
            else => {
                try cache.loadRegTyped(a, f, fl, ins.a, pp.lhs_fact.singleTag(), .rax, .rdx);
                a.discardAllForReturn();
            },
        }
    } else {
        try a.flushAll();
        // Open return: prefix regs `ins.a .. ALL_RES_BASE` + tail `ALL_RES_PTR[0 .. ALL_RES_COUNT]`.
        // Sync any captured local registers in `ins.a .. f.num_regs` into their canonical frame slots
        // so `prep_all_res_args` can copy prefix values uniformly and reuse `ALL_RES_PTR` in-place
        // via `ensure_all_res` (O(1) flat RSS and `ALL_RES_CAP >= 16` preserved forever).
        {
            var cr: u16 = ins.a;
            while (cr < f.num_regs) : (cr += 1) {
                if (!f.reg_captured[cr]) continue;
                const cidx = f.reg_cell_idx[cr].?;
                try a.movRegMem(.r11, .rbp, fl.cellPtrOff(cidx));
                try a.movRegMem(.rax, .r11, 0);
                try a.movRegMem(.rdx, .r11, 8);
                try a.movMemReg(.rbp, fl.regPayloadOff(cr), .rax);
                try a.movMemReg(.rbp, fl.regTagOff(cr), .rdx);
            }
        }
        try a.leaRegMem(.rdi, .rbp, fl.regPayloadOff(ins.a));
        try a.movRegImm32(.rsi, ins.a);
        try a.callLabel(rtl.prep_all_res_args); // rsi = ALL_RES_PTR, rdx = total
        try a.movMemReg(.r12, Ctx.ALL_RES_COUNT, .rdx);
        // Load result 0 (or nil if count == 0) into (rax, rdx)
        try a.xorRegReg(.rax, .rax);
        const empty_res = try a.label();
        try a.testRegReg(.rdx, .rdx);
        try a.jcc(.e, empty_res);
        try a.movRegMem(.rax, .rsi, 0);
        try a.movRegMem(.rdx, .rsi, 8);
        try a.bindRawLabel(empty_res);
    }

    // Release owned children of stack tables, loop-local factory drop slots, and stack table buffers
    if (fl.stack_owns_offs.len > 0 or fl.all_drop_offs.len > 0 or fl.stack_dyn_offs.len > 0) {
        try a.push(.rax);
        try a.push(.rdx);
        for (fl.stack_owns_offs) |soff| {
            try a.leaRegMem(.rdi, .rbp, soff);
            try a.callLabel(rtl.tbl_drop_children);
        }
        for (fl.all_drop_offs) |doff| {
            try a.movRegMem(.rdi, .rbp, doff);
            try a.movMemImm32(.rbp, doff, 0);
            try a.callLabel(rtl.tbl_drop);
        }
        for (fl.stack_dyn_offs) |soff| {
            try a.movRegMem(.rdi, .rbp, soff + layout.Tbl.DATA_PTR);
            try a.movRegMem(.rsi, .rbp, soff + layout.Tbl.DYN_NODE_PTR);
            try a.movRegMem32(.rdx, .rbp, soff + layout.Tbl.SCHEMA_ID);
            try a.callLabel(rtl.buf_free);
        }
        try a.pop(.rdx);
        try a.pop(.rax);
    }

    // Epilogue: decrement CALL_DEPTH and REG_SLOTS (only when not statically bounded), restore used callee-saved GPRs.
    if (!rtl.cur_bounded_stack) {
        try a.movRegMem(.rcx, .r12, Ctx.CALL_DEPTH);
        try a.subRegImm32(.rcx, 1);
        try a.movMemReg(.r12, Ctx.CALL_DEPTH, .rcx);
        try a.movRegMem(.rcx, .r12, Ctx.REG_SLOTS);
        try a.subRegImm32(.rcx, @intCast(f.num_regs));
        try a.movMemReg(.r12, Ctx.REG_SLOTS, .rcx);
    }

    if ((rtl.cur_saved_callee_mask & 0b0001) != 0) try a.movRegMem(.rbx, .rbp, layout.FrameHdr.SAVED_RBX);
    if ((rtl.cur_saved_callee_mask & 0b0010) != 0) try a.movRegMem(.r13, .rbp, layout.FrameHdr.SAVED_R13);
    if ((rtl.cur_saved_callee_mask & 0b0100) != 0) try a.movRegMem(.r14, .rbp, layout.FrameHdr.SAVED_R14);
    if ((rtl.cur_saved_callee_mask & 0b1000) != 0) try a.movRegMem(.r15, .rbp, layout.FrameHdr.SAVED_R15);
    try a.movRegReg(.rsp, .rbp);
    try a.pop(.rbp);
    try a.ret();
}

/// Emits control-flow, comparison-branch, numeric `for`, and `ret`/`halt` instructions.
/// Returns `true` if handled, `false` otherwise.
pub fn emit(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
    pc_labels: []const Label,
    saves_callee_regs: bool,
) !bool {
    switch (ins.op) {
        .loop => return true,

        .jmp => {
            const tgt = jumpTarget(pc, ins.aux);
            try a.jmp(pc_labels[tgt]);
            return true;
        },

        .jmp_if_false, .jmp_if_true => {
            const tgt = jumpTarget(pc, ins.aux);
            if (pp.lhs_fact.isPureBool()) {
                const br_opt = cache.findRegGpr(a, f, fl, ins.a);
                const br = br_opt orelse blk_b: {
                    try cache.loadRegVal(a, f, fl, ins.a, .rax);
                    break :blk_b .rax;
                };
                try a.testRegReg(br, br);
                if (br_opt != null) a.consumeRead(ins.a);
                try a.jcc(if (ins.op == .jmp_if_true) .ne else .e, pc_labels[tgt]);
                return true;
            }
            if (pp.lhs_fact.tags != 0 and (pp.lhs_fact.tags & proof.TAG_BOOL) == 0) {
                if ((pp.lhs_fact.tags & proof.TAG_NIL) == 0) {
                    if (ins.op == .jmp_if_true) try a.jmp(pc_labels[tgt]);
                    return true;
                }
                try cache.loadReg(a, f, fl, ins.a, .rax, .rcx);
                try a.testRegReg(.rcx, .rcx);
                try a.jcc(if (ins.op == .jmp_if_true) .ne else .e, pc_labels[tgt]);
                return true;
            }
            try cache.loadReg(a, f, fl, ins.a, .rax, .rcx);
            // Falsy iff tag == nil (0) OR (tag == boolean (3) AND val == 0)
            const is_false = try a.preserveLabel();
            const is_true = try a.preserveLabel();
            const done = try a.preserveLabel();
            try a.testRegReg(.rcx, .rcx);
            try a.jcc(.e, is_false);
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.boolean));
            try a.jcc(.ne, is_true);
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, is_false);

            try a.bindLabel(is_true);
            if (ins.op == .jmp_if_true) {
                try a.jmp(pc_labels[tgt]);
            }
            try a.jmp(done);

            try a.bindLabel(is_false);
            if (ins.op == .jmp_if_false) {
                try a.jmp(pc_labels[tgt]);
            }
            try a.bindLabel(done);
            return true;
        },

        .jmp_if_not_nil => {
            const tgt = jumpTarget(pc, ins.aux);
            if (pp.lhs_fact.tags != 0 and (pp.lhs_fact.tags & proof.TAG_NIL) == 0) {
                try a.jmp(pc_labels[tgt]);
                return true;
            }
            try cache.loadReg(a, f, fl, ins.a, .rax, .rcx);
            try a.testRegReg(.rcx, .rcx);
            try a.jcc(.ne, pc_labels[tgt]);
            return true;
        },

        .jeq => {
            const tgt = pc_labels[jumpTarget(pc, ins.aux)];
            const on_true = (ins.a & bc.cmp_on_true) != 0;
            if (pp.binop_mode == .int_fast) {
                const lr_opt = cache.findRegGpr(a, f, fl, ins.b);
                const rr_opt = cache.findRegGpr(a, f, fl, ins.c);
                const lr = lr_opt orelse blk_l: {
                    const tmp: Reg = if (rr_opt != null and rr_opt.? == .rax) .r10 else .rax;
                    try cache.loadRegVal(a, f, fl, ins.b, tmp);
                    break :blk_l tmp;
                };
                const rr = rr_opt orelse blk_r: {
                    const tmp: Reg = if (lr == .rcx) .r10 else .rcx;
                    try cache.loadRegVal(a, f, fl, ins.c, tmp);
                    break :blk_r tmp;
                };
                try a.cmpRegReg(lr, rr);
                if (lr_opt != null) a.consumeRead(ins.b);
                if (rr_opt != null) a.consumeRead(ins.c);
                try a.jcc(if (on_true) .e else .ne, tgt);
                return true;
            }
            try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
            try cache.loadReg(a, f, fl, ins.c, .rcx, .r8);
            try emitPolyCmpBranch(a, rtl, f, pc, 0, on_true, tgt);
            return true;
        },

        .jeq_p => {
            const tgt = pc_labels[jumpTarget(pc, ins.aux)];
            const on_true = (ins.a & bc.cmp_on_true) != 0;
            const prim: bc.Prim = @fromBackingInt(@intCast(ins.c));
            if (prim == .nil and pp.lhs_fact.tags != 0 and (pp.lhs_fact.tags & proof.TAG_NIL) == 0) {
                if (!on_true) try a.jmp(tgt);
                return true;
            }
            if (pp.lhs_fact.isPureBool() and (prim == .true or prim == .false)) {
                const br_opt = cache.findRegGpr(a, f, fl, ins.b);
                const br = br_opt orelse blk_bp: {
                    try cache.loadRegVal(a, f, fl, ins.b, .rax);
                    break :blk_bp .rax;
                };
                try a.testRegReg(br, br);
                if (br_opt != null) a.consumeRead(ins.b);
                const jump_on_nz = (prim == .true) == on_true;
                try a.jcc(if (jump_on_nz) .ne else .e, tgt);
                return true;
            }
            try cache.loadReg(a, f, fl, ins.b, .rax, .rcx);
            switch (prim) {
                .nil => {
                    try a.testRegReg(.rcx, .rcx);
                    try a.jcc(if (on_true) .e else .ne, tgt);
                },
                .false, .true => {
                    const want: u32 = if (prim == .true) 1 else 0;
                    const neq = try a.preserveLabel();
                    const done = try a.preserveLabel();
                    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.boolean));
                    try a.jcc(.ne, neq);
                    try a.cmpRegImm32(.rax, @intCast(want));
                    try a.jcc(.ne, neq);
                    if (on_true) try a.jmp(tgt);
                    try a.jmp(done);
                    try a.bindLabel(neq);
                    if (!on_true) try a.jmp(tgt);
                    try a.bindLabel(done);
                },
            }
            return true;
        },

        .jeq_s, .jeq_n => {
            const tgt = pc_labels[jumpTarget(pc, ins.aux)];
            const on_true = (ins.a & bc.cmp_on_true) != 0;
            const kv = f.proto.constants[ins.c];
            if (ins.op == .jeq_n and pp.binop_mode == .int_fast and kv.isInt()) {
                const lr_opt = cache.findRegGpr(a, f, fl, ins.b);
                const lr = lr_opt orelse blk_l: {
                    try cache.loadRegVal(a, f, fl, ins.b, .rax);
                    break :blk_l .rax;
                };
                const iv = kv.asInt();
                if (iv == 0) {
                    try a.testRegReg(lr, lr);
                } else if (iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32)) {
                    try a.cmpRegImm32(lr, @intCast(iv));
                } else {
                    const tmp: Reg = if (lr == .rcx) .r10 else .rcx;
                    try a.movRegImm64(tmp, iv);
                    try a.cmpRegReg(lr, tmp);
                }
                if (lr_opt != null) a.consumeRead(ins.b);
                try a.jcc(if (on_true) .e else .ne, tgt);
                return true;
            }
            try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
            try loadConstVal(a, prog, rtl, kv, .rcx, .r8);
            try emitPolyCmpBranch(a, rtl, f, pc, 0, on_true, tgt);
            return true;
        },

        .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k => {
            const tgt = pc_labels[jumpTarget(pc, ins.aux)];
            const on_true = (ins.a & bc.cmp_on_true) != 0;
            const is_k = (ins.op == .jlt_k or ins.op == .jle_k or ins.op == .jgt_k or ins.op == .jge_k);
            const swapped = (ins.op == .jgt or ins.op == .jge or ins.op == .jgt_k or ins.op == .jge_k);
            const is_lt = (ins.op == .jlt or ins.op == .jgt or ins.op == .jlt_k or ins.op == .jgt_k);

            if (pp.binop_mode == .int_fast) {
                if (is_k) {
                    const iv = f.proto.constants[ins.c].asInt();
                    if (iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32)) {
                        const br_opt = cache.findRegGpr(a, f, fl, ins.b);
                        const br = br_opt orelse blk_b: {
                            try cache.loadRegVal(a, f, fl, ins.b, .rax);
                            break :blk_b .rax;
                        };
                        if (iv == 0) {
                            try a.testRegReg(br, br);
                        } else {
                            try a.cmpRegImm32(br, @intCast(iv));
                        }
                        if (br_opt != null) a.consumeRead(ins.b);
                        const cc: cache.Cond = if (swapped)
                            (if (is_lt) (if (on_true) .g else .le) else (if (on_true) .ge else .l))
                        else
                            (if (is_lt) (if (on_true) .l else .ge) else (if (on_true) .le else .g));
                        try a.jcc(cc, tgt);
                        return true;
                    }
                }
                if (!is_k) {
                    const lr_id = if (swapped) ins.c else ins.b;
                    const rr_id = if (swapped) ins.b else ins.c;
                    const lr_opt = cache.findRegGpr(a, f, fl, lr_id);
                    const rr_opt = cache.findRegGpr(a, f, fl, rr_id);
                    const lr = lr_opt orelse blk_l: {
                        const tmp: Reg = if (rr_opt != null and rr_opt.? == .rax) .r10 else .rax;
                        try cache.loadRegVal(a, f, fl, lr_id, tmp);
                        break :blk_l tmp;
                    };
                    const rr = rr_opt orelse blk_r: {
                        const tmp: Reg = if (lr == .rcx) .r10 else .rcx;
                        try cache.loadRegVal(a, f, fl, rr_id, tmp);
                        break :blk_r tmp;
                    };
                    try a.cmpRegReg(lr, rr);
                    if (lr_opt != null) a.consumeRead(lr_id);
                    if (rr_opt != null) a.consumeRead(rr_id);
                } else {
                    const kv = f.proto.constants[ins.c];
                    if (swapped) {
                        const rr_opt = cache.findRegGpr(a, f, fl, ins.b);
                        const rr = rr_opt orelse blk_r: {
                            try cache.loadRegVal(a, f, fl, ins.b, .rcx);
                            break :blk_r .rcx;
                        };
                        const tmp: Reg = if (rr == .rax) .r10 else .rax;
                        try a.movRegImm64(tmp, kv.asInt());
                        try a.cmpRegReg(tmp, rr);
                        if (rr_opt != null) a.consumeRead(ins.b);
                    } else {
                        const lr_opt = cache.findRegGpr(a, f, fl, ins.b);
                        const lr = lr_opt orelse blk_l: {
                            try cache.loadRegVal(a, f, fl, ins.b, .rax);
                            break :blk_l .rax;
                        };
                        const tmp: Reg = if (lr == .rcx) .r10 else .rcx;
                        try a.movRegImm64(tmp, kv.asInt());
                        try a.cmpRegReg(lr, tmp);
                        if (lr_opt != null) a.consumeRead(ins.b);
                    }
                }
                const cc: cache.Cond = if (is_lt)
                    (if (on_true) .l else .ge)
                else
                    (if (on_true) .le else .g);
                try a.jcc(cc, tgt);
                return true;
            }

            if (pp.binop_mode == .float_fast) {
                const cc: cache.Cond = if (is_lt)
                    (if (on_true) .a else .be)
                else
                    (if (on_true) .ae else .b);
                if (!is_k) {
                    const lr_id = if (swapped) ins.c else ins.b;
                    const rr_id = if (swapped) ins.b else ins.c;
                    const lx_opt = cache.findRegXmm(a, f, fl, lr_id);
                    const rx_opt = cache.findRegXmm(a, f, fl, rr_id);
                    const lx = lx_opt orelse blk_lx: {
                        try cache.loadRegF64(a, f, fl, lr_id, cache.xmm0, .rax);
                        break :blk_lx cache.xmm0;
                    };
                    const rx = rx_opt orelse blk_rx: {
                        try cache.loadRegF64(a, f, fl, rr_id, cache.xmm1, .rax);
                        break :blk_rx cache.xmm1;
                    };
                    // Careful NaN polarity: ucomisd(rx, lx) sets A iff rx > lx (lx < rx), AE iff rx >= lx (FALSE on NaN!).
                    try a.ucomisdRegReg(rx, lx);
                    if (lx_opt != null) a.consumeRead(lr_id);
                    if (rx_opt != null) a.consumeRead(rr_id);
                    try a.jcc(cc, tgt);
                    return true;
                } else {
                    const kv = f.proto.constants[ins.c];
                    const fval: f64 = if (kv.isFloat()) kv.asFloat() else @floatFromInt(kv.asInt());
                    const kl = try a.constF64(@bitCast(fval));
                    const bx_opt = cache.findRegXmm(a, f, fl, ins.b);
                    if (swapped) {
                        // `ins.b > k` / `ins.b >= k`: ucomisd(bx, [rip+k]) -> A iff bx > k, AE iff bx >= k (1 instruction!).
                        const bx = bx_opt orelse blk_bx: {
                            try cache.loadRegF64(a, f, fl, ins.b, cache.xmm1, .rax);
                            break :blk_bx cache.xmm1;
                        };
                        try a.ucomisdRegRip(bx, kl);
                        if (bx_opt != null) a.consumeRead(ins.b);
                    } else {
                        const bx = bx_opt orelse blk_bx: {
                            try cache.loadRegF64(a, f, fl, ins.b, cache.xmm0, .rax);
                            break :blk_bx cache.xmm0;
                        };
                        try a.movsdRegRip(cache.xmm1, kl);
                        try a.ucomisdRegReg(cache.xmm1, bx);
                        if (bx_opt != null) a.consumeRead(ins.b);
                    }
                    try a.jcc(cc, tgt);
                    return true;
                }
            }

            // General polymorphic comparison with inline int-int fast guard!
            const lhs_is_int = (if (swapped) pp.rhs_fact else pp.lhs_fact).isPureInt();
            const rhs_is_int = (if (swapped) pp.lhs_fact else pp.rhs_fact).isPureInt();
            if (!is_k) {
                const lreg = if (swapped) ins.c else ins.b;
                const rreg = if (swapped) ins.b else ins.c;
                if (lhs_is_int) {
                    try cache.loadRegVal(a, f, fl, lreg, .rsi);
                } else {
                    try cache.loadReg(a, f, fl, lreg, .rsi, .rdx);
                }
                if (rhs_is_int) {
                    try cache.loadRegVal(a, f, fl, rreg, .rcx);
                } else {
                    try cache.loadReg(a, f, fl, rreg, .rcx, .r8);
                }
            } else {
                const kv = f.proto.constants[ins.c];
                if (swapped) {
                    if (lhs_is_int and kv.isInt()) {
                        try a.movRegImm64(.rsi, kv.asInt());
                    } else {
                        try loadConstVal(a, prog, rtl, kv, .rsi, .rdx);
                    }
                    if (rhs_is_int) {
                        try cache.loadRegVal(a, f, fl, ins.b, .rcx);
                    } else {
                        try cache.loadReg(a, f, fl, ins.b, .rcx, .r8);
                    }
                } else {
                    if (lhs_is_int) {
                        try cache.loadRegVal(a, f, fl, ins.b, .rsi);
                    } else {
                        try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
                    }
                    if (rhs_is_int and kv.isInt()) {
                        try a.movRegImm64(.rcx, kv.asInt());
                    } else {
                        try loadConstVal(a, prog, rtl, kv, .rcx, .r8);
                    }
                }
            }
            const slow_cmp = try a.preserveLabel();
            const done_cmp = try a.preserveLabel();
            if (!lhs_is_int) {
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, slow_cmp);
            }
            if (!rhs_is_int) {
                try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, slow_cmp);
            }
            try a.cmpRegReg(.rsi, .rcx);
            const inv_cc: cache.Cond = if (is_lt)
                (if (on_true) .ge else .l)
            else
                (if (on_true) .g else .le);
            try a.jcc(inv_cc, done_cmp);
            try a.jmp(tgt);
            try a.bindLabel(slow_cmp);
            if (lhs_is_int) try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
            if (rhs_is_int) try a.movRegImm32(.r8, @backingInt(cfg.ValTag.int));
            try emitPolyCmpBranch(a, rtl, f, pc, if (is_lt) 1 else 2, on_true, tgt);
            try a.bindLabel(done_cmp);
            return true;
        },

        .for_prep => {
            try emitForPrep(a, f, fl, pp, rtl, pc, ins, pc_labels);
            return true;
        },

        .for_loop => {
            try emitForLoop(a, f, fl, pp, rtl, pc, ins, pc_labels);
            return true;
        },

        .ret, .halt => {
            try emitRet(a, f, fl, pp, rtl, pc, ins, saves_callee_regs);
            return true;
        },

        else => return false,
    }
}
