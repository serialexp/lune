//! Gate 4 compact layout. Lower endpoints, never rounded to nearest.
const std = @import("std");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const exact = @import("cli_number_exact.zig");
const A = x.Assembler;
const Tables = struct { coarse: [24]u128, exp: [24]i16, fine: [28]u64 };
fn tables() Tables {
    @setEvalBranchQuota(100000);
    var t: Tables = undefined;
    for (0..24) |i| {
        const q = @as(i32, @intCast(i)) * 28 - 342;
        var p: comptime_int = 1;
        for (0..@abs(q)) |_| p *= 5;
        var e: i32 = 0;
        while (p >> @as(u16, @intCast(e + 1)) != 0) e += 1;
        if (q < 0) e = -e - 1;
        const n = (if (q < 0) 1 else p) << @as(u16, @intCast(@max(0, 127 - e)));
        const d = (if (q < 0) p else 1) << @as(u16, @intCast(@max(0, e - 127)));
        t.coarse[i] = @divFloor(n, d);
        t.exp[i] = @intCast(e);
        if (t.coarse[i] < 1 << 127) @compileError("unnormalized anchor");
    }
    t.fine[0] = 1;
    for (1..28) |i| t.fine[i] = 5 * t.fine[i - 1];
    return t;
}
const data = tables();
fn product(a: *A) !void {
    // rax=m, rsi=f, rdi=coarse. Accumulate high cross terms with carry.
    try rt.raw(a, &.{ 0xf3, 0x48, 0x0f, 0xbd, 0xc8 }); // lzcnt rcx,rax
    try a.shlRegCl(.rax);
    try a.subRegReg(.r15, .rcx);
    try rt.raw(a, &.{ 0xf3, 0x48, 0x0f, 0xbd, 0xce }); // lzcnt rcx,rsi
    try a.shlRegCl(.rsi);
    try a.subRegReg(.r15, .rcx);
    try rt.raw(a, &.{ 0x48, 0xf7, 0xe6 }); // mul rsi
    try a.movRegReg(.r8, .rdx);
    try rt.raw(a, &.{ 0x48, 0xf7, 0x67, 8 }); // mul qword [rdi+8]
    try a.movRegReg(.r9, .rdx);
    try a.movRegReg(.rax, .r8);
    try rt.raw(a, &.{ 0x48, 0xf7, 0x27 }); // mul qword [rdi]
    try a.movRegReg(.r10, .rdx);
    try a.movRegReg(.rax, .r8);
    try rt.raw(a, &.{ 0x48, 0xf7, 0x67, 8 }); // mul qword [rdi+8]
    for ([_]x.Reg{ .r9, .r10 }) |r| {
        try a.addRegReg(.rax, r);
        try rt.raw(a, &.{ 0x48, 0x83, 0xd2, 0 });
    } // adc rdx,0
    try rt.raw(a, &.{ 0xf3, 0x48, 0x0f, 0xbd, 0xca }); // lzcnt rcx,rdx
    try rt.raw(a, &.{ 0x48, 0x0f, 0xa5, 0xc2 }); // shld rdx,rax,cl
    try a.subRegReg(.r15, .rcx);
}
pub fn emit(a: *A, l: exact.Labels) !void {
    const coarse = try a.label();
    const retry = try a.label();
    const restore = try a.label();
    // q+342 in 0..650. floor(2341*n/65536)==n/28 on this interval.
    try a.movRegReg(.r13, .r15);
    try a.movRegReg(.rcx, .r15);
    try a.addRegImm32(.rcx, 342);
    try a.imulRegRegImm32(.rdx, .rcx, 2341);
    try a.shrRegImm8(.rdx, 16);
    try a.imulRegRegImm32(.rax, .rdx, 28);
    try a.subRegReg(.rcx, .rax);
    try rt.address(a, .rdi, coarse);
    try a.loadRegMemSib(.rsi, .rdi, .rcx, 8, false, 432);
    try a.loadRegMemSib(.rax, .rdi, .rdx, 2, true, 384);
    try a.addRegReg(.r15, .rax);
    try a.addRegImm32(.r15, 128);
    try a.shlRegImm8(.rdx, 4);
    try a.addRegReg(.rdi, .rdx);
    try a.movRegMem(.rax, .rbp, 8);
    try product(a);
    // Leave reduced precision and overflow boundaries to exact division.
    try a.cmpRegImm32(.r15, -1022);
    try a.jcc(.l, restore);
    try a.cmpRegImm32(.r15, 1023);
    try a.jcc(.g, l.inf);
    // Truncated tail <19 high-word units, products <16 low-word
    // units. A lower endpoint above halfway is unambiguously up.
    try a.movRegReg(.rcx, .rdx);
    try a.andRegImm32(.rcx, 2047);
    try a.shrRegImm8(.rdx, 11);
    try a.movRegReg(.r13, .rdx);
    try a.cmpRegImm32(.rcx, 1024);
    try a.jcc(.a, l.up);
    try a.cmpRegImm32(.rcx, 1004);
    try a.jcc(.b, l.pack);
    try a.jmp(retry);
    a.bind(restore);
    try a.movRegReg(.r15, .r13);
    try a.cmpQwordMemImm8(.rsp, exact.sticky, 0);
    try a.jcc(.e, l.fives);
    a.bind(retry);
    try a.movMemImm32(.rsp, exact.limit, 800);
    try a.jmp(l.restart);
    a.bind(coarse);
    try rt.raw(a, std.mem.asBytes(&data.coarse));
    try rt.raw(a, std.mem.asBytes(&data.exp));
    try rt.raw(a, std.mem.asBytes(&data.fine));
}
test "aot.cli number compact lookup indexes cover every decimal exponent" {
    for (0..651) |n| try std.testing.expect(n * 2341 >> 16 == n / 28);
}
