//! Shared runtime helper routines & compile-time signed reciprocal math
//! for Phase 3 (`cross-call-loop-v1`).
const std = @import("std");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const alloc = @import("table_fallback_alloc.zig");
const trt = @import("table_fallback_rt.zig");
const ef = @import("cross_call_loop_effects.zig");
const avx2 = @import("cross_call_loop_avx2.zig");

const A = x.Assembler;
const L = x.Label;

pub const argv_argc_off: i32 = rt.block + 64;
pub const argv_ptr_off: i32 = rt.block + 72;

// Unboxed 8-byte homogeneous dense numeric array flags stored in `TableHeader.hdr_flags`.
// `(flags >> 4) & 3` directly yields `1 = tag_i64` or `2 = tag_f64`.
pub const flag_unboxed_i64: u16 = 0x10;
pub const flag_unboxed_f64: u16 = 0x20;
pub const flag_unboxed_mask: u16 = 0x30;
// Dedicated exact-size 2 MiB THP mapping for >= 2 MiB unboxed arrays (`arr_buf == raw - 8`,
// so `arr_buf[1]` starts at exact 2 MiB-aligned `raw + 0` with zero header padding!).
pub const flag_uarr_thp: u16 = 0x40;

fn linuxSyscall(a: *A, nr: u32) !void {
    try a.movRegImm32(.rax, nr);
    try rt.raw(a, &.{ 0x0f, 0x05 });
}

fn repMovsq(a: *A) !void {
    try rt.raw(a, &.{ 0xf3, 0x48, 0xa5 });
}

fn repStosb(a: *A) !void {
    try rt.raw(a, &.{ 0xf3, 0xaa });
}

pub const StaticRecip = struct {
    magic: u64,
    shift: u6,
    kind: u8, // 0=pos_pow2, 1=neg_pow2, 2=pos_gen, 3=neg_gen
};

/// Exact compile-time signed 64-bit floor-div reciprocal matching `avx2.emitRecipInitRt`.
/// Caller guarantees `d != 0`.
pub fn computeRecipStatic(d: i64) StaticRecip {
    std.debug.assert(d != 0);
    const neg: u8 = if (d < 0) 1 else 0;
    const abs_d: u64 = if (d < 0) @bitCast(-%d) else @bitCast(d);
    if ((abs_d & (abs_d - 1)) == 0) {
        const sh: u6 = @intCast(63 - @clz(abs_d));
        return .{ .magic = 0, .shift = sh, .kind = neg };
    }
    const sh: u6 = @intCast(63 - @clz(abs_d - 1));
    const num: u128 = @as(u128, 1) << (@as(u7, 64) + @as(u7, sh));
    const q: u64 = @intCast(num / @as(u128, abs_d));
    return .{ .magic = q +% 1, .shift = sh, .kind = 2 + neg };
}

pub fn roundDownXmm0(a: *A) !void {
    try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 }); // vroundsd xmm0, xmm0, xmm0, 9
}

pub fn roundUpXmm0(a: *A) !void {
    try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 10 }); // vroundsd xmm0, xmm0, xmm0, 10
}

