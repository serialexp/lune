//! Stratum 7: Unified Pipeline Top-Level Function & Program Emitter.
//!
//! Coordinates `_start` entry, per-function prologues/bodies (dispatching to
//! Stratum 6 emitters `u_ops`, `u_table_emit`, `u_call_emit`, `u_ctrl_emit`,
//! `u_vec`), lazily emitted runtime (`u_rt`), and fault/traceback handlers
//! (`u_fault`). All x86-64 emission flows strictly through `u_cache.CheckedAsm`.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_names = @import("../../src/bc_names.zig");
const cfg = @import("u_cfg.zig");
const proof = @import("u_proof.zig");
const layout = @import("u_layout.zig");
const plan = @import("u_plan.zig");
const cache = @import("u_cache.zig");
const fault = @import("u_fault.zig");
const rt = @import("u_rt.zig");
const ops = @import("u_ops.zig");
const table_emit = @import("u_table_emit.zig");
const call_emit = @import("u_call_emit.zig");
const ctrl_emit = @import("u_ctrl_emit.zig");
const vec = @import("u_vec.zig");

const CheckedAsm = cache.CheckedAsm;
const Label = cache.Label;
const RtLabels = cache.RtLabels;
const Ctx = layout.Ctx;
const FrameHdr = layout.FrameHdr;

const LoopRtTouch = struct {
    pow: bool = false,
    fmod: bool = false,
    cfmod: bool = false,
    callees: [4]u32 = @splat(0),
    callee_count: u8 = 0,

    fn addCallee(self: *LoopRtTouch, fid: u32) void {
        for (self.callees[0..self.callee_count]) |c| {
            if (c == fid) return;
        }
        if (self.callee_count < self.callees.len) {
            self.callees[self.callee_count] = fid;
            self.callee_count += 1;
        }
    }
};

fn scanRangeRtTouch(
    prog: *const cfg.Program,
    pl: *const plan.Plan,
    f: *const cfg.FuncCfg,
    fp: *const plan.FuncPlan,
    start_pc: u32,
    end_pc: u32,
    depth: u8,
    t: *LoopRtTouch,
) void {
    const code = f.proto.code;
    var pc: u32 = start_pc;
    while (pc <= end_pc and pc < code.len) : (pc += 1) {
        const ins = code[pc];
        const pp = &fp.pcs[pc];
        switch (ins.op) {
            .pow, .pow_kr => t.pow = true,
            .pow_rk => {
                if (ins.c < f.proto.constants.len) {
                    const cv = f.proto.constants[ins.c];
                    const is_pure_inline = (cv.tag == .int and (cv.asInt() == 0 or cv.asInt() == 1 or cv.asInt() == 2 or cv.asInt() == 3 or cv.asInt() == 4 or cv.asInt() == -1 or cv.asInt() == -2)) or
                        (cv.tag == .float and (cv.asFloat() == 0.0 or cv.asFloat() == 1.0 or cv.asFloat() == 2.0 or cv.asFloat() == 3.0 or cv.asFloat() == 4.0 or cv.asFloat() == -1.0 or cv.asFloat() == -2.0));
                    if (!is_pure_inline) t.pow = true;
                } else {
                    t.pow = true;
                }
            },
            .mod, .mod_rk, .mod_kr => {
                if (pp.binop_mode == .float_fast or pp.binop_mode == .polymorphic) t.fmod = true;
            },
            .call => {
                if (pp.call_kind == .builtin and pp.builtin_id == .math_fmod) {
                    if (pp.inline_math == .fmod_f64) {
                        t.cfmod = true;
                    } else if (pp.inline_math == .none) {
                        t.fmod = true;
                    }
                } else if (pp.inline_leaf and depth < plan.MAX_INLINE_DEPTH) {
                    if (pp.call_kind == .direct_func and pp.direct_func_id < prog.funcs.len) {
                        const cf = &prog.funcs[pp.direct_func_id];
                        if (cf.proto.code.len > 0) {
                            scanRangeRtTouch(prog, pl, cf, &pl.funcs[pp.direct_func_id], 0, @intCast(cf.proto.code.len - 1), depth + 1, t);
                        }
                    } else if (pp.call_kind == .guarded_dispatch) {
                        for (0..pp.guarded_count) |gi| {
                            const cid = pp.guarded_targets[gi];
                            if (cid < prog.funcs.len and prog.funcs[cid].proto.code.len > 0) {
                                scanRangeRtTouch(prog, pl, &prog.funcs[cid], &pl.funcs[cid], 0, @intCast(prog.funcs[cid].proto.code.len - 1), depth + 1, t);
                            }
                        }
                    }
                } else if (!pp.inline_leaf) {
                    if (pp.call_kind == .direct_func and pp.direct_func_id < prog.funcs.len) {
                        t.addCallee(pp.direct_func_id);
                    } else if (pp.call_kind == .guarded_dispatch) {
                        for (0..pp.guarded_count) |gi| {
                            if (pp.guarded_targets[gi] < prog.funcs.len) t.addCallee(pp.guarded_targets[gi]);
                        }
                    }
                }
            },
            else => {},
        }
    }
}

fn scanLoopRtTouch(prog: *const cfg.Program, pl: *const plan.Plan, f: *const cfg.FuncCfg, fp: *const plan.FuncPlan, linfo: *const cfg.LoopInfo) LoopRtTouch {
    var t: LoopRtTouch = .{};
    scanRangeRtTouch(prog, pl, f, fp, linfo.header_pc, linfo.latch_pc, 0, &t);
    return t;
}

/// AMD Zen 5 post-`majflt` dirty-upper-YMM mitigation (Rule Z-0: uses already-trialed `vzeroupper` `c5 f8 77`).
/// Touches every 4 KiB `.text` page spanned by `[start_lbl, end_lbl]` (plus any hot math helper or direct callee
/// called in the loop) BEFORE executing `vzeroupper`, faulting ZERO unused pages and guaranteeing no loop-body
/// `majflt` re-poisons Zen 5's FP scheduler on iterations 2..N. Uses only scratch `rax, rcx, r11`.
fn emitTouchCodeRangeAndVzeroupper(
    a: *CheckedAsm,
    start_lbl: Label,
    end_lbl: Label,
    rt_touch: LoopRtTouch,
    rtl: *const RtLabels,
    warm_bit: u32,
) !void {
    try a.flushLazyEph();
    a.discardEphemeral();
    const skip_warm = if (warm_bit < 64) try a.preserveLabel() else undefined;
    if (warm_bit < 64) {
        try a.movRegMem(.rax, .r12, Ctx.LOOP_WARM_MASK);
        if (warm_bit < 31) {
            const m: i32 = @as(i32, 1) << @intCast(warm_bit);
            try a.testRegImm32(.rax, m);
            try a.jcc(.ne, skip_warm);
            try a.orRegImm32(.rax, m);
        } else {
            try a.movRegImm64(.rcx, @bitCast(@as(u64, 1) << @intCast(warm_bit)));
            try a.testRegReg(.rax, .rcx);
            try a.jcc(.ne, skip_warm);
            try a.orRegReg(.rax, .rcx);
        }
        try a.movMemReg(.r12, Ctx.LOOP_WARM_MASK, .rax);
    }
    const touch_loop = try a.preserveLabel();
    try a.leaRip(.rax, start_lbl);
    try a.leaRip(.rcx, end_lbl);
    try a.bindLabel(touch_loop);
    try a.movzxRegMem8(.r11, .rax, 0);
    try a.addRegImm32(.rax, 4096);
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.b, touch_loop);
    try a.movzxRegMem8(.r11, .rcx, 0);
    if (rt_touch.pow) {
        try a.leaRip(.rax, rtl.pow_f64);
        try a.movzxRegMem8(.r11, .rax, 0);
        try a.leaRip(.rax, rtl.pow_f64_end);
        try a.movzxRegMem8(.r11, .rax, 0);
    }
    if (rt_touch.fmod) {
        try a.leaRip(.rax, rtl.arith_mod_leaf);
        try a.movzxRegMem8(.r11, .rax, 0);
    }
    if (rt_touch.cfmod) {
        try a.leaRip(.rax, rtl.arith_mod_leaf);
        try a.movzxRegMem8(.r11, .rax, 0);
        try a.leaRip(.rax, rtl.c_fmod_f64);
        try a.movzxRegMem8(.r11, .rax, 0);
    }
    for (rt_touch.callees[0..rt_touch.callee_count]) |cid| {
        if (cid < rtl.func_labels.len) {
            try a.leaRip(.rax, rtl.func_labels[cid]);
            try a.movzxRegMem8(.r11, .rax, 0);
        }
    }
    try a.vzeroupper();
    if (warm_bit < 64) {
        try a.bindLabel(skip_warm);
    }
}

fn emitEntry(
    a: *CheckedAsm,
    pl: *const plan.Plan,
    rtl: *const RtLabels,
) !void {
    // 1. Validate UTF-8 argv on the raw initial Linux stack BEFORE modifying rsp.
    try a.emitArgvUtf8Prelude();

    // 2. Capture argc (rbx) and argv (r13) from initial Linux stack.
    try a.movRegMem(.rbx, .rsp, 0);
    try a.leaRegMem(.r13, .rsp, 8);

    // 3. Align stack to 16 bytes and allocate RuntimeCtx (4416 bytes).
    try a.andRegImm32(.rsp, -16);
    try a.subRegImm32(.rsp, @intCast(Ctx.TOTAL_SIZE));
    try a.leaRegMem(.r12, .rsp, @intCast(Ctx.NEG_SIZE));

    // Zero negative header [r12 - 256 .. r12) = 32 qwords
    try a.leaRegMem(.rdi, .r12, -@as(i32, @intCast(Ctx.NEG_SIZE)));
    try a.xorRegReg(.rax, .rax);
    try a.movRegImm32(.rcx, Ctx.NEG_SIZE / 8);
    try a.repStosq();

    // Store argc, argv, print buffer bounds
    try a.movMemReg(.r12, Ctx.ARGC, .rbx);
    try a.movMemReg(.r12, Ctx.ARGV, .r13);
    try a.leaRegMem(.rax, .r12, @intCast(Ctx.PRINT_BUF_SIZE));
    try a.movMemReg(.r12, Ctx.PRINT_END, .rax);
    try a.movMemReg(.r12, Ctx.PRINT_CUR, .r12);

    // Inline 256 KiB lazy-zeroed stack-first arena slab on _start's stack (G1: 0 syscalls, 0 untouched pages!)
    try a.subRegImm32(.rsp, @intCast(Ctx.INIT_STACK_ARENA_SIZE));
    try a.movMemReg(.r12, Ctx.ARENA_CUR, .rsp);
    try a.leaRegMem(.rax, .rsp, @intCast(Ctx.INIT_STACK_ARENA_SIZE));
    try a.movMemReg(.r12, Ctx.ARENA_END, .rax);
    try a.movMemReg(.r12, Ctx.ARENA_STACK_END, .rax);

    // Inline 16-slot (256 B) ALL_RES buffer on _start's stack (grows via dyn_mmap if > 16 return values)
    try a.subRegImm32(.rsp, 256);
    try a.movRegReg(.rdi, .rsp);
    try a.xorRegReg(.rax, .rax);
    try a.movRegImm32(.rcx, 256 / 8);
    try a.repStosq();
    try a.movMemReg(.r12, Ctx.ALL_RES_PTR, .rsp);
    try a.movMemImm32(.r12, Ctx.ALL_RES_CAP, 16);

    // Stack limit (rsp - 6 MiB)
    try a.movRegReg(.rax, .rsp);
    try a.subRegImm32(.rax, 6 * 1024 * 1024);
    try a.movMemReg(.r12, Ctx.STACK_LIMIT, .rax);

    // Detect stdout TTY and ignore SIGPIPE so broken pipes surface as HostError (like VM).
    if (pl.needs.print_rt) {
        try a.movRegImm32(.rax, 16);
        try a.movRegImm32(.rdi, 1);
        try a.movRegImm32(.rsi, 0x5401);
        try a.movRegReg(.rdx, .r12);
        try a.syscall();
        try a.xorRegReg(.rcx, .rcx);
        try a.testRegReg(.rax, .rax);
        try a.setcc(.e, .rcx);
        try a.movMemReg(.r12, Ctx.PRINT_BUF, .rcx);

        // rt_sigaction(SIGPIPE=13, &{sa_handler=SIG_IGN(1),0,0,0}, NULL, 8)
        try a.subRegImm32(.rsp, 32);
        try a.movMemImm32(.rsp, 0, 1);
        try a.movMemImm32(.rsp, 8, 0);
        try a.movMemImm32(.rsp, 16, 0);
        try a.movMemImm32(.rsp, 24, 0);
        try a.movRegImm32(.rax, 13);
        try a.movRegImm32(.rdi, 13);
        try a.movRegReg(.rsi, .rsp);
        try a.xorRegReg(.rdx, .rdx);
        try a.movRegImm32(.r10, 8);
        try a.syscall();
        try a.addRegImm32(.rsp, 32);
    }

    // 4. Clear any post-`majflt` Zen 5 dirty-upper-YMM state before entering main chunk.
    try a.leaRip(.rax, rtl.func_labels[0]);
    try a.movzxRegMem8(.r11, .rax, 0);
    try a.vzeroupper();

    // 5. Enter main chunk (func_id = 0) with sentinel rbp = 0.
    try a.xorRegReg(.rbp, .rbp);
    try a.xorRegReg(.rdi, .rdi);
    try a.xorRegReg(.rsi, .rsi);
    try a.xorRegReg(.rdx, .rdx);
    try a.callLabel(rtl.func_labels[0]);
    try a.jmp(rtl.exit_ok);
}

