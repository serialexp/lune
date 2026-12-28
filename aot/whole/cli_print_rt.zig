//! Private stream ABI: rbp = buffer, r15 = cursor, r14 = limit, r13 = line mode.
//! Arguments: rdi = numeric bits or rsi:rdx = immutable byte span. Other
//! registers are scratch. No host references or external calling convention.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const L = x.Label;
pub const block = 4096;
pub const Kinds = struct { integer: bool = false, floats: usize = 0, span: bool = false, direct_span: bool = false };
pub const Labels = struct {
    integer: L,
    float: L,
    span: L,
    tab: L,
    line: L,
    flush: L,
    exit: L,
    os_write: L,
    send: L,
    unsigned: L,
    pairs: L,

    pub fn init(a: *A) !Labels {
        var result: Labels = undefined;
        inline for (@typeInfo(Labels).@"struct".field_names) |name| @field(result, name) = try a.label();
        return result;
    }
};

pub fn raw(a: *A, bytes: []const u8) !void {
    try a.code.appendSlice(a.gpa, bytes);
}

pub fn call(a: *A, target: L) !void {
    try a.code.append(a.gpa, 0xe8);
    try a.recordFixup(target);
}

pub fn address(a: *A, dst: x.Reg, target: L) !void {
    const n: u8 = @backingInt(dst);
    try raw(a, &.{ 0x48 | ((n >> 3) << 2), 0x8d, 5 | ((n & 7) << 3) });
    try a.recordFixup(target);
}

// Linux shim: TCGETS uses the still-empty buffer. os_write preserves the
// request registers and returns the signed count or negative errno in rax.
pub fn start(a: *A) !void {
    // Must precede even TCGETS and any change to the initial stack.
    try @import("cli_startup.zig").emitArgvUtf8Prelude(a);
    try a.subRegImm32(.rsp, block + 64);
    try a.movRegReg(.rbp, .rsp);
    try a.movRegImm32(.rax, 16);
    try a.movRegImm32(.rdi, 1);
    try a.movRegImm32(.rsi, 0x5401);
    try a.movRegReg(.rdx, .rbp);
    try raw(a, &.{ 0x0f, 0x05 }); // syscall
    try a.movRegImm32(.r13, 0);
    try a.cmpRegImm32(.rax, 0);
    try a.setcc(.e, .r13);
    try a.movRegReg(.r15, .rbp);
    try a.movRegReg(.r14, .rbp);
    try a.addRegImm32(.r14, block);
}

pub fn linux(a: *A, l: Labels) !void {
    a.bind(l.os_write);
    try a.movRegImm32(.rax, 1);
    try a.movRegImm32(.rdi, 1);
    try raw(a, &.{ 0x0f, 0x05 });
    try a.ret();
    a.bind(l.exit);
    try a.movRegImm32(.rax, 60);
    try raw(a, &.{ 0x0f, 0x05, 0x0f, 0x0b }); // syscall; ud2
}

fn sink(a: *A, l: Labels) !void {
    const done = try a.label();
    const fail = try a.label();
    a.bind(l.tab);
    try a.movByteMemImm(.r15, 0, '\t');
    try a.incReg(.r15);
    try a.cmpRegReg(.r15, .r14);
    try a.jcc(.e, l.flush);
    try a.ret();
    a.bind(l.line);
    try a.movByteMemImm(.r15, 0, '\n');
    try a.incReg(.r15);
    try a.cmpRegImm32(.r13, 0);
    try a.jcc(.ne, l.flush);
    try a.cmpRegReg(.r15, .r14);
    try a.jcc(.ne, done);
    a.bind(l.flush);
    try a.movRegReg(.rdx, .r15);
    try a.subRegReg(.rdx, .rbp);
    try a.movRegReg(.rsi, .rbp);
    try a.movRegReg(.r15, .rbp);
    try a.jcc(.e, done);
    a.bind(l.send);
    try call(a, l.os_write);
    try a.cmpRegImm32(.rax, -4);
    try a.jcc(.e, l.send);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.le, fail);
    try a.addRegReg(.rsi, .rax);
    try a.subRegReg(.rdx, .rax);
    try a.jcc(.ne, l.send);
    a.bind(done);
    try a.ret();
    a.bind(fail);
    try a.movRegImm32(.rdi, 2);
    try a.jmp(l.exit);
}

// Drain before a stable long span if both writes can be charged to full
// blocks. Otherwise fill the partial block and buffer the remainder.
fn spans(a: *A, l: Labels, direct: bool) !void {
    const copy = try a.label();
    const fits = try a.label();
    a.bind(l.span);
    if (direct) {
        try a.cmpRegImm32(.rdx, block);
        try a.jcc(.b, copy);
        try a.cmpRegReg(.rbp, .r15);
        try a.jcc(.e, l.send);
        try a.movRegReg(.rax, .r15);
        try a.subRegReg(.rax, .rbp);
        try a.addRegReg(.rax, .rdx);
        try a.cmpRegImm32(.rax, block * 2);
        try a.jcc(.b, copy);
        try a.push(.rsi);
        try a.push(.rdx);
        try call(a, l.flush);
        try a.pop(.rdx);
        try a.pop(.rsi);
        try a.jmp(l.send);
    }
    a.bind(copy);
    try a.movRegReg(.rcx, .r14);
    try a.subRegReg(.rcx, .r15);
    try a.movRegReg(.rdi, .r15);
    try a.cmpRegReg(.rdx, .rcx);
    try a.jcc(.b, fits);
    try a.subRegReg(.rdx, .rcx);
    try raw(a, &.{ 0xf3, 0xa4 }); // rep movsb
    try a.movRegReg(.r15, .rdi);
    try a.push(.rsi);
    try a.push(.rdx);
    try call(a, l.flush);
    try a.pop(.rdx);
    try a.pop(.rsi);
    try a.jmp(copy);
    a.bind(fits);
    try a.movRegReg(.rcx, .rdx);
    try raw(a, &.{ 0xf3, 0xa4 });
    try a.movRegReg(.r15, .rdi);
    try a.ret();
}

