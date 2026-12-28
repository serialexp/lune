//! Instruction selection from solved facts, independent of loop shape.
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
fn integer(v: V, o: ir.Operand, scratch: x.Reg) !x.Reg {
    if (o == .reg) {
        if (v.homes[o.reg]) |r| return r;
        try v.read(o.reg, scratch);
    } else try v.a.movRegImm64(scratch, o.int);
    return scratch;
}
fn floating(v: V, o: ir.Operand, k: ir.Kind, scratch: x.Reg) !x.Reg {
    if (o == .reg) {
        if (k == .int) try v.a.cvtsi2sdRegReg(scratch, try integer(v, o, .rax)) else if (v.xmm[o.reg]) |r| return r else if (v.homes[o.reg]) |r| try v.a.movqXmmReg(scratch, r) else try v.a.movsdRegMem(scratch, .rbp, V.offset(o.reg));
    } else {
        const n: f64 = if (o == .int) @floatFromInt(o.int) else o.float;
        try v.a.movsdRegRip(scratch, try v.a.constF64(@bitCast(n)));
    }
    return scratch;
}
fn putFloat(v: V, id: ir.Id, r: x.Reg, same: bool) !void {
    if (v.xmm[id]) |home| {
        if (home != r) try v.a.movapsRegReg(home, r);
    } else if (v.homes[id]) |home| try v.a.movqRegXmm(home, r) else try v.a.movsdMemReg(.rbp, V.offset(id), r);
    if (!same) try v.tag(id, 2);
}
pub fn emit(v: V, ins: ir.Inst) !bool {
    const a = v.a;
    if (ins == .copy) {
        const c = ins.copy;
        if (c.kind == .float) try putFloat(v, c.dst, try floating(v, c.src, .float, x.xmm0), c.same_tag) else if (c.kind == .int) {
            try v.write(c.dst, try integer(v, c.src, .rax));
            if (!c.same_tag) try v.tag(c.dst, 1);
        } else return false;
        return true;
    }
    if (ins != .binary) return false;
    const b = ins.binary;
    if (b.op != .add and b.op != .mul and b.op != .sub and b.op != .div) return false;
    if ((b.left != .float and b.left != .int) or (b.right != .float and b.right != .int)) return false;
    if (b.left == .int and b.right == .int and b.op != .div) {
        const lhs = try integer(v, b.x, .rax);
        const dst = if (b.y == .reg and b.y.reg == b.dst and (b.x != .reg or b.x.reg != b.dst)) x.Reg.rax else v.homes[b.dst] orelse x.Reg.rax;
        if (dst != lhs) try a.movRegReg(dst, lhs);
        if (b.y == .int and b.y.int >= -2147483648 and b.y.int <= 2147483647) {
            const k: i32 = @intCast(b.y.int);
            switch (b.op) {
                .add => try a.addRegImm32(dst, k),
                .sub => try a.subRegImm32(dst, k),
                .mul => try a.imulRegRegImm32(dst, dst, k),
                else => unreachable,
            }
        } else {
            const rhs = try integer(v, b.y, .rcx);
            switch (b.op) {
                .add => try a.addRegReg(dst, rhs),
                .sub => try a.subRegReg(dst, rhs),
                .mul => try a.imulRegReg(dst, rhs),
                else => unreachable,
            }
        }
        if (v.homes[b.dst] != dst) try v.write(b.dst, dst);
        if (!b.same_tag) try v.tag(b.dst, 1);
    } else {
        const lhs = try floating(v, b.x, b.left, x.xmm0);
        const rhs = try floating(v, b.y, b.right, x.xmm1);
        var dst = v.xmm[b.dst] orelse x.xmm0;
        if (dst == rhs and dst != lhs) dst = x.xmm0;
        if (dst != lhs) try a.movapsRegReg(dst, lhs);
        switch (b.op) {
            .add => try a.addsdRegReg(dst, rhs),
            .sub => try a.subsdRegReg(dst, rhs),
            .mul => try a.mulsdRegReg(dst, rhs),
            .div => try a.divsdRegReg(dst, rhs),
            else => unreachable,
        }
        try putFloat(v, b.dst, dst, b.same_tag);
    }
    return true;
}
pub fn branch(v: V, c: anytype, yes: x.Label, no: x.Label, fallthrough: bool) !bool {
    const a = v.a;
    // A dynamic numeric arm still gets an integer compare when its tag
    // agrees. The mixed path must preserve integers above 2^53 exactly.
    const mixed = (c.left == .numeric and c.right == .int) or (c.left == .int and c.right == .numeric);
    if (mixed) {
        const fast = try a.label();
        const id = if (c.left == .numeric) c.x.reg else c.y.reg;
        try a.cmpQwordMemImm32(.rbp, V.offset(id) + 8, 1);
        try a.jcc(.e, fast);
        try v.binary(c.op, c.x, c.y, null);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.ne, yes);
        try a.jmp(no);
        a.bind(fast);
    }
    const fp = c.left == .float and c.right == .float;
    if (fp) {
        const l = try floating(v, c.x, .float, x.xmm0);
        const r = try floating(v, c.y, .float, x.xmm1);
        try a.ucomisdRegReg(l, r);
        try a.jcc(.p, no);
    } else if (mixed or (c.left == .int and c.right == .int)) {
        const l = try integer(v, c.x, .rax);
        const r = try integer(v, c.y, .rcx);
        try a.cmpRegReg(l, r);
    } else return false;
    const cc: x.Cond = switch (c.op) {
        .eq => .e,
        .lt => if (fp) .b else .l,
        .le => if (fp) .be else .le,
        .gt => if (fp) .a else .g,
        .ge => if (fp) .ae else .ge,
        else => unreachable,
    };
    if (fallthrough) try a.jcc(@fromBackingInt(@backingInt(cc) ^ 1), no) else {
        try a.jcc(cc, yes);
        try a.jmp(no);
    }
    return true;
}
