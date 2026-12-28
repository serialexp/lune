//! All CLI arguments must be valid UTF-8 before the first script effect.
//! Linux supplies argv[argc] = NULL. argv[0] names the executable, not a
//! script argument; the source path is known at compilation.
const x = @import("../../src/x64.zig");
const Asm = x.Assembler;
const diagnostic = "mahina: error: command-line argument is not valid UTF-8\n";
pub fn emit(a: *Asm) !void {
    const loop = try a.label();
    const ready = try a.label();
    const validation = try a.label();
    const msg = try a.label();
    try a.movRegReg(.rbx, .rsp);
    try a.addRegImm32(.rbx, 8);
    a.bind(loop);
    try a.addRegImm32(.rbx, 8);
    try a.movRegMem(.rdi, .rbx, 0);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.e, ready);
    try a.code.append(a.gpa, 0xe8);
    try a.recordFixup(validation);
    try a.testRegImm32(.rax, 1);
    try a.jcc(.ne, loop);
    try a.movRegImm32(.rdi, 2);
    try a.movRegImm32(.rdx, diagnostic.len);
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x35 });
    try a.recordFixup(msg);
    try a.movRegImm32(.rax, 1);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
    try a.movRegImm32(.rdi, 1);
    try a.movRegImm32(.rax, 60);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
    a.bind(msg);
    try a.code.appendSlice(a.gpa, diagnostic);
    try @import("elf.zig").alignLeaf(a);
    a.bind(validation);
    try a.code.appendSlice(a.gpa, @embedFile("utf8-leaf"));
    a.bind(ready);
}
