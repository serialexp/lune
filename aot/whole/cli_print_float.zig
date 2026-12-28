//! Shortest binary64 using the full Schubfach interval decision from the
//! synthesis (including ambiguous boundaries), followed by positional or
//! scientific layout. No FP state assumptions, allocation or hosted helpers.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const rt = @import("cli_print_rt.zig");
const powers = @import("cli_print_powers.zig");
const frame = 64;
const dst = 0;
const exponent = 8;
const shift = 16;
const digits = 24;

pub fn emit(a: *A, unsigned: x.Label, count: usize) !void {
    const abs = try a.label();
    const finite = try a.label();
    const nonzero = try a.label();
    const table = try a.label();
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.ns, abs);
    try a.movByteMemImm(.rsi, 0, '-');
    try a.incReg(.rsi);
    try rt.raw(a, &.{ 0x48, 0x0f, 0xba, 0xf7, 63 }); // btr rdi,63
    a.bind(abs);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.ne, nonzero);
    try a.movByteMemImm(.rsi, 0, '0');
    try a.incReg(.rsi);
    try a.ret();
    a.bind(nonzero);
    try a.movRegReg(.rbx, .rdi);
    try a.shlRegImm8(.rbx, 12);
    try a.shrRegImm8(.rbx, 12);
    try a.shrRegImm8(.rdi, 52);
    try a.cmpRegImm32(.rdi, 2047);
    try a.jcc(.ne, finite);
    try a.movRegImm32(.rax, 0x666e69);
    try a.movRegImm32(.rdx, 0x6e616e);
    try a.cmpRegImm32(.rbx, 0);
    try a.cmovccRegReg(.ne, .rax, .rdx);
    try a.movMemReg32(.rsi, 0, .rax);
    try a.addRegImm32(.rsi, 3);
    try a.ret();
    a.bind(finite);
    try a.subRegImm32(.rsp, frame);
    try a.movMemReg(.rsp, dst, .rsi);
    try scale(a, table, count);
    try interval(a);
    try layout(a, unsigned);
    a.bind(table);
    try powers.data(a, count);
}

// c = rbx; closer = r12 for a power of two above the first normal binade.
// q = max(biased exponent,1) - 1075. Compute k and h using the bounded
// integer logarithms of the synthesis, then recover the factor for -k.
fn scale(a: *A, table: x.Label, count: usize) !void {
    const subnormal = try a.label();
    const common = try a.label();
    try a.movRegImm32(.r12, 0);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.e, subnormal);
    try a.cmpRegImm32(.rbx, 0);
    try a.setcc(.e, .r12);
    try a.movRegImm32(.rax, 0);
    try a.cmpRegImm32(.rdi, 1);
    try a.cmovccRegReg(.e, .r12, .rax);
    try rt.raw(a, &.{ 0x48, 0x0f, 0xba, 0xeb, 52 }); // bts rbx,52
    try a.jmp(common);
    a.bind(subnormal);
    try a.incReg(.rdi);
    a.bind(common);
    try a.subRegImm32(.rdi, 1075);
    try a.imulRegRegImm32(.rax, .rdi, 1262611);
    try a.imulRegRegImm32(.rdx, .r12, 524031);
    try a.subRegReg(.rax, .rdx);
    try a.sarRegImm8(.rax, 22);
    try a.movMemReg(.rsp, exponent, .rax);
    try a.negReg(.rax);
    try a.imulRegRegImm32(.rcx, .rax, 1741647);
    try a.sarRegImm8(.rcx, 19);
    try a.addRegReg(.rcx, .rdi);
    try a.incReg(.rcx);
    try a.movMemReg(.rsp, shift, .rcx);
    try a.movRegReg(.rdi, .rax);
    try powers.lookup(a, table, count);
}

// Round-to-odd high product. The low word of the middle sum must be > 1,
// not just nonzero: the cached factor is biased up by at most one unit.
fn roundOdd(a: *A, result: x.Reg, delta: i32) !void {
    try a.movRegReg(.rdi, .rbx);
    try a.shlRegImm8(.rdi, 2);
    if (delta != 0) try a.addRegImm32(.rdi, delta);
    if (delta < 0) try a.addRegReg(.rdi, .r12);
    try a.shlRegCl(.rdi);
    try a.movRegReg(.rax, .r8);
    try rt.raw(a, &.{ 0x48, 0xf7, 0xe7 }); // mul rdi
    try a.movRegReg(result, .rdx);
    try a.movRegReg(.rax, .r9);
    try rt.raw(a, &.{ 0x48, 0xf7, 0xe7 });
    try a.addRegReg(.rax, result);
    try rt.raw(a, &.{ 0x48, 0x83, 0xd2, 0 }); // adc rdx,0
    try a.movRegImm32(result, 0);
    try a.cmpRegImm32(.rax, 1);
    try a.setcc(.a, result);
    try a.orRegReg(result, .rdx);
}

