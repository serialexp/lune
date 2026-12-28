//! A table's owner is its allocation site, propagated through inlined calls.
//! Prove a dense initial fill before length is observable. Later stores must
//! either have the same upper bound, use an existing key, or be a modular
//! index into that fill. Only the latter needs room for a fractional limit's
//! successor. Unknown growth is not an executable failure mode.
const ir = @import("ir.zig");
const Id = ir.Id;
const unsupported = error.UnprovedTableExtent;
pub const Shape = struct {
    reserve: ?usize = null,
    limit: ?Id = null,
    fixed: ?i64 = null,
    dense: bool = false,
    observed: bool = false,
    only_positive: bool = true,
};
const Source = union(enum) { unknown, copy: Id, mod: Id, wrapped: Id, length: Id };
fn source(op: ir.Operand, f: []const Source) Source {
    if (op != .reg) return .unknown;
    return switch (f[op.reg]) {
        .unknown => .{ .copy = op.reg },
        else => f[op.reg],
    };
}
fn record(op: ir.Inst, f: []Source) void {
    switch (op) {
        .copy => |c| {
            const v = source(c.src, f);
            f[c.dst] = v;
        },
        .binary => |b| {
            const l = source(b.x, f);
            const r = source(b.y, f);
            f[b.dst] = if (b.op == .mod and r == .copy) .{ .mod = r.copy } else if (b.op == .add and l == .mod and b.y == .int and b.y.int == 1) .{ .wrapped = l.mod } else .unknown;
        },
        .len => |l| f[l.dst] = .{ .length = l.owner },
        .load => |l| f[l.dst] = .unknown,
        .parse => |p| f[p.dst] = .unknown,
        .get_field => |v| f[v.dst] = .unknown,
        inline .read_arg, .literal_string => |p| f[p.dst] = .unknown,
        else => {},
    }
}
fn byteValue(g: *ir.Graph, i: usize, value: ir.Operand, loops: []const ?Id) bool {
    if (i == 0 or value != .reg) return false;
    const prev = g.blocks.items[i - 1];
    if (prev.term != .jump or prev.term.jump != i or prev.end != prev.first + 1) return false;
    const op = g.ops.items[prev.first];
    if (op != .binary) return false;
    const b = op.binary;
    if (b.dst != value.reg or b.op != .mod or b.x != .reg or b.y != .int or b.y.int <= 0 or b.y.int > 255) return false;
    const header = loops[b.x.reg] orelse return false;
    return g.blocks.items[header].term.counted.integral;
}
pub fn plan(g: *ir.Graph) !void {
    const previous = g.options.changed;
    if (!g.general) {
        planPacked(g) catch |err| switch (err) {
            error.UnprovedTableExtent, error.UnprovedBorder, error.UnsupportedFieldLayout => g.general = true,
            else => return err,
        };
    }
    if (!g.general) return;
    g.options.changed = previous;
    // A dynamic alias may point at any allocation site. Keep the full graph
    // coherent and discard speculative reservations before native selection.
    for (g.ops.items) |*op| switch (op.*) {
        .array => |*arr| {
            arr.managed = true;
            arr.flags = false;
            arr.bytes = false;
            arr.dynamic = false;
        },
        .reserve => op.* = .nop,
        else => {},
    };
}
fn planPacked(g: *ir.Graph) !void {
    const loops = try g.arena.alloc(?Id, g.count);
    @memset(loops, null);
    const facts = try g.arena.alloc(Source, g.count);
    @memset(facts, .unknown);
    const shapes = try g.arena.alloc(Shape, g.blocks.items.len);
    @memset(shapes, .{});
    for (g.ops.items) |op| if (op == .len) {
        shapes[op.len.owner].observed = true;
    };
    // Establish fills before checking updates. Inlined callees are stored
    // after the caller's blocks and can initialize an array it later uses.
    for (g.blocks.items, 0..) |block, i| {
        if (block.term == .counted) {
            const t = block.term.counted;
            loops[t.base + 3] = if (t.advance) null else @intCast(i);
        }
        for (g.ops.items[block.first..block.end]) |op| {
            record(op, facts);
            if (op == .load) {
                const l = op.load;
                const header = if (l.index == .reg) loops[l.index.reg] else null;
                if (header == null or !l.integer_key or (g.blocks.items[header.?].term.counted.initial orelse 0) < 1) shapes[l.owner].only_positive = false;
            }
            if (op != .store) continue;
            const s = op.store;
            const shape = &shapes[s.owner];
            const arr = &g.ops.items[g.blocks.items[s.owner].first].array;
            if (!s.boolean) arr.flags = false;
            // The value must be the immediately dominating remainder of an
            // integer induction. Any other writer keeps the wide layout.
            if (s.boolean or !byteValue(g, i, s.value, loops)) arr.bytes = false;
            if (s.list) {
                if (s.index.int != arr.size + 1) return unsupported;
                arr.size += 1;
                shape.fixed = arr.size;
                shape.dense = true;
                continue;
            }
            if (s.index != .reg or arr.dynamic or arr.size != 0) continue;
            const header = loops[s.index.reg] orelse continue;
            const prep = &g.blocks.items[header];
            const t = prep.term.counted;
            if (prep.first != prep.end or header >= i or t.done <= i or s.table >= t.base) continue;
            if (t.step != 1 or (t.initial orelse 0) < 1) continue;
            var straight = true;
            for (g.blocks.items[t.body..i], t.body..) |b, j| if (b.term != .jump or b.term.jump != j + 1) {
                straight = false;
                break;
            };
            if (!straight) continue;
            shape.dense = t.initial == 1;
            if (!shape.dense) arr.bytes = false;
            shape.fixed = t.limit;
            const limit = facts[t.base + 1];
            if (limit == .copy) shape.limit = limit.copy;
            arr.dynamic = true;
            prep.first = g.ops.items.len;
            shape.reserve = prep.first;
            try g.add(.{ .reserve = .{ .table = s.table, .owner = s.owner, .limit = t.base + 1 } });
            prep.end = g.ops.items.len;
        }
    }
    for (g.ops.items) |*op| if (op.* == .array) {
        const arr = &op.array;
        if ((arr.fields != 0 and arr.dynamic) or arr.size + arr.fields > 251) return error.UnsupportedFieldLayout;
        if (!arr.dynamic and arr.size <= 251 and (arr.size != 0 or arr.fields != 0 or g.options.stress_gc)) {
            arr.managed = true;
            arr.flags = false;
            arr.bytes = false;
            continue;
        }
        if (!arr.dynamic and arr.size == 0) {
            arr.flags = false;
            arr.bytes = false;
            continue;
        }
        if (!g.options.enabled(.flags)) arr.flags = false;
        if (!g.options.enabled(.narrow)) arr.bytes = false;
        if (arr.flags) g.options.note(.flags);
        if (arr.bytes) g.options.note(.narrow);
    };
    const proved = try @import("ranges.zig").stores(g, shapes);
    @memset(facts, .unknown);
    @memset(loops, null);
    for (g.blocks.items, 0..) |block, i| {
        if (block.term == .counted) {
            const t = block.term.counted;
            loops[t.base + 3] = if (t.advance) null else @intCast(i);
        }
        for (g.ops.items[block.first..block.end]) |op| {
            record(op, facts);
            if (op != .store or op.store.list) continue;
            const s = op.store;
            g.proof_line = block.line;
            const shape = shapes[s.owner];
            if (proved[i]) continue;
            if (!shape.dense and shape.observed) return error.UnprovedBorder;
            if (s.key) |key| if (key >= 1 and key <= (shape.fixed orelse 0)) continue;
            if (s.index != .reg) return unsupported;
            const idx = s.index.reg;
            if (loops[idx]) |header| {
                const b = g.blocks.items[header];
                const t = b.term.counted;
                if (b.first == shape.reserve and b.end > b.first) continue;
                if (t.done <= i) return unsupported;
                const limit = facts[t.base + 1];
                if (limit == .length and limit.length == s.owner) continue;
                if (limit == .copy and shape.limit == limit.copy) continue;
                if (t.limit != null and t.limit.? <= (shape.fixed orelse 0)) continue;
            }
            if (facts[idx] == .wrapped and shape.limit == facts[idx].wrapped and shape.reserve != null and shape.only_positive) {
                g.ops.items[shape.reserve.?].reserve.successor = true;
                continue;
            }
            return unsupported;
        }
    }
}
