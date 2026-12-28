//! Edge facts for numeric bounds. An ordered lower bound survives only if
//! every incoming edge proves it. A successful complete unit fill bounds
//! its positive numeric limit, never the input to an arbitrary loop.
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const cfg = @import("dense_loop_cfg.zig");

// Walk a single iteration backwards. A break or return need not write;
// reaching the latch does. Never use a conditional nil-copy as a witness.
pub fn mustWrite(ctx: *q.Context, plan: *q.Plan, h: u32, pc: u32) cfg.Error!bool {
    const g = plan.graph;
    const p = g.p;
    const last = h + 1 + @as(u32, @intCast(p.code[h].aux));
    if (!p.dom.reachable(last)) return true;
    if (p.dom.dominates(pc, last)) return true;
    if (last - h > 257) return false;
    try ctx.budget.charge(2 * (last - h));
    const n = g.nodes[pc];
    var covered: [258]bool = undefined;
    covered[last - h] = false;
    var j = last;
    while (j > h + 1) {
        j -= 1;
        const ins = p.code[j];
        const node = g.nodes[j];
        if (ins.op == .set_index and node.owner == h and g.reps[node.a] == g.reps[n.a] and g.reps[node.b] == g.reps[n.b]) {
            covered[j - h] = true;
            continue;
        }
        covered[j - h] = true;
        for (@import("../../src/bc_liveness.zig").successors(ins, j, p.code.len)) |edge| if (edge) |s| {
            if (s <= j) return false;
            if (s <= last and !covered[s - h]) covered[j - h] = false;
        };
    }
    return covered[1];
}

// Mark a candidate postcondition on both loop-exit edges. The graph and
// dominating write are immutable; operand kinds are checked during solving.
// Only an unconditional unit-index store to an invariant handle qualifies.
pub fn markFill(ctx: *q.Context, plan: *q.Plan, h: u32) cfg.Error!void {
    const g = plan.graph;
    const p = g.p;
    const loop = p.code[h];
    const last = h + 1 + @as(u32, @intCast(loop.aux));
    if (!p.dom.reachable(last)) return;
    const first = g.defs[g.reps[g.nodes[h].a]];
    if (first) |d| if (p.code[d].op == .load_int and p.code[d].aux != 1) return;
    try ctx.budget.charge(g.nodes[h + 1].args.len + last - h);
    const idx = for (g.nodes[h + 1].args) |arg| {
        if (arg.reg == loop.a + 3) break arg.id;
    } else return;
    for (h + 1..last) |k| {
        const i = p.code[k];
        const n = g.nodes[k];
        if (i.op != .set_index or n.owner != h or g.reps[n.b] != idx) continue;
        try ctx.budget.charge(g.nodes[h + 1].args.len);
        for (g.nodes[h + 1].args) |arg| {
            if (arg.reg >= loop.a or g.reps[arg.id] != g.reps[n.a] or arg.inputs.len != 2 or g.reps[arg.inputs[1].id] != g.reps[arg.id]) continue;
            if (!try mustWrite(ctx, plan, h, @intCast(k))) continue;
            plan.info[h].completed = g.reps[g.nodes[h].b];
            return;
        }
    }
}
pub inline fn refine(plan: *q.Plan, edge: cfg.Input, dest: usize, f: *q.Fact) void {
    if (f.mask & q.number == 0) return;
    const g = plan.graph;
    const i = g.p.code[edge.pred];
    const n = g.nodes[edge.pred];
    if (i.op == .for_prep or i.op == .for_loop) {
        if (!f.floored or f.mask & q.float == 0) return;
        const h = if (i.op == .for_prep) edge.pred else n.owner orelse return;
        if (dest != h + 2 + @as(u32, @intCast(g.p.code[h].aux)) or plan.info[h].completed != g.reps[edge.id]) return;
        const head = g.nodes[h];
        if (plan.values[head.a].exact != 1 or plan.values[head.c].exact != 1) return;
        // floor's only floating results are NaN or outside signed i64.
        // A nonnegative ordered value cannot be negative or NaN; a positive
        // out-of-range extent cannot pass the allocator's word-count check.
        f.filled_limit = true;
        if (f.nonNan() and f.minimum() >= 0) f.mask &= ~q.float;
        return;
    }
    const cmp = bc.cmpBranchOf(i.op) orelse return;
    if (g.reps[n.b] != g.reps[edge.id]) return;
    const branch = bc.condBranchOf(i, edge.pred).?;
    if (branch.target == edge.pred + 1) return;
    const k = bc.cmpConstant(i, g.p) orelse return;
    if (!k.isInt()) return;
    const yes = (branch.target == dest) == branch.on_true;
    if (!yes and !f.nonNan()) return;
    const strict = switch (cmp.rel) {
        .ge, .gt, .eq => if (yes) cmp.rel == .gt else return,
        .lt, .le => if (!yes) cmp.rel == .le else return,
    };
    f.ordered = true;
    const minimum = k.asInt() +| @as(i64, @intFromBool(strict and (f.floored or f.mask & q.float == 0)));
    f.lower = @max(f.lower, minimum);
    if (f.filled_limit and f.floored and f.minimum() >= 0) f.mask &= ~q.float;
}
