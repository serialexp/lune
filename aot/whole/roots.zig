//! Live tagged slots immediately BEFORE an allocating operation. Solve one
//! 64-slot stripe at a time: scratch is linear in blocks, not blocks * regs.
//! Raw formatting scratch, static text and array headers are never roots.
const std = @import("std");
const ir = @import("ir.zig");
const Id = ir.Id;

const Stripe = struct {
    base: Id,
    bits: u64 = 0,
    fn bit(s: Stripe, id: Id) u64 {
        const k = id -% s.base;
        return if (k < 64) @as(u64, 1) << @intCast(k) else 0;
    }
    fn use(s: *Stripe, id: Id) void {
        s.bits |= s.bit(id);
    }
    fn def(s: *Stripe, id: Id) void {
        s.bits &= ~s.bit(id);
    }
    fn operand(s: *Stripe, o: ir.Operand) void {
        if (o == .reg) s.use(o.reg);
    }
    fn step(s: *Stripe, ins: ir.Inst) void {
        switch (ins) {
            .copy => |v| {
                s.def(v.dst);
                s.operand(v.src);
            },
            .binary => |v| {
                s.def(v.dst);
                s.operand(v.x);
                s.operand(v.y);
            },
            .parse => |v| s.def(v.dst),
            inline .read_arg, .literal_string => |v| s.def(v.dst),
            inline .array, .environment => |v| s.def(v.dst),
            .get_slot => |v| {
                s.def(v.dst);
                s.use(v.env);
            },
            .put_slot => |v| {
                s.use(v.env);
                s.use(v.src);
            },
            .invoke => |c| {
                if (c.want != ir.open) for (0..c.want) |i| s.def(c.dst + @as(Id, @intCast(i)));
                if (c.library == null) s.use(c.dst);
                for (0..c.args.fixed) |i| s.use(c.args.first + @as(Id, @intCast(i)));
            },
            .give => |r| for (0..r.fixed) |i| s.use(r.first + @as(Id, @intCast(i))),
            .global_read => |v| s.def(v.dst),
            .global_write => |v| s.use(v.src),
            .vararg => |v| {
                s.def(v.dst);
                if (v.index) |id| s.use(id);
            },
            .store_tail => |v| s.use(v.table),
            inline .floor, .logical_not => |v| {
                s.def(v.dst);
                s.use(v.src);
            },
            .format => |v| if (v.tail == null) s.use(v.src),
            .clear_tail => {},
            .assertion, .check_close => |id| s.use(id),
            .library => |f| s.def(f.dst),
            .check_global, .spread, .print_tail => {},
            .check_number => |v| s.use(v.src),
            .check_table => |v| s.use(v.src),
            .print => |v| s.use(v.src),
            .reserve => |v| {
                s.use(v.table);
                s.use(v.limit);
            },
            .get_field => |v| {
                s.def(v.dst);
                s.use(v.table);
            },
            .set_field => |v| {
                s.use(v.table);
                s.use(v.src);
            },
            .load => |v| {
                s.def(v.dst);
                s.use(v.table);
                s.operand(v.index);
            },
            .store => |v| {
                s.use(v.table);
                s.operand(v.index);
                s.operand(v.value);
            },
            .len => |v| {
                s.def(v.dst);
                s.use(v.table);
            },
            .nop, .buffer, .text, .argument, .error_start, .error_end => {},
        }
    }
    fn end(s: *Stripe, term: ir.Term, rows: []const u64) void {
        switch (term) {
            .jump => |to| s.bits = rows[to],
            .branch => |b| {
                s.bits = rows[b.yes] | rows[b.no];
                switch (b.condition) {
                    .truth, .present => |id| s.use(id),
                    .compare => |c| {
                        s.operand(c.x);
                        s.operand(c.y);
                    },
                }
            },
            .counted => |c| {
                s.bits = rows[c.body];
                s.def(c.base + 3);
                s.bits |= rows[c.done];
                s.use(c.base);
                s.use(c.base + 1);
                s.use(c.base + 2);
            },
            .exit, .unreachable_block => s.bits = 0,
        }
    }
};
/// Drop speculative capture reloads unless the lowered instruction reads
/// the slot before redefining it. Capture stores remain observable by any
/// child call. A later bytecode block reloads from its own lexical binding.
pub fn trimReloads(g: *ir.Graph, block: ir.Block, after: usize) void {
    for (g.ops.items[block.first..after]) |*op| {
        if (op.* != .get_slot) continue;
        const dst = op.get_slot.dst;
        var s = Stripe{ .base = dst };
        switch (block.term) {
            .branch => |br| switch (br.condition) {
                .truth, .present => |id| s.use(id),
                .compare => |c| {
                    s.operand(c.x);
                    s.operand(c.y);
                },
            },
            .counted => |c| {
                s.use(c.base);
                s.use(c.base + 1);
                s.use(c.base + 2);
            },
            else => {},
        }
        var i = block.end;
        while (i > after) {
            i -= 1;
            s.step(g.ops.items[i]);
        }
        if (s.bits & 1 == 0) op.* = .nop;
    }
}
const Edge = struct { from: Id, next: ?Id };
pub const Flow = struct {
    pub fn init(g: *const ir.Graph) !Flow {
        const a = g.arena;
        const n = g.blocks.items.len;
        var flow = Flow{ .heads = try a.alloc(?Id, n), .links = try a.alloc(Edge, n * 2), .work = try a.alloc(Id, n), .pending = try a.alloc(bool, n) };
        @memset(flow.heads, null);
        @memset(flow.pending, false);
        for (g.blocks.items, 0..) |b, i| {
            const id: Id = @intCast(i);
            switch (b.term) {
                .jump => |to| flow.link(id, to),
                .branch => |v| {
                    flow.link(id, v.yes);
                    flow.link(id, v.no);
                },
                .counted => |v| {
                    flow.link(id, v.body);
                    flow.link(id, v.done);
                },
                .exit, .unreachable_block => {},
            }
        }
        return flow;
    }
    heads: []?Id,
    links: []Edge,
    count: Id = 0,
    work: []Id,
    pending: []bool,
    n: usize = 0,
    fn link(f: *Flow, from: Id, to: Id) void {
        f.links[f.count] = .{ .from = from, .next = f.heads[to] };
        f.heads[to] = f.count;
        f.count += 1;
    }
    pub fn enqueue(f: *Flow, id: Id) void {
        if (f.pending[id]) return;
        f.pending[id] = true;
        f.work[f.n] = id;
        f.n += 1;
    }
};

