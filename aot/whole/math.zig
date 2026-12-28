//! Native math entries. One descending argument span, no temporary array.
//! rdi counts remaining arguments, r10 is the one-based diagnostic index.
const std = @import("std");
const x = @import("../../src/x64.zig");
const F = @import("ir.zig").Library;
const lib = @import("library.zig");
const machine = @import("machine.zig");
const A = x.Assembler;

pub fn field(key: []const u8) ?F {
    inline for ([_]F{ .abs, .floor, .min, .max, .fmod }) |f| if (std.mem.eql(u8, key, f.name())) return f;
    return null;
}

pub fn emit(ctx: anytype, f: F) !void {
    const a = ctx.a;
    const missing = try a.label();
    const invalid = try a.label();
    const finish = try a.label();
    try a.movRegReg(.rdi, .rcx);
    try a.movRegImm32(.r10, 1);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.e, missing);
    try load(a, invalid);
    try a.movRegReg(.rax, .rcx);
    try a.movRegReg(.r8, .r9);
    switch (f) {
        .floor => try machine.floorNumber(a),
        .abs => {
            const fp = try a.label();
            try a.cmpRegImm32(.r8, 2);
            try a.jcc(.e, fp);
            try a.cmpRegImm32(.rax, 0);
            try a.jcc(.ge, finish);
            try a.negReg(.rax);
            try a.jmp(finish);
            a.bind(fp);
            try a.movRegImm64(.rcx, 0x7fffffffffffffff);
            try a.andRegReg(.rax, .rcx);
        },
        .min, .max => {
            const loop = try a.label();
            a.bind(loop);
            try a.subRegImm32(.rdi, 1);
            try a.jcc(.e, finish);
            try a.incReg(.r10);
            try load(a, invalid);
            // Preserve the winning subtype; unordered and equal keep the first.
            try a.push(.rcx);
            try a.push(.rax);
            try machine.compareExact(a);
            try a.pop(.rax);
            try a.pop(.rcx);
            try a.jcc(.p, loop);
            const beyond: x.Cond = if (f == .max) .b else .a;
            try a.cmovccRegReg(beyond, .rax, .rcx);
            try a.cmovccRegReg(beyond, .r8, .r9);
            try a.jmp(loop);
        },
        .fmod => {
            try a.incReg(.r10);
            try a.cmpRegImm32(.rdi, 2);
            try a.jcc(.b, missing);
            try load(a, invalid);
            try modulus(ctx, finish);
        },
        else => unreachable,
    }
    a.bind(finish);
    try a.movRegReg(.rdx, .r8);
    try lib.result(a, 1);
    a.bind(missing);
    if (f == .min or f == .max) {
        try lib.diagnostic(ctx, try std.fmt.allocPrint(ctx.arena, "bad argument #1 to '{s}' (value expected)\n", .{f.name()}));
    } else {
        try a.movRegImm32Sx(.r9, -1);
    }
    a.bind(invalid);
    const ordinary = try a.label();
    try a.cmpRegImm32(.r11, 0);
    try a.jcc(.e, ordinary);
    // Method receivers accepted here are tables, so the first check fails.
    try lib.diagnostic(ctx, try std.fmt.allocPrint(ctx.arena, "calling '{s}' on bad self (number expected, got table)\n", .{f.name()}));
    a.bind(ordinary);
    try badNumber(ctx, f);
}

fn load(a: *A, invalid: x.Label) !void {
    try a.subRegImm32(.rsi, 16);
    try a.movRegMem(.rcx, .rsi, 0);
    try a.movRegMem(.r9, .rsi, 8);
    try a.cmpRegImm32(.r9, 1);
    try a.jcc(.b, invalid);
    try a.cmpRegImm32(.r9, 2);
    try a.jcc(.a, invalid);
}

fn modulus(ctx: anytype, finish: x.Label) !void {
    const a = ctx.a;
    const fp = try a.label();
    const zero = try a.label();
    const normal = try a.label();
    try a.cmpRegImm32(.r8, 2);
    try a.jcc(.e, fp);
    try a.cmpRegImm32(.r9, 2);
    try a.jcc(.e, fp);
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, zero);
    try a.cmpRegImm32(.rcx, -1);
    try a.jcc(.ne, normal);
    try a.xorRegReg(.rax, .rax);
    try a.jmp(finish);
    a.bind(normal);
    try a.cqo();
    try a.idivReg(.rcx);
    try a.movRegReg(.rax, .rdx);
    try a.jmp(finish);
    a.bind(zero);
    try lib.diagnostic(ctx, "bad argument #2 to 'fmod' (zero)\n");
    a.bind(fp);
    try ctx.v.number(.rax, .r8, x.xmm0);
    try ctx.v.number(.rcx, .r9, x.xmm1);
    try a.subRegImm32(.rsp, 16);
    try machine.remainder(a);
    try a.addRegImm32(.rsp, 16);
    try a.movqRegXmm(.rax, x.xmm0);
    try a.movRegImm32(.r8, 2);
}

// Construct only the failing message, in the caller's 320-byte scratch.
// Returning a slice above rsp keeps it intact while the caller flushes stdout.
fn badNumber(ctx: anytype, f: F) !void {
    const a = ctx.a;
    const render = try a.label();
    inline for (.{ .{ 0, "nil" }, .{ 3, "boolean" }, .{ 5, "string" }, .{ 6, "table" }, .{ 7, "function" }, .{ -1, "no value" } }) |kind| {
        const next = try a.label();
        if (kind[0] != -1) {
            try a.cmpRegImm32(.r9, kind[0]);
            try a.jcc(.ne, next);
        }
        const suffix = try std.fmt.allocPrint(ctx.arena, " to '{s}' (number expected, got {s})\n", .{ f.name(), kind[1] });
        const label = try a.label();
        try ctx.pool.append(a.gpa, .{ .label = label, .bytes = suffix, .part = .messages });
        try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x35 });
        try a.recordFixup(label);
        try a.movRegImm32(.rcx, @intCast(suffix.len));
        try a.jmp(render);
        a.bind(next);
    }
    a.bind(render);
    try a.movRegReg(.rdi, .rsp);
    try a.addRegImm32(.rdi, 96);
    try a.movRegReg(.r8, .rdi);
    try a.code.appendSlice(a.gpa, &.{ 0xf3, 0xa4 });
    try a.movRegReg(.rax, .r10);
    try a.movRegImm32(.rcx, 10);
    const digit = try a.label();
    a.bind(digit);
    try a.xorRegReg(.rdx, .rdx);
    try a.idivReg(.rcx);
    try a.addRegImm32(.rdx, '0');
    try a.subRegImm32(.r8, 1);
    try a.movByteMemReg(.r8, 0, .rdx);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.ne, digit);
    const prefix = "bad argument #";
    try a.subRegImm32(.r8, prefix.len);
    for (prefix, 0..) |ch, i| try a.movByteMemImm(.r8, @intCast(i), ch);
    try a.movRegReg(.rsi, .r8);
    try a.movRegReg(.rdx, .rdi);
    try a.subRegReg(.rdx, .rsi);
    try a.movRegImm32Sx(.rcx, -1);
    try a.ret();
}
