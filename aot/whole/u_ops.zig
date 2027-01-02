//! Stratum 6c: Scalar, Global, Arithmetic, Bitwise (G8), Unary, Comparison & String Emitters.
//!
//! Zero horizontal imports within Stratum 6 (imports only Strata 0..4).
//! Uses `u_cache.loadReg*` / `storeReg*` uniformly so captured local cells and hot-loop
//! pinned registers stay 100% coherent across every operation.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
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

fn emitLoadConstInto(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    proto: *const bc.Proto,
    rtl: *const RtLabels,
    kidx: u16,
    dst_val: Reg,
    dst_tag: Reg,
) !void {
    if (kidx >= proto.constants.len) {
        try a.xorRegReg(dst_val, dst_val);
        try a.xorRegReg(dst_tag, dst_tag);
        return;
    }
    const cv = proto.constants[kidx];
    switch (cv.tag) {
        .nil => {
            try a.xorRegReg(dst_val, dst_val);
            try a.xorRegReg(dst_tag, dst_tag);
        },
        .boolean => {
            try a.movRegImm32(dst_val, if (cv.payload.bits != 0) 1 else 0);
            try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.boolean));
        },
        .int => {
            try a.movRegImm64(dst_val, cv.payload.int);
            try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.int));
        },
        .float => {
            try a.movRegImm64(dst_val, @bitCast(cv.payload.float));
            try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.float));
        },
        .heap_ref => {
            if (cfg.Program.constString(proto, kidx)) |bytes| {
                const sid = prog.string_map.get(bytes) orelse 0;
                try a.leaRip(dst_val, rtl.str_labels[sid]);
                try a.movRegImm32(dst_tag, @backingInt(cfg.ValTag.string));
            } else {
                try a.xorRegReg(dst_val, dst_val);
                try a.xorRegReg(dst_tag, dst_tag);
            }
        },
        else => {
            try a.xorRegReg(dst_val, dst_val);
            try a.xorRegReg(dst_tag, dst_tag);
        },
    }
}

fn emitFaultStatic(
    a: *CheckedAsm,
    rtl: *RtLabels,
    msg: []const u8,
    line: u32,
    func_id: u32,
) !Label {
    return try rtl.addFaultStub(a, msg, line, func_id);
}

/// Emit G8 branchless `sar64(rax = a, rcx = b) -> rax`:
/// Handles b >= 63 (sign-fill), 0 <= b < 63 (arith right), -63 <= b < 0 (left shift by -b),
/// and b <= -64 (0) including `b == INT64_MIN` without UB!
fn emitSar64Branchless(a: *CheckedAsm) !void {
    // s = b >> 63 -> r8 (0 if b >= 0, -1 if b < 0)
    try a.movRegReg(.r8, .rcx);
    try a.sarRegImm8(.r8, 63);
    // mag = (b ^ s) - s -> r9 (unsigned |b|; works even for INT64_MIN!)
    try a.movRegReg(.r9, .rcx);
    try a.xorRegReg(.r9, .r8);
    try a.subRegReg(.r9, .r8);
    // rs = min(b, 63) -> rdx (only used when b >= 0)
    try a.movRegImm32(.r10, 63);
    try a.movRegReg(.rdx, .rcx);
    try a.cmpRegImm32(.rcx, 63);
    try a.cmovccRegReg(.g, .rdx, .r10);
    // sr = a >> (rs & 63) -> r10
    try a.movRegReg(.r10, .rax);
    try a.push(.rcx);
    try a.movRegReg(.rcx, .rdx);
    try a.sarRegCl(.r10);
    try a.pop(.rcx);
    // sl = (a << (mag & 63)) & -(b > -64) -> rax
    try a.movRegReg(.r11, .rcx); // save b
    try a.movRegReg(.rcx, .r9);
    try a.shlRegCl(.rax);
    try a.xorRegReg(.rdx, .rdx);
    try a.cmpRegImm32(.r11, -64);
    try a.setcc(.g, .rdx);
    try a.negReg(.rdx); // -1 if b > -64 else 0
    try a.andRegReg(.rax, .rdx);
    // result = (sr & ~s) | (sl & s)
    try a.andRegReg(.rax, .r8);
    try a.notReg(.r8);
    try a.andRegReg(.r10, .r8);
    try a.orRegReg(.rax, .r10);
}

/// Emit Lua 5.4 shift `shl(rax = a, rcx = b)` or `shr(rax = a, rcx = b)`:
/// Logical shift; negative shift count shifts in the opposite direction; |b| >= 64 -> 0!
fn emitLogicalShift(a: *CheckedAsm, is_left: bool) !void {
    const neg_shift = try a.preserveLabel();
    const ret_zero = try a.preserveLabel();
    const done = try a.preserveLabel();
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.l, neg_shift);
    try a.cmpRegImm32(.rcx, 64);
    try a.jcc(.ge, ret_zero);
    if (is_left) try a.shlRegCl(.rax) else try a.shrRegCl(.rax);
    try a.jmp(done);
    try a.bindLabel(neg_shift);
    // Handle INT64_MIN cleanly: if rcx <= -64 -> 0
    try a.cmpRegImm32(.rcx, -64);
    try a.jcc(.le, ret_zero);
    try a.negReg(.rcx);
    if (is_left) try a.shrRegCl(.rax) else try a.shlRegCl(.rax);
    try a.jmp(done);
    try a.bindLabel(ret_zero);
    try a.xorRegReg(.rax, .rax);
    try a.bindLabel(done);
}

/// Verify `(val_reg, tag_reg)` is an `.int` for bitwise ops (`src/arith.zig:162-195`).
/// Faults via `bad_float_lbl` for `.float` ("number has no integer representation") and
/// via `bad_type_lbl` (with `rax/rdx = val/tag`) for non-numbers ("attempt to perform bitwise operation on a <type> value").
fn emitToBitInt(a: *CheckedAsm, val_reg: Reg, tag_reg: Reg, bad_type_lbl: Label, bad_float_lbl: Label) !void {
    const ok = try a.preserveLabel();
    try a.cmpRegImm32(tag_reg, @backingInt(cfg.ValTag.int));
    try a.jcc(.e, ok);
    try a.cmpRegImm32(tag_reg, @backingInt(cfg.ValTag.float));
    try a.jcc(.e, bad_float_lbl);
    if (val_reg != .rax) try a.movRegReg(.rax, val_reg);
    if (tag_reg != .rdx) try a.movRegReg(.rdx, tag_reg);
    try a.jmp(bad_type_lbl);
    try a.bindLabel(ok);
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
) !bool {
    const line = cfg.Program.lineOf(f.proto, pc);

    switch (ins.op) {
        .load_nil => {
            try a.xorRegReg(.rax, .rax);
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .nil, .r11);
            return true;
        },
        .load_bool => {
            try a.movRegImm32(.rax, if (ins.b != 0) 1 else 0);
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
            return true;
        },
        .load_int => {
            try a.movRegImm32Sx(.rax, ins.aux);
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
            return true;
        },
        .load_const => {
            const cv = f.proto.constants[ins.b];
            switch (cv.tag) {
                .float => {
                    try cache.storeConstF64(a, f, fl, ins.a, @bitCast(cv.payload.float), .r11);
                },
                .int => {
                    try a.movRegImm64(.rax, @bitCast(cv.payload.int));
                    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                },
                .boolean => {
                    try a.movRegImm32(.rax, if (cv.asBool()) 1 else 0);
                    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
                },
                .nil => {
                    try a.xorRegReg(.rax, .rax);
                    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .nil, .r11);
                },
                else => {
                    try emitLoadConstInto(a, prog, f.proto, rtl, ins.b, .rax, .rdx);
                    try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                },
            }
            return true;
        },
        .move => {
            if (pp.dead_def) return true;
            if (ins.a != ins.b) {
                if (pp.lhs_fact.isPureFloat() or a.findCachedXmm(ins.b) != null) {
                    if (cache.findRegXmm(a, f, fl, ins.b)) |src_x| {
                        try cache.storeRegF64(a, f, fl, ins.a, src_x, .r11);
                        a.consumeRead(ins.b);
                    } else {
                        try cache.loadRegF64(a, f, fl, ins.b, cache.xmm0, .r10);
                        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                    }
                } else if (pp.lhs_fact.isPureInt()) {
                    try cache.moveRegTagged(a, f, fl, ins.a, ins.b, .int, .r11);
                } else if (pp.lhs_fact.isPureTable()) {
                    try cache.moveRegTagged(a, f, fl, ins.a, ins.b, .table, .r11);
                } else if (pp.lhs_fact.isPureClosure()) {
                    try cache.moveRegTagged(a, f, fl, ins.a, ins.b, .closure, .r11);
                } else if (pp.lhs_fact.isPureBool()) {
                    try cache.moveRegTagged(a, f, fl, ins.a, ins.b, .boolean, .r11);
                } else {
                    try cache.loadReg(a, f, fl, ins.b, .rax, .rdx);
                    try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
                }
            }
            return true;
        },
        .get_global => {
            const gname = cfg.Program.constString(f.proto, ins.b) orelse return false;
            const bid = cfg.BuiltinId.fromGlobalName(gname) orelse return false;
            try a.movRegImm32(.rax, @backingInt(bid));
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .builtin, .r11);
            return true;
        },
        .add, .sub, .mul, .div, .idiv, .mod, .pow, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => {
            try emitArith(a, prog, f, fl, pp, rtl, line, ins);
            return true;
        },
        .band, .bor, .bxor, .shl, .shr, .sar, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
            try emitBitwise(a, prog, f, fl, pp, rtl, line, ins);
            return true;
        },
        .neg => {
            const src_f = pp.lhs_fact;
            if (src_f.isPureInt()) {
                try cache.loadRegVal(a, f, fl, ins.b, .rax);
                try a.negReg(.rax);
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
            } else if (src_f.isPureFloat()) {
                try cache.loadRegF64(a, f, fl, ins.b, cache.xmm0, .r10);
                const k_sign = try a.constF64(0x8000_0000_0000_0000);
                try a.movsdRegRip(cache.xmm1, k_sign);
                try a.xorpdRegReg(cache.xmm0, cache.xmm1);
                try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
            } else {
                try cache.loadReg(a, f, fl, ins.b, .rax, .rdx);
                const l_flt = try a.preserveLabel();
                const l_done = try a.preserveLabel();
                const l_bad = try emitFaultStatic(a, rtl, "attempt to perform arithmetic on a non-number value", line, f.id);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.e, l_flt);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, l_bad);
                try a.negReg(.rax);
                try a.jmp(l_done);
                try a.bindLabel(l_flt);
                try a.movRegImm64(.rcx, @bitCast(@as(u64, 0x8000000000000000)));
                try a.xorRegReg(.rax, .rcx);
                try a.bindLabel(l_done);
                try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
            }
            return true;
        },
        .not => {
            if (pp.lhs_fact.isPureBool()) {
                try cache.loadRegVal(a, f, fl, ins.b, .rax);
                try a.xorRegImm32(.rax, 1);
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
                return true;
            }
            // Truthy iff tag != nil && !(tag == boolean && val == 0)
            try cache.loadReg(a, f, fl, ins.b, .rax, .rdx);
            const is_falsy = try a.preserveLabel();
            const done = try a.preserveLabel();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, is_falsy);
            const is_truthy = try a.preserveLabel();
            try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.boolean));
            try a.jcc(.ne, is_truthy);
            try a.testRegReg(.rax, .rax);
            try a.jcc(.e, is_falsy);
            try a.bindLabel(is_truthy);
            try a.xorRegReg(.rax, .rax); // false
            try a.jmp(done);
            try a.bindLabel(is_falsy);
            try a.movRegImm32(.rax, 1); // true
            try a.bindLabel(done);
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
            return true;
        },
        .bnot => {
            if (pp.lhs_fact.isPureInt()) {
                try cache.loadRegVal(a, f, fl, ins.b, .rax);
                try a.notReg(.rax);
                try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                return true;
            }
            const bad_float_lbl = try emitFaultStatic(a, rtl, "number has no integer representation", line, f.id);
            const bad_type_lbl = try rtl.addDynTypeFaultStub(a, "attempt to perform bitwise operation on a ", " value", line, f.id);
            try cache.loadReg(a, f, fl, ins.b, .rax, .rdx);
            try emitToBitInt(a, .rax, .rdx, bad_type_lbl, bad_float_lbl);
            try a.notReg(.rax);
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
            return true;
        },
        .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
            try emitCmpOp(a, prog, f, fl, pp, rtl, line, ins);
            return true;
        },
        else => return false,
    }
}