/// Flat map rows in operation order, one bit per tagged value home. Callers
/// supply the exact allocating operation indices (not bytecode PCs).
pub fn maps(g: *const ir.Graph, points: []const usize) ![]const u64 {
    return solve(g, points, null);
}

/// Direct argument output and parsing bypass tagged homes. Do not build an
/// intern pool for unused definitions; only solve stripes containing argv.
pub fn trimArguments(g: *ir.Graph) !void {
    const width = (g.count + 63) / 64;
    var stripes: ?[]bool = null;
    for (g.ops.items) |op| if (op == .read_arg) {
        if (stripes == null) {
            stripes = try g.arena.alloc(bool, width);
            @memset(stripes.?, false);
        }
        stripes.?[op.read_arg.dst / 64] = true;
    };
    if (stripes) |active| _ = try solve(g, &.{}, active);
}

fn solve(g: *const ir.Graph, points: []const usize, active: ?[]const bool) ![]const u64 {
    const a = g.arena;
    const n = g.blocks.items.len;
    const width = (g.count + 63) / 64;
    const result = try a.alloc(u64, points.len * width);
    if (result.len == 0 and active == null) return result;
    const index = try a.alloc(?usize, g.ops.items.len);
    @memset(index, null);
    for (points, 0..) |op, i| index[op] = i;
    const rows = try a.alloc(u64, n);
    var flow = try Flow.init(g);
    for (0..width) |word| {
        if (active) |stripes| if (!stripes[word]) continue;
        @memset(rows, 0);
        for (0..n) |i| flow.enqueue(@intCast(i));
        while (flow.n != 0) {
            flow.n -= 1;
            const id = flow.work[flow.n];
            flow.pending[id] = false;
            const b = g.blocks.items[id];
            var s = Stripe{ .base = @intCast(word * 64) };
            s.end(b.term, rows);
            var j = b.end;
            while (j > b.first) {
                j -= 1;
                s.step(g.ops.items[j]);
                if (index[j]) |i| result[i * width + word] = s.bits;
            }
            if (rows[id] == s.bits) continue;
            rows[id] = s.bits;
            var edge = flow.heads[id];
            while (edge) |e| {
                flow.enqueue(flow.links[e].from);
                edge = flow.links[e].next;
            }
        }
        if (active != null) for (g.blocks.items) |b| {
            var s = Stripe{ .base = @intCast(word * 64) };
            s.end(b.term, rows);
            var j = b.end;
            while (j > b.first) {
                j -= 1;
                const op = &g.ops.items[j];
                if (op.* == .read_arg and op.read_arg.dst / 64 == word and s.bits & s.bit(op.read_arg.dst) == 0) op.* = .nop;
                s.step(op.*);
            }
        };
    }
    return result;
}

