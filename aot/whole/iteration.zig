//! Generic for calls use the bytecode's reserved result window. Preserve
//! the iterator, state and hidden control across arbitrary script calls.
const ir = @import("ir.zig");
const lift = @import("lift.zig");

pub fn step(builder: *lift.Builder, block: ir.Block, regs: []ir.Type, a: u16, count: u16) !void {
    const callee = regs[a];
    const base = block.base + a;
    if (callee.kind == .library) {
        const g = &builder.graph;
        g.functions = true;
        try g.add(.{ .invoke = .{ .library = @fromBackingInt(@intCast(callee.info)), .table_step = regs[a + 1].kind == .table, .dst = base + 3, .args = .{ .first = base + 1, .fixed = 2, .count = 2 }, .want = count, .target = null, .info = "", .call_name = "" } });
        @memset(regs[a + 3 ..][0..count], .{ .kind = .mixed });
        return;
    }
    if (!callee.tagged()) return error.UnsupportedIterator;
    for (0..3) |i| {
        const src = base + @as(ir.Id, @intCast(i));
        try builder.graph.add(.{ .copy = .{ .dst = src + 3, .src = .{ .reg = src } } });
    }
    try @import("calls.zig").invoke(builder, callee, regs[a + 1 ..][0..2], regs[a + 3 ..], base + 3, count, false, block);
}
// A known iterator over a proved table needs no span or result adjustment.
// Reprobe the live table every step: the body can delete, append or resize.
pub fn direct(ctx: anytype, c: ir.Invoke) !void {
    const a = ctx.a;
    const v = ctx.v;
    try v.read(c.args.first, .rdi);
    try v.load(.{ .reg = c.args.first + 1 }, .rsi, .rdx);
    const empty = try a.label();
    const done = try a.label();
    try advance(ctx, c.library.?, empty);
    try v.save(c.dst, .rsi, .rdx);
    if (c.want > 1) {
        try a.movRegMem(.rcx, .rax, 16);
        try a.movRegMem(.rdx, .rax, 24);
        try v.save(c.dst + 1, .rcx, .rdx);
    }
    try a.jmp(done);
    a.bind(empty);
    try a.xorRegReg(.rax, .rax);
    for (0..@min(2, c.want)) |i| try v.save(c.dst + @as(ir.Id, @intCast(i)), .rax, .rax);
    a.bind(done);
    if (c.want > 2) {
        try a.xorRegReg(.rax, .rax);
        for (2..c.want) |i| try v.save(c.dst + @as(ir.Id, @intCast(i)), .rax, .rax);
    }
}

pub fn advance(ctx: anytype, f: ir.Library, empty: @import("../../src/x64.zig").Label) !void {
    const a = ctx.a;
    if (f == .next) {
        try @import("stream.zig").call(a, ctx.tables.?.walk.?);
        try a.cmpRegImm32(.rax, 0);
        return a.jcc(.e, empty);
    }
    const step_label = try a.label();
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.e, step_label);
    try a.xorRegReg(.rsi, .rsi);
    try a.movRegImm32(.rdx, 1);
    a.bind(step_label);
    try a.addRegImm32(.rsi, 1);
    try @import("stream.zig").call(a, ctx.tables.?.probe);
    try a.cmpQwordMemImm32(.rax, 24, 0);
    try a.jcc(.e, empty);
}
