//! Stable private handles. A role holds a descriptor address, never an interior
//! pointer across a possible growth call. Byte capacity ≠ initialized words.
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;
pub const data = 0;
pub const length = 8;
pub const capacity = 16;
pub const size = 24;

pub fn address(a: *A, dst: x.Reg, offset: i32) !void {
    try a.movRegReg(dst, .rbp);
    try a.addRegImm32(dst, offset);
}
pub fn clear(a: *A, offset: i32) !void {
    inline for (.{ data, length, capacity }) |k| try a.movMemImm32(.rbp, offset + k, 0);
}
// Scratch only for a static, complete lifetime bound; capacity zero marks
// non-kernel storage. These descriptors are never passed to grow.
pub fn scratch(a: *A, offset: i32, base: i32) !void {
    try address(a, .rax, base);
    try a.movMemReg(.rbp, offset + data, .rax);
    try a.movMemImm32(.rbp, offset + length, 0);
}
fn linux(a: *A, nr: u32) !void {
    try a.movRegImm32(.rax, nr);
    try rt.raw(a, &.{ 0x0f, 0x05 });
}
pub const Labels = struct {
    exact: x.Label,
    grow: x.Label,
    release: x.Label,
    pub fn init(a: *A) !Labels {
        return .{ .exact = try a.label(), .grow = try a.label(), .release = try a.label() };
    }
    // rdi = descriptor; rsi = minimum words. Return rax = 0 on success,
    // nonzero on overflow or OOM. Preserve rbx/r12 and the print ABI.
    pub fn emit(l: Labels, a: *A) !void {
        const done = try a.label();
        const failed = try a.label();
        const check = try a.label();
        const map = try a.label();
        const retry = try a.label();
        const moved = try a.label();
        const advice = try a.label();
        const populate = try a.label();
        a.bind(l.exact);
        try a.xorRegReg(.r10, .r10);
        try a.jmp(check);
        a.bind(l.grow);
        try a.movRegImm32(.r10, 1);
        a.bind(check);
        try a.movRegReg(.rax, .rsi);
        try a.shrRegImm8(.rax, 61);
        try a.jcc(.ne, failed);
        try a.shlRegImm8(.rsi, 3);
        try a.cmpRegMem(.rsi, .rdi, capacity);
        try a.jcc(.be, done);
        try a.movRegReg(.r9, .rdi);
        try a.movRegReg(.r8, .rsi);
        try a.movRegReg(.rdx, .rsi);
        try a.movRegMem(.rsi, .r9, capacity);
        try a.cmpRegImm32(.rsi, 0);
        try a.jcc(.e, map);
        try a.cmpRegImm32(.r10, 0);
        try a.jcc(.e, retry);
        try a.movRegReg(.rax, .rsi);
        try a.addRegImm32(.rax, 4095);
        try a.andRegImm32(.rax, -4096);
        try a.cmpRegReg(.rdx, .rax);
        const resize = try a.label();
        try a.jcc(.a, resize);
        try a.movMemReg(.r9, capacity, .rax);
        try a.jmp(done);
        a.bind(resize);
        try a.addRegReg(.rax, .rax);
        try a.cmpRegReg(.rax, .rdx);
        try a.cmovccRegReg(.a, .rdx, .rax);
        a.bind(retry);
        try a.movRegMem(.rdi, .r9, data);
        try a.movRegImm32(.r10, 1); // MREMAP_MAYMOVE
        try linux(a, 25);
        try a.cmpRegImm32(.rax, -4095);
        try a.jcc(.b, moved);
        try a.cmpRegReg(.rdx, .r8);
        try a.jcc(.e, failed);
        try a.movRegReg(.rdx, .r8);
        try a.jmp(retry);
        a.bind(map);
        try a.movRegReg(.rsi, .rdx);
        try a.push(.r9);
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegImm32(.rdx, 3);
        try a.movRegImm32(.r10, 34);
        try a.movRegImm32Sx(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try linux(a, 9);
        try a.pop(.r9);
        try a.cmpRegImm32(.rax, -4095);
        try a.jcc(.ae, failed);
        try a.movRegReg(.rdx, .rsi);
        a.bind(moved);
        try a.movMemReg(.r9, data, .rax);
        try a.movMemReg(.r9, capacity, .rdx);
        try a.cmpRegImm32(.rdx, 65536);
        try a.jcc(.b, done);
        try a.movRegReg(.rdi, .rax);
        try a.movRegReg(.rsi, .rdx);
        try a.cmpRegImm32(.rsi, 2097152);
        try a.jcc(.b, populate);
        try a.movRegImm32(.rdx, 14); // MADV_HUGEPAGE
        try a.jmp(advice);
        a.bind(populate);
        try a.movRegImm32(.rdx, 23); // MADV_POPULATE_WRITE
        a.bind(advice);
        try linux(a, 28); // advice failure cannot invalidate a mapping
        try a.jmp(done);
        a.bind(l.release);
        try a.movRegReg(.r9, .rdi);
        try a.movRegMem(.rsi, .rdi, capacity);
        try a.cmpRegImm32(.rsi, 0);
        try a.jcc(.e, done);
        try a.movRegMem(.rdi, .rdi, data);
        try linux(a, 11);
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.ne, failed);
        inline for (.{ data, length, capacity }) |k| try a.movMemReg(.r9, k, .rax);
        a.bind(done);
        try a.xorRegReg(.rax, .rax);
        try a.ret();
        a.bind(failed);
        try a.movRegImm32(.rax, 1);
        try a.ret();
    }
};
