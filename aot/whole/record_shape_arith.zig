//! Unboxed integer/float/bitwise arithmetic and exact constant-divisor
//! strength reduction for closed-shape record programs.
//! Strict IEEE binary64: no floating-point reassociation; exact Lua 5.4
//! two's-complement wrapping, floor division/modulo, and runtime faults.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const arith = @import("cli_arith.zig");
const Bodies = @import("cli_arith_ops.zig").Bodies;
const num = @import("cli_number.zig");
const q = @import("record_shape_proof.zig");
const A = x.Assembler;

pub const Magic = struct {
    mult: u64,
    shift: u6,
};

/// Exact unsigned reciprocal for `0 <= x <= INT64_MAX` and non-power-of-2 `3 <= d <= 2^62`:
/// `(x * mult) >> (64 + shift) == x / d` with zero overflow and zero fixup.
pub fn computeMagic(d: u64) Magic {
    std.debug.assert(d >= 3 and (d & (d - 1)) != 0 and d <= (@as(u64, 1) << 62));
    const sh: u6 = @intCast(63 - @clz(d - 1));
    const pow: u128 = @as(u128, 1) << @as(u7, @intCast(64 + @as(u8, sh)));
    const q_val: u128 = (pow / @as(u128, d)) + 1;
    std.debug.assert(q_val <= std.math.maxInt(u64));
    return .{ .mult = @intCast(q_val), .shift = sh };
}

fn loadOperand(a: *A, val_reg: x.Reg, tag_reg: ?x.Reg, slot: i32, constant: ?num.Fact) !void {
    if (constant) |k| {
        switch (k) {
            .integer => |v| {
                try a.movRegImm64(val_reg, v);
                if (tag_reg) |tr| try a.movRegImm32(tr, 1);
            },
            .float => |bits| {
                try a.movRegImm64(val_reg, @bitCast(bits));
                if (tag_reg) |tr| try a.movRegImm32(tr, 2);
            },
            .nil => {
                try a.xorRegReg(val_reg, val_reg);
                if (tag_reg) |tr| try a.xorRegReg(tr, tr);
            },
            .boolean => |bv| {
                try a.movRegImm32(val_reg, @intFromBool(bv));
                if (tag_reg) |tr| try a.movRegImm32(tr, 3);
            },
            else => unreachable,
        }
    } else {
        try a.movRegMem(val_reg, .rbp, slot);
        if (tag_reg) |tr| try a.movRegMem(tr, .rbp, slot + 8);
    }
}

fn storeScalar(a: *A, dst: i32, val_reg: x.Reg, tag: i32) !void {
    try a.movMemReg(.rbp, dst, val_reg);
    try a.movMemImm32(.rbp, dst + 8, tag);
}

fn kindOf(mask: u8) arith.Kind {
    return switch (mask) {
        q.int => .integer,
        q.float => .float,
        else => .dynamic,
    };
}

fn codeOf(op: bc.OpCode) arith.Code {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .idiv => .idiv,
        .mod => .mod,
        else => unreachable,
    };
}

