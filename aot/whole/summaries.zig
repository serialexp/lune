//! Reverse call edges propagate effects monotonically, including cycles.
//! An indirect site depends on a single synthetic join of all callable bodies,
//! not a list of all targets at each site. No call graph expansion.
const ir = @import("ir.zig");
const std = @import("std");
const Id = ir.Id;
const Summary = ir.Summary;
const Edge = struct { caller: Id, next: ?Id };
const Node = struct { first: ?Id = null, pending: bool = true, facts: Summary = .{}, seen_return: bool = false };
fn combine(dst: *Node, src: Summary, results: bool) bool {
    const old = dst.facts;
    const s = &dst.facts;
    s.mutates = s.mutates or src.mutates;
    s.output = s.output or src.output;
    s.collects = s.collects or src.collects;
    if (results) {
        if (!dst.seen_return) {
            s.result = src.result;
            s.arity = src.arity;
        } else {
            if (s.result != src.result) s.result = .mixed;
            if (s.arity != src.arity) s.arity = null;
        }
        dst.seen_return = true;
    }
    return old.mutates != s.mutates or old.output != s.output or old.collects != s.collects or old.result != s.result or old.arity != s.arity;
}
pub fn solve(bodies: []ir.Body) !void {
    if (bodies.len == 0) return;
    const arena = bodies[0].graph.arena;
    const all: Id = @intCast(bodies.len);
    const nodes = try arena.alloc(Node, bodies.len + 1);
    @memset(nodes, .{});
    var max_params: u16 = 0;
    var needs_span = false;
    var edges: std.ArrayList(Edge) = .empty;
    for (bodies, 0..) |body, i| {
        const n = &nodes[i];
        if (i != 0) {
            max_params = @max(max_params, body.params);
            needs_span = needs_span or body.variadic or body.params > 2;
            try edges.append(arena, .{ .caller = all, .next = n.first });
            n.first = @intCast(edges.items.len - 1);
        }
        for (body.graph.ops.items) |op| switch (op) {
            .invoke => |c| {
                if (c.library != null) continue;
                const target = &nodes[c.target orelse all];
                try edges.append(arena, .{ .caller = @intCast(i), .next = target.first });
                target.first = @intCast(edges.items.len - 1);
            },
            .give => |r| {
                const kind: ir.Kind = if (r.count == 0) .nil else switch (r.kind) {
                    .int, .float, .numeric => .numeric,
                    .boolean, .nil, .table, .closure, .string => r.kind,
                    else => .mixed,
                };
                _ = combine(n, .{ .result = kind, .arity = if (r.count == ir.open) null else r.count }, true);
            },
            .store, .store_tail, .set_field => {
                n.facts.mutates = true;
                n.facts.collects = true;
            },
            .environment, .array => n.facts.collects = true,
            .put_slot, .global_write => n.facts.mutates = true,
            .argument, .text, .buffer, .print, .print_tail, .error_start => n.facts.output = true,
            else => {},
        };
    }
    const queue = try arena.alloc(Id, nodes.len);
    for (queue, 0..) |*item, i| item.* = @intCast(i);
    var len = queue.len;
    while (len != 0) {
        len -= 1;
        const id = queue[len];
        const node = &nodes[id];
        node.pending = false;
        var next = node.first;
        while (next) |idx| {
            const edge = edges.items[idx];
            next = edge.next;
            const caller = &nodes[edge.caller];
            if (combine(caller, node.facts, edge.caller == all) and !caller.pending) {
                caller.pending = true;
                queue[len] = edge.caller;
                len += 1;
            }
        }
    }
    for (bodies, 0..) |*body, i| {
        body.summary = nodes[i].facts;
        body.graph.max_params = max_params;
        body.graph.needs_span = needs_span;
        for (body.graph.ops.items) |*op| if (op.* == .invoke) {
            const c = &op.invoke;
            const s = if (c.library != null) Summary{} else nodes[c.target orelse all].facts;
            c.collects = s.collects;
            c.result = if (c.library != null and c.library.?.numeric()) .numeric else if (c.target == null and body.graph.libraries != 0) .mixed else s.result;
            if (i == 0 and c.target != null and c.args.count != ir.open and body.registers + bodies[c.target.?].registers <= 65536) c.checked = false;
        };
    }
}
