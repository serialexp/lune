//! Stratum 6e: Closures, Upvalues, `close_upvalues`, Direct / G2-Guarded / Indirect Calls & Builtins.
//!
//! Zero horizontal imports within Stratum 6 (imports only Strata 0..4 + `src/bc_names.zig`).
//! Implements:
//!   * Heap-allocated `ClosureObj` + per-register capture cells with exact `close_upvalues` detachment.
//!   * Uniform calling convention `(rdi=closure, rsi=args_ptr, rdx=nargs)` with dynamic `ALL_RES`
//!     buffer for multi-return & open `all_results` argument/return forwarding.
//!   * G2 guarded `<= 8`-target inline dispatch (`func_id` compare -> direct `call`).
//!   * Exact `CallSiteRecord` registration at every call return address for multi-frame tracebacks.
//!   * The trialed builtins, resolved at compile time: `print`, `tonumber`, `type`, `error(string)`
//!     and `math.floor/ceil/abs/sqrt/min/max/fmod`.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_names = @import("../../src/bc_names.zig");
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
const StrObj = layout.StrObj;
const ClosureObj = layout.ClosureObj;

fn formatOrigin(
    mem: std.mem.Allocator,
    proto: *const bc.Proto,
    pc: u32,
    reg: ?u16,
    base_msg: []const u8,
) ![]const u8 {
    if (reg) |r| {
        if (bc_names.originOf(proto, pc, r)) |orig| {
            return try std.fmt.allocPrint(mem, "{s} ({s} '{s}')", .{ base_msg, @tagName(orig.kind), orig.name });
        }
    }
    return base_msg;
}

/// Prepare call argument slice in `(rsi = args_ptr, rdx = nargs)` inside a scratch buffer
/// (or `[r12 + ALL_RES_PTR]` when `ins.b == bc.all_results`), returning `stack_bytes` to pop after call.
/// Note: every argument is copied cleanly into a contiguous `[Slot16]` array on the stack (or `ALL_RES_PTR`)
/// so captured local registers & pinned cache slots are seamlessly materialized!
fn emitPrepareArgs(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    rtl: *const RtLabels,
    ins: bc.Instr,
) !u32 {
    if (ins.b != bc.all_results) {
        const nargs: u32 = ins.b;
        if (nargs == 0) {
            try a.xorRegReg(.rsi, .rsi);
            try a.xorRegReg(.rdx, .rdx);
            return 0;
        }
        const stack_bytes: u32 = ((nargs * 16) + 15) & ~@as(u32, 15);
        try a.subRegImm32(.rsp, @intCast(stack_bytes));
        var k: u16 = 0;
        while (k < ins.b) : (k += 1) {
            try cache.loadReg(a, f, fl, ins.a + 1 + k, .rax, .rcx);
            const off: i32 = @intCast(@as(u32, k) * 16);
            try a.movMemReg(.rsp, off, .rax);
            try a.movMemReg(.rsp, off + 8, .rcx);
        }
        try a.movRegReg(.rsi, .rsp);
        try a.movRegImm32(.rdx, nargs);
        return stack_bytes;
    }

    // Dynamic `all_results` consumer: flush any pinned GPRs and sync captured prefix cells into frame slots,
    // then delegate prefix+suffix merging to shared `rtl.prep_all_res_args` (zero arena leaks, compact code).
    try a.flushAll();
    {
        var cr: u16 = ins.a + 1;
        while (cr < f.num_regs) : (cr += 1) {
            if (!f.reg_captured[cr]) continue;
            const cidx = f.reg_cell_idx[cr].?;
            try a.movRegMem(.r10, .rbp, fl.cellPtrOff(cidx));
            try a.movRegMem(.rax, .r10, 0);
            try a.movRegMem(.rdi, .r10, 8);
            try a.movMemReg(.rbp, fl.regPayloadOff(cr), .rax);
            try a.movMemReg(.rbp, fl.regTagOff(cr), .rdi);
        }
    }
    try a.leaRegMem(.rdi, .rbp, fl.regPayloadOff(ins.a + 1));
    try a.movRegImm32(.rsi, @as(u32, ins.a) + 1);
    try a.callLabel(rtl.prep_all_res_args);
    return 0;
}

/// Write call results (present in `(rax, rdx)` and `[r12 + ALL_RES_PTR / ALL_RES_COUNT]`)
/// into destination registers `R[ins.a .. ins.a + ins.c)` or record `ALL_RES_BASE` for `ins.c == all_results`.
fn emitStoreCallResults(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
) !void {
    if (ins.c == 0) return;
    if (ins.c == 1) {
        try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
        return;
    }
    if (ins.c == bc.all_results) {
        if (rtl.cur_needs_all_res or !plan.isZeroPrefixOpenTailCall(f, fl, pc)) {
            try a.movMemImm32(.r12, Ctx.SCRATCH_0, @intCast(ins.a)); // ALL_RES_BASE = ins.a
        }
        try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
        return;
    }
    // Fixed `c >= 2` results: slot 0 is already returned in `(rax, rdx)` (nil if count == 0)!
    try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
    try a.movRegMem(.r8, .r12, Ctx.ALL_RES_PTR);
    try a.movRegMem(.r9, .r12, Ctx.ALL_RES_COUNT);
    var k: u16 = 1;
    while (k < ins.c) : (k += 1) {
        const is_nil = try a.label();
        const got = try a.label();
        try a.cmpRegImm32(.r9, @intCast(k));
        try a.jcc(.be, is_nil);
        try a.movRegMem(.rax, .r8, @intCast(@as(u32, k) * 16));
        try a.movRegMem(.rdx, .r8, @intCast(@as(u32, k) * 16 + 8));
        try a.jmp(got);
        try a.bindRawLabel(is_nil);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.bindRawLabel(got);
        try cache.storeReg(a, f, fl, ins.a + k, .rax, .rdx, .r11);
    }
}

/// Emit a single builtin call where `(rsi = args_ptr, rdx = nargs)` is ALREADY prepared,
/// writing result0 into `(rax, rdx)` AND setting `ALL_RES_COUNT`/`ALL_RES_PTR` when `multi` results apply!
fn normalizeBadArgTag(a: *CheckedAsm, val_reg: Reg, tag_reg: Reg) !void {
    const ok = try a.label();
    try a.cmpRegImm32(tag_reg, @backingInt(cfg.ValTag.builtin));
    try a.jcc(.ne, ok);
    const is_ns = try a.label();
    for ([_]cfg.BuiltinId{ .ns_math, .ns_arg }) |ns| {
        try a.cmpRegImm32(val_reg, @backingInt(ns));
        try a.jcc(.e, is_ns);
    }
    try a.jmp(ok);
    try a.bindRawLabel(is_ns);
    try a.movRegImm32(tag_reg, @backingInt(cfg.ValTag.table));
    try a.bindRawLabel(ok);
}