const RecipKind = enum(u8) { pos_pow2, neg_pow2, pos_gen, neg_gen };

const StaticRecip = struct {
    magic: u64,
    shift: u6,
    kind: RecipKind,
};

/// Exact compile-time signed 64-bit floor-div reciprocal (trialed in `cross-call-loop-v1` G6).
/// Caller guarantees `d != 0` and `d != minInt(i64)`.
fn computeRecipStatic(d: i64) StaticRecip {
    const abs_d: u64 = if (d < 0) @bitCast(-%d) else @bitCast(d);
    if ((abs_d & (abs_d - 1)) == 0) {
        const sh: u6 = @intCast(63 - @clz(abs_d));
        return .{ .magic = 0, .shift = sh, .kind = if (d < 0) .neg_pow2 else .pos_pow2 };
    }
    const sh: u6 = @intCast(63 - @clz(abs_d - 1));
    const num: u128 = @as(u128, 1) << (@as(u7, 64) + @as(u7, sh));
    const q: u64 = @intCast(num / @as(u128, abs_d));
    return .{ .magic = q +% 1, .shift = sh, .kind = if (d < 0) .neg_gen else .pos_gen };
}

/// Emit inline compile-time constant signed floor-div/mod (`rax = lhs`, `k != 0`, `k != minInt(i64)`).
/// Result in `rax` (`q` if `!is_mod`, `rem` if `is_mod`). Clobbers `rcx, rdx, r9, r10`.
/// Exact Lua 5.4 floor integer division (`//`) or modulo (`%`) for a non-zero runtime divisor in `rcx`
/// and dividend in `rax`, returning result in `rax` (clobbers `rdx`, `r10`, `r11`).
/// Used when the divisor varies per loop iteration so `RECIP_D` would miss every trip.
fn emitIntDivModInline(a: *CheckedAsm, is_mod: bool) !void {
    const do_idiv = try a.preserveLabel();
    const done_div = try a.preserveLabel();
    try a.cmpRegImm32(.rcx, -1);
    try a.jcc(.ne, do_idiv);
    if (is_mod) {
        try a.xorRegReg(.rax, .rax);
    } else {
        try a.negReg(.rax);
    }
    try a.jmp(done_div);
    try a.bindLabel(do_idiv);
    try a.cqo();
    try a.idivReg(.rcx);
    // Fast-branch Lua 5.4 floor adjustment: if (rdx != 0 and (rdx ^ rcx) < 0) { q -= 1; r += rcx; }
    if (is_mod) {
        try a.movRegReg(.rax, .rdx);
        try a.testRegReg(.rdx, .rdx);
        try a.jcc(.e, done_div);
        try a.xorRegReg(.rdx, .rcx);
        try a.jcc(.ns, done_div);
        try a.addRegReg(.rax, .rcx);
    } else {
        try a.testRegReg(.rdx, .rdx);
        try a.jcc(.e, done_div);
        try a.xorRegReg(.rdx, .rcx);
        try a.jcc(.ns, done_div);
        try a.subRegImm32(.rax, 1);
    }
    try a.bindLabel(done_div);
}

fn emitIntDivModConst(a: *CheckedAsm, is_mod: bool, k: i64) !void {
    if (k == 1) {
        if (is_mod) try a.xorRegReg(.rax, .rax);
        return;
    }
    if (k == -1) {
        if (is_mod) {
            try a.xorRegReg(.rax, .rax);
        } else {
            try a.negReg(.rax);
        }
        return;
    }
    const r = computeRecipStatic(k);
    switch (r.kind) {
        .pos_pow2 => {
            // d = +2^sh (sh >= 1)
            if (is_mod) {
                const mask: i64 = (@as(i64, 1) << r.shift) - 1;
                if (mask <= std.math.maxInt(i32)) {
                    try a.andRegImm32(.rax, @intCast(mask));
                } else {
                    try a.movRegImm64(.rcx, mask);
                    try a.andRegReg(.rax, .rcx);
                }
            } else {
                try a.sarRegImm8(.rax, r.shift);
            }
        },
        .neg_pow2 => {
            // d = -2^sh (sh >= 1): s = (x > 0) ? -1 : 0; y = -x; q = ((y ^ s) >> sh) ^ s
            try a.movRegReg(.r10, .rax);
            try a.xorRegReg(.r9, .r9);
            try a.movRegImm64(.rdx, -1);
            try a.cmpRegImm32(.rax, 0);
            try a.cmovccRegReg(.g, .r9, .rdx);
            try a.negReg(.rax);
            try a.xorRegReg(.rax, .r9);
            try a.shrRegImm8(.rax, r.shift);
            try a.xorRegReg(.rax, .r9);
            if (is_mod) {
                try a.shlRegImm8(.rax, r.shift);
                try a.addRegReg(.rax, .r10);
            }
        },
        .pos_gen => {
            // d > 0 non-pow2: s = x >> 63; q = (mulhi(x ^ s, magic) >> sh) ^ s
            try a.movRegReg(.r10, .rax);
            try a.movRegReg(.r9, .rax);
            try a.sarRegImm8(.r9, 63);
            try a.xorRegReg(.rax, .r9);
            try a.movRegImm64(.rcx, @bitCast(r.magic));
            try a.mulReg(.rcx); // rdx = unsigned mulhi
            try a.movRegReg(.rax, .rdx);
            try a.shrRegImm8(.rax, r.shift);
            try a.xorRegReg(.rax, .r9);
            if (is_mod) {
                if (k >= std.math.minInt(i32) and k <= std.math.maxInt(i32)) {
                    try a.imulRegRegImm32(.rax, .rax, @intCast(k));
                } else {
                    try a.movRegImm64(.rcx, k);
                    try a.imulRegReg(.rax, .rcx);
                }
                try a.subRegReg(.r10, .rax);
                try a.movRegReg(.rax, .r10);
            }
        },
        .neg_gen => {
            // d < 0 non-pow2: s = (x > 0) ? -1 : 0; y = -x; q = (mulhi(y ^ s, magic) >> sh) ^ s
            try a.movRegReg(.r10, .rax);
            try a.xorRegReg(.r9, .r9);
            try a.movRegImm64(.rdx, -1);
            try a.cmpRegImm32(.rax, 0);
            try a.cmovccRegReg(.g, .r9, .rdx);
            try a.negReg(.rax);
            try a.xorRegReg(.rax, .r9);
            try a.movRegImm64(.rcx, @bitCast(r.magic));
            try a.mulReg(.rcx);
            try a.movRegReg(.rax, .rdx);
            try a.shrRegImm8(.rax, r.shift);
            try a.xorRegReg(.rax, .r9);
            if (is_mod) {
                if (k >= std.math.minInt(i32) and k <= std.math.maxInt(i32)) {
                    try a.imulRegRegImm32(.rax, .rax, @intCast(k));
                } else {
                    try a.movRegImm64(.rcx, k);
                    try a.imulRegReg(.rax, .rcx);
                }
                try a.subRegReg(.r10, .rax);
                try a.movRegReg(.rax, .r10);
            }
        },
    }
}

