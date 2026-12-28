//! Backedge location selection. General leaf loops keep their hidden index
//! in rbx and cache numeric homes in xmm8..15. No helper on these paths uses
//! the high bank. Tags and observable register homes are written through.
const x = @import("../../src/x64.zig");
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const A = x.Assembler;
pub const Cache = struct {
    header: ?u32 = null,
    index: i32 = 0,
    homes: [8]i32 = @splat(0),
    count: usize = 0,
    pointer: ?u32 = null,
    fn add(self: *Cache, slot: i32) void {
        if (self.count == self.homes.len or slot == self.index or self.lookup(slot) != null) return;
        self.homes[self.count] = slot;
        self.count += 1;
    }
    pub fn lookup(self: *const Cache, slot: i32) ?x.Reg {
        for (self.homes[0..self.count], 8..) |s, k| if (s == slot) return @fromBackingInt(@intCast(k));
        return null;
    }
    pub fn select(plan: *q.Plan, h: u32) Cache {
        const g = plan.graph;
        const p = g.p;
        const i = p.code[h];
        const head = g.nodes[h];
        if (plan.values[head.out].mask != q.int) return .{};
        const last = h + 1 + @as(u32, @intCast(i.aux));
        if (!p.dom.reachable(last)) return .{};
        var cache = Cache{ .header = h, .index = plan.reg(i.a + 3) };
        // A carried scalar outranks a one-use temporary.
        for (g.nodes[h + 1].args) |arg| {
            if (arg.reg >= i.a or arg.inputs.len != 2 or arg.inputs[1].id == arg.id) continue;
            if (plan.values[arg.id].subset(q.number)) cache.add(plan.reg(arg.reg));
        }
        var writes: usize = 0;
        for (h + 1..last) |k| {
            const ins = p.code[k];
            const n = g.nodes[k];
            if (ins.op == .call or ins.op == .for_prep or ins.op == .new_table or ins.op == .ret or ins.op == .jmp or bc.condBranchOf(ins, k) != null) return .{};
            if (ins.op == .set_index) {
                writes += 1;
                if (plan.info[k].exact) cache.pointer = @intCast(k);
            }
            if (n.out != 0 and ins.a == i.a + 3) return .{};
            if (n.out != 0 and plan.values[n.out].subset(q.number | q.nil)) cache.add(plan.reg(ins.a));
        }
        if (writes != 1) cache.pointer = null;
        return cache;
    }
    pub fn enter(self: Cache, a: *A, base: i32) !void {
        if (self.header == null) return;
        try a.movRegMem(.rbx, .rbp, base);
        for (self.homes[0..self.count], 8..) |slot, k| try a.movsdRegMem(@fromBackingInt(@intCast(k)), .rbp, slot);
    }
    pub fn load(self: Cache, a: *A, dst: x.Reg, slot: i32) !void {
        if (self.header != null and self.index == slot) return a.movRegReg(dst, .rbx);
        if (self.lookup(slot)) |r| return a.movqRegXmm(dst, r);
        try a.movRegMem(dst, .rbp, slot);
    }
    pub fn update(self: Cache, a: *A, slot: i32) !void {
        if (self.lookup(slot)) |r| try a.movqXmmReg(r, .rax);
    }
};
