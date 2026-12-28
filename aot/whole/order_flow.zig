//! Backward demand for order, separately from GC liveness. An observation
//! propagates through copies to the reaching allocations, never through a
//! register reuse. Escaping values are conservatively observed at publication:
//! heap keys/values, cells, global stores, script arguments and returns may
//! all reach an observer via an unresolved alias. No observer, no analysis.
const ir = @import("ir.zig");
const Id = ir.Id;
const Flow = @import("roots.zig").Flow;

pub fn enabled(g: *const ir.Graph) bool {
    var bits = g.libraries;
    while (bits != 0) : (bits &= bits - 1) {
        const f: ir.Library = @fromBackingInt(@intCast(@ctz(bits)));
        if (f.observesOrder()) return true;
    }
    return false;
}

pub fn plan(g: *ir.Graph) !void {
    if (!enabled(g)) return;
    var budget: usize = 4_000_000;
    for (g.bodies) |body| {
        const graph = body.graph;
        solve(graph, &budget) catch |err| switch (err) {
            error.Limit => for (graph.ops.items) |*op| {
                if (op.* == .array) op.array.ordered = true;
            },
            else => return err,
        };
        for (graph.ops.items) |op| if (op == .array and op.array.ordered) {
            g.ordered = true;
            break;
        };
    }
}

const Demand = struct {
    first: Id,
    bits: u64,
    fn bit(d: Demand, id: Id) u64 {
        const k = id -% d.first;
        return if (k < 64) @as(u64, 1) << @intCast(k) else 0;
    }
    fn take(d: *Demand, id: Id) bool {
        const b = d.bit(id);
        const live = d.bits & b != 0;
        d.bits &= ~b;
        return live;
    }
    fn use(d: *Demand, op: ir.Operand) void {
        if (op == .reg) d.bits |= d.bit(op.reg);
    }
    fn span(d: *Demand, start: Id, n: Id) u64 {
        const lo = @min(64, start -| d.first);
        const hi = @min(64, start + n -| d.first);
        if (lo == hi) return 0;
        return (~@as(u64, 0) << @intCast(lo)) & (~@as(u64, 0) >> @intCast(64 - hi));
    }
    fn step(d: *Demand, op: *ir.Inst) void {
        switch (op.*) {
            .array => |*v| if (d.take(v.dst)) {
                v.ordered = true;
            },
            // If source and destination straddle a stripe we cannot see
            // destination demand here, so conservatively publish the source.
            .copy => |v| if (d.bit(v.dst) == 0 or d.take(v.dst)) d.use(v.src),
            .store => |v| {
                d.use(v.index);
                d.use(v.value);
            },
            inline .set_field, .put_slot, .global_write => |v| d.bits |= d.bit(v.src),
            .give => |v| d.bits |= d.span(v.first, v.fixed),
            .invoke => |v| {
                const state = v.want > 1 and (d.bit(v.dst + 1) == 0 or d.bits & d.bit(v.dst + 1) != 0);
                if (v.want != ir.open) d.bits &= ~d.span(v.dst, v.want);
                if (v.library) |f| {
                    if (v.args.fixed != 0 and (f.observesOrder() or (f == .ipairs and (state or v.want == ir.open)))) d.bits |= d.bit(v.args.first);
                } else d.bits |= d.span(v.args.first, v.args.fixed);
            },
            inline .load, .get_field, .get_slot, .global_read, .vararg, .literal_string, .library, .read_arg, .environment, .len, .parse, .floor, .binary, .logical_not => |v| _ = d.take(v.dst),
            else => {},
        }
    }
};

fn solve(g: *ir.Graph, budget: *usize) !void {
    const n = g.blocks.items.len;
    const width = (g.count + 63) / 64;
    if (width * (n + g.ops.items.len) > budget.*) return error.Limit;
    const rows = try g.arena.alloc(u64, n);
    var flow = try Flow.init(g);
    for (0..width) |word| {
        @memset(rows, 0);
        for (0..n) |i| flow.enqueue(@intCast(i));
        while (flow.n != 0) {
            flow.n -= 1;
            const id = flow.work[flow.n];
            flow.pending[id] = false;
            const b = g.blocks.items[id];
            const cost = 1 + b.end - b.first;
            if (cost > budget.*) return error.Limit;
            budget.* -= cost;
            var d = Demand{ .first = @intCast(word * 64), .bits = switch (b.term) {
                .jump => |j| rows[j],
                .branch => |br| rows[br.yes] | rows[br.no],
                .counted => |c| rows[c.body] | rows[c.done],
                else => 0,
            } };
            var i = b.end;
            while (i > b.first) {
                i -= 1;
                d.step(&g.ops.items[i]);
            }
            if (rows[id] == d.bits) continue;
            rows[id] = d.bits;
            var edge = flow.heads[id];
            while (edge) |e| {
                flow.enqueue(flow.links[e].from);
                edge = flow.links[e].next;
            }
        }
    }
}

test "only observed reaching sites get order, including aliases and backedges" {
    const std = @import("std");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var opts = @import("passes.zig").Options{};
    var g = ir.Graph{ .arena = arena.allocator(), .options = &opts };
    var bodies = [_]ir.Body{.{ .graph = &g, .name = "", .params = 0, .registers = 6, .variadic = false }};
    g.bodies = &bodies;
    _ = try g.regs(6);
    _ = try g.reserve(3);
    for ([_]Id{ 0, 0, 1, 2 }) |dst| try g.add(.{ .array = .{ .dst = dst, .header = 0, .size = 0 } });
    try g.add(.{ .copy = .{ .dst = 3, .src = .{ .reg = 0 } } });
    try g.add(.{ .invoke = .{ .library = .next, .args = .{ .first = 3, .count = 1, .fixed = 1 }, .dst = 4, .want = 1, .call_name = "", .info = "", .target = null } });
    try g.add(.{ .copy = .{ .dst = 3, .src = .{ .reg = 1 } } });
    g.blocks.items[0] = .{ .end = 5, .term = .{ .jump = 1 } };
    g.blocks.items[1] = .{ .first = 5, .end = 6, .term = .{ .branch = .{ .condition = .{ .truth = 4 }, .yes = 2, .no = 1 } } };
    g.blocks.items[2] = .{ .first = 6, .end = 7, .term = .{ .jump = 1 } };
    try plan(&g);
    try std.testing.expect(!g.ordered);
    g.libraries = 1 << @backingInt(ir.Library.next);
    try plan(&g);
    try std.testing.expect(g.ordered);
    for ([_]bool{ false, true, true, false }, 0..) |want, i| try std.testing.expect(g.ops.items[i].array.ordered == want);
    _ = try g.regs(64);
    g.ops.items[4].copy.dst = 64;
    g.ops.items[5].invoke.args.first = 64;
    g.ops.items[6].copy.dst = 64;
    for (g.ops.items[0..4]) |*op| op.array.ordered = false;
    try plan(&g);
    for ([_]bool{ false, true, true, false }, 0..) |want, i| try std.testing.expect(g.ops.items[i].array.ordered == want);
    var budget: usize = 0;
    try std.testing.expectError(error.Limit, solve(&g, &budget));
}