// A numeric renderer may write at most 32 bytes, including sign. Move the
// overflow back from the owned slack only after draining a full block.
fn numbers(a: *A, l: Labels, kinds: Kinds) !void {
    const finish = try a.label();
    if (kinds.integer) {
        const magnitude = try a.label();
        a.bind(l.integer);
        try a.movRegReg(.rsi, .r15);
        try a.cmpRegImm32(.rdi, 0);
        try a.jcc(.ge, magnitude);
        try a.negReg(.rdi);
        try a.movByteMemImm(.rsi, 0, '-');
        try a.incReg(.rsi);
        a.bind(magnitude);
        try call(a, l.unsigned);
        try a.jmp(finish);
    }
    if (kinds.floats != 0) {
        const convert = try a.label();
        a.bind(l.float);
        try a.movRegReg(.rsi, .r15);
        try call(a, convert);
        try a.jmp(finish);
        a.bind(convert);
        try @import("cli_print_float.zig").emit(a, l.unsigned, kinds.floats);
    }
    a.bind(finish);
    const done = try a.label();
    try a.movRegReg(.r15, .rsi);
    try a.cmpRegReg(.r15, .r14);
    try a.jcc(.b, done);
    try a.subRegReg(.rsi, .r14);
    try a.push(.rsi);
    try a.movRegReg(.r15, .r14);
    try call(a, l.flush);
    try a.pop(.rcx);
    try a.movRegReg(.rdi, .rbp);
    try a.movRegReg(.rsi, .r14);
    try raw(a, &.{ 0xf3, 0xa4 });
    try a.movRegReg(.r15, .rdi);
    a.bind(done);
    try a.ret();
    try unsigned(a, l);
}

// Unsigned magnitude rdi -> advance rsi. Divide by 100 using the trial's
// pre-shifted reciprocal. Accumulate at most nine pairs below rsp (leaf).
fn unsigned(a: *A, l: Labels) !void {
    const loop = try a.label();
    const most = try a.label();
    const one = try a.label();
    const tail = try a.label();
    a.bind(l.unsigned);
    try a.movRegReg(.rax, .rdi);
    try a.movRegReg(.r8, .rsp);
    try address(a, .r9, l.pairs);
    try a.movRegImm64(.r10, 0x28f5c28f5c28f5c3);
    a.bind(loop);
    try a.cmpRegImm32(.rax, 100);
    try a.jcc(.b, most);
    try a.movRegReg(.rcx, .rax);
    try a.shrRegImm8(.rax, 2);
    try raw(a, &.{ 0x49, 0xf7, 0xe2 }); // mul r10
    try a.shrRegImm8(.rdx, 2);
    try a.imulRegRegImm32(.rax, .rdx, 100);
    try a.subRegReg(.rcx, .rax);
    try a.loadRegMemSib(.rdi, .r9, .rcx, 2, false, 0);
    try a.subRegImm32(.r8, 2);
    try raw(a, &.{ 0x66, 0x41, 0x89, 0x38 }); // mov [r8],di
    try a.movRegReg(.rax, .rdx);
    try a.jmp(loop);
    a.bind(most);
    try a.cmpRegImm32(.rax, 10);
    try a.jcc(.b, one);
    try a.loadRegMemSib(.rdi, .r9, .rax, 2, false, 0);
    try raw(a, &.{ 0x66, 0x89, 0x3e }); // mov [rsi],di
    try a.addRegImm32(.rsi, 2);
    try a.jmp(tail);
    a.bind(one);
    try a.addRegImm32(.rax, '0');
    try a.movByteMemReg(.rsi, 0, .rax);
    try a.incReg(.rsi);
    a.bind(tail);
    try a.movRegReg(.rcx, .rsp);
    try a.subRegReg(.rcx, .r8);
    try a.movRegReg(.rdi, .rsi);
    try a.movRegReg(.rsi, .r8);
    try raw(a, &.{ 0xf3, 0xa4 });
    try a.movRegReg(.rsi, .rdi);
    try a.ret();
    a.bind(l.pairs);
    for (0..100) |n| try raw(a, &.{ @intCast('0' + n / 10), @intCast('0' + n % 10) });
}

pub fn emit(a: *A, l: Labels, kinds: Kinds) !void {
    try linux(a, l);
    try renderers(a, l, kinds);
}

pub fn renderers(a: *A, l: Labels, kinds: Kinds) !void {
    try sink(a, l);
    if (kinds.span) try spans(a, l, kinds.direct_span);
    if (kinds.integer or kinds.floats != 0) try numbers(a, l, kinds);
}