fn emitFunction(
    mem: std.mem.Allocator,
    a: *CheckedAsm,
    prog: *const cfg.Program,
    lay: *const layout.LayoutResult,
    pl: *const plan.Plan,
    rtl: *RtLabels,
    fid: u32,
) !void {
    const f = &prog.funcs[fid];
    const fl = &lay.funcs[fid];
    const fp = &pl.funcs[fid];
    const code = f.proto.code;

    const prev_tag_slot_read = a.setTagSlotRead(fp.reg_tag_slot_read);
    defer _ = a.setTagSlotRead(prev_tag_slot_read);

    try a.flushAll();
    try a.bindRawLabel(rtl.func_labels[fid]);

    const nparams = f.proto.num_params;
    const direct_gprs = [6]cache.Reg{ .rcx, .rdx, .rdi, .rsi, .r8, .r9 };
    const direct_xmms = [6]cache.Reg{ cache.xmm0, cache.xmm1, cache.xmm2, cache.xmm3, cache.xmm4, cache.xmm5 };

    // Optional zero-frame fallthrough standard-ABI adapter (`func_labels[fid]` -> `func_direct_labels[fid]`).
    if (fp.direct_reg_abi and fp.direct_has_std_adapter) {
        try a.movRegReg(.r10, .rdi); // ClosureObj*
        try a.movRegReg(.r11, .rsi); // args_ptr
        try a.movRegReg(.rax, .rdx); // nargs
        var gpr_a: usize = 0;
        var xmm_a: usize = 0;
        for (0..nparams) |pi| {
            const off: i32 = @intCast(@as(u32, @intCast(pi)) * 16);
            switch (fp.direct_param_kind[pi]) {
                .unboxed_f64 => {
                    const xr = direct_xmms[xmm_a];
                    const skip_a = try a.label();
                    try a.xorpdRegReg(xr, xr);
                    try a.cmpRegImm32(.rax, @intCast(pi));
                    try a.jcc(.be, skip_a);
                    try a.movsdRegMem(xr, .r11, off);
                    try a.bindRawLabel(skip_a);
                    xmm_a += 1;
                },
                .single_tag_gpr => {
                    const gr = direct_gprs[gpr_a];
                    const skip_a = try a.label();
                    try a.xorRegReg(gr, gr);
                    try a.cmpRegImm32(.rax, @intCast(pi));
                    try a.jcc(.be, skip_a);
                    try a.movRegMem(gr, .r11, off);
                    try a.bindRawLabel(skip_a);
                    gpr_a += 1;
                },
                .dyn_gpr => {
                    const gr0 = direct_gprs[gpr_a];
                    const gr1 = direct_gprs[gpr_a + 1];
                    const skip_a = try a.label();
                    try a.xorRegReg(gr0, gr0);
                    try a.xorRegReg(gr1, gr1);
                    try a.cmpRegImm32(.rax, @intCast(pi));
                    try a.jcc(.be, skip_a);
                    try a.movRegMem(gr0, .r11, off);
                    try a.movRegMem(gr1, .r11, off + 8);
                    try a.bindRawLabel(skip_a);
                    gpr_a += 2;
                },
            }
        }
    }
    try a.bindRawLabel(rtl.func_direct_labels[fid]);

    // Standard prologue: establish rbp chain first so stack-overflow traceback works!
    try a.push(.rbp);
    try a.movRegReg(.rbp, .rsp);

    const total_frame: u32 = fl.frame_size + fp.inline_extra_bytes;
    if (fp.bounded_stack) {
        // Statically proven acyclic & within MAX_CALL_DEPTH / MAX_REG_SLOTS / 2 MiB stack: skip 3-axis check!
        if (total_frame > 0) {
            try a.subRegImm32(.rsp, @intCast(total_frame));
        }
    } else {
        // 3-axis stack overflow check (STACK_LIMIT, CALL_DEPTH, REG_SLOTS) using ONLY `rax`/`r11`
        // so all 6 `direct_reg_abi` GPR args (`rcx/rdx/rdi/rsi/r8/r9`) and `r10` survive intact!
        try a.movRegReg(.rax, .rsp);
        try a.subRegImm32(.rax, @intCast(total_frame));
        try a.cmpRegMem(.rax, .r12, Ctx.STACK_LIMIT);
        try a.jcc(.b, rtl.fault_stack_overflow);

        try a.movRegMem(.rax, .r12, Ctx.CALL_DEPTH);
        try a.addRegImm32(.rax, 1);
        try a.cmpRegImm32(.rax, @intCast(Ctx.MAX_CALL_DEPTH));
        try a.jcc(.g, rtl.fault_stack_overflow);

        try a.movRegMem(.r11, .r12, Ctx.REG_SLOTS);
        try a.addRegImm32(.r11, @intCast(f.num_regs));
        try a.cmpRegImm32(.r11, @intCast(Ctx.MAX_REG_SLOTS));
        try a.jcc(.g, rtl.fault_stack_overflow);

        // Commit depth/slot counters & frame allocation
        try a.movMemReg(.r12, Ctx.CALL_DEPTH, .rax);
        try a.movMemReg(.r12, Ctx.REG_SLOTS, .r11);
        if (total_frame > 0) {
            try a.subRegImm32(.rsp, @intCast(total_frame));
        }
    }

    rtl.cur_needs_all_res = fp.needs_all_res;
    rtl.cur_direct_ret_kind = @backingInt(fp.direct_ret_kind);
    rtl.cur_direct_ret_tag = fp.direct_ret_tag;
    rtl.cur_bounded_stack = fp.bounded_stack;
    rtl.cur_saved_callee_mask = fp.saved_callee_mask;

    // Populate frame header & save ONLY the callee-saved GPRs actually used by this function.
    if (fp.direct_reg_abi) {
        if (f.upvals.len > 0) {
            try a.movMemReg(.rbp, FrameHdr.CLOSURE_ENV, .r10);
        }
    } else if (f.upvals.len > 0 or fid == 0) {
        try a.movMemReg(.rbp, FrameHdr.CLOSURE_ENV, .rdi);
    }
    try a.movMemImm32(.rbp, FrameHdr.FUNC_AND_LINE, @intCast(fid));
    if ((fp.saved_callee_mask & 0b0001) != 0) try a.movMemReg(.rbp, FrameHdr.SAVED_RBX, .rbx);
    if ((fp.saved_callee_mask & 0b0010) != 0) try a.movMemReg(.rbp, FrameHdr.SAVED_R13, .r13);
    if ((fp.saved_callee_mask & 0b0100) != 0) try a.movMemReg(.rbp, FrameHdr.SAVED_R14, .r14);
    if ((fp.saved_callee_mask & 0b1000) != 0) try a.movMemReg(.rbp, FrameHdr.SAVED_R15, .r15);

    // Save incoming args_ptr (rsi) and nargs (rdx) in r14/r15 only when capture-cell allocation runs
    if (f.num_local_cells > 0) {
        try a.movRegReg(.r14, .rsi);
        try a.movRegReg(.r15, .rdx);
    }

    // Clear any post-`majflt` Zen 5 dirty-upper-YMM state on entry to main (loops in all functions also run once-per-loop cold touch+vzeroupper).
    if (fid == 0) {
        try a.vzeroupper();
    }

    // Minimal liveness-driven zeroing bounds:
    // Range 1: live-in register slots `[zero_start .. reg_zero_end)`.
    // Range 2: post-register capture cells, stack closures, stack tables, and drop slots `[regs_area_end .. zero_end)`.
    const zero_end = if (fl.zero_end_bytes >= FrameHdr.HEADER_SIZE) fl.zero_end_bytes else fl.frame_size;
    const zero_start: u32 = if (fp.direct_reg_abi) (FrameHdr.HEADER_SIZE + @as(u32, nparams) * 16) else FrameHdr.HEADER_SIZE;
    const regs_area_end: u32 = FrameHdr.HEADER_SIZE + @as(u32, f.num_regs) * 16;
    const reg_zero_end: u32 = if (fp.reg_zero_end_bytes >= FrameHdr.HEADER_SIZE)
        @min(fp.reg_zero_end_bytes, @min(zero_end, regs_area_end))
    else
        @min(zero_end, regs_area_end);
    const did_zero_any: bool = (reg_zero_end > zero_start) or (zero_end > @max(zero_start, regs_area_end));
    var branch_to_0 = false;
    for (f.loops) |linfo0| {
        if (linfo0.header_pc == 0) branch_to_0 = true;
    }
    if (!branch_to_0) {
        for (code, 0..) |ins0, pc0_u| {
            const pc0: u32 = @intCast(pc0_u);
            switch (ins0.op) {
                .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k, .for_loop => {
                    if (@as(i64, @intCast(pc0)) + 1 + @as(i64, ins0.aux) == 0) branch_to_0 = true;
                },
                .for_prep => {
                    if (@as(i64, @intCast(pc0)) + 1 + @as(i64, ins0.aux) + 1 == 0) branch_to_0 = true;
                },
                else => {},
            }
        }
    }
    const defer_direct_params = fp.direct_reg_abi and nparams > 0 and !did_zero_any and !branch_to_0 and !pl.no_opt and fid != 0;

    // For `direct_reg_abi` when body zeroing runs (or PC 0 is a branch target), spill incoming
    // register parameters BEFORE body zeroing so `xmm0..5` and `rcx/rdx/rdi/rsi/r8/r9` are never clobbered.
    if (fp.direct_reg_abi and nparams > 0 and !defer_direct_params) {
        var gpr_i: usize = 0;
        var xmm_i: usize = 0;
        for (0..nparams) |pi| {
            const p: u16 = @intCast(pi);
            switch (fp.direct_param_kind[pi]) {
                .unboxed_f64 => {
                    try a.movsdMemReg(.rbp, fl.regPayloadOff(p), direct_xmms[xmm_i]);
                    if (a.tagSlotIsRead(p)) try a.movMemImm32(.rbp, fl.regTagOff(p), @backingInt(cfg.ValTag.float));
                    xmm_i += 1;
                },
                .single_tag_gpr => {
                    try a.movMemReg(.rbp, fl.regPayloadOff(p), direct_gprs[gpr_i]);
                    if (a.tagSlotIsRead(p)) try a.movMemImm32(.rbp, fl.regTagOff(p), @backingInt(fp.direct_param_tag[pi]));
                    gpr_i += 1;
                },
                .dyn_gpr => {
                    try a.movMemReg(.rbp, fl.regPayloadOff(p), direct_gprs[gpr_i]);
                    if (a.tagSlotIsRead(p)) try a.movMemReg(.rbp, fl.regTagOff(p), direct_gprs[gpr_i + 1]);
                    gpr_i += 2;
                },
            }
        }
    }
    const emitZeroRange = struct {
        fn run(asm_p: *CheckedAsm, s_off: u32, e_off: u32, xmm0_zeroed: *bool) !void {
            if (e_off <= s_off) return;
            const nbytes = e_off - s_off;
            if (nbytes <= 256) {
                if (!xmm0_zeroed.*) {
                    try asm_p.xorpdRegReg(cache.xmm0, cache.xmm0);
                    xmm0_zeroed.* = true;
                }
                var off: u32 = s_off;
                while (off + 16 <= e_off) : (off += 16) {
                    try asm_p.movupsMemXmm(.rbp, -@as(i32, @intCast(off + 16)), cache.xmm0);
                }
                if (off + 8 <= e_off) {
                    try asm_p.xorRegReg(.rax, .rax);
                    try asm_p.movMemReg(.rbp, -@as(i32, @intCast(off + 8)), .rax);
                }
            } else {
                try asm_p.leaRegMem(.rdi, .rbp, -@as(i32, @intCast(e_off)));
                try asm_p.xorRegReg(.rax, .rax);
                try asm_p.movRegImm32(.rcx, nbytes / 8);
                try asm_p.repStosq();
            }
        }
    }.run;
    var xmm0_zeroed = false;
    if (reg_zero_end >= regs_area_end and zero_end > regs_area_end) {
        try emitZeroRange(a, zero_start, zero_end, &xmm0_zeroed);
    } else {
        try emitZeroRange(a, zero_start, reg_zero_end, &xmm0_zeroed);
        if (zero_end > regs_area_end) {
            try emitZeroRange(a, @max(zero_start, regs_area_end), zero_end, &xmm0_zeroed);
        }
    }

    // Allocate initial capture cells for every captured local register (stack-first when non-escaping!)
    if (f.num_local_cells > 0) {
        var cidx: u16 = 0;
        while (cidx < f.num_local_cells) : (cidx += 1) {
            if (cidx < fl.cell_stack_off.len and fl.cell_stack_off[cidx] != null) {
                const coff = fl.cell_stack_off[cidx].?;
                try a.leaRegMem(.rax, .rbp, coff);
                try a.movMemReg(.rbp, fl.cellPtrOff(cidx), .rax);
            } else {
                try a.movRegImm32(.rdi, 16);
                try a.callLabel(rtl.arena_alloc);
                try a.movMemImm32(.rax, 0, 0);
                try a.movMemImm32(.rax, 8, 0);
                try a.movMemReg(.rbp, fl.cellPtrOff(cidx), .rax);
            }
        }
    }

    // Copy incoming arguments into parameter registers (contiguous stack slice for non-direct ABI)
    if (!fp.direct_reg_abi and nparams > 0) {
        const arg_ptr_reg: cache.Reg = if (f.num_local_cells > 0) .r14 else .rsi;
        const arg_cnt_reg: cache.Reg = if (f.num_local_cells > 0) .r15 else .rdx;
        var p: u16 = 0;
        while (p < nparams) : (p += 1) {
            const skip_p = try a.label();
            try a.cmpRegImm32(arg_cnt_reg, p);
            try a.jcc(.be, skip_p);
            const arg_off: i32 = @intCast(@as(u32, p) * 16);
            try a.movRegMem(.rax, arg_ptr_reg, arg_off);
            try a.movRegMem(.rcx, arg_ptr_reg, arg_off + 8);
            try cache.storeReg(a, f, fl, p, .rax, .rcx, .r11);
            try a.bindRawLabel(skip_p);
        }
    }

    // Pre-allocate per-PC labels (`code.len + 1`) and mark actual CFG/branch target PCs
    // so straight-line interior PCs never trigger redundant register reconciliations.
    const pc_labels = try mem.alloc(Label, code.len + 1);
    defer rtl.promoted_count = 0;
    defer rtl.promoted_upval_count = 0;
    defer a.clearPromotedLocals();
    defer rtl.hoisted_f64_count = 0;
    const is_target = try mem.alloc(bool, code.len + 1);
    @memset(is_target, false);
    for (pc_labels) |*l| l.* = try a.label();
    is_target[0] = !defer_direct_params;
    is_target[code.len] = true;
    for (f.blocks) |blk| {
        if (blk.start_pc == 0 and defer_direct_params) continue;
        if (blk.start_pc < is_target.len) is_target[blk.start_pc] = true;
    }
    for (code, 0..) |ins, pc_usize| {
        const pc: u32 = @intCast(pc_usize);
        switch (ins.op) {
            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k, .for_loop => {
                const t: i64 = @as(i64, @intCast(pc)) + 1 + @as(i64, ins.aux);
                if (t >= 0 and t < @as(i64, @intCast(is_target.len))) is_target[@intCast(t)] = true;
            },
            .for_prep => {
                const t: i64 = @as(i64, @intCast(pc)) + 1 + @as(i64, ins.aux) + 1;
                if (t >= 0 and t < @as(i64, @intCast(is_target.len))) is_target[@intCast(t)] = true;
                if (pc + 1 < is_target.len) is_target[pc + 1] = true;
            },
            else => {},
        }
    }

    // Map `for_prep`/`for_loop` PCs -> matching `VecLoopPlan`, `BoolFillPlan` (B4/B5), `LanesPlan`, and `HoistedDenseSlot` loop plans
    const pc_vec = try mem.alloc(?*const plan.VecLoopPlan, code.len);
    const pc_bf = try mem.alloc(?*const plan.BoolFillPlan, code.len);
    const pc_lanes = try mem.alloc(?*const plan.LanesPlan, code.len);
    const SplitPost = struct {
        lp: *const plan.LoopPlan,
        for_base: u16,
        part_a_lbl: Label,
    };
    const pc_hoist_pre = try mem.alloc(?*const plan.LoopPlan, code.len);
    const pc_hoist_post = try mem.alloc(?*const plan.LoopPlan, code.len);
    const pc_split_post = try mem.alloc(?SplitPost, code.len);
    const pc_while_pre = try mem.alloc(?*const plan.LoopPlan, code.len);
    const is_loop_header = try mem.alloc(bool, code.len);
    const loop_hdr_lid = try mem.alloc(?usize, code.len);
    const loop_end_labels = try mem.alloc(Label, f.loops.len);
    const pc_latch_lid = try mem.alloc(?u32, code.len);
    @memset(pc_latch_lid, null);
    const slow_pre_labels = try mem.alloc(?Label, code.len);
    const loop_contracts = try mem.alloc(?cache.PhysState, fp.loops.len);
    @memset(pc_vec, null);
    @memset(pc_bf, null);
    @memset(pc_lanes, null);
    @memset(pc_hoist_pre, null);
    @memset(pc_hoist_post, null);
    @memset(pc_split_post, null);
    @memset(pc_while_pre, null);
    @memset(is_loop_header, false);
    @memset(loop_hdr_lid, null);
    @memset(slow_pre_labels, null);
    @memset(loop_contracts, null);
    for (f.loops, 0..) |linfo, lid| {
        loop_end_labels[lid] = try a.label();
        if (linfo.latch_pc < pc_latch_lid.len) pc_latch_lid[linfo.latch_pc] = @intCast(lid);
        if (linfo.header_pc < is_loop_header.len) {
            is_loop_header[linfo.header_pc] = true;
            if (loop_hdr_lid[linfo.header_pc] == null) loop_hdr_lid[linfo.header_pc] = lid;
        }
    }
    if (!pl.no_opt) {
        for (fp.loops, 0..) |*lp, lid| {
            const linfo = &f.loops[lid];
            if (lp.vec_plan) |*vp| {
                if (linfo.header_pc > 0 and code[linfo.header_pc - 1].op == .for_prep) {
                    const prep_pc = linfo.header_pc - 1;
                    pc_vec[prep_pc] = vp;
                    const after_pc: i64 = @as(i64, @intCast(prep_pc)) + 1 + @as(i64, code[prep_pc].aux) + 1;
                    if (after_pc >= 0 and after_pc < @as(i64, @intCast(is_target.len))) {
                        is_target[@intCast(after_pc)] = true;
                    }
                }
            }
            if (lp.bool_fill) |*bf| {
                if (linfo.header_pc > 0 and code[linfo.header_pc - 1].op == .for_prep) {
                    const prep_pc = linfo.header_pc - 1;
                    pc_bf[prep_pc] = bf;
                    const after_pc: i64 = @as(i64, @intCast(prep_pc)) + 1 + @as(i64, code[prep_pc].aux) + 1;
                    if (after_pc >= 0 and after_pc < @as(i64, @intCast(is_target.len))) {
                        is_target[@intCast(after_pc)] = true;
                    }
                }
            }
            if (lp.lanes_plan) |*lnp| {
                if (linfo.header_pc > 0 and code[linfo.header_pc - 1].op == .for_prep) {
                    pc_lanes[linfo.header_pc - 1] = lnp;
                }
            }
            if (lp.counted_while != null and lp.hoisted_fast_version and (lp.hoisted_count > 0 or lp.scalar_int_for_guard)) {
                pc_while_pre[linfo.header_pc] = lp;
                if (lp.counted_while.?.exit_pc < is_target.len) {
                    is_target[lp.counted_while.?.exit_pc] = true;
                }
            } else if (lp.hoisted_count > 0 or lp.hoisted_field_count > 0 or lp.promoted_count > 0 or lp.promoted_cell_count > 0 or lp.scalar_int_for_guard or lp.hoisted_f64_const_count > 0 or lp.licm_count > 0) {
                if (linfo.header_pc > 0 and code[linfo.header_pc - 1].op == .for_prep and
                    linfo.latch_pc < code.len and code[linfo.latch_pc].op == .for_loop)
                {
                    pc_hoist_pre[linfo.header_pc - 1] = lp;
                    var has_deferred = ((lp.promoted_count > 0 or lp.promoted_cell_count > 0 or lp.hoisted_f64_const_count > 0) and !lp.hoisted_fast_version);
                    for (0..lp.hoisted_count) |si| {
                        if (lp.hoisted_tables[si].deferred_len) has_deferred = true;
                    }
                    if (has_deferred) pc_hoist_post[linfo.latch_pc] = lp;
                }
            }
        }
    }

    // Register loop-header & body register-pin contracts when `!pl.no_opt` in outer-to-inner order
    // (descending span) so innermost loops always win on inner target PCs.
    if (!pl.no_opt and fp.loops.len > 0) {
        const order = try mem.alloc(usize, fp.loops.len);
        for (order, 0..) |*slot, i| slot.* = i;
        // Insertion sort by descending loop span (outermost first)
        var oi: usize = 1;
        while (oi < order.len) : (oi += 1) {
            const key_id = order[oi];
            const key_span = f.loops[key_id].latch_pc -| f.loops[key_id].header_pc;
            var oj = oi;
            while (oj > 0) : (oj -= 1) {
                const prev_id = order[oj - 1];
                const prev_span = f.loops[prev_id].latch_pc -| f.loops[prev_id].header_pc;
                if (prev_span >= key_span) break;
                order[oj] = prev_id;
            }
            order[oj] = key_id;
        }
        for (order) |lid| {
            const lp = fp.loops[lid];
            if (lp.pin_count == 0 and lp.promoted_count == 0) continue;
            const linfo = &f.loops[lid];
            var contract = cache.PhysState.empty();
            for (lp.pins[0..lp.pin_count]) |pin| {
                if (f.reg_captured[pin.reg]) continue;
                if (pin.phys_idx >= 8) continue;
                if (pin.is_float) {
                    contract.xmm[pin.phys_idx] = .{
                        .active = true,
                        .vm_reg = pin.reg,
                        .stack_off = fl.regPayloadOff(pin.reg),
                        .dirty = true,
                        .val_tag = .float,
                        .is_float = true,
                    };
                } else {
                    contract.gpr[pin.phys_idx] = .{
                        .active = true,
                        .vm_reg = pin.reg,
                        .stack_off = fl.regPayloadOff(pin.reg),
                        .dirty = true,
                        .val_tag = pin.val_tag,
                        .is_float = false,
                    };
                }
            }
            loop_contracts[lid] = contract;
            var lpc: u32 = linfo.header_pc;
            while (lpc <= linfo.latch_pc and lpc < code.len) : (lpc += 1) {
                if (is_target[lpc]) {
                    try a.setLabelContract(pc_labels[lpc], contract);
                }
            }
        }
    }

    // Emit each bytecode instruction
    a.setLazyEph(!pl.no_opt);
    if (defer_direct_params) {
        var gpr_i: usize = 0;
        var xmm_i: usize = 0;
        for (0..nparams) |pi| {
            const p: u16 = @intCast(pi);
            switch (fp.direct_param_kind[pi]) {
                .unboxed_f64 => {
                    if (xmm_i >= 4) {
                        try a.movsdMemReg(.rbp, fl.regPayloadOff(p), direct_xmms[xmm_i]);
                        if (a.tagSlotIsRead(p)) try a.movMemImm32(.rbp, fl.regTagOff(p), @backingInt(cfg.ValTag.float));
                    }
                    xmm_i += 1;
                },
                .single_tag_gpr => gpr_i += 1,
                .dyn_gpr => {
                    try a.movMemReg(.rbp, fl.regPayloadOff(p), direct_gprs[gpr_i]);
                    if (a.tagSlotIsRead(p)) try a.movMemReg(.rbp, fl.regTagOff(p), direct_gprs[gpr_i + 1]);
                    gpr_i += 2;
                },
            }
        }
        gpr_i = 0;
        xmm_i = 0;
        for (0..nparams) |pi| {
            const p: u16 = @intCast(pi);
            switch (fp.direct_param_kind[pi]) {
                .unboxed_f64 => {
                    if (xmm_i < 4) {
                        try cache.storeRegF64(a, f, fl, p, direct_xmms[xmm_i], .r11);
                    }
                    xmm_i += 1;
                },
                .single_tag_gpr => {
                    try cache.storeRegTagged(a, f, fl, p, direct_gprs[gpr_i], fp.direct_param_tag[pi], .r11);
                    gpr_i += 1;
                },
                .dyn_gpr => gpr_i += 2,
            }
        }
    }
    for (code, 0..) |ins, pc_usize| {
        const pc: u32 = @intCast(pc_usize);
        if (pc_while_pre[pc]) |lp_w| {
            const cw = lp_w.counted_while.?;
            const sp_lbl = try a.label();
            slow_pre_labels[pc] = sp_lbl;
            try emitHoistedDensePreheader(a, prog, f, fl, fp, lp_w, rtl, 0, sp_lbl);
            try emitFastHoistedLoop(mem, a, prog, lay, pl, f, fl, fp, lp_w, loop_contracts[lp_w.loop_id], rtl, pc_labels, is_target, 0, cw.exit_pc, null);
        }
        if (slow_pre_labels[pc]) |sp_lbl| {
            try a.bindLabel(sp_lbl);
        }
        if (is_target[pc]) {
            if (is_loop_header[pc]) {
                if (loop_hdr_lid[pc]) |lid| {
                    const linfo = &f.loops[lid];
                    const rt_touch = scanLoopRtTouch(prog, pl, f, fp, linfo);
                    var glid: u32 = @intCast(lid);
                    for (prog.funcs[0..fid]) |pf| glid += @intCast(pf.loops.len);
                    try emitTouchCodeRangeAndVzeroupper(a, pc_labels[pc], loop_end_labels[lid], rt_touch, rtl, glid * 2);
                }
                try a.bindAlignedLabel(pc_labels[pc], 16);
            } else {
                try a.bindLabel(pc_labels[pc]);
            }
        }

        // Optional B4/B5 preheader-guarded AVX2 bulk/strided bool fill right before matching `for_prep`
        if (pc_bf[pc]) |bf| {
            const after_pc: u32 = @intCast(@as(i64, @intCast(pc)) + 1 + @as(i64, ins.aux) + 1);
            if (after_pc < pc_labels.len) {
                try emitBoolFill(a, f, fl, bf, rtl, ins.a, pc_labels[after_pc]);
            }
        }

        const pp = &fp.pcs[pc];
        if (!pl.no_opt) {
            a.setDyingAfterPc(pp.dead_before_write, computeFastReadCounts(f, pp, ins, false));
        }
        defer if (!pl.no_opt) a.clearDyingAfterPc(pp.dead_after);

        defer {
            if (pc_latch_lid[pc]) |lid_e| {
                a.bindRawLabel(loop_end_labels[lid_e]) catch {};
            }
        }
        if (ins.op == .call and pp.inline_leaf and ins.c != bc.all_results) {
            try emitInlinedLeafCall(a, prog, lay, pl, f, fl, f, fl, pp, null, rtl, pc, ins, 0);
            continue;
        }
        if (try ops.emit(a, prog, f, fl, pp, rtl, pc, ins)) continue;
        if (try table_emit.emit(a, prog, f, fl, lay, pp, rtl, pc, ins)) continue;
        if (try call_emit.emit(a, prog, f, fl, pp, rtl, pc, ins, fp.saves_callee_regs)) continue;
        if (try ctrl_emit.emit(a, prog, f, fl, pp, rtl, pc, ins, pc_labels, fp.saves_callee_regs)) {
            // Optional G1/G3/G5 general 4-wide AVX2 loop fast path right AFTER `for_prep` (0-trip already skipped!)
            if (pc_vec[pc]) |vp| {
                const after_pc: u32 = @intCast(@as(i64, @intCast(pc)) + 1 + @as(i64, ins.aux) + 1);
                if (after_pc < pc_labels.len) {
                    try vec.emitGuardedVecLoop(a, f, fl, vp, rtl, ins.a, pc_labels[after_pc]);
                }
            }
            // Optional 4-lane scalar integer recurrence fast path right AFTER `for_prep` (leaves >= 1 scalar tail iter)
            if (pc_lanes[pc]) |lnp| {
                try emitLanesLoop(a, fl, lnp, ins.a);
            }
            if (pc_hoist_pre[pc]) |lp_h| {
                if (lp_h.hoisted_fast_version and (lp_h.hoisted_count > 0 or lp_h.scalar_int_for_guard or lp_h.licm_count > 0)) {
                    const after_pc: u32 = @intCast(@as(i64, @intCast(pc)) + 1 + @as(i64, ins.aux) + 1);
                    const linfo_h = f.loops[lp_h.loop_id];
                    const hdr_pc = linfo_h.header_pc;
                    if (plan.canSplitHoistedForLoop(f, lp_h)) {
                        const part_a_lbl = try a.label();
                        const part_a_fail_lbl = try a.label();
                        pc_split_post[linfo_h.latch_pc] = .{
                            .lp = lp_h,
                            .for_base = ins.a,
                            .part_a_lbl = part_a_lbl,
                        };
                        try a.flushAll();
                        try a.movMemImm32(.rbp, fl.splitPhaseOff(), 0);
                        try a.bindRawLabel(part_a_lbl);
                        try emitHoistedDensePreheader(a, prog, f, fl, fp, lp_h, rtl, ins.a, part_a_fail_lbl);
                        try emitFastHoistedLoop(mem, a, prog, lay, pl, f, fl, fp, lp_h, loop_contracts[lp_h.loop_id], rtl, pc_labels, is_target, ins.a, after_pc, pc_labels[hdr_pc]);
                        try emitHoistedSplitFailHandler(a, f, fl, lp_h, ins.a, part_a_lbl, part_a_fail_lbl, pc_labels[hdr_pc]);
                    } else {
                        const sp_lbl = try a.label();
                        slow_pre_labels[hdr_pc] = sp_lbl;
                        try emitHoistedDensePreheader(a, prog, f, fl, fp, lp_h, rtl, ins.a, sp_lbl);
                        try emitFastHoistedLoop(mem, a, prog, lay, pl, f, fl, fp, lp_h, loop_contracts[lp_h.loop_id], rtl, pc_labels, is_target, ins.a, after_pc, null);
                    }
                } else {
                    if (lp_h.hoisted_count > 0 or lp_h.hoisted_field_count > 0) {
                        try emitHoistedDensePreheader(a, prog, f, fl, fp, lp_h, rtl, ins.a, null);
                    }
                    if (lp_h.promoted_count > 0) {
                        try emitPromotedFieldsPreheader(a, f, fl, lp_h, rtl);
                    }
                    if (lp_h.promoted_cell_count > 0) {
                        try emitPromotedCellsPreheader(a, f, fl, lp_h, rtl);
                    }
                    if (lp_h.hoisted_f64_const_count > 0) {
                        for (0..lp_h.hoisted_f64_const_count) |hci| {
                            const hc = lp_h.hoisted_f64_consts[hci];
                            const k = try a.constF64(hc.fbits);
                            try a.movsdRegRip(cache.physXmm(hc.phys_idx), k);
                            rtl.hoisted_f64_consts[hci] = .{ .fbits = hc.fbits, .phys_idx = hc.phys_idx };
                        }
                        rtl.hoisted_f64_count = lp_h.hoisted_f64_const_count;
                    }
                }
            }
            if (pc_hoist_post[pc]) |lp_h| {
                var has_def = false;
                for (0..lp_h.hoisted_count) |si| {
                    if (lp_h.hoisted_tables[si].deferred_len) has_def = true;
                }
                if (has_def) {
                    try emitHoistedDenseEpilogue(a, f, fl, lp_h, ins.a);
                }
                if (lp_h.promoted_count > 0 and !lp_h.hoisted_fast_version) {
                    try emitPromotedFieldsEpilogue(a, f, fl, lp_h, rtl);
                }
                if (lp_h.promoted_cell_count > 0 and !lp_h.hoisted_fast_version) {
                    try emitPromotedCellsEpilogue(a, f, fl, lp_h, rtl);
                }
                if (lp_h.hoisted_f64_const_count > 0 and !lp_h.hoisted_fast_version) {
                    rtl.hoisted_f64_count = 0;
                }
            }
            if (pc_split_post[pc]) |sp| {
                try emitHoistedSplitSlowPost(a, fl, sp.for_base, sp.part_a_lbl);
            }
            continue;
        }
        return error.UnsupportedOperation;
    }

    try a.flushLazyEph();
    a.setLazyEph(false);
    try a.bindLabel(pc_labels[code.len]);
    if (fid == 0) {
        try a.jmp(rtl.exit_ok);
    } else {
        try a.flushAll();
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
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        if (fp.needs_all_res) {
            try a.movMemImm32(.r12, Ctx.ALL_RES_COUNT, 0);
        }
        if (!fp.bounded_stack) {
            try a.movRegMem(.rcx, .r12, Ctx.CALL_DEPTH);
            try a.subRegImm32(.rcx, 1);
            try a.movMemReg(.r12, Ctx.CALL_DEPTH, .rcx);
            try a.movRegMem(.rcx, .r12, Ctx.REG_SLOTS);
            try a.subRegImm32(.rcx, @intCast(f.num_regs));
            try a.movMemReg(.r12, Ctx.REG_SLOTS, .rcx);
        }
        if ((fp.saved_callee_mask & 0b0001) != 0) try a.movRegMem(.rbx, .rbp, FrameHdr.SAVED_RBX);
        if ((fp.saved_callee_mask & 0b0010) != 0) try a.movRegMem(.r13, .rbp, FrameHdr.SAVED_R13);
        if ((fp.saved_callee_mask & 0b0100) != 0) try a.movRegMem(.r14, .rbp, FrameHdr.SAVED_R14);
        if ((fp.saved_callee_mask & 0b1000) != 0) try a.movRegMem(.r15, .rbp, FrameHdr.SAVED_R15);
        try a.movRegReg(.rsp, .rbp);
        try a.pop(.rbp);
        try a.ret();
    }
}

