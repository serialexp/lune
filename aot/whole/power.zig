//! Positive constant powers. Like tier zero, multiply in increasing bit
//! order at normal precision and round to subnormal only once, at the end.
//! Normalization to [1,2) instead of [0.5,1) differs by exact powers of two
//! at every multiplication. At n<=16 every intermediate is below 2^16.
const std = @import("std");
const x = @import("../../src/x64.zig");
const ir = @import("ir.zig");
pub fn exponent(v: ir.Operand) ?u8 {
    const n: i64 = switch (v) {
        .int => v.int,
        .float => if (v.float >= 0 and v.float <= 16 and @floor(v.float) == v.float) @intFromFloat(v.float) else return null,
        else => return null,
    };
    return if (n >= 0 and n <= 16) @intCast(n) else null;
}
// xmm0 in/out. rax, rcx, rdx, xmm1 scratch.
pub fn emit(a: *x.Assembler, n: u8) !void {
    if (n == 0) return a.movsdRegRip(x.xmm0, try a.constF64(@bitCast(@as(f64, 1))));
    const done = try a.label();
    const ordered = try a.label();
    try a.ucomisdRegReg(x.xmm0, x.xmm0);
    try a.jcc(.np, ordered);
    try a.movsdRegRip(x.xmm0, try a.constF64(@bitCast(std.math.nan(f64))));
    try a.jmp(done);
    a.bind(ordered);
    if (n > 1) {
        const tiny = try a.label();
        const huge = try a.label();
        const special = try a.label();
        try a.movqRegXmm(.rax, x.xmm0);
        try a.movRegReg(.rcx, .rax);
        try a.shrRegImm8(.rcx, 52);
        try a.andRegImm32(.rcx, 2047);
        try a.subRegImm32(.rcx, 1023);
        try a.imulRegRegImm32(.rcx, .rcx, n);
        try a.cmpRegImm32(.rcx, -1075 - @as(i32, n));
        try a.jcc(.l, tiny);
        try a.cmpRegImm32(.rcx, 1023);
        try a.jcc(.g, huge);
        // All subnormal bases have already gone to tiny.
        try a.movRegImm64(.rdx, @bitCast(@as(u64, 0x800fffffffffffff)));
        try a.andRegReg(.rax, .rdx);
        try a.movRegImm64(.rdx, 0x3ff0000000000000);
        try a.orRegReg(.rax, .rdx);
        try a.movqXmmReg(x.xmm1, .rax);
        var bits = n;
        var first = true;
        while (bits != 0) : (bits >>= 1) {
            if (bits & 1 != 0) {
                if (first) try a.movapsRegReg(x.xmm0, x.xmm1) else try a.mulsdRegReg(x.xmm0, x.xmm1);
                first = false;
            }
            if (bits > 1) try a.mulsdRegReg(x.xmm1, x.xmm1);
        }
        const scale = try a.label();
        try a.cmpRegImm32(.rcx, -1022);
        try a.jcc(.ge, scale);
        // Scale by the exact normal residual first, then by 2^-1022.
        try a.addRegImm32(.rcx, 1022);
        try a.shlRegImm8(.rcx, 52);
        try a.movqRegXmm(.rax, x.xmm0);
        try a.addRegReg(.rax, .rcx);
        try a.movqXmmReg(x.xmm0, .rax);
        try a.movRegImm32Sx(.rcx, -1022);
        a.bind(scale);
        try a.addRegImm32(.rcx, 1023);
        try a.shlRegImm8(.rcx, 52);
        try a.movqXmmReg(x.xmm1, .rcx);
        try a.mulsdRegReg(x.xmm0, x.xmm1);
        try a.jmp(done);
        a.bind(tiny);
        try a.xorRegReg(.rdx, .rdx);
        try a.jmp(special);
        a.bind(huge);
        try a.movRegImm64(.rdx, 0x7ff0000000000000);
        a.bind(special);
        if (n & 1 != 0) {
            try a.shrRegImm8(.rax, 63);
            try a.shlRegImm8(.rax, 63);
            try a.orRegReg(.rdx, .rax);
        }
        try a.movqXmmReg(x.xmm0, .rdx);
    }
    a.bind(done);
}
test "aot.constant exponent generated bits against tier zero" {
    const pages = @import("../../src/nativegen_mcode.zig");
    if (!pages.is_x64_linux) return error.SkipZigTest;
    const oracle = @import("../../src/fmath.zig").powRuntime;
    var seed: u64 = 0x3bb331c90a7de648;
    for (0..17) |n| {
        var a = x.Assembler.init(std.testing.allocator);
        defer a.deinit();
        try emit(&a, @intCast(n));
        try a.ret();
        try a.resolve();
        var page = try pages.mapExecutable(a.code.items);
        defer page.deinit();
        const run = page.entry(fn (f64) callconv(.c) f64);
        const edges = [_]u64{ 0, 1, 0xfffffffffffff, 0x10000000000000, 0x7fefffffffffffff, 0x7ff0000000000000, 0x7ff0000000000001, 0x7ff8000000000000 };
        for (0..65536) |i| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            const value: f64 = @bitCast(if (i < 16) edges[i / 2] | (@as(u64, i & 1) << 63) else seed);
            try std.testing.expect(@as(u64, @bitCast(run(value))) == @as(u64, @bitCast(oracle(value, @floatFromInt(n)))));
        }
    }
}
