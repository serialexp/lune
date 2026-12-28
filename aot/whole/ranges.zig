//! Prove constant-extent stores in straight counted regions. Track constants
//! and #table; equality on the only continuing edge refines a loop bound.
//! Enumerate at most 256 iterations. A miss leaves the general proof intact.
const ir = @import("ir.zig");
const Shape = @import("extent.zig").Shape;
const Id = ir.Id;
fn value(f: []const ?i64, x: ir.Operand) ?i64 {
    return switch (x) {
        .reg => |id| f[id],
        .int => |n| n,
        else => null,
    };
}
fn step(f: []?i64, op: ir.Inst, shapes: []const Shape) void {
    switch (op) {
        .copy => |v| f[v.dst] = value(f, v.src),
        .len => |v| f[v.dst] = shapes[v.owner].fixed orelse if (shapes[v.owner].reserve == null) @as(?i64, 0) else null,
        .binary => |v| {
            const a = value(f, v.x);
            const b = value(f, v.y);
            f[v.dst] = if (a != null and b != null) switch (v.op) {
                .add => a.? +% b.?,
                .sub => a.? -% b.?,
                .mul => a.? *% b.?,
                else => null,
            } else null;
        },
        .logical_not => |v| f[v.dst] = null,
        .floor => |v| f[v.dst] = null,
        .load => |v| f[v.dst] = null,
        .parse => |v| f[v.dst] = null,
        .array => |v| f[v.dst] = null,
        .get_field => |v| f[v.dst] = null,
        inline .read_arg, .literal_string => |v| f[v.dst] = null,
        else => {},
    }
}
fn simulate(g: *ir.Graph, shapes: []const Shape, known: []const ?i64, scratch: []?i64, proved: []bool, id: usize, budget: *usize) void {
    const t = g.blocks.items[id].term.counted;
    if (t.advance or t.initial != 1 or t.step != 1 or t.done <= id + 1) return;
    const n = known[t.base + 1] orelse return;
    if (n < 0 or n > 256) return;
    const cost = (t.done - id) * @as(usize, @intCast(n + 1)) + known.len;
    if (cost > budget.*) return;
    budget.* -= cost;
    @memcpy(scratch, known);
    const body = g.blocks.items[t.body .. t.done - 1];
    for (0..@as(usize, @intCast(n))) |j| {
        scratch[t.base + 3] = @intCast(j + 1);
        for (body, t.body..) |b, i| {
            if (b.term != .jump or b.term.jump != i + 1) return;
            for (g.ops.items[b.first..b.end]) |op| {
                if (op == .store) {
                    const s = op.store;
                    const key = value(scratch, s.index) orelse return;
                    const cap = shapes[s.owner].fixed orelse return;
                    if (key < 1 or key > cap) return;
                }
                step(scratch, op, shapes);
            }
        }
    }
    @memset(proved[t.body .. t.done - 1], true);
}
// Meet constants over actual predecessors, including inlined return edges.
// A loop backedge can only remove a constant; enqueue a block only on change.
const Flow = struct {
    rows: []?[]?i64,
    queue: []Id,
    queued: []bool,
    len: usize = 0,
    storage: []?i64,
    used: usize = 0,
    budget: usize = 4_000_000,
    fn send(self: *Flow, id: Id, f: []const ?i64) !void {
        if (id >= self.rows.len or f.len > self.budget) return error.ProofBudget;
        self.budget -= f.len;
        var changed = false;
        if (self.rows[id]) |row| {
            for (row, f) |*old, new| if (old.* != null and old.* != new) {
                old.* = null;
                changed = true;
            };
        } else {
            // Charge before touching a row. Capacity is bounded by both the
            // number of blocks and the existing edge-cell work allowance.
            const dst = self.storage[self.used..][0..f.len];
            self.used += f.len;
            @memcpy(dst, f);
            self.rows[id] = dst;
            changed = true;
        }
        if (changed and !self.queued[id]) {
            self.queued[id] = true;
            self.queue[self.len] = id;
            self.len += 1;
        }
    }
    fn propagate(self: *Flow, g: *ir.Graph, shapes: []const Shape, f: []?i64) !void {
        try self.send(0, f);
        while (self.len != 0) {
            self.len -= 1;
            const id = self.queue[self.len];
            self.queued[id] = false;
            @memcpy(f, self.rows[id].?);
            const block = g.blocks.items[id];
            for (g.ops.items[block.first..block.end]) |op| step(f, op, shapes);
            switch (block.term) {
                .jump => |j| try self.send(j, f),
                .counted => |t| {
                    f[t.base] = null;
                    f[t.base + 3] = null;
                    try self.send(t.done, f);
                    try self.send(t.body, f);
                },
                .branch => |b| {
                    if (b.condition == .compare and b.condition.compare.op == .eq) {
                        const c = b.condition.compare;
                        const lhs = value(f, c.x);
                        const rhs = value(f, c.y);
                        if (lhs != null and rhs != null) {
                            try self.send(if (lhs.? == rhs.?) b.yes else b.no, f);
                            continue;
                        }
                        try self.send(b.no, f);
                        if (c.x == .reg and rhs != null) f[c.x.reg] = rhs;
                        if (c.y == .reg and lhs != null) f[c.y.reg] = lhs;
                        try self.send(b.yes, f);
                    } else {
                        try self.send(b.no, f);
                        try self.send(b.yes, f);
                    }
                },
                else => {},
            }
        }
    }
};
pub fn stores(g: *ir.Graph, shapes: []const Shape) ![]bool {
    const n = g.blocks.items.len;
    const proved = try g.arena.alloc(bool, n);
    @memset(proved, false);
    var any = false;
    for (g.ops.items) |op| if (op == .store and !op.store.list) {
        any = true;
        break;
    };
    if (!any) return proved;
    const f = try g.arena.alloc(?i64, g.count);
    @memset(f, null);
    var flow = Flow{ .rows = try g.arena.alloc(?[]?i64, n), .queued = try g.arena.alloc(bool, n), .queue = try g.arena.alloc(Id, n), .storage = try g.arena.alloc(?i64, @min(n * g.count, 4000000)) };
    @memset(flow.rows, null);
    @memset(flow.queued, false);
    flow.propagate(g, shapes, f) catch return proved;
    var budget: usize = 1_000_000;
    for (g.blocks.items, 0..) |b, i| {
        const row = flow.rows[i] orelse {
            proved[i] = true;
            continue;
        };
        if (b.term == .counted) simulate(g, shapes, row, f, proved, i, &budget);
    }
    return proved;
}