fn emitArith(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    line: u32,
    ins: bc.Instr,
) !void {
    const is_rk = switch (ins.op) {
        .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk => true,
        else => false,
    };
    const is_kr = switch (ins.op) {
        .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => true,
        else => false,
    };
    const op_id: u32 = switch (ins.op) {
        .add, .add_rk, .add_kr => 0,
        .sub, .sub_rk, .sub_kr => 1,
        .mul, .mul_rk, .mul_kr => 2,
        .div, .div_rk, .div_kr => 3,
        .idiv, .idiv_rk, .idiv_kr => 4,
        .mod, .mod_rk, .mod_kr => 5,
        .pow, .pow_rk, .pow_kr => 6,
        else => 0,
    };

    // Fast path 1: proven pure int-int arithmetic!
    if (pp.binop_mode == .int_fast and op_id != 3 and op_id != 6) {
        const lb = if (pp.fwd_b < f.num_regs) pp.fwd_b else ins.b;
        const rc = if (pp.fwd_c < f.num_regs) pp.fwd_c else ins.c;
        if (!is_kr and (op_id == 0 or op_id == 1)) {
            const iv_opt: ?i64 = if (is_rk and ins.c < f.proto.constants.len and f.proto.constants[ins.c].tag == .int)
                f.proto.constants[ins.c].payload.int
            else if (!is_rk and pp.rhs_fact.const_kind == .int and pp.rhs_fact.isPureInt())
                pp.rhs_fact.const_i64
            else
                null;
            if (iv_opt) |iv| {
                if (iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32)) {
                    try cache.emitIntImmOpToReg(a, f, fl, ins.a, @intCast(op_id), lb, @intCast(iv));
                    return;
                }
            }
        }
        // 1-instruction `imul dst, src, imm32` for integer multiply by i32 constant (saves 10-byte movabs!).
        if (op_id == 2) {
            const mv_opt: ?i64 = if ((is_rk or is_kr) and ins.c < f.proto.constants.len and f.proto.constants[ins.c].tag == .int)
                f.proto.constants[ins.c].payload.int
            else if (!is_rk and !is_kr and pp.rhs_fact.const_kind == .int and pp.rhs_fact.isPureInt())
                pp.rhs_fact.const_i64
            else
                null;
            if (mv_opt) |mv| {
                if (mv >= std.math.minInt(i32) and mv <= std.math.maxInt(i32)) {
                    try cache.emitIntImmOpToReg(a, f, fl, ins.a, 2, lb, @intCast(mv));
                    return;
                }
            }
        }
        // Direct reg-reg GPR fast path (uses pinned & ephemeral GPRs directly, avoiding redundant movs!).
        if (op_id <= 2 and !is_kr and !is_rk) {
            const lb_reg_opt = cache.findRegGpr(a, f, fl, lb);
            const rc_reg_opt = cache.findRegGpr(a, f, fl, rc);
            var lhs_r: Reg = undefined;
            var rhs_r: Reg = undefined;
            if (lb_reg_opt) |lr| {
                lhs_r = lr;
                if (rc_reg_opt) |rr| {
                    rhs_r = rr;
                } else {
                    const tmp: Reg = if (lr == .rcx) .r10 else .rcx;
                    try cache.loadRegVal(a, f, fl, rc, tmp);
                    rhs_r = tmp;
                }
            } else if (rc_reg_opt) |rr| {
                const tmp: Reg = if (rr == .rax) .r10 else .rax;
                try cache.loadRegVal(a, f, fl, lb, tmp);
                lhs_r = tmp;
                rhs_r = rr;
            } else {
                try cache.loadRegVal(a, f, fl, lb, .rax);
                try cache.loadRegVal(a, f, fl, rc, .rcx);
                lhs_r = .rax;
                rhs_r = .rcx;
            }
            try cache.emitIntOpToReg(
                a,
                f,
                fl,
                ins.a,
                @intCast(op_id),
                lhs_r,
                rhs_r,
                if (lb_reg_opt != null) lb else null,
                if (rc_reg_opt != null) rc else null,
            );
            return;
        }
        // Trialed G6/G8 constant-divisor signed 64-bit floor-div/mod strength reduction (`k != 0`, `k != INT64_MIN`).
        if ((op_id == 4 or op_id == 5) and !is_kr) {
            const kv_opt: ?i64 = if (is_rk and ins.c < f.proto.constants.len and f.proto.constants[ins.c].tag == .int)
                f.proto.constants[ins.c].payload.int
            else if (!is_rk and pp.rhs_fact.const_kind == .int and pp.rhs_fact.isPureInt())
                pp.rhs_fact.const_i64
            else
                null;
            if (kv_opt) |kv| {
                if (kv != 0 and kv != std.math.minInt(i64)) {
                    try cache.loadRegVal(a, f, fl, lb, .rax);
                    try emitIntDivModConst(a, op_id == 5, kv);
                    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                    return;
                }
            }
        }
        if (is_kr) {
            try a.movRegImm64(.rax, f.proto.constants[ins.c].asInt());
            try cache.loadRegVal(a, f, fl, lb, .rcx);
        } else if (is_rk) {
            try cache.loadRegVal(a, f, fl, lb, .rax);
            try a.movRegImm64(.rcx, f.proto.constants[ins.c].asInt());
        } else {
            if (!f.reg_captured[rc] and a.findCachedGpr(rc) == null and a.hasEphemeralAt(.rax, fl.regPayloadOff(rc)) and lb != rc) {
                try cache.loadRegVal(a, f, fl, rc, .rcx);
                try cache.loadRegVal(a, f, fl, lb, .rax);
            } else {
                try cache.loadRegVal(a, f, fl, lb, .rax);
                try cache.loadRegVal(a, f, fl, rc, .rcx);
            }
        }
        switch (op_id) {
            0 => try a.addRegReg(.rax, .rcx),
            1 => try a.subRegReg(.rax, .rcx),
            2 => try a.imulRegReg(.rax, .rcx),
            4, 5 => {
                if (op_id == 5 and pp.divmod_q_reg != null) {
                    // Paired divmod peephole: preceding `.idiv` in same block computed exact `q = x // d` and checked `d != 0`.
                    try cache.loadRegVal(a, f, fl, pp.divmod_q_reg.?, .r10);
                    try a.imulRegReg(.r10, .rcx);
                    try a.subRegReg(.rax, .r10);
                } else {
                    const div0_lbl = try emitFaultStatic(a, rtl, "attempt to perform integer division or modulo by zero", line, f.id);
                    try a.testRegReg(.rcx, .rcx);
                    try a.jcc(.e, div0_lbl);
                    if (pp.div_rhs_varying) {
                        // Divisor changes per loop iteration -> direct exact Lua 5.4 inline cqo+idiv (0 RECIP_D misses!).
                        try emitIntDivModInline(a, op_id == 5);
                    } else {
                        // Trialed G2: Inline 1-entry cached reciprocal hit path (kind == 2: d > 0 non-pow2 -> 0 calls!).
                        const slow_div = try a.preserveLabel();
                        const done_div = try a.preserveLabel();
                        try a.movRegReg(.rdi, .rax);
                        try a.movRegReg(.rsi, .rcx);
                        try a.cmpRegMem(.rsi, .r12, Ctx.RECIP_D);
                        try a.jcc(.ne, slow_div);
                        try a.cmpQwordMemImm8(.r12, Ctx.RECIP_KIND, 2);
                        try a.jcc(.ne, slow_div);
                        try a.movRegReg(.r9, .rdi);
                        try a.sarRegImm8(.r9, 63);
                        try a.movRegReg(.rax, .rdi);
                        try a.xorRegReg(.rax, .r9);
                        try a.movRegMem(.r10, .r12, Ctx.RECIP_MAGIC);
                        try a.mulReg(.r10);
                        try a.movRegMem(.rcx, .r12, Ctx.RECIP_SHIFT);
                        try a.movRegReg(.rax, .rdx);
                        try a.shrRegCl(.rax);
                        try a.xorRegReg(.rax, .r9);
                        if (op_id == 5) {
                            try a.movRegReg(.r10, .rax);
                            try a.imulRegReg(.r10, .rsi);
                            try a.movRegReg(.rax, .rdi);
                            try a.subRegReg(.rax, .r10);
                        }
                        try a.jmp(done_div);
                        try a.bindLabel(slow_div);
                        try a.callLabelPreserveXmm8To11(rtl.fdiv_cached_rt);
                        if (op_id == 5) {
                            try a.movRegReg(.rax, .rdx);
                        }
                        try a.bindLabel(done_div);
                    }
                }
            },
            else => {},
        }
        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
        return;
    }

    // Fast path 2: proven pure float-or-int-to-float arithmetic (non-FMA IEEE-754!)
    if (pp.binop_mode == .float_fast) {
        const lb = if (pp.fwd_b < f.num_regs) pp.fwd_b else ins.b;
        const rc = if (pp.fwd_c < f.num_regs) pp.fwd_c else ins.c;
        // Direct XMM operand + destination fast path (`op_id <= 3`: +, -, *, /):
        // uses pinned and lazy-ephemeral XMMs directly with zero unnecessary xmm0/xmm1 `movaps` shuffling!
        if (op_id <= 3) {
            var lhs_op: cache.FloatOperand = undefined;
            var rhs_op: cache.FloatOperand = undefined;
            var lhs_vm: ?u16 = null;
            var rhs_vm: ?u16 = null;

            if (is_kr) {
                const cv = f.proto.constants[ins.c];
                const fbits: u64 = if (cv.tag == .int) @bitCast(@as(f64, @floatFromInt(cv.payload.int))) else @bitCast(cv.payload.float);
                lhs_op = if (rtl.findHoistedF64Const(fbits)) |hx| .{ .reg = hx } else .{ .rip = try a.constF64(fbits) };
            } else if (pp.lhs_fact.isPureFloat()) {
                if (cache.findRegXmm(a, f, fl, lb)) |lx| {
                    lhs_op = .{ .reg = lx };
                    lhs_vm = lb;
                } else if (pp.lhs_fact.const_kind == .float) {
                    const fbits: u64 = @bitCast(pp.lhs_fact.const_f64);
                    lhs_op = if (rtl.findHoistedF64Const(fbits)) |hx| .{ .reg = hx } else .{ .rip = try a.constF64(fbits) };
                } else if (cache.canReadF64DirectMem(a, f, fl, lb)) {
                    lhs_op = .{ .mem_rbp = fl.regPayloadOff(lb) };
                    lhs_vm = lb;
                } else {
                    try cache.loadRegF64(a, f, fl, lb, cache.xmm0, .r10);
                    lhs_op = .{ .reg = cache.xmm0 };
                }
            } else if (pp.lhs_fact.isPureInt()) {
                if (cache.findRegGpr(a, f, fl, lb)) |lg| {
                    try a.cvtsi2sdRegReg(cache.xmm0, lg);
                    a.consumeRead(lb);
                } else {
                    try cache.loadRegVal(a, f, fl, lb, .rax);
                    try a.cvtsi2sdRegReg(cache.xmm0, .rax);
                }
                lhs_op = .{ .reg = cache.xmm0 };
            } else {
                try cache.loadReg(a, f, fl, lb, .rax, .rdx);
                const lf_is_f = try a.preserveLabel();
                const lf_dn = try a.preserveLabel();
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.e, lf_is_f);
                try a.cvtsi2sdRegReg(cache.xmm0, .rax);
                try a.jmp(lf_dn);
                try a.bindLabel(lf_is_f);
                try a.movqXmmReg(cache.xmm0, .rax);
                try a.bindLabel(lf_dn);
                lhs_op = .{ .reg = cache.xmm0 };
            }

            if (is_rk) {
                const cv = f.proto.constants[ins.c];
                const fbits: u64 = if (cv.tag == .int) @bitCast(@as(f64, @floatFromInt(cv.payload.int))) else @bitCast(cv.payload.float);
                rhs_op = if (rtl.findHoistedF64Const(fbits)) |hx| .{ .reg = hx } else .{ .rip = try a.constF64(fbits) };
            } else {
                const rreg = if (is_kr) lb else rc;
                if (pp.rhs_fact.isPureFloat()) {
                    if (cache.findRegXmm(a, f, fl, rreg)) |rx| {
                        rhs_op = .{ .reg = rx };
                        rhs_vm = rreg;
                    } else if (pp.rhs_fact.const_kind == .float) {
                        const fbits: u64 = @bitCast(pp.rhs_fact.const_f64);
                        rhs_op = if (rtl.findHoistedF64Const(fbits)) |hx| .{ .reg = hx } else .{ .rip = try a.constF64(fbits) };
                    } else if (cache.canReadF64DirectMem(a, f, fl, rreg)) {
                        rhs_op = .{ .mem_rbp = fl.regPayloadOff(rreg) };
                        rhs_vm = rreg;
                    } else {
                        try cache.loadRegF64(a, f, fl, rreg, cache.xmm1, .r10);
                        rhs_op = .{ .reg = cache.xmm1 };
                    }
                } else if (pp.rhs_fact.isPureInt()) {
                    if (cache.findRegGpr(a, f, fl, rreg)) |rg| {
                        try a.cvtsi2sdRegReg(cache.xmm1, rg);
                        a.consumeRead(rreg);
                    } else {
                        try cache.loadRegVal(a, f, fl, rreg, .rax);
                        try a.cvtsi2sdRegReg(cache.xmm1, .rax);
                    }
                    rhs_op = .{ .reg = cache.xmm1 };
                } else {
                    try cache.loadReg(a, f, fl, rreg, .rax, .rdx);
                    const rf_is_f = try a.preserveLabel();
                    const rf_dn = try a.preserveLabel();
                    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                    try a.jcc(.e, rf_is_f);
                    try a.cvtsi2sdRegReg(cache.xmm1, .rax);
                    try a.jmp(rf_dn);
                    try a.bindLabel(rf_is_f);
                    try a.movqXmmReg(cache.xmm1, .rax);
                    try a.bindLabel(rf_dn);
                    rhs_op = .{ .reg = cache.xmm1 };
                }
            }

            const lhs_not_nan: bool = if (is_kr) blk_lnn: {
                const cv = f.proto.constants[ins.c];
                break :blk_lnn cv.tag == .int or (cv.tag == .float and !std.math.isNan(cv.payload.float));
            } else pp.lhs_fact.isPureInt() or (pp.lhs_fact.const_kind == .float and !std.math.isNan(pp.lhs_fact.const_f64));
            const rhs_not_nan: bool = if (is_rk) blk_rnn: {
                const cv = f.proto.constants[ins.c];
                break :blk_rnn cv.tag == .int or (cv.tag == .float and !std.math.isNan(cv.payload.float));
            } else pp.rhs_fact.isPureInt() or (pp.rhs_fact.const_kind == .float and !std.math.isNan(pp.rhs_fact.const_f64));
            try cache.emitFloatOpToReg(a, f, fl, ins.a, @intCast(op_id), lhs_op, rhs_op, lhs_vm, rhs_vm, lhs_not_nan or rhs_not_nan);
            return;
        }
        // Load lhs -> xmm0
        if (is_kr) {
            const cv = f.proto.constants[ins.c];
            const fbits: u64 = if (cv.tag == .int) @bitCast(@as(f64, @floatFromInt(cv.payload.int))) else @bitCast(cv.payload.float);
            const kl = try a.constF64(fbits);
            try a.movsdRegRip(cache.xmm0, kl);
        } else {
            if (pp.lhs_fact.isPureFloat()) {
                try cache.loadRegF64(a, f, fl, lb, cache.xmm0, .r10);
            } else if (pp.lhs_fact.isPureInt()) {
                try cache.loadRegVal(a, f, fl, lb, .rax);
                try a.cvtsi2sdRegReg(cache.xmm0, .rax);
            } else {
                try cache.loadReg(a, f, fl, lb, .rax, .rdx);
                const lf_is_f = try a.preserveLabel();
                const lf_dn = try a.preserveLabel();
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.e, lf_is_f);
                try a.cvtsi2sdRegReg(cache.xmm0, .rax);
                try a.jmp(lf_dn);
                try a.bindLabel(lf_is_f);
                try a.movqXmmReg(cache.xmm0, .rax);
                try a.bindLabel(lf_dn);
            }
        }
        // G7: Exact 0-ULP bit-identical inline small-int constant `pow_rk` (n in 2..16).
        // When biased exponent e in [963, 1083] (|x| in [2^-60, 2^61)), every intermediate
        // square and product stays strictly normal with zero overflow/underflow/subnormal,
        // so direct binary exponentiation in `std.math.pow`'s exact `sq_loop` order produces
        // bit-identical IEEE-754 results with zero call and zero pin flush. Out-of-range,
        // zero, subnormal, inf, and NaN fall through to `rtl.pow_f64`.
        const pow_int_const: ?u32 = blk: {
            if (op_id == 6 and is_rk) {
                const cv = f.proto.constants[ins.c];
                if (cv.tag == .int and cv.payload.int >= 2 and cv.payload.int <= 16) {
                    break :blk @intCast(cv.payload.int);
                }
                if (cv.tag == .float) {
                    const fv = cv.payload.float;
                    if (fv >= 2.0 and fv <= 16.0 and @trunc(fv) == fv) {
                        break :blk @intFromFloat(fv);
                    }
                }
            }
            break :blk null;
        };
        if (pow_int_const) |n_pow| {
            const slow_pow = try a.preserveLabel();
            const fast_pow = try a.preserveLabel();
            const pow_done = try a.preserveLabel();
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.shrRegImm8(.rax, 52);
            try a.andRegImm32(.rax, 0x7ff);
            if (n_pow == 2) {
                // Exact 0-ULP match with Zig 0.17 `std.math.pow(f64, x, 2.0)`: e in [512..2046] or +/-0.0.
                try a.subRegImm32(.rax, 512);
                try a.cmpRegImm32(.rax, 1534);
                try a.jcc(.be, fast_pow);
                try a.movqRegXmm(.rax, cache.xmm0);
                try a.addRegReg(.rax, .rax);
                try a.jcc(.ne, slow_pow);
            } else if (n_pow <= 6) {
                // Exact 0-ULP match with Zig 0.17 `std.math.pow(f64, x, 3..6)`: e in [903..2046] or +/-0.0.
                try a.subRegImm32(.rax, 903);
                try a.cmpRegImm32(.rax, 1143);
                try a.jcc(.be, fast_pow);
                try a.movqRegXmm(.rax, cache.xmm0);
                try a.addRegReg(.rax, .rax);
                try a.jcc(.ne, slow_pow);
            } else {
                try a.subRegImm32(.rax, 963);
                try a.cmpRegImm32(.rax, 120);
                try a.jcc(.a, slow_pow);
            }
            try a.bindLabel(fast_pow);
            var rem: u32 = n_pow;
            var has_acc = false;
            while (rem != 0) {
                if ((rem & 1) != 0) {
                    if (!has_acc) {
                        if (rem != 1) {
                            try a.movapsRegReg(cache.xmm2, cache.xmm0);
                            has_acc = true;
                        }
                    } else {
                        try a.mulsdRegReg(cache.xmm2, cache.xmm0);
                    }
                }
                rem >>= 1;
                if (rem != 0) {
                    try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                }
            }
            if (has_acc) {
                try a.movapsRegReg(cache.xmm0, cache.xmm2);
            }
            try a.jmp(pow_done);
            try a.bindLabel(slow_pow);
            const kl = try a.constF64(@bitCast(@as(f64, @floatFromInt(n_pow))));
            try a.movsdRegRip(cache.xmm1, kl);
            try a.callLabelPreserveXmm8To11(rtl.pow_f64);
            try a.bindLabel(pow_done);
            try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
            return;
        }
        // G7: Exact 0-ULP bit-identical inline `x ^ 0.5` / `x ^ -0.5` for strictly positive normal `x > 0`
        // (Zig 0.17 `std.math.pow.zig:111-117`: `if (y == 0.5) return @sqrt(x); if (y == -0.5) return 1 / @sqrt(x);`).
        if (op_id == 6 and is_rk) {
            const cv_p = f.proto.constants[ins.c];
            if (cv_p.tag == .float and (cv_p.payload.float == 0.5 or cv_p.payload.float == -0.5)) {
                const is_neg_half = (cv_p.payload.float == -0.5);
                const slow_sqrt = try a.preserveLabel();
                const sqrt_done = try a.preserveLabel();
                // Exact 0-ULP match: sign=0 and exp <= 0x7fe (+0.0, all positive subnormals & normals).
                try a.movqRegXmm(.rax, cache.xmm0);
                try a.shrRegImm8(.rax, 52);
                try a.cmpRegImm32(.rax, 0x7fe);
                try a.jcc(.a, slow_sqrt);
                if (is_neg_half) {
                    const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
                    try a.sqrtsdRegReg(cache.xmm1, cache.xmm0);
                    try a.movsdRegRip(cache.xmm0, k_one);
                    try a.divsdRegReg(cache.xmm0, cache.xmm1);
                } else {
                    try a.sqrtsdRegReg(cache.xmm0, cache.xmm0);
                }
                try a.jmp(sqrt_done);
                try a.bindLabel(slow_sqrt);
                const kh = try a.constF64(@bitCast(cv_p.payload.float));
                try a.movsdRegRip(cache.xmm1, kh);
                try a.callLabelPreserveXmm8To11(rtl.pow_f64);
                try a.bindLabel(sqrt_done);
                try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                return;
            }
            // Exact 0-ULP bit-identical inline negative small-int `pow_rk` (`y in -16..-1`).
            // Matches Zig 0.17 `std.math.pow.zig:146-180` (`sq_loop` + `1 / a1` + `scalbn`) when
            // normal exponent keeps all intermediates & reciprocal strictly normal.
            const neg_pow_n: ?u32 = blk_np: {
                if (cv_p.tag == .int and cv_p.payload.int <= -1 and cv_p.payload.int >= -16) {
                    break :blk_np @intCast(-cv_p.payload.int);
                }
                if (cv_p.tag == .float) {
                    const fv = cv_p.payload.float;
                    if (fv <= -1.0 and fv >= -16.0 and @trunc(fv) == fv) {
                        break :blk_np @intFromFloat(-fv);
                    }
                }
                break :blk_np null;
            };
            if (neg_pow_n) |n_pow| {
                const slow_npow = try a.preserveLabel();
                const npow_done = try a.preserveLabel();
                try a.movqRegXmm(.rax, cache.xmm0);
                try a.shrRegImm8(.rax, 52);
                try a.andRegImm32(.rax, 0x7ff);
                if (n_pow == 1) {
                    // Biased exp in [0, 2044] (+/-0.0, all subnormals, all e <= 2044): `1.0 / x` is 0-ULP bit-exact.
                    try a.cmpRegImm32(.rax, 2044);
                } else {
                    // Biased exp in [963, 1083] => |x| in [2^-60, 2^61): `1.0 / x^n` is strictly normal, 0-ULP bit-exact.
                    try a.subRegImm32(.rax, 963);
                    try a.cmpRegImm32(.rax, 120);
                }
                try a.jcc(.a, slow_npow);
                var rem: u32 = n_pow;
                var has_acc = false;
                while (rem != 0) {
                    if ((rem & 1) != 0) {
                        if (!has_acc) {
                            if (rem != 1) {
                                try a.movapsRegReg(cache.xmm2, cache.xmm0);
                                has_acc = true;
                            }
                        } else {
                            try a.mulsdRegReg(cache.xmm2, cache.xmm0);
                        }
                    }
                    rem >>= 1;
                    if (rem != 0) {
                        try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                    }
                }
                if (has_acc) {
                    try a.movapsRegReg(cache.xmm1, cache.xmm2);
                } else {
                    try a.movapsRegReg(cache.xmm1, cache.xmm0);
                }
                const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
                try a.movsdRegRip(cache.xmm0, k_one);
                try a.divsdRegReg(cache.xmm0, cache.xmm1);
                try a.jmp(npow_done);
                try a.bindLabel(slow_npow);
                const kl = try a.constF64(@bitCast(-@as(f64, @floatFromInt(n_pow))));
                try a.movsdRegRip(cache.xmm1, kl);
                try a.callLabelPreserveXmm8To11(rtl.pow_f64);
                try a.bindLabel(npow_done);
                try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
                return;
            }
        }
        // G7: Exact 0-ULP bit-identical inline small-int dynamic `pow` (n in -16..16, |x| in [2^-60, 2^61)).
        if (op_id == 6 and !is_rk and !is_kr and pp.rhs_fact.isPureInt()) {
            const slow_dpow = try a.preserveLabel();
            const dpow_done = try a.preserveLabel();
            const dpow_zero = try a.preserveLabel();
            const dpow_pos = try a.preserveLabel();
            const dpow_loop = try a.preserveLabel();
            const dpow_skip = try a.preserveLabel();
            const dpow_fin = try a.preserveLabel();
            try cache.loadRegVal(a, f, fl, rc, .rdx);
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, dpow_zero);
            try a.movRegReg(.rcx, .rdx);
            try a.jcc(.g, dpow_pos);
            try a.negReg(.rcx);
            try a.bindLabel(dpow_pos);
            try a.cmpRegImm32(.rcx, 16);
            try a.jcc(.a, slow_dpow);
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.shrRegImm8(.rax, 52);
            try a.andRegImm32(.rax, 0x7ff);
            try a.subRegImm32(.rax, 963);
            try a.cmpRegImm32(.rax, 120);
            try a.jcc(.a, slow_dpow);
            const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
            try a.movsdRegRip(cache.xmm2, k_one);
            try a.bindLabel(dpow_loop);
            try a.testRegImm32(.rcx, 1);
            try a.jcc(.e, dpow_skip);
            try a.mulsdRegReg(cache.xmm2, cache.xmm0);
            try a.bindLabel(dpow_skip);
            try a.shrRegImm8(.rcx, 1);
            try a.jcc(.e, dpow_fin);
            try a.mulsdRegReg(cache.xmm0, cache.xmm0);
            try a.jmp(dpow_loop);
            try a.bindLabel(dpow_fin);
            try a.testRegReg(.rdx, .rdx);
            const dpow_is_pos = try a.preserveLabel();
            try a.jcc(.g, dpow_is_pos);
            try a.movsdRegRip(cache.xmm0, k_one);
            try a.divsdRegReg(cache.xmm0, cache.xmm2);
            try a.jmp(dpow_done);
            try a.bindLabel(dpow_is_pos);
            try a.movapsRegReg(cache.xmm0, cache.xmm2);
            try a.jmp(dpow_done);
            try a.bindLabel(dpow_zero);
            try a.movsdRegRip(cache.xmm0, k_one);
            try a.jmp(dpow_done);
            try a.bindLabel(slow_dpow);
            try a.cvtsi2sdRegReg(cache.xmm1, .rdx);
            try a.callLabelPreserveXmm8To11(rtl.pow_f64);
            try a.bindLabel(dpow_done);
            try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
            return;
        }
        // G7: Exact 0-ULP bit-identical inline dynamic float / numeric (`int|float`) `pow` fast paths:
        // `y == +-0.5` for positive x (incl. +0.0 & subnormals), and exact integer `y in -16..16` for |x| in [2^-60, 2^61);
        // all other values call `pow_f64` preserving xmm8..11.
        if (op_id == 6 and !is_rk and !is_kr and (pp.rhs_fact.isPureFloat() or pp.rhs_fact.tags == (proof.TAG_INT | proof.TAG_FLOAT))) {
            const is_dyn_num = !pp.rhs_fact.isPureFloat();
            const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
            const k_half = try a.constF64(@bitCast(@as(f64, 0.5)));
            const k_nhalf = try a.constF64(@bitCast(@as(f64, -0.5)));
            const try_nhalf = try a.preserveLabel();
            const try_fint = try a.preserveLabel();
            const fp_int_entry = try a.preserveLabel();
            const slow_int_pow = try a.preserveLabel();
            const slow_fpow = try a.preserveLabel();
            const fpow_done = try a.preserveLabel();
            if (is_dyn_num) {
                try cache.loadReg(a, f, fl, rc, .rdx, .rax);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
                try a.jcc(.e, fp_int_entry);
                try a.movqXmmReg(cache.xmm1, .rdx);
            } else {
                try cache.loadRegF64(a, f, fl, rc, cache.xmm1, .r10);
            }
            // 1. y == 0.5 -> sqrtsd(x) when sign=0 and exp <= 0x7fe (+0.0, positive subnormals & normals)
            try a.ucomisdRegRip(cache.xmm1, k_half);
            try a.jcc(.p, slow_fpow);
            try a.jcc(.ne, try_nhalf);
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.shrRegImm8(.rax, 52);
            try a.cmpRegImm32(.rax, 0x7fe);
            try a.jcc(.a, slow_fpow);
            try a.sqrtsdRegReg(cache.xmm0, cache.xmm0);
            try a.jmp(fpow_done);
            // 2. y == -0.5 -> 1.0 / sqrtsd(x) when sign=0 and exp <= 0x7fe
            try a.bindLabel(try_nhalf);
            try a.ucomisdRegRip(cache.xmm1, k_nhalf);
            try a.jcc(.ne, try_fint);
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.shrRegImm8(.rax, 52);
            try a.cmpRegImm32(.rax, 0x7fe);
            try a.jcc(.a, slow_fpow);
            try a.sqrtsdRegReg(cache.xmm2, cache.xmm0);
            try a.movsdRegRip(cache.xmm0, k_one);
            try a.divsdRegReg(cache.xmm0, cache.xmm2);
            try a.jmp(fpow_done);
            // 3. exact integer y in -16..16 (shared by float exact-int and dynamic TAG_INT!)
            try a.bindLabel(try_fint);
            try a.roundsdRegReg(cache.xmm2, cache.xmm1, 11); // trunc(y)
            try a.ucomisdRegReg(cache.xmm1, cache.xmm2);
            try a.jcc(.ne, slow_fpow);
            const k_16 = try a.constF64(@bitCast(@as(f64, 16.0)));
            const k_n16 = try a.constF64(@bitCast(@as(f64, -16.0)));
            try a.ucomisdRegRip(cache.xmm1, k_16);
            try a.jcc(.a, slow_fpow);
            try a.ucomisdRegRip(cache.xmm1, k_n16);
            try a.jcc(.b, slow_fpow);
            try a.cvttsd2siRegReg(.rdx, cache.xmm2);
            try a.bindLabel(fp_int_entry);
            const fp_zero = try a.preserveLabel();
            const fp_pos = try a.preserveLabel();
            const fp_loop = try a.preserveLabel();
            const fp_skip = try a.preserveLabel();
            const fp_fin = try a.preserveLabel();
            const fp_is_pos = try a.preserveLabel();
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.e, fp_zero);
            try a.movRegReg(.rcx, .rdx);
            try a.jcc(.g, fp_pos);
            try a.negReg(.rcx);
            try a.bindLabel(fp_pos);
            if (is_dyn_num) {
                try a.cmpRegImm32(.rcx, 16);
                try a.jcc(.a, slow_int_pow);
            }
            try a.movqRegXmm(.rax, cache.xmm0);
            try a.shrRegImm8(.rax, 52);
            try a.andRegImm32(.rax, 0x7ff);
            try a.subRegImm32(.rax, 963);
            try a.cmpRegImm32(.rax, 120);
            try a.jcc(.a, if (is_dyn_num) slow_int_pow else slow_fpow);
            try a.movsdRegRip(cache.xmm2, k_one);
            try a.bindLabel(fp_loop);
            try a.testRegImm32(.rcx, 1);
            try a.jcc(.e, fp_skip);
            try a.mulsdRegReg(cache.xmm2, cache.xmm0);
            try a.bindLabel(fp_skip);
            try a.shrRegImm8(.rcx, 1);
            try a.jcc(.e, fp_fin);
            try a.mulsdRegReg(cache.xmm0, cache.xmm0);
            try a.jmp(fp_loop);
            try a.bindLabel(fp_fin);
            try a.testRegReg(.rdx, .rdx);
            try a.jcc(.g, fp_is_pos);
            try a.movsdRegRip(cache.xmm0, k_one);
            try a.divsdRegReg(cache.xmm0, cache.xmm2);
            try a.jmp(fpow_done);
            try a.bindLabel(fp_is_pos);
            try a.movapsRegReg(cache.xmm0, cache.xmm2);
            try a.jmp(fpow_done);
            try a.bindLabel(fp_zero);
            try a.movsdRegRip(cache.xmm0, k_one);
            try a.jmp(fpow_done);
            if (is_dyn_num) {
                try a.bindLabel(slow_int_pow);
                try a.cvtsi2sdRegReg(cache.xmm1, .rdx);
            }
            try a.bindLabel(slow_fpow);
            try a.callLabelPreserveXmm8To11(rtl.pow_f64);
            try a.bindLabel(fpow_done);
            try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
            return;
        }
        // Load rhs -> rhs_reg (avoid redundant movaps into xmm1 when op_id <= 4 and rhs is already pinned in XMM!)
        var rhs_xmm: Reg = cache.xmm1;
        if (is_rk) {
            const cv = f.proto.constants[ins.c];
            const fbits: u64 = if (cv.tag == .int) @bitCast(@as(f64, @floatFromInt(cv.payload.int))) else @bitCast(cv.payload.float);
            const kl = try a.constF64(fbits);
            try a.movsdRegRip(cache.xmm1, kl);
        } else {
            const rreg = if (is_kr) lb else rc;
            if (pp.rhs_fact.isPureFloat()) {
                if (op_id <= 4 and !f.reg_captured[rreg]) {
                    if (a.findCachedXmm(rreg)) |ridx| {
                        rhs_xmm = cache.physXmm(ridx);
                    } else {
                        try cache.loadRegF64(a, f, fl, rreg, cache.xmm1, .r10);
                    }
                } else {
                    try cache.loadRegF64(a, f, fl, rreg, cache.xmm1, .r10);
                }
            } else if (pp.rhs_fact.isPureInt()) {
                try cache.loadRegVal(a, f, fl, rreg, .rax);
                try a.cvtsi2sdRegReg(cache.xmm1, .rax);
            } else {
                try cache.loadReg(a, f, fl, rreg, .rax, .rdx);
                const rf_is_f = try a.preserveLabel();
                const rf_dn = try a.preserveLabel();
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.e, rf_is_f);
                try a.cvtsi2sdRegReg(cache.xmm1, .rax);
                try a.jmp(rf_dn);
                try a.bindLabel(rf_is_f);
                try a.movqXmmReg(cache.xmm1, .rax);
                try a.bindLabel(rf_dn);
            }
        }
        switch (op_id) {
            0 => try a.addsdRegReg(cache.xmm0, rhs_xmm),
            1 => try a.subsdRegReg(cache.xmm0, rhs_xmm),
            2 => try a.mulsdRegReg(cache.xmm0, rhs_xmm),
            3 => try a.divsdRegReg(cache.xmm0, rhs_xmm),
            4 => {
                // Exact 0-ULP inline float floor-division (`divsd` + `roundsd(..., 9)`), zero call & zero pin flush!
                try a.divsdRegReg(cache.xmm0, rhs_xmm);
                try a.roundsdRegReg(cache.xmm0, cache.xmm0, 9);
            },
            5 => try a.callLabelPreserveXmm8To11(rtl.fmod_f64),
            6 => try a.callLabelPreserveXmm8To11(rtl.pow_f64),
            else => {},
        }
        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
        return;
    }

    // Direct XMM fast path for float-or-non-int polymorphic arithmetic (`+`, `-`, `*`, `/`, `//`, `%`, `^`) with pure-float result:
    // avoids redundant GPR<->XMM crossings on loop-carried float recurrences and guarded helper calls.
    const kr_is_flt_const = is_kr and ins.c < f.proto.constants.len and f.proto.constants[ins.c].tag == .float;
    const rk_is_flt_const = is_rk and ins.c < f.proto.constants.len and f.proto.constants[ins.c].tag == .float;
    const always_flt_op = (op_id == 3 or op_id == 6);
    const pure_flt_poly = (op_id <= 6) and
        ((pp.lhs_fact.tags & proof.TAG_FLOAT) != 0 or (always_flt_op and (pp.lhs_fact.tags & proof.TAG_INT) != 0)) and
        ((pp.rhs_fact.tags & proof.TAG_FLOAT) != 0 or (always_flt_op and (pp.rhs_fact.tags & proof.TAG_INT) != 0)) and
        (always_flt_op or (pp.lhs_fact.tags & proof.TAG_INT) == 0) and
        (always_flt_op or (pp.rhs_fact.tags & proof.TAG_INT) == 0) and
        pp.res_fact.isPureFloat() and
        (!is_kr or kr_is_flt_const) and
        (!is_rk or rk_is_flt_const);
    if (pure_flt_poly) {
        const slow_fp = try a.preserveLabel();
        const done_fp = try a.preserveLabel();
        if (is_kr) {
            const kl = try a.constF64(@bitCast(f.proto.constants[ins.c].payload.float));
            try a.movsdRegRip(cache.xmm0, kl);
        } else if (pp.lhs_fact.isPureFloat()) {
            try cache.loadRegF64(a, f, fl, ins.b, cache.xmm0, .r10);
        } else if (pp.lhs_fact.isPureInt()) {
            try cache.loadRegVal(a, f, fl, ins.b, .rsi);
            try a.cvtsi2sdRegReg(cache.xmm0, .rsi);
        } else {
            try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
            if ((pp.lhs_fact.tags & proof.TAG_INT) != 0) {
                const lhs_int = try a.preserveLabel();
                const lhs_ok = try a.preserveLabel();
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.ne, lhs_int);
                try a.movqXmmReg(cache.xmm0, .rsi);
                try a.jmp(lhs_ok);
                try a.bindLabel(lhs_int);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, slow_fp);
                try a.cvtsi2sdRegReg(cache.xmm0, .rsi);
                try a.bindLabel(lhs_ok);
            } else {
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.ne, slow_fp);
                try a.movqXmmReg(cache.xmm0, .rsi);
            }
        }
        if (is_rk) {
            const kr = try a.constF64(@bitCast(f.proto.constants[ins.c].payload.float));
            try a.movsdRegRip(cache.xmm1, kr);
        } else {
            const rreg = if (is_kr) ins.b else ins.c;
            if (pp.rhs_fact.isPureFloat()) {
                try cache.loadRegF64(a, f, fl, rreg, cache.xmm1, .r10);
            } else if (pp.rhs_fact.isPureInt()) {
                try cache.loadRegVal(a, f, fl, rreg, .rcx);
                try a.cvtsi2sdRegReg(cache.xmm1, .rcx);
            } else {
                try cache.loadReg(a, f, fl, rreg, .rcx, .r8);
                if ((pp.rhs_fact.tags & proof.TAG_INT) != 0) {
                    const rhs_int = try a.preserveLabel();
                    const rhs_ok = try a.preserveLabel();
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
                    try a.jcc(.ne, rhs_int);
                    try a.movqXmmReg(cache.xmm1, .rcx);
                    try a.jmp(rhs_ok);
                    try a.bindLabel(rhs_int);
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
                    try a.jcc(.ne, slow_fp);
                    try a.cvtsi2sdRegReg(cache.xmm1, .rcx);
                    try a.bindLabel(rhs_ok);
                } else {
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
                    try a.jcc(.ne, slow_fp);
                    try a.movqXmmReg(cache.xmm1, .rcx);
                }
            }
        }
        switch (op_id) {
            0 => try a.addsdRegReg(cache.xmm0, cache.xmm1),
            1 => try a.subsdRegReg(cache.xmm0, cache.xmm1),
            2 => try a.mulsdRegReg(cache.xmm0, cache.xmm1),
            3 => try a.divsdRegReg(cache.xmm0, cache.xmm1),
            4 => {
                try a.divsdRegReg(cache.xmm0, cache.xmm1);
                try a.roundsdRegReg(cache.xmm0, cache.xmm0, 9);
            },
            5 => try a.callLabelPreserveXmm8To11(rtl.fmod_f64),
            6 => blk_pfp: {
                if (is_rk and ins.c < f.proto.constants.len and f.proto.constants[ins.c].tag == .float) {
                    const exp_f = f.proto.constants[ins.c].payload.float;
                    if (exp_f == 0.5 or exp_f == -0.5) {
                        const slow_h = try a.preserveLabel();
                        const done_h = try a.preserveLabel();
                        try a.movqRegXmm(.rax, cache.xmm0);
                        try a.shrRegImm8(.rax, 52);
                        try a.subRegImm32(.rax, 1);
                        try a.cmpRegImm32(.rax, 2045);
                        try a.jcc(.a, slow_h);
                        try a.sqrtsdRegReg(cache.xmm0, cache.xmm0);
                        if (exp_f == -0.5) {
                            const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
                            try a.movsdRegRip(cache.xmm1, k_one);
                            try a.divsdRegReg(cache.xmm1, cache.xmm0);
                            try a.movapsRegReg(cache.xmm0, cache.xmm1);
                        }
                        try a.jmp(done_h);
                        try a.bindLabel(slow_h);
                        try a.callLabelPreserveXmm8To11(rtl.pow_f64);
                        try a.bindLabel(done_h);
                        break :blk_pfp;
                    } else if (exp_f == 2.0 or exp_f == 3.0 or exp_f == 4.0 or exp_f == -1.0 or exp_f == -2.0) {
                        const slow_p = try a.preserveLabel();
                        const done_p = try a.preserveLabel();
                        try a.movqRegXmm(.rax, cache.xmm0);
                        try a.shrRegImm8(.rax, 52);
                        try a.andRegImm32(.rax, 0x7ff);
                        try a.subRegImm32(.rax, 963);
                        try a.cmpRegImm32(.rax, 120);
                        try a.jcc(.a, slow_p);
                        if (exp_f == 2.0) {
                            try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                        } else if (exp_f == 3.0) {
                            try a.movapsRegReg(cache.xmm2, cache.xmm0);
                            try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                            try a.mulsdRegReg(cache.xmm0, cache.xmm2);
                        } else if (exp_f == 4.0) {
                            try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                            try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                        } else if (exp_f == -1.0) {
                            const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
                            try a.movsdRegRip(cache.xmm2, k_one);
                            try a.divsdRegReg(cache.xmm2, cache.xmm0);
                            try a.movapsRegReg(cache.xmm0, cache.xmm2);
                        } else {
                            const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
                            try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                            try a.movsdRegRip(cache.xmm2, k_one);
                            try a.divsdRegReg(cache.xmm2, cache.xmm0);
                            try a.movapsRegReg(cache.xmm0, cache.xmm2);
                        }
                        try a.jmp(done_p);
                        try a.bindLabel(slow_p);
                        try a.callLabelPreserveXmm8To11(rtl.pow_f64);
                        try a.bindLabel(done_p);
                        break :blk_pfp;
                    }
                }
                try a.callLabelPreserveXmm8To11(rtl.pow_f64);
            },
            else => {},
        }
        try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
        try a.jmp(done_fp);

        try a.bindLabel(slow_fp);
        if (is_kr) {
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rsi, .rdx);
            try cache.loadReg(a, f, fl, ins.b, .rcx, .r8);
        } else if (is_rk) {
            try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rcx, .r8);
        } else {
            try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
            try cache.loadReg(a, f, fl, ins.c, .rcx, .r8);
        }
        try a.movRegImm32(.rdi, op_id);
        try a.callLabelPreserveXmm8To11(rtl.poly_arith);
        const ok_fp = try a.preserveLabel();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, ok_fp);
        const div0_fp = try emitFaultStatic(a, rtl, "attempt to perform integer division or modulo by zero", line, f.id);
        const bad_fp = try rtl.addDynTypeFaultStub(a, "attempt to perform arithmetic on a ", " value", line, f.id);
        try a.cmpRegImm32(.r9, 3);
        try a.jcc(.e, div0_fp);
        try a.movRegReg(.rdx, .rax);
        try a.jmp(bad_fp);
        try a.bindLabel(ok_fp);
        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
        try a.bindLabel(done_fp);
        return;
    }

    // General polymorphic arithmetic with inline tag-guarded int/float fast path!
    const poly_rhs_const_i64: ?i64 = if (!is_kr and !is_rk and pp.rhs_fact.const_kind == .int and pp.rhs_fact.isPureInt())
        pp.rhs_fact.const_i64
    else
        null;
    const poly_rhs_fits_i32 = if (poly_rhs_const_i64) |v| (v >= std.math.minInt(i32) and v <= std.math.maxInt(i32)) else false;
    const skip_poly_rhs_load = (poly_rhs_const_i64 != null) and
        (pp.lhs_fact.tags & proof.TAG_INT) != 0 and
        (pp.lhs_fact.tags & proof.TAG_FLOAT) == 0 and
        (pp.rhs_fact.tags & proof.TAG_FLOAT) == 0 and
        ((op_id <= 2 and poly_rhs_fits_i32) or ((op_id == 4 or op_id == 5) and pp.divmod_q_reg == null and poly_rhs_const_i64.? != 0 and poly_rhs_const_i64.? != std.math.minInt(i64)));

    const poly_pow_int_const: ?u32 = blk: {
        if (op_id == 6 and is_rk) {
            const cv = f.proto.constants[ins.c];
            if (cv.tag == .int and cv.payload.int >= 2 and cv.payload.int <= 16) {
                break :blk @intCast(cv.payload.int);
            }
            if (cv.tag == .float) {
                const fv = cv.payload.float;
                if (fv >= 2.0 and fv <= 16.0 and @trunc(fv) == fv) {
                    break :blk @intFromFloat(fv);
                }
            }
        }
        break :blk null;
    };
    const can_inline_pow = (op_id == 6) and !is_kr and (pp.lhs_fact.tags & proof.TAG_FLOAT) != 0 and
        (poly_pow_int_const != null or (pp.rhs_fact.tags & proof.TAG_INT) != 0);
    const can_inline_int = (op_id <= 2 or op_id == 4 or op_id == 5) and (pp.lhs_fact.tags & proof.TAG_INT) != 0 and (pp.rhs_fact.tags & proof.TAG_INT) != 0;
    const lhs_may_num = (pp.lhs_fact.tags & (proof.TAG_INT | proof.TAG_FLOAT)) != 0;
    const rhs_may_num = (pp.rhs_fact.tags & (proof.TAG_INT | proof.TAG_FLOAT)) != 0;
    const can_inline_flt = (op_id <= 3) and lhs_may_num and rhs_may_num and
        (op_id == 3 or (pp.lhs_fact.tags & proof.TAG_FLOAT) != 0 or (pp.rhs_fact.tags & proof.TAG_FLOAT) != 0);
    const skip_poly_rk_flt_const = is_rk and can_inline_flt and !can_inline_int and !can_inline_pow and
        (f.proto.constants[ins.c].tag == .float or f.proto.constants[ins.c].tag == .int);
    const skip_poly_kr_flt_const = is_kr and can_inline_flt and !can_inline_int and !can_inline_pow and
        (f.proto.constants[ins.c].tag == .float or f.proto.constants[ins.c].tag == .int);

    if (is_kr) {
        if (!skip_poly_kr_flt_const) {
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rsi, .rdx);
        }
        try cache.loadReg(a, f, fl, ins.b, .rcx, .r8);
    } else if (is_rk) {
        try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
        if (!skip_poly_rk_flt_const) {
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rcx, .r8);
        }
    } else {
        try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
        if (!skip_poly_rhs_load) {
            try cache.loadReg(a, f, fl, ins.c, .rcx, .r8);
        }
    }

    if (can_inline_int or can_inline_flt or can_inline_pow) {
        const slow_poly = try a.preserveLabel();
        const done_poly = try a.preserveLabel();

        if (can_inline_int) {
            const try_flt = if (can_inline_flt) try a.preserveLabel() else slow_poly;
            if (!pp.lhs_fact.isPureInt()) {
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, try_flt);
            }
            if (!pp.rhs_fact.isPureInt()) {
                try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, try_flt);
            }
            if (op_id == 4 or op_id == 5) {
                if (op_id == 5 and pp.divmod_q_reg != null) {
                    try cache.loadRegVal(a, f, fl, pp.divmod_q_reg.?, .rax);
                    try a.imulRegReg(.rax, .rcx);
                    try a.movRegReg(.r10, .rsi);
                    try a.subRegReg(.r10, .rax);
                    try a.movRegReg(.rax, .r10);
                } else {
                    const poly_kv: ?i64 = if (is_rk and ins.c < f.proto.constants.len and f.proto.constants[ins.c].tag == .int)
                        f.proto.constants[ins.c].payload.int
                    else if (!is_kr and !is_rk and pp.rhs_fact.const_kind == .int and pp.rhs_fact.isPureInt())
                        pp.rhs_fact.const_i64
                    else
                        null;
                    if (poly_kv != null and poly_kv.? != 0 and poly_kv.? != std.math.minInt(i64)) {
                        try a.movRegReg(.rax, .rsi);
                        try emitIntDivModConst(a, op_id == 5, poly_kv.?);
                    } else {
                        try a.testRegReg(.rcx, .rcx);
                        try a.jcc(.e, slow_poly);
                        if (pp.div_rhs_varying) {
                            try a.movRegReg(.rax, .rsi);
                            try emitIntDivModInline(a, op_id == 5);
                        } else {
                            const slow_pdiv = try a.preserveLabel();
                            const done_pdiv = try a.preserveLabel();
                            try a.movRegReg(.rdi, .rsi);
                            try a.movRegReg(.rsi, .rcx);
                            try a.cmpRegMem(.rsi, .r12, Ctx.RECIP_D);
                            try a.jcc(.ne, slow_pdiv);
                            try a.cmpQwordMemImm8(.r12, Ctx.RECIP_KIND, 2);
                            try a.jcc(.ne, slow_pdiv);
                            try a.movRegReg(.r9, .rdi);
                            try a.sarRegImm8(.r9, 63);
                            try a.movRegReg(.rax, .rdi);
                            try a.xorRegReg(.rax, .r9);
                            try a.movRegMem(.r10, .r12, Ctx.RECIP_MAGIC);
                            try a.mulReg(.r10);
                            try a.movRegMem(.rcx, .r12, Ctx.RECIP_SHIFT);
                            try a.movRegReg(.rax, .rdx);
                            try a.shrRegCl(.rax);
                            try a.xorRegReg(.rax, .r9);
                            if (op_id == 5) {
                                try a.movRegReg(.r10, .rax);
                                try a.imulRegReg(.r10, .rsi);
                                try a.movRegReg(.rax, .rdi);
                                try a.subRegReg(.rax, .r10);
                            }
                            try a.jmp(done_pdiv);
                            try a.bindLabel(slow_pdiv);
                            try a.callLabelPreserveXmm8To11(rtl.fdiv_cached_rt);
                            if (op_id == 5) {
                                try a.movRegReg(.rax, .rdx);
                            }
                            try a.bindLabel(done_pdiv);
                        }
                    }
                }
            } else if (skip_poly_rhs_load) {
                const imm32: i32 = @intCast(poly_rhs_const_i64.?);
                switch (op_id) {
                    0 => {
                        try a.movRegReg(.rax, .rsi);
                        try a.addRegImm32(.rax, imm32);
                    },
                    1 => {
                        try a.movRegReg(.rax, .rsi);
                        try a.subRegImm32(.rax, imm32);
                    },
                    2 => try a.imulRegRegImm32(.rax, .rsi, imm32),
                    else => try a.movRegReg(.rax, .rsi),
                }
            } else {
                try a.movRegReg(.rax, .rsi);
                switch (op_id) {
                    0 => try a.addRegReg(.rax, .rcx),
                    1 => try a.subRegReg(.rax, .rcx),
                    2 => try a.imulRegReg(.rax, .rcx),
                    else => {},
                }
            }
            try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.int));
            try a.jmp(done_poly);
            if (can_inline_flt) {
                try a.bindLabel(try_flt);
            }
        }

        const res_in_xmm = can_inline_flt and !can_inline_int and !can_inline_pow and pp.res_fact.isPureFloat();
        if (can_inline_flt) {
            const lhs_may_int = (pp.lhs_fact.tags & proof.TAG_INT) != 0;
            const lhs_may_flt = (pp.lhs_fact.tags & proof.TAG_FLOAT) != 0;
            if (skip_poly_kr_flt_const) {
                const cv = f.proto.constants[ins.c];
                const fbits: u64 = if (cv.tag == .int) @bitCast(@as(f64, @floatFromInt(cv.payload.int))) else @bitCast(cv.payload.float);
                if (rtl.findHoistedF64Const(fbits)) |hx| {
                    try a.movapsRegReg(cache.xmm0, hx);
                } else {
                    try a.movsdRegRip(cache.xmm0, try a.constF64(fbits));
                }
            } else if (pp.lhs_fact.isPureFloat()) {
                try a.movqXmmReg(cache.xmm0, .rsi);
            } else if (pp.lhs_fact.isPureInt()) {
                try a.cvtsi2sdRegReg(cache.xmm0, .rsi);
            } else if (!lhs_may_int) {
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.ne, slow_poly);
                try a.movqXmmReg(cache.xmm0, .rsi);
            } else if (!lhs_may_flt) {
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, slow_poly);
                try a.cvtsi2sdRegReg(cache.xmm0, .rsi);
            } else {
                const lhs_try_int = try a.preserveLabel();
                const lhs_ready = try a.preserveLabel();
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.ne, lhs_try_int);
                try a.movqXmmReg(cache.xmm0, .rsi);
                try a.jmp(lhs_ready);
                try a.bindLabel(lhs_try_int);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, slow_poly);
                try a.cvtsi2sdRegReg(cache.xmm0, .rsi);
                try a.bindLabel(lhs_ready);
            }

            if (skip_poly_rk_flt_const) {
                const cv = f.proto.constants[ins.c];
                const fbits: u64 = if (cv.tag == .int) @bitCast(@as(f64, @floatFromInt(cv.payload.int))) else @bitCast(cv.payload.float);
                if (rtl.findHoistedF64Const(fbits)) |hx| {
                    switch (op_id) {
                        0 => try a.addsdRegReg(cache.xmm0, hx),
                        1 => try a.subsdRegReg(cache.xmm0, hx),
                        2 => try a.mulsdRegReg(cache.xmm0, hx),
                        3 => try a.divsdRegReg(cache.xmm0, hx),
                        else => {},
                    }
                } else {
                    const kl = try a.constF64(fbits);
                    switch (op_id) {
                        0 => try a.addsdRegRip(cache.xmm0, kl),
                        1 => try a.subsdRegRip(cache.xmm0, kl),
                        2 => try a.mulsdRegRip(cache.xmm0, kl),
                        3 => try a.divsdRegRip(cache.xmm0, kl),
                        else => {},
                    }
                }
            } else {
                const rhs_may_int = (pp.rhs_fact.tags & proof.TAG_INT) != 0;
                const rhs_may_flt = (pp.rhs_fact.tags & proof.TAG_FLOAT) != 0;
                if (pp.rhs_fact.isPureFloat()) {
                    try a.movqXmmReg(cache.xmm1, .rcx);
                } else if (pp.rhs_fact.isPureInt()) {
                    try a.cvtsi2sdRegReg(cache.xmm1, .rcx);
                } else if (!rhs_may_int) {
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
                    try a.jcc(.ne, slow_poly);
                    try a.movqXmmReg(cache.xmm1, .rcx);
                } else if (!rhs_may_flt) {
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
                    try a.jcc(.ne, slow_poly);
                    try a.cvtsi2sdRegReg(cache.xmm1, .rcx);
                } else {
                    const rhs_try_int = try a.preserveLabel();
                    const rhs_ready = try a.preserveLabel();
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.float));
                    try a.jcc(.ne, rhs_try_int);
                    try a.movqXmmReg(cache.xmm1, .rcx);
                    try a.jmp(rhs_ready);
                    try a.bindLabel(rhs_try_int);
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
                    try a.jcc(.ne, slow_poly);
                    try a.cvtsi2sdRegReg(cache.xmm1, .rcx);
                    try a.bindLabel(rhs_ready);
                }

                switch (op_id) {
                    0 => try a.addsdRegReg(cache.xmm0, cache.xmm1),
                    1 => try a.subsdRegReg(cache.xmm0, cache.xmm1),
                    2 => try a.mulsdRegReg(cache.xmm0, cache.xmm1),
                    3 => try a.divsdRegReg(cache.xmm0, cache.xmm1),
                    else => {},
                }
            }
            if (!res_in_xmm) {
                try a.movqRegXmm(.rax, cache.xmm0);
                try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
            }
            try a.jmp(done_poly);
        }

        if (can_inline_pow) {
            if (!pp.lhs_fact.isPureFloat()) {
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jcc(.ne, slow_poly);
            }
            if (poly_pow_int_const) |n_pow| {
                // Exact 0-ULP G7 inline small-int constant pow (n in 2..16, e in [963, 1083])
                try a.movRegReg(.rax, .rsi);
                try a.shrRegImm8(.rax, 52);
                try a.andRegImm32(.rax, 0x7ff);
                try a.subRegImm32(.rax, 963);
                try a.cmpRegImm32(.rax, 120);
                try a.jcc(.a, slow_poly);
                try a.movqXmmReg(cache.xmm0, .rsi);
                var rem: u32 = n_pow;
                var has_acc = false;
                while (rem != 0) {
                    if ((rem & 1) != 0) {
                        if (!has_acc) {
                            if (rem != 1) {
                                try a.movapsRegReg(cache.xmm2, cache.xmm0);
                                has_acc = true;
                            }
                        } else {
                            try a.mulsdRegReg(cache.xmm2, cache.xmm0);
                        }
                    }
                    rem >>= 1;
                    if (rem != 0) {
                        try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                    }
                }
                if (has_acc) {
                    try a.movapsRegReg(cache.xmm0, cache.xmm2);
                }
                try a.movqRegXmm(.rax, cache.xmm0);
                try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jmp(done_poly);
            } else {
                // Exact 0-ULP G7 inline dynamic small-int pow (n in 0..16, e in [963, 1083])
                if (!pp.rhs_fact.isPureInt()) {
                    try a.cmpRegImm32(.r8, @backingInt(cfg.ValTag.int));
                    try a.jcc(.ne, slow_poly);
                }
                const dpow_zero = try a.preserveLabel();
                const dpow_loop = try a.preserveLabel();
                const dpow_skip = try a.preserveLabel();
                const dpow_fin = try a.preserveLabel();
                try a.testRegReg(.rcx, .rcx);
                try a.jcc(.e, dpow_zero);
                try a.cmpRegImm32(.rcx, 16);
                try a.jcc(.a, slow_poly);
                try a.movRegReg(.rax, .rsi);
                try a.shrRegImm8(.rax, 52);
                try a.andRegImm32(.rax, 0x7ff);
                try a.subRegImm32(.rax, 963);
                try a.cmpRegImm32(.rax, 120);
                try a.jcc(.a, slow_poly);
                try a.movqXmmReg(cache.xmm0, .rsi);
                try a.movRegReg(.r9, .rcx);
                const k_one = try a.constF64(@bitCast(@as(f64, 1.0)));
                try a.movsdRegRip(cache.xmm2, k_one);
                try a.bindLabel(dpow_loop);
                try a.testRegImm32(.r9, 1);
                try a.jcc(.e, dpow_skip);
                try a.mulsdRegReg(cache.xmm2, cache.xmm0);
                try a.bindLabel(dpow_skip);
                try a.shrRegImm8(.r9, 1);
                try a.jcc(.e, dpow_fin);
                try a.mulsdRegReg(cache.xmm0, cache.xmm0);
                try a.jmp(dpow_loop);
                try a.bindLabel(dpow_fin);
                try a.movqRegXmm(.rax, cache.xmm2);
                try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jmp(done_poly);
                try a.bindLabel(dpow_zero);
                try a.movRegImm64(.rax, @bitCast(@as(f64, 1.0)));
                try a.movRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                try a.jmp(done_poly);
            }
        }

        try a.bindLabel(slow_poly);
        if (skip_poly_rhs_load) {
            try a.movRegImm64(.rcx, poly_rhs_const_i64.?);
            try a.movRegImm32(.r8, @backingInt(cfg.ValTag.int));
        } else if (skip_poly_rk_flt_const) {
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rcx, .r8);
        } else if (skip_poly_kr_flt_const) {
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rsi, .rdx);
        }
        try a.movRegImm32(.rdi, op_id);
        try a.callLabelPreserveXmm8To11(rtl.poly_arith);
        const ok_lbl = try a.preserveLabel();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, ok_lbl);
        const div0_lbl = try emitFaultStatic(a, rtl, "attempt to perform integer division or modulo by zero", line, f.id);
        const bad_arith_lbl = try rtl.addDynTypeFaultStub(a, "attempt to perform arithmetic on a ", " value", line, f.id);
        try a.cmpRegImm32(.r9, 3);
        try a.jcc(.e, div0_lbl);
        try a.movRegReg(.rdx, .rax);
        try a.jmp(bad_arith_lbl);
        try a.bindLabel(ok_lbl);
        if (res_in_xmm) {
            try a.movqXmmReg(cache.xmm0, .rax);
        }
        try a.bindLabel(done_poly);
        if (res_in_xmm) {
            try cache.storeRegF64(a, f, fl, ins.a, cache.xmm0, .r11);
        } else if (pp.res_fact.isPureInt()) {
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
        } else if (pp.res_fact.isPureFloat()) {
            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .float, .r11);
        } else {
            try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
        }
        return;
    }

    try a.movRegImm32(.rdi, op_id);
    try a.callLabelPreserveXmm8To11(rtl.poly_arith);
    const ok_lbl = try a.preserveLabel();
    try a.testRegReg(.r9, .r9);
    try a.jcc(.e, ok_lbl);
    const div0_lbl = try emitFaultStatic(a, rtl, "attempt to perform integer division or modulo by zero", line, f.id);
    const bad_arith_lbl = try rtl.addDynTypeFaultStub(a, "attempt to perform arithmetic on a ", " value", line, f.id);
    try a.cmpRegImm32(.r9, 3);
    try a.jcc(.e, div0_lbl);
    try a.movRegReg(.rdx, .rax);
    try a.jmp(bad_arith_lbl);
    try a.bindLabel(ok_lbl);
    try cache.storeReg(a, f, fl, ins.a, .rax, .rdx, .r11);
}

