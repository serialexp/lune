//! Integer induction never promotes when only the limit is a float. Convert
//! the private limit once, towards the inside of the inclusive range. Keep
//! overflow as a separate exit even when the bound is an integer extreme.
const x = @import("../../src/x64.zig");
const ir = @import("ir.zig");
const V = @import("machine.zig").ValueCode;
pub fn emit(v: V, term: ir.Term, labels: []const x.Label, next: usize, zero: x.Label) !void {
    const c = term.counted;
    const a = v.a;
    const r = c.base;
    const done = labels[c.done];
    const idx = v.homes[r] orelse x.Reg.rax;
    const limit = v.homes[r + 1] orelse x.Reg.rcx;
    const step = v.homes[r + 2] orelse x.Reg.rdx;
    if (v.homes[r] == null) try v.read(r, idx);
    if (v.homes[r + 1] == null) try v.read(r + 1, limit);
    if (v.homes[r + 2] == null) try v.read(r + 2, step);
    if (!c.advance) {
        const ready = try a.label();
        const negative = try a.label();
        const convert = try a.label();
        const clamp = try a.label();
        try a.cmpRegImm32(step, 0);
        try a.jcc(.e, zero);
        try a.cmpQwordMemImm32(.rbp, V.offset(r + 1) + 8, 1);
        try a.jcc(.e, ready);
        try a.movqXmmReg(x.xmm0, limit);
        try a.movRegImm64(.r10, 0x43e0000000000000);
        try a.movqXmmReg(x.xmm1, .r10);
        try a.movRegImm64(.r10, @bitCast(@as(u64, 0xc3e0000000000000)));
        try a.movqXmmReg(x.xmm2, .r10);
        try a.cmpRegImm32(step, 0);
        try a.jcc(.l, negative);
        try a.ucomisdRegReg(x.xmm0, x.xmm2);
        try a.jcc(.b, done);
        try a.ucomisdRegReg(x.xmm0, x.xmm1);
        try a.jcc(.ae, clamp);
        try a.code.appendSlice(a.gpa, &.{ 0x66, 0x0f, 0x3a, 0x0b, 0xc0, 1 });
        try a.jmp(convert);
        a.bind(negative);
        try a.ucomisdRegReg(x.xmm0, x.xmm1);
        try a.jcc(.p, done);
        try a.jcc(.ae, done);
        try a.code.appendSlice(a.gpa, &.{ 0x66, 0x0f, 0x3a, 0x0b, 0xc0, 2 });
        a.bind(convert);
        try a.cvttsd2siRegReg(limit, x.xmm0);
        const save = try a.label();
        try a.jmp(save);
        a.bind(clamp);
        try a.movRegImm64(limit, 0x7fffffffffffffff);
        a.bind(save);
        if (v.homes[r + 1] == null) try v.write(r + 1, limit);
        a.bind(ready);
        try v.tag(r + 3, 1);
    } else {
        try a.addRegReg(idx, step);
        try a.jcc(.o, done);
        if (v.homes[r] == null) try v.write(r, idx);
    }
    if (c.step) |s| {
        try a.cmpRegReg(idx, limit);
        try a.jcc(if (s > 0) .g else .l, done);
    } else {
        const negative = try a.label();
        const within = try a.label();
        try a.cmpRegImm32(step, 0);
        try a.jcc(.l, negative);
        try a.cmpRegReg(idx, limit);
        try a.jcc(.g, done);
        try a.jmp(within);
        a.bind(negative);
        try a.cmpRegReg(idx, limit);
        try a.jcc(.l, done);
        a.bind(within);
    }
    try v.write(r + 3, idx);
    if (c.body != next) try a.jmp(labels[c.body]);
}
