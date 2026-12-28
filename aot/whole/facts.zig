//! Forward may-types over the entire CFG. A bound on cells and edge work
//! makes specialization optional even for very wide or branchy frames.
const ir = @import("ir.zig");
const Id = ir.Id;
const int = 1;
const float = 2;
const boolean = 4;
const nil = 8;
const number = int | float;
const table = 16;
const closure = 64;
const cell = 128;
const other = table | closure | cell;
const string = 32;
const any = number | boolean | nil | other | string;
fn get(row: []const u8, o: ir.Operand) u8 {
    return switch (o) {
        .reg => row[o.reg],
        .int => int,
        .float => float,
        .boolean => boolean,
        .nil => nil,
    };
}
fn kind(t: u8) ir.Kind {
    return switch (t) {
        int => .int,
        float => .float,
        boolean => .boolean,
        number => .numeric,
        nil => .nil,
        string => .string,
        table => .table,
        closure => .closure,
        else => .unknown,
    };
}
fn result(op: ir.Binary, l: u8, r: u8) u8 {
    return switch (op) {
        .eq, .ne, .lt, .gt, .le, .ge => boolean,
        .pow, .div => float,
        .band, .bor, .bxor, .sar, .shr, .shl => int,
        else => if (l == int and r == int) int else if (l == float or r == float) float else number,
    };
}
fn step(row: []u8, ins: *ir.Inst, annotate: bool) void {
    switch (ins.*) {
        .copy => |*c| {
            const t = get(row, c.src);
            if (annotate) {
                c.kind = kind(t);
                c.same_tag = row[c.dst] == t;
            }
            row[c.dst] = t;
        },
        .binary => |*b| {
            const l = get(row, b.x);
            const r = get(row, b.y);
            if (annotate) {
                b.same_tag = row[b.dst] == result(b.op, l, r);
                b.left = kind(l);
                b.right = kind(r);
            }
            row[b.dst] = result(b.op, l, r);
        },
        .print => |*p| if (annotate and p.kind == .int and row[p.src] != int) {
            p.kind = .numeric;
        },
        .parse => |p| row[p.dst] = number | nil,
        .logical_not => |p| row[p.dst] = boolean,
        .load => |p| row[p.dst] = any,
        .array => |p| row[p.dst] = table,
        .library => |p| row[p.dst] = closure,
        .environment => |p| row[p.dst] = if (p.target == null) cell else closure,
        .get_slot => |p| row[p.dst] = any,
        .get_field => |v| row[v.dst] = any,
        .literal_string => |p| row[p.dst] = string,
        .read_arg => |p| row[p.dst] = string | nil,
        .len => |p| row[p.dst] = int,
        inline .global_read, .vararg => |p| row[p.dst] = any,
        .give => |*r| if (annotate and r.fixed > 0) {
            r.kind = kind(row[r.first]);
        },
        .invoke => |*c| {
            if (annotate) for (&c.inputs, 0..) |*k, i| {
                k.* = if (i < c.args.fixed) kind(row[c.args.first + i]) else if (c.args.count == ir.open) .unknown else .nil;
            };
            if (c.want == ir.open) return;
            @memset(row[c.dst..][0..c.want], any);
            if (c.want != 0) row[c.dst] = switch (c.result) {
                .int => int,
                .float => float,
                .numeric => number,
                .nil => nil,
                .boolean => boolean,
                .table => table,
                .closure => closure,
                .string => string,
                else => any,
            };
        },
        .floor => |p| row[p.dst] = number,
        .check_number => |*p| {
            if (annotate) p.proven = row[p.src] & ~@as(u8, number) == 0;
            row[p.src] &= number;
        },
        else => {},
    }
}
const Flow = struct {
    rows: []u8,
    seen: []bool,
    pending: []bool,
    queue: []Id,
    len: usize = 0,
    budget: usize = 8000000,
    fn send(f: *Flow, id: Id, row: []const u8) !void {
        if (row.len > f.budget) return error.Limit;
        f.budget -= row.len;
        var changed = !f.seen[id];
        f.seen[id] = true;
        for (f.rows[id * row.len ..][0..row.len], row) |*old, t| {
            const next = old.* | t;
            if (old.* != next) {
                old.* = next;
                changed = true;
            }
        }
        if (changed and !f.pending[id]) {
            f.pending[id] = true;
            f.queue[f.len] = id;
            f.len += 1;
        }
    }
    fn run(f: *Flow, g: *ir.Graph, row: []u8) !void {
        try f.send(0, row);
        while (f.len > 0) {
            f.len -= 1;
            const id = f.queue[f.len];
            f.pending[id] = false;
            @memcpy(row, f.rows[id * row.len ..][0..row.len]);
            const b = g.blocks.items[id];
            for (g.ops.items[b.first..b.end]) |*op| step(row, op, false);
            switch (b.term) {
                .jump => |j| try f.send(j, row),
                .branch => |br| {
                    try f.send(br.no, row);
                    if (br.condition == .truth) row[br.condition.truth] &= number | boolean | other | string;
                    if (br.condition == .present) row[br.condition.present] &= number | boolean | other | string;
                    try f.send(br.yes, row);
                },
                .counted => |c| {
                    const t: u8 = if (c.integral) int else number;
                    row[c.base] = t;
                    try f.send(c.done, row);
                    row[c.base + 3] = t;
                    try f.send(c.body, row);
                },
                else => {},
            }
        }
    }
};
pub fn analyze(g: *ir.Graph) !void {
    if (g.count == 0) return;
    const typed = g.options.enabled(.typed);
    const methods = @import("identity.zig");
    const needs_check = methods.needed(g);
    if (!typed and !needs_check) return;
    const n = g.blocks.items.len;
    const cells = n * g.count;
    if (cells > 4000000) return methods.checkUnknown(g);
    const a = g.arena;
    var f = Flow{ .rows = try a.alloc(u8, cells), .seen = try a.alloc(bool, n), .pending = try a.alloc(bool, n), .queue = try a.alloc(Id, n) };
    @memset(f.rows, 0);
    @memset(f.seen, false);
    @memset(f.pending, false);
    const row = try a.alloc(u8, g.count);
    @memset(row, any);
    if (g.body != 0) for (g.bodies[g.body].signature, 0..) |k, i| {
        if (i >= g.bodies[g.body].params) break;
        row[i] = switch (k) {
            .int => int,
            .float => float,
            .boolean => boolean,
            .nil => nil,
            .table => table,
            .closure => closure,
            .string => string,
            else => any,
        };
    };
    f.run(g, row) catch return methods.checkUnknown(g);
    for (g.blocks.items, 0..) |*b, i| {
        if (!f.seen[i]) continue;
        @memcpy(row, f.rows[i * g.count ..][0..g.count]);
        for (g.ops.items[b.first..b.end]) |*op| {
            if (needs_check) if (methods.receiver(g, op.*)) |id| {
                if (row[id] & string != 0) return error.UnsupportedStringMethod;
            };
            step(row, op, typed);
        }
        if (!typed) continue;
        if (b.term == .branch and b.term.branch.condition == .compare) {
            const c = &b.term.branch.condition.compare;
            c.left = kind(get(row, c.x));
            c.right = kind(get(row, c.y));
        }
        b.typed = true;
    }
}