fn emitBuiltinBody(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    rtl: *RtLabels,
    bid: cfg.BuiltinId,
    line: u32,
    is_method: bool,
    known_nargs: ?u16,
) !void {
    switch (bid) {
        .b_print => {
            // Record print source line for HostError on broken pipe.
            try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
            try a.callLabel(rtl.builtin_print);
        },

        .b_tonumber => {
            // args[0] = val, args[1] = optional base
            if (known_nargs == null or known_nargs.? == 0) {
                const tn_has_arg = try a.label();
                try a.testRegReg(.rdx, .rdx);
                try a.jcc(.ne, tn_has_arg);
                const bad_noarg = try rtl.addBadArgFaultStubEx(a, "tonumber", "value expected", line, f.id, is_method);
                try a.movRegImm32(.rdi, 1);
                try a.movRegImm32(.rsi, 254);
                try a.jmp(bad_noarg);
                try a.bindRawLabel(tn_has_arg);
            }
            if (known_nargs != null and known_nargs.? == 1) {
                // Proven 1-arg tonumber(x): no base argument, zero base-fault stubs emitted.
                try a.movRegMem(.rdi, .rsi, 0);
                try a.movRegMem(.rsi, .rsi, 8);
                try a.xorRegReg(.rdx, .rdx);
                try a.xorRegReg(.rcx, .rcx);
                try a.callLabel(rtl.builtin_tonumber);
                try emitStoreSingleAllRes(a, rtl);
            } else {
                const has_a1 = try a.label();
                const do_call = try a.label();
                try a.movRegMem(.rdi, .rsi, 0);
                try a.movRegMem(.r8, .rsi, 8);
                try a.xorRegReg(.r9, .r9); // base val
                try a.xorRegReg(.rcx, .rcx); // base tag
                try a.cmpRegImm32(.rdx, 2);
                try a.jcc(.ae, has_a1);
                try a.jmp(do_call);
                try a.bindRawLabel(has_a1);
                try a.movRegMem(.r9, .rsi, 16);
                try a.movRegMem(.rcx, .rsi, 24);
                try a.bindRawLabel(do_call);
                try a.movRegReg(.rsi, .r8);
                try a.movRegReg(.rdx, .r9);
                try a.callLabel(rtl.builtin_tonumber);
                const ok = try a.label();
                try a.testRegReg(.r9, .r9);
                try a.jcc(.e, ok);
                const f_not_num = try a.label();
                const f_no_irepr = try a.label();
                const f_not_str = try a.label();
                try a.cmpRegImm32(.r9, 2);
                try a.jcc(.e, f_not_num);
                try a.cmpRegImm32(.r9, 3);
                try a.jcc(.e, f_no_irepr);
                try a.cmpRegImm32(.r9, 4);
                try a.jcc(.e, f_not_str);
                // r9 == 1: base out of range
                const bad_range = try rtl.addBadArgFaultStubEx(a, "tonumber", "base out of range", line, f.id, is_method);
                try a.movRegImm32(.rdi, 2);
                try a.movRegImm32(.rsi, 254);
                try a.jmp(bad_range);
                // r9 == 2: base not number (r10=tag, r11=val)
                try a.bindRawLabel(f_not_num);
                const bad_bnum = try rtl.addBadArgFaultStubEx(a, "tonumber", "number", line, f.id, is_method);
                try normalizeBadArgTag(a, .r11, .r10);
                try a.movRegImm32(.rdi, 2);
                try a.movRegReg(.rsi, .r10);
                try a.jmp(bad_bnum);
                // r9 == 3: base float has no integer representation
                try a.bindRawLabel(f_no_irepr);
                const bad_irepr = try rtl.addBadArgFaultStubEx(a, "tonumber", "number has no integer representation", line, f.id, is_method);
                try a.movRegImm32(.rdi, 2);
                try a.movRegImm32(.rsi, 254);
                try a.jmp(bad_irepr);
                // r9 == 4: arg1 not string (r10=tag, r11=val)
                try a.bindRawLabel(f_not_str);
                const bad_str = try rtl.addBadArgFaultStubEx(a, "tonumber", "string", line, f.id, is_method);
                try normalizeBadArgTag(a, .r11, .r10);
                try a.movRegImm32(.rdi, 1);
                try a.movRegReg(.rsi, .r10);
                try a.jmp(bad_str);
                try a.bindRawLabel(ok);
                try emitStoreSingleAllRes(a, rtl);
            }
        },

        .b_type => {
            if (known_nargs == null or known_nargs.? == 0) {
                const go = try a.label();
                try a.testRegReg(.rdx, .rdx);
                try a.jcc(.ne, go);
                const flbl = try rtl.addBadArgFaultStubEx(a, "type", "value expected", line, f.id, is_method);
                try a.movRegImm32(.rdi, 1);
                try a.movRegImm32(.rsi, 254);
                try a.jmp(flbl);
                try a.bindRawLabel(go);
            }
            try a.movRegMem(.rdi, .rsi, 0);
            try a.movRegMem(.rsi, .rsi, 8);
            try a.callLabel(rtl.builtin_type);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.string));
            try emitStoreSingleAllRes(a, rtl);
        },

        .b_error => {
            // `u_proof` admits exactly one string argument: `<path>:<line>: <msg>`.
            try a.movRegMem(.rdi, .rsi, 0);
            try a.movRegMem(.rsi, .rdi, StrObj.LEN);
            try a.addRegImm32(.rdi, StrObj.BYTES);
            try a.movRegImm32(.rdx, @intCast(line));
            try a.movRegImm32(.rcx, @intCast(f.id));
            try a.jmp(rtl.fault_located);
        },

        .math_floor, .math_ceil => {
            const mname = if (bid == .math_floor) "floor" else "ceil";
            const bad_stub = try rtl.addBadArgFaultStubEx(a, mname, "number", line, f.id, is_method);
            const bad_noval = try a.label();
            const bad_tag = try a.label();
            const is_int = try a.label();
            const ret_flt = try a.label();
            const done = try a.label();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, bad_noval);
            try a.movRegMem(.rax, .rsi, 0);
            try a.movRegMem(.rcx, .rsi, 8);
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
            try a.jcc(.e, is_int);
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
            try a.jcc(.ne, bad_tag);
            try a.movqXmmReg(cache.xmm0, .rax);
            try a.roundsdRegReg(cache.xmm0, cache.xmm0, if (bid == .math_floor) 9 else 10);
            // Exact Lua 5.4 / Mahina fits check: `x >= -2^63 && x < 2^63` -> int, else float!
            const k_min63 = try a.constF64(@bitCast(@as(f64, -0x1p63)));
            const k_max63 = try a.constF64(@bitCast(@as(f64, 0x1p63)));
            try a.ucomisdRegRip(cache.xmm0, k_min63);
            try a.jcc(.b, ret_flt);
            try a.jcc(.p, ret_flt);
            try a.ucomisdRegRip(cache.xmm0, k_max63);
            try a.jcc(.ae, ret_flt);
            try a.cvttsd2siRegReg(.rax, cache.xmm0);
            try a.bindRawLabel(is_int);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
            try a.jmp(done);
            try a.bindRawLabel(ret_flt);
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
            try a.jmp(done);
            try a.bindRawLabel(bad_noval);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rsi, 255);
            try a.jmp(bad_stub);
            try a.bindRawLabel(bad_tag);
            try normalizeBadArgTag(a, .rax, .rcx);
            try a.movRegImm32(.rdi, 1);
            try a.movRegReg(.rsi, .rcx);
            try a.jmp(bad_stub);
            try a.bindRawLabel(done);
            try emitStoreSingleAllRes(a, rtl);
        },

        .math_abs => {
            const bad_stub = try rtl.addBadArgFaultStubEx(a, "abs", "number", line, f.id, is_method);
            const bad_noval = try a.label();
            const bad_tag = try a.label();
            const is_flt = try a.label();
            const done = try a.label();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, bad_noval);
            try a.movRegMem(.rax, .rsi, 0);
            try a.movRegMem(.rcx, .rsi, 8);
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
            try a.jcc(.e, is_flt);
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, bad_tag);
            const pos = try a.label();
            try a.cmpRegImm32(.rax, 0);
            try a.jcc(.ge, pos);
            try a.negReg(.rax);
            try a.bindRawLabel(pos);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
            try a.jmp(done);
            try a.bindRawLabel(is_flt);
            try a.movRegImm64(.r8, 0x7fffffffffffffff);
            try a.andRegReg(.rax, .r8);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
            try a.jmp(done);
            try a.bindRawLabel(bad_noval);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rsi, 255);
            try a.jmp(bad_stub);
            try a.bindRawLabel(bad_tag);
            try normalizeBadArgTag(a, .rax, .rcx);
            try a.movRegImm32(.rdi, 1);
            try a.movRegReg(.rsi, .rcx);
            try a.jmp(bad_stub);
            try a.bindRawLabel(done);
            try emitStoreSingleAllRes(a, rtl);
        },

        .math_sqrt => {
            const bad_stub = try rtl.addBadArgFaultStubEx(a, "sqrt", "number", line, f.id, is_method);
            const bad_noval = try a.label();
            const bad_tag = try a.label();
            const is_f = try a.label();
            const go = try a.label();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, bad_noval);
            try a.movRegMem(.rax, .rsi, 0);
            try a.movRegMem(.rcx, .rsi, 8);
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
            try a.jcc(.e, is_f);
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, bad_tag);
            try a.cvtsi2sdRegReg(cache.xmm0, .rax);
            try a.jmp(go);
            try a.bindRawLabel(is_f);
            try a.movqXmmReg(cache.xmm0, .rax);
            try a.bindRawLabel(go);
            try a.sqrtsdRegReg(cache.xmm0, cache.xmm0);
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
            try emitStoreSingleAllRes(a, rtl);
            const done = try a.label();
            try a.jmp(done);
            try a.bindRawLabel(bad_noval);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rsi, 255);
            try a.jmp(bad_stub);
            try a.bindRawLabel(bad_tag);
            try normalizeBadArgTag(a, .rax, .rcx);
            try a.movRegImm32(.rdi, 1);
            try a.movRegReg(.rsi, .rcx);
            try a.jmp(bad_stub);
            try a.bindRawLabel(done);
        },

        .math_min, .math_max => {
            const mname = if (bid == .math_min) "min" else "max";
            const bad_empty = try rtl.addBadArgFaultStubEx(a, mname, "value expected", line, f.id, is_method);
            const bad_num = try rtl.addBadArgFaultStubEx(a, mname, "number", line, f.id, is_method);
            const mm_nonempty = try a.label();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.ne, mm_nonempty);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rsi, 254); // raw reason "value expected"
            try a.jmp(bad_empty);
            try a.bindRawLabel(mm_nonempty);
            try a.push(.rbx);
            try a.push(.r13);
            try a.push(.r14);
            try a.push(.r15);
            try a.movRegReg(.rbx, .rsi); // args_ptr
            try a.movRegReg(.r13, .rdx); // nargs
            try a.movRegMem(.r14, .rbx, 0); // best_val
            try a.movRegMem(.r15, .rbx, 8); // best_tag
            // Validate arg #1 is int or float
            const mm_a1_ok = try a.label();
            try a.cmpRegImm32(.r15, @backingInt(cfg.ValTag.int));
            try a.jcc(.e, mm_a1_ok);
            try a.cmpRegImm32(.r15, @backingInt(cfg.ValTag.float));
            try a.jcc(.e, mm_a1_ok);
            try normalizeBadArgTag(a, .r14, .r15);
            try a.movRegImm32(.rdi, 1);
            try a.movRegReg(.rsi, .r15);
            try a.jmp(bad_num);
            try a.bindRawLabel(mm_a1_ok);
            try a.movRegImm32(.rax, 1); // i = 1
            try a.push(.rax);
            const mm_lp = try a.label();
            const mm_dn = try a.label();
            const mm_keep = try a.label();
            try a.bindRawLabel(mm_lp);
            try a.movRegMem(.rax, .rsp, 0);
            try a.cmpRegReg(.rax, .r13);
            try a.jcc(.ae, mm_dn);
            try a.shlRegImm8(.rax, 4);
            try a.addRegReg(.rax, .rbx);
            // Validate args[i] is int or float
            const mm_ai_ok = try a.label();
            try a.movRegMem(.rsi, .rax, 8);
            try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.int));
            try a.jcc(.e, mm_ai_ok);
            try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.float));
            try a.jcc(.e, mm_ai_ok);
            try a.movRegMem(.r8, .rax, 0);
            try normalizeBadArgTag(a, .r8, .rsi);
            try a.movRegMem(.rdi, .rsp, 0);
            try a.addRegImm32(.rdi, 1); // 1-based arg index
            try a.jmp(bad_num);
            try a.bindRawLabel(mm_ai_ok);
            // For min: check args[i] < best; for max: check best < args[i]
            if (bid == .math_min) {
                try a.movRegMem(.rsi, .rax, 0);
                try a.movRegMem(.rdx, .rax, 8);
                try a.movRegReg(.rcx, .r14);
                try a.movRegReg(.r8, .r15);
            } else {
                try a.movRegReg(.rsi, .r14);
                try a.movRegReg(.rdx, .r15);
                try a.movRegMem(.rcx, .rax, 0);
                try a.movRegMem(.r8, .rax, 8);
            }
            try a.push(.rax); // save &args[i]
            try a.movRegImm32(.rdi, 1); // rel = lt
            try a.callLabel(rtl.poly_cmp);
            try a.pop(.rcx); // &args[i]
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, mm_keep);
            try a.movRegMem(.r14, .rcx, 0);
            try a.movRegMem(.r15, .rcx, 8);
            try a.bindRawLabel(mm_keep);
            try a.incMemQword(.rsp, 0);
            try a.jmp(mm_lp);
            try a.bindRawLabel(mm_dn);
            try a.pop(.rax); // pop i
            try a.movRegReg(.rax, .r14);
            try a.movRegReg(.rdx, .r15);
            try a.pop(.r15);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);
            try emitStoreSingleAllRes(a, rtl);
        },

        .math_fmod => {
            const bad_num = try rtl.addBadArgFaultStubEx(a, "fmod", "number", line, f.id, is_method);
            const bad_z_stub = try rtl.addBadArgFaultStubEx(a, "fmod", "zero", line, f.id, is_method);
            const bad_a1_noval = try a.label();
            const bad_a2_noval = try a.label();
            const bad_a1 = try a.label();
            const bad_a2 = try a.label();
            const bad_z = try a.label();
            const do_flt = try a.label();
            const done = try a.label();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, bad_a1_noval);
            try a.movRegMem(.r8, .rsi, 0);
            try a.movRegMem(.r9, .rsi, 8);
            const fm_chk1_ok = try a.label();
            try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.int));
            try a.jcc(.e, fm_chk1_ok);
            try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.float));
            try a.jcc(.ne, bad_a1);
            try a.bindRawLabel(fm_chk1_ok);
            try a.cmpRegImm32(.rdx, 2);
            try a.jcc(.b, bad_a2_noval);
            try a.movRegMem(.r10, .rsi, 16);
            try a.movRegMem(.r11, .rsi, 24);
            const fm_chk2_ok = try a.label();
            try a.cmpRegImm32(.r11, @backingInt(cfg.ValTag.int));
            try a.jcc(.e, fm_chk2_ok);
            try a.cmpRegImm32(.r11, @backingInt(cfg.ValTag.float));
            try a.jcc(.ne, bad_a2);
            try a.bindRawLabel(fm_chk2_ok);
            // Both int fast path
            try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, do_flt);
            try a.cmpRegImm32(.r11, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, do_flt);
            try a.testRegReg(.r10, .r10);
            try a.jcc(.e, bad_z);
            const nz_m1 = try a.label();
            try a.cmpRegImm32(.r10, -1);
            try a.jcc(.ne, nz_m1);
            try a.xorRegReg(.rax, .rax);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
            try a.jmp(done);
            try a.bindRawLabel(nz_m1);
            try a.movRegReg(.rax, .r8);
            try a.cqo();
            try a.idivReg(.r10);
            try a.movRegReg(.rax, .rdx);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
            try a.jmp(done);

            try a.bindRawLabel(do_flt);
            // Convert both to float and compute x - trunc(x/y)*y
            const f1_f = try a.label();
            const f1_dn = try a.label();
            try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.float));
            try a.jcc(.e, f1_f);
            try a.cvtsi2sdRegReg(cache.xmm0, .r8);
            try a.jmp(f1_dn);
            try a.bindRawLabel(f1_f);
            try a.movqXmmReg(cache.xmm0, .r8);
            try a.bindRawLabel(f1_dn);
            const f2_f = try a.label();
            const f2_dn = try a.label();
            try a.cmpRegImm32(.r11, @backingInt(cfg.ValTag.float));
            try a.jcc(.e, f2_f);
            try a.cvtsi2sdRegReg(cache.xmm1, .r10);
            try a.jmp(f2_dn);
            try a.bindRawLabel(f2_f);
            try a.movqXmmReg(cache.xmm1, .r10);
            try a.bindRawLabel(f2_dn);
            // Exact IEEE-754 C fmod(x, y) via shared `rtl.c_fmod_f64` (identical NaN sign & semantics in opt and --no-opt).
            try a.callLabel(rtl.c_fmod_f64);
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
            try a.jmp(done);
            try a.bindRawLabel(bad_a1_noval);
            try a.movRegImm32(.rdi, 1);
            try a.movRegImm32(.rsi, 255);
            try a.jmp(bad_num);
            try a.bindRawLabel(bad_a2_noval);
            try a.movRegImm32(.rdi, 2);
            try a.movRegImm32(.rsi, 255);
            try a.jmp(bad_num);
            try a.bindRawLabel(bad_a1);
            try normalizeBadArgTag(a, .r8, .r9);
            try a.movRegImm32(.rdi, 1);
            try a.movRegReg(.rsi, .r9);
            try a.jmp(bad_num);
            try a.bindRawLabel(bad_a2);
            try normalizeBadArgTag(a, .r10, .r11);
            try a.movRegImm32(.rdi, 2);
            try a.movRegReg(.rsi, .r11);
            try a.jmp(bad_num);
            try a.bindRawLabel(bad_z);
            try a.movRegImm32(.rdi, 2);
            try a.movRegImm32(.rsi, 254);
            try a.jmp(bad_z_stub);
            try a.bindRawLabel(done);
            try emitStoreSingleAllRes(a, rtl);
        },

        // `u_proof` refuses calls to namespaces.
        .none, .ns_arg, .ns_math => return error.PlanInvariantViolation,
    }
}

