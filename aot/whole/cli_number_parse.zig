//! Pure SysV span converter. rdi:rsi bytes, edx base or zero -> rax bits,
//! rdx tag (0 nil, 1 integer, 2 binary64). No sentinel or implicit terminator.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const rt = @import("cli_print_rt.zig");
const exact = @import("cli_number_exact.zig");

fn sign(a: *A, ptr: x.Reg, end: x.Reg, invalid: x.Label) !void {
    const skip = try a.label();
    const done = try a.label();
    try a.xorRegReg(.r8, .r8);
    try a.cmpByteMemImm(ptr, 0, '-');
    try a.setcc(.e, .r8);
    try a.jcc(.e, skip);
    try a.cmpByteMemImm(ptr, 0, '+');
    try a.jcc(.ne, done);
    a.bind(skip);
    try a.incReg(ptr);
    try a.cmpRegReg(ptr, end);
    try a.jcc(.e, invalid);
    a.bind(done);
}
fn digit(a: *A, limit: i32, bad: x.Label) !void {
    try a.addRegImm32(.rcx, '0');
    try a.orRegImm32(.rcx, 32);
    try a.subRegImm32(.rcx, 'a');
    try a.cmpRegImm32(.rcx, limit);
    try a.jcc(.a, bad);
    try a.addRegImm32(.rcx, 10);
}
fn accumulate(a: *A) !void {
    try a.leaRegMemSib(.rax, .rax, .rax, 4, 0);
    try a.leaRegMemSib(.rax, .rcx, .rax, 2, 0);
}
pub fn emit(a: *A, plain: bool) !void {
    const nil = try a.label();
    const base = try a.label();
    const wrap = try a.label();
    const accept = try a.label();
    const integer = try a.label();
    const done = try a.label();
    const bad = try a.label();
    const decimal = try a.label();
    const float = try a.label();
    try a.cmpRegImm32(.rsi, 0);
    try a.jcc(.e, nil);
    try a.addRegReg(.rsi, .rdi);
    inline for (.{ true, false }) |left| {
        const again = try a.label();
        const skip = try a.label();
        const stop = try a.label();
        a.bind(again);
        try a.movzxRegMem8(.rcx, if (left) .rdi else .rsi, if (left) 0 else -1);
        try a.cmpRegImm32(.rcx, 32);
        try a.jcc(.e, skip);
        try a.subRegImm32(.rcx, 9);
        try a.cmpRegImm32(.rcx, 4);
        try a.jcc(.a, stop);
        a.bind(skip);
        if (left) {
            try a.incReg(.rdi);
            try a.cmpRegReg(.rdi, .rsi);
            try a.jcc(.b, again);
            a.bind(nil);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            try a.ret();
        } else {
            try a.subRegImm32(.rsi, 1);
            try a.jmp(again);
        }
        a.bind(stop);
    }
    try sign(a, .rdi, .rsi, nil);
    try a.xorRegReg(.rax, .rax);
    try a.movRegReg32(.rdx, .rdx);
    if (plain) {
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.ne, base);
        try a.movRegReg(.r9, .rdi);
        try a.incReg(.r9);
        try a.cmpRegReg(.r9, .rsi);
        try a.jcc(.e, decimal);
        try a.movzxRegMem16(.rcx, .rdi, 0);
        try a.orRegImm32(.rcx, 0x2000);
        try a.cmpRegImm32(.rcx, 0x7830);
        try a.jcc(.ne, decimal);
        try a.addRegImm32(.rdi, 2);
        try a.cmpRegReg(.rdi, .rsi);
        try a.jcc(.e, nil);
        try a.movRegImm32(.rdx, 16);
        try a.movRegReg(.r9, .rdi);
        try a.jmp(wrap);
    }
    a.bind(base);
    try a.xorRegReg(.r9, .r9);
    a.bind(wrap);
    try a.movzxRegMem8(.rcx, .rdi, 0);
    try a.subRegImm32(.rcx, '0');
    try a.cmpRegImm32(.rcx, 9);
    try a.jcc(.be, accept);
    try digit(a, 25, bad);
    a.bind(accept);
    try a.cmpRegReg(.rcx, .rdx);
    try a.jcc(.ae, bad);
    try a.imulRegReg(.rax, .rdx);
    try a.addRegReg(.rax, .rcx);
    try a.incReg(.rdi);
    try a.cmpRegReg(.rdi, .rsi);
    try a.jcc(.b, wrap);
    a.bind(integer);
    try a.movRegImm32(.rdx, 1);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.e, done);
    try a.negReg(.rax);
    a.bind(done);
    try a.ret();
    a.bind(bad);
    if (!plain) return a.jmp(nil);
    try a.cmpRegImm32(.r9, 0);
    try a.jcc(.e, nil);
    try a.jmp(float);
    a.bind(decimal);
    try a.movRegReg(.r9, .rdi);
    try a.movRegImm32(.rdx, 10);
    try a.movRegImm64(.r10, 922337203685477580);
    const loop = try a.label();
    a.bind(loop);
    try a.movzxRegMem8(.rcx, .rdi, 0);
    try a.subRegImm32(.rcx, '0');
    try a.cmpRegImm32(.rcx, 9);
    try a.jcc(.a, float);
    try a.cmpRegReg(.rax, .r10);
    try a.jcc(.a, float);
    try accumulate(a);
    try a.incReg(.rdi);
    try a.cmpRegReg(.rdi, .rsi);
    try a.jcc(.b, loop);
    try a.movRegImm64(.r10, 0x7fffffffffffffff);
    try a.addRegReg(.r10, .r8);
    try a.cmpRegReg(.rax, .r10);
    try a.jcc(.be, integer);
    a.bind(float);
    try floating(a);
}

