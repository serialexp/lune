//! Stratum 6d: Unified Container Emitters (`new_table`, `get/set_field`, `get/set_index[2]`, `set_list`, `len`).
//!
//! Zero horizontal imports within Stratum 6 (imports only Strata 0..4 + `src/bc_names.zig`).
//! Implements:
//!   * G1 stack-first & loop-scratch container initialization (zero-syscall stack records &
//!     in-place buffer reuse across loop iterations).
//!   * G3 closed-shape `.record` fast paths (`u64` presence mask `bt`/`bts`/`btr` + `i32` field offsets).
//!   * Self-describing `.bool_1bit`/`.bool_2bit`/`.bool_1byte`/`.dense_i64`/`.dense_f64` fast paths with automatic fallback
//!     to `rtl.tbl_get`/`rtl.tbl_set` on growth, bounds, or in-place promotion to `.dynamic`.
//!   * Exact `bc_names.originOf` nil-index / bad-key diagnostics.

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

fn loadScaledIv(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    iv_r: u16,
    scale: u8,
    neg_iv: bool,
    avoid: ?Reg,
) !Reg {
    const cached_iv: ?Reg = if (!f.reg_captured[iv_r]) (if (a.findCachedGpr(iv_r)) |gi| blk_ci: {
        const pr = cache.physGpr(gi);
        break :blk_ci if (avoid != null and pr == avoid.?) null else pr;
    } else null) else null;
    if (neg_iv) {
        if (cached_iv) |ci| {
            try a.movRegReg(.rdx, ci);
        } else {
            try cache.loadRegVal(a, f, fl, iv_r, .rdx);
        }
        try a.negReg(.rdx);
        return .rdx;
    }
    if (scale <= 1) {
        if (cached_iv) |ci| return ci;
        try cache.loadRegVal(a, f, fl, iv_r, .rdx);
        return .rdx;
    }
    const src: Reg = cached_iv orelse blk_ld: {
        try cache.loadRegVal(a, f, fl, iv_r, .rdx);
        break :blk_ld .rdx;
    };
    switch (scale) {
        2 => try a.leaRegMemSib(.rdx, src, src, 1, 0),
        4 => {
            if (src != .rdx) try a.movRegReg(.rdx, src);
            try a.shlRegImm8(.rdx, 2);
        },
        8 => {
            if (src != .rdx) try a.movRegReg(.rdx, src);
            try a.shlRegImm8(.rdx, 3);
        },
        else => try a.imulRegRegImm32(.rdx, src, scale),
    }
    return .rdx;
}
const RtLabels = cache.RtLabels;
const Ctx = layout.Ctx;
const Tbl = layout.Tbl;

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

fn emitInlineDenseGetBody(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    ins: bc.Instr,
    dk: layout.TableKind,
    key_pure_int: bool,
    done: Label,
) !void {
    try cache.loadRegVal(a, f, fl, ins.b, .rdi);
    const slow = try a.preserveLabel();
    if (key_pure_int) {
        try cache.loadRegVal(a, f, fl, ins.c, .rdx);
    } else {
        try cache.loadRegTyped(a, f, fl, ins.c, pp.rhs_fact.singleTag(), .rdx, .rcx);
        const k_int_ok = try a.preserveLabel();
        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
        try a.jcc(.e, k_int_ok);
        if ((pp.rhs_fact.tags & proof.TAG_FLOAT) != 0) {
            try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
            try a.jcc(.ne, slow);
            try a.movqXmmReg(cache.xmm0, .rdx);
            try a.cvttsd2siRegReg(.rax, cache.xmm0);
            try a.cvtsi2sdRegReg(cache.xmm1, .rax);
            try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
            try a.jcc(.p, slow);
            try a.jcc(.ne, slow);
            try a.movRegReg(.rdx, .rax);
        } else {
            try a.jmp(slow);
        }
        try a.bindLabel(k_int_ok);
    }
    const ret_nil = try a.preserveLabel();
    const check_alt_f64: ?Label = if (dk == .dense_i64 and (pp.res_fact.tags & proof.TAG_FLOAT) != 0) try a.preserveLabel() else null;
    try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(dk));
    try a.jcc(.ne, check_alt_f64 orelse slow);
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.l, ret_nil);
    if (dk == .bool_1bit) {
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.g, ret_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.subRegImm32(.rdx, 1);
        try a.xorRegReg(.rax, .rax);
        try a.btMemReg(.rsi, 0, .rdx);
        try a.setcc(.b, .rax);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
        try a.jmp(done);
    } else if (dk == .bool_2bit) {
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.g, ret_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.subRegImm32(.rdx, 1);
        try a.movRegReg(.rcx, .rdx);
        try a.shrRegImm8(.rdx, 2);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 1, false, 0);
        try a.andRegImm32(.rcx, 3);
        try a.shlRegImm8(.rcx, 1);
        try a.shrRegCl(.rax);
        try a.andRegImm32(.rax, 3);
        const is_nil = try a.preserveLabel();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, is_nil);
        try a.subRegImm32(.rax, 1);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
        try a.jmp(done);
        try a.bindLabel(is_nil);
        try a.xorRegReg(.rdx, .rdx);
        try a.jmp(done);
    } else if (dk == .bool_1byte) {
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.g, ret_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 1, false, -1);
        const is_nil = try a.preserveLabel();
        try a.testRegReg(.rax, .rax);
        try a.jcc(.e, is_nil);
        try a.subRegImm32(.rax, 1);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
        try a.jmp(done);
        try a.bindLabel(is_nil);
        try a.xorRegReg(.rdx, .rdx);
        try a.jmp(done);
    } else if (dk == .boxed9) {
        try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
        try a.jcc(.g, ret_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.AUX_PTR);
        try a.loadRegMemSib(.rcx, .rsi, .rdx, 1, false, -1);
        const is_nil = try a.preserveLabel();
        try a.testRegReg(.rcx, .rcx);
        try a.jcc(.e, is_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
        try a.movRegReg(.rdx, .rcx);
        try a.jmp(done);
        try a.bindLabel(is_nil);
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        try a.jmp(done);
    } else {
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.g, ret_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
        const vtag: cfg.ValTag = if (dk == .dense_i64) .int else .float;
        try a.movRegImm32(.rdx, @backingInt(vtag));
        try a.jmp(done);
    }
    if (check_alt_f64) |alt_lbl| {
        try a.bindLabel(alt_lbl);
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.dense_f64));
        try a.jcc(.ne, slow);
        try a.cmpRegImm32(.rdx, 1);
        try a.jcc(.l, ret_nil);
        try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.g, ret_nil);
        try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
        try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
        try a.jmp(done);
    }
    try a.bindLabel(ret_nil);
    try a.xorRegReg(.rax, .rax);
    try a.xorRegReg(.rdx, .rdx);
    try a.jmp(done);
    try a.bindLabel(slow);
    if (key_pure_int) {
        try a.movRegImm32(.rsi, @backingInt(cfg.ValTag.table));
        try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
    } else {
        try cache.loadRegTyped(a, f, fl, ins.b, pp.lhs_fact.singleTag(), .rdi, .rsi);
        try cache.loadRegTyped(a, f, fl, ins.c, pp.rhs_fact.singleTag(), .rdx, .rcx);
    }
    try a.callLabelPreserveXmm8To11(rtl.tbl_get);
}