fn emitBitwise(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    line: u32,
    ins: bc.Instr,
) !void {
    const is_rk = switch (ins.op) {
        .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => true,
        else => false,
    };
    if (pp.binop_mode == .int_fast) {
        if (is_rk) {
            const cv = f.proto.constants[ins.c];
            if (cv.tag == .int) {
                const kv = cv.asInt();
                switch (ins.op) {
                    .band_rk => {
                        if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                            try cache.emitIntImmOpToReg(a, f, fl, ins.a, 3, ins.b, @intCast(kv));
                            return;
                        }
                    },
                    .bxor_rk => {
                        if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                            try cache.emitIntImmOpToReg(a, f, fl, ins.a, 4, ins.b, @intCast(kv));
                            return;
                        }
                    },
                    .shl_rk, .shr_rk => {
                        const is_left = (ins.op == .shl_rk);
                        if (kv >= 64 or kv <= -64) {
                            try a.xorRegReg(.rax, .rax);
                            try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
                        } else if (kv > 0) {
                            const sh: i32 = @intCast(kv);
                            try cache.emitIntImmOpToReg(a, f, fl, ins.a, if (is_left) 5 else 6, ins.b, sh);
                        } else if (kv < 0) {
                            const sh: i32 = @intCast(-kv);
                            try cache.emitIntImmOpToReg(a, f, fl, ins.a, if (is_left) 6 else 5, ins.b, sh);
                        } else {
                            try cache.moveRegTagged(a, f, fl, ins.a, ins.b, .int, .r11);
                        }
                        return;
                    },
                    else => {},
                }
            }
            try cache.loadRegVal(a, f, fl, ins.b, .rax);
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rcx, .rdx);
        } else if (ins.op == .band or ins.op == .bor or ins.op == .bxor) {
            const bit_oid: u8 = switch (ins.op) {
                .band => 3,
                .bor => 4,
                else => 5,
            };
            const lb_reg_opt = cache.findRegGpr(a, f, fl, ins.b);
            const rc_reg_opt = cache.findRegGpr(a, f, fl, ins.c);
            var lhs_r: Reg = undefined;
            var rhs_r: Reg = undefined;
            if (lb_reg_opt) |lr| {
                lhs_r = lr;
                if (rc_reg_opt) |rr| {
                    rhs_r = rr;
                } else {
                    const tmp: Reg = if (lr == .rcx) .r10 else .rcx;
                    try cache.loadRegVal(a, f, fl, ins.c, tmp);
                    rhs_r = tmp;
                }
            } else if (rc_reg_opt) |rr| {
                const tmp: Reg = if (rr == .rax) .r10 else .rax;
                try cache.loadRegVal(a, f, fl, ins.b, tmp);
                lhs_r = tmp;
                rhs_r = rr;
            } else {
                try cache.loadRegVal(a, f, fl, ins.b, .rax);
                try cache.loadRegVal(a, f, fl, ins.c, .rcx);
                lhs_r = .rax;
                rhs_r = .rcx;
            }
            try cache.emitIntOpToReg(
                a,
                f,
                fl,
                ins.a,
                bit_oid,
                lhs_r,
                rhs_r,
                if (lb_reg_opt != null) ins.b else null,
                if (rc_reg_opt != null) ins.c else null,
            );
            return;
        } else if (!f.reg_captured[ins.c] and a.findCachedGpr(ins.c) == null and a.hasEphemeralAt(.rax, fl.regPayloadOff(ins.c)) and ins.b != ins.c) {
            try cache.loadRegVal(a, f, fl, ins.c, .rcx);
            try cache.loadRegVal(a, f, fl, ins.b, .rax);
        } else {
            try cache.loadRegVal(a, f, fl, ins.b, .rax);
            try cache.loadRegVal(a, f, fl, ins.c, .rcx);
        }
    } else {
        const bad_float_lbl = try emitFaultStatic(a, rtl, "number has no integer representation", line, f.id);
        const bad_type_lbl = try rtl.addDynTypeFaultStub(a, "attempt to perform bitwise operation on a ", " value", line, f.id);
        try cache.loadReg(a, f, fl, ins.b, .rax, .rdx);
        try emitToBitInt(a, .rax, .rdx, bad_type_lbl, bad_float_lbl);
        if (is_rk) {
            try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rcx, .r8);
        } else {
            try cache.loadReg(a, f, fl, ins.c, .rcx, .r8);
        }
        try emitToBitInt(a, .rcx, .r8, bad_type_lbl, bad_float_lbl);
    }

    switch (ins.op) {
        .band, .band_rk => try a.andRegReg(.rax, .rcx),
        .bor, .bor_rk => try a.orRegReg(.rax, .rcx),
        .bxor, .bxor_rk => try a.xorRegReg(.rax, .rcx),
        .shl, .shl_rk => try emitLogicalShift(a, true),
        .shr, .shr_rk => try emitLogicalShift(a, false),
        .sar => try emitSar64Branchless(a),
        else => {},
    }
    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .int, .r11);
}