/// Emits an inlined single-block, provably fault-free leaf callee (`callee_fid`) directly inside
/// the caller's frame (reusing Stratum 6 emitters cleanly via `inline_fl` and `suspendPins`/`resumePins`).
fn pureTagOfFact(fact: proof.Fact) ?cfg.ValTag {
    if (fact.isPureInt()) return .int;
    if (fact.isPureFloat()) return .float;
    if (fact.isPureTable()) return .table;
    if (fact.isPureClosure()) return .closure;
    if (fact.isPureBool()) return .boolean;
    if (fact.tags == proof.TAG_NIL) return .nil;
    return null;
}

/// Exact per-register read counts ONLY for ops guaranteed to have zero slow-path re-loads.
/// Leaving count == 0 for ops with dynamic fallback branches keeps dirty `eph_gpr` intact until `jcc` spills!
fn computeFastReadCounts(f: *const cfg.FuncCfg, pp: *const plan.PcPlan, ins: bc.Instr, hoisted_fast: bool) [64]u8 {
    var counts: [64]u8 = @splat(0);
    const bump = struct {
        fn add(c: *[64]u8, r: u16) void {
            if (r < 64) c[r] +|= 1;
        }
    }.add;
    switch (ins.op) {
        .move => {
            if (!pp.dead_def and ins.a != ins.b) {
                bump(&counts, ins.b);
            }
        },
        .add, .sub, .mul, .idiv, .mod => {
            if (pp.binop_mode == .int_fast or pp.binop_mode == .float_fast) {
                bump(&counts, if (pp.fwd_b < f.num_regs) pp.fwd_b else ins.b);
                bump(&counts, if (pp.fwd_c < f.num_regs) pp.fwd_c else ins.c);
                if (pp.divmod_q_reg) |qr| bump(&counts, qr);
            }
        },
        .div, .pow => {
            if (pp.binop_mode == .float_fast) {
                bump(&counts, if (pp.fwd_b < f.num_regs) pp.fwd_b else ins.b);
                bump(&counts, if (pp.fwd_c < f.num_regs) pp.fwd_c else ins.c);
            }
        },
        .add_rk, .sub_rk, .mul_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .idiv_kr, .mod_kr => {
            if (pp.binop_mode == .int_fast or pp.binop_mode == .float_fast) {
                bump(&counts, if (pp.fwd_b < f.num_regs) pp.fwd_b else ins.b);
                if (pp.divmod_q_reg) |qr| bump(&counts, qr);
            }
        },
        .div_rk, .pow_rk, .div_kr, .pow_kr => {
            if (pp.binop_mode == .float_fast) {
                bump(&counts, if (pp.fwd_b < f.num_regs) pp.fwd_b else ins.b);
            }
        },
        .band, .bor, .bxor, .shl, .shr, .sar => {
            if (pp.binop_mode == .int_fast) {
                bump(&counts, ins.b);
                bump(&counts, ins.c);
            }
        },
        .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
            if (pp.binop_mode == .int_fast) {
                bump(&counts, ins.b);
            }
        },
        .neg => {
            if (pp.lhs_fact.isPureInt() or pp.lhs_fact.isPureFloat()) {
                bump(&counts, ins.b);
            }
        },
        .not => bump(&counts, ins.b),
        .bnot => {
            if (pp.lhs_fact.isPureInt()) bump(&counts, ins.b);
        },
        .get_field => {
            if (pp.record_schema_id != null and pp.lhs_fact.isPureTable()) bump(&counts, ins.b);
        },
        .set_field => {
            if (pp.record_schema_id != null and pp.lhs_fact.isPureTable()) {
                bump(&counts, ins.a);
                bump(&counts, ins.c);
            }
        },
        .get_index => {
            const fast_hoist_get = hoisted_fast and pp.hoisted_slot != null and !pp.hoisted_any_index and
                !pp.hoisted_is_write and pp.dense_kind != null and pp.rhs_fact.isPureInt();
            const pure_inbounds_get = pp.dense_inbounds and pp.dense_kind != null and
                pp.dense_kind.? != .boxed9 and pp.rhs_fact.isPureInt();
            if (fast_hoist_get) {
                if (pp.hoisted_iv_reg < f.num_regs) bump(&counts, pp.hoisted_iv_reg);
            } else if (pure_inbounds_get) {
                bump(&counts, ins.b);
                bump(&counts, ins.c);
            }
        },
        .set_index => {
            if (hoisted_fast and pp.hoisted_slot != null and pp.hoisted_is_write and pp.dense_kind != null and pp.rhs_fact.isPureInt()) {
                const dk = pp.dense_kind.?;
                const val_ok = (dk != .dense_f64 or pp.val_fact.isPureFloat()) and
                    (dk != .dense_i64 or pp.val_fact.isPureInt());
                if (val_ok) {
                    bump(&counts, ins.c);
                    if (pp.hoisted_iv_reg < f.num_regs) bump(&counts, pp.hoisted_iv_reg);
                }
            }
        },
        .set_upval => bump(&counts, ins.a),
        else => {},
    }
    return counts;
}

fn findSameBlockMoveSource(caller_f: *const cfg.FuncCfg, call_pc: u32, arg_reg: u16) ?u16 {
    var blk_start: u32 = 0;
    for (caller_f.blocks) |b| {
        if (call_pc >= b.start_pc and call_pc < b.end_pc) {
            blk_start = b.start_pc;
            break;
        }
    }
    const code = caller_f.proto.code;
    var k: u32 = call_pc;
    while (k > blk_start) {
        k -= 1;
        const c = code[k];
        if (c.op == .move and c.a == arg_reg) {
            const src = c.b;
            // Verify `src` is not overwritten between `k + 1` and `call_pc`.
            var j: u32 = k + 1;
            while (j < call_pc) : (j += 1) {
                const cj = code[j];
                switch (cj.op) {
                    .call, .for_prep, .for_loop => return null,
                    .set_field, .set_index, .set_index2, .set_upval, .set_list, .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues, .ret, .halt => {},
                    else => {
                        if (cj.a == src) return null;
                    },
                }
            }
            return src;
        }
        switch (c.op) {
            .call, .for_prep, .for_loop => return null,
            .set_field, .set_index, .set_index2, .set_upval, .set_list, .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues, .ret, .halt => {},
            else => {
                if (c.a == arg_reg) return null;
            },
        }
    }
    return null;
}

/// Strict closed allowlist classifying what XMM pins an inlined leaf callee may clobber:
/// - `.none`: strictly zero runtime calls (all 8 XMM pins `xmm8..11` and `xmm4..7` survive).
/// - `.keep_xmm8_to_11`: every runtime helper called is proven not to touch `xmm8..11`
///   (`pow_f64`, `fmod_f64`, `c_fmod_f64`, `poly_arith`, `poly_cmp`, `tbl_get`, `arg_get`, `fdiv_cached_rt`),
///   so `xmm4..7` must be spilled while `xmm8..11` survive.
/// - `.all`: may call an arbitrary helper or builtin; all 8 XMM pins must be spilled.
fn inlineCalleeXmmClobber(
    prog: *const cfg.Program,
    pl: *const plan.Plan,
    callee_fid: usize,
    active_callee_pcs: []const plan.PcPlan,
    use_fast_inline: bool,
    depth: u8,
) CheckedAsm.XmmClobber {
    if (callee_fid >= prog.funcs.len or callee_fid >= pl.funcs.len) return .all;
    const cf = &prog.funcs[callee_fid];
    const code = cf.proto.code;
    const end_pc = active_callee_pcs.len;
    if (end_pc == 0 or end_pc > code.len) return .all;
    var worst: CheckedAsm.XmmClobber = .none;
    for (code[0..end_pc], 0..) |cins, cpc_u| {
        const cpp = &active_callee_pcs[cpc_u];
        const op_clobber: CheckedAsm.XmmClobber = switch (cins.op) {
            .load_nil, .load_bool, .load_int, .load_const, .move, .not, .get_upval, .set_upval, .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .eq_p, .ne_p, .eq_n, .ne_n, .jeq_p, .jeq_n, .loop, .ret => .none,
            .eq, .ne, .jeq => if (cpp.lhs_fact.isPureInt() and cpp.rhs_fact.isPureInt()) .none else .keep_xmm8_to_11,
            .eq_s, .ne_s, .jeq_s => .keep_xmm8_to_11,
            .add, .sub, .mul, .add_rk, .sub_rk, .mul_rk, .add_kr, .sub_kr, .mul_kr => if (cpp.binop_mode != .polymorphic) .none else .keep_xmm8_to_11,
            .div, .div_rk, .div_kr => if (cpp.binop_mode == .float_fast) .none else .keep_xmm8_to_11,
            .idiv, .mod, .idiv_rk, .mod_rk, .idiv_kr, .mod_kr => if (cpp.binop_mode == .int_fast) .none else .keep_xmm8_to_11,
            .pow, .pow_rk, .pow_kr => .keep_xmm8_to_11,
            .band, .bor, .bxor, .shl, .shr, .sar, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => if (cpp.lhs_fact.isPureInt() and cpp.rhs_fact.isPureInt()) .none else .all,
            .neg => if (cpp.lhs_fact.isPureInt() or cpp.lhs_fact.isPureFloat()) .none else .all,
            .bnot => if (cpp.lhs_fact.isPureInt()) .none else .all,
            .lt, .le, .gt, .ge, .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k => if (cpp.binop_mode != .polymorphic) .none else .keep_xmm8_to_11,
            .get_global => if (cpp.res_fact.singleBuiltin() != null) .none else .all,
            .get_field => if (cpp.lhs_fact.singleBuiltin() == .ns_math or (cpp.record_schema_id != null and cpp.record_field_idx != null and cpp.lhs_fact.isPureTable())) .none else .all,
            .set_field => if (cpp.record_schema_id != null and cpp.record_field_idx != null and !cpp.record_owns_children and cpp.lhs_fact.isPureTable()) .none else .all,
            .for_prep => if (cpp.binop_mode == .int_fast and cpp.rhs_fact.const_kind == .int and cpp.rhs_fact.const_i64 != 0) .none else .all,
            .for_loop => if (cpp.binop_mode == .int_fast or cpp.binop_mode == .float_fast) .none else .all,
            .get_index => if ((use_fast_inline and cpp.hoisted_slot != null and !cpp.hoisted_any_index) or (cpp.dense_kind != null and cpp.dense_kind.?.isHoleFreeDense() and cpp.rhs_fact.isPureInt())) .none else .keep_xmm8_to_11,
            .set_index => if (use_fast_inline and cpp.hoisted_slot != null and !cpp.hoisted_any_index) .none else .all,
            .call => blk: {
                if (cpp.inline_math != .none) {
                    break :blk if (cpp.inline_math == .fmod_f64) .keep_xmm8_to_11 else .none;
                }
                if (!cpp.inline_leaf or depth >= plan.MAX_INLINE_DEPTH) break :blk .all;
                if (cpp.call_kind == .direct_func) {
                    const tid = cpp.direct_func_id;
                    if (tid >= prog.funcs.len or tid >= pl.funcs.len) break :blk .all;
                    const t_cf = &prog.funcs[tid];
                    const t_end: usize = if (t_cf.blocks[0].succs.len == 0) t_cf.blocks[0].end_pc else t_cf.proto.code.len;
                    break :blk inlineCalleeXmmClobber(prog, pl, tid, pl.funcs[tid].pcs[0..t_end], false, depth + 1);
                }
                if (cpp.call_kind == .guarded_dispatch) {
                    if (cpp.guarded_count < 2 or cpp.guarded_count > 8) break :blk .all;
                    var sub_worst: CheckedAsm.XmmClobber = .none;
                    for (0..cpp.guarded_count) |gi| {
                        const tid = cpp.guarded_targets[gi];
                        if (tid >= prog.funcs.len or tid >= pl.funcs.len) break :blk .all;
                        const t_cf = &prog.funcs[tid];
                        const t_end: usize = if (t_cf.blocks[0].succs.len == 0) t_cf.blocks[0].end_pc else t_cf.proto.code.len;
                        const c = inlineCalleeXmmClobber(prog, pl, tid, pl.funcs[tid].pcs[0..t_end], false, depth + 1);
                        if (@backingInt(c) > @backingInt(sub_worst)) sub_worst = c;
                    }
                    break :blk sub_worst;
                }
                break :blk .all;
            },
            else => .all,
        };
        if (@backingInt(op_clobber) > @backingInt(worst)) worst = op_clobber;
        if (worst == .all) return .all;
    }
    return worst;
}