pub const Labels = struct {
    rt_show: L,
    rt_str_span: L,
    rt_arg_get: L,
    rt_tonumber: L,
    rt_str_eq: L,
    rt_eq_val: L,
    rt_pow_f64: L,
    rt_uarr_demote: L,
    rt_uarr_get: L,
    rt_uarr_set: L,
    rt_uarr_len: L,
    rt_uarr_clear_reuse: L,
    rt_uarr_drop: L,
    rt_uarr_alloc_thp: L,
    rt_uarr_free_buf: L,
    rt_thp_destroy: L,
    rt_sync_hoisted_arr: L,
    str_table_lbl: L,

    pub fn init(a: *A) !Labels {
        return .{
            .rt_show = try a.label(),
            .rt_str_span = try a.label(),
            .rt_arg_get = try a.label(),
            .rt_tonumber = try a.label(),
            .rt_str_eq = try a.label(),
            .rt_eq_val = try a.label(),
            .rt_pow_f64 = try a.label(),
            .rt_uarr_demote = try a.label(),
            .rt_uarr_get = try a.label(),
            .rt_uarr_set = try a.label(),
            .rt_uarr_len = try a.label(),
            .rt_uarr_clear_reuse = try a.label(),
            .rt_uarr_drop = try a.label(),
            .rt_uarr_alloc_thp = try a.label(),
            .rt_uarr_free_buf = try a.label(),
            .rt_thp_destroy = try a.label(),
            .rt_sync_hoisted_arr = try a.label(),
            .str_table_lbl = try a.label(),
        };
    }

    pub fn emit(self: Labels, a: *A, prog: *const ef.Program, l: cli.Labels, print: rt.Labels, al: alloc.Labels, t: trt.Labels, thp_list_off: i32) !void {
        // 1. rt_str_span: rdi = str_bits -> rsi = ptr, rdx = len
        {
            const is_cstr = try a.label();
            const sloop = try a.label();
            const sdone = try a.label();
            a.bind(self.rt_str_span);
            try a.cmpRegImm32(.rdi, 65536);
            try a.jcc(.ae, is_cstr);
            try rt.address(a, .rax, self.str_table_lbl);
            try alloc.leaRegMem(a, .rcx, .rdi, -1);
            try a.loadRegMemSib(.rsi, .rax, .rcx, 8, false, 0);
            try a.movRegReg(.rdx, .rsi);
            try a.shrRegImm8(.rdx, 32);
            try a.movsxdRegReg(.rsi, .rsi);
            try a.addRegReg(.rsi, .rax);
            try a.ret();

            a.bind(is_cstr);
            try a.movRegReg(.rsi, .rdi);
            try a.xorRegReg(.rdx, .rdx);
            a.bind(sloop);
            try a.loadRegMemSib(.rax, .rsi, .rdx, 1, false, 0);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.e, sdone);
            try a.incReg(.rdx);
            try a.jmp(sloop);
            a.bind(sdone);
            try a.ret();
        }

        // 2. rt_arg_get: rdi = kbits, rsi = ktag -> rax = str_bits, rdx = tag
        {
            const absent = try a.label();
            const try_intern = try a.label();
            const cmp_loop = try a.label();
            const next_str = try a.label();
            const ret_raw = try a.label();
            a.bind(self.rt_arg_get);
            try rt.call(a, t.canon_key);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.ne, absent);
            try a.cmpRegImm32(.rsi, ef.tag_i64);
            try a.jcc(.ne, absent);
            try a.cmpRegMem(.rdi, .r12, argv_argc_off);
            try a.jcc(.ae, absent);
            try a.push(.rbx);
            try a.push(.rdi);
            try a.loadRegMemSib(.rdi, .r12, .rdi, 8, false, argv_ptr_off);
            try rt.call(a, self.rt_str_span);
            try a.push(.rsi);
            try a.push(.rdx);
            if (prog.strings.len > 0) {
                try a.movRegImm32(.rbx, 1);
                a.bind(try_intern);
                try a.cmpRegImm32(.rbx, @intCast(prog.strings.len));
                try a.jcc(.a, ret_raw);
                try a.movRegReg(.rdi, .rbx);
                try rt.call(a, self.rt_str_span);
                try a.cmpRegMem(.rdx, .rsp, 0);
                try a.jcc(.ne, next_str);
                try a.movRegMem(.r8, .rsp, 8);
                try a.xorRegReg(.rcx, .rcx);
                a.bind(cmp_loop);
                try a.cmpRegReg(.rcx, .rdx);
                const matched = try a.label();
                try a.jcc(.ae, matched);
                try a.loadRegMemSib(.r9, .rsi, .rcx, 1, false, 0);
                try a.loadRegMemSib(.r10, .r8, .rcx, 1, false, 0);
                try a.cmpRegReg(.r9, .r10);
                try a.jcc(.ne, next_str);
                try a.incReg(.rcx);
                try a.jmp(cmp_loop);
                a.bind(matched);
                try a.movRegReg(.rax, .rbx);
                try a.movRegImm32(.rdx, ef.tag_str);
                try a.addRegImm32(.rsp, 24);
                try a.pop(.rbx);
                try a.ret();

                a.bind(next_str);
                try a.incReg(.rbx);
                try a.jmp(try_intern);
            }
            a.bind(ret_raw);
            try a.xorRegReg(.rbx, .rbx);
            const argv_loop = try a.label();
            const argv_next = try a.label();
            const argv_done = try a.label();
            a.bind(argv_loop);
            try a.cmpRegMem(.rbx, .rsp, 16);
            try a.jcc(.ae, argv_done);
            try a.loadRegMemSib(.rdi, .r12, .rbx, 8, false, argv_ptr_off);
            try rt.call(a, self.rt_str_span);
            try a.cmpRegMem(.rdx, .rsp, 0);
            try a.jcc(.ne, argv_next);
            try a.movRegMem(.r8, .rsp, 8);
            try a.xorRegReg(.rcx, .rcx);
            const acmp = try a.label();
            const amatch = try a.label();
            a.bind(acmp);
            try a.cmpRegReg(.rcx, .rdx);
            try a.jcc(.ae, amatch);
            try a.loadRegMemSib(.r9, .rsi, .rcx, 1, false, 0);
            try a.loadRegMemSib(.r10, .r8, .rcx, 1, false, 0);
            try a.cmpRegReg(.r9, .r10);
            try a.jcc(.ne, argv_next);
            try a.incReg(.rcx);
            try a.jmp(acmp);
            a.bind(amatch);
            try a.movRegReg(.rax, .rsi);
            try a.movRegImm32(.rdx, ef.tag_str);
            try a.addRegImm32(.rsp, 24);
            try a.pop(.rbx);
            try a.ret();
            a.bind(argv_next);
            try a.incReg(.rbx);
            try a.jmp(argv_loop);
            a.bind(argv_done);
            try a.movRegMem(.rax, .rsp, 8);
            try a.movRegImm32(.rdx, ef.tag_str);
            try a.addRegImm32(.rsp, 24);
            try a.pop(.rbx);
            try a.ret();
            a.bind(absent);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            try a.ret();
        }

        // 3. rt_tonumber: rdi = bits, rsi = tag -> rax = bits, rdx = tag
        {
            const pass_num = try a.label();
            const is_str = try a.label();
            a.bind(self.rt_tonumber);
            try a.cmpRegImm32(.rsi, ef.tag_i64);
            try a.jcc(.e, pass_num);
            try a.cmpRegImm32(.rsi, ef.tag_f64);
            try a.jcc(.e, pass_num);
            try a.cmpRegImm32(.rsi, ef.tag_str);
            try a.jcc(.e, is_str);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            try a.ret();

            a.bind(pass_num);
            try a.movRegReg(.rax, .rdi);
            try a.movRegReg(.rdx, .rsi);
            try a.ret();

            a.bind(is_str);
            try rt.call(a, self.rt_str_span);
            try a.movRegReg(.rdi, .rsi);
            try a.movRegReg(.rsi, .rdx);
            try a.xorRegReg(.rdx, .rdx);
            try a.jmp(l.parse);
        }

        // 4. rt_str_eq: rdi = str1_bits, rsi = str2_bits -> rax = 0 or 1
        {
            const eq_yes = try a.label();
            const eq_no = try a.label();
            const byte_loop = try a.label();
            a.bind(self.rt_str_eq);
            try a.cmpRegReg(.rdi, .rsi);
            try a.jcc(.e, eq_yes);
            try a.cmpRegImm32(.rdi, 65536);
            const slow = try a.label();
            try a.jcc(.ae, slow);
            try a.cmpRegImm32(.rsi, 65536);
            try a.jcc(.b, eq_no);
            a.bind(slow);
            try a.push(.rsi);
            try rt.call(a, self.rt_str_span);
            try a.pop(.rdi);
            try a.push(.rsi);
            try a.push(.rdx);
            try rt.call(a, self.rt_str_span);
            try a.pop(.rcx);
            try a.pop(.r8);
            try a.cmpRegReg(.rcx, .rdx);
            try a.jcc(.ne, eq_no);
            try a.xorRegReg(.r9, .r9);
            a.bind(byte_loop);
            try a.cmpRegReg(.r9, .rcx);
            try a.jcc(.ae, eq_yes);
            try a.loadRegMemSib(.rax, .r8, .r9, 1, false, 0);
            try a.loadRegMemSib(.r10, .rsi, .r9, 1, false, 0);
            try a.cmpRegReg(.rax, .r10);
            try a.jcc(.ne, eq_no);
            try a.incReg(.r9);
            try a.jmp(byte_loop);
            a.bind(eq_yes);
            try a.movRegImm32(.rax, 1);
            try a.ret();
            a.bind(eq_no);
            try a.xorRegReg(.rax, .rax);
            try a.ret();
        }

        // 5. rt_eq_val: lhs=(rsi, rdx), rhs=(rcx, r8) -> rax = 0 or 1
        {
            const diff_tag = try a.label();
            const is_num = try a.label();
            const is_str = try a.label();
            const eq_yes = try a.label();
            const eq_no = try a.label();
            a.bind(self.rt_eq_val);
            try a.cmpRegReg(.rdx, .r8);
            try a.jcc(.ne, diff_tag);
            try a.cmpRegImm32(.rdx, ef.tag_nil);
            try a.jcc(.e, eq_yes);
            try a.cmpRegImm32(.rdx, ef.tag_f64);
            try a.jcc(.e, is_num);
            try a.cmpRegImm32(.rdx, ef.tag_str);
            try a.jcc(.e, is_str);
            try a.cmpRegReg(.rsi, .rcx);
            try a.setcc(.e, .rax);
            try a.movzxRegReg8(.rax, .rax);
            try a.ret();

            a.bind(diff_tag);
            try a.movRegReg(.rax, .rdx);
            try a.orRegReg(.rax, .r8);
            try a.cmpRegImm32(.rax, ef.tag_i64 | ef.tag_f64);
            try a.jcc(.ne, eq_no);
            try alloc.testRegReg(a, .rdx, .rdx);
            try a.jcc(.e, eq_no);
            try alloc.testRegReg(a, .r8, .r8);
            try a.jcc(.e, eq_no);

            a.bind(is_num);
            try rt.call(a, t.compare_num);
            try a.cmpRegImm32(.rax, 0);
            try a.setcc(.e, .rax);
            try a.movzxRegReg8(.rax, .rax);
            try a.ret();

            a.bind(is_str);
            try a.movRegReg(.rdi, .rsi);
            try a.movRegReg(.rsi, .rcx);
            try a.jmp(self.rt_str_eq);

            a.bind(eq_yes);
            try a.movRegImm32(.rax, 1);
            try a.ret();
            a.bind(eq_no);
            try a.xorRegReg(.rax, .rax);
            try a.ret();
        }

        // 6. rt_show: rdi = bits, rdx = tag (expects rbp = r12!)
        // cli_print_float clobbers r12 and rbx without saving; preserve them.
        {
            const show_bool = try a.label();
            const show_str = try a.label();
            const show_no = try a.label();
            a.bind(self.rt_show);
            try a.cmpRegImm32(.rdx, ef.tag_bool);
            try a.jcc(.e, show_bool);
            try a.cmpRegImm32(.rdx, ef.tag_str);
            try a.jcc(.e, show_str);
            try a.push(.r12);
            try a.push(.rbx);
            try a.subRegImm32(.rsp, 8);
            try rt.call(a, l.show);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.rbx);
            try a.pop(.r12);
            try a.ret();

            a.bind(show_bool);
            try alloc.testRegReg(a, .rdi, .rdi);
            try a.jcc(.e, show_no);
            try cli.span(a, l.yes, 4);
            try a.jmp(print.span);
            a.bind(show_no);
            try cli.span(a, l.no, 5);
            try a.jmp(print.span);

            a.bind(show_str);
            try rt.call(a, self.rt_str_span);
            try a.jmp(print.span);
        }

        // 7. rt_pow_f64: xmm0 ^ xmm1 (exact integer exponent fast path)
        {
            const pow_loop = try a.label();
            const pow_odd = try a.label();
            const pow_done = try a.label();
            const pow_neg = try a.label();
            a.bind(self.rt_pow_f64);
            try a.cvttsd2siRegReg(.rcx, x.xmm1);
            try a.movRegImm64(.rax, @bitCast(@as(f64, 1.0)));
            try a.movqXmmReg(x.xmm2, .rax);
            try alloc.testRegReg(a, .rcx, .rcx);
            try a.jcc(.s, pow_neg);
            try a.jmp(pow_loop);
            a.bind(pow_neg);
            try a.negReg(.rcx);
            try a.movapsRegReg(x.xmm3, x.xmm2);
            try a.divsdRegReg(x.xmm3, x.xmm0);
            try a.movapsRegReg(x.xmm0, x.xmm3);
            a.bind(pow_loop);
            try alloc.testRegReg(a, .rcx, .rcx);
            try a.jcc(.e, pow_done);
            try a.testRegImm32(.rcx, 1);
            try a.jcc(.e, pow_odd);
            try a.mulsdRegReg(x.xmm2, x.xmm0);
            a.bind(pow_odd);
            try a.mulsdRegReg(x.xmm0, x.xmm0);
            try a.shrRegImm8(.rcx, 1);
            try a.jmp(pow_loop);
            a.bind(pow_done);
            try a.movqRegXmm(.rax, x.xmm2);
            try a.movRegImm32(.rdx, ef.tag_f64);
            try a.ret();
        }

        // 8. rt_uarr_len: rdi = hdr -> rax = len
        {
            a.bind(self.rt_uarr_len);
            try a.movzxRegMem16(.rax, .rdi, trt.hdr_flags);
            try a.testRegImm32(.rax, flag_unboxed_mask);
            try a.jcc(.e, t.table_len);
            try a.movRegMem32(.rax, .rdi, trt.hdr_ext_size);
            try a.subRegImm32(.rax, 1);
            try a.ret();
        }

        // 9. rt_uarr_get: rdi = hdr, rsi = kbits, rdx = ktag -> rax = vbits, rdx = vtag
        {
            const do_lookup = try a.label();
            const ret_nil = try a.label();
            a.bind(self.rt_uarr_get);
            try a.movzxRegMem16(.r8, .rdi, trt.hdr_flags);
            try a.testRegImm32(.r8, flag_unboxed_mask);
            try a.jcc(.e, t.table_get);
            try a.cmpRegImm32(.rdx, ef.tag_i64);
            try a.jcc(.e, do_lookup);
            try a.cmpRegImm32(.rdx, ef.tag_f64);
            try a.jcc(.ne, ret_nil);
            try a.push(.rdi);
            try a.push(.r8);
            try a.subRegImm32(.rsp, 8);
            try a.movRegReg(.rdi, .rsi);
            try a.movRegReg(.rsi, .rdx);
            try rt.call(a, t.canon_key);
            try a.movRegReg(.rcx, .rdi);
            try a.movRegReg(.r9, .rsi);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.r8);
            try a.pop(.rdi);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.ne, ret_nil);
            try a.cmpRegImm32(.r9, ef.tag_i64);
            try a.jcc(.ne, ret_nil);
            try a.movRegReg(.rsi, .rcx);

            a.bind(do_lookup);
            try a.movRegMem32(.rax, .rdi, trt.hdr_ext_size);
            try a.subRegImm32(.rax, 1);
            try alloc.leaRegMem(a, .rcx, .rsi, -1);
            try a.cmpRegReg(.rcx, .rax);
            try a.jcc(.ae, ret_nil);
            try a.movRegMem(.r9, .rdi, trt.hdr_arr_buf);
            try a.loadRegMemSib(.rax, .r9, .rsi, 8, false, 0);
            try a.movRegReg(.rdx, .r8);
            try a.shrRegImm8(.rdx, 4);
            try a.andRegImm32(.rdx, 3);
            try a.ret();

            a.bind(ret_nil);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            try a.ret();
        }

        // 10. rt_uarr_demote: rdi = arena, rsi = hdr -> rax = 0 (ok) or status_oom
        {
            const empty_demote = try a.label();
            const empty_no_buf = try a.label();
            const demote_oom = try a.label();
            const demote_done = try a.label();
            a.bind(self.rt_uarr_demote);
            try a.push(.rbx);
            try a.push(.r13);
            try a.push(.r14);
            try a.push(.r15);
            try a.subRegImm32(.rsp, 8);
            try a.movRegReg(.r13, .rdi); // arena
            try a.movRegReg(.r14, .rsi); // hdr
            try a.movzxRegMem16(.rbx, .r14, trt.hdr_flags);
            try a.shrRegImm8(.rbx, 4);
            try a.andRegImm32(.rbx, 3); // elem_tag (1 or 2)

            try a.movRegMem32(.rcx, .r14, trt.hdr_arr_live);
            try alloc.testRegReg(a, .rcx, .rcx);
            try a.jcc(.e, empty_demote);

            // Non-empty: allocate cap * 9 zeroed buffer
            try a.movRegMem32(.rax, .r14, trt.hdr_arr_cap);
            try a.imulRegRegImm32(.rsi, .rax, 9);
            try a.movRegReg(.rdi, .r13);
            try rt.call(a, al.alloc_zero);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.e, demote_oom);
            try a.movRegReg(.r15, .rax); // new_buf

            // Copy arr_live qwords from old_buf[1..] -> new_buf[1..]
            try alloc.leaRegMem(a, .rdi, .r15, 8);
            try a.movRegMem(.rsi, .r14, trt.hdr_arr_buf);
            try a.addRegImm32(.rsi, 8);
            try a.movRegMem32(.rcx, .r14, trt.hdr_arr_live);
            try repMovsq(a);

            // Fill new_tags[1..arr_live] with elem_tag
            try a.movRegMem32(.rcx, .r14, trt.hdr_arr_cap);
            try a.leaRegMemSib(.rdi, .r15, .rcx, 8, 1);
            try a.movRegMem32(.rcx, .r14, trt.hdr_arr_live);
            try a.movRegReg(.rax, .rbx);
            try repStosb(a);

            // Free old_buf (handles both arena and exact-2MiB THP mappings; clears flag_uarr_thp)
            try a.movRegReg(.rdi, .r13);
            try a.movRegReg(.rsi, .r14);
            try rt.call(a, self.rt_uarr_free_buf);

            // Install new_buf and clear unboxed flag bits
            try a.movMemReg(.r14, trt.hdr_arr_buf, .r15);
            try a.movzxRegMem16(.rax, .r14, trt.hdr_flags);
            try a.andRegImm32(.rax, ~@as(i32, flag_unboxed_mask));
            try a.storeMemReg(.r14, 2, trt.hdr_flags, .rax);
            try a.xorRegReg(.rax, .rax);
            try a.jmp(demote_done);

            a.bind(empty_demote);
            try a.movRegReg(.rdi, .r13);
            try a.movRegReg(.rsi, .r14);
            try rt.call(a, self.rt_uarr_free_buf);
            try a.xorRegReg(.rax, .rax);
            try a.movMemReg(.r14, trt.hdr_arr_buf, .rax);
            try a.movMemReg32(.r14, trt.hdr_arr_cap, .rax);
            a.bind(empty_no_buf);
            try a.xorRegReg(.rax, .rax);
            try a.movMemReg32(.r14, trt.hdr_ext_size, .rax);
            try a.movMemReg32(.r14, trt.hdr_arr_live, .rax);
            try a.movzxRegMem16(.rax, .r14, trt.hdr_flags);
            try a.andRegImm32(.rax, ~@as(i32, flag_unboxed_mask));
            try a.storeMemReg(.r14, 2, trt.hdr_flags, .rax);
            try a.xorRegReg(.rax, .rax);
            try a.jmp(demote_done);

            a.bind(demote_oom);
            try a.movRegImm32(.rax, trt.status_oom);

            a.bind(demote_done);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.r15);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);
            try a.ret();
        }

        // 11. rt_uarr_set: rdi = arena, rsi = hdr, rdx = kbits, rcx = ktag, r8 = vbits, r9 = vtag -> rax = status
        {
            const check_append = try a.label();
            const do_append = try a.label();
            const grow_have_cap = try a.label();
            const grow_no_copy = try a.label();
            const grow_oom = try a.label();
            const demote_and_set = try a.label();
            const ret_oom = try a.label();
            a.bind(self.rt_uarr_set);
            try a.movzxRegMem16(.rax, .rsi, trt.hdr_flags);
            try a.testRegImm32(.rax, flag_unboxed_mask);
            try a.jcc(.e, t.table_set);
            try a.shrRegImm8(.rax, 4);
            try a.andRegImm32(.rax, 3);
            try a.cmpRegImm32(.rcx, ef.tag_i64);
            try a.jcc(.ne, demote_and_set);
            try a.cmpRegReg(.r9, .rax);
            try a.jcc(.ne, demote_and_set);
            try a.cmpRegImm32(.rdx, 1);
            try a.jcc(.l, demote_and_set);
            try a.movRegMem32(.r10, .rsi, trt.hdr_ext_size);
            try a.cmpRegReg(.rdx, .r10);
            try a.jcc(.ae, check_append);
            // Overwrite 1 <= k < ext_size
            try a.movRegMem(.r11, .rsi, trt.hdr_arr_buf);
            try a.storeMemSibReg(.r11, .rdx, 8, 0, .r8);
            try a.xorRegReg(.rax, .rax);
            try a.ret();

            a.bind(check_append);
            try a.cmpRegReg(.rdx, .r10);
            try a.jcc(.ne, demote_and_set);
            try a.movRegMem32(.r11, .rsi, trt.hdr_arr_cap);
            try a.cmpRegReg(.rdx, .r11);
            try a.jcc(.b, do_append);

            // Grow unboxed cap * 8
            try a.push(.rbx);
            try a.push(.r13);
            try a.push(.r14);
            try a.push(.r15);
            try a.push(.rdx); // k
            try a.push(.r8); // vbits
            try a.subRegImm32(.rsp, 8);
            try a.movRegReg(.r13, .rdi); // arena
            try a.movRegReg(.r14, .rsi); // hdr
            try a.movRegReg(.r15, .r11); // old_cap
            try a.movRegImm32(.rbx, 16);
            try alloc.testRegReg(a, .r15, .r15);
            try a.jcc(.e, grow_have_cap);
            try a.movRegReg(.rbx, .r15);
            try a.addRegReg(.rbx, .rbx);
            a.bind(grow_have_cap);
            try a.cmpRegImm32(.rbx, 0x1000_0000);
            try a.jcc(.a, grow_oom);

            // Deterministic RSS-bounded growth: for new_cap >= 4096 (>= 32 KiB, below the 64 KiB
            // monotonic arena bump chunk), allocate via direct anonymous mmap (`rt_uarr_alloc_thp`,
            // MADV_HUGEPAGE only at >= 2 MiB) so every superseded buffer is immediately `munmap`ped!
            const grow_use_arena = try a.label();
            const grow_alloc_done = try a.label();
            const grow_skip_thp_flag = try a.label();
            try a.cmpRegImm32(.rbx, 4096);
            try a.jcc(.b, grow_use_arena);
            try a.movRegReg(.rdi, .r13);
            try a.movRegReg(.rsi, .rbx);
            try rt.call(a, self.rt_uarr_alloc_thp);
            try a.jmp(grow_alloc_done);
            a.bind(grow_use_arena);
            try a.movRegReg(.rdi, .r13);
            try a.movRegReg(.rsi, .rbx);
            try a.shlRegImm8(.rsi, 3);
            try rt.call(a, al.alloc_zero);
            a.bind(grow_alloc_done);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.e, grow_oom);

            try alloc.testRegReg(a, .r15, .r15);
            try a.jcc(.e, grow_no_copy);
            // Copy 1-based elements [1..arr_live] (NEVER dereference old_buf[0] — mmap maps start at buf+8!)
            try alloc.leaRegMem(a, .rdi, .rax, 8);
            try a.movRegMem(.rsi, .r14, trt.hdr_arr_buf);
            try a.addRegImm32(.rsi, 8);
            try a.movRegMem32(.rcx, .r14, trt.hdr_arr_live);
            try a.push(.rax);
            try a.subRegImm32(.rsp, 8);
            try repMovsq(a);
            try a.movRegReg(.rdi, .r13);
            try a.movRegReg(.rsi, .r14);
            try rt.call(a, self.rt_uarr_free_buf);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.rax); // new_buf
            a.bind(grow_no_copy);
            try a.movMemReg(.r14, trt.hdr_arr_buf, .rax);
            try a.movMemReg32(.r14, trt.hdr_arr_cap, .rbx);
            // Set flag_uarr_thp AFTER rt_uarr_free_buf (which clears the old buffer's flag) iff new_cap >= 4096
            try a.cmpRegImm32(.rbx, 4096);
            try a.jcc(.b, grow_skip_thp_flag);
            try a.movzxRegMem16(.rcx, .r14, trt.hdr_flags);
            try a.orRegImm32(.rcx, flag_uarr_thp);
            try a.storeMemReg(.r14, 2, trt.hdr_flags, .rcx);
            a.bind(grow_skip_thp_flag);
            try a.movRegReg(.rsi, .r14);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.r8);
            try a.pop(.rdx);
            try a.pop(.r15);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);

            a.bind(do_append);
            try a.movRegMem(.r11, .rsi, trt.hdr_arr_buf);
            try a.storeMemSibReg(.r11, .rdx, 8, 0, .r8);
            try a.movMemReg32(.rsi, trt.hdr_arr_live, .rdx);
            try alloc.leaRegMem(a, .rax, .rdx, 1);
            try a.movMemReg32(.rsi, trt.hdr_ext_size, .rax);
            try a.xorRegReg(.rax, .rax);
            try a.ret();

            a.bind(grow_oom);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.r8);
            try a.pop(.rdx);
            try a.pop(.r15);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);
            try a.movRegImm32(.rax, trt.status_oom);
            try a.ret();

            a.bind(demote_and_set);
            try a.push(.rdi);
            try a.push(.rsi);
            try a.push(.rdx);
            try a.push(.rcx);
            try a.push(.r8);
            try a.push(.r9);
            try a.subRegImm32(.rsp, 8);
            try rt.call(a, self.rt_uarr_demote);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.r9);
            try a.pop(.r8);
            try a.pop(.rcx);
            try a.pop(.rdx);
            try a.pop(.rsi);
            try a.pop(.rdi);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.ne, ret_oom);
            try a.jmp(t.table_set);
            a.bind(ret_oom);
            try a.ret();
        }

        // 12. rt_uarr_clear_reuse: rdi = arena, rsi = hdr
        {
            const done = try a.label();
            a.bind(self.rt_uarr_clear_reuse);
            try alloc.testRegReg(a, .rsi, .rsi);
            try a.jcc(.e, done);
            try a.movzxRegMem16(.rax, .rsi, trt.hdr_flags);
            try a.testRegImm32(.rax, flag_unboxed_mask);
            try a.jcc(.e, t.table_clear_reuse);
            try a.xorRegReg(.rax, .rax);
            try a.movMemReg32(.rsi, trt.hdr_arr_live, .rax);
            try a.movMemReg32(.rsi, trt.hdr_ext_hashed, .rax);
            try a.movRegImm32(.rax, 1);
            try a.movMemReg32(.rsi, trt.hdr_ext_size, .rax);
            try a.movRegImm32(.rax, 4);
            try a.movMemReg32(.rsi, trt.hdr_ext_thresh, .rax);
            a.bind(done);
            try a.ret();
        }

        // 13. rt_uarr_drop: rdi = arena, rsi = hdr
        {
            const done = try a.label();
            const no_buf = try a.label();
            a.bind(self.rt_uarr_drop);
            try alloc.testRegReg(a, .rsi, .rsi);
            try a.jcc(.e, done);
            try a.movzxRegMem16(.rax, .rsi, trt.hdr_flags);
            try a.testRegImm32(.rax, flag_unboxed_mask);
            try a.jcc(.e, t.table_drop);
            try a.push(.r13);
            try a.push(.r14);
            try a.subRegImm32(.rsp, 8);
            try a.movRegReg(.r13, .rdi);
            try a.movRegReg(.r14, .rsi);
            try a.movRegReg(.rdi, .r13);
            try a.movRegReg(.rsi, .r14);
            try rt.call(a, self.rt_uarr_free_buf);
            a.bind(no_buf);
            try a.movRegReg(.rdi, .r13);
            try a.movRegReg(.rsi, .r14);
            try a.movRegImm32(.rdx, trt.hdr_size);
            try rt.call(a, al.free_buf);
            try a.addRegImm32(.rsp, 8);
            try a.pop(.r14);
            try a.pop(.r13);
            a.bind(done);
            try a.ret();
        }

        // 14. rt_uarr_alloc_thp: rdi = arena, rsi = n_elems (natural size >= 2 MiB) -> rax = raw - 8 (or 0 on OOM)
        // Allocates exact `align4096(n_elems * 8)` bytes via anonymous mmap + MADV_HUGEPAGE (zero header bloat,
        // exact 2 MiB alignment when n_elems is a 2 MiB multiple!) and tracks a 32B ThpNode in `[r12 + thp_list_off]`.
        {
            const thp_node_oom = try a.label();
            const thp_oom = try a.label();
            a.bind(self.rt_uarr_alloc_thp);
            try a.push(.rbx);
            try a.push(.r13);
            try a.push(.r14);
            try a.movRegReg(.r13, .rdi); // arena
            try a.movRegReg(.rbx, .rsi); // n_elems
            try a.shlRegImm8(.rbx, 3);
            try a.addRegImm32(.rbx, 4095);
            try a.andRegImm32(.rbx, -4096); // map_len
            // mmap(NULL, map_len, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0)
            try a.xorRegReg(.rdi, .rdi);
            try a.movRegReg(.rsi, .rbx);
            try a.movRegImm32(.rdx, 3);
            try a.movRegImm32(.r10, 0x22);
            try a.movRegImm32Sx(.r8, -1);
            try a.xorRegReg(.r9, .r9);
            try linuxSyscall(a, 9);
            try a.cmpRegImm32(.rax, -4095);
            try a.jcc(.ae, thp_oom);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.e, thp_oom);
            try a.movRegReg(.r14, .rax); // raw
            // Best-effort madvise(raw, map_len, MADV_HUGEPAGE=14) ONLY when map_len >= 2 MiB
            // (Phase 2A proven rule: avoids 2.7x-3.6x THP RSS bloat on sub-2MiB allocations!)
            const skip_madv_thp = try a.label();
            try a.cmpRegImm32(.rbx, 2 * 1024 * 1024);
            try a.jcc(.b, skip_madv_thp);
            try a.movRegReg(.rdi, .r14);
            try a.movRegReg(.rsi, .rbx);
            try a.movRegImm32(.rdx, 14);
            try linuxSyscall(a, 28);
            a.bind(skip_madv_thp);
            // Allocate 32B ThpNode from arena (zero extra syscalls)
            try a.movRegReg(.rdi, .r13);
            try a.movRegImm32(.rsi, 32);
            try a.xorRegReg(.rdx, .rdx);
            try rt.call(a, al.alloc_zero);
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.e, thp_node_oom);
            // Link node: [+0]=next, [+8]=base, [+16]=len
            try a.movRegMem(.rdx, .r12, thp_list_off);
            try a.movMemReg(.rax, 0, .rdx);
            try a.movMemReg(.rax, 8, .r14);
            try a.movMemReg(.rax, 16, .rbx);
            try a.movMemReg(.r12, thp_list_off, .rax);
            // Return raw - 8 so 1-based buf[1] lands on exact 2 MiB-aligned raw + 0
            try alloc.leaRegMem(a, .rax, .r14, -8);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);
            try a.ret();

            a.bind(thp_node_oom);
            try a.movRegReg(.rdi, .r14);
            try a.movRegReg(.rsi, .rbx);
            try linuxSyscall(a, 11); // munmap
            a.bind(thp_oom);
            try a.xorRegReg(.rax, .rax);
            try a.pop(.r14);
            try a.pop(.r13);
            try a.pop(.rbx);
            try a.ret();
        }

        // 15. rt_uarr_free_buf: rdi = arena, rsi = hdr -> frees hdr.arr_buf (THP or arena) & clears flag_uarr_thp
        {
            const done = try a.label();
            const is_u = try a.label();
            const do_free = try a.label();
            const thp_free = try a.label();
            const walk = try a.label();
            const found = try a.label();
            a.bind(self.rt_uarr_free_buf);
            try a.movRegMem(.r8, .rsi, trt.hdr_arr_buf);
            try alloc.testRegReg(a, .r8, .r8);
            try a.jcc(.e, done);
            try a.movzxRegMem16(.rax, .rsi, trt.hdr_flags);
            try a.testRegImm32(.rax, flag_uarr_thp);
            try a.jcc(.ne, thp_free);
            try a.movRegMem32(.rdx, .rsi, trt.hdr_arr_cap);
            try a.testRegImm32(.rax, flag_unboxed_mask);
            try a.jcc(.ne, is_u);
            try a.imulRegRegImm32(.rdx, .rdx, 9);
            try a.jmp(do_free);
            a.bind(is_u);
            try a.shlRegImm8(.rdx, 3);
            a.bind(do_free);
            try a.movRegReg(.rsi, .r8);
            try a.jmp(al.free_buf);

            a.bind(thp_free);
            try a.andRegImm32(.rax, ~@as(i32, flag_uarr_thp));
            try a.storeMemReg(.rsi, 2, trt.hdr_flags, .rax);
            try alloc.leaRegMem(a, .r8, .r8, 8); // raw = arr_buf + 8
            try alloc.leaRegMem(a, .rcx, .r12, thp_list_off);
            a.bind(walk);
            try a.movRegMem(.rdx, .rcx, 0);
            try alloc.testRegReg(a, .rdx, .rdx);
            try a.jcc(.e, done);
            try a.cmpRegMem(.r8, .rdx, 8);
            try a.jcc(.e, found);
            try a.movRegReg(.rcx, .rdx);
            try a.jmp(walk);
            a.bind(found);
            try a.movRegMem(.r9, .rdx, 0);
            try a.movMemReg(.rcx, 0, .r9);
            try a.push(.rdi); // arena
            try a.push(.rdx); // node
            try a.subRegImm32(.rsp, 8);
            try a.movRegMem(.rdi, .rdx, 8);
            try a.movRegMem(.rsi, .rdx, 16);
            try linuxSyscall(a, 11); // munmap
            try a.addRegImm32(.rsp, 8);
            try a.pop(.rsi); // node
            try a.pop(.rdi); // arena
            try a.movRegImm32(.rdx, 32);
            try a.jmp(al.free_buf);
            a.bind(done);
            try a.ret();
        }

        // 16. rt_thp_destroy: unmaps every remaining THP buffer in `[r12 + thp_list_off]` (idempotent).
        {
            const done = try a.label();
            const loop = try a.label();
            a.bind(self.rt_thp_destroy);
            try a.movRegMem(.rcx, .r12, thp_list_off);
            try alloc.testRegReg(a, .rcx, .rcx);
            try a.jcc(.e, done);
            try a.xorRegReg(.rax, .rax);
            try a.movMemReg(.r12, thp_list_off, .rax);
            try a.push(.rbx);
            try a.movRegReg(.rbx, .rcx);
            a.bind(loop);
            try a.movRegMem(.rdi, .rbx, 8);
            try a.movRegMem(.rsi, .rbx, 16);
            try a.movRegMem(.rbx, .rbx, 0);
            try linuxSyscall(a, 11); // munmap
            try alloc.testRegReg(a, .rbx, .rbx);
            try a.jcc(.ne, loop);
            try a.pop(.rbx);
            a.bind(done);
            try a.ret();
        }

        // 17. rt_sync_hoisted_arr: rdi = hdr, rsi = &hoisted_slot (+0=buf, +8=len_or_cap, +16=hdr, +24=mode)
        // Refreshes a hoisted unboxed (mode=1/2) OR non-owning boxed9 (mode=3) array slot after a cold
        // slow_set (grow/append/demote) so subsequent iterations stay on the inline fast path (100% sound
        // even under f(a, a) runtime aliasing!).
        {
            const set_zero = try a.label();
            const is_boxed = try a.label();
            a.bind(self.rt_sync_hoisted_arr);
            try alloc.testRegReg(a, .rdi, .rdi);
            try a.jcc(.e, set_zero);
            try a.movzxRegMem16(.rax, .rdi, trt.hdr_flags);
            try a.testRegImm32(.rax, flag_unboxed_mask);
            try a.jcc(.e, is_boxed);
            try a.movRegMem(.rcx, .rdi, trt.hdr_arr_buf);
            try a.movMemReg(.rsi, 0, .rcx);
            try a.movRegMem32(.rdx, .rdi, trt.hdr_ext_size);
            try a.subRegImm32(.rdx, 1);
            try a.movMemReg(.rsi, 8, .rdx);
            try a.movMemReg(.rsi, 16, .rdi);
            try a.shrRegImm8(.rax, 4);
            try a.andRegImm32(.rax, 3);
            try a.movMemReg(.rsi, 24, .rax);
            try a.ret();
            a.bind(is_boxed);
            try a.testRegImm32(.rax, trt.flag_owns_children);
            try a.jcc(.ne, set_zero);
            try a.movRegMem(.rcx, .rdi, trt.hdr_arr_buf);
            try a.movMemReg(.rsi, 0, .rcx);
            try a.movRegMem32(.rdx, .rdi, trt.hdr_arr_cap);
            try a.movMemReg(.rsi, 8, .rdx);
            try a.movMemReg(.rsi, 16, .rdi);
            try a.movMemImm32(.rsi, 24, 3);
            try a.ret();
            a.bind(set_zero);
            try a.movMemImm32(.rsi, 24, 0);
            try a.ret();
        }
    }
};

