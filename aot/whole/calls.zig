//! Inline bounded direct leaves only. All other calls pass a tagged span
//! to one native body, through either a known label or the closure entry.
const ir = @import("ir.zig");
const env = @import("environment.zig");
const lift = @import("lift.zig");
const Id = ir.Id;
const Type = ir.Type;
const std = @import("std");
pub fn canInline(b: *lift.Builder, callee: Type, want: u16, depth: usize) bool {
    if (callee.kind != .closure or depth != 0 or b.inline_left == 0) return false;
    const cl = b.closures.items[callee.info];
    const p = cl.proto;
    if (p.is_vararg or p.protos.len != 0 or p.code.len > b.inline_left or p.code.len > 128) return false;
    var count: ?u16 = null;
    var reachable: [128]bool = @splat(false);
    reachable[0] = true;
    for (p.code, 0..) |op, pc| {
        if (!reachable[pc]) continue;
        for (@import("../../src/bc_liveness.zig").successors(op, @intCast(pc), p.code.len)) |succ| if (succ) |to| {
            reachable[to] = true;
        };
        if (op.op == .call) {
            // Only statically bound builtin calls can remain in a leaf.
            for (cl.captures) |cap| if (cap != .builtin) return false;
            if (cl.captures.len == 0) return false;
        }
        if (op.op == .ret and want == ir.open) {
            if (op.b == ir.open or op.b > 64 or (count != null and count.? != op.b)) return false;
            count = op.b;
        }
    }
    for (p.code, 0..) |op, pc| if (reachable[pc]) {
        for (@import("../../src/bc_liveness.zig").successors(op, @intCast(pc), p.code.len)) |succ| if (succ) |to| {
            if (!reachable[to]) return false;
        };
    };
    b.inline_left -= p.code.len;
    return true;
}
pub fn expand(builder: *lift.Builder, callee: Type, params: []const Type, slots: []Type, dst: Id, want: u16, id: Id, block: ir.Block, depth: usize) anyerror!usize {
    const g = &builder.graph;
    var ret = lift.Return{ .to = id + 1, .dst = dst, .want = want, .slots = slots };
    var part = block;
    const cl = builder.closures.items[callee.info];
    const up = try env.unpack(g, dst, cl.captures);
    const childbase = g.count;
    const args = try g.arena.alloc(Type, cl.proto.num_params);
    for (args, 0..) |*arg, i| {
        const j: Id = @intCast(i);
        arg.* = if (i < params.len) params[i] else .{ .kind = .nil };
        if (arg.tagged()) try g.add(.{ .copy = .{ .dst = childbase + j, .src = if (i < params.len) .{ .reg = dst + 1 + j } else .nil } });
    }
    part.end = g.ops.items.len;
    const frame = try g.arena.create(ir.Frame);
    const name = if (std.mem.eql(u8, cl.proto.name, @import("../../src/bytecode.zig").anonymous_name)) blk: {
        const at = builder.at.*;
        const origin = @import("../../src/bc_names.zig").originOf(at.proto, @intCast(at.pc), @intCast(dst - block.base));
        break :blk if (origin) |o| o.name else cl.proto.name;
    } else cl.proto.name;
    frame.* = .{ .target = callee.info, .name = name, .caller_line = block.line, .parent = block.frame };
    ret.frame = frame;
    const entry = try builder.frame(cl.proto, args, up, &ret, depth + 1);
    part.term = .{ .jump = entry };
    g.blocks.items[id] = part;
    return ret.count orelse error.UnsupportedOperation;
}
pub fn invoke(builder: *lift.Builder, callee: Type, params: []const Type, slots: []Type, dst: Id, want: u16, tail: bool, block: ir.Block) !void {
    const g = &builder.graph;
    const at = builder.at.*;
    for (params) |t| if (!t.tagged()) return error.UnsupportedArgument;
    const direct = callee.kind == .closure;
    const anonymous = @import("../../src/bytecode.zig").anonymous_name;
    const origin = if (!direct or std.mem.eql(u8, builder.closures.items[callee.info].proto.name, anonymous)) @import("../../src/bc_names.zig").originOf(at.proto, @intCast(at.pc), @intCast(dst - block.base)) else null;
    const info = if (direct) "" else if (origin) |o| try std.fmt.allocPrint(g.arena, " ({s} '{s}')", .{ @tagName(o.kind), o.name }) else "";
    g.functions = true;
    g.general = true;
    const library: ?ir.Library = if (callee.kind == .library) @fromBackingInt(@intCast(callee.info)) else null;
    try g.add(.{ .invoke = .{ .library = library, .dst = dst, .args = .{ .first = dst + 1, .count = if (tail) ir.open else @intCast(params.len), .fixed = @intCast(params.len) }, .want = want, .target = if (direct) callee.info else null, .info = info, .call_name = if (origin) |o| o.name else anonymous } });
    if (want == ir.open) return;
    const state = if (params.len == 0) Type{ .kind = .mixed } else params[0];
    @memset(slots[0..want], .{ .kind = .mixed });
    if (library == .ipairs or library == .pairs) {
        if (want > 0) slots[0] = if (library == .ipairs) ir.Library.inext.value() else ir.Library.next.value();
        if (want > 1) slots[1] = state;
        if (want > 2) slots[2] = if (library == .ipairs) .{ .kind = .int, .literal = 0 } else .{ .kind = .nil };
        if (want > 3) @memset(slots[3..want], .{ .kind = .nil });
    }
}