fn emitStoreSingleAllRes(a: *CheckedAsm, rtl: *const RtLabels) !void {
    _ = rtl;
    // `_start` guarantees `ALL_RES_CAP >= 16` forever -> zero call to `ensure_all_res`!
    try a.movRegMem(.r10, .r12, Ctx.ALL_RES_PTR);
    try a.movMemReg(.r10, 0, .rax);
    try a.movMemReg(.r10, 8, .rdx);
    try a.movMemImm32(.r12, Ctx.ALL_RES_COUNT, 1);
}

pub fn emit(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
    saves_callee_regs: bool,
) !bool {
    _ = saves_callee_regs;
    const line = cfg.Program.lineOf(f.proto, pc);

    switch (ins.op) {
        .closure => {
            const child_fid = f.child_func_ids[ins.b];
            const child_f = &prog.funcs[child_fid];
            const num_up: u32 = @intCast(child_f.upvals.len);
            if (pc < fl.closure_stack_off.len and fl.closure_stack_off[pc] != null) {
                try a.leaRegMem(.rax, .rbp, fl.closure_stack_off[pc].?);
            } else {
                try a.movRegImm32(.rdi, ClosureObj.byteSize(num_up));
                try a.callLabel(rtl.arena_alloc);
            }
            try a.movDwordMemImm(.rax, ClosureObj.FUNC_ID, child_fid);
            try a.movDwordMemImm(.rax, ClosureObj.NUM_UPVALS, num_up);
            try a.leaRip(.rcx, rtl.func_labels[child_fid]);
            try a.movMemReg(.rax, ClosureObj.CODE_PTR, .rcx);

            for (child_f.upvals, 0..) |uv, ui| {
                if (uv.in_stack) {
                    try a.movRegMem(.rdx, .rbp, fl.cellPtrOff(uv.parent_cell_idx));
                } else {
                    try a.movRegMem(.r10, .rbp, layout.FrameHdr.CLOSURE_ENV);
                    try a.movRegMem(.rdx, .r10, ClosureObj.cellOff(uv.parent_cell_idx));
                }
                try a.movMemReg(.rax, ClosureObj.cellOff(@intCast(ui)), .rdx);
            }
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .closure, .r11);
            return true;
        },

        .get_upval => {
            if (pp.dead_def) return true;
            if (rtl.findPromotedUpval(ins.b)) |pu| {
                if (pu.is_xmm) {
                    try cache.storeRegF64(a, f, fl, ins.a, cache.physXmm(pu.phys_idx), .r11);
                } else {
                    try cache.storeRegTagged(a, f, fl, ins.a, cache.physGpr(pu.phys_idx), pu.val_tag, .r11);
                }
                return true;
            }
            try a.movRegMem(.r10, .rbp, layout.FrameHdr.CLOSURE_ENV);
            try a.movRegMem(.r10, .r10, ClosureObj.cellOff(ins.b));
            try a.movRegMem(.rax, .r10, 0);
            try a.movRegMem(.rdx, .r10, 8);
            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
            return true;
        },

        .set_upval => {
            if (rtl.findPromotedUpval(ins.b)) |pu| {
                if (pu.is_xmm) {
                    try cache.loadRegF64(a, f, fl, ins.a, cache.physXmm(pu.phys_idx), .r11);
                } else {
                    try cache.loadRegVal(a, f, fl, ins.a, cache.physGpr(pu.phys_idx));
                }
                return true;
            }
            try cache.loadReg(a, f, fl, ins.a, .rax, .rdx);
            try a.movRegMem(.r10, .rbp, layout.FrameHdr.CLOSURE_ENV);
            try a.movRegMem(.r10, .r10, ClosureObj.cellOff(ins.b));
            try a.movMemReg(.r10, 0, .rax);
            try a.movMemReg(.r10, 8, .rdx);
            return true;
        },

        .close_upvalues => {
            // Detach every captured local register `r >= ins.a` by allocating a fresh 16-byte cell
            // so previously created closures keep the closed snapshot!
            var r: u16 = ins.a;
            while (r < f.num_regs) : (r += 1) {
                if (!f.reg_captured[r]) continue;
                const cidx = f.reg_cell_idx[r].?;
                if (cidx < fl.cell_escapes.len and !fl.cell_escapes[cidx]) continue;
                try a.movRegImm32(.rdi, 16);
                try a.callLabel(rtl.arena_alloc);
                // Copy current value from old cell into fresh cell so live reads still see it!
                try a.movRegMem(.r10, .rbp, fl.cellPtrOff(cidx));
                try a.movRegMem(.rcx, .r10, 0);
                try a.movRegMem(.rdx, .r10, 8);
                try a.movMemReg(.rax, 0, .rcx);
                try a.movMemReg(.rax, 8, .rdx);
                try a.movMemReg(.rbp, fl.cellPtrOff(cidx), .rax);
            }
            return true;
        },

        .call => {
            // Fast path 0: Pure-typed & nil-guarded inline math builtins (`abs`, `sqrt`, `floor`/`ceil`, `min`/`max`, `fmod`).
            // Uses only rax/rcx/rdx/r10/r11/xmm0/xmm1 — zero flushAll, zero stack args, zero ALL_RES!
            if (pp.inline_math != .none) {
                const eff_b: u16 = if (ins.b != bc.all_results)
                    ins.b
                else if (pc > 0 and f.proto.code[pc - 1].op == .call and f.proto.code[pc - 1].a > ins.a)
                    f.proto.code[pc - 1].a - ins.a
                else
                    return error.PlanInvariantViolation;
                var cold_bad: [4]?cache.Label = @splat(null);
                if (pp.inline_math_guard_mask != 0) {
                    var ak: u16 = 0;
                    while (ak < eff_b and ak < 4) : (ak += 1) {
                        const bit: u8 = @as(u8, 1) << @intCast(ak);
                        if ((pp.inline_math_guard_mask & bit) == 0) continue;
                        const exp_tag: cfg.ValTag = switch (pp.inline_math) {
                            .abs_i64, .sqrt_i64, .floor_i64, .min_i64, .max_i64, .fmod_i64 => .int,
                            .abs_f64, .sqrt_f64, .floor_f64, .ceil_f64, .min_f64, .max_f64 => .float,
                            .fmod_f64 => if ((pp.inline_math_int_mask & bit) != 0) .int else .float,
                            .none => return error.PlanInvariantViolation,
                        };
                        const bad_lbl = try a.preserveLabel();
                        cold_bad[ak] = bad_lbl;
                        try cache.loadReg(a, f, fl, ins.a + 1 + ak, .rax, .rdx);
                        try a.cmpRegImm32(.rdx, @backingInt(exp_tag));
                        try a.jcc(.ne, bad_lbl);
                    }
                }
                var cold_fmod_zero: ?cache.Label = null;
                switch (pp.inline_math) {
                    .abs_i64 => {
                        try cache.loadRegVal(a, f, fl, ins.a + 1, .rax);
                        try a.movRegReg(.rdx, .rax);
                        try a.sarRegImm8(.rdx, 63);
                        try a.xorRegReg(.rax, .rdx);
                        try a.subRegReg(.rax, .rdx);
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                    },
                    .abs_f64 => {
                        try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm0, .r10);
                        try a.movqRegXmm(.rax, cache.xmm0);
                        try a.movRegImm64(.rdx, 0x7fffffffffffffff);
                        try a.andRegReg(.rax, .rdx);
                        try a.movqXmmReg(cache.xmm0, .rax);
                        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                    },
                    .sqrt_f64 => {
                        try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm0, .r10);
                        try a.sqrtsdRegReg(cache.xmm0, cache.xmm0);
                        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                    },
                    .sqrt_i64 => {
                        try cache.loadRegVal(a, f, fl, ins.a + 1, .rax);
                        try a.cvtsi2sdRegReg(cache.xmm0, .rax);
                        try a.sqrtsdRegReg(cache.xmm0, cache.xmm0);
                        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                    },
                    .floor_i64 => {
                        try cache.loadRegVal(a, f, fl, ins.a + 1, .rax);
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                    },
                    .floor_f64, .ceil_f64 => {
                        try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm0, .r10);
                        try a.roundsdRegReg(cache.xmm0, cache.xmm0, if (pp.inline_math == .floor_f64) 9 else 10);
                        const k_min63 = try a.constF64(@bitCast(@as(f64, -0x1p63)));
                        const k_max63 = try a.constF64(@bitCast(@as(f64, 0x1p63)));
                        const ret_flt = try a.preserveLabel();
                        const done = try a.preserveLabel();
                        try a.ucomisdRegRip(cache.xmm0, k_min63);
                        try a.jcc(.b, ret_flt);
                        try a.jcc(.p, ret_flt);
                        try a.ucomisdRegRip(cache.xmm0, k_max63);
                        try a.jcc(.ae, ret_flt);
                        try a.cvttsd2siRegReg(.rax, cache.xmm0);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                        try a.jmp(done);
                        try a.bindLabel(ret_flt);
                        try a.movqRegXmm(.rax, cache.xmm0);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                        try a.bindLabel(done);
                        try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                    },
                    .min_i64, .max_i64 => {
                        try cache.loadRegVal(a, f, fl, ins.a + 1, .rax);
                        const cc: cache.Cond = if (pp.inline_math == .min_i64) .g else .l;
                        var ak: u16 = 1;
                        while (ak < eff_b) : (ak += 1) {
                            try cache.loadRegVal(a, f, fl, ins.a + 1 + ak, .rcx);
                            try a.cmpRegReg(.rax, .rcx);
                            try a.cmovccRegReg(cc, .rax, .rcx);
                        }
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                    },
                    .min_f64, .max_f64 => {
                        // Intel SDM MINSD/MAXSD(dst=b, src=a): returns dst iff (b < a) / (b > a), else src (a).
                        // Exact bit-for-bit match with Lua/Mahina NaN and +/-0.0 tie semantics!
                        try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm0, .r10);
                        var ak: u16 = 1;
                        while (ak < eff_b) : (ak += 1) {
                            try cache.loadRegF64(a, f, fl, ins.a + 1 + ak, cache.xmm1, .r10);
                            if (pp.inline_math == .min_f64) {
                                try a.minsdRegReg(cache.xmm1, cache.xmm0);
                            } else {
                                try a.maxsdRegReg(cache.xmm1, cache.xmm0);
                            }
                            try a.movapsRegReg(cache.xmm0, cache.xmm1);
                        }
                        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                    },
                    .fmod_i64 => {
                        try cache.loadRegVal(a, f, fl, ins.a + 1, .rax);
                        try cache.loadRegVal(a, f, fl, ins.a + 2, .rcx);
                        const bad_z = try a.preserveLabel();
                        cold_fmod_zero = bad_z;
                        try a.testRegReg(.rcx, .rcx);
                        try a.jcc(.e, bad_z);
                        const nz_m1 = try a.preserveLabel();
                        const done_fm = try a.preserveLabel();
                        try a.cmpRegImm32(.rcx, -1);
                        try a.jcc(.ne, nz_m1);
                        try a.xorRegReg(.rax, .rax);
                        try a.jmp(done_fm);
                        try a.bindLabel(nz_m1);
                        try a.cqo();
                        try a.idivReg(.rcx);
                        try a.movRegReg(.rax, .rdx);
                        try a.bindLabel(done_fm);
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                    },
                    .fmod_f64 => {
                        if ((pp.inline_math_int_mask & 1) != 0) {
                            try cache.loadRegVal(a, f, fl, ins.a + 1, .rax);
                            try a.cvtsi2sdRegReg(cache.xmm0, .rax);
                        } else {
                            try cache.loadRegF64(a, f, fl, ins.a + 1, cache.xmm0, .r10);
                        }
                        if ((pp.inline_math_int_mask & 2) != 0) {
                            try cache.loadRegVal(a, f, fl, ins.a + 2, .rax);
                            try a.cvtsi2sdRegReg(cache.xmm1, .rax);
                        } else {
                            try cache.loadRegF64(a, f, fl, ins.a + 2, cache.xmm1, .r10);
                        }
                        try a.callLabelPreserveXmm8To11(rtl.c_fmod_f64);
                        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                    },
                    .none => return error.PlanInvariantViolation,
                }
                if (pp.inline_math_guard_mask != 0 or cold_fmod_zero != null) {
                    const done_im = try a.preserveLabel();
                    try a.jmp(done_im);
                    const im_orig = bc_names.originOf(f.proto, pc, ins.a);
                    const im_is_method: bool = if (im_orig) |orig| (orig.kind == .method) else false;
                    const im_name: []const u8 = switch (pp.builtin_id) {
                        .math_abs => "abs",
                        .math_sqrt => "sqrt",
                        .math_floor => "floor",
                        .math_ceil => "ceil",
                        .math_min => "min",
                        .math_max => "max",
                        .math_fmod => "fmod",
                        else => "math",
                    };
                    if (pp.inline_math_guard_mask != 0) {
                        const bad_num = try rtl.addBadArgFaultStubEx(a, im_name, "number", line, f.id, im_is_method);
                        for (0..4) |ak| {
                            if (cold_bad[ak]) |blbl| {
                                try a.bindLabel(blbl);
                                try a.movRegImm32(.rdi, @intCast(ak + 1));
                                try a.movRegImm32(.rsi, @backingInt(cfg.ValTag.nil));
                                try a.jmp(bad_num);
                            }
                        }
                    }
                    if (cold_fmod_zero) |zlbl| {
                        const bad_z_stub = try rtl.addBadArgFaultStubEx(a, "fmod", "zero", line, f.id, im_is_method);
                        try a.bindLabel(zlbl);
                        try a.movRegImm32(.rdi, 2);
                        try a.movRegImm32(.rsi, 254);
                        try a.jmp(bad_z_stub);
                    }
                    try a.bindLabel(done_im);
                }
                // Tail-call `return math.<op>(...)` (`ins.c == bc.all_results`): populate ALL_RES_PTR[0] & ALL_RES_COUNT=1.
                if (ins.c == bc.all_results) {
                    try cache.loadReg(a, f, fl, ins.a, .rax, .rdx);
                    try a.movRegMem(.r10, .r12, Ctx.ALL_RES_PTR);
                    try a.movMemReg(.r10, 0, .rax);
                    try a.movMemReg(.r10, 8, .rdx);
                    try a.movMemImm32(.r12, Ctx.ALL_RES_COUNT, 1);
                    try a.movMemImm32(.r12, Ctx.SCRATCH_0, ins.a);
                }
                return true;
            }
            const callee_orig = bc_names.originOf(f.proto, pc, ins.a);
            const callee_name: ?[]const u8 = if (callee_orig) |orig| orig.name else null;
            const is_method: bool = if (callee_orig) |orig| (orig.kind == .method) else false;
            const direct_gprs = [6]Reg{ .rcx, .rdx, .rdi, .rsi, .r8, .r9 };
            const direct_xmms = [6]Reg{ cache.xmm0, cache.xmm1, cache.xmm2, cache.xmm3, cache.xmm4, cache.xmm5 };

            // Case 1: Proven single builtin!
            if (pp.call_kind == .builtin) {
                try a.flushAll();
                try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
                try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
                const sb = try emitPrepareArgs(a, f, fl, rtl, ins);
                const known_nargs: ?u16 = if (ins.b != bc.all_results) ins.b else null;
                try emitBuiltinBody(a, f, rtl, pp.builtin_id, line, is_method, known_nargs);
                if (sb > 0) try a.addRegImm32(.rsp, @intCast(sb));
                try emitStoreCallResults(a, f, fl, rtl, pc, ins);
                return true;
            }

            // Case 2: Proven direct user closure call (with nil guard if TAG_NIL possible)!
            if (pp.call_kind == .direct_func) {
                const use_direct_abi = pp.direct_func_id < rtl.func_direct_abi.len and
                    rtl.func_direct_abi[pp.direct_func_id].enabled and
                    ins.b != bc.all_results and
                    ins.b == rtl.func_direct_abi[pp.direct_func_id].param_count;
                if (use_direct_abi) {
                    const dabi = rtl.func_direct_abi[pp.direct_func_id];
                    const has_nil_guard = (pp.lhs_fact.tags & proof.TAG_NIL) != 0;
                    if (has_nil_guard) {
                        if (dabi.preserves_xmm8_to_11) try a.evictCallerSavedKeepXmm8To11() else try a.evictCallerSaved();
                        try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
                        try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
                        try cache.loadReg(a, f, fl, ins.a, .r10, .rax);
                        const ok_c = try a.preserveLabel();
                        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.closure));
                        try a.jcc(.e, ok_c);
                        const bad_call_stub = try rtl.addDynTypeFaultStub(a, "attempt to call a ", try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value"), line, f.id);
                        try a.movRegReg(.rdx, .rax);
                        try a.jmp(bad_call_stub);
                        try a.bindLabel(ok_c);
                        var gpr_i: usize = 0;
                        var xmm_i: usize = 0;
                        for (0..dabi.param_count) |pi| {
                            const arg_r: u16 = ins.a + 1 + @as(u16, @intCast(pi));
                            switch (dabi.param_kind[pi]) {
                                1 => {
                                    try cache.loadRegF64(a, f, fl, arg_r, direct_xmms[xmm_i], .r11);
                                    xmm_i += 1;
                                },
                                2 => {
                                    try cache.loadRegVal(a, f, fl, arg_r, direct_gprs[gpr_i]);
                                    gpr_i += 1;
                                },
                                else => {
                                    try cache.loadReg(a, f, fl, arg_r, direct_gprs[gpr_i], direct_gprs[gpr_i + 1]);
                                    gpr_i += 2;
                                },
                            }
                        }
                    } else {
                        // Zero-spill direct call arg loading: pre-load `xmm0..3` from live `eph_xmm`/pins BEFORE
                        // evicting caller-saved state, and skip spilling dead-after-call `eph` args!
                        var xmm_pre: usize = 0;
                        var still_needed_mask: u64 = 0;
                        if (dabi.has_upvals and ins.a < 64) still_needed_mask |= (@as(u64, 1) << @intCast(ins.a));
                        for (0..dabi.param_count) |pi| {
                            const arg_r: u16 = ins.a + 1 + @as(u16, @intCast(pi));
                            if (dabi.param_kind[pi] == 1) {
                                if (xmm_pre < 4) {
                                    try cache.loadRegF64(a, f, fl, arg_r, direct_xmms[xmm_pre], .r11);
                                } else if (arg_r < 64) {
                                    still_needed_mask |= (@as(u64, 1) << @intCast(arg_r));
                                }
                                xmm_pre += 1;
                            } else if (arg_r < 64) {
                                still_needed_mask |= (@as(u64, 1) << @intCast(arg_r));
                            }
                        }
                        a.clearDyingAfterPc(pp.dead_after & ~still_needed_mask);
                        if (dabi.preserves_xmm8_to_11) try a.evictCallerSavedKeepXmm8To11() else try a.evictCallerSaved();
                        try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
                        try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
                        if (dabi.has_upvals) {
                            try cache.loadRegVal(a, f, fl, ins.a, .r10);
                        }
                        var gpr_i: usize = 0;
                        var xmm_i: usize = 0;
                        for (0..dabi.param_count) |pi| {
                            const arg_r: u16 = ins.a + 1 + @as(u16, @intCast(pi));
                            switch (dabi.param_kind[pi]) {
                                1 => {
                                    if (xmm_i >= 4) try cache.loadRegF64(a, f, fl, arg_r, direct_xmms[xmm_i], .r11);
                                    xmm_i += 1;
                                },
                                2 => {
                                    try cache.loadRegVal(a, f, fl, arg_r, direct_gprs[gpr_i]);
                                    gpr_i += 1;
                                },
                                else => {
                                    try cache.loadReg(a, f, fl, arg_r, direct_gprs[gpr_i], direct_gprs[gpr_i + 1]);
                                    gpr_i += 2;
                                },
                            }
                        }
                    }
                    const ret_lbl = try a.label();
                    if (dabi.preserves_xmm8_to_11) {
                        try a.callLabelPreserveXmm8To11(rtl.func_direct_labels[pp.direct_func_id]);
                    } else {
                        try a.callLabel(rtl.func_direct_labels[pp.direct_func_id]);
                    }
                    a.bindMarkerLabel(ret_lbl);
                    try rtl.recordCallSite(ret_lbl, line, f.id, callee_name);
                    switch (dabi.ret_kind) {
                        1 => {
                            if (ins.c >= 1) try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                        },
                        2 => {
                            if (ins.c >= 1) try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                            if (ins.c >= 2) try cache.storeRegF64(a, f, fl, ins.a + 1, cache.xmm1, .r11);
                        },
                        3 => {
                            if (ins.c >= 1) try cache.storeRegTagged(a, f, fl, ins.a, .rax, dabi.ret_tag, .r11);
                        },
                        else => {
                            try emitStoreCallResults(a, f, fl, rtl, pc, ins);
                        },
                    }
                    try emitDropSlotCleanup(a, f, fl, rtl, pc, ins);
                    return true;
                }
                const keep_x8 = pp.direct_func_id < rtl.func_direct_abi.len and rtl.func_direct_abi[pp.direct_func_id].preserves_xmm8_to_11;
                if (keep_x8) try a.evictCallerSavedKeepXmm8To11() else try a.evictCallerSaved();
                try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
                try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
                const sb = try emitPrepareArgs(a, f, fl, rtl, ins);
                if ((pp.lhs_fact.tags & proof.TAG_NIL) != 0) {
                    try cache.loadReg(a, f, fl, ins.a, .rdi, .r10);
                    const ok_c = try a.preserveLabel();
                    try a.cmpRegImm32(.r10, @backingInt(cfg.ValTag.closure));
                    try a.jcc(.e, ok_c);
                    const bad_call_stub = try rtl.addDynTypeFaultStub(a, "attempt to call a ", try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value"), line, f.id);
                    try a.movRegReg(.rdx, .r10);
                    try a.jmp(bad_call_stub);
                    try a.bindLabel(ok_c);
                } else {
                    try cache.loadRegVal(a, f, fl, ins.a, .rdi); // ClosureObj*
                }
                const ret_lbl = try a.label();
                if (keep_x8) {
                    try a.callLabelPreserveXmm8To11(rtl.func_labels[pp.direct_func_id]);
                } else {
                    try a.callLabel(rtl.func_labels[pp.direct_func_id]);
                }
                a.bindMarkerLabel(ret_lbl);
                try rtl.recordCallSite(ret_lbl, line, f.id, callee_name);
                if (sb > 0) try a.addRegImm32(.rsp, @intCast(sb));
                try emitStoreCallResults(a, f, fl, rtl, pc, ins);
                try emitDropSlotCleanup(a, f, fl, rtl, pc, ins);
                return true;
            }

            // Case 3: G2 guarded `<= 8`-target inline dispatch (with nil guard if TAG_NIL possible)!
            if (pp.call_kind == .guarded_dispatch) {
                const complete_cov = plan.guardedCallCompleteCoverage(pp);
                var gd_keep_x8 = complete_cov;
                var gd_direct = complete_cov and ins.b != bc.all_results;
                if (gd_keep_x8 or gd_direct) {
                    const t0 = pp.guarded_targets[0];
                    if (t0 >= rtl.func_direct_abi.len) {
                        gd_keep_x8 = false;
                        gd_direct = false;
                    } else {
                        const d0 = rtl.func_direct_abi[t0];
                        if (!d0.enabled or d0.param_count != ins.b or (d0.ret_kind == 2 and (ins.c == bc.all_results or ins.c >= 3))) {
                            gd_direct = false;
                        }
                        for (0..pp.guarded_count) |gi| {
                            const ti = pp.guarded_targets[gi];
                            if (ti >= rtl.func_direct_abi.len) {
                                gd_keep_x8 = false;
                                gd_direct = false;
                                break;
                            }
                            const di = rtl.func_direct_abi[ti];
                            if (!di.preserves_xmm8_to_11) gd_keep_x8 = false;
                            if (gd_direct) {
                                if (!di.enabled or di.param_count != d0.param_count or di.ret_kind != d0.ret_kind or di.ret_tag != d0.ret_tag) {
                                    gd_direct = false;
                                } else {
                                    for (0..d0.param_count) |pi| {
                                        if (di.param_kind[pi] != d0.param_kind[pi]) {
                                            gd_direct = false;
                                            break;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if (gd_direct) {
                    const d0 = rtl.func_direct_abi[pp.guarded_targets[0]];
                    const has_nil_guard = (pp.lhs_fact.tags & proof.TAG_NIL) != 0;
                    if (has_nil_guard) {
                        if (gd_keep_x8) try a.evictCallerSavedKeepXmm8To11() else try a.evictCallerSaved();
                        try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
                        try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
                        try cache.loadReg(a, f, fl, ins.a, .r10, .rax);
                        const ok_c = try a.preserveLabel();
                        try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.closure));
                        try a.jcc(.e, ok_c);
                        const bad_call_stub = try rtl.addDynTypeFaultStub(a, "attempt to call a ", try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value"), line, f.id);
                        try a.movRegReg(.rdx, .rax);
                        try a.jmp(bad_call_stub);
                        try a.bindLabel(ok_c);
                        var gpr_i: usize = 0;
                        var xmm_i: usize = 0;
                        for (0..d0.param_count) |pi| {
                            const arg_r: u16 = ins.a + 1 + @as(u16, @intCast(pi));
                            switch (d0.param_kind[pi]) {
                                1 => {
                                    try cache.loadRegF64(a, f, fl, arg_r, direct_xmms[xmm_i], .r11);
                                    xmm_i += 1;
                                },
                                2 => {
                                    try cache.loadRegVal(a, f, fl, arg_r, direct_gprs[gpr_i]);
                                    gpr_i += 1;
                                },
                                else => {
                                    try cache.loadReg(a, f, fl, arg_r, direct_gprs[gpr_i], direct_gprs[gpr_i + 1]);
                                    gpr_i += 2;
                                },
                            }
                        }
                    } else {
                        var xmm_pre: usize = 0;
                        var still_needed_mask: u64 = 0;
                        if (ins.a < 64) still_needed_mask |= (@as(u64, 1) << @intCast(ins.a));
                        for (0..d0.param_count) |pi| {
                            const arg_r: u16 = ins.a + 1 + @as(u16, @intCast(pi));
                            if (d0.param_kind[pi] == 1) {
                                if (xmm_pre < 4) {
                                    try cache.loadRegF64(a, f, fl, arg_r, direct_xmms[xmm_pre], .r11);
                                } else if (arg_r < 64) {
                                    still_needed_mask |= (@as(u64, 1) << @intCast(arg_r));
                                }
                                xmm_pre += 1;
                            } else if (arg_r < 64) {
                                still_needed_mask |= (@as(u64, 1) << @intCast(arg_r));
                            }
                        }
                        a.clearDyingAfterPc(pp.dead_after & ~still_needed_mask);
                        if (gd_keep_x8) try a.evictCallerSavedKeepXmm8To11() else try a.evictCallerSaved();
                        try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
                        try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
                        var gpr_i: usize = 0;
                        var xmm_i: usize = 0;
                        for (0..d0.param_count) |pi| {
                            const arg_r: u16 = ins.a + 1 + @as(u16, @intCast(pi));
                            switch (d0.param_kind[pi]) {
                                1 => {
                                    if (xmm_i >= 4) try cache.loadRegF64(a, f, fl, arg_r, direct_xmms[xmm_i], .r11);
                                    xmm_i += 1;
                                },
                                2 => {
                                    try cache.loadRegVal(a, f, fl, arg_r, direct_gprs[gpr_i]);
                                    gpr_i += 1;
                                },
                                else => {
                                    try cache.loadReg(a, f, fl, arg_r, direct_gprs[gpr_i], direct_gprs[gpr_i + 1]);
                                    gpr_i += 2;
                                },
                            }
                        }
                        try cache.loadRegVal(a, f, fl, ins.a, .r10);
                    }
                    try a.movRegMem32(.r11, .r10, ClosureObj.FUNC_ID);
                    const call_done = try a.preserveLabel();
                    for (0..pp.guarded_count) |gi| {
                        const target = pp.guarded_targets[gi];
                        const is_last = (gi + 1 == pp.guarded_count);
                        if (!is_last) {
                            const nxt = try a.preserveLabel();
                            try a.cmpRegImm32(.r11, @intCast(target));
                            try a.jcc(.ne, nxt);
                            const ret_lbl = try a.label();
                            if (gd_keep_x8) {
                                try a.callLabelPreserveXmm8To11(rtl.func_direct_labels[target]);
                            } else {
                                try a.callLabel(rtl.func_direct_labels[target]);
                            }
                            a.bindMarkerLabel(ret_lbl);
                            try rtl.recordCallSite(ret_lbl, line, f.id, callee_name);
                            try a.jmp(call_done);
                            try a.bindLabel(nxt);
                        } else {
                            const ret_lbl = try a.label();
                            if (gd_keep_x8) {
                                try a.callLabelPreserveXmm8To11(rtl.func_direct_labels[target]);
                            } else {
                                try a.callLabel(rtl.func_direct_labels[target]);
                            }
                            a.bindMarkerLabel(ret_lbl);
                            try rtl.recordCallSite(ret_lbl, line, f.id, callee_name);
                        }
                    }
                    try a.bindLabel(call_done);
                    switch (d0.ret_kind) {
                        1 => {
                            if (ins.c >= 1) try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                        },
                        2 => {
                            if (ins.c >= 1) try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                            if (ins.c >= 2) try cache.storeRegF64(a, f, fl, ins.a + 1, cache.xmm1, .r11);
                        },
                        3 => {
                            if (ins.c >= 1) try cache.storeRegTagged(a, f, fl, ins.a, .rax, d0.ret_tag, .r11);
                        },
                        else => {
                            try emitStoreCallResults(a, f, fl, rtl, pc, ins);
                        },
                    }
                    try emitDropSlotCleanup(a, f, fl, rtl, pc, ins);
                    return true;
                }
                if (gd_keep_x8) try a.evictCallerSavedKeepXmm8To11() else try a.evictCallerSaved();
                try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
                try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
                const sb = try emitPrepareArgs(a, f, fl, rtl, ins);
                if ((pp.lhs_fact.tags & proof.TAG_NIL) != 0) {
                    try cache.loadReg(a, f, fl, ins.a, .rdi, .r10);
                    const ok_c = try a.preserveLabel();
                    try a.cmpRegImm32(.r10, @backingInt(cfg.ValTag.closure));
                    try a.jcc(.e, ok_c);
                    const bad_call_stub = try rtl.addDynTypeFaultStub(a, "attempt to call a ", try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value"), line, f.id);
                    try a.movRegReg(.rdx, .r10);
                    try a.jmp(bad_call_stub);
                    try a.bindLabel(ok_c);
                } else {
                    try cache.loadRegVal(a, f, fl, ins.a, .rdi);
                }
                try a.movRegMem32(.r10, .rdi, ClosureObj.FUNC_ID);
                const call_done = try a.preserveLabel();
                for (0..pp.guarded_count) |gi| {
                    const target = pp.guarded_targets[gi];
                    const nxt = try a.preserveLabel();
                    try a.cmpRegImm32(.r10, @intCast(target));
                    try a.jcc(.ne, nxt);
                    const ret_lbl = try a.label();
                    if (gd_keep_x8) {
                        try a.callLabelPreserveXmm8To11(rtl.func_labels[target]);
                    } else {
                        try a.callLabel(rtl.func_labels[target]);
                    }
                    a.bindMarkerLabel(ret_lbl);
                    try rtl.recordCallSite(ret_lbl, line, f.id, callee_name);
                    try a.jmp(call_done);
                    try a.bindLabel(nxt);
                }
                // Fallback indirect call (unreachable when `complete_cov`, kept as cold fallback otherwise)
                if (!complete_cov) {
                    try a.movRegMem(.rax, .rdi, ClosureObj.CODE_PTR);
                    const ret_fb = try a.label();
                    try a.callReg(.rax);
                    a.bindMarkerLabel(ret_fb);
                    try rtl.recordCallSite(ret_fb, line, f.id, callee_name);
                }
                try a.bindLabel(call_done);
                if (sb > 0) try a.addRegImm32(.rsp, @intCast(sb));
                try emitStoreCallResults(a, f, fl, rtl, pc, ins);
                try emitDropSlotCleanup(a, f, fl, rtl, pc, ins);
                return true;
            }

            // Case 4: General dynamic indirect call (closure OR fault!)
            try a.evictCallerSaved();
            try a.movMemImm32(.r12, Ctx.FAULT_LINE, @intCast(line));
            try a.movDwordMemImm(.rbp, layout.FrameHdr.FUNC_AND_LINE + 4, line);
            const sb = try emitPrepareArgs(a, f, fl, rtl, ins);
            try cache.loadReg(a, f, fl, ins.a, .rdi, .r10);
            const call_done = try a.preserveLabel();
            const bad_call_stub = try rtl.addDynTypeFaultStub(a, "attempt to call a ", try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value"), line, f.id);
            const bad_call = try a.preserveLabel();
            try a.cmpRegImm32(.r10, @backingInt(cfg.ValTag.closure));
            try a.jcc(.ne, bad_call);
            try a.movRegMem(.rax, .rdi, ClosureObj.CODE_PTR);
            const ret_ind = try a.label();
            try a.callReg(.rax);
            a.bindMarkerLabel(ret_ind);
            try rtl.recordCallSite(ret_ind, line, f.id, callee_name);
            try a.jmp(call_done);

            try a.bindLabel(bad_call);
            try a.movRegReg(.rdx, .r10);
            try a.jmp(bad_call_stub);

            try a.bindLabel(call_done);
            if (sb > 0) try a.addRegImm32(.rsp, @intCast(sb));
            try emitStoreCallResults(a, f, fl, rtl, pc, ins);
            try emitDropSlotCleanup(a, f, fl, rtl, pc, ins);
            return true;
        },

        else => return false,
    }
}

fn emitDropSlotCleanup(
    a: *cache.CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
) !void {
    if (pc < fl.drop_slot_offs.len) {
        if (fl.drop_slot_offs[pc]) |doff| {
            const ret_slot: u8 = if (pc < fl.drop_slot_ret_slots.len) fl.drop_slot_ret_slots[pc] else 0;
            if (ins.c == bc.all_results) {
                // Last-arg `all_results` factory call (`score(make(i))`): track slot `ret_slot` in
                // `[rbp + doff]` and drop the previous iteration's instance (proven dead at `pc`).
                try a.movRegMem(.rdi, .rbp, doff);
                try a.xorRegReg(.rcx, .rcx);
                if (ret_slot == 0) {
                    try cache.loadReg(a, f, fl, ins.a, .r10, .r9);
                    try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.table));
                    try a.cmovccRegReg(.e, .rcx, .r10);
                } else {
                    const no_slot = try a.preserveLabel();
                    try a.movRegMem(.r9, .r12, Ctx.ALL_RES_COUNT);
                    try a.cmpRegImm32(.r9, @intCast(ret_slot));
                    try a.jcc(.be, no_slot);
                    try a.movRegMem(.r8, .r12, Ctx.ALL_RES_PTR);
                    try a.movRegMem(.rdx, .r8, @intCast(@as(u32, ret_slot) * 16 + 8));
                    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                    try a.jcc(.ne, no_slot);
                    try a.movRegMem(.rcx, .r8, @intCast(@as(u32, ret_slot) * 16));
                    try a.bindLabel(no_slot);
                }
                try a.movMemReg(.rbp, doff, .rcx);
                const d_skip = try a.preserveLabel();
                try a.testRegReg(.rdi, .rdi);
                try a.jcc(.e, d_skip);
                try a.callLabel(rtl.tbl_drop);
                try a.bindLabel(d_skip);
                return;
            }
            if (ret_slot >= ins.c) {
                // Discarded factory return slot: drop returned table immediately if tag == .table!
                const d_skip = try a.preserveLabel();
                if (ret_slot == 0) {
                    // `(rax, rdx)` still holds return slot 0 from the call!
                    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                    try a.jcc(.ne, d_skip);
                    try a.movRegReg(.rdi, .rax);
                } else {
                    try a.movRegMem(.r9, .r12, Ctx.ALL_RES_COUNT);
                    try a.cmpRegImm32(.r9, @intCast(ret_slot));
                    try a.jcc(.be, d_skip);
                    try a.movRegMem(.r8, .r12, Ctx.ALL_RES_PTR);
                    try a.movRegMem(.rdx, .r8, @intCast(@as(u32, ret_slot) * 16 + 8));
                    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                    try a.jcc(.ne, d_skip);
                    try a.movRegMem(.rdi, .r8, @intCast(@as(u32, ret_slot) * 16));
                }
                try a.testRegReg(.rdi, .rdi);
                try a.jcc(.e, d_skip);
                try a.callLabel(rtl.tbl_drop);
                try a.bindLabel(d_skip);
                return;
            }

            const res_reg: u16 = ins.a + @as(u16, ret_slot);
            const alt_opt = if (pc < fl.drop_slot_alt_offs.len) fl.drop_slot_alt_offs[pc] else null;
            const creg_opt = if (pc < fl.drop_slot_carry_regs.len) fl.drop_slot_carry_regs[pc] else null;
            if (alt_opt != null and creg_opt != null) {
                const doff1 = alt_opt.?;
                const creg = creg_opt.?;
                const use_slot0 = try a.preserveLabel();
                const have_old = try a.preserveLabel();
                const d_skip = try a.preserveLabel();
                // Only track in drop slot if returned value is actually a `.table` (handles table-or-nil factories!)
                try cache.loadReg(a, f, fl, res_reg, .r10, .r9);
                try a.xorRegReg(.rcx, .rcx);
                try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.table));
                try a.cmovccRegReg(.ne, .r10, .rcx);
                try cache.loadReg(a, f, fl, creg, .rax, .rdx);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, use_slot0);
                try a.cmpRegMem(.rax, .rbp, doff);
                try a.jcc(.ne, use_slot0);
                // carry_reg holds slot 0 -> recycle slot 1
                try a.movRegMem(.rdi, .rbp, doff1);
                try a.movMemReg(.rbp, doff1, .r10);
                try a.jmp(have_old);
                try a.bindLabel(use_slot0);
                try a.movRegMem(.rdi, .rbp, doff);
                try a.movMemReg(.rbp, doff, .r10);
                try a.bindLabel(have_old);
                try a.testRegReg(.rdi, .rdi);
                try a.jcc(.e, d_skip);
                try a.callLabel(rtl.tbl_drop);
                try a.bindLabel(d_skip);
            } else {
                // Drop previous instance (proven dead at `pc`), track new one iff tag == .table.
                try a.movRegMem(.rdi, .rbp, doff);
                try cache.loadReg(a, f, fl, res_reg, .rcx, .r9);
                try a.xorRegReg(.r10, .r10);
                try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.table));
                try a.cmovccRegReg(.ne, .rcx, .r10);
                try a.movMemReg(.rbp, doff, .rcx);
                const d_skip = try a.preserveLabel();
                try a.testRegReg(.rdi, .rdi);
                try a.jcc(.e, d_skip);
                try a.callLabel(rtl.tbl_drop);
                try a.bindLabel(d_skip);
            }
        }
    }
}
