//! Large binary64 exponent gaps: normalized 62-bit reciprocal chunks or
//! bounded squarings. All partial residues stay below twice the divisor.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const raw = @import("cli_print_rt.zig").raw;

pub fn emit(a: *A, repack: x.Label) !void {
    const far = try a.label();
    const loop = try a.label();
    try a.cmpRegImm32(.rdi, 372);
    try a.jcc(.a, far);
    // v=floor((2^116-1)/d); high limb 2^52-1 is below d.
    try a.movRegReg(.r9, .rax);
    try raw(a, &.{ 0xc4, 0x42, 0xf1, 0xf7, 0xc0 }); // shlx r8,r8,rcx
    try a.movRegReg(.rdx, .r10);
    try a.movRegImm32Sx(.rax, -1);
    try raw(a, &.{ 0x49, 0xf7, 0xf0 }); // div r8
    try a.movRegReg(.r10, .rax);
    a.bind(loop);
    inline for (.{ false, true }) |tail| {
        try a.movRegReg(.rdx, .r9);
        try a.shlRegImm8(.rdx, 10);
        if (tail) {
            try raw(a, &.{ 0xc4, 0x42, 0xc1, 0xf7, 0xc9 }); // shlx r9,r9,rdi
        } else try a.shlRegImm8(.r9, 62);
        try raw(a, &.{ 0xc4, 0xc2, 0xa3, 0xf6, 0xd2 }); // mulx rdx,r11,r10
        if (tail) {
            try a.movRegImm32(.rax, 62);
            try a.subRegReg(.rax, .rdi);
            try raw(a, &.{ 0xc4, 0xe2, 0xfb, 0xf7, 0xd2 }); // shrx rdx,rdx,rax
        }
        try a.imulRegReg(.rdx, .r8);
        try a.subRegReg(.r9, .rdx);
        if (!tail) {
            try a.subRegImm32(.rdi, 62);
            try a.cmpRegImm32(.rdi, 62);
            try a.jcc(.a, loop);
        }
    }
    try a.movRegReg(.rdx, .r9);
    try a.subRegReg(.rdx, .r8);
    try a.cmovccRegReg(.b, .rdx, .r9);
    try raw(a, &.{ 0xc4, 0xe2, 0xf3, 0xf7, 0xd2 }); // shrx rdx,rdx,rcx
    try a.jmp(repack);
    a.bind(far);
    try squares(a, repack);
}

fn squares(a: *A, repack: x.Label) !void {
    // Move factors of two to the scale. Odd m >=3; b=bit width,
    // s=61-b, K=n-10+s. Fold each remaining bit as K'=2K+bit.
    try raw(a, &.{ 0xf3, 0x49, 0x0f, 0xbc, 0xd0 }); // tzcnt rdx,r8
    try raw(a, &.{ 0xc4, 0x42, 0xeb, 0xf7, 0xc0 }); // shrx r8,r8,rdx
    try a.addRegReg(.rsi, .rdx);
    try a.subRegReg(.r9, .rdx);
    try a.shlRegImm8(.rax, 10);
    try a.movqXmmReg(x.xmm2, .rax);
    try raw(a, &.{ 0xf3, 0x49, 0x0f, 0xbd, 0xc0 }); // lzcnt rax,r8
    try a.movRegReg(.rcx, .rax);
    try a.subRegImm32(.rcx, 3);
    try a.leaRegMemSib(.r9, .r9, .rax, 1, -13);
    try raw(a, &.{ 0xf3, 0x41, 0x0f, 0xbd, 0xc1 }); // lzcnt eax,r9d
    try a.movRegImm32(.rdi, 26);
    try a.subRegReg(.rdi, .rax);
    try raw(a, &.{ 0xc4, 0xc2, 0x43, 0xf7, 0xc1 }); // shrx eax,r9d,edi
    try a.cmpRegImm32(.rax, 61);
    try raw(a, &.{ 0x83, 0xdf, 0xff }); // sbb edi,-1
    try raw(a, &.{ 0xc4, 0xc2, 0x43, 0xf7, 0xc1 }); // shrx eax,r9d,edi
    try a.movRegImm32(.r11, 1);
    try a.subRegReg(.rax, .rcx);
    try raw(a, &.{ 0xc4, 0x42, 0xf9, 0xf7, 0xdb }); // shlx r11,r11,rax; preserves CF
    try a.movRegImm32(.rax, 0);
    try a.movRegImm32(.rdx, 0);
    try a.cmovccRegReg(.b, .rax, .r11);
    try a.cmovccRegReg(.ae, .rdx, .r11);
    try raw(a, &.{ 0x49, 0xf7, 0xf0 }); // div r8
    // Odd inverse: seed has five correct bits. Square the error four times.
    try a.leaRegMemSib(.r10, .r8, .r8, 2, 0);
    try a.xorRegImm32(.r10, 2);
    try a.movRegReg(.r11, .r8);
    try a.imulRegReg(.r11, .r10);
    try a.movRegImm32(.rax, 1);
    try a.subRegReg(.rax, .r11);
    for (0..4) |i| {
        try a.movRegReg(.r11, .rax);
        try a.incReg(.r11);
        try a.imulRegReg(.r10, .r11);
        if (i != 3) try a.imulRegReg(.rax, .rax);
    }
    const loop = try a.label();
    a.bind(loop);
    try a.subRegImm32(.rdi, 1);
    try raw(a, &.{ 0xc4, 0xc2, 0x43, 0xf7, 0xc1 }); // shrx eax,r9d,edi
    try a.andRegImm32(.rax, 1);
    try a.addRegReg(.rax, .rcx);
    try raw(a, &.{ 0xc4, 0xe2, 0xf9, 0xf7, 0xc2 }); // shlx rax,rdx,rax
    try product(a, false);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.ne, loop);
    try a.movqRegXmm(.rax, x.xmm2);
    try product(a, true);
    try a.jmp(repack);
}
fn product(a: *A, final: bool) !void {
    try raw(a, &.{ 0xc4, 0x62, 0xfb, 0xf6, 0xd8 }); // mulx r11,rax,rax
    try a.imulRegReg(.rax, .r10);
    if (!final) try a.addRegReg(.r11, .r8);
    try raw(a, &.{ 0x49, 0xf7, 0xe0 }); // mul r8
    try a.subRegReg(.r11, .rdx);
    if (final) {
        try a.leaRegMemSib(.rdx, .r11, .r8, 1, 0);
        try a.cmovccRegReg(.ae, .rdx, .r11);
    } else try a.movRegReg(.rdx, .r11);
}
