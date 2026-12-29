//! Pruned register SSA over the production CFG for closed-shape records.
//! Supports numeric-for, while/repeat, fused 2-level index ops, and bounded
//! interprocedural specialization budgets.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const successors = @import("../../src/bc_liveness.zig").successors;
const num = @import("cli_number.zig");

pub const Error = error{ Outside, OutOfMemory };

pub fn jumpTarget(ins: bc.Instr, pc: usize) usize {
    return @intCast(@as(i64, @intCast(pc)) + 1 + ins.aux);
}
pub const Id = u32;

pub const Budget = struct {
    n: usize = 0,
    visits: usize = 0,
    edges: usize = 0,
    clones: usize = 0,
    loops: usize = 0,
    record_ops: usize = 0,
    tables: usize = 0,

    pub fn count(self: *Budget, p: *const bc.Proto, depth: usize) Error!void {
        if (depth > 8 or !p.dom.available() or !p.reg_live.available() or p.code.len > 1048576 or p.tbc_vars.len != 0) {
            return error.Outside;
        }
        for (p.code, 0..) |i, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            self.n +|= 1;
            for (successors(i, @intCast(pc), p.code.len)) |s| if (s != null) {
                self.n +|= 1;
            };
            if (i.op == .call and i.b != bc.all_results) self.n +|= i.b;
            if (i.op == .for_prep or i.op == .loop) self.loops += 1;
            if (i.op == .new_table) self.tables += 1;
            if (i.op == .set_field or i.op == .get_field) {
                self.record_ops += 1;
            }
            if (i.op == .get_index2 or i.op == .set_index2) {
                self.record_ops += 1;
            }
            if (i.op == .load_const) {
                if (num.bytes(p.constants[i.b]) != null) {
                    // Track literal string keys loaded for dynamic-looking set_index/get_index.
                }
            }
        }
        for (p.protos) |child| try self.count(child, depth + 1);
    }

    pub fn charge(self: *Budget, n: usize) Error!void {
        self.visits +|= n;
        if (self.visits > @min(self.n *| 192, 16 * 1024 * 1024)) return error.Outside;
    }

    pub fn dependency(self: *Budget, n: usize) Error!void {
        self.edges +|= n;
        if (self.edges > @min(self.n *| 24, 2 * 1024 * 1024)) return error.Outside;
    }

    pub fn clone(self: *Budget, n: usize) Error!void {
        self.clones +|= n;
        if (self.clones > @min(@max(256, self.n / 2), 16384)) return error.Outside;
    }
};

pub const Input = struct { id: Id, pred: u32 };
pub const Arg = struct { reg: u16, id: Id, inputs: []Input };

pub const Node = struct {
    leader: bool = false,
    preds: u32 = 0,
    filled: u32 = 0,
    args: []Arg = &.{},
    a: Id = 0,
    b: Id = 0,
    c: Id = 0,
    aux: Id = 0,
    out: Id = 0,
    tail: []Id = &.{},
    owner: ?u32 = null,
};