/// Emit `dst = lhs op rhs` for binary arithmetic or bitwise op at `pc`.
pub fn emitBinary(
    a: *A,
    bodies: *Bodies,
    plan: *const q.Plan,
    pc: u32,
) !void {
    const p = plan.graph.p;
    const i = p.code[pc];
    const n = plan.graph.nodes[pc];
    const form = bc.arithFormOf(i.op).?;
    const dst = plan.reg(i.a);
    const line = plan.info[pc].line;

    const k_fact: ?num.Fact = if (form.shape != .rr) num.known(p.constants[i.c], i.c) else null;
    const lhs_const: ?num.Fact = if (form.shape == .kr) k_fact else null;
    const rhs_const: ?num.Fact = if (form.shape == .rk) k_fact else null;
    const lhs_slot: i32 = plan.reg(i.b);
    const rhs_slot: i32 = if (form.shape == .kr) plan.reg(i.b) else plan.reg(i.c);

    const lhs_f = if (form.shape == .kr) q.Fact.constant(k_fact.?, p) catch unreachable else plan.values[n.b];
    const rhs_f = if (form.shape == .rk) q.Fact.constant(k_fact.?, p) catch unreachable else if (form.shape == .kr) plan.values[n.b] else plan.values[n.c];

    // Bitwise operators: band, bor, bxor, shl, shr, sar (pure int64 or runtime check).
    switch (form.base) {
        .band, .bor, .bxor, .shl, .shr, .sar => {
            try emitBitwise(a, bodies, form.base, dst, lhs_slot, lhs_const, lhs_f, rhs_slot, rhs_const, rhs_f, line);
            return;
        },
        else => {},
    }

    // Pure integer fast path (inline x86-64, zero helper calls!).
    if (form.base != .div and lhs_f.mask == q.int and rhs_f.mask == q.int) {
        try emitPureInt(a, bodies, form.base, dst, lhs_slot, lhs_const, lhs_f, rhs_slot, rhs_const, rhs_f, line);
        return;
    }

    // Pure float fast path (strict IEEE binary64 inline SSE2!).
    if ((form.base == .add or form.base == .sub or form.base == .mul or form.base == .div) and
        (lhs_f.mask == q.float or lhs_f.mask == q.int) and
        (rhs_f.mask == q.float or rhs_f.mask == q.int) and
        (form.base == .div or lhs_f.mask == q.float or rhs_f.mask == q.float))
    {
        try loadOperand(a, .rsi, null, lhs_slot, lhs_const);
        try loadOperand(a, .rcx, null, rhs_slot, rhs_const);
        if (lhs_f.mask == q.int) try a.cvtsi2sdRegReg(x.xmm0, .rsi) else try a.movqXmmReg(x.xmm0, .rsi);
        if (rhs_f.mask == q.int) try a.cvtsi2sdRegReg(x.xmm1, .rcx) else try a.movqXmmReg(x.xmm1, .rcx);
        switch (form.base) {
            .add => try a.addsdRegReg(x.xmm0, x.xmm1),
            .sub => try a.subsdRegReg(x.xmm0, x.xmm1),
            .mul => try a.mulsdRegReg(x.xmm0, x.xmm1),
            .div => try a.divsdRegReg(x.xmm0, x.xmm1),
            else => unreachable,
        }
        try a.movsdMemReg(.rbp, dst, x.xmm0);
        try a.movMemImm32(.rbp, dst + 8, 2);
        return;
    }

    // Dynamic / optional / mixed fallback via sealed cli_arith_ops.Bodies.
    // Explicitly check tag == 3 (boolean) before calling Bodies (which checks nil < 1 and float > 1).
    try loadOperand(a, .rsi, .rdx, lhs_slot, lhs_const);
    try loadOperand(a, .rcx, .r8, rhs_slot, rhs_const);
    try a.movRegImm32(.r11, line);
    if ((lhs_f.mask & q.boolean) != 0) {
        try a.cmpRegImm32(.rdx, 3);
        try a.jcc(.e, try bodies.faults.edge(a, .boolean));
    }
    if ((rhs_f.mask & q.boolean) != 0) {
        try a.cmpRegImm32(.r8, 3);
        try a.jcc(.e, try bodies.faults.edge(a, .boolean));
    }
    try bodies.call(a, .{
        .code = codeOf(form.base),
        .left = .{ .kind = kindOf(lhs_f.mask) },
        .right = .{ .kind = kindOf(rhs_f.mask) },
        .line = line,
    });
    try a.movMemReg(.rbp, dst, .rax);
    try a.movMemReg(.rbp, dst + 8, .rdx);
}

