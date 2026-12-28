//! Optional symbolic evaluation of pure counted regions. The ordinary CFG
//! survives a failed proof. Only a proved replacement can remove effects.
const ir = @import("ir.zig");
const rec = @import("recurrence.zig");
const Id = ir.Id;
const unsupported = error.UnsupportedOperation;
const Table = struct { op: usize, values: [256]i64 = undefined, len: usize = 0 };
const Fact = union(enum) {
    unknown,
    int: i64,
    linear: rec.Linear,
    table: *Table,
    fn num(v: Fact) !i64 {
        return if (v == .int) v.int else unsupported;
    }
    fn linearize(v: Fact) !rec.Linear {
        if (v == .linear) return v.linear;
        const n = try v.num();
        if (n < 0) return unsupported;
        return .{ .scale = 0, .bias = @intCast(n) };
    }
};
const State = struct {
    g: *ir.Graph,
    facts: []Fact,
    fuel: usize = 50000,
    limit: u64 = 0x7fffffffffffffff,
    fn get(self: *State, x: ir.Operand) Fact {
        return switch (x) {
            .reg => |i| self.facts[i],
            .int => |v| .{ .int = v },
            else => .unknown,
        };
    }
    fn tick(self: *State) !void {
        if (self.fuel == 0) return unsupported;
        self.fuel -= 1;
    }
    fn eval(self: *State, op: ir.Inst, k: usize, pure: bool) !void {
        const f = self.facts;
        switch (op) {
            .copy => |v| {
                const src = self.get(v.src);
                f[v.dst] = src;
            },
            .binary => |b| {
                const left = self.get(b.x);
                const right = self.get(b.y);
                if (left == .linear or right == .linear) {
                    const expr = try rec.Linear.combine(b.op, try left.linearize(), try right.linearize(), &self.limit);
                    f[b.dst] = .{ .linear = expr };
                } else {
                    const x = try left.num();
                    const y = try right.num();
                    const result = switch (b.op) {
                        .add => x +% y,
                        .sub => x -% y,
                        .mul => x *% y,
                        .mod => if (y > 0) @mod(x, y) else return unsupported,
                        else => return unsupported,
                    };
                    f[b.dst] = .{ .int = result };
                }
            },
            .reserve => {},
            .check_number => |n| if (f[n.src] != .int and f[n.src] != .linear) return unsupported,
            .array => |v| {
                if (pure) return unsupported;
                const t = try self.g.arena.create(Table);
                t.* = .{ .op = k };
                f[v.dst] = .{ .table = t };
            },
            .store => |v| {
                if (pure or f[v.table] != .table) return unsupported;
                const t = f[v.table].table;
                const key = try self.get(v.index).num();
                if (key < 1 or key > t.len + 1 or key > t.values.len) return unsupported;
                const index: usize = @intCast(key - 1);
                t.values[index] = try self.get(v.value).num();
                t.len = @max(t.len, index + 1);
                if (!self.g.ops.items[t.op].array.dynamic) self.g.ops.items[t.op].array.size = @intCast(t.len);
            },
            .load => |v| {
                if (f[v.table] != .table) return unsupported;
                const t = f[v.table].table;
                const key = try self.get(v.index).num();
                if (key < 1 or key > t.len) return unsupported;
                f[v.dst] = .{ .int = t.values[@intCast(key - 1)] };
            },
            .len => |v| {
                if (f[v.table] != .table) return unsupported;
                const n = f[v.table].table.len;
                f[v.dst] = .{ .int = @intCast(n) };
            },
            else => return unsupported,
        }
    }
    fn walk(self: *State, first: Id, end: Id, pure: bool) !void {
        var pc = first;
        const f = self.facts;
        while (pc < end) {
            try self.tick();
            const b = self.g.blocks.items[pc];
            for (self.g.ops.items[b.first..b.end], b.first..) |op, k| try self.eval(op, k, pure);
            switch (b.term) {
                .jump => |j| {
                    if (j != pc + 1) return unsupported;
                    pc = j;
                },
                .counted => |t| {
                    if (t.done > end or t.body < first) return unsupported;
                    const r = t.base;
                    const x = try f[r].num();
                    const stop = try f[r + 1].num();
                    const step = try f[r + 2].num();
                    if (step == 0) return unsupported;
                    const sum = @addWithOverflow(x, if (t.advance) step else 0);
                    if (sum[1] != 0 or (if (step > 0) sum[0] > stop else sum[0] < stop)) {
                        pc = t.done;
                        continue;
                    }
                    f[r] = .{ .int = sum[0] };
                    f[r + 3] = f[r];
                    pc = t.body;
                },
                else => return unsupported,
            }
        }
    }
    fn fold(self: *State, id: Id) !void {
        const g = self.g;
        const blocks = g.blocks.items;
        const b = blocks[id];
        const c = b.term.counted;
        if (c.advance or c.body != id + 1 or c.done <= id + 1 or c.done > blocks.len) return unsupported;
        const last = c.done - 1;
        const tail = blocks[last];
        if (tail.term != .counted or !tail.term.counted.advance or tail.term.counted.base != c.base or tail.term.counted.body != c.body) return unsupported;
        const f = self.facts;
        if (try f[c.base].num() != 1 or try f[c.base + 2].num() != 1) return unsupported;
        var carry: ?Id = null;
        for (blocks[c.body..last]) |inner| {
            if (inner.term == .counted and inner.term.counted.base < c.base + 4) return unsupported;
            for (g.ops.items[inner.first..inner.end]) |op| {
                if (op == .check_number) continue;
                const dst = switch (op) {
                    .copy => |v| v.dst,
                    .binary => |v| v.dst,
                    .load => |v| v.dst,
                    .len => |v| v.dst,
                    else => return unsupported,
                };
                if (dst >= c.base + 4) continue;
                if (dst >= c.base or (carry != null and carry.? != dst)) return unsupported;
                carry = dst;
            }
        }
        const k = carry orelse return unsupported;
        const init = try f[k].num();
        if (init < 0 or init > 0xffffffff) return unsupported;
        f[k] = .{ .linear = .{} };
        f[c.base + 3] = .unknown;
        try self.walk(c.body, last, true);
        if (f[k] != .linear) return unsupported;
        const expr = f[k].linear;
        const m = expr.modulus orelse return unsupported;
        if (@max(@as(u64, @intCast(init)), m - 1) > self.limit) return unsupported;
        const begin = g.ops.items.len;
        try g.add(.{ .fold = .{ .bound = c.base + 1, .dst = k, .initial = @intCast(init), .body = expr } });
        blocks[id] = .{ .first = begin, .end = begin + 1, .term = .{ .jump = c.done }, .line = b.line };
        for (blocks[c.body..c.done]) |*dead| dead.* = .{};
        // Propagate the replacement's proved type through the continuation.
        // Stop at a join or any unmodelled write, never infer from one arm.
        @memset(f, .unknown);
        f[k] = .{ .int = 0 };
        for (blocks[c.done..], c.done..) |after, j| {
            for (g.ops.items[after.first..after.end]) |*op| switch (op.*) {
                .copy => |cp| {
                    const value = self.get(cp.src);
                    f[cp.dst] = value;
                },
                .print => |*out| if (f[out.src] == .int) {
                    out.kind = .int;
                },
                .text, .argument => {},
                else => return,
            };
            if (after.term != .jump or after.term.jump != j + 1) return;
        }
    }
    fn prefix(self: *State) !void {
        const blocks = self.g.blocks.items;
        var pc: Id = 0;
        while (pc < blocks.len) {
            try self.tick();
            const b = blocks[pc];
            for (self.g.ops.items[b.first..b.end], b.first..) |op, k| switch (op) {
                .parse => |p| self.facts[p.dst] = .unknown,
                .text, .argument, .print => {},
                else => try self.eval(op, k, false),
            };
            switch (b.term) {
                .jump => |j| {
                    if (j != pc + 1) return;
                    pc = j;
                },
                .branch => |br| {
                    // A conditional join invalidates all facts; never infer a
                    // constant from only one of its predecessors.
                    if (br.yes <= pc or br.no <= pc) return;
                    if (@max(br.yes, br.no) != pc + 2) return;
                    const skipped = blocks[pc + 1];
                    if (skipped.term != .jump or skipped.term.jump != pc + 2) return;
                    @memset(self.facts, .unknown);
                    pc = @max(br.yes, br.no);
                },
                .counted => |t| {
                    if (t.advance) return;
                    if (self.facts[t.base + 1] != .int) return self.fold(pc);
                    try self.walk(pc, t.done, false);
                    pc = t.done;
                },
                else => return,
            }
        }
    }
};
pub fn run(g: *ir.Graph) !void {
    try @import("extent.zig").plan(g);
    const facts = try g.arena.alloc(Fact, g.count);
    @memset(facts, .unknown);
    var s = State{ .g = g, .facts = facts };
    s.prefix() catch |err| switch (err) {
        error.UnsupportedOperation => {},
        else => return err,
    };
}