test "root maps span inlined ranges, loop-carried uses, self copies and both successors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var options = @import("passes.zig").Options{};
    var g = ir.Graph{ .arena = arena.allocator(), .options = &options };
    _ = try g.regs(70);
    _ = try g.reserve(4);
    try g.add(.{ .array = .{ .dst = 2, .size = 0, .header = 4 } });
    try g.add(.{ .copy = .{ .dst = 65, .src = .{ .reg = 65 } } });
    try g.add(.{ .store = .{ .table = 2, .owner = 0, .index = .{ .reg = 64 }, .value = .{ .reg = 65 } } });
    try g.add(.{ .print = .{ .src = 69, .kind = .mixed } });
    g.blocks.items[0] = .{ .end = 1, .term = .{ .jump = 1 } };
    g.blocks.items[1] = .{ .first = 1, .end = 2, .term = .{ .branch = .{ .condition = .{ .truth = 3 }, .yes = 2, .no = 3 } } };
    g.blocks.items[2] = .{ .first = 2, .end = 3, .term = .{ .jump = 1 } };
    g.blocks.items[3] = .{ .first = 3, .end = 4, .term = .exit };
    const got = try maps(&g, &.{ 0, 2, 3 });
    try std.testing.expect(got.len == 6);
    try std.testing.expect(got[0] == 8 and got[1] == 35);
    try std.testing.expect(got[2] == 12 and got[3] == 35);
    try std.testing.expect(got[4] == 0 and got[5] == 32);
}
test "counted loop only defines the induction value on the body edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var options = @import("passes.zig").Options{};
    var g = ir.Graph{ .arena = arena.allocator(), .options = &options };
    _ = try g.regs(8);
    _ = try g.reserve(3);
    try g.add(.{ .array = .{ .dst = 4, .size = 0, .header = 5 } });
    try g.add(.{ .assertion = 3 });
    try g.add(.{ .assertion = 7 });
    g.blocks.items[0] = .{ .end = 1, .term = .{ .counted = .{ .base = 0, .advance = false, .integral = true, .body = 1, .done = 2, .initial = 1, .limit = null, .step = 1 } } };
    g.blocks.items[1] = .{ .first = 1, .end = 2, .term = .exit };
    g.blocks.items[2] = .{ .first = 2, .end = 3, .term = .exit };
    try std.testing.expect((try maps(&g, &.{0}))[0] == 135);
    g.ops.items[2] = .{ .assertion = 3 };
    try std.testing.expect((try maps(&g, &.{0}))[0] == 15);
    try std.testing.expect((try maps(&g, &.{})).len == 0);
}
test "closure allocation keeps the shared cell, not an overwritten result or dead reload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var options = @import("passes.zig").Options{};
    var g = ir.Graph{ .arena = arena.allocator(), .options = &options };
    _ = try g.regs(7);
    _ = try g.reserve(1);
    try g.add(.{ .get_slot = .{ .dst = 0, .env = 1 } });
    try g.add(.{ .get_slot = .{ .dst = 2, .env = 3 } });
    try g.add(.{ .environment = .{ .dst = 2, .slots = 1, .target = 0 } });
    try g.add(.{ .put_slot = .{ .env = 2, .src = 4, .capture = true } });
    try g.add(.{ .put_slot = .{ .env = 4, .src = 0 } });
    g.blocks.items[0] = .{ .end = 5, .term = .exit };
    trimReloads(&g, g.blocks.items[0], 2);
    try std.testing.expect(g.ops.items[0] == .get_slot and g.ops.items[1] == .nop);
    const live = try maps(&g, &.{ 0, 2, 3 });
    try std.testing.expect(live[0] == 18 and live[1] == 17 and live[2] == 21);
}
test "argument materialization follows uses through branch and loop edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var options = @import("passes.zig").Options{};
    var g = ir.Graph{ .arena = arena.allocator(), .options = &options };
    _ = try g.regs(70);
    _ = try g.reserve(3);
    try g.add(.{ .read_arg = .{ .dst = 65, .index = 1 } });
    try g.add(.{ .read_arg = .{ .dst = 2, .index = 2 } });
    try g.add(.{ .read_arg = .{ .dst = 65, .index = 3 } });
    try g.add(.{ .parse = .{ .dst = 2, .index = 2 } });
    g.blocks.items[0] = .{ .end = 3, .term = .{ .jump = 1 } };
    g.blocks.items[1] = .{ .first = 3, .end = 4, .term = .{ .branch = .{ .condition = .{ .truth = 65 }, .yes = 1, .no = 2 } } };
    g.blocks.items[2] = .{ .first = 4, .end = 4, .term = .exit };
    try trimArguments(&g);
    try std.testing.expect(g.ops.items[0] == .nop and g.ops.items[1] == .nop);
    try std.testing.expect(g.ops.items[2] == .read_arg);
}