fn emitPureInt(
    a: *A,
    bodies: *Bodies,
    op: bc.OpCode,
    dst: i32,
    lhs_slot: i32,
    lhs_const: ?num.Fact,
    lhs_f: q.Fact,
    rhs_slot: i32,
    rhs_const: ?num.Fact,
    rhs_f: q.Fact,
    line: u32,
) !void {
    try loadOperand(a, .rax, null, lhs_slot, lhs_const);
    switch (op) {
        .add => {
            if (rhs_f.exact) |k| {
                if (k >= std.math.minInt(i32) and k <= std.math.maxInt(i32)) {
                    try a.addRegImm32(.rax, @intCast(k));
                } else {
                    try a.movRegImm64(.rcx, k);
                    try a.addRegReg(.rax, .rcx);
                }
            } else {
                try loadOperand(a, .rcx, null, rhs_slot, rhs_const);
                try a.addRegReg(.rax, .rcx);
            }
            try storeScalar(a, dst, .rax, 1);
            return;
        },
        .sub => {
            if (rhs_f.exact) |k| {
                if (k >= std.math.minInt(i32) and k <= std.math.maxInt(i32)) {
                    try a.subRegImm32(.rax, @intCast(k));
                } else {
                    try a.movRegImm64(.rcx, k);
                    try a.subRegReg(.rax, .rcx);
                }
            } else {
                try loadOperand(a, .rcx, null, rhs_slot, rhs_const);
                try a.subRegReg(.rax, .rcx);
            }
            try storeScalar(a, dst, .rax, 1);
            return;
        },
        .mul => {
            if (rhs_f.exact) |k| {
                if (k == 2) {
                    try a.addRegReg(.rax, .rax);
                } else if (k > 0 and (@as(u64, @intCast(k)) & (@as(u64, @intCast(k)) - 1)) == 0) {
                    try a.shlRegImm8(.rax, @intCast(@ctz(@as(u64, @intCast(k)))));
                } else if (k >= std.math.minInt(i32) and k <= std.math.maxInt(i32)) {
                    try a.imulRegRegImm32(.rax, .rax, @intCast(k));
                } else {
                    try a.movRegImm64(.rcx, k);
                    try a.imulRegReg(.rax, .rcx);
                }
            } else {
                try loadOperand(a, .rcx, null, rhs_slot, rhs_const);
                try a.imulRegReg(.rax, .rcx);
            }
            try storeScalar(a, dst, .rax, 1);
            return;
        },
        .idiv, .mod => {
            if (rhs_f.exact) |k| {
                if (k == 1) {
                    if (op == .mod) try a.xorRegReg(.rax, .rax);
                    try storeScalar(a, dst, .rax, 1);
                    return;
                }
                if (k > 0) {
                    const uk: u64 = @intCast(k);
                    if ((uk & (uk - 1)) == 0) {
                        // Power-of-2 floor div/mod: exact for ALL signed i64!
                        if (op == .idiv) {
                            try a.sarRegImm8(.rax, @intCast(@ctz(uk)));
                        } else if (uk - 1 <= std.math.maxInt(i32)) {
                            try a.andRegImm32(.rax, @intCast(uk - 1));
                        } else {
                            try a.movRegImm64(.rcx, @intCast(uk - 1));
                            try a.andRegReg(.rax, .rcx);
                        }
                        try storeScalar(a, dst, .rax, 1);
                        return;
                    }
                    if (lhs_f.minimum() >= 0 and uk <= (@as(u64, 1) << 62)) {
                        // Nonnegative exact Granlund-Montgomery reciprocal (zero idiv!).
                        const m = computeMagic(uk);
                        try a.movRegReg(.r9, .rax);
                        try a.movRegImm64(.rcx, @bitCast(m.mult));
                        try rt.raw(a, &.{ 0x48, 0xf7, 0xe1 }); // mul rcx (rdx:rax = rax * rcx)
                        if (m.shift != 0) try a.shrRegImm8(.rdx, m.shift);
                        if (op == .idiv) {
                            try storeScalar(a, dst, .rdx, 1);
                        } else {
                            if (k <= std.math.maxInt(i32)) {
                                try a.imulRegRegImm32(.rdx, .rdx, @intCast(k));
                            } else {
                                try a.movRegImm64(.rcx, k);
                                try a.imulRegReg(.rdx, .rcx);
                            }
                            try a.subRegReg(.r9, .rdx);
                            try storeScalar(a, dst, .r9, 1);
                        }
                        return;
                    }
                }
            }
            // General signed floor div/mod via sealed Bodies.
            try a.movRegReg(.rsi, .rax);
            try loadOperand(a, .rcx, null, rhs_slot, rhs_const);
            try a.movRegImm32(.r11, line);
            try bodies.call(a, .{
                .code = codeOf(op),
                .left = .{ .kind = .integer },
                .right = .{ .kind = .integer },
                .line = line,
            });
            try storeScalar(a, dst, .rax, 1);
            return;
        },
        else => unreachable,
    }
}

