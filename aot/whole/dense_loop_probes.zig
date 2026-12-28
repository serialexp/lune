//! Region-local load facts. Reuse only a proof of presence, not the value:
//! an intervening overwrite can change the payload, never shorten the prefix.
const q = @import("dense_loop_proof.zig");
const bc = @import("../../src/bytecode.zig");
const cfg = @import("dense_loop_cfg.zig");
const offset = @import("dense_loop_prefix.zig").offset;
const Bank = @import("dense_loop_bank.zig").Bank;

pub fn repeated(b: *const Bank, pc: u32) bool {
    const g = b.plan.graph;
    const p = g.p;
    const n = g.nodes[pc];
    if (b.kind != q.int) return false;
    const index = for (g.nodes[b.h + 1].args) |arg| {
        if (arg.reg == b.index) break arg.id;
    } else return false;
    const delta = offset(b.plan, n.c, index) orelse return false;
    for (b.h + 2..@max(b.h + 2, pc)) |k| {
        const branch = bc.condBranchOf(p.code[k], k) orelse continue;
        const d = b.probeSource(@intCast(k)) orelse continue;
        if (!p.dom.dominates(@intCast(k), pc)) continue;
        const target = if (branch.on_true != (branch.cond == .compare)) @as(u32, @intCast(branch.target)) else @as(u32, @intCast(k + 1));
        if (branch.target == k + 1 or g.nodes[target].preds != 1 or !p.dom.dominates(target, pc)) continue;
        const prior = g.nodes[d];
        if (g.reps[prior.b] == g.reps[n.b] and offset(b.plan, prior.c, index) == delta) return true;
    }
    return false;
}

// A numeric temporary merging float loads and an integer literal may share the
// float home if every consumer already requires FP arithmetic. In particular
// never change integer addition, key semantics, stores or a live-out tag.
pub const Defaults = struct {
    entries: [8]struct { join: cfg.Id, literal: cfg.Id } = undefined,
    count: usize = 0,
    pub fn contains(self: *const Defaults, id: cfg.Id) bool {
        for (self.entries[0..self.count]) |e| if (id == e.join or id == e.literal) return true;
        return false;
    }
    pub fn accept(self: *Defaults, b: *const Bank, arg: cfg.Arg) bool {
        const g = b.plan.graph;
        const rep = g.reps[arg.id];
        if (self.contains(rep)) return true;
        if (arg.id != rep or arg.inputs.len != 2 or self.count == self.entries.len) return false;
        var literal: ?cfg.Id = null;
        var load = false;
        for (arg.inputs) |edge| {
            const id = g.reps[edge.id];
            const d = g.defs[id] orelse return false;
            if (d <= b.h or d >= b.last or g.p.code[d].a != arg.reg) return false;
            switch (g.p.code[d].op) {
                .load_int => literal = id,
                .get_index => if (b.plan.values[id].mask == q.float | q.nil) {
                    load = true;
                } else return false,
                else => return false,
            }
        }
        const z = literal orelse return false;
        if (!load) return false;
        for (b.h + 1..b.last) |k| {
            const n = g.nodes[k];
            const i = g.p.code[k];
            for (n.tail) |id| if (g.reps[id] == rep or g.reps[id] == z) return false;
            for (n.args) |join| for (join.inputs) |e| {
                if ((g.reps[e.id] == z or g.reps[e.id] == rep) and g.reps[join.id] != rep and g.reps[join.id] != z) return false;
            };
            if (g.reps[n.b] != rep and g.reps[n.c] != rep and g.reps[n.b] != z and g.reps[n.c] != z and g.reps[n.a] != rep and g.reps[n.a] != z) continue;
            if (n.out != 0 and i.a == arg.reg and i.b != arg.reg and i.c != arg.reg and i.op != .call) continue;
            const f = bc.arithFormOf(i.op) orelse return false;
            if (b.plan.values[n.out].mask != q.float or f.base == .mod) return false;
        }
        self.entries[self.count] = .{ .join = rep, .literal = z };
        self.count += 1;
        return true;
    }
};
// Re-evaluate a single integer operand on an all-present straight-line
// path. Stop at any branch that could skip a definition, including an
// unrelated fallback. No constant is inferred for loop-carried inputs.
pub fn integerAt(b: *const Bank, pc: u32, slot: u16) ?i64 {
    if (b.last - b.h > 128 or !b.scratch(slot)) return null;
    const g = b.plan.graph;
    var value: ?i64 = null;
    for (b.h + 1..pc) |k| {
        const i = g.p.code[k];
        if (i.op == .jmp and i.aux != 0) return null;
        if (bc.condBranchOf(i, k)) |br| {
            const d = b.probeSource(@intCast(k)) orelse return null;
            if (!b.present(d) or br.on_true != (br.cond == .compare)) return null;
        }
        if (i.a != slot or g.nodes[k].out == 0) continue;
        value = switch (i.op) {
            .load_int => i.aux,
            .add_rk, .sub_rk => blk: {
                const c = g.p.constants[i.c];
                if (i.b != slot or !c.isInt() or value == null) break :blk null;
                break :blk if (i.op == .add_rk) value.? +% c.asInt() else value.? -% c.asInt();
            },
            else => null,
        };
    }
    return value;
}
