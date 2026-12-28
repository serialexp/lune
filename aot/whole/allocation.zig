//! Stable homes across all CFG edges. Weight by lexical loop nesting;
//! dedicate the callee-saved payload registers to the highest use counts.
const ir = @import("ir.zig");
const Reg = @import("../../src/x64.zig").Reg;
const saved = [_]Reg{ .rbx, .r12, .r13, .r14, .r15 };
pub const Homes = struct {
    physical: []?Reg,
    weights: []u32,
    fn use(h: Homes, id: ir.Id, w: u32) void {
        h.weights[id] +|= w;
    }
    fn operand(h: Homes, x: ir.Operand, w: u32) void {
        if (x == .reg) h.use(x.reg, w);
    }
    pub fn init(g: *const ir.Graph) !Homes {
        const h = Homes{ .physical = try g.arena.alloc(?Reg, g.count), .weights = try g.arena.alloc(u32, g.count) };
        @memset(h.physical, null);
        @memset(h.weights, 0);
        if (!g.options.enabled(.allocation)) return h;
        var w: u32 = 1;
        for (g.blocks.items) |b| {
            for (g.ops.items[b.first..b.end]) |op| switch (op) {
                .copy => |v| {
                    h.use(v.dst, w);
                    h.operand(v.src, w);
                },
                .binary => |v| {
                    h.use(v.dst, w);
                    h.operand(v.x, w);
                    h.operand(v.y, w);
                },
                .load => |v| {
                    h.use(v.table, w);
                    h.operand(v.index, w);
                },
                .store => |v| {
                    h.use(v.table, w);
                    h.operand(v.index, w);
                    h.operand(v.value, w);
                },
                else => {},
            };
            if (b.term == .counted) {
                const t = b.term.counted;
                w = if (t.advance) @max(1, w / 8) else @min(w * 8, 1 << 20);
                for (0..4) |i| h.use(t.base + @as(u32, @intCast(i)), w);
            }
        }
        for (saved) |r| {
            var best: ?usize = null;
            for (h.weights, 0..) |cost, i| if (cost > 0 and (best == null or cost > h.weights[best.?])) {
                best = i;
            };
            const k = best orelse break;
            g.options.note(.allocation);
            h.physical[k] = r;
            h.weights[k] = 0;
        }
        return h;
    }
};
