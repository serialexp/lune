//! A successful strict operation may establish the next store's bounds.
//! Tagged recovery executes that operation in order, never invents a fault.
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const cfg = @import("dense_loop_cfg.zig");
const prefix = @import("dense_loop_prefix.zig");

// A just-loaded nil may be ignored only when it also denotes an absent
// destination. Do not let a conditional copy masquerade as a fill witness.
pub fn point(plan: *q.Plan, cert: *const prefix.Prefix, pc: u32) bool {
    const g = plan.graph;
    const n = g.nodes[pc];
    if (pc == 0 or !plan.values[n.b].subset(q.number | q.nil)) return false;
    const d = g.defs[g.reps[n.c]] orelse return false;
    if (d + 1 != pc or g.nodes[pc].leader or g.p.code[d].op != .get_index) return false;
    const read = g.nodes[d];
    if (g.reps[read.c] != g.reps[n.b] and (plan.values[n.b].exact == null or plan.values[read.c].exact != plan.values[n.b].exact)) return false;
    if (n.owner) |h| {
        const head = g.nodes[h];
        if (plan.values[head.a].exact == 1 and plan.values[head.c].exact == 1) {
            for (g.nodes[h + 1].args) |arg| if (arg.reg == g.p.code[h].a + 3 and g.reps[n.b] == arg.id) return false;
        }
    }
    return cert.equal(plan, d, plan.values[n.a].sites, plan.values[read.b].sites);
}

// If strict operations returned, their operands were numeric. Two integral
// keys bracketing the induction variable prove it is in the same contiguous
// prefix (offsets <=65536, capacity <2^53, so no wrapping pair). With FP
// induction require the identical key: rounded offsets cannot certify it.
pub fn strict(ctx: *q.Context, plan: *q.Plan, cert: *const prefix.Prefix, pc: u32) cfg.Error!bool {
    const g = plan.graph;
    const p = g.p;
    const n = g.nodes[pc];
    const key = g.reps[n.b];
    const fact = plan.values[n.b];
    if (!fact.subset(q.number | q.nil)) return false;
    var induction = false;
    if (n.owner) |h| {
        const head = g.nodes[h];
        try ctx.budget.charge(g.nodes[h + 1].args.len);
        for (g.nodes[h + 1].args) |arg| if (arg.reg == p.code[h].a + 3 and arg.id == key) {
            // Unit fills must allocate even if iteration one is an overwrite.
            if (plan.values[head.a].exact == 1 and plan.values[head.c].exact == 1) return false;
            induction = true;
        };
    }
    // Stay inside this iteration and stop at the last possible length change.
    var start = pc;
    while (start != 0) {
        try ctx.budget.charge(1);
        const k = start - 1;
        if (g.nodes[k].owner != n.owner) break;
        switch (p.code[k].op) {
            .call, .new_table, .set_list, .set_field => break,
            .set_index => if (!plan.info[k].overwrite) break,
            else => {},
        }
        start = k;
    }
    try ctx.budget.charge(pc - start);
    var lower = false;
    var upper = false;
    for (start..pc) |k| {
        const ins = p.code[k];
        const node = g.nodes[k];
        if (!p.dom.dominates(@intCast(k), pc)) continue;
        const both = if (bc.arithFormOf(ins.op)) |op| op.shape == .rr else if (ins.op == .neg) false else if (bc.cmpBranchOf(ins.op)) |cmp| blk: {
            if (cmp.rel == .eq) continue;
            break :blk cmp.rhs == .reg;
        } else if (ins.op == .lt or ins.op == .gt or ins.op == .le or ins.op == .ge) true else continue;
        for ([_]cfg.Id{ node.b, if (both) node.c else 0 }) |id| {
            const d = g.defs[g.reps[id]] orelse continue;
            if (d < start or d >= k or p.code[d].op != .get_index or !p.dom.dominates(d, @intCast(k))) continue;
            const read = g.nodes[d];
            if (!cert.equal(plan, d, plan.values[n.a].sites, plan.values[read.b].sites)) continue;
            const delta = if (fact.exact != null and plan.values[read.c].exact == fact.exact) 0 else prefix.offset(plan, read.c, key) orelse continue;
            // The typed region independently checks the integer tag and
            // interval. This read may be guarded there even if fractional
            // recovery cannot use it as a proof of the store.
            if (induction) plan.info[d].checked = true;
            if (delta != 0 and fact.mask != q.int) continue;
            lower = lower or delta <= 0;
            upper = upper or delta >= 0;
        }
    }
    return lower and upper;
}