// Once 19 significant decimal digits are retained, a balanced max tree
// verifies 128 more bytes at a time and ORs their sticky contribution.
fn suffix(a: *A, scan: x.Label) !void {
    const loop = try a.label();
    const finish = try a.label();
    const zeros = try a.label();
    const nines = try a.label();
    try a.movRegReg(.r8, .r13);
    try rt.raw(a, &.{ 0xc5, 0xfe, 0x6f, 0x25 });
    try a.recordFixup(zeros); // vmovdqu ymm4, [zeros]
    a.bind(loop);
    try a.movRegReg(.rax, .r14);
    try a.subRegReg(.rax, .r13);
    try a.cmpRegImm32(.rax, 128);
    try a.jcc(.b, finish);
    inline for (0..4) |i| {
        try rt.raw(a, &.{ 0xc4, 0xc1, 0x7e, 0x6f, 0x45 + i * 8, i * 32 }); // vmovdqu ymmN,[r13+disp8]
        try rt.raw(a, &.{ 0xc5, 0xfd - i * 8, 0xf8, 0xc4 + i * 8 }); // vpsubb ymmN,ymmN,ymm4
    }
    try rt.raw(a, &.{ 0xc5, 0xfd, 0xde, 0xc1 }); // vpmaxub 0,0,1
    try rt.raw(a, &.{ 0xc5, 0xed, 0xde, 0xd3 }); // vpmaxub 2,2,3
    try rt.raw(a, &.{ 0xc5, 0xfd, 0xde, 0xc2 }); // vpmaxub 0,0,2
    try rt.raw(a, &.{ 0xc5, 0xfd, 0xd8, 0x0d });
    try a.recordFixup(nines); // vpsubusb
    try rt.raw(a, &.{ 0xc4, 0xe2, 0x7d, 0x17, 0xc9 });
    try a.jcc(.ne, finish); // vptest 1,1
    try a.xorRegReg(.rax, .rax);
    try rt.raw(a, &.{ 0xc4, 0xe2, 0x7d, 0x17, 0xc0 });
    try a.setcc(.ne, .rax);
    try a.orMemReg(.rsp, exact.sticky, .rax);
    try a.addRegImm32(.r13, 128);
    try a.jmp(loop);
    a.bind(finish);
    try rt.raw(a, &.{ 0xc5, 0xf8, 0x77 }); // vzeroupper
    try a.cmpQwordMemImm8(.rsp, exact.point, 0);
    try a.jcc(.ne, scan);
    try a.addRegReg(.r15, .r13);
    try a.subRegReg(.r15, .r8);
    try a.jmp(scan);
    a.bind(zeros);
    try rt.raw(a, &(@as([32]u8, @splat('0'))));
    a.bind(nines);
    try rt.raw(a, &(@as([32]u8, @splat(9))));
}
fn floating(a: *A) !void {
    const l = try exact.Labels.init(a);
    const scan = try a.label();
    const convert = try a.label();
    const mant = try a.label();
    const advance = try a.label();
    const accept = try a.label();
    const exponent = try a.label();
    const tail = try a.label();
    const keep = try a.label();
    const scale = try a.label();
    for (exact.save) |r| try a.push(r);
    try a.subRegImm32(.rsp, exact.frame);
    try a.movRegReg(.rbp, .rsp);
    try a.movRegReg(.r12, .rsp);
    try a.addRegImm32(.r12, 392);
    try a.shlRegImm8(.r8, 63);
    try a.movMemReg(.rsp, exact.sign, .r8);
    try a.movMemReg(.rsp, exact.start, .r9);
    try a.movMemReg(.rsp, exact.base, .rdx);
    try a.movMemImm32(.rsp, exact.limit, 19);
    try a.movRegReg(.r14, .rsi);
    try a.movRegReg(.rbx, .rdx);
    a.bind(l.restart);
    try a.movRegMem(.r13, .rsp, exact.start);
    inline for (.{ exact.sticky, exact.point, exact.any }) |i| try a.movMemImm32(.rsp, i, 0);
    try a.xorRegReg(.r15, .r15);
    try a.xorRegReg(.r11, .r11);
    try a.movMemImm32(.rbp, 0, 1);
    try a.movMemImm32(.rbp, 8, 0);
    try a.movMemImm32(.r12, 0, 1);
    try a.movMemImm32(.r12, 8, 1);
    a.bind(scan);
    try a.cmpRegReg(.r13, .r14);
    try a.jcc(.e, convert);
    try a.movzxRegMem8(.rcx, .r13, 0);
    try a.cmpRegImm32(.rcx, '.');
    try a.jcc(.ne, mant);
    try a.btsMemImm8(.rsp, exact.point, 0);
    try a.jcc(.b, l.invalid);
    try a.jmp(advance);
    a.bind(mant);
    try a.subRegImm32(.rcx, '0');
    try a.cmpRegImm32(.rcx, 9);
    try a.jcc(.be, accept);
    try a.cmpRegImm32(.rbx, 16);
    try a.jcc(.ne, exponent);
    try digit(a, 5, exponent);
    a.bind(accept);
    try a.movMemImm32(.rsp, exact.any, 1);
    try a.subRegMem(.r15, .rsp, exact.point);
    try a.movRegReg(.rax, .r11);
    try a.orRegReg(.rax, .rcx);
    try a.jcc(.e, advance);
    try a.cmpRegMem(.r11, .rsp, exact.limit);
    try a.jcc(.e, tail);
    try a.cmpRegImm32(.rbx, 16);
    try a.jcc(.ne, keep);
    try a.cmpRegImm32(.r11, 16);
    try a.jcc(.e, tail);
    a.bind(keep);
    try a.incReg(.r11);
    try a.movRegReg(.rdi, .rbp);
    try a.movRegReg(.rsi, .rbx);
    try rt.call(a, l.mul);
    a.bind(advance);
    try a.incReg(.r13);
    try a.jmp(scan);
    a.bind(tail);
    try a.incReg(.r15);
    try a.orMemReg(.rsp, exact.sticky, .rcx);
    try a.incReg(.r13);
    try a.cmpRegImm32(.rbx, 10);
    try a.jcc(.ne, scan);
    try suffix(a, scan);
    a.bind(exponent);
    try a.movzxRegMem8(.rax, .r13, 0);
    try a.orRegImm32(.rax, 32);
    try a.movRegImm32(.rcx, 'p');
    try a.movRegImm32(.rdx, 'e');
    try a.cmpRegImm32(.rbx, 16);
    try a.cmovccRegReg(.ne, .rcx, .rdx);
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.ne, l.invalid);
    try a.incReg(.r13);
    try a.cmpRegReg(.r13, .r14);
    try a.jcc(.e, l.invalid);
    try sign(a, .r13, .r14, l.invalid);
    const loop = try a.label();
    const next = try a.label();
    const add = try a.label();
    try a.xorRegReg(.rax, .rax);
    a.bind(loop);
    try a.movzxRegMem8(.rcx, .r13, 0);
    try a.subRegImm32(.rcx, '0');
    try a.cmpRegImm32(.rcx, 9);
    try a.jcc(.a, l.invalid);
    // Even four times the maximum literal length cannot cancel this cap.
    try a.cmpRegImm32(.rax, 10000000);
    try a.jcc(.ae, next);
    try accumulate(a);
    a.bind(next);
    try a.incReg(.r13);
    try a.cmpRegReg(.r13, .r14);
    try a.jcc(.b, loop);
    try a.cmpRegImm32(.r8, 0);
    try a.jcc(.e, add);
    try a.negReg(.rax);
    try a.jmp(add);
    a.bind(convert);
    try a.xorRegReg(.rax, .rax);
    a.bind(add);
    try a.cmpRegImm32(.rbx, 16);
    try a.jcc(.ne, scale);
    try a.shlRegImm8(.r15, 2);
    a.bind(scale);
    try a.addRegReg(.r15, .rax);
    try exact.emit(a, l);
}