fn emitInlinedLeafTarget(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    lay: *const layout.LayoutResult,
    pl: *const plan.Plan,
    root_f: *const cfg.FuncCfg,
    root_fl: *const layout.FuncLayout,
    caller_f: *const cfg.FuncCfg,
    caller_fl: *const layout.FuncLayout,
    caller_call_pp: *const plan.PcPlan,
    caller_lp: ?*const plan.LoopPlan,
    rtl: *RtLabels,
    callee_fid: u32,
    call_pc: u32,
    ins: bc.Instr,
    depth: u8,
) anyerror!void {
    const callee_f = &prog.funcs[callee_fid];
    const callee_fp = &pl.funcs[callee_fid];
    const callee_code = callee_f.proto.code;
    const is_single_blk = (callee_f.blocks[0].succs.len == 0);
    const end_pc: usize = if (is_single_blk) callee_f.blocks[0].end_pc else callee_code.len;
    var inline_fl = layout.FuncLayout{
        .func_id = callee_fid,
        .num_regs = callee_f.num_regs,
        .num_local_cells = 0,
        .frame_size = caller_fl.frame_size + 48 + @as(u32, callee_f.num_regs) * 16,
        .reg_base_abs = caller_fl.frame_size + 48,
        .hoisted_base_off = caller_fl.hoisted_base_off,
    };

    // If invoked from inside a preheader-guarded `hoisted_fast_version` loop with bound hoisted params,
    // compute per-PC refined non-nil `PcPlan` copies forwarding caller's hoisted slots into the callee!
    const use_fast_inline = (rtl.hoisted_fast_active and caller_lp != null and callee_f.loops.len == 0 and end_pc <= 256 and
        (caller_call_pp.inline_iv_param < 8 or caller_call_pp.fast_has_refinement));
    var refined_ret0_tags: u8 = callee_fp.ret_facts[0].tags;
    const fast_pcs_slice: ?[]plan.PcPlan = if (use_fast_inline) try rtl.mem.alloc(plan.PcPlan, end_pc) else null;
    if (fast_pcs_slice) |fps| {
        var a_tags: [8]u8 = if (caller_call_pp.fast_has_refinement) caller_call_pp.fast_inline_arg_tags else @splat(proof.TAG_ANY);
        if (caller_call_pp.inline_iv_param < 8) {
            for (0..8) |pi| {
                if (caller_call_pp.inline_param_slot[pi] != 0xFF) a_tags[pi] = proof.TAG_TABLE;
            }
            a_tags[caller_call_pp.inline_iv_param] = proof.TAG_INT;
        }
        refined_ret0_tags = plan.refineInlineCalleeFast(prog, pl.funcs, callee_fid, caller_lp.?.*, caller_call_pp, a_tags, ins.b, fps);
    }
    const active_callee_pcs: []const plan.PcPlan = fast_pcs_slice orelse callee_fp.pcs[0..end_pc];

    // Identify callee parameters never mutated inside the leaf body and check if callee can call runtime helpers
    // using a strict CLOSED ALLOWLIST (every unlisted op conservatively sets `callee_can_call_rt = true`).
    const nparams = callee_f.proto.num_params;
    var param_written: [16]bool = @splat(false);
    var callee_has_nested_call = false;
    for (callee_code[0..end_pc], 0..) |cins, cpc_u| {
        const cpp = &active_callee_pcs[cpc_u];
        if (cins.op == .call) {
            if (cpp.inline_math == .none) callee_has_nested_call = true;
            const end_w: u16 = if (cins.c == bc.all_results) callee_f.num_regs else @min(callee_f.num_regs, cins.a +| cins.c);
            var wr_c: u16 = cins.a;
            while (wr_c < end_w) : (wr_c += 1) {
                if (wr_c < param_written.len) param_written[wr_c] = true;
            }
        } else if (cins.op == .for_prep or cins.op == .for_loop) {
            var fw: u16 = cins.a;
            while (fw < cins.a + 4) : (fw += 1) {
                if (fw < param_written.len) param_written[fw] = true;
            }
        } else if (cfg.writtenReg(cins)) |wr| {
            if (wr < param_written.len) param_written[wr] = true;
        }
    }
    const callee_xmm_clobber = inlineCalleeXmmClobber(prog, pl, callee_fid, active_callee_pcs, use_fast_inline, depth);
    // Callee-saved GPR pins (`gidx < 4`: rbx/r13/r14/r15) survive `.none`/`.keep_xmm8_to_11` runtime calls intact
    // (never alias when `.all` because a builtin `flushAll()` can evict `dirty=false` aliased GPR slots!).
    const allow_gpr_alias = !callee_has_nested_call and callee_xmm_clobber != .all and (callee_f.loops.len == 0 or callee_xmm_clobber == .none);
    const allow_xmm_alias = (is_single_blk or callee_xmm_clobber == .none) and callee_xmm_clobber != .all and !callee_has_nested_call;
    const max_xmm_alias_idx: u8 = if (callee_xmm_clobber == .none) cache.MAX_XMM_PINS else 4;

    // Direct parent-frame upvalue resolution: when `callee_f` is a direct child of `root_f` (whose
    // `rbp` frame is active!) and an upvalue's capture cell is stack-allocated (`cell_stack_off != null`,
    // guaranteed never detached by `close_upvalues`), access `[rbp + coff]` directly with ZERO
    // `CLOSURE_ENV -> cell*` indirection!
    var direct_uv_off: [32]?i32 = @splat(null);
    var all_uvs_direct = (callee_f.upvals.len > 0 and callee_f.parent_id != null and callee_f.parent_id.? == root_f.id and callee_f.upvals.len <= direct_uv_off.len);
    if (all_uvs_direct) {
        for (callee_f.upvals, 0..) |uv, ui| {
            if (uv.in_stack and uv.parent_cell_idx < root_fl.cell_stack_off.len) {
                if (root_fl.cell_stack_off[uv.parent_cell_idx]) |coff| {
                    direct_uv_off[ui] = coff;
                    continue;
                }
            }
            all_uvs_direct = false;
        }
    }

    // 1. Alias read-only callee params directly onto caller's live pinned GPR/XMM slots when
    //    safe (zero stack copy!), and copy all remaining args into `inline_fl`.
    const caller_snap = a.snapshot();
    var callee_pins = cache.PhysState.empty();
    var p: u16 = 0;
    while (p < nparams) : (p += 1) {
        if (p < ins.b) {
            const arg_reg: u16 = ins.a + 1 + p;
            var aliased = false;
            if ((allow_gpr_alias or allow_xmm_alias) and p < param_written.len and !param_written[p] and !callee_f.reg_captured[p]) {
                const src_reg = findSameBlockMoveSource(caller_f, call_pc, arg_reg) orelse arg_reg;
                if (!caller_f.reg_captured[src_reg]) {
                    if (allow_gpr_alias) {
                        if (a.findCachedGpr(src_reg)) |gidx| {
                            if (gidx < 4 and !callee_pins.gpr[gidx].active) {
                                callee_pins.gpr[gidx] = .{
                                    .active = true,
                                    .vm_reg = p,
                                    .stack_off = inline_fl.regPayloadOff(p),
                                    .val_tag = caller_snap.gpr[gidx].val_tag,
                                    .dirty = false,
                                };
                                aliased = true;
                            }
                        }
                    }
                    if (!aliased and allow_xmm_alias) {
                        if (a.findCachedXmm(src_reg)) |xidx| {
                            if (xidx < max_xmm_alias_idx and !callee_pins.xmm[xidx].active) {
                                callee_pins.xmm[xidx] = .{
                                    .active = true,
                                    .vm_reg = p,
                                    .stack_off = inline_fl.regPayloadOff(p),
                                    .val_tag = .float,
                                    .dirty = false,
                                };
                                aliased = true;
                            }
                        }
                    }
                }
            }
            if (!aliased) {
                var callee_reads_p_tag = (p >= callee_fp.reg_tag_slot_read.len or callee_fp.reg_tag_slot_read[p]);
                if (callee_reads_p_tag and use_fast_inline and !callee_has_nested_call) {
                    const f_pure_ret0 = pureTagOfFact(applyFastFactTags(callee_fp.ret_facts[0], refined_ret0_tags));
                    callee_reads_p_tag = blk_tr: {
                        for (callee_code[0..end_pc], 0..) |cins, ci| {
                            const cpp = &active_callee_pcs[ci];
                            const lb = if (cpp.fwd_b < callee_f.num_regs) cpp.fwd_b else cins.b;
                            const rc = if (cpp.fwd_c < callee_f.num_regs) cpp.fwd_c else cins.c;
                            switch (cins.op) {
                                .add, .sub, .mul, .div, .idiv, .mod, .pow, .lt, .le, .gt, .ge, .jlt, .jle, .jgt, .jge => {
                                    if (cins.b == p or lb == p) {
                                        if (!(cpp.binop_mode == .float_fast and cpp.lhs_fact.isPureFloat()) and
                                            !(cpp.binop_mode == .int_fast and cpp.lhs_fact.isPureInt()))
                                            break :blk_tr true;
                                    }
                                    if (cins.c == p or rc == p) {
                                        if (!(cpp.binop_mode == .float_fast and cpp.rhs_fact.isPureFloat()) and
                                            !(cpp.binop_mode == .int_fast and cpp.rhs_fact.isPureInt()))
                                            break :blk_tr true;
                                    }
                                },
                                .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .jlt_k, .jle_k, .jgt_k, .jge_k => {
                                    if (cins.b == p or lb == p) {
                                        if (!(cpp.binop_mode == .float_fast and cpp.lhs_fact.isPureFloat()) and
                                            !(cpp.binop_mode == .int_fast and cpp.lhs_fact.isPureInt()))
                                            break :blk_tr true;
                                    }
                                },
                                .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => {
                                    if (cins.b == p or lb == p) {
                                        if (!(cpp.binop_mode == .float_fast and cpp.rhs_fact.isPureFloat()) and
                                            !(cpp.binop_mode == .int_fast and cpp.rhs_fact.isPureInt()))
                                            break :blk_tr true;
                                    }
                                },
                                .neg => {
                                    if (cins.b == p or lb == p) {
                                        if (!cpp.lhs_fact.isPureFloat() and !cpp.lhs_fact.isPureInt())
                                            break :blk_tr true;
                                    }
                                },
                                .ret => {
                                    if (cins.b >= 1 and cins.a <= p and p < cins.a + cins.b) {
                                        if (!(cins.b == 1 and f_pure_ret0 != null)) break :blk_tr true;
                                    }
                                },
                                .load_nil, .load_bool, .load_int, .load_const, .jmp, .loop => {},
                                else => break :blk_tr true,
                            }
                        }
                        break :blk_tr false;
                    };
                }
                const can_alias_slot = (p < param_written.len and !param_written[p] and
                    p < inline_fl.inline_param_off.len and !callee_f.reg_captured[p] and
                    !caller_f.reg_captured[arg_reg] and
                    a.findPromotedLocal(arg_reg) == null and
                    (!callee_reads_p_tag or a.tagSlotIsRead(arg_reg)) and
                    a.findCachedGpr(arg_reg) == null and a.findCachedXmm(arg_reg) == null);
                if (can_alias_slot) {
                    inline_fl.inline_param_off[p] = caller_fl.regPayloadOff(arg_reg);
                } else if (!callee_reads_p_tag) {
                    try cache.loadRegVal(a, caller_f, caller_fl, arg_reg, .rax);
                    try a.movMemReg(.rbp, inline_fl.regPayloadOff(p), .rax);
                } else {
                    try cache.loadReg(a, caller_f, caller_fl, arg_reg, .rax, .rdx);
                    try a.movMemReg(.rbp, inline_fl.regPayloadOff(p), .rax);
                    try a.movMemReg(.rbp, inline_fl.regTagOff(p), .rdx);
                }
            }
        } else {
            try a.movMemImm32(.rbp, inline_fl.regPayloadOff(p), 0);
            try a.movMemImm32(.rbp, inline_fl.regTagOff(p), 0);
        }
    }

    // Exact backward-liveness dead `get_upval` elimination for single-block inlined callees
    // whose record field accesses were promoted to registers (`rtl.promoted_count > 0`).
    const skip_dead_upval = try rtl.mem.alloc(bool, end_pc);
    @memset(skip_dead_upval, false);
    if (is_single_blk and end_pc <= 256 and callee_f.num_regs <= 64 and rtl.promoted_count > 0) {
        var live_arr: [1]u64 = .{0};
        var bi: usize = end_pc;
        while (bi > 0) {
            bi -= 1;
            const cins = callee_code[bi];
            const cpp = &active_callee_pcs[bi];
            if (cins.op == .get_upval and cins.a < callee_f.num_regs and cins.a < 64 and !callee_f.reg_captured[cins.a]) {
                if ((live_arr[0] & (@as(u64, 1) << @intCast(cins.a))) == 0) {
                    skip_dead_upval[bi] = true;
                    continue;
                }
            }
            if (cins.op == .get_field and rtl.findPromotedField(cpp.lhs_fact.sites, cpp.lhs_fact.isPureTable(), cpp.lhs_fact.sites_overflow, cpp.record_schema_id, cpp.record_field_idx) != null) {
                if (cins.a < 64) live_arr[0] &= ~(@as(u64, 1) << @intCast(cins.a));
                continue;
            }
            if (cins.op == .set_field and rtl.findPromotedField(cpp.lhs_fact.sites, cpp.lhs_fact.isPureTable(), cpp.lhs_fact.sites_overflow, cpp.record_schema_id, cpp.record_field_idx) != null) {
                if (cins.c < 64) live_arr[0] |= (@as(u64, 1) << @intCast(cins.c));
                continue;
            }
            proof.livenessStep(&live_arr, callee_f, cins);
            if (cpp.fwd_b < 64) live_arr[0] |= (@as(u64, 1) << @intCast(cpp.fwd_b));
            if (cpp.fwd_c < 64) live_arr[0] |= (@as(u64, 1) << @intCast(cpp.fwd_c));
            if (cpp.divmod_q_reg) |qr| {
                if (qr < 64) live_arr[0] |= (@as(u64, 1) << @intCast(qr));
            }
        }
    }
    var any_live_env_use = false;
    for (callee_code[0..end_pc], 0..) |cins, cpc_u| {
        if (cpc_u < skip_dead_upval.len and skip_dead_upval[cpc_u]) continue;
        switch (cins.op) {
            .get_upval, .set_upval => {
                if (cins.b >= direct_uv_off.len or direct_uv_off[cins.b] == null) {
                    any_live_env_use = true;
                    break;
                }
            },
            .closure => {
                any_live_env_use = true;
                break;
            },
            else => {},
        }
    }

    // 2. Switch CLOSURE_ENV only if callee actually needs indirect upvalue lookups
    const need_env_switch = (callee_f.upvals.len > 0 and !all_uvs_direct and any_live_env_use);
    const saved_env_off: i32 = -@as(i32, @intCast(caller_fl.frame_size + 8));
    if (need_env_switch) {
        try cache.loadRegVal(a, caller_f, caller_fl, ins.a, .rdi);
        try a.movRegMem(.rax, .rbp, FrameHdr.CLOSURE_ENV);
        try a.movMemReg(.rbp, saved_env_off, .rax);
        try a.movMemReg(.rbp, FrameHdr.CLOSURE_ENV, .rdi);
    }

    // Always install cold synthetic traceback frame context for every inlined call (including pure-int
    // leaves that can fault on `// 0`, `% 0`, `call(nil)`, or `index(nil)` without calling runtime helpers).
    // Tokens are registered only if `callee_can_call_rt` or any new fault stub is added while emitting the body.
    const prev_chain = rtl.inline_caller_chain;
    const srl = try a.label();
    const prev_fault_total = rtl.fault_stubs.items.len + rtl.dyn_type_fault_stubs.items.len +
        rtl.bad_arg_fault_stubs.items.len + rtl.cmp_fault_stubs.items.len;
    if (rtl.inline_caller_chain.len < rtl.inline_caller_chain.labels.len) {
        rtl.inline_caller_chain.labels[rtl.inline_caller_chain.len] = srl;
        rtl.inline_caller_chain.len += 1;
    }
    defer rtl.inline_caller_chain = prev_chain;

    const pure_ret0 = if (use_fast_inline)
        pureTagOfFact(applyFastFactTags(callee_fp.ret_facts[0], refined_ret0_tags))
    else
        pureTagOfFact(callee_fp.ret_facts[0]);
    const pure_ret1 = pureTagOfFact(callee_fp.ret_facts[1]);
    const pure_ret2 = pureTagOfFact(callee_fp.ret_facts[2]);
    const pure_ret3 = pureTagOfFact(callee_fp.ret_facts[3]);
    const ret2_off: i32 = -@as(i32, @intCast(caller_fl.frame_size + 32));
    const ret3_off: i32 = -@as(i32, @intCast(caller_fl.frame_size + 48));

    // 3. Emit callee body (single-block or loop-free forward-branch DAG) with caller pins suspended.
    // Suspend & spill caller pins/ephemerals BEFORE switching `reg_tag_slot_read` to the callee!
    const saved_pins = try a.suspendPins(callee_xmm_clobber);
    const prev_inlined_gpr = rtl.inlined_blocked_gpr;
    const prev_inlined_xmm = rtl.inlined_blocked_xmm;
    for (0..cache.MAX_XMM_PINS) |xi| {
        if (saved_pins.xmm[xi].active or callee_pins.xmm[xi].active) rtl.inlined_blocked_xmm |= (@as(u8, 1) << @intCast(xi));
    }
    for (0..4) |gi| {
        if (saved_pins.gpr[gi].active or callee_pins.gpr[gi].active) rtl.inlined_blocked_gpr |= (@as(u8, 1) << @intCast(gi));
    }
    defer {
        rtl.inlined_blocked_gpr = prev_inlined_gpr;
        rtl.inlined_blocked_xmm = prev_inlined_xmm;
    }
    var tag_slot_restored = false;
    const saved_tag_slot_read = a.setTagSlotRead(callee_fp.reg_tag_slot_read);
    defer if (!tag_slot_restored) {
        _ = a.setTagSlotRead(saved_tag_slot_read);
    };
    // Pin hot multi-block / multi-use / single-loop pure-float or pure-int callee locals into FREE caller
    // pin slots (`xmm8..11` + `rbx..r15`, plus `xmm4..7` when `callee_xmm_clobber == .none`), eliminating
    // cross-branch and inner-loop `[rbp - off]` spills/reloads with zero save/restore overhead.
    if (callee_xmm_clobber != .all and !callee_has_nested_call and callee_f.loops.len <= 1 and callee_f.num_regs <= 64) {
        var blocked_xmm: u8 = rtl.inlined_blocked_xmm | (if (callee_xmm_clobber == .none) @as(u8, 0) else @as(u8, 0xF0));
        var blocked_gpr: u8 = rtl.inlined_blocked_gpr;
        const root_cmask: u8 = pl.funcs[root_f.id].saved_callee_mask;
        blocked_gpr |= (~root_cmask) & 0x0F;
        if (pl.funcs[root_f.id].preserves_xmm8_to_11) {
            blocked_xmm |= 0x0F;
        }
        const plm = a.promotedLocalMasks();
        blocked_gpr |= plm.gpr;
        blocked_xmm |= plm.xmm;
        for (rtl.promoted_fields[0..rtl.promoted_count]) |pf| {
            if (pf.phys_idx < 8) {
                if (pf.is_xmm) blocked_xmm |= (@as(u8, 1) << @intCast(pf.phys_idx)) else blocked_gpr |= (@as(u8, 1) << @intCast(pf.phys_idx));
            }
        }
        for (rtl.promoted_upvals[0..rtl.promoted_upval_count]) |pu| {
            if (pu.phys_idx < 8) {
                if (pu.is_xmm) blocked_xmm |= (@as(u8, 1) << @intCast(pu.phys_idx)) else blocked_gpr |= (@as(u8, 1) << @intCast(pu.phys_idx));
            }
        }
        for (rtl.hoisted_f64_consts[0..rtl.hoisted_f64_count]) |hc| {
            if (hc.phys_idx < 8) blocked_xmm |= (@as(u8, 1) << @intCast(hc.phys_idx));
        }
        for (rtl.hoisted_ptr_gpr) |pg_opt| {
            if (pg_opt) |pg| {
                if (pg < 8) blocked_gpr |= (@as(u8, 1) << @intCast(pg));
            }
        }
        for (rtl.hoisted_carried_phys) |cp_opt| {
            if (cp_opt) |cp| {
                if (cp < 8) {
                    blocked_gpr |= (@as(u8, 1) << @intCast(cp));
                    blocked_xmm |= (@as(u8, 1) << @intCast(cp));
                }
            }
        }
        if (caller_lp) |clp| {
            for (clp.promoted_fields[0..clp.promoted_count]) |pf| {
                if (pf.phys_idx < 8) {
                    if (pf.is_xmm) blocked_xmm |= (@as(u8, 1) << @intCast(pf.phys_idx)) else blocked_gpr |= (@as(u8, 1) << @intCast(pf.phys_idx));
                }
            }
            for (clp.promoted_cells[0..clp.promoted_cell_count]) |pc_cell| {
                if (pc_cell.phys_idx < 8) {
                    if (pc_cell.is_xmm) blocked_xmm |= (@as(u8, 1) << @intCast(pc_cell.phys_idx)) else blocked_gpr |= (@as(u8, 1) << @intCast(pc_cell.phys_idx));
                }
            }
            for (clp.hoisted_f64_consts[0..clp.hoisted_f64_const_count]) |hc| {
                if (hc.phys_idx < 8) blocked_xmm |= (@as(u8, 1) << @intCast(hc.phys_idx));
            }
            for (clp.hoisted_tables[0..clp.hoisted_count]) |hs| {
                if (hs.ptr_gpr_idx) |pg| {
                    if (pg < 8) blocked_gpr |= (@as(u8, 1) << @intCast(pg));
                }
                if (hs.carried_phys_idx) |cp| {
                    if (cp < 8) {
                        if (hs.kind == .dense_f64) blocked_xmm |= (@as(u8, 1) << @intCast(cp)) else blocked_gpr |= (@as(u8, 1) << @intCast(cp));
                    }
                }
            }
            for (clp.fast_pins[0..clp.fast_pin_count]) |fpin| {
                if (fpin.phys_idx < 8) {
                    if (fpin.is_float) blocked_xmm |= (@as(u8, 1) << @intCast(fpin.phys_idx)) else blocked_gpr |= (@as(u8, 1) << @intCast(fpin.phys_idx));
                }
            }
        }
        if (blocked_xmm != 0xFF or (blocked_gpr & 0x0F) != 0x0F) {
            // Classify each uncaptured local register `r >= nparams` that is strictly written with pure int or pure float.
            var reg_tag_or: [64]u8 = @splat(0);
            var reg_bad: [64]bool = @splat(false);
            var reg_uses_c: [64]u16 = @splat(0);
            var reg_def_blk: [64]u32 = @splat(0xFFFF_FFFF);
            var reg_xblk: [64]bool = @splat(false);
            for (callee_code[0..end_pc], 0..) |cins, ci| {
                const cblk = callee_f.pc_to_block[ci];
                const cpp = &active_callee_pcs[ci];
                if (cins.op == .call) {
                    if (cpp.inline_math != .none and cins.a < 64) {
                        reg_tag_or[cins.a] |= cpp.res_fact.tags;
                        if (cpp.res_fact.tags == 0) reg_bad[cins.a] = true;
                        if (reg_def_blk[cins.a] == 0xFFFF_FFFF) reg_def_blk[cins.a] = cblk else if (reg_def_blk[cins.a] != cblk) reg_xblk[cins.a] = true;
                        reg_uses_c[cins.a] +|= 1;
                    } else {
                        const end_w: u16 = if (cins.c == bc.all_results) callee_f.num_regs else @min(callee_f.num_regs, cins.a +| cins.c);
                        var wr: u16 = cins.a;
                        while (wr < end_w and wr < 64) : (wr += 1) reg_bad[wr] = true;
                    }
                } else if (cins.op == .for_prep) {
                    if (cpp.binop_mode == .int_fast and cpp.rhs_fact.const_kind == .int and cpp.rhs_fact.const_i64 != 0) {
                        if (cins.a < 64) {
                            reg_tag_or[cins.a] |= proof.TAG_INT;
                            if (reg_def_blk[cins.a] == 0xFFFF_FFFF) reg_def_blk[cins.a] = cblk else if (reg_def_blk[cins.a] != cblk) reg_xblk[cins.a] = true;
                            reg_uses_c[cins.a] +|= 1;
                        }
                        if (cins.a + 3 < 64) {
                            reg_tag_or[cins.a + 3] |= proof.TAG_INT;
                            if (reg_def_blk[cins.a + 3] == 0xFFFF_FFFF) reg_def_blk[cins.a + 3] = cblk else if (reg_def_blk[cins.a + 3] != cblk) reg_xblk[cins.a + 3] = true;
                            reg_uses_c[cins.a + 3] +|= 1;
                        }
                    } else {
                        var k: u16 = 0;
                        while (k < 4) : (k += 1) {
                            if (cins.a + k < 64) reg_bad[cins.a + k] = true;
                        }
                    }
                } else if (cins.op == .for_loop) {
                    if (cpp.binop_mode == .int_fast) {
                        if (cins.a < 64) {
                            reg_tag_or[cins.a] |= proof.TAG_INT;
                            if (!cpp.for_idx_unmodified) {
                                reg_xblk[cins.a] = true;
                                reg_uses_c[cins.a] +|= 4;
                            }
                        }
                        if (cins.a + 3 < 64) {
                            reg_tag_or[cins.a + 3] |= proof.TAG_INT;
                            reg_xblk[cins.a + 3] = true;
                            reg_uses_c[cins.a + 3] +|= 8;
                        }
                        if (cins.a + 1 < 64) {
                            reg_xblk[cins.a + 1] = true;
                            reg_uses_c[cins.a + 1] +|= 6;
                        }
                        if (cins.a + 2 < 64 and cpp.rhs_fact.const_kind != .int) {
                            reg_xblk[cins.a + 2] = true;
                            reg_uses_c[cins.a + 2] +|= 4;
                        }
                    } else {
                        var k: u16 = 0;
                        while (k < 4) : (k += 1) {
                            if (cins.a + k < 64) reg_bad[cins.a + k] = true;
                        }
                    }
                } else if (cfg.writtenReg(cins)) |wr| {
                    if (wr < 64) {
                        const wt: u8 = if (cins.op == .move) cpp.lhs_fact.tags else cpp.res_fact.tags;
                        if (wt == 0) reg_bad[wr] = true else reg_tag_or[wr] |= wt;
                        if (reg_def_blk[wr] == 0xFFFF_FFFF) reg_def_blk[wr] = cblk else if (reg_def_blk[wr] != cblk) reg_xblk[wr] = true;
                        reg_uses_c[wr] +|= 1;
                    }
                }
                // Count reads & detect cross-block reads.
                const bumpRead = struct {
                    fn b(r: u16, blk: u32, nr: u16, uses: *[64]u16, dblk: *const [64]u32, xb: *[64]bool) void {
                        if (r < nr and r < 64) {
                            uses[r] +|= 1;
                            if (dblk[r] != blk) xb[r] = true;
                        }
                    }
                }.b;
                switch (cins.op) {
                    .move, .neg, .not, .bnot, .len, .get_field, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                        bumpRead(cins.b, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                    },
                    .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .gt, .ge, .jlt, .jle, .jgt, .jge, .jeq, .get_index => {
                        bumpRead(cins.b, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.c, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                    },
                    .set_field => {
                        bumpRead(cins.a, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.c, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                    },
                    .set_index => {
                        bumpRead(cins.a, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.b, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.c, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                    },
                    .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .set_upval => {
                        bumpRead(cins.a, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                    },
                    .for_prep => {
                        bumpRead(cins.a, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.a + 1, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.a + 2, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                    },
                    .for_loop => {
                        bumpRead(cins.a, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.a + 1, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.a + 2, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                        bumpRead(cins.a + 3, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                    },
                    .ret => {
                        if (cins.b != bc.all_results) {
                            var rk: u16 = 0;
                            while (rk < cins.b) : (rk += 1) {
                                bumpRead(cins.a + rk, cblk, callee_f.num_regs, &reg_uses_c, &reg_def_blk, &reg_xblk);
                            }
                        }
                    },
                    else => {},
                }
            }
            // Greedily assign free XMM (`0..7`) / callee-saved GPR (`0..3`) slots to the hottest pure locals
            // (prioritizing cross-block locals, then multi-use locals with >= 3 total accesses).
            while (blocked_xmm != 0xFF or (blocked_gpr & 0x0F) != 0x0F) {
                var best_r: ?u16 = null;
                var best_sc: u32 = 0;
                for (nparams..callee_f.num_regs) |ru| {
                    if (ru >= 64 or reg_bad[ru] or callee_f.reg_captured[ru]) continue;
                    if (callee_f.loops.len > 0 and reg_def_blk[ru] != 0) continue;
                    const t = reg_tag_or[ru];
                    const is_f = (t == proof.TAG_FLOAT);
                    const is_i = (t == proof.TAG_INT);
                    if (!is_f and !is_i) continue;
                    if (is_f and blocked_xmm == 0xFF) continue;
                    if (is_i and (blocked_gpr & 0x0F) == 0x0F) continue;
                    if (!reg_xblk[ru] and reg_uses_c[ru] < 3) continue;
                    const sc: u32 = @as(u32, reg_uses_c[ru]) + (if (reg_xblk[ru]) @as(u32, 100) else 0);
                    if (sc > best_sc) {
                        best_sc = sc;
                        best_r = @intCast(ru);
                    }
                }
                const r = best_r orelse break;
                reg_bad[r] = true;
                if (reg_tag_or[r] == proof.TAG_FLOAT) {
                    var xi: u8 = 0;
                    while (xi < 8) : (xi += 1) {
                        if ((blocked_xmm & (@as(u8, 1) << @intCast(xi))) == 0) {
                            blocked_xmm |= (@as(u8, 1) << @intCast(xi));
                            callee_pins.xmm[xi] = .{
                                .active = true,
                                .vm_reg = r,
                                .stack_off = inline_fl.regPayloadOff(r),
                                .val_tag = .float,
                                .is_float = true,
                                .dirty = true,
                            };
                            break;
                        }
                    }
                } else {
                    var gi: u8 = 0;
                    while (gi < 4) : (gi += 1) {
                        if ((blocked_gpr & (@as(u8, 1) << @intCast(gi))) == 0) {
                            blocked_gpr |= (@as(u8, 1) << @intCast(gi));
                            callee_pins.gpr[gi] = .{
                                .active = true,
                                .vm_reg = r,
                                .stack_off = inline_fl.regPayloadOff(r),
                                .val_tag = .int,
                                .dirty = true,
                            };
                            break;
                        }
                    }
                }
            }
        }
    }
    if (callee_pins.anyActive()) a.installInlinedPins(callee_pins);

    const c_labels_buf: []Label = if (!is_single_blk) try rtl.mem.alloc(Label, end_pc + 1) else &.{};
    const inline_ret_done = if (!is_single_blk) try a.preserveLabel() else undefined;
    if (!is_single_blk) {
        for (0..end_pc + 1) |li| c_labels_buf[li] = try a.preserveLabel();
    }

    for (callee_code[0..end_pc], 0..) |cins, cpc_u| {
        const cpc: u32 = @intCast(cpc_u);
        if (!is_single_blk and cpc > 0 and callee_f.blocks[callee_f.pc_to_block[cpc]].start_pc == cpc) {
            try a.bindLabel(c_labels_buf[cpc]);
        }
        if (cpc_u < skip_dead_upval.len and skip_dead_upval[cpc_u]) continue;
        if (cins.op == .ret) {
            const is_im_tail = (cins.b == bc.all_results and cpc_u > 0 and
                callee_code[cpc_u - 1].op == .call and callee_code[cpc_u - 1].c == bc.all_results and
                active_callee_pcs[cpc_u - 1].inline_math != .none);
            const nres: u16 = if (is_im_tail)
                1
            else if (cins.b == bc.all_results)
                @min(ins.c, @as(u16, @intCast(callee_f.num_regs - cins.a)))
            else
                cins.b;
            if (ins.c >= 4) {
                if (nres >= 4) {
                    if (pure_ret3 == .float) {
                        try cache.loadRegF64(a, callee_f, &inline_fl, cins.a + 3, cache.xmm3, .r11);
                    } else if (pure_ret3 != null) {
                        try cache.loadRegVal(a, callee_f, &inline_fl, cins.a + 3, .rax);
                        try a.movMemReg(.rbp, ret3_off, .rax);
                    } else {
                        try cache.loadReg(a, callee_f, &inline_fl, cins.a + 3, .rax, .rdx);
                        try a.movMemReg(.rbp, ret3_off, .rax);
                        try a.movMemReg(.rbp, ret3_off + 8, .rdx);
                    }
                } else {
                    if (pure_ret3 == .float) {
                        try a.xorpdRegReg(cache.xmm3, cache.xmm3);
                    } else {
                        try a.movMemImm32(.rbp, ret3_off, 0);
                        if (pure_ret3 == null) try a.movMemImm32(.rbp, ret3_off + 8, 0);
                    }
                }
            }
            if (ins.c >= 3) {
                if (nres >= 3) {
                    if (pure_ret2 == .float) {
                        try cache.loadRegF64(a, callee_f, &inline_fl, cins.a + 2, cache.xmm2, .r11);
                    } else if (pure_ret2 != null) {
                        try cache.loadRegVal(a, callee_f, &inline_fl, cins.a + 2, .rax);
                        try a.movMemReg(.rbp, ret2_off, .rax);
                    } else {
                        try cache.loadReg(a, callee_f, &inline_fl, cins.a + 2, .rax, .rdx);
                        try a.movMemReg(.rbp, ret2_off, .rax);
                        try a.movMemReg(.rbp, ret2_off + 8, .rdx);
                    }
                } else {
                    if (pure_ret2 == .float) {
                        try a.xorpdRegReg(cache.xmm2, cache.xmm2);
                    } else {
                        try a.movMemImm32(.rbp, ret2_off, 0);
                        if (pure_ret2 == null) try a.movMemImm32(.rbp, ret2_off + 8, 0);
                    }
                }
            }
            if (ins.c >= 2) {
                if (nres >= 2) {
                    if (pure_ret1 == .float) {
                        try cache.loadRegF64(a, callee_f, &inline_fl, cins.a + 1, cache.xmm1, .r11);
                    } else if (pure_ret1 != null) {
                        try cache.loadRegVal(a, callee_f, &inline_fl, cins.a + 1, .rcx);
                    } else {
                        try cache.loadReg(a, callee_f, &inline_fl, cins.a + 1, .rcx, .r8);
                    }
                } else {
                    if (pure_ret1 == .float) {
                        try a.xorpdRegReg(cache.xmm1, cache.xmm1);
                    } else {
                        try a.xorRegReg(.rcx, .rcx);
                        if (pure_ret1 == null) try a.xorRegReg(.r8, .r8);
                    }
                }
            }
            if (ins.c >= 1) {
                if (nres >= 1) {
                    if (pure_ret0 == .float) {
                        try cache.loadRegF64(a, callee_f, &inline_fl, cins.a, cache.xmm0, .r11);
                    } else if (pure_ret0 != null) {
                        try cache.loadRegVal(a, callee_f, &inline_fl, cins.a, .rax);
                    } else {
                        try cache.loadRegTyped(a, callee_f, &inline_fl, cins.a, active_callee_pcs[cpc].lhs_fact.singleTag(), .rax, .rdx);
                    }
                } else {
                    if (pure_ret0 == .float) {
                        try a.xorpdRegReg(cache.xmm0, cache.xmm0);
                    } else {
                        try a.xorRegReg(.rax, .rax);
                        if (pure_ret0 == null) try a.xorRegReg(.rdx, .rdx);
                    }
                }
            }
            a.discardEphemeral();
            if (!is_single_blk and cpc_u + 1 < end_pc) {
                try a.jmp(inline_ret_done);
            }
            continue;
        }
        var cpp_copy = active_callee_pcs[cpc];
        if (!use_fast_inline and callee_f.loops.len > 0) {
            // Callee's own loop preheader does not execute when inlined — never dereference callee's uninitialized hoisted slots!
            cpp_copy.hoisted_slot = null;
            cpp_copy.hoisted_field_slot = null;
            cpp_copy.hoisted_any_index = false;
            cpp_copy.hoisted_any_kind = null;
        }
        const cpp = &cpp_copy;
        if (!pl.no_opt) {
            a.setDyingAfterPc(cpp.dead_before_write, computeFastReadCounts(callee_f, cpp, cins, use_fast_inline));
        }
        defer if (!pl.no_opt) a.clearDyingAfterPc(cpp.dead_after);
        if (cins.op == .call and cpp.inline_leaf and depth < plan.MAX_INLINE_DEPTH) {
            var cins_adj = cins;
            if (cins_adj.c == bc.all_results) cins_adj.c = @min(ins.c, @as(u16, @intCast(callee_f.num_regs - cins.a)));
            try emitInlinedLeafCall(a, prog, lay, pl, root_f, root_fl, callee_f, &inline_fl, cpp, null, rtl, cpc, cins_adj, depth + 1);
            continue;
        }
        if (cins.op == .get_upval and cins.b < direct_uv_off.len) {
            if (direct_uv_off[cins.b]) |coff| {
                if (pureTagOfFact(cpp.res_fact)) |pt| {
                    try a.movRegMem(.rax, .rbp, coff);
                    try cache.storeRegTagged(a, callee_f, &inline_fl, cins.a, .rax, pt, .r11);
                } else {
                    try a.movRegMem(.rax, .rbp, coff);
                    try a.movRegMem(.rdx, .rbp, coff + 8);
                    try cache.storeReg(a, callee_f, &inline_fl, cins.a, .rax, .rdx, .r11);
                }
                continue;
            }
        }
        if (cins.op == .set_upval and cins.b < direct_uv_off.len) {
            if (direct_uv_off[cins.b]) |coff| {
                try cache.loadReg(a, callee_f, &inline_fl, cins.a, .rax, .rdx);
                try a.movMemReg(.rbp, coff, .rax);
                try a.movMemReg(.rbp, coff + 8, .rdx);
                continue;
            }
        }
        if (try ops.emit(a, prog, callee_f, &inline_fl, cpp, rtl, cpc, cins)) continue;
        if (try table_emit.emit(a, prog, callee_f, &inline_fl, lay, cpp, rtl, cpc, cins)) continue;
        var cins_call = cins;
        if (cins.op == .call and cpp.inline_math != .none) {
            if (cins_call.c == bc.all_results) cins_call.c = 1;
            if (cins_call.b == bc.all_results and cpc > 0 and callee_code[cpc - 1].op == .call and callee_code[cpc - 1].a > cins.a) {
                cins_call.b = callee_code[cpc - 1].a - cins.a;
            }
        }
        if (try call_emit.emit(a, prog, callee_f, &inline_fl, cpp, rtl, cpc, cins_call, false)) continue;
        if (!is_single_blk) {
            if (try ctrl_emit.emit(a, prog, callee_f, &inline_fl, cpp, rtl, cpc, cins, c_labels_buf[0 .. end_pc + 1], false)) continue;
        }
        return error.UnsupportedOperation;
    }

    if (!is_single_blk) {
        try a.bindLabel(c_labels_buf[end_pc]);
        try a.bindLabel(inline_ret_done);
    }

    if (need_env_switch) {
        try a.movRegMem(.rsi, .rbp, saved_env_off);
        try a.movMemReg(.rbp, FrameHdr.CLOSURE_ENV, .rsi);
    }

    const cur_fault_total = rtl.fault_stubs.items.len + rtl.dyn_type_fault_stubs.items.len +
        rtl.bad_arg_fault_stubs.items.len + rtl.cmp_fault_stubs.items.len;
    if (callee_xmm_clobber != .none or cur_fault_total > prev_fault_total) {
        const caller_line = cfg.Program.lineOf(caller_f.proto, call_pc);
        const orig = bc_names.originOf(caller_f.proto, call_pc, ins.a);
        const cname: ?[]const u8 = if (orig) |o| o.name else null;
        try rtl.recordCallSite(srl, caller_line, caller_f.id, cname);
        try rtl.syn_ret_tokens.append(rtl.mem, srl);
    }

    // 4. Callee stack slots (`inline_fl`) are dead forever — discard callee `eph_gpr` with ZERO spills,
    //    restore caller pins, bind cold synthetic return label if needed, and store return values!
    a.discardEphemeral();
    _ = a.setTagSlotRead(saved_tag_slot_read);
    tag_slot_restored = true;
    try a.resumePins(saved_pins);
    if (ins.c >= 1) {
        if (pure_ret0 == .float) {
            try cache.storeRegF64(a, caller_f, caller_fl, ins.a, cache.xmm0, .r11);
        } else if (pure_ret0) |pt0| {
            try cache.storeRegTagged(a, caller_f, caller_fl, ins.a, .rax, pt0, .r11);
        } else {
            try cache.storeReg(a, caller_f, caller_fl, ins.a, .rax, .rdx, .r11);
        }
    }
    if (ins.c >= 2) {
        if (pure_ret1 == .float) {
            try cache.storeRegF64(a, caller_f, caller_fl, ins.a + 1, cache.xmm1, .r11);
        } else if (pure_ret1) |pt1| {
            try cache.storeRegTagged(a, caller_f, caller_fl, ins.a + 1, .rcx, pt1, .r11);
        } else {
            try cache.storeReg(a, caller_f, caller_fl, ins.a + 1, .rcx, .r8, .r11);
        }
    }
    if (ins.c >= 3) {
        if (pure_ret2 == .float) {
            try cache.storeRegF64(a, caller_f, caller_fl, ins.a + 2, cache.xmm2, .r11);
        } else if (pure_ret2) |pt2| {
            try a.movRegMem(.rax, .rbp, ret2_off);
            try cache.storeRegTagged(a, caller_f, caller_fl, ins.a + 2, .rax, pt2, .r11);
        } else {
            try a.movRegMem(.rax, .rbp, ret2_off);
            try a.movRegMem(.rdx, .rbp, ret2_off + 8);
            try cache.storeReg(a, caller_f, caller_fl, ins.a + 2, .rax, .rdx, .r11);
        }
    }
    if (ins.c >= 4) {
        if (pure_ret3 == .float) {
            try cache.storeRegF64(a, caller_f, caller_fl, ins.a + 3, cache.xmm3, .r11);
        } else if (pure_ret3) |pt3| {
            try a.movRegMem(.rax, .rbp, ret3_off);
            try cache.storeRegTagged(a, caller_f, caller_fl, ins.a + 3, .rax, pt3, .r11);
        } else {
            try a.movRegMem(.rax, .rbp, ret3_off);
            try a.movRegMem(.rdx, .rbp, ret3_off + 8);
            try cache.storeReg(a, caller_f, caller_fl, ins.a + 3, .rax, .rdx, .r11);
        }
    }
}

fn emitInlinedLeafCall(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    lay: *const layout.LayoutResult,
    pl: *const plan.Plan,
    root_f: *const cfg.FuncCfg,
    root_fl: *const layout.FuncLayout,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    caller_lp: ?*const plan.LoopPlan,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
    depth: u8,
) anyerror!void {
    const line = cfg.Program.lineOf(f.proto, pc);
    const need_nil_guard = (pp.lhs_fact.tags & proof.TAG_NIL) != 0;
    if (pp.call_kind == .direct_func) {
        if (need_nil_guard) {
            try cache.loadReg(a, f, fl, ins.a, .rdi, .r10);
            const ok_c = try a.preserveLabel();
            try a.cmpRegImm32(.r10, @backingInt(cfg.ValTag.closure));
            try a.jcc(.e, ok_c);
            const fsuf = if (bc_names.originOf(f.proto, pc, ins.a)) |orig|
                try std.fmt.allocPrint(rtl.mem, " value ({s} '{s}')", .{ @tagName(orig.kind), orig.name })
            else
                " value";
            const bad_stub = try rtl.addDynTypeFaultStub(a, "attempt to call a ", fsuf, line, f.id);
            try a.movRegReg(.rdx, .r10);
            try a.jmp(bad_stub);
            try a.bindLabel(ok_c);
        }
        try emitInlinedLeafTarget(a, prog, lay, pl, root_f, root_fl, f, fl, pp, caller_lp, rtl, pp.direct_func_id, pc, ins, depth);
        return;
    }

    // G2 guarded `<= 8`-target inline dispatch!
    const bad_call = try a.preserveLabel();
    const call_done = try a.preserveLabel();
    if (need_nil_guard) {
        try cache.loadReg(a, f, fl, ins.a, .rdi, .r10);
        try a.cmpRegImm32(.r10, @backingInt(cfg.ValTag.closure));
        try a.jcc(.ne, bad_call);
    } else {
        try cache.loadRegVal(a, f, fl, ins.a, .rdi);
    }
    try a.movRegMem32(.r10, .rdi, layout.ClosureObj.FUNC_ID);
    for (0..pp.guarded_count) |gi| {
        const target = pp.guarded_targets[gi];
        const nxt = try a.preserveLabel();
        try a.cmpRegImm32(.r10, @intCast(target));
        try a.jcc(.ne, nxt);
        try emitInlinedLeafTarget(a, prog, lay, pl, root_f, root_fl, f, fl, pp, null, rtl, target, pc, ins, depth);
        try a.jmp(call_done);
        try a.bindLabel(nxt);
    }
    try a.bindLabel(bad_call);
    if ((pp.lhs_fact.tags & ~proof.TAG_NIL) == proof.TAG_CLOSURE and !pp.lhs_fact.funcs_overflow) {
        // Closed known target set: reaching fallback means callee was nil (or invalid tag).
        const fsuf = if (bc_names.originOf(f.proto, pc, ins.a)) |orig|
            try std.fmt.allocPrint(rtl.mem, " value ({s} '{s}')", .{ @tagName(orig.kind), orig.name })
        else
            " value";
        const bad_stub = try rtl.addDynTypeFaultStub(a, "attempt to call a ", fsuf, line, f.id);
        try cache.loadReg(a, f, fl, ins.a, .rax, .rdx);
        try a.jmp(bad_stub);
    } else {
        var fb_pp = pp.*;
        fb_pp.call_kind = .indirect;
        fb_pp.inline_leaf = false;
        _ = try call_emit.emit(a, prog, f, fl, &fb_pp, rtl, pc, ins, pl.funcs[f.id].saves_callee_regs);
    }
    try a.bindLabel(call_done);
}

/// B4/B5: Preheader-guarded AVX2 bulk fill / periodic-bitmask strided sweep (`bool-array-v1`).
fn emitBoolFill(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    bf: *const plan.BoolFillPlan,
    rtl: *const RtLabels,
    for_base_reg: u16,
    after_loop_lbl: Label,
) !void {
    try a.flushAll();
    const fallback = try a.label();
    const Tbl = layout.Tbl;

    // Guard: init (r8), limit (r9), step (r10) are ints with 1 <= init <= limit <= (1 << 30), step >= 1
    try cache.loadReg(a, f, fl, for_base_reg, .r8, .rax);
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, fallback);
    try a.cmpRegImm32(.r8, 1);
    try a.jcc(.l, fallback);

    try cache.loadReg(a, f, fl, for_base_reg + 1, .r9, .rax);
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, fallback);
    try a.cmpRegReg(.r9, .r8);
    try a.jcc(.l, fallback);
    if (bf.val_state != 0) {
        try a.cmpRegImm32(.r9, 1 << 30);
        try a.jcc(.g, fallback);
    }

    try cache.loadReg(a, f, fl, for_base_reg + 2, .r10, .rax);
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, fallback);
    try a.cmpRegImm32(.r10, 1);
    try a.jcc(.l, fallback);

    // Guard: tbl (rdi) still has the planned boolean-array kind
    try cache.loadReg(a, f, fl, bf.tbl_reg, .rdi, .rax);
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
    try a.jcc(.ne, fallback);
    try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(bf.kind));
    try a.jcc(.ne, fallback);

    // M1: Never allocate memory or scan past existing elements when filling `nil`!
    // Every slot > min(LEN_OR_MASK, CAP) is already `nil`, so clamp `stop` (r9) first
    // and skip the loop entirely when `DATA_PTR == 0` or `start > clamped_stop`.
    if (bf.val_state == 0) {
        try a.cmpQwordMemImm8(.rdi, Tbl.DATA_PTR, 0);
        try a.jcc(.e, after_loop_lbl);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        const nf_cap_ok = try a.label();
        try a.cmpRegMem(.rax, .rdi, Tbl.CAP);
        try a.jcc(.be, nf_cap_ok);
        try a.movRegMem(.rax, .rdi, Tbl.CAP);
        try a.bindRawLabel(nf_cap_ok);
        const nf_lim_ok = try a.label();
        try a.cmpRegReg(.r9, .rax);
        try a.jcc(.be, nf_lim_ok);
        try a.movRegReg(.r9, .rax);
        try a.bindRawLabel(nf_lim_ok);
        try a.cmpRegReg(.r8, .r9);
        try a.jcc(.g, after_loop_lbl);
        try a.cmpRegImm32(.r9, 1 << 30);
        try a.jcc(.g, fallback);
    }

    if (bf.kind == .bool_1bit) {
        // B3 hole-free invariant:
        // - step == 1: init <= LEN_OR_MASK + 1 (contiguous overwrite/append)
        // - step > 1:  limit <= LEN_OR_MASK (strided overwrite strictly inside existing 1..LEN_OR_MASK)
        const b1_stride = try a.label();
        try a.cmpRegImm32(.r10, 1);
        try a.jcc(.ne, b1_stride);
        try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.incReg(.rax);
        try a.cmpRegReg(.r8, .rax);
        try a.jcc(.g, fallback);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rcx, bf.val_state);
        try a.callLabel(rtl.bool_fill_1bit);
        try a.jmp(after_loop_lbl);

        try a.bindRawLabel(b1_stride);
        try a.cmpRegMem(.r9, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.g, fallback);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegReg(.rcx, .r10);
        try a.movRegImm32(.r8, bf.val_state);
        try a.callLabel(rtl.bool_stride_1bit);
        try a.jmp(after_loop_lbl);
    } else if (bf.kind == .bool_2bit) {
        // B6 border-tracking guard: when FLAG_TRACK_BORDER is active, allow AVX2 fast path on:
        //   Fast Path B: stop < VM_ASIZE (all keys strictly inside array part -> VM_ASIZE/HASH unchanged), OR
        //   Fast Path A: step == 1 && val_state != 0 && VM_HASH_COUNT == 0 && (start <= VM_ASIZE || (VM_ASIZE == 0 && start == 1))
        //                (contiguous array fill -> VM_ASIZE = max(VM_ASIZE, stop + 1)).
        const b2_untracked = try a.label();
        const b2_do_tracked_inside = try a.label();
        const b2_do_tracked_grow = try a.label();
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.jcc(.e, b2_untracked);
        // Tracked: check Fast Path B (`stop < VM_ASIZE`)
        try a.cmpRegMem(.r9, .rdi, Tbl.VM_ASIZE);
        try a.jcc(.b, b2_do_tracked_inside);
        // Check Fast Path A
        if (bf.val_state != 0) {
            try a.cmpRegImm32(.r10, 1);
            try a.jcc(.ne, fallback);
            try a.cmpQwordMemImm8(.rdi, Tbl.VM_HASH_COUNT, 0);
            try a.jcc(.ne, fallback);
            try a.movRegMem(.rax, .rdi, Tbl.VM_ASIZE);
            try a.cmpRegReg(.r8, .rax);
            try a.jcc(.be, b2_do_tracked_grow);
            try a.testRegReg(.rax, .rax);
            try a.jcc(.ne, fallback);
            try a.cmpRegImm32(.r8, 1);
            try a.jcc(.e, b2_do_tracked_grow);
        }
        try a.jmp(fallback);

        // Fast Path A: unit-step fill + update VM_ASIZE = max(VM_ASIZE, stop + 1) + dirty bins
        try a.bindRawLabel(b2_do_tracked_grow);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rcx, bf.val_state);
        try a.callLabel(rtl.bool_fill_2bit);
        try cache.loadRegVal(a, f, fl, bf.tbl_reg, .rdi);
        try cache.loadRegVal(a, f, fl, for_base_reg + 1, .r9);
        try a.incReg(.r9); // stop + 1
        const grow_as_ok = try a.label();
        try a.cmpRegMem(.r9, .rdi, Tbl.VM_ASIZE);
        try a.jcc(.be, grow_as_ok);
        try a.movMemReg(.rdi, Tbl.VM_ASIZE, .r9);
        try a.bindRawLabel(grow_as_ok);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.orRegImm32(.rax, Tbl.FLAG_BINS_DIRTY);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rdi, Tbl.FLAGS, .rax);
        try a.movMemImm32(.rdi, Tbl.BOOL_SEEN_MASK, 0);
        try a.jmp(after_loop_lbl);

        // Fast Path B: strictly inside VM_ASIZE -> fill or stride + dirty bins
        try a.bindRawLabel(b2_do_tracked_inside);
        const b2_ti_stride = try a.label();
        const b2_ti_mark = try a.label();
        try a.cmpRegImm32(.r10, 1);
        try a.jcc(.ne, b2_ti_stride);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rcx, bf.val_state);
        try a.callLabel(rtl.bool_fill_2bit);
        try a.jmp(b2_ti_mark);
        try a.bindRawLabel(b2_ti_stride);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegReg(.rcx, .r10);
        try a.movRegImm32(.r8, bf.val_state);
        try a.callLabel(rtl.bool_stride_2bit);
        try a.bindRawLabel(b2_ti_mark);
        try cache.loadRegVal(a, f, fl, bf.tbl_reg, .rdi);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.orRegImm32(.rax, Tbl.FLAG_BINS_DIRTY);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rdi, Tbl.FLAGS, .rax);
        try a.movMemImm32(.rdi, Tbl.BOOL_SEEN_MASK, 0);
        try a.jmp(after_loop_lbl);

        // Untracked: direct B4/B5 call
        try a.bindRawLabel(b2_untracked);
        const b2_stride = try a.label();
        try a.cmpRegImm32(.r10, 1);
        try a.jcc(.ne, b2_stride);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rcx, bf.val_state);
        try a.callLabel(rtl.bool_fill_2bit);
        try a.jmp(after_loop_lbl);

        try a.bindRawLabel(b2_stride);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegReg(.rcx, .r10);
        try a.movRegImm32(.r8, bf.val_state);
        try a.callLabel(rtl.bool_stride_2bit);
        try a.jmp(after_loop_lbl);
    } else {
        // B2 (`bool_1byte`): unit-step B4 fill (strided falls back to scalar loop)
        try a.cmpRegImm32(.r10, 1);
        try a.jcc(.ne, fallback);
        const b8_untracked = try a.label();
        const b8_tracked_inside = try a.label();
        const b8_tracked_grow = try a.label();
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
        try a.jcc(.e, b8_untracked);
        try a.cmpRegMem(.r9, .rdi, Tbl.VM_ASIZE);
        try a.jcc(.b, b8_tracked_inside);
        if (bf.val_state != 0) {
            try a.cmpQwordMemImm8(.rdi, Tbl.VM_HASH_COUNT, 0);
            try a.jcc(.ne, fallback);
            try a.movRegMem(.rax, .rdi, Tbl.VM_ASIZE);
            try a.cmpRegReg(.r8, .rax);
            try a.jcc(.be, b8_tracked_grow);
            try a.testRegReg(.rax, .rax);
            try a.jcc(.ne, fallback);
            try a.cmpRegImm32(.r8, 1);
            try a.jcc(.e, b8_tracked_grow);
        }
        try a.jmp(fallback);

        try a.bindRawLabel(b8_tracked_grow);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rcx, bf.val_state);
        try a.callLabel(rtl.bool_fill_1byte);
        try cache.loadRegVal(a, f, fl, bf.tbl_reg, .rdi);
        try cache.loadRegVal(a, f, fl, for_base_reg + 1, .r9);
        try a.incReg(.r9);
        const b8_as_ok = try a.label();
        try a.cmpRegMem(.r9, .rdi, Tbl.VM_ASIZE);
        try a.jcc(.be, b8_as_ok);
        try a.movMemReg(.rdi, Tbl.VM_ASIZE, .r9);
        try a.bindRawLabel(b8_as_ok);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.orRegImm32(.rax, Tbl.FLAG_BINS_DIRTY);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rdi, Tbl.FLAGS, .rax);
        try a.movMemImm32(.rdi, Tbl.BOOL_SEEN_MASK, 0);
        try a.jmp(after_loop_lbl);

        try a.bindRawLabel(b8_tracked_inside);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rcx, bf.val_state);
        try a.callLabel(rtl.bool_fill_1byte);
        try cache.loadRegVal(a, f, fl, bf.tbl_reg, .rdi);
        try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
        try a.orRegImm32(.rax, Tbl.FLAG_BINS_DIRTY);
        try a.andRegImm32(.rax, ~@as(i32, Tbl.FLAG_BORDER_VALID));
        try a.movByteMemReg(.rdi, Tbl.FLAGS, .rax);
        try a.movMemImm32(.rdi, Tbl.BOOL_SEEN_MASK, 0);
        try a.jmp(after_loop_lbl);

        try a.bindRawLabel(b8_untracked);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rcx, bf.val_state);
        try a.callLabel(rtl.bool_fill_1byte);
        try a.jmp(after_loop_lbl);
    }

    try a.bindRawLabel(fallback);
}

