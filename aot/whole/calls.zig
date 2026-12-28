//! Closed-world call lowering. Each candidate has an independent value
//! window and branches back to the same result continuation. The dynamic
//! selector reads only the code ID; captured cells come from the actual
//! callable, never from the activation that built the template.
const ir = @import("ir.zig");
const env = @import("environment.zig");
const lift = @import("lift.zig");
const Id = ir.Id;
const Type = ir.Type;
const std = @import("std");
fn candidate(cl: env.Closure, i: usize, frame: ?*const ir.Frame) bool {
    if (cl.proto.protos.len != 0) return false;
    var parent = frame;
    while (parent) |f| : (parent = f.parent) if (f.target == i) return false;
    return true;
}
pub fn lower(builder: *lift.Builder, callee: Type, params: []const Type, slots: []Type, dst: Id, want: u16, id: Id, block: ir.Block, depth: usize) anyerror!usize {
    const g = &builder.graph;
    const dynamic = callee.kind == .mixed;
    var ret = lift.Return{ .to = id + 1, .dst = dst, .want = want, .slots = slots };
    var cursor = id;
    var part = block;
    const at = builder.at.*;
    const targets = builder.closures.items.len;
    const selector = if (dynamic) try g.regs(1) else 0;
    if (dynamic) {
        if (targets == 0 or targets > 62) return error.UnsupportedIndirectCall;
        g.functions = true;
        var mask: u64 = 0;
        for (builder.closures.items, 0..) |cl, i| if (candidate(cl, i, block.frame)) {
            mask |= @as(u64, 1) << @intCast(i);
        };
        const info = if (@import("../../src/bc_names.zig").originOf(at.proto, @intCast(at.pc), @intCast(dst - block.base))) |o| try std.fmt.allocPrint(g.arena, " ({s} '{s}')", .{ @tagName(o.kind), o.name }) else "";
        try g.add(.{ .entry_id = .{ .dst = selector, .src = dst, .info = info, .targets = mask } });
    }
    // The first return can overwrite argument types in the caller window.
    const actual = if (dynamic) try g.arena.dupe(Type, params) else params;
    const first = if (dynamic) 0 else callee.info;
    const stop = if (dynamic) targets else first + 1;
    for (first..stop) |k| {
        const cl = builder.closures.items[k];
        if (dynamic and !candidate(cl, k, block.frame)) continue;
        const branch = if (dynamic) try g.reserve(2) else cursor;
        if (dynamic) {
            part.end = g.ops.items.len;
            part.dispatch = .{ .src = dst, .target = @intCast(k) };
            part.term = .{ .branch = .{ .condition = .{ .compare = .{ .op = .eq, .x = .{ .reg = selector }, .y = .{ .int = @intCast(k) } } }, .yes = branch, .no = branch + 1 } };
            g.blocks.items[cursor] = part;
            part = .{ .frame = block.frame, .base = block.base, .line = block.line, .first = g.ops.items.len };
        }
        const up = try env.unpack(g, dst, cl.captures);
        const childbase = g.count;
        const args = try g.arena.alloc(Type, cl.proto.num_params);
        for (args, 0..) |*arg, i| {
            const j: Id = @intCast(i);
            arg.* = if (i < actual.len) actual[i] else .{ .kind = if (dynamic) .mixed else .nil };
            if (arg.tagged()) try g.add(.{ .copy = .{ .dst = childbase + j, .src = if (i < params.len) .{ .reg = dst + 1 + j } else .nil } });
        }
        part.end = g.ops.items.len;
        const frame = try g.arena.create(ir.Frame);
        frame.* = .{ .target = @intCast(k), .name = cl.proto.name, .caller_line = block.line, .parent = block.frame };
        ret.frame = frame;
        const entry = try builder.frame(cl.proto, args, up, &ret, depth + 1);
        part.term = .{ .jump = entry };
        g.blocks.items[branch] = part;
        cursor = branch + 1;
        part = .{ .frame = block.frame, .base = block.base, .line = block.line, .first = g.ops.items.len };
    }
    if (dynamic) {
        try g.add(.unknown_entry);
        part.end = g.ops.items.len;
        g.blocks.items[cursor] = part;
    }
    return ret.count orelse error.UnsupportedIndirectCall;
}
