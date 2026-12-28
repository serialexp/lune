//! Stable homes across all CFG edges. Weight by lexical loop nesting;
//! dedicate the callee-saved payload registers to the highest use counts.
const ir = @import("ir.zig");
const Reg = @import("../../src/x64.zig").Reg;
const saved = [_]Reg{ .rbx, .r12, .r13, .r14 };
pub const Homes = struct {
    physical: []?Reg,
    weights: []u32,
    xmm: []?Reg,
    live: [11]ir.Id = undefined,
    count: usize = 0,
    fn use(h: Homes, id: ir.Id, w: u32) void {
        h.weights[id] +|= w;
    }
    fn operand(h: Homes, x: ir.Operand, w: u32) void {
        if (x == .reg) h.use(x.reg, w);
    }
    pub fn init(g: *const ir.Graph) !Homes {
        var h = Homes{ .xmm = try g.arena.alloc(?Reg, g.count), .physical = try g.arena.alloc(?Reg, g.count), .weights = try g.arena.alloc(u32, g.count) };
        @memset(h.physical, null);
        @memset(h.xmm, null);
        @memset(h.weights, 0);
        if (!g.options.enabled(.allocation)) return h;
        if (g.bodies.len != 0) {
            @import("registers.zig").allocate(g, h.physical);
            return h;
        }
        const fp = try g.arena.alloc(u32, g.count);
        @memset(fp, 0);
        // Count backedge intervals by differences. This only prices uses;
        // the CFG meet, not lexical order, establishes type correctness.
        const changes = try g.arena.alloc(i32, g.blocks.items.len + 1);
        @memset(changes, 0);
        for (g.blocks.items, 0..) |b, i| {
            const head: usize = switch (b.term) {
                .jump => |j| j,
                .branch => |br| @min(br.yes, br.no),
                .counted => |c| c.body,
                else => i,
            };
            if (head < i and g.blocks.items[head].base == b.base) {
                changes[head] += 1;
                changes[i + 1] -= 1;
            }
        }
        var depth: i32 = 0;
        for (g.blocks.items, 0..) |b, i| {
            depth += changes[i];
            const w: u32 = @as(u32, 1) << @intCast(@min(20, depth * 3));
            for (g.ops.items[b.first..b.end]) |op| switch (op) {
                .copy => |v| {
                    h.use(v.dst, w);
                    h.operand(v.src, w);
                    if (b.typed and v.kind == .float) fp[v.dst] +|= w;
                },
                .binary => |v| {
                    h.use(v.dst, w);
                    h.operand(v.x, w);
                    h.operand(v.y, w);
                    if (b.typed and (v.left == .float or v.right == .float or v.op == .div)) fp[v.dst] +|= w;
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
                for (0..4) |j| h.use(t.base + @as(u32, @intCast(j)), w);
            }
        }
        // The counted emitter updates GPR homes in place. Never assign its
        // private slots to SIMD, even if the frame reuses them elsewhere.
        for (g.blocks.items) |b| if (b.term == .counted) {
            @memset(fp[b.term.counted.base..][0..4], 0);
        };
        while (h.count < h.live.len) {
            var best: ?usize = null;
            for (fp, 0..) |cost, i| if (cost > 0 and (best == null or cost > fp[best.?])) {
                best = i;
            };
            const k = best orelse break;
            h.xmm[k] = @fromBackingInt(@intCast(5 + h.count));
            h.live[h.count] = @intCast(k);
            h.count += 1;
            h.weights[k] = 0;
            fp[k] = 0;
            g.options.note(.allocation);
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