/// 4-lane scalar integer recurrence fast path (ported from trialed `dense-loop-v1` `dense_loop_lanes.zig`).
/// Evaluates `4 * floor((dist >> 2) / abs(step))` iterations using 4 independent accumulator lanes,
/// leaving at least 1 iteration for the scalar loop so latch/bounds semantics are 100% exact even on full i64 range.
fn emitLanesLoop(
    a: *CheckedAsm,
    fl: *const layout.FuncLayout,
    lnp: *const plan.LanesPlan,
    for_base_reg: u16,
) !void {
    try a.flushAll();
    const skip_all = try a.label();

    // Runtime tag guards: init, limit, step, all accumulators, and optional invariant must be `.int`.
    if (!a.tagSlotIsRead(for_base_reg) or !a.tagSlotIsRead(for_base_reg + 1) or !a.tagSlotIsRead(for_base_reg + 2)) {
        return error.PlanInvariantViolation;
    }
    try a.cmpQwordMemImm8(.rbp, fl.regTagOff(for_base_reg), @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, skip_all);
    try a.cmpQwordMemImm8(.rbp, fl.regTagOff(for_base_reg + 1), @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, skip_all);
    try a.cmpQwordMemImm8(.rbp, fl.regTagOff(for_base_reg + 2), @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, skip_all);
    for (lnp.reds[0..lnp.red_count]) |red| {
        if (!a.tagSlotIsRead(red.acc_reg)) return error.PlanInvariantViolation;
        try a.cmpQwordMemImm8(.rbp, fl.regTagOff(red.acc_reg), @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, skip_all);
    }
    if (lnp.invariant_reg) |inv_r| {
        if (!a.tagSlotIsRead(inv_r)) return error.PlanInvariantViolation;
        try a.cmpQwordMemImm8(.rbp, fl.regTagOff(inv_r), @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, skip_all);
    }

    // 4 pushes = 32 bytes (keeps stack 16-byte aligned).
    try a.push(.rbx);
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    const skip_pop = try a.label();
    const have_dist = try a.label();
    const step_neg = try a.label();

    try a.movRegMem(.rbx, .rbp, fl.regPayloadOff(for_base_reg)); // init
    try a.movRegMem(.r15, .rbp, fl.regPayloadOff(for_base_reg + 1)); // limit
    try a.movRegMem(.rcx, .rbp, fl.regPayloadOff(for_base_reg + 2)); // step
    try a.testRegReg(.rcx, .rcx);
    try a.jcc(.l, step_neg);
    // Ascending: dist = limit - init
    try a.subRegReg(.r15, .rbx);
    try a.jmp(have_dist);
    try a.bindRawLabel(step_neg);
    // Descending: dist = init - limit, abs_step = -step (MIN_INT64 overflows -> skip to scalar tail)
    try a.movRegReg(.r11, .r15);
    try a.movRegReg(.r15, .rbx);
    try a.subRegReg(.r15, .r11);
    try a.negReg(.rcx);
    try a.jcc(.o, skip_pop);
    try a.bindRawLabel(have_dist);

    // q = floor((dist >> 2) / abs_step) in r15; always >= 0 and 4*q < total_iters.
    try a.shrRegImm8(.r15, 2);
    try a.movRegReg(.rax, .r15);
    try a.cqo();
    try a.idivReg(.rcx);
    try a.movRegReg(.r15, .rax);
    try a.testRegReg(.r15, .r15);
    try a.jcc(.e, skip_pop);

    // Independent 4-lane reduction pass per accumulator (exact in Z/(2^64)).
    for (lnp.reds[0..lnp.red_count]) |red| {
        const sums = [_]cache.Reg{ .r8, .r9, .r10, .r11 };
        const terms = [_]cache.Reg{ .rax, .rcx, .rdx, .rsi };
        try a.movRegReg(.r13, .r15);
        try a.movRegImm64(.r14, red.slope);
        try a.movRegImm64(.rax, red.bias);
        if (lnp.invariant_reg) |inv_r| {
            try a.movRegMem(.rcx, .rbp, fl.regPayloadOff(inv_r));
            if (red.x_slope != 0) {
                try a.movRegImm64(.r11, red.x_slope);
                try a.imulRegReg(.r11, .rcx);
                try a.addRegReg(.r14, .r11);
            }
            if (red.x_bias != 0) {
                try a.movRegImm64(.r11, red.x_bias);
                try a.imulRegReg(.r11, .rcx);
                try a.addRegReg(.rax, .r11);
            }
        }
        // term0 = bias + x_bias * inv + init * d_slope
        try a.movRegReg(.rcx, .rbx);
        try a.imulRegReg(.rcx, .r14);
        try a.addRegReg(.rax, .rcx);
        // d_step = d_slope * signed_step
        try a.movRegMem(.r11, .rbp, fl.regPayloadOff(for_base_reg + 2));
        try a.imulRegReg(.r14, .r11);
        // Initialize 4 lane sums & 4 lane terms
        try a.movRegMem(sums[0], .rbp, fl.regPayloadOff(red.acc_reg));
        for (1..4) |j| {
            try a.xorRegReg(sums[j], sums[j]);
            try a.movRegReg(terms[j], terms[j - 1]);
            try a.addRegReg(terms[j], .r14);
        }
        try a.shlRegImm8(.r14, 2); // d_step4 = 4 * d_step
        const lane_start = try a.label();
        try a.bindRawLabel(lane_start);
        for (sums, terms) |sum_r, term_r| {
            try a.addRegReg(sum_r, term_r);
            try a.addRegReg(term_r, .r14);
        }
        try a.subRegImm32(.r13, 1);
        try a.jcc(.ne, lane_start);
        for (sums[1..]) |sum_r| try a.addRegReg(sums[0], sum_r);
        try a.movMemReg(.rbp, fl.regPayloadOff(red.acc_reg), sums[0]);
    }

    // Advance init & idx by (q << 2) * signed_step for the scalar tail.
    try a.shlRegImm8(.r15, 2);
    try a.movRegMem(.r11, .rbp, fl.regPayloadOff(for_base_reg + 2));
    try a.imulRegReg(.r15, .r11);
    try a.addRegReg(.rbx, .r15);
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg), .rbx);
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 3), .rbx);

    try a.bindRawLabel(skip_pop);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
    try a.pop(.rbx);
    try a.bindRawLabel(skip_all);
}