pub fn emit(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    lay: *const layout.LayoutResult,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    pc: u32,
    ins: bc.Instr,
) !bool {
    const line = cfg.Program.lineOf(f.proto, pc);

    switch (ins.op) {
        .new_table => {
            const sid = f.pc_site_id[pc] orelse {
                try a.movRegImm32(.rdi, @backingInt(layout.TableKind.dynamic));
                try a.xorRegReg(.rsi, .rsi);
                try a.xorRegReg(.rdx, .rdx);
                try a.callLabel(rtl.tbl_new);
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .table, .r11);
                return true;
            };
            const sl = &lay.sites[sid];
            const fc: u32 = if (sl.schema_id) |sc_id| @intCast(lay.schemas[sc_id].field_strs.len) else 0;
            const sc_id_u32: u32 = sl.schema_id orelse 0;

            if (sl.stack_off) |soff| {
                // G1 stack-first / loop-scratch / 2-slot ping-pong zero-alloc initialization!
                try a.leaRegMem(.rax, .rbp, soff);
                if (sl.stack_off_alt) |soff_alt| {
                    if (sl.ping_pong_carry_reg) |creg| {
                        const pp_keep0 = try a.label();
                        try cache.loadReg(a, f, fl, creg, .rcx, .rdx);
                        try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                        try a.jcc(.ne, pp_keep0);
                        try a.cmpRegReg(.rcx, .rax);
                        try a.jcc(.ne, pp_keep0);
                        try a.leaRegMem(.rax, .rbp, soff_alt);
                        try a.bindRawLabel(pp_keep0);
                    }
                }
                if (sl.owns_children) {
                    try a.push(.rax);
                    try a.movRegReg(.rdi, .rax);
                    try a.callLabel(rtl.tbl_drop_children);
                    try a.pop(.rax);
                }
                const track_border = sl.kind.is3StateIndexed() and sl.has_len_query;
                const wants_len = sl.has_len_query;
                const init_flags: u8 = (if (sl.owns_children) Tbl.FLAG_OWNS_CHILDREN else 0) |
                    (if (track_border) Tbl.FLAG_TRACK_BORDER else 0) |
                    (if (wants_len) Tbl.FLAG_WANTS_LEN else 0);
                if (sl.kind == .record) {
                    try a.movByteMemImm(.rax, Tbl.KIND, @backingInt(layout.TableKind.record));
                    try a.movByteMemImm(.rax, Tbl.FLAGS, init_flags);
                    try a.movWordMemImm(.rax, Tbl.FIELD_COUNT, @intCast(fc));
                    try a.movDwordMemImm(.rax, Tbl.SCHEMA_ID, sc_id_u32);
                    try a.movMemImm32(.rax, Tbl.LEN_OR_MASK, 0);
                    // Zero field tags for any schema field not unconditionally initialized in straight-line ctor.
                    // (Presence is tracked directly by `recFieldTagOff(fi) != 0` — zero `bts` RMW chains on writes!)
                    var fi_z: u32 = 0;
                    while (fi_z < fc) : (fi_z += 1) {
                        if (fi_z >= 64 or ((sl.ctor_field_mask >> @intCast(fi_z)) & 1) == 0) {
                            try a.movMemImm32(.rax, Tbl.recFieldTagOff(fi_z), 0);
                        }
                    }
                } else {
                    // B7 + G1: Reuse any existing backing buffer across loop iterations (flat RSS!).
                    // If a non-dynamic table was promoted in-place to `.dynamic` on an earlier
                    // iteration, preserve `.dynamic` and reset its slots/border/VM fields cleanly.
                    const ls_done = try a.label();
                    const ls_reset_dyn = try a.label();
                    try a.movRegMem(.r10, .rax, Tbl.LEN_OR_MASK); // save touched prefix before zeroing
                    try a.movByteMemImm(.rax, Tbl.FLAGS, init_flags);
                    try a.movMemImm32(.rax, Tbl.LEN_OR_MASK, 0);
                    try a.movzxRegMem8(.rcx, .rax, Tbl.KIND);
                    if (sl.kind != .boxed9) {
                        // If an earlier iteration flipped or demoted this slot to `.boxed9`, clear its 9B tags prefix!
                        const not_flipped_b9 = try a.label();
                        const fb9_no_clr = try a.label();
                        try a.cmpRegImm32(.rcx, @backingInt(layout.TableKind.boxed9));
                        try a.jcc(.ne, not_flipped_b9);
                        try a.movRegMem(.rdi, .rax, Tbl.AUX_PTR);
                        try a.testRegReg(.rdi, .rdi);
                        try a.jcc(.e, fb9_no_clr);
                        try a.testRegReg(.r10, .r10);
                        try a.jcc(.e, fb9_no_clr);
                        const fb9_le_cap = try a.label();
                        try a.cmpRegMem(.r10, .rax, Tbl.CAP);
                        try a.jcc(.be, fb9_le_cap);
                        try a.movRegMem(.r10, .rax, Tbl.CAP);
                        try a.bindRawLabel(fb9_le_cap);
                        try a.testRegReg(.r10, .r10);
                        try a.jcc(.e, fb9_no_clr);
                        try a.movRegReg(.rsi, .r10);
                        try a.push(.rax);
                        try a.callLabel(rtl.bool_zero_avx2);
                        try a.pop(.rax);
                        try a.bindRawLabel(fb9_no_clr);
                        // Keep `.boxed9` kind since buffer is 9B-formatted (and re-enable track_border if wants_len)
                        if (wants_len) {
                            try a.movByteMemImm(.rax, Tbl.FLAGS, init_flags | Tbl.FLAG_TRACK_BORDER);
                            try a.movDwordMemImm(.rax, Tbl.BORDER_SMALL, 0);
                            try a.movMemImm32(.rax, Tbl.VM_ASIZE, 0);
                            try a.movMemImm32(.rax, Tbl.VM_HASH_COUNT, 0);
                            try a.movMemImm32(.rax, Tbl.VM_REHASH_THRESH, 0);
                            try a.movMemImm32(.rax, Tbl.BOOL_SEEN_MASK, 0);
                            try a.push(.rax);
                            try a.leaRegMem(.rdi, .rax, Tbl.BORDER_BINS);
                            try a.movRegImm32(.rcx, 16);
                            try a.xorRegReg(.rax, .rax);
                            try a.repStosq();
                            try a.pop(.rax);
                        }
                        try a.jmp(ls_done);
                        try a.bindRawLabel(not_flipped_b9);
                    }
                    if (sl.kind != .dynamic) {
                        try a.cmpRegImm32(.rcx, @backingInt(layout.TableKind.dynamic));
                        try a.jcc(.e, ls_reset_dyn);
                        try a.movByteMemImm(.rax, Tbl.KIND, @backingInt(sl.kind));
                        // B7: `bool_1bit` needs 0 bytes cleared (`LEN_OR_MASK = 0` bounds all reads).
                        // 3-state `bool_2bit`/`bool_1byte`/`boxed9` AVX2-clear ONLY `[0..old_len]` touched prefix.
                        if (sl.kind.is3StateIndexed()) {
                            const no_db = try a.label();
                            try a.movRegMem(.rdi, .rax, if (sl.kind == .boxed9) Tbl.AUX_PTR else Tbl.DATA_PTR);
                            try a.testRegReg(.rdi, .rdi);
                            try a.jcc(.e, no_db);
                            try a.testRegReg(.r10, .r10);
                            try a.jcc(.e, no_db);
                            const len_le_cap = try a.label();
                            try a.cmpRegMem(.r10, .rax, Tbl.CAP);
                            try a.jcc(.be, len_le_cap);
                            try a.movRegMem(.r10, .rax, Tbl.CAP);
                            try a.bindRawLabel(len_le_cap);
                            try a.testRegReg(.r10, .r10);
                            try a.jcc(.e, no_db);
                            try a.movRegReg(.rsi, .r10);
                            if (sl.kind == .bool_2bit) {
                                try a.addRegImm32(.rsi, 3);
                                try a.shrRegImm8(.rsi, 2); // bytes = (old_len + 3) >> 2
                            }
                            try a.push(.rax);
                            try a.callLabel(rtl.bool_zero_avx2);
                            try a.pop(.rax);
                            try a.bindRawLabel(no_db);
                            if (track_border) {
                                try a.movDwordMemImm(.rax, Tbl.BORDER_SMALL, 0);
                                try a.movMemImm32(.rax, Tbl.VM_ASIZE, 0);
                                try a.movMemImm32(.rax, Tbl.VM_HASH_COUNT, 0);
                                try a.movMemImm32(.rax, Tbl.VM_REHASH_THRESH, 0);
                                try a.movMemImm32(.rax, Tbl.BOOL_SEEN_MASK, 0);
                                try a.push(.rax);
                                try a.leaRegMem(.rdi, .rax, Tbl.BORDER_BINS);
                                try a.movRegImm32(.rcx, 16);
                                try a.xorRegReg(.rax, .rax);
                                try a.repStosq();
                                try a.pop(.rax);
                            }
                        }
                        try a.jmp(ls_done);
                    } else {
                        try a.movByteMemImm(.rax, Tbl.KIND, @backingInt(layout.TableKind.dynamic));
                    }
                    try a.bindRawLabel(ls_reset_dyn);
                    // Zero border_small, border_bins[32], and exact VM shadow fields
                    try a.movDwordMemImm(.rax, Tbl.BORDER_SMALL, 0);
                    try a.movMemImm32(.rax, Tbl.VM_ASIZE, 0);
                    try a.movMemImm32(.rax, Tbl.VM_HASH_COUNT, 0);
                    try a.movMemImm32(.rax, Tbl.VM_REHASH_THRESH, 0);
                    try a.push(.rax);
                    try a.leaRegMem(.rdi, .rax, Tbl.BORDER_BINS);
                    try a.movRegImm32(.rcx, 16); // 16 qwords = 128 bytes
                    try a.xorRegReg(.rax, .rax);
                    try a.repStosq();
                    try a.pop(.rax);
                    // Clear existing slots buffer if allocated
                    const no_slots = try a.label();
                    try a.movRegMem(.rdi, .rax, Tbl.DATA_PTR);
                    try a.testRegReg(.rdi, .rdi);
                    try a.jcc(.e, no_slots);
                    try a.movRegMem(.rcx, .rax, Tbl.CAP);
                    try a.shlRegImm8(.rcx, 2); // 4 qwords per 32-byte slot
                    try a.push(.rax);
                    try a.xorRegReg(.rax, .rax);
                    try a.repStosq();
                    try a.pop(.rax);
                    try a.bindRawLabel(no_slots);
                    try a.bindRawLabel(ls_done);
                }
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .table, .r11);
            } else {
                try a.movRegImm32(.rdi, @backingInt(sl.kind));
                try a.movRegImm32(.rsi, fc);
                try a.movRegImm32(.rdx, sc_id_u32);
                try a.callLabel(rtl.tbl_new);
                const heap_flags: u8 = (if (sl.owns_children) Tbl.FLAG_OWNS_CHILDREN else 0) |
                    (if (sl.kind.is3StateIndexed() and sl.has_len_query) Tbl.FLAG_TRACK_BORDER else 0) |
                    (if (sl.has_len_query) Tbl.FLAG_WANTS_LEN else 0);
                if (heap_flags != 0) {
                    try a.movByteMemImm(.rax, Tbl.FLAGS, heap_flags);
                }
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .table, .r11);
                if (pc < fl.drop_slot_offs.len) {
                    if (fl.drop_slot_offs[pc]) |doff| {
                        const alt_opt = if (pc < fl.drop_slot_alt_offs.len) fl.drop_slot_alt_offs[pc] else null;
                        const creg_opt = if (pc < fl.drop_slot_carry_regs.len) fl.drop_slot_carry_regs[pc] else null;
                        if (alt_opt != null and creg_opt != null) {
                            const doff1 = alt_opt.?;
                            const creg = creg_opt.?;
                            const use_slot0 = try a.preserveLabel();
                            const have_old = try a.preserveLabel();
                            const d_skip = try a.preserveLabel();
                            try cache.loadRegVal(a, f, fl, ins.a, .r10);
                            try cache.loadReg(a, f, fl, creg, .rax, .rdx);
                            try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                            try a.jcc(.ne, use_slot0);
                            try a.cmpRegMem(.rax, .rbp, doff);
                            try a.jcc(.ne, use_slot0);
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
                            try a.movRegMem(.rdi, .rbp, doff);
                            try cache.loadRegVal(a, f, fl, ins.a, .rcx);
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
            return true;
        },

        .get_field => {
            const fname = cfg.Program.constString(f.proto, ins.c) orelse "";

            // Static builtin namespace shortcut (`math.floor`, `math.pi`, etc.)
            if (pp.lhs_fact.singleBuiltin()) |bid| {
                switch (bid) {
                    .ns_math => {
                        if (cfg.BuiltinId.fromMathField(fname)) |mf| {
                            try a.movRegImm32(.rax, @backingInt(mf));
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .builtin, .r11);
                            return true;
                        }
                        if (std.mem.eql(u8, fname, "pi")) {
                            try a.movRegImm64(.rax, @bitCast(@as(f64, std.math.pi)));
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
                            return true;
                        }
                        if (std.mem.eql(u8, fname, "huge")) {
                            try a.movRegImm64(.rax, 0x7ff0000000000000);
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
                            return true;
                        }
                        if (std.mem.eql(u8, fname, "maxinteger")) {
                            try a.movRegImm64(.rax, std.math.maxInt(i64));
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                            return true;
                        }
                        if (std.mem.eql(u8, fname, "mininteger")) {
                            try a.movRegImm64(.rax, std.math.minInt(i64));
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                            return true;
                        }
                        try a.xorRegReg(.rax, .rax);
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .nil, .r11);
                        return true;
                    },
                    else => {},
                }
            }

            // G3 fast inline `.record` field read (constant-folded for immutable single-const record fields,
            // and inline table-tag-guarded for `TAG_TABLE | TAG_NIL` receivers like `arr[i].x`!)
            if (pp.record_schema_id != null and pp.record_field_idx != null) {
                if (pp.lhs_fact.isPureTable()) {
                    if (pp.res_fact.isPureInt() and pp.res_fact.const_kind == .int) {
                        try a.movRegImm64(.rax, pp.res_fact.const_i64);
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                        return true;
                    }
                    if (pp.res_fact.isPureFloat() and pp.res_fact.const_kind == .float) {
                        try a.movRegImm64(.rax, @bitCast(pp.res_fact.const_f64));
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
                        return true;
                    }
                    if (rtl.findPromotedField(pp.lhs_fact.sites, pp.lhs_fact.isPureTable(), pp.lhs_fact.sites_overflow, pp.record_schema_id, pp.record_field_idx)) |pf| {
                        if (pf.is_xmm) {
                            try cache.storeRegF64(a, f, fl, ins.a, cache.physXmm(pf.phys_idx), .r11);
                        } else {
                            try a.movRegReg(.rax, cache.physGpr(pf.phys_idx));
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, pf.val_tag, .r11);
                        }
                        return true;
                    }
                    if (pp.hoisted_field_slot) |hf_slot| {
                        if (pp.res_fact.isPureFloat()) {
                            try a.movsdRegMem(.rax, .rbp, fl.hoistedFieldValOff(hf_slot));
                            try cache.storeRegF64(a, f, fl, ins.a, .rax, .r11);
                            return true;
                        }
                        try a.movRegMem(.rax, .rbp, fl.hoistedFieldValOff(hf_slot));
                        if (pp.res_fact.isPureInt()) {
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                        } else if (false) {} else if (pp.res_fact.isPureBool()) {
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
                        } else if (pp.res_fact.isPureString()) {
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .string, .r11);
                        } else if (pp.res_fact.isPureTable()) {
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .table, .r11);
                        } else if (pp.res_fact.isPureClosure()) {
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .closure, .r11);
                        } else {
                            try a.movRegMem(.rdx, .rbp, fl.hoistedFieldTagOff(hf_slot));
                            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                        }
                        return true;
                    }
                }
                const fi = pp.record_field_idx.?;
                if (pp.lhs_fact.isPureTable()) {
                    try cache.loadRegVal(a, f, fl, ins.b, .rdi);
                } else {
                    try cache.loadReg(a, f, fl, ins.b, .rdi, .rsi);
                    const ok_rec = try a.preserveLabel();
                    try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.table));
                    try a.jcc(.e, ok_rec);
                    const fsuf = try formatOrigin(rtl.mem, f.proto, pc, ins.b, " value");
                    const flbl = try rtl.addDynTypeFaultStub(a, "attempt to index a ", fsuf, line, f.id);
                    try a.movRegReg(.rax, .rdi);
                    try a.movRegReg(.rdx, .rsi);
                    try a.jmp(flbl);
                    try a.bindLabel(ok_rec);
                }
                if (pp.res_fact.tags != 0 and (pp.res_fact.tags & proof.TAG_NIL) == 0) {
                    try a.movRegMem(.rax, .rdi, Tbl.recFieldPayloadOff(fi));
                    if (pp.res_fact.isPureInt()) {
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                    } else if (pp.res_fact.isPureFloat()) {
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
                    } else if (pp.res_fact.isPureBool()) {
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
                    } else if (pp.res_fact.isPureString()) {
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .string, .r11);
                    } else if (pp.res_fact.isPureTable()) {
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .table, .r11);
                    } else if (pp.res_fact.isPureClosure()) {
                        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .closure, .r11);
                    } else {
                        try a.movRegMem(.rdx, .rdi, Tbl.recFieldTagOff(fi));
                        try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                    }
                    return true;
                }
                try a.movRegMem(.rax, .rdi, Tbl.recFieldPayloadOff(fi));
                try a.movRegMem(.rdx, .rdi, Tbl.recFieldTagOff(fi));
                try a.testRegReg(.rdx, .rdx);
                try a.cmovccRegReg(.e, .rax, .rdx); // tag == 0 (nil) -> payload = 0
                try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                return true;
            }

            // General `tbl_get` with exact `bc_names.originOf` fault message
            const str_id = prog.string_map.get(fname) orelse 0;
            try cache.loadReg(a, f, fl, ins.b, .rdi, .rsi);
            try a.leaRip(.rdx, rtl.str_labels[str_id]);
            try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.string));
            try a.callLabelPreserveXmm8To11(rtl.tbl_get);
            const ok_lbl = try a.preserveLabel();
            try a.testRegReg(.r8, .r8);
            try a.jcc(.e, ok_lbl);
            // Exact origin fault (e.g. `attempt to index a nil value (local 'x')`)
            const fsuf = try formatOrigin(rtl.mem, f.proto, pc, ins.b, " value");
            const flbl = try rtl.addDynTypeFaultStub(a, "attempt to index a ", fsuf, line, f.id);
            try cache.loadReg(a, f, fl, ins.b, .rax, .rdx);
            try a.jmp(flbl);
            try a.bindLabel(ok_lbl);
            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
            return true;
        },

        .set_field => {
            const fname = cfg.Program.constString(f.proto, ins.b) orelse "";

            // G3 fast inline `.record` field write (`bts`/`btr presence_mask, fi`)!
            if (pp.record_schema_id != null and pp.record_field_idx != null) {
                if (pp.lhs_fact.isPureTable()) {
                    if (rtl.findPromotedField(pp.lhs_fact.sites, pp.lhs_fact.isPureTable(), pp.lhs_fact.sites_overflow, pp.record_schema_id, pp.record_field_idx)) |pf| {
                        if (pf.is_xmm) {
                            try cache.loadRegF64(a, f, fl, ins.c, cache.physXmm(pf.phys_idx), .r11);
                        } else {
                            try cache.loadRegVal(a, f, fl, ins.c, cache.physGpr(pf.phys_idx));
                        }
                        return true;
                    }
                }
                const fi = pp.record_field_idx.?;
                if (pp.lhs_fact.isPureTable()) {
                    try cache.loadRegVal(a, f, fl, ins.a, .rdi);
                } else {
                    try cache.loadReg(a, f, fl, ins.a, .rdi, .rsi);
                    const ok_rec = try a.preserveLabel();
                    try a.cmpRegImm32(.rsi, @backingInt(cfg.ValTag.table));
                    try a.jcc(.e, ok_rec);
                    const fsuf = try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value");
                    const flbl = try rtl.addDynTypeFaultStub(a, "attempt to index a ", fsuf, line, f.id);
                    try a.movRegReg(.rax, .rdi);
                    try a.movRegReg(.rdx, .rsi);
                    try a.jmp(flbl);
                    try a.bindLabel(ok_rec);
                }
                const static_tag: ?cfg.ValTag = if (pp.rhs_fact.isPureInt())
                    .int
                else if (pp.rhs_fact.isPureFloat())
                    .float
                else if (pp.rhs_fact.isPureBool())
                    .boolean
                else if (pp.rhs_fact.isPureString())
                    .string
                else if (pp.rhs_fact.isPureTable())
                    .table
                else if (pp.rhs_fact.isPureClosure())
                    .closure
                else
                    null;
                if (static_tag != null and !(lay.any_owns_children and pp.record_owns_children)) {
                    try cache.loadRegVal(a, f, fl, ins.c, .rax);
                    try a.movMemReg(.rdi, Tbl.recFieldPayloadOff(fi), .rax);
                    try a.movMemImm32(.rdi, Tbl.recFieldTagOff(fi), @backingInt(static_tag.?));
                    return true;
                }
                try cache.loadRegTyped(a, f, fl, ins.c, pp.rhs_fact.singleTag(), .rax, .rdx);
                if (lay.any_owns_children and pp.record_owns_children) {
                    const rf_no_drop = try a.preserveLabel();
                    try a.movzxRegMem8(.rcx, .rdi, Tbl.FLAGS);
                    try a.andRegImm32(.rcx, Tbl.FLAG_OWNS_CHILDREN);
                    try a.jcc(.e, rf_no_drop);
                    try a.cmpQwordMemImm8(.rdi, Tbl.recFieldTagOff(fi), @backingInt(cfg.ValTag.table));
                    try a.jcc(.ne, rf_no_drop);
                    try a.movRegMem(.rcx, .rdi, Tbl.recFieldPayloadOff(fi));
                    try a.testRegReg(.rcx, .rcx);
                    try a.jcc(.e, rf_no_drop);
                    const rf_do_drop = try a.preserveLabel();
                    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                    try a.jcc(.ne, rf_do_drop);
                    try a.cmpRegReg(.rcx, .rax);
                    try a.jcc(.e, rf_no_drop);
                    try a.bindLabel(rf_do_drop);
                    try a.push(.rdi);
                    try a.push(.rax);
                    try a.push(.rdx);
                    try a.movRegReg(.rdi, .rcx);
                    try a.callLabel(rtl.tbl_drop);
                    try a.pop(.rdx);
                    try a.pop(.rax);
                    try a.pop(.rdi);
                    try a.bindLabel(rf_no_drop);
                }
                try a.movMemReg(.rdi, Tbl.recFieldPayloadOff(fi), .rax);
                try a.movMemReg(.rdi, Tbl.recFieldTagOff(fi), .rdx);
                return true;
            }

            const str_id = prog.string_map.get(fname) orelse 0;
            try cache.loadReg(a, f, fl, ins.a, .rdi, .rsi);
            try a.leaRip(.rdx, rtl.str_labels[str_id]);
            try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.string));
            try cache.loadReg(a, f, fl, ins.c, .r8, .r9);
            try a.callLabel(rtl.tbl_set);
            const ok_lbl = try a.preserveLabel();
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, ok_lbl);
            const fsuf = try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value");
            const flbl = try rtl.addDynTypeFaultStub(a, "attempt to index a ", fsuf, line, f.id);
            try cache.loadReg(a, f, fl, ins.a, .rax, .rdx);
            try a.jmp(flbl);
            try a.bindLabel(ok_lbl);
            return true;
        },

        .get_index => {
            // Direct `arg[k]` shortcut (avoids pulling in `tbl_get` / SwissTable on simple CLI scripts!)
            if (pp.lhs_fact.singleBuiltin() == .ns_arg and pp.rhs_fact.isPureInt()) {
                try cache.loadRegVal(a, f, fl, ins.c, .rdi);
                try a.callLabelPreserveXmm8To11(rtl.arg_get);
                try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                return true;
            }
            // Branch-free preheader-guarded fast hoisted shifted read (`hoisted_fast_active`)!
            if (rtl.hoisted_fast_active) {
                if (pp.hoisted_slot) |hslot| {
                    if (!pp.hoisted_any_index and !pp.hoisted_is_write and pp.dense_kind != null and pp.rhs_fact.isPureInt()) {
                        const dk = pp.dense_kind.?;
                        const ptr_reg: Reg = if (rtl.hoisted_ptr_gpr[hslot]) |pg| cache.physGpr(pg) else blk: {
                            try a.movRegMem(.r10, .rbp, fl.hoistedPtrOff(hslot));
                            break :blk .r10;
                        };
                        const iv_r = pp.hoisted_iv_reg;
                        const idx_scale = pp.hoisted_idx_scale;
                        const off_i32: i32 = @as(i32, pp.hoisted_idx_off) - 1;
                        if (dk == .dense_f64) {
                            if (pp.hoisted_carried_read) {
                                if (rtl.hoisted_carried_phys[hslot]) |cphys| {
                                    try a.movapsRegReg(cache.xmm0, cache.physXmm(cphys));
                                    try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                                    return true;
                                }
                            }
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try cache.loadSibF64ToReg(a, f, fl, ins.a, ptr_reg, idx_r, off_i32 * 8);
                            return true;
                        }
                        if (dk == .dense_i64) {
                            if (pp.hoisted_carried_read) {
                                if (rtl.hoisted_carried_phys[hslot]) |cphys| {
                                    try cache.storeRegTagged(a, f, fl, ins.a, cache.physGpr(cphys), .int, .r11);
                                    return true;
                                }
                            }
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try cache.loadSibI64ToReg(a, f, fl, ins.a, ptr_reg, idx_r, off_i32 * 8);
                            return true;
                        }
                        if (dk == .bool_1bit) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            if (idx_r != .rdx) try a.movRegReg(.rdx, idx_r);
                            if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                            try a.xorRegReg(.rax, .rax);
                            try a.btMemReg(ptr_reg, 0, .rdx);
                            try a.setcc(.b, .rax);
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
                            return true;
                        }
                        if (dk == .bool_1byte) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try a.loadRegMemSib(.rax, ptr_reg, idx_r, 1, false, off_i32);
                            const is_nil = try a.preserveLabel();
                            const done = try a.preserveLabel();
                            try a.testRegReg(.rax, .rax);
                            try a.jcc(.e, is_nil);
                            try a.subRegImm32(.rax, 1);
                            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                            try a.jmp(done);
                            try a.bindLabel(is_nil);
                            try a.xorRegReg(.rdx, .rdx);
                            try a.bindLabel(done);
                            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                            return true;
                        }
                        if (dk == .bool_2bit) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            if (idx_r != .rdx) try a.movRegReg(.rdx, idx_r);
                            if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                            try a.movRegReg(.rcx, .rdx);
                            try a.shrRegImm8(.rdx, 2);
                            try a.loadRegMemSib(.rax, ptr_reg, .rdx, 1, false, 0);
                            try a.andRegImm32(.rcx, 3);
                            try a.shlRegImm8(.rcx, 1);
                            try a.shrRegCl(.rax);
                            try a.andRegImm32(.rax, 3);
                            const is_nil = try a.preserveLabel();
                            const done = try a.preserveLabel();
                            try a.testRegReg(.rax, .rax);
                            try a.jcc(.e, is_nil);
                            try a.subRegImm32(.rax, 1);
                            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                            try a.jmp(done);
                            try a.bindLabel(is_nil);
                            try a.xorRegReg(.rdx, .rdx);
                            try a.bindLabel(done);
                            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                            return true;
                        }
                        if (dk == .boxed9) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try a.loadRegMemSib(.rax, ptr_reg, idx_r, 8, false, off_i32 * 8);
                            try a.movRegMem(.r11, .rbp, fl.hoistedAuxOff(hslot));
                            try a.loadRegMemSib(.rdx, .r11, idx_r, 1, false, off_i32);
                            try a.xorRegReg(.rcx, .rcx);
                            try a.testRegReg(.rdx, .rdx);
                            try a.cmovccRegReg(.e, .rax, .rcx);
                            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                            return true;
                        }
                    }
                }
            }
            // Ultra-fast 2-instruction path for statically proved in-bounds non-promotable `.dense_i64`/`.dense_f64`!
            if (pp.dense_inbounds and pp.dense_kind != null and pp.dense_kind.? != .boxed9 and pp.rhs_fact.isPureInt()) {
                const dk = pp.dense_kind.?;
                try cache.loadRegVal(a, f, fl, ins.b, .rdi);
                try cache.loadRegVal(a, f, fl, ins.c, .rdx);
                try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
                if (dk == .dense_f64) {
                    try a.movsdRegMemSib(cache.xmm0, .rsi, .rdx, -8);
                    try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                } else {
                    try a.loadRegMemSib(.rax, .rsi, .rdx, 8, false, -8);
                    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                }
                return true;
            }
            // Hoisted preheader-verified arbitrary-index `DATA_PTR` + `LEN`/`CAP` fast path (`a[idx]` or `cfg.arr[idx]`)!
            if (pp.hoisted_slot) |hslot| {
                if (pp.hoisted_any_index and !pp.hoisted_is_write and pp.hoisted_any_kind != null and pp.rhs_fact.isPureInt()) {
                    const dk = pp.hoisted_any_kind.?;
                    const ptr_reg: Reg = if (rtl.hoisted_fast_active and rtl.hoisted_ptr_gpr[hslot] != null)
                        cache.physGpr(rtl.hoisted_ptr_gpr[hslot].?)
                    else blk: {
                        try a.movRegMem(.r10, .rbp, fl.hoistedPtrOff(hslot));
                        break :blk .r10;
                    };
                    const ret_nil = try a.preserveLabel();
                    const done = try a.preserveLabel();
                    const slow: ?Label = if (rtl.hoisted_fast_active) null else try a.preserveLabel();
                    if (slow) |sl| {
                        try a.testRegReg(ptr_reg, ptr_reg);
                        try a.jcc(.e, sl);
                    }
                    try cache.loadRegVal(a, f, fl, ins.c, .rdx);
                    try a.subRegImm32(.rdx, 1);
                    try a.cmpRegMem(.rdx, .rbp, fl.hoistedAuxOff(hslot));
                    try a.jcc(.ae, ret_nil);
                    if (dk == .bool_1bit) {
                        try a.xorRegReg(.rax, .rax);
                        try a.btMemReg(ptr_reg, 0, .rdx);
                        try a.setcc(.b, .rax);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                        try a.jmp(done);
                    } else if (dk == .bool_2bit) {
                        try a.movRegReg(.rcx, .rdx);
                        try a.shrRegImm8(.rdx, 2);
                        try a.loadRegMemSib(.rax, ptr_reg, .rdx, 1, false, 0);
                        try a.andRegImm32(.rcx, 3);
                        try a.shlRegImm8(.rcx, 1);
                        try a.shrRegCl(.rax);
                        try a.andRegImm32(.rax, 3);
                        try a.testRegReg(.rax, .rax);
                        try a.jcc(.e, ret_nil);
                        try a.subRegImm32(.rax, 1);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                        try a.jmp(done);
                    } else if (dk == .bool_1byte) {
                        try a.loadRegMemSib(.rax, ptr_reg, .rdx, 1, false, 0);
                        try a.testRegReg(.rax, .rax);
                        try a.jcc(.e, ret_nil);
                        try a.subRegImm32(.rax, 1);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                        try a.jmp(done);
                    } else {
                        try a.loadRegMemSib(.rax, ptr_reg, .rdx, 8, false, 0);
                        const vtag: cfg.ValTag = if (dk == .dense_i64) .int else .float;
                        try a.movRegImm32(.rdx, @backingInt(vtag));
                        try a.jmp(done);
                    }
                    try a.bindLabel(ret_nil);
                    try a.xorRegReg(.rax, .rax);
                    try a.xorRegReg(.rdx, .rdx);
                    if (slow) |sl| {
                        try a.jmp(done);
                        try a.bindLabel(sl);
                        try cache.loadRegTyped(a, f, fl, ins.b, pp.lhs_fact.singleTag(), .rdi, .rsi);
                        try cache.loadRegTyped(a, f, fl, ins.c, pp.rhs_fact.singleTag(), .rdx, .rcx);
                        try a.callLabelPreserveXmm8To11(rtl.tbl_get);
                        if (!pp.lhs_fact.isPureTable()) {
                            const ok_lbl = try a.preserveLabel();
                            try a.testRegReg(.r8, .r8);
                            try a.jcc(.e, ok_lbl);
                            const fsuf = try formatOrigin(rtl.mem, f.proto, pc, ins.b, " value");
                            const flbl = try rtl.addDynTypeFaultStub(a, "attempt to index a ", fsuf, line, f.id);
                            try cache.loadRegTyped(a, f, fl, ins.b, pp.lhs_fact.singleTag(), .rax, .rdx);
                            try a.jmp(flbl);
                            try a.bindLabel(ok_lbl);
                        }
                    }
                    try a.bindLabel(done);
                    try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                    return true;
                }
                if (!pp.hoisted_any_index and !pp.hoisted_is_write and pp.dense_kind != null and pp.rhs_fact.isPureInt()) {
                    const dk = pp.dense_kind.?;
                    try a.movRegMem(.r10, .rbp, fl.hoistedPtrOff(hslot));
                    const slow = try a.preserveLabel();
                    const done = try a.preserveLabel();
                    const off_i32: i32 = @as(i32, pp.hoisted_idx_off) - 1;
                    try a.testRegReg(.r10, .r10);
                    try a.jcc(.e, slow);
                    const idx_r_nf = try loadScaledIv(a, f, fl, pp.hoisted_iv_reg, pp.hoisted_idx_scale, pp.hoisted_neg_iv, null);
                    if (idx_r_nf != .rdx) try a.movRegReg(.rdx, idx_r_nf);
                    if (dk == .bool_1bit) {
                        if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                        try a.xorRegReg(.rax, .rax);
                        try a.btMemReg(.r10, 0, .rdx);
                        try a.setcc(.b, .rax);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                        try a.jmp(done);
                    } else if (dk == .bool_2bit) {
                        if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                        try a.movRegReg(.rcx, .rdx);
                        try a.shrRegImm8(.rdx, 2);
                        try a.loadRegMemSib(.rax, .r10, .rdx, 1, false, 0);
                        try a.andRegImm32(.rcx, 3);
                        try a.shlRegImm8(.rcx, 1);
                        try a.shrRegCl(.rax);
                        try a.andRegImm32(.rax, 3);
                        const is_nil = try a.preserveLabel();
                        try a.testRegReg(.rax, .rax);
                        try a.jcc(.e, is_nil);
                        try a.subRegImm32(.rax, 1);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                        try a.jmp(done);
                        try a.bindLabel(is_nil);
                        try a.xorRegReg(.rdx, .rdx);
                        try a.jmp(done);
                    } else if (dk == .bool_1byte) {
                        try a.loadRegMemSib(.rax, .r10, .rdx, 1, false, off_i32);
                        const is_nil = try a.preserveLabel();
                        try a.testRegReg(.rax, .rax);
                        try a.jcc(.e, is_nil);
                        try a.subRegImm32(.rax, 1);
                        try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                        try a.jmp(done);
                        try a.bindLabel(is_nil);
                        try a.xorRegReg(.rdx, .rdx);
                        try a.jmp(done);
                    } else if (dk == .boxed9) {
                        try a.loadRegMemSib(.rax, .r10, .rdx, 8, false, off_i32 * 8);
                        try a.movRegMem(.r11, .rbp, fl.hoistedAuxOff(hslot));
                        try a.loadRegMemSib(.rdx, .r11, .rdx, 1, false, off_i32);
                        try a.xorRegReg(.rcx, .rcx);
                        try a.testRegReg(.rdx, .rdx);
                        try a.cmovccRegReg(.e, .rax, .rcx);
                        try a.jmp(done);
                    } else {
                        try a.loadRegMemSib(.rax, .r10, .rdx, 8, false, off_i32 * 8);
                        const vtag: cfg.ValTag = if (dk == .dense_i64) .int else .float;
                        try a.movRegImm32(.rdx, @backingInt(vtag));
                        try a.jmp(done);
                    }
                    try a.bindLabel(slow);
                    // Shifted preheader check failed (e.g. OOB nil read): run inline bounds-checked dense read (0 tbl_get call!).
                    try emitInlineDenseGetBody(a, f, fl, pp, rtl, ins, dk, true, done);
                    try a.bindLabel(done);
                    try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                    return true;
                }
            }
            // Fast inline path for proven `.bool_1bit`/`.bool_2bit`/`.bool_1byte`/`.dense_i64`/`.dense_f64`/`.boxed9` with numeric/nil index!
            if (pp.dense_kind != null and (pp.rhs_fact.tags & (proof.TAG_INT | proof.TAG_FLOAT)) != 0) {
                const dk = pp.dense_kind.?;
                const done = try a.preserveLabel();
                try emitInlineDenseGetBody(a, f, fl, pp, rtl, ins, dk, pp.rhs_fact.isPureInt(), done);
                try a.bindLabel(done);
                try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                return true;
            }

            // General `tbl_get`
            try cache.loadRegTyped(a, f, fl, ins.b, pp.lhs_fact.singleTag(), .rdi, .rsi);
            try cache.loadRegTyped(a, f, fl, ins.c, pp.rhs_fact.singleTag(), .rdx, .rcx);
            try a.callLabelPreserveXmm8To11(rtl.tbl_get);
            const ok_lbl = try a.preserveLabel();
            try a.testRegReg(.r8, .r8);
            try a.jcc(.e, ok_lbl);
            const fsuf = try formatOrigin(rtl.mem, f.proto, pc, ins.b, " value");
            const flbl = try rtl.addDynTypeFaultStub(a, "attempt to index a ", fsuf, line, f.id);
            try cache.loadRegTyped(a, f, fl, ins.b, pp.lhs_fact.singleTag(), .rax, .rdx);
            try a.jmp(flbl);
            try a.bindLabel(ok_lbl);
            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
            return true;
        },

        .set_index => {
            // Hoisted preheader-reserved `DATA_PTR` fast path for dense array writes!
            if (pp.hoisted_slot) |hslot| {
                const h_val_ok = if (pp.dense_kind) |hdk| switch (hdk) {
                    .dense_f64 => pp.val_fact.isPureFloat(),
                    .dense_i64 => pp.val_fact.isPureInt(),
                    .bool_1bit, .bool_2bit, .bool_1byte => pp.val_fact.isPureBool(),
                    .boxed9 => true,
                    else => false,
                } else false;
                if (pp.hoisted_is_write and pp.dense_kind != null and pp.rhs_fact.isPureInt() and h_val_ok) {
                    const dk = pp.dense_kind.?;
                    const iv_r = pp.hoisted_iv_reg;
                    const idx_scale = pp.hoisted_idx_scale;
                    const off_i32: i32 = @as(i32, pp.hoisted_idx_off) - 1;
                    if (rtl.hoisted_fast_active) {
                        const ptr_reg: Reg = if (rtl.hoisted_ptr_gpr[hslot]) |pg| cache.physGpr(pg) else blk: {
                            try a.movRegMem(.r10, .rbp, fl.hoistedPtrOff(hslot));
                            break :blk .r10;
                        };
                        if (dk == .dense_f64) {
                            const existing_x = cache.findRegXmm(a, f, fl, ins.c);
                            const src_x: Reg = existing_x orelse blk_sx: {
                                try cache.loadRegF64(a, f, fl, ins.c, cache.xmm0, .r11);
                                break :blk_sx cache.xmm0;
                            };
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try a.movsdMemSibReg(ptr_reg, idx_r, off_i32 * 8, src_x);
                            if (pp.hoisted_carried_write) {
                                if (rtl.hoisted_carried_phys[hslot]) |cphys| {
                                    if (cache.physXmm(cphys) != src_x) try a.movapsRegReg(cache.physXmm(cphys), src_x);
                                }
                            }
                            if (existing_x != null) a.consumeRead(ins.c);
                            return true;
                        }
                        if (dk == .dense_i64) {
                            const existing_v = cache.findRegGpr(a, f, fl, ins.c);
                            const val_r: Reg = if (existing_v) |vr| blk_vr: {
                                if (vr != .rdx and vr != .r10) break :blk_vr vr;
                                try cache.loadRegVal(a, f, fl, ins.c, .r8);
                                break :blk_vr .r8;
                            } else blk_vr: {
                                try cache.loadRegVal(a, f, fl, ins.c, .r8);
                                break :blk_vr .r8;
                            };
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, val_r);
                            try a.storeMemSibReg(ptr_reg, idx_r, 8, off_i32 * 8, val_r);
                            if (pp.hoisted_carried_write) {
                                if (rtl.hoisted_carried_phys[hslot]) |cphys| {
                                    if (cache.physGpr(cphys) != val_r) try a.movRegReg(cache.physGpr(cphys), val_r);
                                }
                            }
                            if (existing_v != null and val_r == existing_v.?) a.consumeRead(ins.c);
                            return true;
                        }
                        if (dk == .bool_1bit) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            if (idx_r != .rdx) try a.movRegReg(.rdx, idx_r);
                            if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                            if (pp.val_fact.const_kind == .boolean) {
                                if (pp.val_fact.const_i64 != 0) {
                                    try a.btsMemReg(ptr_reg, 0, .rdx);
                                } else {
                                    try a.btrMemReg(ptr_reg, 0, .rdx);
                                }
                            } else {
                                try cache.loadRegVal(a, f, fl, ins.c, .rax);
                                const hb_clr = try a.preserveLabel();
                                const hb_end = try a.preserveLabel();
                                try a.testRegReg(.rax, .rax);
                                try a.jcc(.e, hb_clr);
                                try a.btsMemReg(ptr_reg, 0, .rdx);
                                try a.jmp(hb_end);
                                try a.bindLabel(hb_clr);
                                try a.btrMemReg(ptr_reg, 0, .rdx);
                                try a.bindLabel(hb_end);
                            }
                            return true;
                        }
                        if (dk == .bool_1byte) {
                            if (pp.val_fact.const_kind == .boolean) {
                                try a.movRegImm32(.rax, if (pp.val_fact.const_i64 != 0) 2 else 1);
                            } else {
                                try cache.loadRegVal(a, f, fl, ins.c, .rax);
                                try a.addRegImm32(.rax, 1);
                            }
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, .rax);
                            try a.storeMemSibReg(ptr_reg, idx_r, 1, off_i32, .rax);
                            return true;
                        }
                        if (dk == .bool_2bit) {
                            if (pp.val_fact.const_kind == .boolean) {
                                try a.movRegImm32(.r8, if (pp.val_fact.const_i64 != 0) 2 else 1);
                            } else {
                                try cache.loadRegVal(a, f, fl, ins.c, .r8);
                                try a.addRegImm32(.r8, 1);
                            }
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, .r8);
                            if (idx_r != .rdx) try a.movRegReg(.rdx, idx_r);
                            if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                            try a.movRegReg(.rcx, .rdx);
                            try a.shrRegImm8(.rdx, 2);
                            try a.andRegImm32(.rcx, 3);
                            try a.shlRegImm8(.rcx, 1);
                            try a.loadRegMemSib(.rax, ptr_reg, .rdx, 1, false, 0);
                            try a.movRegImm32(.r11, 3);
                            try a.shlRegCl(.r11);
                            try a.notReg(.r11);
                            try a.andRegReg(.rax, .r11);
                            try a.shlRegCl(.r8);
                            try a.orRegReg(.rax, .r8);
                            try a.storeMemSibReg(ptr_reg, .rdx, 1, 0, .rax);
                            return true;
                        }
                        if (dk == .boxed9) {
                            try cache.loadRegTyped(a, f, fl, ins.c, pp.val_fact.singleTag(), .r8, .r9);
                            try a.movRegMem(.r11, .rbp, fl.hoistedAuxOff(hslot));
                            const idx_r: Reg = blk_b9: {
                                const r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, .r8);
                                if (r == .r9) {
                                    try a.movRegReg(.rdx, .r9);
                                    break :blk_b9 .rdx;
                                }
                                break :blk_b9 r;
                            };
                            try a.storeMemSibReg(ptr_reg, idx_r, 8, off_i32 * 8, .r8);
                            try a.storeMemSibReg(.r11, idx_r, 1, off_i32, .r9);
                            return true;
                        }
                    }

                    try a.movRegMem(.r10, .rbp, fl.hoistedPtrOff(hslot));
                    const slow = try a.preserveLabel();
                    const done = try a.preserveLabel();
                    try a.testRegReg(.r10, .r10);
                    try a.jcc(.e, slow);
                    const idx_r_ws = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                    if (dk == .dense_f64 and pp.val_fact.isPureFloat()) {
                        const existing_x = cache.findRegXmm(a, f, fl, ins.c);
                        const src_x: Reg = existing_x orelse blk_sx2: {
                            try cache.loadRegF64(a, f, fl, ins.c, cache.xmm0, .r11);
                            break :blk_sx2 cache.xmm0;
                        };
                        try a.movsdMemSibReg(.r10, idx_r_ws, off_i32 * 8, src_x);
                        if (existing_x != null) a.consumeRead(ins.c);
                    } else if (dk == .dense_i64) {
                        const existing_v = cache.findRegGpr(a, f, fl, ins.c);
                        const src_v: Reg = existing_v orelse blk_sv2: {
                            try cache.loadRegVal(a, f, fl, ins.c, .r8);
                            break :blk_sv2 .r8;
                        };
                        try a.storeMemSibReg(.r10, idx_r_ws, 8, off_i32 * 8, src_v);
                        if (existing_v != null) a.consumeRead(ins.c);
                    } else if (dk == .bool_1bit) {
                        if (idx_r_ws != .rdx) try a.movRegReg(.rdx, idx_r_ws);
                        if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                        if (pp.val_fact.const_kind == .boolean) {
                            if (pp.val_fact.const_i64 != 0) {
                                try a.btsMemReg(.r10, 0, .rdx);
                            } else {
                                try a.btrMemReg(.r10, 0, .rdx);
                            }
                        } else {
                            try cache.loadRegVal(a, f, fl, ins.c, .rax);
                            const hb_clr = try a.preserveLabel();
                            try a.testRegReg(.rax, .rax);
                            try a.jcc(.e, hb_clr);
                            try a.btsMemReg(.r10, 0, .rdx);
                            try a.jmp(done);
                            try a.bindLabel(hb_clr);
                            try a.btrMemReg(.r10, 0, .rdx);
                        }
                    } else if (dk == .bool_2bit) {
                        if (idx_r_ws != .rdx) try a.movRegReg(.rdx, idx_r_ws);
                        if (pp.val_fact.const_kind == .boolean) {
                            try a.movRegImm32(.r8, if (pp.val_fact.const_i64 != 0) 2 else 1);
                        } else {
                            try cache.loadRegVal(a, f, fl, ins.c, .r8);
                            try a.addRegImm32(.r8, 1);
                        }
                        if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                        try a.movRegReg(.rcx, .rdx);
                        try a.shrRegImm8(.rdx, 2);
                        try a.andRegImm32(.rcx, 3);
                        try a.shlRegImm8(.rcx, 1);
                        try a.loadRegMemSib(.rax, .r10, .rdx, 1, false, 0);
                        try a.movRegImm32(.r11, 3);
                        try a.shlRegCl(.r11);
                        try a.notReg(.r11);
                        try a.andRegReg(.rax, .r11);
                        try a.shlRegCl(.r8);
                        try a.orRegReg(.rax, .r8);
                        try a.storeMemSibReg(.r10, .rdx, 1, 0, .rax);
                    } else if (dk == .bool_1byte) {
                        if (idx_r_ws != .rdx) try a.movRegReg(.rdx, idx_r_ws);
                        if (pp.val_fact.const_kind == .boolean) {
                            try a.movRegImm32(.rax, if (pp.val_fact.const_i64 != 0) 2 else 1);
                        } else {
                            try cache.loadRegVal(a, f, fl, ins.c, .rax);
                            try a.addRegImm32(.rax, 1);
                        }
                        try a.storeMemSibReg(.r10, .rdx, 1, off_i32, .rax);
                    } else if (dk == .boxed9) {
                        if (idx_r_ws != .rdx) try a.movRegReg(.rdx, idx_r_ws);
                        try cache.loadRegTyped(a, f, fl, ins.c, pp.val_fact.singleTag(), .r8, .r9);
                        try a.movRegMem(.r11, .rbp, fl.hoistedAuxOff(hslot));
                        try a.storeMemSibReg(.r10, .rdx, 8, off_i32 * 8, .r8);
                        try a.storeMemSibReg(.r11, .rdx, 1, off_i32, .r9);
                    } else {
                        try cache.loadRegVal(a, f, fl, ins.c, .r8);
                        try a.storeMemSibReg(.r10, idx_r_ws, 8, off_i32 * 8, .r8);
                    }
                    try a.jmp(done);
                    try a.bindLabel(slow);
                    try cache.loadRegTyped(a, f, fl, ins.a, pp.lhs_fact.singleTag(), .rdi, .rsi);
                    try cache.loadRegTyped(a, f, fl, ins.b, pp.rhs_fact.singleTag(), .rdx, .rcx);
                    try cache.loadRegTyped(a, f, fl, ins.c, pp.val_fact.singleTag(), .r8, .r9);
                    try a.callLabel(rtl.tbl_set);
                    try a.bindLabel(done);
                    return true;
                }
            }
            // Fast inline path for proven `.bool_1bit`/`.bool_2bit`/`.bool_1byte`/`.dense_i64`/`.dense_f64`/`.boxed9` in-bounds write!
            if (pp.dense_kind != null and (pp.rhs_fact.tags & (proof.TAG_INT | proof.TAG_FLOAT)) != 0) {
                const dk = pp.dense_kind.?;
                const key_pure_int = pp.rhs_fact.isPureInt();
                const expected_tag: cfg.ValTag = if (dk.isBoolDense())
                    .boolean
                else if (dk == .dense_i64)
                    .int
                else
                    .float;
                const val_is_proven = switch (dk) {
                    .bool_1bit, .bool_2bit, .bool_1byte => pp.val_fact.isPureBool(),
                    .dense_i64 => pp.val_fact.isPureInt(),
                    .dense_f64 => pp.val_fact.isPureFloat(),
                    else => false,
                };
                const const_bool: ?u8 = if (dk.isBoolDense() and pp.val_fact.const_kind == .boolean)
                    (if (pp.val_fact.const_i64 != 0) @as(u8, 2) else @as(u8, 1))
                else
                    null;

                const slow = try a.preserveLabel();
                const done = try a.preserveLabel();
                try cache.loadRegVal(a, f, fl, ins.a, .rdi);
                if (key_pure_int) {
                    try cache.loadRegVal(a, f, fl, ins.b, .rdx);
                } else {
                    try cache.loadRegTyped(a, f, fl, ins.b, pp.rhs_fact.singleTag(), .rdx, .rcx);
                    const k_int_ok = try a.preserveLabel();
                    try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.int));
                    try a.jcc(.e, k_int_ok);
                    if ((pp.rhs_fact.tags & proof.TAG_FLOAT) != 0) {
                        try a.cmpRegImm32(.rcx, @backingInt(cfg.ValTag.float));
                        try a.jcc(.ne, slow);
                        try a.movqXmmReg(cache.xmm0, .rdx);
                        try a.cvttsd2siRegReg(.rax, cache.xmm0);
                        try a.cvtsi2sdRegReg(cache.xmm1, .rax);
                        try a.ucomisdRegReg(cache.xmm0, cache.xmm1);
                        try a.jcc(.p, slow);
                        try a.jcc(.ne, slow);
                        try a.movRegReg(.rdx, .rax);
                    } else {
                        try a.jmp(slow);
                    }
                    try a.bindLabel(k_int_ok);
                }
                const f64_fast_store = (dk == .dense_f64 and val_is_proven);
                if (const_bool == null and !f64_fast_store) {
                    if (val_is_proven) {
                        try cache.loadRegVal(a, f, fl, ins.c, .r8);
                    } else {
                        try cache.loadRegTyped(a, f, fl, ins.c, pp.val_fact.singleTag(), .r8, .r9);
                    }
                }
                try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(dk));
                try a.jcc(.ne, slow);
                try a.cmpRegImm32(.rdx, 1);
                try a.jcc(.l, slow);
                try a.cmpRegMem(.rdx, .rdi, Tbl.CAP);
                try a.jcc(.g, slow);
                if (dk == .bool_1bit) {
                    if (!val_is_proven) {
                        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
                        try a.jcc(.ne, slow);
                    }
                    try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
                    try a.incReg(.rax);
                    try a.cmpRegReg(.rdx, .rax);
                    try a.jcc(.g, slow);
                    try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
                    try a.leaRegMem(.rcx, .rdx, -1);
                    if (const_bool) |cb| {
                        if (cb == 2) {
                            try a.btsMemReg(.rsi, 0, .rcx);
                        } else {
                            try a.btrMemReg(.rsi, 0, .rcx);
                        }
                    } else {
                        const ib_clr = try a.preserveLabel();
                        const ib_len = try a.preserveLabel();
                        try a.testRegReg(.r8, .r8);
                        try a.jcc(.e, ib_clr);
                        try a.btsMemReg(.rsi, 0, .rcx);
                        try a.jmp(ib_len);
                        try a.bindLabel(ib_clr);
                        try a.btrMemReg(.rsi, 0, .rcx);
                        try a.bindLabel(ib_len);
                    }
                    try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
                    try a.jcc(.be, done);
                    try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
                    try a.jmp(done);
                } else if (dk == .bool_2bit) {
                    // B6: if border tracking is active on this table, route through `tbl_set`!
                    try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
                    try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
                    try a.jcc(.ne, slow);
                    if (!val_is_proven) {
                        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
                        try a.jcc(.ne, slow);
                    }
                    try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
                    if (const_bool) |cb| {
                        try a.movRegImm32(.r10, cb);
                    } else {
                        try a.leaRegMem(.r10, .r8, 1);
                    }
                    try a.leaRegMem(.r11, .rdx, -1);
                    try a.movRegReg(.rcx, .r11);
                    try a.shrRegImm8(.r11, 2);
                    try a.andRegImm32(.rcx, 3);
                    try a.shlRegImm8(.rcx, 1);
                    try a.loadRegMemSib(.rax, .rsi, .r11, 1, false, 0);
                    try a.movRegImm32(.r9, 3);
                    try a.shlRegCl(.r9);
                    try a.notReg(.r9);
                    try a.andRegReg(.rax, .r9);
                    try a.shlRegCl(.r10);
                    try a.orRegReg(.rax, .r10);
                    try a.storeMemSibReg(.rsi, .r11, 1, 0, .rax);
                    try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
                    try a.jcc(.be, done);
                    try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
                    try a.jmp(done);
                } else if (dk == .bool_1byte) {
                    // B6: if border tracking is active on this table, route through `tbl_set`!
                    try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
                    try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER);
                    try a.jcc(.ne, slow);
                    if (!val_is_proven) {
                        try a.cmpRegImm32(.r9, @backingInt(cfg.ValTag.boolean));
                        try a.jcc(.ne, slow);
                    }
                    try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
                    if (const_bool) |cb| {
                        try a.movRegImm32(.rax, cb);
                    } else {
                        try a.leaRegMem(.rax, .r8, 1);
                    }
                    try a.storeMemSibReg(.rsi, .rdx, 1, -1, .rax);
                    try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
                    try a.jcc(.be, done);
                    try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
                    try a.jmp(done);
                } else if (dk == .boxed9) {
                    try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
                    try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER | Tbl.FLAG_OWNS_CHILDREN);
                    try a.jcc(.ne, slow);
                    try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
                    try a.storeMemSibReg(.rsi, .rdx, 8, -8, .r8);
                    try a.movRegMem(.rsi, .rdi, Tbl.AUX_PTR);
                    try a.storeMemSibReg(.rsi, .rdx, 1, -1, .r9);
                    try a.testRegReg(.r9, .r9);
                    try a.jcc(.e, done);
                    try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
                    try a.jcc(.be, done);
                    try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
                    try a.jmp(done);
                } else {
                    if (!val_is_proven) {
                        try a.cmpRegImm32(.r9, @backingInt(expected_tag));
                        try a.jcc(.ne, slow);
                    }
                    try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
                    try a.incReg(.rax);
                    try a.cmpRegReg(.rdx, .rax);
                    try a.jcc(.g, slow);
                    try a.movRegMem(.rsi, .rdi, Tbl.DATA_PTR);
                    if (f64_fast_store) {
                        const existing_x = cache.findRegXmm(a, f, fl, ins.c);
                        const src_x: Reg = existing_x orelse blk_sx3: {
                            try cache.loadRegF64(a, f, fl, ins.c, cache.xmm0, .r11);
                            break :blk_sx3 cache.xmm0;
                        };
                        try a.movsdMemSibReg(.rsi, .rdx, -8, src_x);
                        if (existing_x != null) a.consumeRead(ins.c);
                    } else {
                        try a.storeMemSibReg(.rsi, .rdx, 8, -8, .r8);
                    }
                    try a.cmpRegMem(.rdx, .rdi, Tbl.LEN_OR_MASK);
                    try a.jcc(.be, done);
                    try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rdx);
                    try a.jmp(done);
                }
                try a.bindLabel(slow);
                if (key_pure_int) {
                    if (const_bool != null) {
                        try cache.loadRegTyped(a, f, fl, ins.c, pp.val_fact.singleTag(), .r8, .r9);
                    } else if (f64_fast_store) {
                        try cache.loadRegVal(a, f, fl, ins.c, .r8);
                        try a.movRegImm32(.r9, @backingInt(expected_tag));
                    } else if (val_is_proven) {
                        try a.movRegImm32(.r9, @backingInt(expected_tag));
                    }
                    try a.movRegImm32(.rsi, @backingInt(cfg.ValTag.table));
                    try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
                    try a.callLabel(rtl.tbl_set);
                } else {
                    try cache.loadRegTyped(a, f, fl, ins.a, pp.lhs_fact.singleTag(), .rdi, .rsi);
                    try cache.loadRegTyped(a, f, fl, ins.b, pp.rhs_fact.singleTag(), .rdx, .rcx);
                    try cache.loadRegTyped(a, f, fl, ins.c, pp.val_fact.singleTag(), .r8, .r9);
                    try a.callLabel(rtl.tbl_set);
                    try a.testRegReg(.rax, .rax);
                    try a.jcc(.e, done);
                    const f_nil_k = try rtl.addFaultStub(a, "table index is nil", line, f.id);
                    const f_nan_k = try rtl.addFaultStub(a, "table index is NaN", line, f.id);
                    try a.cmpRegImm32(.rax, 2);
                    try a.jcc(.e, f_nil_k);
                    try a.cmpRegImm32(.rax, 3);
                    try a.jcc(.e, f_nan_k);
                }
                try a.bindLabel(done);
                return true;
            }

            try cache.loadRegTyped(a, f, fl, ins.a, pp.lhs_fact.singleTag(), .rdi, .rsi);
            try cache.loadRegTyped(a, f, fl, ins.b, pp.rhs_fact.singleTag(), .rdx, .rcx);
            try cache.loadRegTyped(a, f, fl, ins.c, pp.val_fact.singleTag(), .r8, .r9);
            try a.callLabel(rtl.tbl_set);
            const ok_lbl = try a.preserveLabel();
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, ok_lbl);
            const f_bad_t = try rtl.addDynTypeFaultStub(a, "attempt to index a ", try formatOrigin(rtl.mem, f.proto, pc, ins.a, " value"), line, f.id);
            const f_nil_k = try rtl.addFaultStub(a, "table index is nil", line, f.id);
            const f_nan_k = try rtl.addFaultStub(a, "table index is NaN", line, f.id);
            try a.cmpRegImm32(.rax, 2);
            try a.jcc(.e, f_nil_k);
            try a.cmpRegImm32(.rax, 3);
            try a.jcc(.e, f_nan_k);
            try cache.loadRegTyped(a, f, fl, ins.a, pp.lhs_fact.singleTag(), .rax, .rdx);
            try a.jmp(f_bad_t);
            try a.bindLabel(ok_lbl);
            return true;
        },

        .get_index2 => {
            // R[a] = R[b][R[c]][R[aux]]: branch-free preheader-guarded row-hoisted read when active!
            if (rtl.hoisted_fast_active) {
                if (pp.hoisted_slot) |hslot| {
                    if (!pp.hoisted_any_index and !pp.hoisted_is_write and pp.dense_kind != null and pp.rhs_fact.isPureInt()) {
                        const dk = pp.dense_kind.?;
                        const ptr_reg: Reg = if (rtl.hoisted_ptr_gpr[hslot]) |pg| cache.physGpr(pg) else blk: {
                            try a.movRegMem(.r10, .rbp, fl.hoistedPtrOff(hslot));
                            break :blk .r10;
                        };
                        const iv_r = pp.hoisted_iv_reg;
                        const idx_scale = pp.hoisted_idx_scale;
                        const off_i32: i32 = @as(i32, pp.hoisted_idx_off) - 1;
                        if (dk == .dense_f64) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try cache.loadSibF64ToReg(a, f, fl, ins.a, ptr_reg, idx_r, off_i32 * 8);
                            return true;
                        }
                        if (dk == .dense_i64) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try cache.loadSibI64ToReg(a, f, fl, ins.a, ptr_reg, idx_r, off_i32 * 8);
                            return true;
                        }
                        if (dk == .bool_1bit) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            if (idx_r != .rdx) try a.movRegReg(.rdx, idx_r);
                            if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                            try a.xorRegReg(.rax, .rax);
                            try a.btMemReg(ptr_reg, 0, .rdx);
                            try a.setcc(.b, .rax);
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
                            return true;
                        }
                        if (dk == .bool_1byte) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            try a.loadRegMemSib(.rax, ptr_reg, idx_r, 1, false, off_i32);
                            const is_nil = try a.preserveLabel();
                            const done = try a.preserveLabel();
                            try a.testRegReg(.rax, .rax);
                            try a.jcc(.e, is_nil);
                            try a.subRegImm32(.rax, 1);
                            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                            try a.jmp(done);
                            try a.bindLabel(is_nil);
                            try a.xorRegReg(.rdx, .rdx);
                            try a.bindLabel(done);
                            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                            return true;
                        }
                        if (dk == .bool_2bit) {
                            const idx_r = try loadScaledIv(a, f, fl, iv_r, idx_scale, pp.hoisted_neg_iv, null);
                            if (idx_r != .rdx) try a.movRegReg(.rdx, idx_r);
                            if (off_i32 != 0) try a.addRegImm32(.rdx, off_i32);
                            try a.movRegReg(.rcx, .rdx);
                            try a.shrRegImm8(.rdx, 2);
                            try a.loadRegMemSib(.rax, ptr_reg, .rdx, 1, false, 0);
                            try a.andRegImm32(.rcx, 3);
                            try a.shlRegImm8(.rcx, 1);
                            try a.shrRegCl(.rax);
                            try a.andRegImm32(.rax, 3);
                            const is_nil = try a.preserveLabel();
                            const done = try a.preserveLabel();
                            try a.testRegReg(.rax, .rax);
                            try a.jcc(.e, is_nil);
                            try a.subRegImm32(.rax, 1);
                            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
                            try a.jmp(done);
                            try a.bindLabel(is_nil);
                            try a.xorRegReg(.rdx, .rdx);
                            try a.bindLabel(done);
                            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                            return true;
                        }
                    }
                }
            }
            try cache.loadReg(a, f, fl, ins.b, .rdi, .rsi);
            try cache.loadReg(a, f, fl, ins.c, .rdx, .rcx);
            try a.callLabel(rtl.tbl_get);
            const ok1 = try a.preserveLabel();
            try a.testRegReg(.r8, .r8);
            try a.jcc(.e, ok1);
            const f1 = try rtl.addFaultStub(a, try formatOrigin(rtl.mem, f.proto, pc, ins.b, "attempt to index a nil value"), line, f.id);
            try a.jmp(f1);
            try a.bindLabel(ok1);
            // Step 2: mid = (rax, rdx)
            try a.movRegReg(.rdi, .rax);
            try a.movRegReg(.rsi, .rdx);
            try cache.loadReg(a, f, fl, @intCast(ins.aux), .rdx, .rcx);
            try a.callLabel(rtl.tbl_get);
            const ok2 = try a.preserveLabel();
            try a.testRegReg(.r8, .r8);
            try a.jcc(.e, ok2);
            const f2 = try rtl.addFaultStub(a, "attempt to index a nil value", line, f.id);
            try a.jmp(f2);
            try a.bindLabel(ok2);
            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
            return true;
        },

        .set_index2 => {
            // R[a][R[b]][R[c]] = R[aux]
            try cache.loadReg(a, f, fl, ins.a, .rdi, .rsi);
            try cache.loadReg(a, f, fl, ins.b, .rdx, .rcx);
            try a.callLabel(rtl.tbl_get);
            const ok1 = try a.preserveLabel();
            try a.testRegReg(.r8, .r8);
            try a.jcc(.e, ok1);
            const f1 = try rtl.addFaultStub(a, try formatOrigin(rtl.mem, f.proto, pc, ins.a, "attempt to index a nil value"), line, f.id);
            try a.jmp(f1);
            try a.bindLabel(ok1);
            try a.movRegReg(.rdi, .rax);
            try a.movRegReg(.rsi, .rdx);
            try cache.loadReg(a, f, fl, ins.c, .rdx, .rcx);
            try cache.loadReg(a, f, fl, @intCast(ins.aux), .r8, .r9);
            try a.callLabel(rtl.tbl_set);
            const ok2 = try a.preserveLabel();
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, ok2);
            const f_bad = try rtl.addFaultStub(a, "attempt to index a nil value", line, f.id);
            const f_nil = try rtl.addFaultStub(a, "table index is nil", line, f.id);
            const f_nan = try rtl.addFaultStub(a, "table index is NaN", line, f.id);
            try a.cmpRegImm32(.rax, 2);
            try a.jcc(.e, f_nil);
            try a.cmpRegImm32(.rax, 3);
            try a.jcc(.e, f_nan);
            try a.jmp(f_bad);
            try a.bindLabel(ok2);
            return true;
        },

        .set_list => {
            // R[c][aux + i] = R[a + i] for i in 0..b (or dynamic `all_results`!)
            const base_idx: i64 = @intCast(ins.aux);
            if (ins.b != bc.all_results) {
                var i: u16 = 0;
                while (i < ins.b) : (i += 1) {
                    try cache.loadReg(a, f, fl, ins.c, .rdi, .rsi);
                    try a.movRegImm64(.rdx, base_idx + @as(i64, i));
                    try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
                    try cache.loadReg(a, f, fl, ins.a + i, .r8, .r9);
                    try a.callLabel(rtl.tbl_set);
                }
            } else {
                // Dynamic multret: first copy any fixed prefix elements R[ins.a .. ALL_RES_BASE - 1]
                // at base_idx + 0..prefix-1, then append ALL_RES_PTR[0 .. ALL_RES_COUNT - 1] at
                // base_idx + prefix..base_idx + prefix + count - 1!
                try a.flushAll();
                // Sync any captured local registers in ins.a .. f.num_regs from their capture cells
                {
                    var cr: u16 = ins.a;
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
                try a.push(.rbx);
                try a.push(.r13);
                try a.push(.r14);
                try a.push(.r15);

                // r15 = prefix_count = max(0, [r12 + SCRATCH_0] - ins.a)
                try a.movRegMem(.r15, .r12, Ctx.SCRATCH_0);
                try a.movRegImm32(.rcx, ins.a);
                const sl_no_pfx = try a.label();
                const sl_pfx_done = try a.label();
                try a.cmpRegReg(.r15, .rcx);
                try a.jcc(.be, sl_no_pfx);
                try a.subRegReg(.r15, .rcx); // r15 = prefix_count
                try a.xorRegReg(.r14, .r14); // i = 0
                const sl_pfx_lp = try a.label();
                try a.bindRawLabel(sl_pfx_lp);
                try a.cmpRegReg(.r14, .r15);
                try a.jcc(.ae, sl_pfx_done);
                try cache.loadReg(a, f, fl, ins.c, .rdi, .rsi);
                try a.movRegImm64(.rdx, base_idx);
                try a.addRegReg(.rdx, .r14);
                try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
                const pfx_base_off = fl.regPayloadOff(ins.a);
                try a.movRegReg(.r10, .r14);
                try a.shlRegImm8(.r10, 4);
                try a.movRegReg(.r11, .rbp);
                try a.subRegReg(.r11, .r10);
                try a.movRegMem(.r8, .r11, pfx_base_off);
                try a.movRegMem(.r9, .r11, pfx_base_off + 8);
                try a.callLabel(rtl.tbl_set);
                try a.incReg(.r14);
                try a.jmp(sl_pfx_lp);
                try a.bindRawLabel(sl_no_pfx);
                try a.xorRegReg(.r15, .r15);
                try a.bindRawLabel(sl_pfx_done);

                // Append ALL_RES_PTR[0 .. ALL_RES_COUNT - 1] starting at base_idx + r15
                try a.movRegMem(.rbx, .r12, Ctx.ALL_RES_COUNT);
                try a.movRegMem(.r13, .r12, Ctx.ALL_RES_PTR);
                try a.xorRegReg(.r14, .r14); // i = 0
                const sl_lp = try a.label();
                const sl_dn = try a.label();
                try a.bindRawLabel(sl_lp);
                try a.cmpRegReg(.r14, .rbx);
                try a.jcc(.ae, sl_dn);
                try cache.loadReg(a, f, fl, ins.c, .rdi, .rsi);
                try a.movRegImm64(.rdx, base_idx);
                try a.addRegReg(.rdx, .r15);
                try a.addRegReg(.rdx, .r14);
                try a.movRegImm32(.rcx, @backingInt(cfg.ValTag.int));
                try a.movRegReg(.rax, .r14);
                try a.shlRegImm8(.rax, 4); // i * 16
                try a.addRegReg(.rax, .r13);
                try a.movRegMem(.r8, .rax, 0);
                try a.movRegMem(.r9, .rax, 8);
                try a.callLabel(rtl.tbl_set);
                try a.incReg(.r14);
                try a.jmp(sl_lp);
                try a.bindRawLabel(sl_dn);
                try a.pop(.r15);
                try a.pop(.r14);
                try a.pop(.r13);
                try a.pop(.rbx);
            }
            return true;
        },

        .len => {
            // Fast inline `#t` for proven hole-free dense kinds (guarded by 1-byte KIND check
            // because sparse integer writes can promote a dense array to `.dynamic` at runtime).
            if (pp.dense_kind != null and pp.dense_kind.?.isHoleFreeDense()) {
                try cache.loadRegVal(a, f, fl, ins.b, .rdi);
                const slow_len = try a.preserveLabel();
                const done_len = try a.preserveLabel();
                try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(pp.dense_kind.?));
                try a.jcc(.ne, slow_len);
                try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
                try a.jmp(done_len);
                try a.bindLabel(slow_len);
                try a.movRegImm32(.rsi, @backingInt(cfg.ValTag.table));
                try a.callLabel(rtl.tbl_len);
                try a.bindLabel(done_len);
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                return true;
            }
            try cache.loadReg(a, f, fl, ins.b, .rdi, .rsi);
            try a.callLabel(rtl.tbl_len);
            const ok_lbl = try a.preserveLabel();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, ok_lbl);
            const flbl = try rtl.addDynTypeFaultStub(a, "attempt to get length of a ", " value", line, f.id);
            try cache.loadReg(a, f, fl, ins.b, .rax, .rdx);
            try a.jmp(flbl);
            try a.bindLabel(ok_lbl);
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
            return true;
        },

        else => return false,
    }
}
