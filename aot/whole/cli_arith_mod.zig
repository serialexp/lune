//! Exact binary64 floor remainder. Inputs xmm0/xmm1, output rax:rdx.
//! The only fused operation computes a local exact remainder, never a
//! contraction across language operations. See int-arith-v1/synthesis.md.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const raw = @import("cli_print_rt.zig").raw;
const magnitude = 0x7fffffffffffffff;
const hidden = 1 << 52;

pub fn emit(a: *A) !void {
    const invalid = try a.label();
    const small = try a.label();
    const zero = try a.label();
    const slow = try a.label();
    const sign = try a.label();
    const add = try a.label();
    const done = try a.label();
    const fix = try a.label();
    try a.movqRegXmm(.rsi, x.xmm0);
    try a.movqRegXmm(.rcx, x.xmm1);
    try a.movRegImm64(.r9, magnitude);
    try a.movRegImm64(.r10, 0x7ff0000000000000);
    try a.movRegReg(.rax, .rsi);
    try a.andRegReg(.rax, .r9);
    try a.movRegReg(.r8, .rcx);
    try a.andRegReg(.r8, .r9);
    try a.cmpRegReg(.rax, .r10);
    try a.jcc(.ae, invalid);
    try a.movRegReg(.r11, .r8);
    try a.subRegImm32(.r11, 1);
    try a.cmpRegReg(.r11, .r10);
    try a.jcc(.ae, invalid);
    try a.cmpRegReg(.rax, .r8);
    try a.jcc(.b, small);
    try a.jcc(.e, zero);
    try a.movRegReg(.r11, .r8);
    try a.shrRegImm8(.r11, 53);
    try a.jcc(.e, slow);
    try a.movqXmmReg(x.xmm2, .rax);
    try a.movqXmmReg(x.xmm3, .r8);
    try a.movapsRegReg(x.xmm4, x.xmm2);
    try a.divsdRegReg(x.xmm4, x.xmm3);
    try a.movqRegXmm(.r11, x.xmm4);
    try a.movRegImm64(.r10, 0x4340000000000000);
    try a.cmpRegReg(.r11, .r10);
    try a.jcc(.ae, slow);
    // Truncating a rounded quotient below 2^53 can overshoot by one.
    try raw(a, &.{ 0xc4, 0xe3, 0x59, 0x0b, 0xe4, 11 }); // vroundsd xmm4,xmm4,xmm4,11
    try raw(a, &.{ 0xc4, 0xe2, 0xd9, 0xbd, 0xd3 }); // vfnmadd231sd xmm2,xmm4,xmm3
    try a.movqRegXmm(.rdi, x.xmm2);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.e, zero);
    try a.jcc(.ns, sign);
    try a.addsdRegReg(x.xmm2, x.xmm3);
    try a.movqRegXmm(.rdi, x.xmm2);
    a.bind(sign);
    try a.movRegReg(.rax, .rsi);
    try a.xorRegReg(.rax, .rcx);
    try a.jcc(.s, fix);
    try a.shrRegImm8(.rsi, 63);
    try a.shlRegImm8(.rsi, 63);
    try a.orRegReg(.rsi, .rdi);
    try a.jmp(done);
    a.bind(fix);
    const normal = try a.label();
    try a.movRegReg(.rax, .r8);
    try a.shrRegImm8(.rax, 53);
    try a.jcc(.ne, normal);
    try a.subRegReg(.r8, .rdi);
    try a.movRegReg(.rsi, .rcx);
    try a.shrRegImm8(.rsi, 63);
    try a.shlRegImm8(.rsi, 63);
    try a.orRegReg(.rsi, .r8);
    try a.jmp(done);
    a.bind(normal);
    try a.shrRegImm8(.rsi, 63);
    try a.shlRegImm8(.rsi, 63);
    try a.orRegReg(.rsi, .rdi);
    a.bind(add);
    try a.movqXmmReg(x.xmm0, .rsi);
    try a.movqXmmReg(x.xmm1, .rcx);
    try a.addsdRegReg(x.xmm0, x.xmm1);
    try a.movqRegXmm(.rsi, x.xmm0);
    try a.jmp(done);
    a.bind(small);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.e, done);
    try a.movRegReg(.rax, .rsi);
    try a.xorRegReg(.rax, .rcx);
    try a.jcc(.s, add);
    a.bind(done);
    try a.movRegReg(.rax, .rsi);
    try a.movRegImm32(.rdx, 2);
    try a.ret();
    a.bind(zero);
    try a.shrRegImm8(.rsi, 63);
    try a.shlRegImm8(.rsi, 63);
    try a.jmp(done);
    a.bind(invalid);
    try a.mulsdRegReg(x.xmm0, x.xmm1);
    try a.divsdRegReg(x.xmm0, x.xmm0);
    try a.movqRegXmm(.rsi, x.xmm0);
    try a.jmp(done);
    a.bind(slow);
    try reduce(a, zero, sign);
}