/// Loads the `Table*` for hoisted slot `slot` into `.rdi`, jumping to `on_fail` (if non-null) when any tag is not `.table`.
/// Clobbers `.rax`, `.rdi`.
fn emitLoadHoistedSlotTablePtr(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    slot: plan.HoistedDenseSlot,
    on_fail: ?Label,
) !void {
    const Tbl = layout.Tbl;
    if (slot.upval_idx_opt) |uv| {
        try a.movRegMem(.rdi, .rbp, layout.FrameHdr.CLOSURE_ENV);
        try a.movRegMem(.rdi, .rdi, layout.ClosureObj.cellOff(uv));
        if (on_fail) |fail_lbl| {
            try a.movRegMem(.rax, .rdi, 8);
            try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
            try a.jcc(.ne, fail_lbl);
        }
        try a.movRegMem(.rdi, .rdi, 0);
    } else {
        if (on_fail != null and !slot.tbl_pure_table) {
            try cache.loadReg(a, f, fl, slot.tbl_reg, .rdi, .rax);
            try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
            try a.jcc(.ne, on_fail.?);
        } else {
            try cache.loadRegVal(a, f, fl, slot.tbl_reg, .rdi);
        }
        if (slot.field_idx_opt) |fi| {
            if (on_fail) |fail_lbl| {
                try a.movRegMem(.rax, .rdi, Tbl.recFieldTagOff(fi));
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, fail_lbl);
            }
            try a.movRegMem(.rdi, .rdi, Tbl.recFieldPayloadOff(fi));
        } else if (slot.index2_key_reg) |kr| {
            // Outer `.boxed9` 2D row lookup: `rdi = outer_tbl[kr]` (uses only rax, rcx, rsi, rdi).
            if (on_fail) |fail_lbl| {
                try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.boxed9));
                try a.jcc(.ne, fail_lbl);
                try cache.loadReg(a, f, fl, kr, .rcx, .rax);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, fail_lbl);
                try a.subRegImm32(.rcx, 1);
                try a.cmpRegMem(.rcx, .rdi, Tbl.LEN_OR_MASK);
                try a.jcc(.ae, fail_lbl);
                try a.movRegMem(.rsi, .rdi, Tbl.AUX_PTR);
                try a.loadRegMemSib(.rax, .rsi, .rcx, 1, false, 0);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, fail_lbl);
                try a.movRegMem(.rax, .rdi, Tbl.DATA_PTR);
                try a.loadRegMemSib(.rdi, .rax, .rcx, 8, true, 0);
            } else {
                try cache.loadRegVal(a, f, fl, kr, .rcx);
                try a.subRegImm32(.rcx, 1);
                try a.movRegMem(.rax, .rdi, Tbl.DATA_PTR);
                try a.loadRegMemSib(.rdi, .rax, .rcx, 8, true, 0);
            }
        }
    }
}

/// Evaluates a loop-invariant `HoistedBaseExpr` (`len in 1..4`) without clobbering `r8`/`r9`/`rdi` (or `rax` when `!check_tags`).
/// Returns the scratch register holding the resulting 64-bit signed integer base.
fn emitEvalHoistedBaseExpr(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    expr: plan.HoistedBaseExpr,
    check_tags: bool,
    on_fail: ?Label,
) !cache.Reg {
    const tmp_regs = [4]cache.Reg{ .r10, .r11, .rcx, .rsi };
    for (expr.ops[0..expr.len], 0..) |bop, ki| {
        const dst = tmp_regs[ki];
        if (bop.lhs < 4) {
            try a.movRegReg(dst, tmp_regs[bop.lhs]);
        } else {
            const lr = bop.lhs - 4;
            if (check_tags) {
                try cache.loadReg(a, f, fl, lr, dst, .rdx);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, on_fail.?);
            } else {
                try cache.loadRegVal(a, f, fl, lr, dst);
            }
        }
        switch (bop.kind) {
            .add_ri => {
                try a.addRegImm32(dst, bop.imm);
                if (on_fail) |of| try a.jcc(.o, of);
            },
            .sub_ri => {
                try a.subRegImm32(dst, bop.imm);
                if (on_fail) |of| try a.jcc(.o, of);
            },
            .mul_ri => {
                try a.imulRegRegImm32(dst, dst, bop.imm);
                if (on_fail) |of| try a.jcc(.o, of);
            },
            .add_rr, .sub_rr, .mul_rr => {
                const rhs_r: cache.Reg = if (bop.rhs < 4) tmp_regs[bop.rhs] else blk_r: {
                    const rr = bop.rhs - 4;
                    if (check_tags) {
                        try cache.loadReg(a, f, fl, rr, .rdx, .rax);
                        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
                        try a.jcc(.ne, on_fail.?);
                    } else {
                        try cache.loadRegVal(a, f, fl, rr, .rdx);
                    }
                    break :blk_r .rdx;
                };
                switch (bop.kind) {
                    .add_rr => try a.addRegReg(dst, rhs_r),
                    .sub_rr => try a.subRegReg(dst, rhs_r),
                    .mul_rr => try a.imulRegReg(dst, rhs_r),
                    else => {},
                }
                if (on_fail) |of| try a.jcc(.o, of);
            },
        }
    }
    return tmp_regs[expr.len - 1];
}