fn emitBitwise(
    a: *A,
    bodies: *Bodies,
    op: bc.OpCode,
    dst: i32,
    lhs_slot: i32,
    lhs_const: ?num.Fact,
    lhs_f: q.Fact,
    rhs_slot: i32,
    rhs_const: ?num.Fact,
    rhs_f: q.Fact,
    line: u32,
) !void {
    try loadOperand(a, .rax, if (lhs_f.mask != q.int) .rdx else null, lhs_slot, lhs_const);
    try loadOperand(a, .rcx, if (rhs_f.mask != q.int) .r8 else null, rhs_slot, rhs_const);
    if (lhs_f.mask != q.int) {
        try a.movRegImm32(.r11, line);
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, try bodies.faults.edge(a, .nil));
        if ((lhs_f.mask & q.boolean) != 0) {
            try a.cmpRegImm32(.rdx, 3);
            try a.jcc(.e, try bodies.faults.edge(a, .boolean));
        }
    }
    if (rhs_f.mask != q.int) {
        try a.movRegImm32(.r11, line);
        try a.cmpRegImm32(.r8, 0);
        try a.jcc(.e, try bodies.faults.edge(a, .nil));
        if ((rhs_f.mask & q.boolean) != 0) {
            try a.cmpRegImm32(.r8, 3);
            try a.jcc(.e, try bodies.faults.edge(a, .boolean));
        }
    }
    switch (op) {
        .band => try a.andRegReg(.rax, .rcx),
        .bor => try a.orRegReg(.rax, .rcx),
        .bxor => try a.xorRegReg(.rax, .rcx),
        .shl, .shr, .sar => {
            if (rhs_f.exact) |k| {
                if (k >= 0 and k < 64) {
                    const sh: u8 = @intCast(k);
                    if (sh != 0) switch (op) {
                        .shl => try a.shlRegImm8(.rax, sh),
                        .shr => try a.shrRegImm8(.rax, sh),
                        .sar => try a.sarRegImm8(.rax, sh),
                        else => unreachable,
                    };
                } else if (k >= 64) {
                    if (op == .sar) try a.sarRegImm8(.rax, 63) else try a.xorRegReg(.rax, .rax);
                } else {
                    // Negative shift reverses direction in Lua 5.4.
                    const nk: i64 = -%k;
                    if (nk < 64) {
                        const sh: u8 = @intCast(nk);
                        switch (op) {
                            .shl => try a.shrRegImm8(.rax, sh),
                            .shr, .sar => try a.shlRegImm8(.rax, sh),
                            else => unreachable,
                        }
                    } else try a.xorRegReg(.rax, .rax);
                }
            } else {
                // Dynamic shift with Lua 5.4 >=64 zeroing and negative-shift reversal.
                const done = try a.label();
                const neg_sh = try a.label();
                const zero_res = try a.label();
                try a.cmpRegImm32(.rcx, 0);
                try a.jcc(.l, neg_sh);
                try a.cmpRegImm32(.rcx, 64);
                try a.jcc(.ge, zero_res);
                switch (op) {
                    .shl => try a.shlRegCl(.rax),
                    .shr => try a.shrRegCl(.rax),
                    .sar => try a.sarRegCl(.rax),
                    else => unreachable,
                }
                try a.jmp(done);
                a.bind(neg_sh);
                try a.negReg(.rcx);
                try a.cmpRegImm32(.rcx, 64);
                try a.jcc(.ge, zero_res);
                switch (op) {
                    .shl => try a.shrRegCl(.rax),
                    .shr, .sar => try a.shlRegCl(.rax),
                    else => unreachable,
                }
                try a.jmp(done);
                a.bind(zero_res);
                if (op == .sar) try a.sarRegImm8(.rax, 63) else try a.xorRegReg(.rax, .rax);
                a.bind(done);
            }
        },
        else => unreachable,
    }
    try storeScalar(a, dst, .rax, 1);
}
