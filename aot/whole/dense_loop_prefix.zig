//! Monotone prefix certificates. A completed fill provides a lower bound
//! even after later writes. Equality of two lengths requires the stronger
//! invariant: same full initialization and no intervening extension.
const q = @import("dense_loop_proof.zig");
const bc = @import("../../src/bytecode.zig");
const cfg = @import("dense_loop_cfg.zig");
const Id = cfg.Id;
const Plan = q.Plan;
const Error = cfg.Error;
const Context = q.Context;
// Inherited bounds hold at child entry, including bytecode PC zero.
const Extent = struct { inherited: bool = false, end: u32 = 0, limit: Id = 0, minimum: i64 = 0, group: u16 = 0 };
pub const Prefix = struct {
    rows: [16]Extent = @splat(.{}),
    parent: ?*const Prefix = null,
    budget: *cfg.Budget,
    guard_head: ?u32 = null,
    modified: u16 = 0,
    // Equality is stronger than a lower bound. If any store or call can
    // break it on a backedge, reverify with those groups disabled.
    unstable: u16 = 0,
    disabled: u16 = 0,
    pub fn child(self: *const Prefix, parent: *Plan, pc: u32) Error!Prefix {
        const g = parent.graph;
        const args = g.nodes[pc].tail;
        var result = Prefix{ .parent = self, .budget = self.budget, .disabled = self.disabled };
        try self.budget.charge(self.rows.len);
        for (self.rows, 0..) |row, k| {
            if (!row.inherited and (row.end == 0 or !g.p.dom.dominates(row.end, pc))) continue;
            // Sites name physical descriptors across clones; SSA ids and
            // dominator PCs are local. Never reuse a parent id in the child.
            var entry = Extent{ .inherited = true, .minimum = row.minimum, .group = row.group };
            if (row.limit != 0) {
                try self.budget.charge(args.len);
                for (args, 1..) |arg, id| if (g.reps[arg] == row.limit) {
                    entry.limit = @intCast(id);
                    break;
                };
            }
            result.rows[k] = entry;
        }
        return result;
    }
    pub fn invalidate(self: *Prefix, sites: u16) void {
        self.modified |= sites;
        for (&self.rows) |*row| if (row.group & sites != 0) {
            if (@popCount(row.group) > 1) self.unstable |= row.group;
            row.group = 0;
        };
    }
    pub fn covers(self: *const Prefix, plan: *Plan, pc: u32, sites: u16, id: Id) bool {
        const g = plan.graph;
        const rep = g.reps[id];
        if (sites == 0 or rep == 0) return false;
        var bits = sites;
        while (bits != 0) : (bits &= bits - 1) {
            const row = self.rows[@ctz(bits)];
            if (!row.inherited and (row.end == 0 or !g.p.dom.dominates(row.end, pc))) return false;
            if (row.limit == rep) continue;
            if (plan.values[id].exact) |k| if (k <= row.minimum) continue;
            return false;
        }
        return true;
    }
    fn length(self: *const Prefix, plan: *Plan, pc: u32, sites: u16, role: Id, id: Id) bool {
        const g = plan.graph;
        const d = g.defs[g.reps[id]] orelse return false;
        if (g.p.code[d].op != .len or !g.p.dom.dominates(d, pc)) return false;
        if (role != 0 and g.reps[g.nodes[d].b] == role) return true;
        return self.equal(plan, d, sites, plan.values[g.nodes[d].b].sites);
    }
    pub fn equal(self: *const Prefix, plan: *Plan, d: u32, sites: u16, other: u16) bool {
        const g = plan.graph;
        if (sites == other and @popCount(sites) == 1) return true;
        if (sites == 0 or other == 0) return false;
        const set = sites | other;
        var bits = set;
        while (bits != 0) : (bits &= bits - 1) {
            const row = self.rows[@ctz(bits)];
            if (set & ~row.group != 0 or (!row.inherited and (row.end == 0 or !g.p.dom.dominates(row.end, d)))) return false;
        }
        return true;
    }
    fn guarded(self: *const Prefix, plan: *Plan, pc: u32, sites: u16, role: Id, id: Id) bool {
        const g = plan.graph;
        const p = g.p;
        const index = plan.values[id].exact;
        if (index != null and index.? < 1) return false;
        if (index != null and self.covers(plan, pc, sites, id)) return true;
        if (index == null) {
            if (!self.length(plan, pc, sites, role, id) and !self.covers(plan, pc, sites, id)) return false;
            if (plan.values[id].minimum() >= 1) return true;
        }
        // A second length load need not be live on the original guard
        // edge. Visit only comparisons, bounded by the shared proof budget.
        var cursor = self.guard_head;
        while (cursor) |j| : (cursor = plan.info[j].prior_guard) {
            self.budget.charge(1) catch return false;
            const branch = bc.condBranchOf(p.code[j], j).?;
            if (!p.dom.dominates(j, pc) or branch.target == j + 1) continue;
            const target: u32 = @intCast(branch.target);
            const dest = if (g.nodes[target].preds == 1 and p.dom.dominates(target, pc)) target else if (g.nodes[j + 1].preds == 1 and p.dom.dominates(j + 1, pc)) j + 1 else continue;
            const bound = g.nodes[j].b;
            var fact = plan.values[bound];
            @import("dense_loop_bounds.zig").refine(plan, .{ .pred = j, .id = bound }, dest, &fact);
            if (fact.minimum() < (index orelse 1)) continue;
            if (!self.length(plan, j, sites, role, bound) and !self.covers(plan, pc, sites, bound)) continue;
            // A previously saved length might still be zero when this guard
            // sees a later append. Only the guarded value or a newer length.
            if (index == null and g.reps[id] != g.reps[bound]) {
                const def = g.defs[g.reps[id]] orelse continue;
                if (!self.length(plan, pc, sites, role, id) or !p.dom.dominates(dest, def)) continue;
            }
            return true;
        }
        return false;
    }
    pub fn inBounds(self: *const Prefix, plan: *Plan, pc: u32, sites: u16, role: Id, id: Id) bool {
        const g = plan.graph;
        const v = plan.values;
        if (v[id].mask != q.int or sites == 0) return false;
        const h = g.nodes[pc].owner orelse return self.guarded(plan, pc, sites, role, id);
        const head = g.nodes[h];
        const step: i64 = v[head.c].exact orelse if (v[head.c].minimum() >= 1) 1 else return self.guarded(plan, pc, sites, role, id);
        const index = for (g.nodes[h + 1].args) |arg| {
            if (arg.reg == g.p.code[h].a + 3) break arg.id;
        } else return self.guarded(plan, pc, sites, role, id);
        const delta = offset(plan, id, index) orelse return self.guarded(plan, pc, sites, role, id);
        const low = if (step > 0) head.a else head.b;
        const high = if (step > 0) head.b else head.a;
        const first = v[low].exact orelse return false;
        if (@as(i128, first) + delta < 1 or v[head.out].mask != q.int) return false;
        if (delta <= 0 and (self.covers(plan, h, sites, high) or self.length(plan, h, sites, role, high))) return true;
        const d = g.defs[g.reps[high]] orelse return false;
        const top = g.nodes[d].b;
        if (g.reps[top] == g.reps[high]) return false;
        const shift = offset(plan, high, top) orelse return false;
        if (shift > 0 or shift + delta > 0) return false;
        // Length is non-negative. Never move a subtraction across an
        // unconstrained signed bound: MIN - 1 wraps to MAX.
        if (self.length(plan, h, sites, role, top)) return true;
        if (!self.covers(plan, h, sites, top) or v[top].minimum() < 0) return false;
        // On this Linux x86-64 target a completed, contiguous 8-byte fill
        // occupies strictly less than 2^56 bytes. Positive floating limits
        // are thus below 2^53. Subtracting a small positive integer cannot
        // round an in-range interior endpoint above floor(limit)-distance.
        return true;
    }
    pub fn point(self: *Prefix, plan: *Plan, pc: u32, sites: u16, key: i64) bool {
        if (key <= 0 or @popCount(sites) != 1) return false;
        const row = &self.rows[@ctz(sites)];
        if (key != 1 and (row.minimum < key - 1 or !plan.graph.p.dom.dominates(row.end, pc))) return false;
        self.invalidate(sites);
        row.* = .{ .minimum = key, .end = pc };
        return true;
    }
    pub fn fill(self: *Prefix, plan: *Plan, h: u32, sites: u16) void {
        if (@popCount(sites) != 1) return;
        const g = plan.graph;
        const head = g.nodes[h];
        const end = h + 2 + @as(u32, @intCast(g.p.code[h].aux));
        const row = &self.rows[@ctz(sites)];
        if (row.end == end and row.limit == g.reps[head.b]) return;
        const fresh = row.end == 0 and self.modified & sites == 0;
        self.invalidate(sites);
        row.* = .{ .end = end, .limit = g.reps[head.b], .minimum = @max(0, plan.values[head.b].minimum()) };
        if (!fresh or head.owner != null or plan.parent != null or self.disabled & sites != 0) return;
        row.group = sites;
        for (&self.rows, 0..) |*other, k| {
            if (other == row or other.group == 0 or other.limit != row.limit or !g.p.dom.dominates(other.end, end)) continue;
            row.group |= @as(u16, 1) << @intCast(k);
            other.group |= sites;
        }
    }
};
pub fn offset(plan: *Plan, id: Id, base: Id) ?i64 {
    const g = plan.graph;
    if (g.reps[id] == g.reps[base]) return 0;
    const d = g.defs[g.reps[id]] orelse return null;
    const i = g.p.code[d];
    const f = bc.arithFormOf(i.op) orelse return null;
    if (f.shape != .rk or g.reps[g.nodes[d].b] != g.reps[base]) return null;
    const k = g.p.constants[i.c];
    if (!k.isInt() or k.asInt() < -65536 or k.asInt() > 65536) return null;
    return switch (f.base) {
        .add => k.asInt(),
        .sub => -k.asInt(),
        else => null,
    };
}
// Only a single update to the counter can reach the latch. Its block must
// proceed through the store, never skipping it on an intermediate branch.
pub fn append(ctx: *Context, plan: *Plan, pc: u32, h: u32) Error!bool {
    const g = plan.graph;
    const p = g.p;
    const n = g.nodes[pc];
    if (@popCount(plan.values[n.a].sites) != 1) return false;
    const d = g.defs[g.reps[n.b]] orelse return false;
    if (d <= h or d >= pc or !p.dom.dominates(d, pc)) return false;
    const counter = p.code[d].a;
    if (counter >= p.code[h].a or p.code[pc].b != counter) return false;
    const phi = for (g.nodes[h + 1].args) |arg| {
        if (arg.reg == counter) break arg;
    } else return false;
    if (phi.inputs.len != 2 or offset(plan, n.b, phi.id) != 1) return false;
    const init = phi.inputs[0].id;
    if (plan.values[init].exact != 0) {
        const def = g.defs[g.reps[init]] orelse return false;
        if (p.code[def].op != .len or plan.values[g.nodes[def].b].sites != plan.values[n.a].sites) return false;
    }
    const last = h + 1 + @as(u32, @intCast(p.code[h].aux));
    try ctx.budget.charge(last - h);
    for (h + 1..last) |k| {
        const ins = p.code[k];
        const node = g.nodes[k];
        if (ins.op == .for_prep or ins.op == .call or ins.op == .new_table) return false;
        if (k != d and node.out != 0 and ins.a == counter) return false;
        if (k >= d and k < pc and (ins.op == .jmp or bc.condBranchOf(ins, k) != null or ins.op == .ret)) return false;
    }
    plan.info[pc].counter = counter;
    return true;
}
