//! A single variable expression, with the domain on which *every* intermediate
//! operation is lossless. Coefficients stay unreduced until the explicit `%`.
const x64 = @import("../../src/x64.zig");
const Asm = x64.Assembler;
const ir = @import("ir.zig");
const Op = ir.Binary;
const unsupported = error.UnsupportedOperation;
const max = 0x7fffffffffffffff;
pub const Linear = struct {
    scale: u64 = 1,
    bias: u64 = 0,
    modulus: ?u32 = null,
    pub fn combine(op: Op, x: Linear, y: Linear, limit: *u64) !Linear {
        if (x.modulus != null or y.modulus != null) return unsupported;
        if (op == .mod) {
            if (y.scale != 0 or y.bias == 0 or y.bias > 0xffffffff) return unsupported;
            return .{ .scale = x.scale % y.bias, .bias = x.bias % y.bias, .modulus = @intCast(y.bias) };
        }
        const a: u128, const b: u128 = switch (op) {
            .add => .{ x.scale + y.scale, x.bias + y.bias },
            .mul => if (x.scale == 0 or y.scale == 0) .{ @as(u128, x.scale) * y.bias + @as(u128, y.scale) * x.bias, @as(u128, x.bias) * y.bias } else return unsupported,
            else => return unsupported,
        };
        if (a > max or b > max) return unsupported;
        if (a != 0) limit.* = @min(limit.*, @as(u64, @intCast((max - b) / a)));
        return .{ .scale = @intCast(a), .bias = @intCast(b) };
    }
};
pub const Fold = struct { bound: ir.Id, dst: ir.Id, initial: u32, body: Linear };
// Unsigned product plus offset fits u64 because all residues are below a
// u32 modulus. r8=count, r9=state, r10=scale, r11=bias, rcx=modulus.
fn apply(a: *Asm, x: x64.Reg, offset: bool) !void {
    try a.movRegReg(.rax, x);
    try a.imulRegReg(.rax, .r10);
    if (offset) try a.addRegReg(.rax, .r11);
    try a.xorRegReg(.rdx, .rdx);
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0xf7, 0xf1 }); // div rcx
    try a.movRegReg(x, .rdx);
}
pub fn emit(v: @import("machine.zig").ValueCode, f: Fold) !void {
    const a = v.a;
    try v.load(.{ .reg = f.bound }, .rax, .r8);
    const ready = try a.label();
    const clamp = try a.label();
    try a.cmpRegImm32(.r8, 2);
    try a.jcc(.ne, ready);
    // For a unit loop starting at one, truncation is floor on positive
    // limits. Saturate +2^63 and above: the integer induction exits on wrap.
    try a.movqXmmReg(x64.xmm0, .rax);
    try a.movRegImm64(.rcx, 0x43e0000000000000);
    try a.movqXmmReg(x64.xmm1, .rcx);
    try a.ucomisdRegReg(x64.xmm0, x64.xmm1);
    try a.jcc(.ae, clamp);
    try a.cvttsd2siRegReg(.rax, x64.xmm0);
    try a.jmp(ready);
    a.bind(clamp);
    try a.movRegImm64(.rax, max);
    try a.jmp(ready);
    a.bind(ready);
    const done = try a.label();
    try a.movRegImm32(.r9, f.initial);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.le, done);
    const m = f.body.modulus.?;
    try a.movRegImm32(.rcx, m);
    try a.movRegImm32(.r11, @intCast(f.body.bias));
    if (f.body.scale == 1) {
        // (initial + n * bias) mod m; first reduce n to avoid overflow.
        try a.xorRegReg(.rdx, .rdx);
        try a.code.appendSlice(a.gpa, &.{ 0x48, 0xf7, 0xf1 });
        try a.movRegReg(.rax, .rdx);
        try a.imulRegReg(.rax, .r11);
        try a.addRegReg(.rax, .r9);
        try a.xorRegReg(.rdx, .rdx);
        try a.code.appendSlice(a.gpa, &.{ 0x48, 0xf7, 0xf1 });
        try a.movRegReg(.r9, .rdx);
    } else {
        try a.movRegReg(.r8, .rax);
        try a.movRegImm32(.r10, @intCast(f.body.scale));
        const loop = try a.label();
        const skip = try a.label();
        a.bind(loop);
        try a.testRegImm32(.r8, 1);
        try a.jcc(.e, skip);
        try apply(a, .r9, true);
        a.bind(skip);
        try a.shrRegImm8(.r8, 1);
        try a.jcc(.e, done);
        try apply(a, .r11, true);
        try apply(a, .r10, false);
        try a.jmp(loop);
    }
    a.bind(done);
    try v.write(f.dst, .r9);
    try v.tag(f.dst, 1);
}
