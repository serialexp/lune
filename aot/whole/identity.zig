//! Closed-world value flow. Verify selector coverage, and temporarily reject
//! default textual conversion of a reference.
//! Track may-object and may-string facts through the lowered graph, including field stores.
//! Names coalesce across owners, numeric keys across indices. A dynamic key
//! aliases any slot. The fixed point is monotone; no object IDs are assigned.
const ir = @import("ir.zig");
const std = @import("std");
const Id = ir.Id;
const reference = 1;
const BitSet = u64;
const string = 2;
fn method(name: []const u8) bool {
    // Importing native function pointers would link the interpreter. The
    // source gate checks this name set against the installed module.
    for ([_][]const u8{ "len", "sub", "reverse", "upper", "lower", "rep", "char", "codepoint", "codes", "format", "encode", "decode", "find", "match", "gmatch", "gsub" }) |field| {
        if (std.mem.eql(u8, name, field)) return true;
    }
    return false;
}
const Flow = struct {
    rows: []BitSet,
    queue: []Id,
    pending: []bool,
    seen: []bool,
    len: usize = 0,
    budget: usize = 16000000,
    fn send(f: *Flow, id: Id, row: []const BitSet) !void {
        if (row.len > f.budget) return error.UnsupportedIdentityOutput;
        f.budget -= row.len;
        var changed = !f.seen[id];
        f.seen[id] = true;
        for (f.rows[id * row.len ..][0..row.len], row) |*old, b| if (b & ~old.* != 0) {
            old.* |= b;
            changed = true;
        };
        if (changed and !f.pending[id]) {
            f.pending[id] = true;
            f.queue[f.len] = id;
            f.len += 1;
        }
    }
};
pub fn check(g: *const ir.Graph) !void {
    if (!g.general) return;
    const a = g.arena;
    const n = g.blocks.items.len;
    const keys = try a.alloc(Id, g.fields.len);
    var names: std.StringHashMapUnmanaged(Id) = .empty;
    // Each lexical allocation site aliases its own loop activations, not
    // other bindings in the same environment. Unpacked cells retain origin.
    const cells = g.count + 2;
    const fields = cells + g.count;
    var width = fields;
    const indexed = g.count;
    const dynamic = indexed + 1;
    for (g.fields, 0..) |field, i| {
        const e = try names.getOrPut(a, field.name);
        if (!e.found_existing) {
            e.value_ptr.* = width;
            width += 1;
        }
        keys[i] = e.value_ptr.*;
    }
    if (n * width > 8000000) return error.UnsupportedIdentityOutput;
    var f = Flow{ .rows = try a.alloc(BitSet, n * width), .queue = try a.alloc(Id, n), .pending = try a.alloc(bool, n), .seen = try a.alloc(bool, n) };
    @memset(f.rows, 0);
    @memset(f.pending, false);
    @memset(f.seen, false);
    const row = try a.alloc(BitSet, width);
    @memset(row, 0);
    try f.send(0, row);
    while (f.len > 0) {
        f.len -= 1;
        const id = f.queue[f.len];
        f.pending[id] = false;
        @memcpy(row, f.rows[id * width ..][0..width]);
        const b = g.blocks.items[id];
        for (g.ops.items[b.first..b.end]) |op| switch (op) {
            .array => |v| row[v.dst] = reference,
            .environment => |v| {
                row[v.dst] = reference;
                if (v.target) |t| {
                    if (t >= 62) return error.UnsupportedIndirectCall;
                    row[v.dst] |= @as(BitSet, 4) << @intCast(t);
                }
            },
            .entry_id => |v| {
                // A later declaration may flow back to an earlier call.
                // Never publish a selector missing a reachable code ID.
                if ((row[v.src] >> 2) & ~v.targets != 0) return error.UnsupportedIndirectCall;
                row[v.dst] = 0;
            },
            .get_slot => |v| row[v.dst] = if (v.capture) reference else row[cells + (v.origin orelse v.env)],
            .put_slot => |v| {
                if (!v.capture) row[cells + (v.origin orelse v.env)] |= row[v.src];
            },
            .literal_string => |v| row[v.dst] = string,
            .copy => |v| row[v.dst] = if (v.src == .reg) row[v.src.reg] else 0,
            .set_field => |v| row[keys[v.field]] |= row[v.src],
            .get_field => |v| {
                if (row[v.table] & string != 0 and method(g.fields[v.field].name)) return error.UnsupportedStringMethod;
                row[v.dst] = row[keys[v.field]] | row[dynamic];
            },
            .store => |v| {
                if (v.value == .reg) row[if (v.integer_key) indexed else dynamic] |= row[v.value.reg];
            },
            .load => |v| {
                if (row[v.table] & string != 0 and v.index == .reg and row[v.index.reg] & string != 0) return error.UnsupportedStringMethod;
                var ref = row[indexed] | row[dynamic];
                if (!v.integer_key) for (row[fields..]) |bits| {
                    ref |= bits;
                };
                row[v.dst] = ref;
            },
            inline .logical_not, .binary, .parse, .len, .floor => |v| row[v.dst] = 0,
            .check_number => |v| row[v.src] = 0,
            .print => |p| if (row[p.src] & reference != 0) return error.UnsupportedIdentityOutput,
            else => {},
        };
        switch (b.term) {
            .jump => |j| try f.send(j, row),
            .branch => |br| {
                if (b.dispatch) |d| {
                    const bit = @as(BitSet, 4) << @intCast(d.target);
                    if (row[d.src] & bit != 0) try f.send(br.yes, row);
                } else try f.send(br.yes, row);
                try f.send(br.no, row);
            },
            .counted => |c| {
                try f.send(c.done, row);
                row[c.base + 3] = 0;
                try f.send(c.body, row);
            },
            else => {},
        }
    }
}
