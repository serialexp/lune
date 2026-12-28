//! Width-27 decomposition verified against exact division for every reachable
//! factor by aot/bounds/cli-print-v2/search.zig. Both payloads are derived
//! from the same anchors at compiler build time, never from program values.
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const std = @import("std");
const A = x.Assembler;
pub const split = 256;
const Tables = struct {
    coarse: [24][3]u64,
    fine: [27]u64,
    direct: [617]u128,
};

fn tables() Tables {
    @setEvalBranchQuota(50000);
    const step: u256 = 7450580596923828125;
    var anchors: [24]u256 = undefined;
    anchors[11] = 1 << 191;
    for (12..24) |i| {
        const product = anchors[i - 1] * step;
        const shift: u8 = if (product >= 1 << 254) 63 else 62;
        anchors[i] = ((product - 1) >> shift) + 1;
    }
    for (0..11) |i| {
        const prev = anchors[11 - i];
        const shift: u8 = if ((prev >> 128) < 2 * step) 63 else 62;
        anchors[10 - i] = ((prev << shift) - 1) / step + 1;
    }
    var result: Tables = undefined;
    for (anchors, 0..) |v, i| result.coarse[i] = .{ @truncate(v), @truncate(v >> 64), @truncate(v >> 128) };
    var f: u64 = 1;
    for (&result.fine) |*v| {
        v.* = f << @intCast(@clz(f));
        f *= 5;
    }
    for (&result.direct, 5..) |*v, u| {
        const prod = anchors[u / 27] * result.fine[u % 27];
        const shift: u8 = if (prod >= 1 << 255) 128 else 127;
        v.* = @intCast((prod >> shift) + 1);
    }
    return result;
}
const payload = tables();

pub fn data(a: *A, count: usize) !void {
    if (count >= split) return rt.raw(a, std.mem.asBytes(&payload.direct));
    try rt.raw(a, std.mem.asBytes(&payload.coarse));
    try rt.raw(a, std.mem.asBytes(&payload.fine));
}

// Input rdi = -k in [-292,324]. Output r9:r8 = normalized floor + 1.
pub fn lookup(a: *A, base: x.Label, count: usize) !void {
    try rt.address(a, .r11, base);
    if (count >= split) {
        try a.addRegImm32(.rdi, 292);
        try a.shlRegImm8(.rdi, 4);
        try a.addRegReg(.r11, .rdi);
        try a.movRegMem(.r8, .r11, 0);
        try a.movRegMem(.r9, .r11, 8);
        return;
    }
    try a.addRegImm32(.rdi, 297);
    try a.imulRegRegImm32(.rcx, .rdi, 2428);
    try a.shrRegImm8(.rcx, 16);
    try a.imulRegRegImm32(.rax, .rcx, 27);
    try a.subRegReg(.rdi, .rax);
    try a.loadRegMemSib(.r10, .r11, .rdi, 8, false, 24 * 24);
    try a.imulRegRegImm32(.rcx, .rcx, 24);
    try a.addRegReg(.r11, .rcx);
    inline for (0..3) |i| {
        try a.movRegMem(.rax, .r11, i * 8);
        try rt.raw(a, &.{ 0x49, 0xf7, 0xe2 }); // mul r10
        if (i != 0) {
            try a.addRegReg(.rax, .rdi);
            try rt.raw(a, &.{ 0x48, 0x83, 0xd2, 0 }); // adc rdx,0
        }
        if (i == 1) try a.movRegReg(.rcx, .rax);
        if (i != 2) try a.movRegReg(.rdi, .rdx);
    }
    const normalized = try a.label();
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.s, normalized);
    try a.addRegReg(.rcx, .rcx);
    try rt.raw(a, &.{ 0x48, 0x11, 0xc0, 0x48, 0x11, 0xd2 }); // adc rax,rax; adc rdx,rdx
    a.bind(normalized);
    try a.addRegImm32(.rax, 1);
    try rt.raw(a, &.{ 0x48, 0x83, 0xd2, 0 });
    try a.movRegReg(.r8, .rax);
    try a.movRegReg(.r9, .rdx);
}