fn emitCmpOp(
    a: *CheckedAsm,
    prog: *const cfg.Program,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    pp: *const plan.PcPlan,
    rtl: *RtLabels,
    line: u32,
    ins: bc.Instr,
) !void {
    const is_negated = (ins.op == .ne or ins.op == .ne_p or ins.op == .ne_s or ins.op == .ne_n);
    const is_swapped = (ins.op == .gt or ins.op == .ge);
    const rel: u32 = switch (ins.op) {
        .eq, .ne, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => 0,
        .lt, .gt => 1,
        .le, .ge => 2,
        else => 0,
    };

    // Fast pure-int path!
    if (pp.lhs_fact.isPureInt() and pp.rhs_fact.isPureInt()) {
        try cache.loadRegVal(a, f, fl, ins.b, .rax);
        switch (ins.op) {
            .eq_n, .ne_n => try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rcx, .rdx),
            else => try cache.loadRegVal(a, f, fl, ins.c, .rcx),
        }
        try a.cmpRegReg(.rax, .rcx);
        const cc: cache.Cond = switch (ins.op) {
            .eq, .eq_n => .e,
            .ne, .ne_n => .ne,
            .lt => .l,
            .le => .le,
            .gt => .g,
            .ge => .ge,
            else => .e,
        };
        try a.setcc(cc, .rax);
        try a.movzxRegReg8(.rax, .rax);
        try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
        return;
    }

    // Load operands (note: gt/ge swap operands so `x > y` evaluates `y < x`, exact Lua 5.4 order!)
    if (is_swapped) {
        try cache.loadReg(a, f, fl, ins.c, .rsi, .rdx);
        try cache.loadReg(a, f, fl, ins.b, .rcx, .r8);
    } else {
        try cache.loadReg(a, f, fl, ins.b, .rsi, .rdx);
        switch (ins.op) {
            .eq_p, .ne_p => {
                const pr: bc.Prim = @fromBackingInt(@intCast(ins.c));
                switch (pr) {
                    .nil => {
                        try a.xorRegReg(.rcx, .rcx);
                        try a.xorRegReg(.r8, .r8);
                    },
                    .false => {
                        try a.xorRegReg(.rcx, .rcx);
                        try a.movRegImm32(.r8, @backingInt(cfg.ValTag.boolean));
                    },
                    .true => {
                        try a.movRegImm32(.rcx, 1);
                        try a.movRegImm32(.r8, @backingInt(cfg.ValTag.boolean));
                    },
                }
            },
            .eq_s, .ne_s, .eq_n, .ne_n => try emitLoadConstInto(a, prog, f.proto, rtl, ins.c, .rcx, .r8),
            else => try cache.loadReg(a, f, fl, ins.c, .rcx, .r8),
        }
    }
    try a.movRegImm32(.rdi, rel);
    try a.callLabelPreserveXmm8To11(rtl.poly_cmp);
    if (rel != 0) {
        const cmp_ok = try a.preserveLabel();
        try a.testRegReg(.r9, .r9);
        try a.jcc(.e, cmp_ok);
        try a.movRegReg(.rdi, .rdx);
        try a.movRegReg(.rsi, .r8);
        const bad_cmp = try rtl.addCmpFaultStub(a, line, f.id);
        try a.jmp(bad_cmp);
        try a.bindLabel(cmp_ok);
    }
    if (is_negated) {
        try a.xorRegImm32(.rax, 1);
    }
    try cache.storeRegTagged(a, f, fl, ins.a, .rax, .boolean, .r11);
}