pub const Graph = struct {
    p: *const bc.Proto,
    nodes: []Node,
    count: Id = 0,
    reps: []Id = &.{},
    defs: []?u32 = &.{},

    fn simplify(g: *Graph, mem: std.mem.Allocator, budget: *Budget) Error!void {
        const reps = try mem.alloc(Id, g.count + 1);
        for (reps, 0..) |*r, k| r.* = @intCast(k);
        var changed = true;
        while (changed) {
            changed = false;
            try budget.charge(g.nodes.len + reps.len);
            for (g.nodes) |n| for (n.args) |arg| {
                if (arg.inputs.len == 0 or reps[arg.id] != arg.id) continue;
                try budget.charge(arg.inputs.len);
                var unique: ?Id = null;
                for (arg.inputs) |edge| {
                    const source = reps[edge.id];
                    if (source == arg.id) continue;
                    if (unique != null and unique.? != source) {
                        unique = null;
                        break;
                    }
                    unique = source;
                }
                if (unique) |id| {
                    reps[arg.id] = id;
                    changed = true;
                }
            };
            for (reps) |*id| id.* = reps[id.*];
        }
        g.reps = reps;
    }

    fn fresh(g: *Graph) Id {
        g.count += 1;
        return g.count;
    }

    pub fn init(mem: std.mem.Allocator, p: *const bc.Proto, budget: *Budget) Error!Graph {
        var g = Graph{ .p = p, .nodes = try mem.alloc(Node, p.code.len) };
        @memset(g.nodes, .{});
        if (p.code.len == 0) return error.Outside;
        g.nodes[0].leader = true;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            const succs = successors(ins, @intCast(pc), p.code.len);
            const split = succs[1] != null or ins.op == .jmp or ins.op == .for_loop;
            for (succs) |s| if (s) |dest| {
                g.nodes[dest].preds += 1;
                if (split or dest <= pc) g.nodes[dest].leader = true;
            };
        }
        for (g.nodes) |*n| if (n.preds > 1) {
            n.leader = true;
        };
        // Mark innermost loop owner (for_prep/for_loop and backward-edge loops).
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op == .for_prep) {
                const back = jumpTarget(ins, pc);
                if (back <= pc or back >= p.code.len or p.code[back].op != .for_loop) return error.Outside;
                const head: u32 = @intCast(pc);
                for (pc + 1..back + 1) |k| if (p.dom.reachable(@intCast(k))) {
                    const cur = g.nodes[k].owner;
                    if (cur == null or cur.? < head) g.nodes[k].owner = head;
                };
            } else if (ins.op != .for_loop) {
                for (successors(ins, @intCast(pc), p.code.len)) |s| if (s) |dest| {
                    if (dest <= pc and p.dom.dominates(@intCast(dest), @intCast(pc))) {
                        const head: u32 = @intCast(dest);
                        for (dest..pc + 1) |k| if (p.dom.reachable(@intCast(k))) {
                            const cur = g.nodes[k].owner;
                            if (cur == null or cur.? < head) g.nodes[k].owner = head;
                        };
                    }
                };
            }
        }
        const regs = try mem.alloc(Id, p.num_registers);
        @memset(regs, 0);
        for (0..p.num_params) |k| {
            if (k >= regs.len) return error.Outside;
            regs[k] = g.fresh();
        }
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            const n = &g.nodes[pc];
            if (n.leader and pc != 0) {
                if (n.filled == 0) return error.Outside;
                for (n.args) |arg| regs[arg.reg] = arg.id;
            }
            const a = ins.a;
            const b = ins.b;
            const c = ins.c;
            if (a < regs.len) n.a = regs[a];
            if (b < regs.len) n.b = regs[b];
            if (c < regs.len) n.c = regs[c];
            if (ins.op == .get_index2 or ins.op == .set_index2) {
                if (ins.aux < 0 or @as(usize, @intCast(ins.aux)) >= regs.len) return error.Outside;
                n.aux = regs[@intCast(ins.aux)];
            }
            if (ins.op == .call) {
                const end: usize = if (b == bc.all_results) blk: {
                    if (pc == 0 or n.leader or p.code[pc - 1].op != .call or p.code[pc - 1].c != bc.all_results) return error.Outside;
                    break :blk @as(usize, p.code[pc - 1].a) + 1;
                } else @as(usize, a) + 1 + b;
                if (end <= a or end > regs.len or (c > 8 and c != bc.all_results)) return error.Outside;
                n.tail = try mem.dupe(Id, regs[a + 1 .. end]);
                try budget.dependency(n.tail.len);
            }
            if (ins.op == .closure) {
                const caps = p.protos[b].upvalues;
                try budget.dependency(caps.len);
                n.tail = try mem.alloc(Id, caps.len);
                for (caps, n.tail) |cap, *id| id.* = if (cap.in_stack) regs[cap.index] else 0;
            }
            if (ins.op == .ret or ins.op == .set_list) {
                const count = if (b == bc.all_results) blk: {
                    if (ins.op != .ret or pc == 0 or p.code[pc - 1].op != .call or p.code[pc - 1].c != bc.all_results or p.code[pc - 1].a != a) return error.Outside;
                    break :blk @as(u16, 1);
                } else b;
                if (@as(usize, a) + count > regs.len) return error.Outside;
                try budget.dependency(count);
                n.tail = try mem.dupe(Id, regs[a..][0..count]);
            }
            if (ins.op == .for_prep or ins.op == .for_loop) {
                if (@as(usize, a) + 3 >= regs.len) return error.Outside;
                n.b = regs[a + 1];
                n.c = regs[a + 2];
                n.out = g.fresh();
                regs[a] = n.out;
                regs[a + 3] = n.out;
            } else if (bc.condBranchOf(ins, pc) == null) switch (ins.op) {
                .jmp, .ret, .halt, .set_index, .set_index2, .set_list, .set_field, .close_upvalues, .loop => {},
                .call => {
                    const count = if (c == bc.all_results) @as(u16, 1) else c;
                    if (@as(usize, a) + count > regs.len) return error.Outside;
                    for (regs[a..][0..count], 0..) |*slot, j| {
                        slot.* = g.fresh();
                        if (j == 0) n.out = slot.*;
                    }
                },
                .move => {
                    n.out = n.b;
                    regs[a] = n.b;
                },
                else => {
                    if (a >= regs.len) return error.Outside;
                    n.out = g.fresh();
                    regs[a] = n.out;
                },
            };
            for (successors(ins, @intCast(pc), p.code.len)) |s| if (s) |dest| {
                const d = &g.nodes[dest];
                if (!d.leader) continue;
                if (d.filled == 0) {
                    const row = p.reg_live.row(dest);
                    try budget.charge(row.len);
                    var live: usize = 0;
                    for (row) |word| live += @popCount(word);
                    try budget.dependency(live *| d.preds);
                    d.args = try mem.alloc(Arg, live);
                    const inputs = try mem.alloc(Input, live * d.preds);
                    var at: usize = 0;
                    for (row, 0..) |word, j| {
                        var bits = word;
                        while (bits != 0) : (bits &= bits - 1) {
                            const r: u16 = @intCast(j * 64 + @ctz(bits));
                            if (r >= regs.len) return error.Outside;
                            d.args[at] = .{
                                .reg = r,
                                .id = if (d.preds == 1 and bc.condBranchOf(ins, pc) == null) regs[r] else g.fresh(),
                                .inputs = inputs[at * d.preds ..][0..d.preds],
                            };
                            at += 1;
                        }
                    }
                }
                for (d.args) |arg| arg.inputs[d.filled] = .{ .id = regs[arg.reg], .pred = @intCast(pc) };
                d.filled += 1;
            };
        }
        g.defs = try mem.alloc(?u32, g.count + 1);
        @memset(g.defs, null);
        for (g.nodes, p.code, 0..) |n, ins, k| if (n.out != 0 and ins.op != .move) {
            g.defs[n.out] = @intCast(k);
        };
        try g.simplify(mem, budget);
        return g;
    }
};