fn reduce(a: *A, zero: x.Label, sign: x.Label) !void {
    const big = try a.label();
    const unpacked = try a.label();
    const repack = try a.label();
    const far = try a.label();
    const restore = try a.label();
    try a.movRegReg(.rdx, .rax);
    try a.shrRegImm8(.rdx, 53);
    try a.jcc(.ne, big);
    // Both magnitudes are integral units of the minimum subnormal.
    try raw(a, &.{ 0x49, 0xf7, 0xf0 }); // div r8
    try a.movRegReg(.rdi, .rdx);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, zero);
    try a.jmp(sign);
    a.bind(big);
    // xmm0/1 still hold the promoted signed inputs.
    try a.movRegImm64(.r10, hidden - 1);
    try a.movRegImm64(.r11, hidden);
    try a.movRegReg(.r9, .rax);
    try a.shrRegImm8(.r9, 52);
    try a.subRegImm32(.r9, 1);
    try a.andRegReg(.rax, .r10);
    try a.orRegReg(.rax, .r11);
    try a.movRegReg(.rsi, .r8);
    try a.shrRegImm8(.rsi, 52);
    try a.jcc(.e, unpacked);
    try a.andRegReg(.r8, .r10);
    try a.orRegReg(.r8, .r11);
    try a.subRegImm32(.rsi, 1);
    a.bind(unpacked);
    try raw(a, &.{ 0xf3, 0x49, 0x0f, 0xbd, 0xc8 }); // lzcnt rcx,r8
    try a.subRegImm32(.rcx, 11);
    try a.subRegReg(.r9, .rsi);
    try a.leaRegMemSib(.rdi, .r9, .rcx, 1, 0);
    try a.cmpRegImm32(.rdi, 63);
    try a.jcc(.a, far);
    // Shift by gap in 0..63. High half always below normalized divisor.
    try raw(a, &.{ 0xc4, 0x42, 0xf1, 0xf7, 0xc0 }); // shlx r8,r8,rcx
    try a.movRegReg(.rdx, .rax);
    try a.shrRegImm8(.rdx, 1);
    try raw(a, &.{ 0xc4, 0xe2, 0xc1, 0xf7, 0xc0 }); // shlx rax,rax,rdi
    try a.notReg(.rdi);
    try raw(a, &.{ 0xc4, 0xe2, 0xc3, 0xf7, 0xd2 }); // shrx rdx,rdx,rdi
    try raw(a, &.{ 0x49, 0xf7, 0xf0 }); // div r8
    try raw(a, &.{ 0xc4, 0xe2, 0xf3, 0xf7, 0xd2 }); // shrx rdx,rdx,rcx
    a.bind(repack);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, restore);
    try raw(a, &.{ 0xf3, 0x48, 0x0f, 0xbd, 0xc2 }); // lzcnt rax,rdx
    try a.subRegImm32(.rax, 11);
    try a.cmpRegReg(.rax, .rsi);
    try a.cmovccRegReg(.a, .rax, .rsi);
    try raw(a, &.{ 0xc4, 0xe2, 0xf9, 0xf7, 0xfa }); // shlx rdi,rdx,rax
    try a.subRegReg(.rsi, .rax);
    try a.shlRegImm8(.rsi, 52);
    try a.addRegReg(.rdi, .rsi);
    try a.movqRegXmm(.rsi, x.xmm0);
    try a.movqRegXmm(.rcx, x.xmm1);
    try a.movRegImm64(.r8, magnitude);
    try a.andRegReg(.r8, .rcx);
    try a.jmp(sign);
    a.bind(restore);
    try a.movqRegXmm(.rsi, x.xmm0);
    try a.jmp(zero);
    a.bind(far);
    try raw(a, &.{ 0xc4, 0xc2, 0xe8, 0xf3, 0xc8 }); // blsr rdx,r8
    try a.jcc(.e, restore);
    try @import("cli_arith_gap.zig").emit(a, repack);
}
