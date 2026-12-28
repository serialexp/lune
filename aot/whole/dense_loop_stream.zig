//! Loop-local SSE state. Integer induction leaves xmm2..4 free. Consume
//! those lanes only after branch, bounds and role selection has finished.
const x = @import("../../src/x64.zig");
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const Bank = @import("dense_loop_bank.zig").Bank;
const Value = @import("../../src/value.zig").Value;

pub fn bits(v: Value) i64 {
    return @bitCast(if (v.isInt()) @as(f64, @floatFromInt(v.asInt())) else v.asFloat());
}
const regs = [_]x.Reg{ x.xmm3, x.xmm4 };
pub const Stream = struct {
    constants: [2]?i64 = .{ null, null },
    forwarded: ?u32 = null,
    history: [2]?u32 = .{ null, null },
    words: [2]x.Reg = undefined,

    // The interior no longer needs the length and presence mask. Borrow
    // them until its last iteration, then restore length before any probe.
    pub fn seed(self: *Stream, a: *x.Assembler, b: *const Bank, len: x.Reg) !void {
        const g = b.plan.graph;
        const step = b.step orelse return;
        var store: ?u32 = null;
        for (b.h + 1..b.last) |k| if (g.p.code[k].op == .set_index) {
            if (store != null or !b.plan.info[k].overwrite or g.p.code[k].b != b.index or b.typeOf(g.nodes[k].c) != q.int or !g.p.dom.dominates(@intCast(k), b.last)) return;
            store = @intCast(k);
        };
        const pc = store orelse return;
        const arr = b.array(g.nodes[pc].a);
        if (arr.len != len) return;
        var reads: [2]?u32 = .{ null, null };
        for (b.h + 1..pc) |k| {
            const d: u32 = @intCast(k);
            const offset = b.displacement(d) orelse continue;
            if (!b.present(d) or g.reps[g.nodes[k].b] != arr.role or !g.p.dom.dominates(d, pc)) continue;
            if (offset == -step) reads[0] = d;
            if (offset == -2 * step and b.absent != null) reads[1] = d;
        }
        if (reads[0] == null) return;
        self.history = reads;
        self.words = .{ len, b.absent orelse len };
        for (reads, self.words) |read, r| if (read) |d| try a.loadRegMemSib(r, arr.data, .rbx, 8, false, (b.displacement(d).? - 1) * 8);
    }
    pub fn carry(self: *const Stream, a: *x.Assembler, r: x.Reg) !void {
        if (self.history[0] == null) return;
        if (self.history[1] != null) try a.movRegReg(self.words[1], self.words[0]);
        try a.movRegReg(self.words[0], r);
    }

    pub fn cached(self: Stream, value: i64) ?x.Reg {
        for (self.constants, regs) |literal, r| if (literal == value) return r;
        return null;
    }
    pub fn select(b: *const Bank) Stream {
        var s = Stream{};
        if (b.kind != q.int) return s;
        const g = b.plan.graph;
        var store: ?u32 = null;
        var single = !b.branch;
        for (b.h + 1..b.last) |k| {
            const i = g.p.code[k];
            if (i.op == .set_index) {
                if (store != null) single = false;
                store = @intCast(k);
            }
            if (bc.arithFormOf(i.op)) |f| {
                if (f.shape == .rr or b.typeOf(g.nodes[k].out) != q.float) continue;
                const value = bits(g.p.constants[i.c]);
                if (s.cached(value) == null) for (&s.constants) |*slot| {
                    if (slot.* != null) continue;
                    slot.* = value;
                    break;
                };
            }
        }
        // One unconditional overwrite at i, no other stores. A proven
        // load at i-step before that overwrite sees exactly the preceding
        // stored payload. Seed only after the nonempty interval guard.
        const pc = store orelse return s;
        const step = b.step orelse return s;
        const n = g.nodes[pc];
        if (!single or !b.plan.info[pc].overwrite or g.p.code[pc].b != b.index or b.typeOf(n.c) != q.float) return s;
        for (b.h + 1..pc) |k| {
            const d: u32 = @intCast(k);
            const delta = b.displacement(d) orelse continue;
            if (@as(i64, delta) != -%step or !b.present(d) or g.reps[g.nodes[d].b] != g.reps[n.a]) continue;
            s.forwarded = d;
            break;
        }
        return s;
    }
    pub fn enter(self: Stream, a: *x.Assembler, b: *const Bank) !void {
        for (self.constants, regs) |literal, r| if (literal) |value| {
            try a.movRegImm64(.rax, value);
            try a.movqXmmReg(r, .rax);
        };
        if (self.forwarded) |d| {
            const arr = b.array(b.plan.graph.nodes[d].b);
            try a.movsdRegMemSib(x.xmm2, arr.data, .rbx, (b.displacement(d).? - 1) * 8);
        }
    }
};