// Inclusive lower/center/upper (r10/rsi/r11) in quarter units. Prefer a
// coarser decimal when exactly one neighbor is inside. Otherwise choose the
// sole valid unit or the nearest unit, rounding a midpoint to even.
fn interval(a: *A) !void {
    const units = try a.label();
    const up = try a.label();
    const done = try a.label();
    try a.movRegMem(.rcx, .rsp, shift);
    try roundOdd(a, .r10, -2);
    try roundOdd(a, .rsi, 0);
    try roundOdd(a, .r11, 2);
    try a.andRegImm32(.rbx, 1);
    try a.addRegReg(.r10, .rbx);
    try a.subRegReg(.r11, .rbx);
    try a.movRegReg(.rdi, .rsi);
    try a.shrRegImm8(.rdi, 2);
    try a.cmpRegImm32(.rdi, 10);
    try a.jcc(.b, units);
    try a.movRegImm64(.rax, @bitCast(@as(u64, 0xcccccccccccccccd)));
    try rt.raw(a, &.{ 0x48, 0xf7, 0xe7 }); // mul rdi
    try a.shrRegImm8(.rdx, 3);
    try a.imulRegRegImm32(.rax, .rdx, 40);
    try a.movRegImm32(.rcx, 0);
    try a.cmpRegReg(.r10, .rax);
    try a.setcc(.be, .rcx);
    try a.addRegImm32(.rax, 40);
    try a.movRegImm32(.rbx, 0);
    try a.cmpRegReg(.rax, .r11);
    try a.setcc(.be, .rbx);
    try a.cmpRegReg(.rcx, .rbx);
    try a.jcc(.e, units);
    try a.addRegReg(.rdx, .rbx);
    try a.imulRegRegImm32(.rdi, .rdx, 10);
    try a.jmp(done);
    a.bind(units);
    try a.movRegReg(.rax, .rdi);
    try a.shlRegImm8(.rax, 2);
    try a.cmpRegReg(.rax, .r10);
    try a.jcc(.b, up);
    try a.addRegImm32(.rax, 4);
    try a.cmpRegReg(.rax, .r11);
    try a.jcc(.a, done);
    try a.andRegImm32(.rsi, 3);
    try a.movRegReg(.rax, .rdi);
    try a.andRegImm32(.rax, 1);
    try a.addRegReg(.rsi, .rax);
    try a.cmpRegImm32(.rsi, 2);
    try a.jcc(.be, done);
    a.bind(up);
    try a.incReg(.rdi);
    a.bind(done);
}

fn layout(a: *A, unsigned: x.Label) !void {
    const trim = try a.label();
    const scientific = try a.label();
    const fraction = try a.label();
    const point = try a.label();
    const finish = try a.label();
    const exp = try a.label();
    const positive = try a.label();
    try a.movRegReg(.rsi, .rsp);
    try a.addRegImm32(.rsi, digits);
    try rt.call(a, unsigned);
    try a.movRegReg(.rax, .rsp);
    try a.addRegImm32(.rax, digits);
    try a.movRegReg(.rcx, .rsi);
    try a.subRegReg(.rcx, .rax);
    try a.movRegMem(.r11, .rsp, exponent);
    try a.addRegReg(.r11, .rcx); // point position before trimming
    a.bind(trim);
    try a.subRegImm32(.rsi, 1);
    try a.cmpByteMemImm(.rsi, 0, '0');
    try a.jcc(.e, trim);
    try a.incReg(.rsi);
    try a.movRegReg(.rcx, .rsi);
    try a.subRegReg(.rcx, .rax);
    try a.movRegReg(.rsi, .rax);
    try a.movRegMem(.rdi, .rsp, dst);
    try a.cmpRegImm32(.r11, -6);
    try a.jcc(.l, scientific);
    try a.cmpRegImm32(.r11, 21);
    try a.jcc(.g, scientific);
    try a.cmpRegImm32(.r11, 0);
    try a.jcc(.le, fraction);
    try a.cmpRegReg(.r11, .rcx);
    try a.jcc(.l, point);
    try a.subRegReg(.r11, .rcx);
    try rt.raw(a, &.{ 0xf3, 0xa4 }); // rep movsb
    try a.movRegReg(.rcx, .r11);
    try a.movRegImm32(.rax, '0');
    try rt.raw(a, &.{ 0xf3, 0xaa }); // rep stosb
    try a.jmp(finish);
    a.bind(point);
    try a.subRegReg(.rcx, .r11);
    try a.movRegReg(.rdx, .rcx);
    try a.movRegReg(.rcx, .r11);
    try rt.raw(a, &.{ 0xf3, 0xa4 });
    try a.movByteMemImm(.rdi, 0, '.');
    try a.incReg(.rdi);
    try a.movRegReg(.rcx, .rdx);
    try rt.raw(a, &.{ 0xf3, 0xa4 });
    try a.jmp(finish);
    a.bind(fraction);
    try a.movWordMemImm(.rdi, 0, 0x2e30);
    try a.addRegImm32(.rdi, 2);
    try a.movRegReg(.rdx, .rcx);
    try a.negReg(.r11);
    try a.movRegReg(.rcx, .r11);
    try a.movRegImm32(.rax, '0');
    try rt.raw(a, &.{ 0xf3, 0xaa });
    try a.movRegReg(.rcx, .rdx);
    try rt.raw(a, &.{ 0xf3, 0xa4 });
    a.bind(finish);
    try a.movRegReg(.rsi, .rdi);
    try a.addRegImm32(.rsp, frame);
    try a.ret();
    a.bind(scientific);
    try rt.raw(a, &.{0xa4}); // movsb
    try a.subRegImm32(.rcx, 1);
    try a.jcc(.e, exp);
    try a.movByteMemImm(.rdi, 0, '.');
    try a.incReg(.rdi);
    try rt.raw(a, &.{ 0xf3, 0xa4 });
    a.bind(exp);
    try a.movWordMemImm(.rdi, 0, 0x2b65);
    try a.subRegImm32(.r11, 1);
    try a.jcc(.ns, positive);
    try a.movByteMemImm(.rdi, 1, '-');
    try a.negReg(.r11);
    a.bind(positive);
    try a.movRegReg(.rsi, .rdi);
    try a.addRegImm32(.rsi, 2);
    try a.movRegReg(.rdi, .r11);
    try a.addRegImm32(.rsp, frame);
    try a.jmp(unsigned);
}