fn emitHoistedDensePreheader(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    fp: *const plan.FuncPlan,
    lp: *const plan.LoopPlan,
    rtl: *RtLabels,
    for_base_reg: u16,
    on_fail: ?Label,
) !void {
    try a.flushAll();
    const Tbl = layout.Tbl;
    const done = on_fail orelse try a.label();

    // Preheader LICM: compute pure fault-free loop-invariant header-block expressions once before
    // Pass 1 (so 2D/offset expressions like `a[(i-1)*n + j]` are ready for `slot.base_reg` checks).
    if (on_fail != null and lp.licm_count > 0) {
        for (lp.licm_pcs[0..lp.licm_count]) |lpc| {
            _ = try ops.emit(a, prog, f, fl, &fp.pcs[lpc], rtl, lpc, f.proto.code[lpc]);
        }
        try a.flushAll();
    }

    // Part A (independent of loop init/limit/step): preload read-only closed-record fields
    // and arbitrary-index read-only dense tables (`a[idx]` or `cfg.arr[idx]`).
    for (0..lp.hoisted_field_count) |hfi| {
        const hf = lp.hoisted_fields[hfi];
        try cache.loadRegVal(a, f, fl, hf.tbl_reg, .rdi);
        try a.movRegMem(.rax, .rdi, Tbl.recFieldPayloadOff(hf.field_idx));
        try a.movRegMem(.rdx, .rdi, Tbl.recFieldTagOff(hf.field_idx));
        try a.movMemReg(.rbp, fl.hoistedFieldValOff(@intCast(hfi)), .rax);
        try a.movMemReg(.rbp, fl.hoistedFieldTagOff(@intCast(hfi)), .rdx);
    }

    var has_shifted_slot = false;
    for (0..lp.hoisted_count) |si| {
        try a.movMemImm32(.rbp, fl.hoistedPtrOff(@intCast(si)), 0);
        if (!lp.hoisted_tables[si].any_index) has_shifted_slot = true;
    }
    for (0..lp.hoisted_count) |si| {
        const slot = lp.hoisted_tables[si];
        if (!slot.any_index) continue;
        const skip_any = if (on_fail) |of| of else try a.label();
        try emitLoadHoistedSlotTablePtr(a, f, fl, slot, skip_any);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(slot.kind));
        try a.jcc(.ne, skip_any);
        try a.movRegMem(.rax, .rdi, Tbl.DATA_PTR);
        try a.movMemReg(.rbp, fl.hoistedPtrOff(@intCast(si)), .rax);
        if (slot.ptr_gpr_idx) |pg| {
            if (on_fail != null) try a.movRegReg(cache.physGpr(pg), .rax);
        }
        const bound_off: i32 = if (slot.kind.is3StateIndexed()) Tbl.CAP else Tbl.LEN_OR_MASK;
        try a.movRegMem(.rax, .rdi, bound_off);
        try a.movMemReg(.rbp, fl.hoistedAuxOff(@intCast(si)), .rax);
        if (on_fail == null) try a.bindRawLabel(skip_any);
    }

    if (!has_shifted_slot and !lp.scalar_int_for_guard) return;

    var any_step_one = false;
    for (0..lp.hoisted_count) |si| {
        const s = lp.hoisted_tables[si];
        if (!s.any_index and (s.step_must_be_one or (s.is_write and !s.in_place_rw))) any_step_one = true;
    }

    // Part B: Guard shifted-index slots (canonicalize [r8, r9] = [min_i, max_i]).
    if (lp.counted_while) |cw| {
        try cache.loadReg(a, f, fl, cw.iv_reg, .r8, .rax);
        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
        try a.jcc(.ne, done);
        if (cw.lim_reg) |lr| {
            try cache.loadReg(a, f, fl, lr, .r9, .rax);
            try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, done);
        } else {
            try a.movRegImm64(.r9, cw.lim_const);
        }
        if (!cw.inclusive) {
            try a.subRegImm32(.r9, 1);
            try a.jcc(.o, done);
        }
        try a.cmpRegReg(.r9, .r8);
        try a.jcc(.l, done);
    } else {
        if (lp.for_int_fast) {
            try cache.loadRegVal(a, f, fl, for_base_reg, .r8);
            try cache.loadRegVal(a, f, fl, for_base_reg + 1, .r9);
            if (!lp.for_const_step_one) {
                try cache.loadRegVal(a, f, fl, for_base_reg + 2, .rdx);
            }
        } else {
            try cache.loadReg(a, f, fl, for_base_reg, .r8, .rax);
            try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, done);

            try cache.loadReg(a, f, fl, for_base_reg + 1, .r9, .rax);
            try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, done);

            try cache.loadReg(a, f, fl, for_base_reg + 2, .rdx, .rax);
            try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, done);
        }
        if (lp.for_const_step_one) {
            try a.cmpRegReg(.r9, .r8);
            try a.jcc(.l, done);
        } else if (any_step_one) {
            try a.cmpRegReg(.r9, .r8);
            try a.jcc(.l, done);
            try a.cmpRegImm32(.rdx, 1);
            try a.jcc(.ne, done);
        } else {
            const pos_step = try a.label();
            const bounds_ready = try a.label();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, done);
            try a.jcc(.g, pos_step);
            // Descending loop (`step < 0`): require `init (r8) >= limit (r9)` and swap so `r8 = min_i <= max_i = r9`.
            try a.cmpRegReg(.r8, .r9);
            try a.jcc(.l, done);
            try a.movRegReg(.rax, .r8);
            try a.movRegReg(.r8, .r9);
            try a.movRegReg(.r9, .rax);
            try a.jmp(bounds_ready);
            try a.bindRawLabel(pos_step);
            try a.cmpRegReg(.r9, .r8);
            try a.jcc(.l, done);
            try a.bindRawLabel(bounds_ready);
        }
    }

    // Pass 1: Validate ALL shifted write, in-place RW, & read slot tags, kinds, border flags, and shifted bounds (ZERO mutations yet!).
    for (0..lp.hoisted_count) |si| {
        const slot = lp.hoisted_tables[si];
        if (slot.any_index) continue;
        // Effective [lo, hi] in (r10, r11): either [r8, r9] directly, [base_reg + r8, base_reg + r9],
        // [base_reg - r9, base_reg - r8] (`neg_iv`), or [scale * r8, scale * r9] (scale in 2..8) with strict overflow guards.
        const lo_r: cache.Reg = if (slot.base_reg != null or slot.base_expr.len > 0) blk: {
            // Restrict |iv| <= 2^30 so `-iv`, `iv + ioff`, and `base * elem_size` never overflow i64.
            try a.cmpRegImm32(.r8, -(1 << 30));
            try a.jcc(.l, done);
            try a.cmpRegImm32(.r9, (1 << 30));
            try a.jcc(.g, done);
            if (slot.base_reg) |br| {
                try cache.loadReg(a, f, fl, br, .rsi, .rax);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, done);
            } else {
                const base_r = try emitEvalHoistedBaseExpr(a, f, fl, slot.base_expr, true, done);
                if (base_r != .rsi) try a.movRegReg(.rsi, base_r);
            }
            if (slot.neg_iv) {
                try a.movRegReg(.r10, .rsi);
                try a.subRegReg(.r10, .r9);
                try a.jcc(.o, done);
                try a.movRegReg(.r11, .rsi);
                try a.subRegReg(.r11, .r8);
                try a.jcc(.o, done);
            } else {
                try a.movRegReg(.r10, .r8);
                try a.addRegReg(.r10, .rsi);
                try a.jcc(.o, done);
                try a.movRegReg(.r11, .r9);
                try a.addRegReg(.r11, .rsi);
                try a.jcc(.o, done);
            }
            break :blk .r10;
        } else if (slot.scale > 1) blk_sc: {
            // Restrict |lo|, |hi| <= 2^26 so `scale * lo` and `scale * hi` (scale <= 8) never overflow.
            try a.cmpRegImm32(.r8, -(1 << 26));
            try a.jcc(.l, done);
            try a.cmpRegImm32(.r9, (1 << 26));
            try a.jcc(.g, done);
            switch (slot.scale) {
                2 => {
                    try a.leaRegMemSib(.r10, .r8, .r8, 1, 0);
                    try a.leaRegMemSib(.r11, .r9, .r9, 1, 0);
                },
                4 => {
                    try a.movRegReg(.r10, .r8);
                    try a.shlRegImm8(.r10, 2);
                    try a.movRegReg(.r11, .r9);
                    try a.shlRegImm8(.r11, 2);
                },
                8 => {
                    try a.movRegReg(.r10, .r8);
                    try a.shlRegImm8(.r10, 3);
                    try a.movRegReg(.r11, .r9);
                    try a.shlRegImm8(.r11, 3);
                },
                else => {
                    try a.imulRegRegImm32(.r10, .r8, slot.scale);
                    try a.imulRegRegImm32(.r11, .r9, slot.scale);
                },
            }
            break :blk_sc .r10;
        } else .r8;
        const hi_r: cache.Reg = if (slot.base_reg != null or slot.base_expr.len > 0 or slot.scale > 1) .r11 else .r9;
        // Overflow-proof shifted range checks: lo + min_off >= 1  <=>  lo >= 1 - min_off
        try a.cmpRegImm32(lo_r, 1 - @as(i32, slot.min_off));
        try a.jcc(.l, done);
        try a.cmpRegImm32(hi_r, (1 << 30) - @as(i32, slot.max_off));
        try a.jcc(.g, done);
        try emitLoadHoistedSlotTablePtr(a, f, fl, slot, done);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(slot.kind));
        try a.jcc(.ne, done);
        if (slot.in_place_rw) {
            if (!slot.kind.isHoleFreeDense()) {
                try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
                try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER | Tbl.FLAG_OWNS_CHILDREN);
                try a.jcc(.ne, done);
            }
            try a.movRegReg(.rcx, hi_r);
            if (slot.max_off != 0) try a.addRegImm32(.rcx, slot.max_off);
            try a.cmpRegMem(.rcx, .rdi, Tbl.LEN_OR_MASK);
            try a.jcc(.g, done);
        } else if (slot.is_write) {
            if (slot.kind.isHoleFreeDense()) {
                try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
                try a.incReg(.rax);
                try a.cmpRegReg(lo_r, .rax);
                try a.jcc(.g, done);
            } else {
                // B6/boxed9: if border tracking or child ownership is active at runtime, skip hoisted writes.
                try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
                try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER | Tbl.FLAG_OWNS_CHILDREN);
                try a.jcc(.ne, done);
            }
        } else {
            try a.movRegReg(.rcx, hi_r);
            if (slot.max_off != 0) try a.addRegImm32(.rcx, slot.max_off);
            if (slot.kind.is3StateIndexed()) {
                try a.cmpRegMem(.rcx, .rdi, Tbl.CAP);
                try a.jcc(.g, done);
            } else {
                try a.cmpRegMem(.rcx, .rdi, Tbl.LEN_OR_MASK);
                try a.jcc(.g, done);
            }
        }
    }

    // Pass 2: All guards succeeded — pre-reserve grow-write slots & update 3-state touched prefix.
    for (0..lp.hoisted_count) |si| {
        const slot = lp.hoisted_tables[si];
        if (slot.any_index or !slot.is_write or slot.in_place_rw) continue;
        try cache.loadRegVal(a, f, fl, for_base_reg + 1, .r9);
        try emitLoadHoistedSlotTablePtr(a, f, fl, slot, null);
        if (!slot.kind.isHoleFreeDense()) {
            const high_ok = try a.label();
            try a.cmpRegMem(.r9, .rdi, Tbl.LEN_OR_MASK);
            try a.jcc(.be, high_ok);
            try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .r9);
            try a.bindRawLabel(high_ok);
        }
        const has_cap = try a.label();
        try a.cmpRegMem(.r9, .rdi, Tbl.CAP);
        try a.jcc(.be, has_cap);
        try a.movRegReg(.rsi, .r9);
        try a.movRegImm32(.rdx, slot.kind.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(slot.kind));
        try a.callLabel(rtl.dense_reserve);
        try a.bindRawLabel(has_cap);
    }

    // Pass 3: Store every shifted slot's post-reserve `DATA_PTR` (adjusted by `base_reg * elem_size` if set)
    // and `AUX_PTR` for `.boxed9` into frame slots (plus optional callee-saved GPR pins for `hoisted_fast_version`).
    for (0..lp.hoisted_count) |si| {
        const slot = lp.hoisted_tables[si];
        if (slot.any_index) continue;
        try emitLoadHoistedSlotTablePtr(a, f, fl, slot, null);
        try a.movRegMem(.rax, .rdi, Tbl.DATA_PTR);
        if (slot.base_reg != null or slot.base_expr.len > 0) {
            if (slot.base_reg) |br| {
                try cache.loadRegVal(a, f, fl, br, .rcx);
            } else {
                const base_r = try emitEvalHoistedBaseExpr(a, f, fl, slot.base_expr, false, null);
                if (base_r != .rcx) try a.movRegReg(.rcx, base_r);
            }
            if (slot.kind == .dense_i64 or slot.kind == .dense_f64) {
                try a.shlRegImm8(.rcx, 3);
            }
            try a.addRegReg(.rax, .rcx);
        }
        try a.movMemReg(.rbp, fl.hoistedPtrOff(@intCast(si)), .rax);
        if (slot.ptr_gpr_idx) |pg| {
            if (on_fail != null) {
                try a.movRegReg(cache.physGpr(pg), .rax);
            }
        }
        if (slot.kind == .boxed9) {
            try a.movRegMem(.rax, .rdi, Tbl.AUX_PTR);
            try a.movMemReg(.rbp, fl.hoistedAuxOff(@intCast(si)), .rax);
        } else if (!slot.is_write and !slot.in_place_rw and slot.kind.isDense() and slot.base_reg == null and slot.base_expr.len == 0) {
            const bound_off: i32 = if (slot.kind.is3StateIndexed()) Tbl.CAP else Tbl.LEN_OR_MASK;
            try a.movRegMem(.rax, .rdi, bound_off);
            try a.movMemReg(.rbp, fl.hoistedAuxOff(@intCast(si)), .rax);
        }
    }

    if (on_fail == null) {
        try a.bindRawLabel(done);
    }
}

fn applyFastFactTags(base: proof.Fact, tags: u8) proof.Fact {
    var out = base;
    out.tags = tags;
    if (tags != proof.TAG_INT and out.const_kind == .int) out.const_kind = .top;
    if (tags != proof.TAG_FLOAT and out.const_kind == .float) out.const_kind = .top;
    if (tags != proof.TAG_BOOL and out.const_kind == .boolean) out.const_kind = .top;
    return out;
}

fn emitFastHoistedLoop(
    mem: std.mem.Allocator,
    a: *CheckedAsm,
    prog: *const cfg.Program,
    lay: *const layout.LayoutResult,
    pl: *const plan.Plan,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    fp: *const plan.FuncPlan,
    lp: *const plan.LoopPlan,
    contract_opt: ?cache.PhysState,
    rtl: *RtLabels,
    pc_labels: []const Label,
    is_target: []const bool,
    for_base_reg: u16,
    after_pc: u32,
    split_slow_hdr: ?Label,
) !void {
    const code = f.proto.code;
    const linfo = f.loops[lp.loop_id];
    const fast_exit = try a.label();
    const fast_labels = try mem.alloc(Label, pc_labels.len);
    @memcpy(fast_labels, pc_labels);
    const eff_contract: ?cache.PhysState = blk_ec: {
        if (lp.fast_pin_count == 0) break :blk_ec contract_opt;
        var fc = contract_opt orelse cache.PhysState.empty();
        for (lp.fast_pins[0..lp.fast_pin_count]) |pin| {
            if (f.reg_captured[pin.reg] or pin.phys_idx >= 8) continue;
            if (pin.is_float) {
                fc.xmm[pin.phys_idx] = .{
                    .active = true,
                    .vm_reg = pin.reg,
                    .stack_off = fl.regPayloadOff(pin.reg),
                    .dirty = true,
                    .val_tag = .float,
                    .is_float = true,
                };
            } else {
                fc.gpr[pin.phys_idx] = .{
                    .active = true,
                    .vm_reg = pin.reg,
                    .stack_off = fl.regPayloadOff(pin.reg),
                    .dirty = true,
                    .val_tag = pin.val_tag,
                    .is_float = false,
                };
            }
        }
        break :blk_ec fc;
    };
    var lpc: u32 = linfo.header_pc;
    while (lpc <= linfo.latch_pc and lpc < fast_labels.len) : (lpc += 1) {
        fast_labels[lpc] = try a.label();
        if (is_target[lpc]) {
            if (eff_contract) |c| {
                try a.setLabelContract(fast_labels[lpc], c);
            }
        }
    }
    if (after_pc < fast_labels.len) {
        fast_labels[after_pc] = fast_exit;
    }

    var has_direct_shifted_ovf = false;
    if (lp.counted_while == null) {
        for (0..lp.hoisted_count) |si| {
            const hs = lp.hoisted_tables[si];
            if (!hs.any_index and hs.base_reg == null) {
                has_direct_shifted_ovf = true;
                break;
            }
        }
    }
    rtl.hoisted_fast_active = true;
    rtl.hoisted_fast_no_ovf_latch_pc = if (has_direct_shifted_ovf) linfo.latch_pc else null;
    rtl.hoisted_ptr_gpr = @splat(null);
    rtl.hoisted_carried_phys = @splat(null);
    for (0..lp.hoisted_count) |si| {
        rtl.hoisted_ptr_gpr[si] = lp.hoisted_tables[si].ptr_gpr_idx;
        rtl.hoisted_carried_phys[si] = lp.hoisted_tables[si].carried_phys_idx;
    }
    defer {
        rtl.hoisted_fast_active = false;
        rtl.hoisted_fast_no_ovf_latch_pc = null;
        rtl.hoisted_ptr_gpr = @splat(null);
        rtl.hoisted_carried_phys = @splat(null);
        rtl.promoted_count = 0;
        rtl.promoted_upval_count = 0;
        a.clearPromotedLocals();
        rtl.hoisted_f64_count = 0;
    }
    if (lp.promoted_count > 0) {
        try emitPromotedFieldsPreheader(a, f, fl, lp, rtl);
    }
    if (lp.promoted_cell_count > 0) {
        try emitPromotedCellsPreheader(a, f, fl, lp, rtl);
    }
    if (lp.hoisted_f64_const_count > 0) {
        for (0..lp.hoisted_f64_const_count) |hci| {
            const hc = lp.hoisted_f64_consts[hci];
            const k = try a.constF64(hc.fbits);
            try a.movsdRegRip(cache.physXmm(hc.phys_idx), k);
            rtl.hoisted_f64_consts[hci] = .{ .fbits = hc.fbits, .phys_idx = hc.phys_idx };
        }
        rtl.hoisted_f64_count = lp.hoisted_f64_const_count;
    }
    // Pre-load loop-carried recurrence element `a[init - step]` into its dedicated register before loop header.
    for (0..lp.hoisted_count) |si| {
        const slot = lp.hoisted_tables[si];
        if (slot.carried_phys_idx) |cphys| {
            const ptr_reg: cache.Reg = if (slot.ptr_gpr_idx) |pg| cache.physGpr(pg) else blk_cp: {
                try a.movRegMem(.r10, .rbp, fl.hoistedPtrOff(@intCast(si)));
                break :blk_cp .r10;
            };
            try cache.loadRegVal(a, f, fl, for_base_reg + 3, .rdx);
            const pre_off: i32 = (-@as(i32, slot.carried_step)) - 1;
            if (slot.kind == .dense_f64) {
                try a.movsdRegMemSib(cache.physXmm(cphys), ptr_reg, .rdx, pre_off * 8);
            } else {
                try a.loadRegMemSib(cache.physGpr(cphys), ptr_reg, .rdx, 8, false, pre_off * 8);
            }
        }
    }

    const loop_span: usize = @intCast(linfo.latch_pc - linfo.header_pc + 1);

    // Detect provably-always-taken 1-instruction bypasses (`a[i] or const` in fast interior where `a[i]` is non-nil)
    // and count remaining incoming branch targets so elided jumps don't create unnecessary `bindLabel` flush barriers.
    const fast_skip_or = try mem.alloc(bool, loop_span);
    @memset(fast_skip_or, false);
    const fast_label_refs = try mem.alloc(u16, loop_span);
    @memset(fast_label_refs, 0);
    if (loop_span <= 257) {
        // Pass 1: mark every PC that is an explicit branch target anywhere in the function.
        const explicit_tgt = try mem.alloc(bool, loop_span);
        @memset(explicit_tgt, false);
        for (code, 0..) |cins, cpc_u| {
            switch (cins.op) {
                .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k, .for_prep, .for_loop => {
                    const tgt_i: i64 = @as(i64, @intCast(cpc_u)) + 1 + @as(i64, cins.aux);
                    if (tgt_i >= @as(i64, @intCast(linfo.header_pc)) and tgt_i <= @as(i64, @intCast(linfo.latch_pc))) {
                        explicit_tgt[@intCast(tgt_i - @as(i64, @intCast(linfo.header_pc)))] = true;
                    }
                },
                else => {},
            }
        }
        // Pass 2: elide provably-always-taken 1-instruction `expr or const` bypasses and count remaining branch targets.
        var r_pc: u32 = linfo.header_pc;
        while (r_pc <= linfo.latch_pc and r_pc < code.len) : (r_pc += 1) {
            const rins = code[r_pc];
            var rpp = fp.pcs[r_pc];
            if (rpp.fast_has_refinement) {
                rpp.lhs_fact = applyFastFactTags(rpp.lhs_fact, rpp.fast_lhs_tags);
            }
            const always_skip_one = switch (rins.op) {
                .jmp_if_true => rpp.lhs_fact.tags != 0 and (rpp.lhs_fact.tags & (proof.TAG_BOOL | proof.TAG_NIL)) == 0,
                .jmp_if_not_nil => rpp.lhs_fact.tags != 0 and (rpp.lhs_fact.tags & proof.TAG_NIL) == 0,
                .jeq_p => blk_jeq: {
                    const on_true = (rins.a & bc.cmp_on_true) != 0;
                    const prim: bc.Prim = @fromBackingInt(@intCast(rins.c));
                    break :blk_jeq (prim == .nil and !on_true and rpp.lhs_fact.tags != 0 and (rpp.lhs_fact.tags & proof.TAG_NIL) == 0);
                },
                else => false,
            };
            if (always_skip_one and r_pc + 2 <= linfo.latch_pc and !explicit_tgt[r_pc + 1 - linfo.header_pc]) {
                const tgt_i: i64 = @as(i64, @intCast(r_pc)) + 1 + @as(i64, rins.aux);
                if (tgt_i == @as(i64, @intCast(r_pc + 2))) {
                    fast_skip_or[r_pc - linfo.header_pc] = true;
                    fast_skip_or[r_pc + 1 - linfo.header_pc] = true;
                    r_pc += 1;
                    continue;
                }
            }
            const never_taken_nil = switch (rins.op) {
                .jmp_if_false => rpp.lhs_fact.tags != 0 and (rpp.lhs_fact.tags & (proof.TAG_BOOL | proof.TAG_NIL)) == 0,
                .jeq_p => blk_nt: {
                    const on_true = (rins.a & bc.cmp_on_true) != 0;
                    const prim: bc.Prim = @fromBackingInt(@intCast(rins.c));
                    break :blk_nt (prim == .nil and on_true and rpp.lhs_fact.tags != 0 and (rpp.lhs_fact.tags & proof.TAG_NIL) == 0);
                },
                else => false,
            };
            if (never_taken_nil) continue;
            switch (rins.op) {
                .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k, .for_prep, .for_loop => {
                    const tgt_i: i64 = @as(i64, @intCast(r_pc)) + 1 + @as(i64, rins.aux);
                    if (tgt_i >= @as(i64, @intCast(linfo.header_pc)) and tgt_i <= @as(i64, @intCast(linfo.latch_pc))) {
                        fast_label_refs[@intCast(tgt_i - @as(i64, @intCast(linfo.header_pc)))] += 1;
                    }
                },
                else => {},
            }
        }
    }

    {
        const rt_touch = scanLoopRtTouch(prog, pl, f, fp, &linfo);
        var glid: u32 = lp.loop_id;
        for (prog.funcs[0..f.id]) |pf| glid += @intCast(pf.loops.len);
        try emitTouchCodeRangeAndVzeroupper(a, fast_labels[linfo.header_pc], fast_exit, rt_touch, rtl, glid * 2 + 1);
    }

    var fpc: u32 = linfo.header_pc;
    while (fpc <= linfo.latch_pc and fpc < code.len) : (fpc += 1) {
        const fins = code[fpc];
        if (is_target[fpc]) {
            if (fpc == linfo.header_pc) {
                try a.bindAlignedLabel(fast_labels[fpc], 16);
            } else if (loop_span > 257 or fast_label_refs[fpc - linfo.header_pc] > 0) {
                try a.bindLabel(fast_labels[fpc]);
            }
        }
        if (fp.pcs[fpc].fast_dead_def or plan.isLicmPc(lp, fpc) or (loop_span <= 257 and fast_skip_or[fpc - linfo.header_pc])) continue;
        var fast_pp = fp.pcs[fpc];
        if (fast_pp.fast_has_refinement) {
            fast_pp.binop_mode = fast_pp.fast_binop_mode;
            fast_pp.lhs_fact = applyFastFactTags(fast_pp.lhs_fact, fast_pp.fast_lhs_tags);
            fast_pp.rhs_fact = applyFastFactTags(fast_pp.rhs_fact, fast_pp.fast_rhs_tags);
            fast_pp.val_fact = applyFastFactTags(fast_pp.val_fact, fast_pp.fast_val_tags);
            fast_pp.res_fact = applyFastFactTags(fast_pp.res_fact, fast_pp.fast_res_tags);
        }
        a.setDyingAfterPc(fast_pp.dead_before_write, computeFastReadCounts(f, &fast_pp, fins, true));
        defer a.clearDyingAfterPc(fast_pp.dead_after);

        if (fins.op == .call and fast_pp.inline_leaf and fins.c != bc.all_results) {
            try emitInlinedLeafCall(a, prog, lay, pl, f, fl, f, fl, &fast_pp, lp, rtl, fpc, fins, 0);
            continue;
        }
        if (try ops.emit(a, prog, f, fl, &fast_pp, rtl, fpc, fins)) continue;
        if (try table_emit.emit(a, prog, f, fl, lay, &fast_pp, rtl, fpc, fins)) continue;
        if (try call_emit.emit(a, prog, f, fl, &fast_pp, rtl, fpc, fins, fp.saves_callee_regs)) continue;
        if (try ctrl_emit.emit(a, prog, f, fl, &fast_pp, rtl, fpc, fins, fast_labels, fp.saves_callee_regs)) continue;
        return error.UnsupportedOperation;
    }

    try a.bindLabel(fast_exit);
    try a.flushAll();
    if (lp.promoted_count > 0) {
        try emitPromotedFieldsEpilogue(a, f, fl, lp, rtl);
    }
    if (lp.promoted_cell_count > 0) {
        try emitPromotedCellsEpilogue(a, f, fl, lp, rtl);
    }
    var has_def = false;
    for (0..lp.hoisted_count) |si| {
        if (lp.hoisted_tables[si].deferred_len) has_def = true;
    }
    if (has_def) {
        try emitHoistedDenseEpilogue(a, f, fl, lp, for_base_reg);
    }
    if (split_slow_hdr) |slow_hdr| {
        const fast_done = try a.label();
        try a.movRegMem(.rax, .rbp, fl.splitPhaseOff());
        try a.cmpRegImm32(.rax, 2);
        try a.jcc(.ne, fast_done);
        try a.movRegMem(.rax, .rbp, fl.splitOrigLimOff());
        try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 1), .rax);
        try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg + 1), @backingInt(cfg.ValTag.int));
        try a.movRegMem(.rcx, .rbp, fl.splitFastHiOff());
        try a.cmpRegReg(.rcx, .rax);
        try a.jcc(.ge, fast_done);
        try a.addRegImm32(.rcx, 1);
        try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg), .rcx);
        try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg), @backingInt(cfg.ValTag.int));
        try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 3), .rcx);
        try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg + 3), @backingInt(cfg.ValTag.int));
        try a.movMemImm32(.rbp, fl.splitPhaseOff(), 3);
        for (0..lp.hoisted_count) |si| {
            try a.movMemImm32(.rbp, fl.hoistedPtrOff(@intCast(si)), 0);
        }
        try a.jmp(slow_hdr);
        try a.bindRawLabel(fast_done);
    }
    if (after_pc < pc_labels.len) {
        try a.jmp(pc_labels[after_pc]);
    }
}

