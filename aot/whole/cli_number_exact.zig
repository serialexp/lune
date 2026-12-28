//! Exact rounding recovery. Two length-prefixed 48-limb integers hold
//! N/D * 2^r15. 800 significant digits exceed the 768 of every binary64
//! midpoint. At most 2660 mantissa bits or 1123 powers of five, then
//! alignment to the larger bit length and one extra remainder bit.
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;
const L = x.Label;
pub const save = [_]x.Reg{ .rbp, .rbx, .r12, .r13, .r14, .r15 };
pub const frame = 840;
pub const sign = 784;
pub const sticky = 792;
pub const point = 800;
pub const any = 808;
pub const start = 816;
pub const base = 824;
pub const limit = 832;
pub const Labels = struct {
    restart: L,
    invalid: L,
    mul: L,
    bits: L,
    compare: L,
    result: L,
    zero: L,
    inf: L,
    fives: L,
    pack: L,
    up: L,
    pub fn init(a: *A) !Labels {
        var l: Labels = undefined;
        inline for (@typeInfo(Labels).@"struct".field_names) |n| @field(l, n) = try a.label();
        return l;
    }
};
fn multiply(a: *A, l: Labels) !void {
    try a.xorRegReg(.rcx, .rcx);
    try rt.call(a, l.mul);
}
fn helpers(a: *A, l: Labels) !void {
    const loop = try a.label();
    const done = try a.label();
    const high = try a.label();
    a.bind(l.mul);
    try a.movRegMem(.r8, .rdi, 0);
    try a.xorRegReg(.r9, .r9);
    a.bind(loop);
    try a.loadRegMemSib(.rax, .rdi, .r9, 8, false, 8);
    try rt.raw(a, &.{ 0x48, 0xf7, 0xe6 }); // mul rsi
    try a.addRegReg(.rax, .rcx);
    try rt.raw(a, &.{ 0x48, 0x83, 0xd2, 0 }); // adc rdx,0
    try a.storeMemSibReg(.rdi, .r9, 8, 8, .rax);
    try a.movRegReg(.rcx, .rdx);
    try a.incReg(.r9);
    try a.cmpRegReg(.r9, .r8);
    try a.jcc(.b, loop);
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, done);
    try a.storeMemSibReg(.rdi, .r8, 8, 8, .rcx);
    try a.incMemQword(.rdi, 0);
    a.bind(done);
    try a.ret();
    a.bind(l.bits);
    try a.movRegMem(.rax, .rdi, 0);
    try a.loadRegMemSib(.rcx, .rdi, .rax, 8, false, 0);
    try rt.raw(a, &.{ 0xf3, 0x48, 0x0f, 0xbd, 0xc9 }); // lzcnt rcx,rcx
    try a.shlRegImm8(.rax, 6);
    try a.subRegReg(.rax, .rcx);
    try a.ret();
    a.bind(l.compare);
    try a.movRegMem(.rcx, .rbp, 0);
    try a.cmpRegMem(.rcx, .r12, 0);
    try a.jcc(.ne, done);
    a.bind(high);
    try a.loadRegMemSib(.rax, .rbp, .rcx, 8, false, 0);
    try a.loadRegMemSib(.rdx, .r12, .rcx, 8, false, 0);
    try a.cmpRegReg(.rax, .rdx);
    try a.jcc(.ne, done);
    try a.subRegImm32(.rcx, 1);
    try a.jcc(.ne, high);
    try a.ret();
}
fn scale(a: *A, l: Labels, normal: L) !void {
    const pow = try a.label();
    const rest = try a.label();
    const five = try a.label();
    a.bind(l.fives);
    try a.movRegReg(.rdi, .rbp);
    try a.movRegReg(.rbx, .r15);
    try a.cmpRegImm32(.rbx, 0);
    try a.jcc(.ge, pow);
    try a.movRegReg(.rdi, .r12);
    try a.negReg(.rbx);
    a.bind(pow);
    try a.cmpRegImm32(.rbx, 27);
    try a.jcc(.b, rest);
    try a.movRegImm64(.rsi, 7450580596923828125);
    try multiply(a, l);
    try a.subRegImm32(.rbx, 27);
    try a.jmp(pow);
    a.bind(rest);
    try a.movRegImm32(.rsi, 1);
    try a.cmpRegImm32(.rbx, 0);
    try a.jcc(.e, normal);
    a.bind(five);
    try a.leaRegMemSib(.rsi, .rsi, .rsi, 4, 0);
    try a.subRegImm32(.rbx, 1);
    try a.jcc(.ne, five);
    try multiply(a, l);
}
fn normalize(a: *A, l: Labels) !void {
    const shift = try a.label();
    const partial = try a.label();
    const quotient = try a.label();
    try a.movRegReg(.rdi, .rbp);
    try rt.call(a, l.bits);
    try a.movRegReg(.rbx, .rax);
    try a.movRegReg(.rdi, .r12);
    try rt.call(a, l.bits);
    try a.subRegReg(.rbx, .rax);
    try a.addRegReg(.r15, .rbx);
    try a.cmpRegImm32(.rbx, 0);
    try a.jcc(.ge, shift);
    try a.movRegReg(.rdi, .rbp);
    try a.negReg(.rbx);
    a.bind(shift);
    try a.cmpRegImm32(.rbx, 63);
    try a.jcc(.b, partial);
    try a.movRegImm64(.rsi, -9223372036854775808);
    try multiply(a, l);
    try a.subRegImm32(.rbx, 63);
    try a.jmp(shift);
    a.bind(partial);
    try a.movRegImm32(.rsi, 1);
    try a.movRegReg(.rcx, .rbx);
    try a.shlRegCl(.rsi);
    try multiply(a, l);
    try rt.call(a, l.compare);
    try a.jcc(.ae, quotient);
    try a.movRegReg(.rdi, .rbp);
    try a.movRegImm32(.rsi, 2);
    try multiply(a, l);
    try a.subRegImm32(.r15, 1);
    a.bind(quotient);
    try a.cmpRegImm32(.r15, 1023);
    try a.jcc(.g, l.inf);
    try a.cmpRegImm32(.r15, -1075);
    try a.jcc(.l, l.zero);
}
fn divide(a: *A, l: Labels) !void {
    const bit = try a.label();
    const sub = try a.label();
    const shrink = try a.label();
    const double = try a.label();
    const round = try a.label();
    try a.movRegReg(.rbx, .r15);
    try a.addRegImm32(.rbx, 1075);
    try a.movRegImm32(.rax, 53);
    try a.cmpRegReg(.rbx, .rax);
    try a.cmovccRegReg(.a, .rbx, .rax);
    try a.xorRegReg(.r13, .r13);
    try a.cmpRegImm32(.rbx, 0);
    try a.jcc(.e, round);
    a.bind(bit);
    try a.addRegReg(.r13, .r13);
    try rt.call(a, l.compare);
    try a.jcc(.b, double);
    try a.incReg(.r13);
    try a.movRegMem(.r8, .rbp, 0);
    try a.movRegMem(.r9, .r12, 0);
    try a.xorRegReg(.rcx, .rcx);
    a.bind(sub);
    try a.loadRegMemSib(.rax, .r12, .rcx, 8, false, 8);
    try rt.raw(a, &.{ 0x48, 0x19, 0x44, 0xcd, 8 }); // sbb [rbp+rcx*8+8],rax
    try a.incReg(.rcx);
    try rt.raw(a, &.{ 0x49, 0xff, 0xc9 }); // dec r9 (preserve CF)
    try a.jcc(.ne, sub);
    try a.jcc(.ae, shrink);
    try rt.raw(a, &.{ 0x48, 0xff, 0x4c, 0xcd, 8 }); // dec qword [rbp+rcx*8+8]
    a.bind(shrink);
    try a.cmpRegImm32(.r8, 1);
    try a.jcc(.e, double);
    try a.loadRegMemSib(.rax, .rbp, .r8, 8, false, 0);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.ne, double);
    try a.subRegImm32(.r8, 1);
    try a.movMemReg(.rbp, 0, .r8);
    try a.jmp(shrink);
    a.bind(double);
    try a.movRegReg(.rdi, .rbp);
    try a.movRegImm32(.rsi, 2);
    try multiply(a, l);
    try a.subRegImm32(.rbx, 1);
    try a.jcc(.ne, bit);
    a.bind(round);
    try rt.call(a, l.compare);
    try a.jcc(.b, l.pack);
    try a.jcc(.a, l.up);
    try a.testRegImm32(.r13, 1);
    try a.jcc(.ne, l.up);
    try a.cmpQwordMemImm8(.rsp, sticky, 0);
    try a.jcc(.e, l.pack);
    a.bind(l.up);
    try a.incReg(.r13);
    a.bind(l.pack);
    try a.xorRegReg(.rax, .rax);
    try a.addRegImm32(.r15, 1022);
    try a.cmovccRegReg(.g, .rax, .r15);
    try a.shlRegImm8(.rax, 52);
    try a.addRegReg(.rax, .r13);
    try a.jmp(l.result);
}
pub fn emit(a: *A, l: Labels) !void {
    const normal = try a.label();
    const done = try a.label();
    try a.cmpQwordMemImm8(.rsp, any, 0);
    try a.jcc(.e, l.invalid);
    try a.cmpRegImm32(.r11, 0);
    try a.jcc(.e, l.zero);
    try a.cmpRegImm32(.rbx, 16);
    try a.jcc(.e, normal);
    try a.leaRegMemSib(.rax, .r15, .r11, 1, 0);
    try a.cmpRegImm32(.rax, 309);
    try a.jcc(.g, l.inf);
    try a.cmpRegImm32(.rax, -323);
    try a.jcc(.l, l.zero);
    try a.cmpQwordMemImm32(.rsp, limit, 19);
    try a.jcc(.ne, l.fives);
    try @import("cli_number_powers.zig").emit(a, l);
    try scale(a, l, normal);
    a.bind(normal);
    try normalize(a, l);
    try divide(a, l);
    a.bind(l.inf);
    try a.movRegImm64(.rax, 0x7ff0000000000000);
    try a.jmp(l.result);
    a.bind(l.zero);
    try a.xorRegReg(.rax, .rax);
    a.bind(l.result);
    try a.orRegMem(.rax, .rsp, sign);
    try a.movRegImm32(.rdx, 2);
    try a.jmp(done);
    a.bind(l.invalid);
    try a.xorRegReg(.rax, .rax);
    try a.xorRegReg(.rdx, .rdx);
    a.bind(done);
    try a.addRegImm32(.rsp, frame);
    for (0..save.len) |i| try a.pop(save[save.len - 1 - i]);
    try a.ret();
    try helpers(a, l);
}
