//! One classification per entry. rdi addresses four consecutive register
//! homes; the hidden limit/step tags become strictness/direction bits.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const rt = @import("cli_print_rt.zig");
const q = @import("dense_loop_proof.zig");
pub const messages = [_][]const u8{ "'for' initial value must be a number at ", "'for' limit must be a number at ", "'for' step must be a number at ", "'for' step is zero at ", "out of memory at ", "attempt to compare nil with number at ", "attempt to compare number with nil at ", "attempt to compare two nil values at ", "table index is nil at ", "table index is NaN at " };
pub fn classify(a: *A, errors: [messages.len]x.Label) !void {
    const fp = try a.label();
    const asc = try a.label();
    const convert = try a.label();
    const high = try a.label();
    const low = try a.label();
    const ready = try a.label();
    const empty = try a.label();
    inline for (0..3) |j| {
        try a.movRegMem(.rax, .rdi, j * 16 + 8);
        try a.subRegImm32(.rax, 1);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.a, errors[j]);
    }
    try a.movRegMem(.rcx, .rdi, 32);
    try a.cmpQwordMemImm8(.rdi, 40, 1);
    const integer = try a.label();
    try a.jcc(.e, integer);
    try a.movRegReg(.rax, .rcx);
    try a.addRegReg(.rax, .rax);
    try a.jcc(.e, errors[3]);
    try a.movqXmmReg(x.xmm2, .rcx);
    try a.jmp(fp);
    a.bind(integer);
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, errors[3]);
    try a.cvtsi2sdRegReg(x.xmm2, .rcx);
    try a.cmpQwordMemImm8(.rdi, 8, 1);
    try a.jcc(.ne, fp);
    try a.xorRegReg(.r8, .r8);
    try a.cmpRegImm32(.rcx, 0);
    try a.setcc(.g, .r8);
    try a.movMemReg(.rdi, 40, .r8);
    try a.cmpQwordMemImm8(.rdi, 24, 1);
    try a.jcc(.e, ready);
    try a.movsdRegMem(x.xmm0, .rdi, 16);
    try a.movRegImm64(.rax, 0x43e0000000000000);
    try a.movqXmmReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.p, empty);
    try a.jcc(.ae, high);
    try a.movRegImm64(.rax, @bitCast(@as(u64, 0xc3e0000000000000)));
    try a.movqXmmReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.b, low);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.ne, asc);
    try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 10 }); // vroundsd ceil
    try a.jmp(convert);
    a.bind(asc);
    try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 });
    a.bind(convert);
    try a.cvttsd2siRegReg(.rax, x.xmm0);
    const store = try a.label();
    try a.jmp(store);
    a.bind(high);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.e, empty);
    try a.movRegImm64(.rax, 0x7fffffffffffffff);
    try a.jmp(store);
    a.bind(low);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.ne, empty);
    try a.movRegImm64(.rax, -0x8000000000000000);
    a.bind(store);
    try a.movMemReg(.rdi, 16, .rax);
    try a.jmp(ready);
    a.bind(fp);
    try a.movsdMemReg(.rdi, 32, x.xmm2);
    try a.xorpsRegReg(x.xmm0, x.xmm0);
    try a.xorRegReg(.r8, .r8);
    try a.ucomisdRegReg(x.xmm2, x.xmm0);
    try a.setcc(.a, .r8);
    try a.movMemReg(.rdi, 40, .r8);
    const limit = try a.label();
    try a.cmpQwordMemImm8(.rdi, 8, 1);
    try a.jcc(.ne, limit);
    try a.cvtsi2sdRegMem(x.xmm1, .rdi, 0);
    try a.movsdMemReg(.rdi, 0, x.xmm1);
    try a.movMemImm32(.rdi, 8, 2);
    a.bind(limit);
    try a.cmpQwordMemImm8(.rdi, 24, 1);
    try a.movMemImm32(.rdi, 24, 0);
    try a.jcc(.ne, ready);
    try a.movRegMem(.rax, .rdi, 16);
    try a.cvtsi2sdRegReg(x.xmm1, .rax);
    try a.movsdMemReg(.rdi, 16, x.xmm1);
    try a.cvttsd2siRegReg(.rdx, x.xmm1);
    try a.cmpRegReg(.rax, .rdx);
    try a.jcc(.e, ready);
    // +2^63 converts back to INT_MIN, as does a legitimate -2^63.
    const ordinary = try a.label();
    const up = try a.label();
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.no, ordinary);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.ns, up);
    a.bind(ordinary);
    try a.cmpRegReg(.rdx, .rax);
    try a.jcc(.g, up);
    try a.xorRegImm32(.r8, 1);
    a.bind(up);
    try a.movMemReg(.rdi, 24, .r8);
    a.bind(ready);
    try a.movRegImm32(.rax, 1);
    try a.ret();
    a.bind(empty);
    try a.xorRegReg(.rax, .rax);
    try a.ret();
}
pub fn testIndex(a: *A, base: i32, kind: u8, step: ?i64, advance: bool, exit: x.Label) !void {
    const floating = try a.label();
    const publish = try a.label();
    if (kind == q.number) {
        try a.cmpQwordMemImm8(.rbp, base + 8, 1);
        try a.jcc(.ne, floating);
    }
    if (kind != q.float) {
        try a.movRegMem(.rax, .rbp, base);
        if (advance) {
            try a.addRegMem(.rax, .rbp, base + 32);
            try a.jcc(.o, exit);
        }
        if (step) |k| {
            try a.cmpRegMem(.rax, .rbp, base + 16);
            try a.jcc(if (k > 0) .g else .l, exit);
        } else {
            const down = try a.label();
            try a.cmpQwordMemImm8(.rbp, base + 40, 0);
            try a.jcc(.e, down);
            try a.cmpRegMem(.rax, .rbp, base + 16);
            try a.jcc(.g, exit);
            try a.jmp(publish);
            a.bind(down);
            try a.cmpRegMem(.rax, .rbp, base + 16);
            try a.jcc(.l, exit);
        }
        if (kind != q.int) try a.jmp(publish);
    }
    a.bind(floating);
    if (kind != q.int) {
        try a.movsdRegMem(x.xmm0, .rbp, base);
        if (advance) try a.addsdRegMem(x.xmm0, .rbp, base + 32);
        try a.movqRegXmm(.rax, x.xmm0);
        try a.movsdRegMem(x.xmm1, .rbp, base + 16);
        const down = try a.label();
        const flags = try a.label();
        try a.cmpQwordMemImm8(.rbp, base + 40, 0);
        try a.jcc(.e, down);
        try a.ucomisdRegReg(x.xmm1, x.xmm0);
        try a.jmp(flags);
        a.bind(down);
        try a.ucomisdRegReg(x.xmm0, x.xmm1);
        a.bind(flags);
        try a.jcc(.b, exit);
        try a.jcc(.ne, publish);
        try a.cmpQwordMemImm8(.rbp, base + 24, 0);
        try a.jcc(.ne, exit);
    }
    a.bind(publish);
    if (advance) try a.movMemReg(.rbp, base, .rax);
    try a.movMemReg(.rbp, base + 48, .rax);
    try a.movRegMem(.rdx, .rbp, base + 8);
    try a.movMemReg(.rbp, base + 56, .rdx);
}
