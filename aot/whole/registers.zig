//! Per-value ABI selection. The generic entry remains valid for all bodies.
//! An unguarded typed signature is legal only if every edge agrees. An
//! unresolved indirect edge may reach any closure: no per-target expansion.
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
const saved = [_]x.Reg{ .r13, .r14 };
const payload = [_]x.Reg{ .rax, .r11 };
const tags = [_]x.Reg{ .rdx, .r12 };
pub fn tag(k: ir.Kind) ?u32 {
    return switch (k) {
        .nil => 0,
        .int => 1,
        .float => 2,
        .boolean => 3,
        .string => 5,
        .table => 6,
        .closure => 7,
        else => null,
    };
}
// Only main can currently prove a direct target before body lowering.
// Merge its solved argument facts once, before analyzing the callee CFGs.
pub fn select(g: *ir.Graph) !void {
    if (g.bodies.len == 0 or !g.options.enabled(.registers)) return;
    for (g.bodies) |b| for (b.graph.ops.items) |op| {
        if (op == .invoke and (op.invoke.target == null or op.invoke.args.count == ir.open or b.graph.body != 0)) return;
    };
    const seen = try g.arena.alloc(bool, g.bodies.len);
    @memset(seen, false);
    for (g.ops.items) |op| if (op == .invoke) {
        const c = op.invoke;
        const id = c.target.?;
        const b = &g.bodies[id];
        if (b.variadic or b.params > 2) continue;
        for (b.signature[0..b.params], 0..) |*k, i| {
            if (!seen[id]) k.* = c.inputs[i] else if (k.* != c.inputs[i]) k.* = .unknown;
        }
        seen[id] = true;
    };
}
pub fn allocate(g: *const ir.Graph, homes: []?x.Reg) void {
    if (g.body == 0 or !g.options.enabled(.registers)) return;
    const b = g.bodies[g.body];
    if (b.params > 2 or b.variadic or b.params == 0) return;
    for (0..b.params) |i| homes[i] = saved[i];
    g.options.note(.registers);
}
pub fn enter(v: V, b: ir.Body) !void {
    const a = v.a;
    if (b.params > 2 or b.variadic) return;
    for (0..b.params) |i| {
        const off = V.offset(@intCast(i));
        if (v.homes[i]) |reg| {
            try a.push(reg);
            try a.movRegReg(reg, payload[i]);
        } else try a.movMemReg(.rdi, off, payload[i]);
        if (tag(b.signature[i])) |t| try a.movMemImm32(.rdi, off + 8, @intCast(t)) else try a.movMemReg(.rdi, off + 8, tags[i]);
    }
}
pub fn savedCount(v: V) usize {
    var n: usize = 0;
    for (0..@min(v.homes.len, 2)) |i| if (v.homes[i] != null) {
        n += 1;
    };
    return n;
}
pub fn leave(v: V) !void {
    var i = savedCount(v);
    while (i != 0) {
        i -= 1;
        try v.a.pop(saved[i]);
    }
}
pub fn args(v: V, c: ir.Invoke, params: u16, b: ?ir.Body, enabled: bool) !void {
    for (0..@min(params, 2)) |i| {
        const src: ir.Operand = if (i < c.args.fixed) .{ .reg = c.args.first + @as(ir.Id, @intCast(i)) } else .nil;
        if (enabled and tag(c.inputs[i]) != null and src == .reg) {
            try v.read(src.reg, payload[i]);
            if (b == null or tag(b.?.signature[i]) == null) try v.a.movRegImm32(tags[i], tag(c.inputs[i]).?);
        } else try v.load(src, payload[i], tags[i]);
    }
}
// Physical ABI spans are the only ordinary consumers that need contiguous
// memory. GC spill points use the precise live map instead.
pub fn materialize(v: V, s: ir.Span) !void {
    for (0..@min(v.homes.len, 2)) |i| if (i >= s.first and i < s.first + s.fixed) {
        if (v.homes[i]) |r| try v.a.movMemReg(.rbp, V.offset(@intCast(i)), r);
    };
}
pub fn reload(v: V, c: ir.Invoke) !void {
    for (0..@min(v.homes.len, 2)) |i| if (i >= c.dst and i < c.dst + @as(ir.Id, c.want)) {
        if (v.homes[i]) |r| try v.a.movRegMem(r, .rbp, V.offset(@intCast(i)));
    };
}