/// Cold handler reached when `emitHoistedDensePreheader` fails on a splittable `for` loop.
/// On `phase == 0`, computes the exact in-bounds interior `[fast_lo .. fast_hi]` for ascending unit loops
/// (`step == 1`) and dispatches head (slow) -> interior (fast via `part_a_lbl`) -> tail (slow).
fn emitHoistedSplitFailHandler(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    lp: *const plan.LoopPlan,
    for_base_reg: u16,
    part_a_lbl: Label,
    part_a_fail_lbl: Label,
    slow_hdr: Label,
) !void {
    const Tbl = layout.Tbl;
    try a.bindRawLabel(part_a_fail_lbl);
    try a.flushAll();
    for (0..lp.hoisted_count) |si| {
        try a.movMemImm32(.rbp, fl.hoistedPtrOff(@intCast(si)), 0);
    }
    const try_split = try a.label();
    try a.movRegMem(.rax, .rbp, fl.splitPhaseOff());
    try a.cmpRegImm32(.rax, 2);
    try a.jcc(.ne, try_split);
    // Phase 2 failed Part A (e.g. head promoted table kind): restore original limit, clear phase, run slow!
    try a.movRegMem(.rax, .rbp, fl.splitOrigLimOff());
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 1), .rax);
    try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg + 1), @backingInt(cfg.ValTag.int));
    try a.movMemImm32(.rbp, fl.splitPhaseOff(), 0);
    try a.jmp(slow_hdr);

    try a.bindRawLabel(try_split);
    // Require integer `init (r8)`, `limit (r9)`, `step == 1`, and `r8 <= r9`.
    try cache.loadReg(a, f, fl, for_base_reg, .r8, .rax);
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, slow_hdr);
    try cache.loadReg(a, f, fl, for_base_reg + 1, .r9, .rax);
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, slow_hdr);
    try cache.loadReg(a, f, fl, for_base_reg + 2, .rdx, .rax);
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, slow_hdr);
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.ne, slow_hdr);
    try a.cmpRegReg(.r9, .r8);
    try a.jcc(.l, slow_hdr);

    try a.movRegReg(.r10, .r8); // orig_iv0
    try a.movRegReg(.r11, .r9); // orig_lim

    for (0..lp.hoisted_count) |si| {
        const slot = lp.hoisted_tables[si];
        if (slot.any_index) continue;
        try emitLoadHoistedSlotTablePtr(a, f, fl, slot, slow_hdr);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(slot.kind));
        try a.jcc(.ne, slow_hdr);

        // fast_lo = max(fast_lo, 1 - slot.min_off)
        const min_v: i32 = 1 - @as(i32, slot.min_off);
        const lo_ok = try a.label();
        try a.cmpRegImm32(.r8, min_v);
        try a.jcc(.ge, lo_ok);
        try a.movRegImm64(.r8, min_v);
        try a.bindRawLabel(lo_ok);

        // fast_hi = min(fast_hi, bound - slot.max_off, (1<<30) - slot.max_off)
        const cap_lim: i32 = (1 << 30) - @as(i32, slot.max_off);
        const cap_ok = try a.label();
        try a.cmpRegImm32(.r9, cap_lim);
        try a.jcc(.le, cap_ok);
        try a.movRegImm64(.r9, cap_lim);
        try a.bindRawLabel(cap_ok);

        if (!slot.is_write or slot.in_place_rw) {
            const bound_off: i32 = if (!slot.is_write and slot.kind.is3StateIndexed()) Tbl.CAP else Tbl.LEN_OR_MASK;
            try a.movRegMem(.rcx, .rdi, bound_off);
            if (slot.max_off != 0) try a.subRegImm32(.rcx, slot.max_off);
            const hi_ok = try a.label();
            try a.cmpRegReg(.r9, .rcx);
            try a.jcc(.le, hi_ok);
            try a.movRegReg(.r9, .rcx);
            try a.bindRawLabel(hi_ok);
        }
    }

    // Require non-empty interior (`r8 <= r9`) strictly narrower than `[r10 .. r11]`.
    try a.cmpRegReg(.r8, .r9);
    try a.jcc(.g, slow_hdr);
    const narrowed = try a.label();
    try a.cmpRegReg(.r8, .r10);
    try a.jcc(.g, narrowed);
    try a.cmpRegReg(.r9, .r11);
    try a.jcc(.l, narrowed);
    try a.jmp(slow_hdr);

    try a.bindRawLabel(narrowed);
    try a.movMemReg(.rbp, fl.splitOrigLimOff(), .r11);
    try a.movMemReg(.rbp, fl.splitFastLoOff(), .r8);
    try a.movMemReg(.rbp, fl.splitFastHiOff(), .r9);

    const no_head = try a.label();
    try a.cmpRegReg(.r10, .r8);
    try a.jcc(.ge, no_head);
    // Head needed: run slow version for `[orig_iv0 .. fast_lo - 1]` with `phase = 1`.
    try a.movRegReg(.rax, .r8);
    try a.subRegImm32(.rax, 1);
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 1), .rax);
    try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg + 1), @backingInt(cfg.ValTag.int));
    try a.movMemImm32(.rbp, fl.splitPhaseOff(), 1);
    try a.jmp(slow_hdr);

    try a.bindRawLabel(no_head);
    // No head needed: run fast interior `[orig_iv0 .. fast_hi]` with `phase = 2` via `part_a_lbl`!
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 1), .r9);
    try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg + 1), @backingInt(cfg.ValTag.int));
    try a.movMemImm32(.rbp, fl.splitPhaseOff(), 2);
    try a.jmp(part_a_lbl);
}

/// Emitted immediately after a splittable loop's slow version exits: transitions `phase == 1` (head)
/// into `phase == 2` (fast interior via `part_a_lbl`).
fn emitHoistedSplitSlowPost(
    a: *CheckedAsm,
    fl: *const layout.FuncLayout,
    for_base_reg: u16,
    part_a_lbl: Label,
) !void {
    try a.flushAll();
    const slow_done = try a.label();
    try a.movRegMem(.rax, .rbp, fl.splitPhaseOff());
    try a.cmpRegImm32(.rax, 1);
    try a.jcc(.ne, slow_done);
    try a.movRegMem(.rax, .rbp, fl.splitFastLoOff());
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg), .rax);
    try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg), @backingInt(cfg.ValTag.int));
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 3), .rax);
    try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg + 3), @backingInt(cfg.ValTag.int));
    try a.movRegMem(.rax, .rbp, fl.splitFastHiOff());
    try a.movMemReg(.rbp, fl.regPayloadOff(for_base_reg + 1), .rax);
    try a.movMemImm32(.rbp, fl.regTagOff(for_base_reg + 1), @backingInt(cfg.ValTag.int));
    try a.movMemImm32(.rbp, fl.splitPhaseOff(), 2);
    try a.jmp(part_a_lbl);
    try a.bindRawLabel(slow_done);
}

fn emitHoistedDenseEpilogue(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    lp: *const plan.LoopPlan,
    for_base_reg: u16,
) !void {
    try a.flushAll();
    const Tbl = layout.Tbl;
    try cache.loadRegVal(a, f, fl, for_base_reg + 1, .rcx);
    for (0..lp.hoisted_count) |si| {
        const slot = lp.hoisted_tables[si];
        if (!slot.deferred_len) continue;
        const skip = try a.label();
        try a.movRegMem(.rax, .rbp, fl.hoistedPtrOff(@intCast(si)));
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, skip);
        try emitLoadHoistedSlotTablePtr(a, f, fl, slot, null);
        try a.cmpRegMem(.rcx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.be, skip);
        try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rcx);
        try a.bindRawLabel(skip);
    }
}

fn loadPromotedRecordPtr(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pf: plan.PromotedField,
) !void {
    switch (pf.src_kind) {
        .local_reg => {
            try cache.loadRegVal(a, f, fl, pf.rec_reg, .rdi);
        },
        .self_upval => {
            try a.movRegMem(.rdi, .rbp, layout.FrameHdr.CLOSURE_ENV);
            try a.movRegMem(.rdi, .rdi, layout.ClosureObj.cellOff(pf.uv_idx));
            try a.movRegMem(.rdi, .rdi, 0);
        },
        .inline_closure_upval => {
            try cache.loadRegVal(a, f, fl, pf.rec_reg, .rdi);
            try a.movRegMem(.rdi, .rdi, layout.ClosureObj.cellOff(pf.uv_idx));
            try a.movRegMem(.rdi, .rdi, 0);
        },
    }
}

fn emitPromotedFieldsPreheader(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    lp: *const plan.LoopPlan,
    rtl: *RtLabels,
) !void {
    try a.flushAll();
    const Tbl = layout.Tbl;
    var loaded_pf: ?plan.PromotedField = null;
    for (0..lp.promoted_count) |pi| {
        const pf = lp.promoted_fields[pi];
        if (loaded_pf == null or !loaded_pf.?.sameSource(pf)) {
            try loadPromotedRecordPtr(a, f, fl, pf);
            loaded_pf = pf;
        }
        if (pf.is_xmm) {
            try a.movsdRegMem(cache.physXmm(pf.phys_idx), .rdi, Tbl.recFieldPayloadOff(pf.field_idx));
        } else {
            try a.movRegMem(cache.physGpr(pf.phys_idx), .rdi, Tbl.recFieldPayloadOff(pf.field_idx));
        }
        rtl.promoted_fields[pi] = .{
            .sites = pf.sites,
            .schema_id = pf.schema_id,
            .field_idx = pf.field_idx,
            .phys_idx = pf.phys_idx,
            .is_xmm = pf.is_xmm,
            .val_tag = pf.val_tag,
        };
    }
    rtl.promoted_count = lp.promoted_count;
}

fn emitPromotedFieldsEpilogue(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    lp: *const plan.LoopPlan,
    rtl: *RtLabels,
) !void {
    try a.flushAll();
    rtl.promoted_count = 0;
    const Tbl = layout.Tbl;
    var loaded_pf: ?plan.PromotedField = null;
    for (0..lp.promoted_count) |pi| {
        const pf = lp.promoted_fields[pi];
        if (!pf.is_written) continue;
        if (loaded_pf == null or !loaded_pf.?.sameSource(pf)) {
            try loadPromotedRecordPtr(a, f, fl, pf);
            loaded_pf = pf;
        }
        if (pf.is_xmm) {
            try a.movsdMemReg(.rdi, Tbl.recFieldPayloadOff(pf.field_idx), cache.physXmm(pf.phys_idx));
        } else {
            try a.movMemReg(.rdi, Tbl.recFieldPayloadOff(pf.field_idx), cache.physGpr(pf.phys_idx));
        }
        try a.movMemImm32(.rdi, Tbl.recFieldTagOff(pf.field_idx), @backingInt(pf.val_tag));
    }
}

fn emitPromotedCellsPreheader(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    lp: *const plan.LoopPlan,
    rtl: *RtLabels,
) !void {
    try a.flushAll();
    a.clearPromotedLocals();
    rtl.promoted_upval_count = 0;
    for (0..lp.promoted_cell_count) |ci| {
        const pc = lp.promoted_cells[ci];
        if (pc.is_upval) {
            try a.movRegMem(.rdi, .rbp, layout.FrameHdr.CLOSURE_ENV);
            try a.movRegMem(.rdi, .rdi, layout.ClosureObj.cellOff(pc.index));
            if (pc.is_xmm) {
                try a.movsdRegMem(cache.physXmm(pc.phys_idx), .rdi, 0);
            } else {
                try a.movRegMem(cache.physGpr(pc.phys_idx), .rdi, 0);
            }
            rtl.promoted_upvals[rtl.promoted_upval_count] = .{
                .uv_idx = pc.index,
                .phys_idx = pc.phys_idx,
                .is_xmm = pc.is_xmm,
                .val_tag = pc.val_tag,
            };
            rtl.promoted_upval_count += 1;
        } else {
            const cidx = f.reg_cell_idx[pc.index].?;
            try a.movRegMem(.rdi, .rbp, fl.cellPtrOff(cidx));
            if (pc.is_xmm) {
                try a.movsdRegMem(cache.physXmm(pc.phys_idx), .rdi, 0);
            } else {
                try a.movRegMem(cache.physGpr(pc.phys_idx), .rdi, 0);
            }
            a.addPromotedLocal(.{
                .vm_reg = pc.index,
                .phys_idx = pc.phys_idx,
                .is_xmm = pc.is_xmm,
                .val_tag = pc.val_tag,
            });
        }
    }
}

fn emitPromotedCellsEpilogue(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    lp: *const plan.LoopPlan,
    rtl: *RtLabels,
) !void {
    try a.flushAll();
    a.clearPromotedLocals();
    rtl.promoted_upval_count = 0;
    for (0..lp.promoted_cell_count) |ci| {
        const pc = lp.promoted_cells[ci];
        if (!pc.is_written) continue;
        if (pc.is_upval) {
            try a.movRegMem(.rdi, .rbp, layout.FrameHdr.CLOSURE_ENV);
            try a.movRegMem(.rdi, .rdi, layout.ClosureObj.cellOff(pc.index));
        } else {
            const cidx = f.reg_cell_idx[pc.index].?;
            try a.movRegMem(.rdi, .rbp, fl.cellPtrOff(cidx));
        }
        if (pc.is_xmm) {
            try a.movsdMemReg(.rdi, 0, cache.physXmm(pc.phys_idx));
        } else {
            try a.movMemReg(.rdi, 0, cache.physGpr(pc.phys_idx));
        }
        try a.movMemImm32(.rdi, 8, @backingInt(pc.val_tag));
    }
}

pub fn emitProgram(
    gpa: std.mem.Allocator,
    prog: *const cfg.Program,
    lay: *const layout.LayoutResult,
    pl: *const plan.Plan,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const mem = arena.allocator();

    const a = try CheckedAsm.create(gpa);
    defer a.destroy();

    if (pl.const_stdout) |out_bytes| {
        try a.emitArgvUtf8Prelude();
        if (out_bytes.len > 0) {
            const data_lbl = try a.label();
            const wloop = try a.label();
            const wdone = try a.label();
            const werr = try a.label();
            try a.leaRip(.rsi, data_lbl);
            try a.movRegImm64(.rdx, @intCast(out_bytes.len));
            try a.bindRawLabel(wloop);
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, wdone);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rax, 1); // sys_write
            try a.syscall();
            try a.cmpRegImm32(.rax, -4); // -EINTR
            try a.jcc(.e, wloop);
            try a.testRegReg(.rax, .rax);
            try a.jcc(.le, werr);
            try a.addRegReg(.rsi, .rax);
            try a.subRegReg(.rdx, .rax);
            try a.jmp(wloop);
            try a.bindRawLabel(wdone);
            try a.xorRegReg(.rdi, .rdi);
            try a.movRegImm32(.rax, 60); // sys_exit(0)
            try a.syscall();
            try a.bindRawLabel(werr);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rax, 60); // sys_exit(1)
            try a.syscall();
            try a.bindRawLabel(data_lbl);
            try a.emitDataBytes(out_bytes);
        } else {
            try a.xorRegReg(.rdi, .rdi);
            try a.movRegImm32(.rax, 60); // sys_exit(0)
            try a.syscall();
        }
        return try a.finish();
    }

    var rtl = try RtLabels.init(mem, a, prog.funcs.len, prog.strings.len, lay.schemas.len);
    const direct_abi_entries = try mem.alloc(RtLabels.DirectAbiEntry, prog.funcs.len);
    for (pl.funcs, 0..) |fpl, fi| {
        var pk: [6]u8 = @splat(0);
        for (0..6) |pi| pk[pi] = @backingInt(fpl.direct_param_kind[pi]);
        direct_abi_entries[fi] = .{
            .enabled = fpl.direct_reg_abi,
            .has_std_adapter = fpl.direct_has_std_adapter,
            .has_upvals = prog.funcs[fi].upvals.len > 0,
            .preserves_xmm8_to_11 = fpl.preserves_xmm8_to_11,
            .ret_kind = @backingInt(fpl.direct_ret_kind),
            .ret_tag = fpl.direct_ret_tag,
            .param_count = fpl.direct_param_count,
            .param_kind = pk,
        };
    }
    rtl.func_direct_abi = direct_abi_entries;

    // 1. Entry point `_start` at offset 0
    try emitEntry(a, pl, &rtl);

    // 2. All reachable functions (`0 .. prog.funcs.len - 1`)
    for (0..prog.funcs.len) |fid| {
        try emitFunction(mem, a, prog, lay, pl, &rtl, @intCast(fid));
        a.clearContracts();
    }

    // 3. Fault stubs, traceback metadata tables & runtime unwinder
    //    (emitted BEFORE `rt.emitAll` so exact `isLabelReferenced` DCE sees all fault references!)
    try fault.emitAll(mem, a, prog, pl, &rtl);

    // 4. Lazily emitted runtime helpers & `.rodata` pools (exact transitive `isLabelReferenced` DCE)
    try rt.emitAll(a, prog, lay, &rtl);

    return try a.finish();
}
