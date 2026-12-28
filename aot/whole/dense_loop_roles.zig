//! Verify demanded slot relations on the frozen graph. Disjointness is
//! established by zipping *the same* incoming edges, never independent unions.
const bc = @import("../../src/bytecode.zig");
const cfg = @import("dense_loop_cfg.zig");
const q = @import("dense_loop_proof.zig");
const Error = cfg.Error;
const Id = cfg.Id;
const Plan = q.Plan;
const Context = q.Context;
fn headerArg(plan: *Plan, header: u32, id: Id) ?cfg.Arg {
    for (plan.graph.nodes[header + 1].args) |arg| if (arg.id == id) return arg;
    return null;
}
fn distinct(ctx: *Context, plan: *Plan, header: u32, a: Id, b: Id) Error!bool {
    if (a == b) return false;
    if (plan.values[a].sites & plan.values[b].sites == 0) return true;
    try ctx.budget.charge(plan.graph.nodes[header + 1].args.len * 2);
    const left = headerArg(plan, header, a) orelse return false;
    const right = headerArg(plan, header, b) orelse return false;
    if (left.inputs.len != 2 or right.inputs.len != 2) return false;
    for (left.inputs, right.inputs) |x, y| {
        if (x.pred != y.pred) return false;
        if (x.pred == header) {
            if (plan.values[x.id].sites & plan.values[y.id].sites != 0) return false;
        } else {
            const u = plan.graph.reps[x.id];
            const v = plan.graph.reps[y.id];
            if (!((u == a and v == b) or (u == b and v == a))) return false;
        }
    }
    return true;
}
// A clone parameter corresponds to one actual operand at one call site.
// Walk through forwarding helpers, never infer separation from site unions.
fn callerDistinct(ctx: *Context, plan: *Plan, a: Id, b: Id) Error!bool {
    const parent = plan.parent orelse return false;
    const call = parent.graph.nodes[plan.call_pc];
    if (a == 0 or b == 0 or a > call.tail.len or b > call.tail.len or a == b) return false;
    try ctx.budget.charge(1);
    const left = parent.graph.reps[call.tail[a - 1]];
    const right = parent.graph.reps[call.tail[b - 1]];
    if (call.owner) |outer| if (try distinct(ctx, parent, outer, left, right)) return true;
    return callerDistinct(ctx, parent, left, right);
}
fn end(plan: *Plan, header: u32) u32 {
    return header + 1 + @as(u32, @intCast(plan.graph.p.code[header].aux));
}
const prefix = @import("dense_loop_prefix.zig");
// Induct over the *source role* at the outer header, not the union of
// physical sites. It is initialized on entry and either preserved or replaced
// by a complete fill of the same extent on every continuing outer edge.
fn carriedRead(ctx: *Context, plan: *Plan, cert: *const prefix.Prefix, pc: u32) Error!bool {
    const g = plan.graph;
    const p = g.p;
    const n = g.nodes[pc];
    const h = n.owner orelse return false;
    const head = g.nodes[h];
    const outer = head.owner orelse return carriedHelperRead(ctx, plan, cert, pc);
    if (plan.values[head.a].exact != 1 or plan.values[head.c].exact != 1 or plan.values[n.c].mask != q.int) return false;
    const source = g.reps[n.b];
    try ctx.budget.charge(g.nodes[outer + 1].args.len + g.nodes[h + 1].args.len);
    const arg = headerArg(plan, outer, source) orelse return false;
    if (arg.inputs.len != 2 or arg.inputs[0].pred != outer) return false;
    const limit = g.reps[head.b];
    if (!cert.covers(plan, outer, plan.values[arg.inputs[0].id].sites, head.b)) return false;
    // An extent varying with the pass is not an invariant.
    if (plan.values[head.b].exact == null and !invariant(g, outer, limit)) return false;
    const index = headerArg(plan, h, g.reps[n.c]) orelse return false;
    if (index.reg != p.code[h].a + 3) return false;
    const target = g.reps[arg.inputs[1].id];
    if (!try distinct(ctx, plan, outer, source, target)) return false;
    const last = end(plan, h);
    if (!p.dom.dominates(h, arg.inputs[1].pred) or !p.dom.reachable(last)) return false;
    try ctx.budget.charge(last - h);
    var found = false;
    for (h + 1..last) |k| {
        const ins = p.code[k];
        const node = g.nodes[k];
        if ((ins.op == .jmp or bc.condBranchOf(ins, k) != null) and @as(i64, @intCast(k)) + 1 + ins.aux > last) return false;
        if (ins.op == .set_index and node.owner == h and g.reps[node.a] == target and g.reps[node.b] == index.id and try @import("dense_loop_bounds.zig").mustWrite(ctx, plan, h, @intCast(k))) found = true;
    }
    return found;
}
fn carriedHelperRead(ctx: *Context, plan: *Plan, cert: *const prefix.Prefix, pc: u32) Error!bool {
    const parent = plan.parent orelse return false;
    const parent_cert = cert.parent orelse return false;
    const g = plan.graph;
    const p = g.p;
    const n = g.nodes[pc];
    const h = n.owner orelse return false;
    const head = g.nodes[h];
    if (plan.values[head.a].exact != 1 or plan.values[head.c].exact != 1 or plan.values[n.c].mask != q.int) return false;
    const pg = parent.graph;
    const call = pg.nodes[plan.call_pc];
    const outer = call.owner orelse return false;
    const source = g.reps[n.b];
    if (source == 0 or source > call.tail.len) return false;
    const parent_source = pg.reps[call.tail[source - 1]];
    try ctx.budget.charge(pg.nodes[outer + 1].args.len + g.nodes[h + 1].args.len + call.tail.len);
    const arg = headerArg(parent, outer, parent_source) orelse return false;
    if (arg.inputs.len != 2 or arg.inputs[0].pred != outer) return false;
    const entry_sites = parent.values[arg.inputs[0].id].sites;
    if (plan.values[head.b].exact != null) {
        if (!cert.covers(plan, h, entry_sites, head.b)) return false;
    } else {
        const limit_rep = g.reps[head.b];
        const parent_limit: Id = if (limit_rep >= 1 and limit_rep <= call.tail.len) blk: {
            const actual = call.tail[limit_rep - 1];
            if (parent.values[actual].exact == null and !invariant(pg, outer, pg.reps[actual])) return false;
            break :blk actual;
        } else if (g.defs[limit_rep]) |def| blk: {
            if (p.code[def].op != .get_upval) return false;
            const cap = plan.captures[p.code[def].b];
            if (cap.owner != parent) return false;
            break :blk cap.id;
        } else return false;
        if (!parent_cert.covers(parent, outer, entry_sites, parent_limit)) return false;
    }
    const index = headerArg(plan, h, g.reps[n.c]) orelse return false;
    if (index.reg != p.code[h].a + 3) return false;
    const parent_target = pg.reps[arg.inputs[1].id];
    if (!try distinct(ctx, parent, outer, parent_source, parent_target)) return false;
    if (!pg.p.dom.dominates(plan.call_pc, arg.inputs[1].pred)) return false;
    const target_param: Id = for (call.tail, 1..) |actual, j| {
        if (pg.reps[actual] == parent_target) break @intCast(j);
    } else return false;
    const last = end(plan, h);
    if (!p.dom.reachable(last)) return false;
    try ctx.budget.charge(p.code.len);
    for (p.code, 0..) |ins, k| {
        if (p.dom.reachable(@intCast(k)) and ins.op == .ret and !p.dom.dominates(h, @intCast(k))) return false;
    }
    try ctx.budget.charge(last - h);
    var found = false;
    for (h + 1..last) |k| {
        const ins = p.code[k];
        const node = g.nodes[k];
        if (ins.op == .ret or ((ins.op == .jmp or bc.condBranchOf(ins, k) != null) and @as(i64, @intCast(k)) + 1 + ins.aux > last)) return false;
        if (ins.op == .set_index and node.owner == h and g.reps[node.a] == target_param and g.reps[node.b] == index.id and try @import("dense_loop_bounds.zig").mustWrite(ctx, plan, h, @intCast(k))) found = true;
    }
    return found;
}
fn invariant(g: cfg.Graph, h: u32, id: Id) bool {
    for (g.nodes[h + 1].args) |arg| if (g.reps[arg.id] == id and arg.inputs.len == 2 and g.reps[arg.inputs[0].id] == id and g.reps[arg.inputs[1].id] == id) return true;
    return false;
}
fn store(ctx: *Context, plan: *Plan, pc: u32, cert: *prefix.Prefix) Error!void {
    const g = plan.graph;
    const p = g.p;
    const n = g.nodes[pc];
    const v = plan.values;
    const target = v[n.a];
    const info = &plan.info[pc];
    var mask = v[n.c].mask;
    if (v[n.c].proven_value) mask &= ~q.nil;
    const obligation = @import("dense_loop_obligation.zig");
    try ctx.budget.charge(if (n.owner) |h| g.nodes[h + 1].args.len else 1);
    info.copy = (mask & q.nil != 0 or v[n.b].mask != q.int) and obligation.point(plan, cert, pc);
    if (info.copy) mask &= ~q.nil;
    if (mask != q.int and mask != q.float) return error.Outside;
    for (ctx.sites[0..ctx.count], 0..) |s, k| if (q.has(target, k)) {
        if (s.element != mask or s.fields != 0 or (s.owner == plan and !p.dom.dominates(s.pc, pc))) return error.Outside;
    };
    info.checked = false;
    if (info.copy or cert.inBounds(plan, pc, target.sites, g.reps[n.a], n.b)) {
        info.overwrite = true;
        return;
    }
    if (try obligation.strict(ctx, plan, cert, pc)) {
        info.overwrite = true;
        info.checked = true;
        return;
    }
    if (v[n.b].mask != q.int) return error.Outside;
    if (v[n.b].exact) |key| {
        if (!cert.point(plan, pc, target.sites, key)) return error.Outside;
        const s = &ctx.sites[@ctz(target.sites)];
        if (s.bound) |bound| s.bound = @max(bound, @as(usize, @intCast(key)));
        return;
    }
    const h = n.owner orelse return error.Outside;
    if (try prefix.append(ctx, plan, pc, h)) {
        const site = &ctx.sites[@ctz(target.sites)];
        if (site.owner == plan and !p.dom.dominates(site.pc, h)) return error.Outside;
        site.bound = null;
        cert.invalidate(target.sites);
        info.header = h;
        return;
    }
    const head = g.nodes[h];
    const loop = p.code[h];
    const last = end(plan, h);
    if (v[head.a].exact != 1 or v[head.c].exact != 1) return error.Outside;
    // A completed iteration must execute this write, or the next one could
    // leave a hole. Break edges need no such obligation.
    if (!try @import("dense_loop_bounds.zig").mustWrite(ctx, plan, h, pc)) return error.Outside;
    try ctx.budget.charge(g.nodes[h + 1].args.len * 2);
    const index = headerArg(plan, h, g.reps[n.b]) orelse return error.Outside;
    if (index.reg != loop.a + 3) return error.Outside;
    const role = for (g.nodes[h + 1].args) |arg| {
        if (g.reps[arg.id] == g.reps[n.a]) break arg;
    } else return error.Outside;
    const first = role.inputs[0].id;
    for (role.inputs[1..]) |e| if (g.reps[e.id] != g.reps[role.id]) return error.Outside;
    if (@popCount(target.sites) > 1) {
        if (head.owner) |outer| {
            for (g.nodes[outer + 1].args) |other| {
                if (v[other.id].sites == target.sites and try distinct(ctx, plan, outer, g.reps[first], other.id)) {
                    info.distinct_role = g.reps[other.id];
                    break;
                }
            }
        } else {
            try ctx.budget.charge(p.num_params);
            for (1..@as(usize, p.num_params) + 1) |j| {
                if (v[j].sites == target.sites and try callerDistinct(ctx, plan, g.reps[first], @intCast(j))) {
                    info.distinct_role = @intCast(j);
                    break;
                }
            }
        }
        if (info.distinct_role == 0) return error.Outside;
    }
    var complete = true;
    try ctx.budget.charge(last - h);
    for (h + 1..last) |k| {
        const ins = p.code[k];
        if (ins.op == .ret or ((ins.op == .jmp or bc.condBranchOf(ins, k) != null) and @as(i64, @intCast(k)) + 1 + ins.aux > last)) complete = false;
    }
    plan.info[pc].header = h;
    // Every matching branch stores the same key into the same descriptor.
    // Exact preallocation in the tagged path occurs at whichever store runs
    // first. A separate checked overwrite must not discharge a fill witness.
    plan.info[pc].exact = complete;
    if (complete and p.dom.dominates(h, last + 1) and @popCount(target.sites) == 1) cert.fill(plan, h, target.sites) else cert.invalidate(target.sites);
    for (ctx.sites[0..ctx.count], 0..) |*s, k| if (q.has(target, k)) {
        if (@popCount(target.sites) > 1) s.bound = null;
        if (s.owner == plan and !p.dom.dominates(s.pc, h)) return error.Outside;
        if (v[head.b].exact) |limit| {
            if (s.bound) |bound| s.bound = @max(bound, @as(usize, @intCast(@max(0, limit))));
        } else s.bound = null;
    };
}
pub fn verify(ctx: *Context, plan: *Plan) Error!void {
    const cert = try validate(ctx, plan, .{ .budget = &ctx.budget });
    if (cert.unstable != 0) _ = try validate(ctx, plan, .{ .budget = &ctx.budget, .disabled = 0xffff });
    for (ctx.sites[0..ctx.count]) |*s| {
        if (s.bound) |bound| if (bound != 0 and bound <= 512) {
            s.scratch = try ctx.reserve(bound * 8);
        };
    }
}
fn validate(ctx: *Context, plan: *Plan, initial: prefix.Prefix) Error!prefix.Prefix {
    const g = plan.graph;
    const p = g.p;
    const v = plan.values;
    var cert = initial;
    try ctx.budget.charge(p.code.len);
    // The root was zeroed in Plan.build. Only a clone or a second
    // verification after invalidation can have stale validation proofs.
    if (cert.disabled != 0 or plan.parent != null) {
        for (plan.info) |*info| info.checked = false;
        for (v) |*value| value.proven_value = false;
    }
    for (p.code, 0..) |i, k| {
        const pc: u32 = @intCast(k);
        if (!p.dom.reachable(pc)) continue;
        const n = g.nodes[pc];
        const a = v[n.a];
        const b = v[n.b];
        const c = v[n.c];
        if (n.leader and n.preds != n.filled) return error.Outside;
        // Only propagate proofs from already validated incoming edges.
        // A backedge cannot certify its own loop header.
        for (n.args) |arg| {
            if (v[arg.id].mask & q.nil == 0 or arg.inputs.len == 0 or arg.inputs[0].id == arg.id) continue;
            try ctx.budget.charge(arg.inputs.len);
            for (arg.inputs) |edge| {
                if (edge.pred >= pc) break;
                if (v[edge.id].mask & q.nil != 0 and !v[edge.id].proven_value and !@import("dense_loop_calls.zig").nonNil(plan, edge, pc)) break;
            } else v[arg.id].proven_value = true;
        }
        if (bc.cmpBranchOf(i.op) != null and bc.cmpConstant(i, p) != null) {
            plan.info[pc].prior_guard = cert.guard_head;
            cert.guard_head = pc;
        }
        if (n.owner) |h| {
            const stop = end(plan, h);
            if (i.op == .new_table) {
                // A repeated allocation cannot leave the region in a carried
                // slot, including a break edge to the parent's continuation.
                const site = plan.info[pc].site.?;
                for ([_]u32{ h + 1, stop + 1 }) |dest| {
                    try ctx.budget.charge(g.nodes[dest].args.len);
                    for (g.nodes[dest].args) |arg| if (q.has(v[arg.id], site)) return error.Outside;
                }
            }
        }
        switch (i.op) {
            .for_prep => {
                for ([_]q.Fact{ a, b, c }) |f| if (!f.subset(q.scalar) and f.special != .literal and f.special != .argv) return error.Outside;
            },
            .set_list => {
                const s = &ctx.sites[@ctz(c.sites)];
                if (s.fields != 0 or n.tail.len == 0 or s.owner != plan or !p.dom.dominates(s.pc, pc)) return error.Outside;
                for (n.tail, 0..) |id, j| {
                    if (!v[id].subset(q.number) or v[id].mask != s.element or @popCount(s.element) != 1) return error.Outside;
                    const key = @as(i64, i.aux) + @as(i64, @intCast(j));
                    if (!cert.point(plan, pc, c.sites, key)) return error.Outside;
                    if (s.bound) |bound| s.bound = @max(bound, @as(usize, @intCast(key)));
                }
            },
            .set_index => if (plan.info[pc].field == 0) {
                const info = &plan.info[pc];
                info.overwrite = false;
                info.exact = false;
                info.header = null;
                info.counter = null;
                info.distinct_role = 0;
                try store(ctx, plan, pc, &cert);
            },
            .get_index => if (b.special != .arg and c.special != .literal) {
                if (!c.subset(q.number | q.nil)) return error.Outside;
                var kind: u8 = 0;
                for (ctx.sites[0..ctx.count], 0..) |s, id| if (q.has(b, id)) {
                    if (s.fields != 0) return error.Outside;
                    kind |= s.element;
                };
                if (@popCount(kind) > 1) return error.Outside;
                try ctx.budget.charge(if (n.owner) |h| g.nodes[h + 1].args.len else 1);
                plan.info[pc].present = kind != 0 and (cert.inBounds(plan, pc, b.sites, g.reps[n.b], n.c) or (@popCount(b.sites) > 1 and try carriedRead(ctx, plan, &cert, pc)));
                v[n.out].proven_value = plan.info[pc].present;
            },
            .call => {
                if (a.special == .closure) {
                    const child = plan.info[pc].child orelse return error.Outside;
                    const effects = try validate(ctx, child, try cert.child(plan, pc));
                    // Only growth may break equality. An overwrite leaves the
                    // caller's lower bounds and equal-length groups intact.
                    cert.invalidate(effects.modified);
                    cert.unstable |= effects.unstable;
                }
                if (a.special == .print) {
                    for (n.tail) |id| if (!v[id].subset(q.scalar) and v[id].special != .literal) return error.Outside;
                } else if (a.special == .floor and !v[n.tail[0]].subset(q.number | q.nil)) return error.Outside;
            },
            .jmp_if_true, .jmp_if_false, .jmp_if_not_nil => if (!a.subset(q.scalar)) return error.Outside,
            .not => if (!b.subset(q.scalar)) return error.Outside,
            .neg => if (!b.subset(q.number | q.nil)) return error.Outside,
            else => {
                if (bc.arithFormOf(i.op)) |form| {
                    if (!b.subset(q.number | q.nil) or (form.shape == .rr and !c.subset(q.number | q.nil))) return error.Outside;
                }
                const cmp = bc.cmpBranchOf(i.op);
                const eq = bc.eqFormOf(i.op);
                if (cmp != null or eq != null or i.op == .lt or i.op == .le or i.op == .gt or i.op == .ge) {
                    const rhs = if (cmp) |f| f.rhs else if (eq) |f| f.rhs else bc.CmpRhs.reg;
                    const equality = eq != null or (cmp != null and cmp.?.rel == .eq);
                    const mask = if (equality) q.scalar else q.number | q.nil;
                    if (rhs == .str or !b.subset(mask) or (rhs == .reg and !c.subset(mask))) return error.Outside;
                }
            },
        }
    }
    try ctx.budget.charge(0);
    return cert;
}
