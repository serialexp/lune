//! Linux stdout. The 4 KiB queue, count and terminal flag live below
//! virtual registers. Syscalls clobber rcx/r11, never register homes.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const capacity = 4096;
pub const space = capacity + 16;
fn syscall(a: *A) !void {
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
}
pub fn call(a: *A, l: x.Label) !void {
    try a.code.append(a.gpa, 0xe8);
    try a.recordFixup(l);
}
pub const Stream = struct {
    data: i32,
    used: i32,
    tty: i32,
    flush: x.Label,
    append: x.Label,
    raw: x.Label,

    pub fn init(a: *A, base: i32) !Stream {
        const s = Stream{ .data = base, .used = base + capacity, .tty = base + capacity + 8, .flush = try a.label(), .append = try a.label(), .raw = try a.label() };
        // rt_sigprocmask(SIG_BLOCK, {SIGPIPE}, NULL, 8). Observe EPIPE
        // instead of dying; there is no fork or exec after process entry.
        try a.movMemImm32(.rsp, 0, 1 << 12);
        try a.movRegImm32(.rax, 14);
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegReg(.rsi, .rsp);
        try a.xorRegReg(.rdx, .rdx);
        try a.movRegImm32(.r10, 8);
        try syscall(a);
        try a.movRegImm32(.rax, 16); // ioctl(1, TCGETS, scratch)
        try a.movRegImm32(.rdi, 1);
        try a.movRegImm32(.rsi, 0x5401);
        try a.movRegReg(.rdx, .rsp);
        try syscall(a);
        try a.movMemReg(.r15, s.tty, .rax);
        try a.movMemImm32(.r15, s.used, 0);
        return s;
    }
    pub fn newline(s: Stream, a: *A) !void {
        const done = try a.label();
        try a.cmpQwordMemImm32(.r15, s.tty, 0);
        try a.jcc(.ne, done);
        try call(a, s.flush);
        a.bind(done);
    }
    pub fn emit(s: Stream, a: *A) !void {
        const copy = try a.label();
        const done = try a.label();
        a.bind(s.append);
        try a.movRegMem(.rax, .r15, s.used);
        try a.movRegReg(.rcx, .rax);
        try a.addRegReg(.rcx, .rdx);
        try a.cmpRegImm32(.rcx, capacity);
        try a.jcc(.be, copy);
        try a.movRegReg(.r8, .rsi);
        try a.movRegReg(.r9, .rdx);
        try call(a, s.flush);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.l, done);
        try a.movRegReg(.rsi, .r8);
        try a.movRegReg(.rdx, .r9);
        try a.movRegImm32(.rdi, 1);
        // Tier zero drains the triggering piece as well as pending bytes.
        try a.jmp(s.raw);
        a.bind(copy);
        try a.movMemReg(.r15, s.used, .rcx);
        try a.leaRegMemSib(.rdi, .r15, .rax, 1, s.data);
        try a.movRegReg(.rcx, .rdx);
        try a.code.appendSlice(a.gpa, &.{ 0xf3, 0xa4 }); // rep movsb
        try a.ret();
        a.bind(s.flush);
        try a.movRegReg(.rsi, .r15);
        try a.addRegImm32(.rsi, s.data);
        try a.movRegMem(.rdx, .r15, s.used);
        try a.movMemImm32(.r15, s.used, 0);
        try a.movRegImm32(.rdi, 1);
        a.bind(s.raw);
        try a.xorRegReg(.rax, .rax);
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, done);
        const retry = try a.label();
        a.bind(retry);
        try a.movRegImm32(.rax, 1);
        try syscall(a);
        try a.cmpRegImm32(.rax, -4);
        try a.jcc(.e, retry);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.l, done);
        const progress = try a.label();
        try a.jcc(.ne, progress);
        try a.movRegImm32Sx(.rax, -1);
        try a.ret();
        a.bind(progress);
        try a.addRegReg(.rsi, .rax);
        try a.subRegReg(.rdx, .rax);
        try a.jcc(.ne, retry);
        a.bind(done);
        try a.ret();
    }
};
