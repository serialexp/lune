//! First-class installed functions. Descriptors live in process storage,
//! permanently marked and disjoint from reclaimable script environments.
//! Both direct and indirect entries consume rsi/rcx (descending span/count)
//! and return the ordinary adjusted first value and span. A negative count
//! returns diagnostic bytes to the *caller*, which owns location and trace.
const std = @import("std");
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const F = ir.Library;
const V = @import("machine.zig").ValueCode;
const call = @import("stream.zig").call;
const heap = @import("heap.zig");
const count = @typeInfo(F).@"enum".field_names.len;
const stride = 64;
fn mask(used: u64) u64 {
    var bits = used;
    if (used & (@as(u64, 1) << @backingInt(F.ipairs)) != 0) bits |= @as(u64, 1) << @backingInt(F.inext);
    if (used & (@as(u64, 1) << @backingInt(F.pairs)) != 0) bits |= @as(u64, 1) << @backingInt(F.next);
    return bits;
}
pub fn space(used: u64) i32 {
    return @as(i32, @popCount(mask(used))) * stride;
}
pub const Code = struct {
    entries: [count]?x.Label = @splat(null),
    offsets: [count]i32 = @splat(0),
    failure: ?x.Label = null,

    pub fn address(c: Code, a: *A, f: F, reg: x.Reg) !void {
        try a.movRegReg(reg, .r15);
        try a.addRegImm32(reg, c.offsets[@backingInt(f)]);
    }
    pub fn start(c: *Code, a: *A, g: *const ir.Graph, base: i32) !void {
        var bits = mask(g.libraries);
        var off = base;
        while (bits != 0) : (bits &= bits - 1) {
            const i = @ctz(bits);
            const label = try a.label();
            c.offsets[i] = off;
            c.entries[i] = label;
            try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x05 });
            try a.recordFixup(label);
            try a.movMemReg(.r15, off, .rax);
            try a.movMemImm32(.r15, off + 8, -1);
            try a.movMemImm32(.r15, off + heap.mark, 1);
            try a.movMemImm32(.r15, off + heap.display_id, 0);
            try a.movMemImm32(.r15, off + heap.identity, -1 - @as(i32, i));
            if (g.initial[i]) |id| {
                try c.address(a, @fromBackingInt(@intCast(i)), .rax);
                try a.movMemReg(.r15, V.offset(id), .rax);
                try a.movMemImm32(.r15, V.offset(id) + 8, 7);
            }
            off += stride;
        }
    }
    pub fn check(c: *Code, ctx: anytype) !void {
        const a = ctx.a;
        const ok = try a.label();
        try a.cmpRegImm32(.rcx, 0);
        try a.jcc(.ge, ok);
        if (c.failure == null) c.failure = try a.label();
        try call(a, c.failure.?);
        const prefix = try std.fmt.allocPrint(ctx.arena, "mahina: runtime error: {s}:{d}: ", .{ ctx.path, ctx.line });
        try a.recordFixup(try ctx.faults.intern(ctx, prefix, false));
        try a.recordFixup(try ctx.faults.intern(ctx, try ctx.trace(), true));
        a.bind(ok);
    }
    pub fn finish(c: Code, ctx: anytype) !void {
        const a = ctx.a;
        if (c.failure) |fail| {
            a.bind(fail);
            try a.pop(.rbx);
            try a.push(.rsi);
            try a.push(.rdx);
            try call(a, ctx.stream.flush);
            try @import("faults.zig").pieceAtCursor(ctx);
            try a.pop(.rdx);
            try a.pop(.rsi);
            try a.movRegImm32(.rdi, 2);
            try call(a, ctx.stream.raw);
            try @import("faults.zig").pieceAtCursor(ctx);
            try a.jmp(ctx.fail);
        }
        for (c.entries, 0..) |entry, i| {
            a.bind(entry orelse continue);
            const f: F = @fromBackingInt(@intCast(i));
            switch (f) {
                .ipairs, .inext, .next, .pairs => try iterator(ctx, f),
                .abs, .floor, .min, .max, .fmod => try @import("math.zig").emit(ctx, f),
            }
        }
    }
};

fn bad(ctx: anytype, f: F, got: []const u8) !void {
    return diagnostic(ctx, try std.fmt.allocPrint(ctx.arena, "bad argument #1 to '{s}' (table expected, got {s})\n", .{ f.name(), got }));
}
pub fn diagnostic(ctx: anytype, bytes: []const u8) !void {
    const a = ctx.a;
    const label = try a.label();
    try ctx.pool.append(a.gpa, .{ .label = label, .bytes = bytes, .part = .messages });
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x35 });
    try a.recordFixup(label);
    try a.movRegImm32(.rdx, @intCast(bytes.len));
    try a.movRegImm32Sx(.rcx, -1);
    try a.ret();
}
// The caller reserves 320 scratch bytes above the native return PC. No
// collection or further call occurs between publication and adjustment.
pub fn result(a: *A, n: u32) !void {
    try a.movRegReg(.rsi, .rsp);
    try a.addRegImm32(.rsi, 56);
    try a.movRegImm32(.rcx, n);
    try a.movMemReg(.rsi, -16, .rax);
    try a.movMemReg(.rsi, -8, .rdx);
    try a.ret();
}
fn iterator(ctx: anytype, f: F) !void {
    const a = ctx.a;
    const valid = try a.label();
    const missing = try a.label();
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, missing);
    try a.movRegMem(.rdi, .rsi, -16);
    try a.movRegMem(.rax, .rsi, -8);
    try a.cmpRegImm32(.rax, 6);
    try a.jcc(.e, valid);
    inline for (.{ .{ 0, "nil" }, .{ 3, "boolean" }, .{ 5, "string" }, .{ 7, "function" } }) |kind| {
        const next = try a.label();
        try a.cmpRegImm32(.rax, kind[0]);
        try a.jcc(.ne, next);
        try bad(ctx, f, kind[1]);
        a.bind(next);
    }
    try bad(ctx, f, "number");
    a.bind(missing);
    try bad(ctx, f, "no value");
    a.bind(valid);
    if (f == .ipairs or f == .pairs) {
        try ctx.library.address(a, if (f == .ipairs) .inext else .next, .rax);
        try a.movRegImm32(.rdx, 7);
        try a.movMemReg(.rsp, 24, .rdi);
        try a.movMemImm32(.rsp, 32, 6);
        try a.movMemImm32(.rsp, 8, 0);
        try a.movMemImm32(.rsp, 16, @intFromBool(f == .ipairs));
        return result(a, 3);
    }
    const step = try a.label();
    const empty = try a.label();
    try a.xorRegReg(.rdx, .rdx);
    try a.cmpRegImm32(.rcx, 2);
    try a.jcc(.b, step);
    try a.movRegMem(.rdx, .rsi, -24);
    try a.movRegMem(.rsi, .rsi, -32);
    a.bind(step);
    try @import("iteration.zig").advance(ctx, f, empty);
    try a.movRegMem(.rcx, .rax, 16);
    try a.movMemReg(.rsp, 24, .rcx);
    try a.movRegMem(.rcx, .rax, 24);
    try a.movMemReg(.rsp, 32, .rcx);
    try a.movRegReg(.rax, .rsi);
    try result(a, 2);
    a.bind(empty);
    try a.xorRegReg(.rax, .rax);
    try a.xorRegReg(.rdx, .rdx);
    try result(a, 1);
}