/// Emit inline compile-time constant signed floor-div/mod (`rax = lhs`, `k != 0`).
/// Result in `rax` (`q` if `!is_mod`, `rem` if `is_mod`). Clobbers `rcx, rdx, r8, r9, r10`.
pub fn emitIntDivModConst(a: *A, is_mod: bool, k: i64) !void {
    if (k == 1) {
        if (is_mod) try a.xorRegReg(.rax, .rax);
        return;
    }
    if (k == -1) {
        if (is_mod) {
            try a.xorRegReg(.rax, .rax);
        } else {
            try a.negReg(.rax); // INT64_MIN wraps to INT64_MIN
        }
        return;
    }
    const r = computeRecipStatic(k);
    switch (r.kind) {
        0 => {
            // d = +2^sh (sh >= 1)
            if (is_mod) {
                const mask: i64 = (@as(i64, 1) << r.shift) - 1;
                if (mask <= std.math.maxInt(i32)) {
                    try a.andRegImm32(.rax, @intCast(mask));
                } else {
                    try a.movRegImm64(.rcx, @bitCast(mask));
                    try a.andRegReg(.rax, .rcx);
                }
            } else {
                try a.sarRegImm8(.rax, r.shift);
            }
        },
        1 => {
            // d = -2^sh (sh >= 1): s = (x > 0) ? -1 : 0; y = -x; q = ((y ^ s) >> sh) ^ s
            try a.movRegReg(.r10, .rax); // save x for mod
            try a.xorRegReg(.r9, .r9);
            try a.movRegImm64(.rdx, @bitCast(@as(i64, -1)));
            try a.cmpRegImm32(.rax, 0);
            try avx2.cmov(a, .g, .r9, .rdx);
            try a.negReg(.rax);
            try a.xorRegReg(.rax, .r9);
            try a.shrRegImm8(.rax, r.shift);
            try a.xorRegReg(.rax, .r9);
            if (is_mod) {
                // rem = x - q * (-2^sh) = x + (q << sh)
                try a.shlRegImm8(.rax, r.shift);
                try a.addRegReg(.rax, .r10);
            }
        },
        2 => {
            // d > 0 non-pow2: s = x >> 63; q = (mulhi(x ^ s, magic) >> sh) ^ s
            try a.movRegReg(.r10, .rax); // save x
            try a.movRegReg(.r9, .rax);
            try a.sarRegImm8(.r9, 63);
            try a.xorRegReg(.rax, .r9);
            try a.movRegImm64(.rcx, @bitCast(r.magic));
            try avx2.mul64(a, .rcx); // rdx = mulhi
            try a.movRegReg(.rax, .rdx);
            try a.shrRegImm8(.rax, r.shift);
            try a.xorRegReg(.rax, .r9);
            if (is_mod) {
                if (k >= std.math.minInt(i32) and k <= std.math.maxInt(i32)) {
                    try a.imulRegRegImm32(.rax, .rax, @intCast(k));
                } else {
                    try a.movRegImm64(.rcx, @bitCast(k));
                    try a.imulRegReg(.rax, .rcx);
                }
                try a.subRegReg(.r10, .rax);
                try a.movRegReg(.rax, .r10);
            }
        },
        3 => {
            // d < 0 non-pow2: s = (x > 0) ? -1 : 0; y = -x; q = (mulhi(y ^ s, magic) >> sh) ^ s
            try a.movRegReg(.r10, .rax); // save x
            try a.xorRegReg(.r9, .r9);
            try a.movRegImm64(.rdx, @bitCast(@as(i64, -1)));
            try a.cmpRegImm32(.rax, 0);
            try avx2.cmov(a, .g, .r9, .rdx);
            try a.negReg(.rax);
            try a.xorRegReg(.rax, .r9);
            try a.movRegImm64(.rcx, @bitCast(r.magic));
            try avx2.mul64(a, .rcx);
            try a.movRegReg(.rax, .rdx);
            try a.shrRegImm8(.rax, r.shift);
            try a.xorRegReg(.rax, .r9);
            if (is_mod) {
                if (k >= std.math.minInt(i32) and k <= std.math.maxInt(i32)) {
                    try a.imulRegRegImm32(.rax, .rax, @intCast(k));
                } else {
                    try a.movRegImm64(.rcx, @bitCast(k));
                    try a.imulRegReg(.rax, .rcx);
                }
                try a.subRegReg(.r10, .rax);
                try a.movRegReg(.rax, .r10);
            }
        },
        else => unreachable,
    }
}
