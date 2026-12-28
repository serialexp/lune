//! Generic for calls use the bytecode's reserved result window. Preserve
//! the iterator, state and hidden control across arbitrary script calls.
const ir = @import("ir.zig");
const lift = @import("lift.zig");

pub fn step(builder: *lift.Builder, block: ir.Block, regs: []ir.Type, a: u16, count: u16) !void {
    const callee = regs[a];
    if (callee.kind != .closure and callee.kind != .mixed) return error.UnsupportedIterator;
    const base = block.base + a;
    for (0..3) |i| {
        const src = base + @as(ir.Id, @intCast(i));
        try builder.graph.add(.{ .copy = .{ .dst = src + 3, .src = .{ .reg = src } } });
    }
    try @import("calls.zig").invoke(builder, callee, regs[a + 1 ..][0..2], regs[a + 3 ..], base + 3, count, false, block);
}
