//! A dense allocation is made once at the fill boundary, never per row.
//! Linux anonymous zero pages provide nil slots; slot zero is reserved.
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
pub fn reserve(v: V, id: u32, flags: bool, fail: x.Label) !void {
    const a = v.a;
    const done = try a.label();
    try v.read(id, .rax);
    try a.cmpRegMem(.rsi, .rax, 8);
    try a.jcc(.le, done);
    try a.movRegImm64(.rdx, 0x07fffffffffffffe);
    try a.cmpRegReg(.rsi, .rdx);
    try a.jcc(.a, fail);
    try a.movMemReg(.rax, 8, .rsi);
    try a.addRegImm32(.rsi, 1);
    if (!flags) try a.shlRegImm8(.rsi, 4);
    try a.xorRegReg(.rdi, .rdi);
    try a.movRegImm32(.rdx, 3);
    try a.movRegImm32(.r10, 0x22);
    try a.movRegImm64(.r8, -1);
    try a.xorRegReg(.r9, .r9);
    try a.movRegImm32(.rax, 9);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.l, fail);
    try v.read(id, .rdx);
    try a.movMemReg(.rdx, 16, .rax);
    a.bind(done);
}
