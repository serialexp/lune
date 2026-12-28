//! Typed mutable virtual registers. A block owns an ordered instruction list
//! followed by one terminator. Incoming edges share the same register homes,
//! so loop carries, including swaps via temporaries, need no edge copies.
const std = @import("std");

pub const Id = u32;
pub const Kind = enum { nil, boolean, mixed, int, float, numeric, optional, string, formatted, table, argument, builtin, closure, unknown };
pub const Builtin = enum { arg, tonumber, print, io, write, math, floor, string, format, assertion, raise };
pub const Type = struct {
    kind: Kind,
    info: u32 = 0,
    literal: ?i64 = null,
    pub fn numeric(t: Type) bool {
        return t.kind == .int or t.kind == .float or t.kind == .numeric;
    }
    pub fn tagged(t: Type) bool {
        return switch (t.kind) {
            .nil, .boolean, .mixed, .int, .float, .numeric, .optional, .string, .table, .closure => true,
            else => false,
        };
    }
    pub fn join(x: Type, y: Type, g: *Graph) Type {
        if (x.kind == y.kind and x.info == y.info) return .{ .kind = x.kind, .info = x.info, .literal = if (x.literal == y.literal) x.literal else null };
        if (x.kind == .closure or y.kind == .closure) g.functions = true;
        if (x.kind == .table or y.kind == .table) g.general = true;
        if (x.kind == .table and y.kind == .table) return .{ .kind = .table, .info = 0xffffffff };
        if (x.numeric() and y.numeric()) return .{ .kind = .numeric };
        if ((x.numeric() or x.kind == .optional or x.kind == .nil) and (y.numeric() or y.kind == .optional or y.kind == .nil)) return .{ .kind = .optional };
        if (x.tagged() and y.tagged()) return .{ .kind = .mixed };
        return .{ .kind = .unknown };
    }
};
pub const Operand = union(enum) { reg: Id, int: i64, float: f64, boolean: bool, nil };
pub const Binary = enum { add, sub, mul, div, idiv, mod, pow, neg, band, bor, bxor, shl, shr, sar, eq, ne, lt, le, gt, ge };
pub fn bitwise(op: Binary) bool {
    return switch (op) {
        .band, .bor, .bxor, .shl, .shr, .sar => true,
        else => false,
    };
}
pub const Inst = union(enum) {
    copy: struct { dst: Id, src: Operand, same_tag: bool = false, kind: Kind = .unknown },
    binary: struct { dst: Id, same_tag: bool = false, x: Operand, y: Operand, op: Binary, left: Kind = .unknown, right: Kind = .unknown },
    parse: struct { dst: Id, index: u16 },
    text: []const u8,
    environment: struct { dst: Id, slots: u32, target: ?Id = null },
    get_slot: struct { dst: Id, env: Id, origin: ?Id = null, index: u32 = 0, capture: bool = false },
    put_slot: struct { src: Id, env: Id, origin: ?Id = null, index: u32 = 0, capture: bool = false },
    entry_id: struct { dst: Id, src: Id, info: []const u8, targets: u64 },
    unknown_entry,
    check_global: struct { id: Id, name: []const u8 },
    literal_string: struct { dst: Id, bytes: []const u8 },
    format: struct { dst: Id, src: Id, precision: u8 = 0, width: u8 = 0, arg: u16 },
    buffer: Id,
    floor: struct { dst: Id, src: Id },
    assertion: Id,
    error_start,
    error_end,
    argument: u16,
    print: struct { src: Id, kind: Kind },
    array: struct { dst: Id, size: u32, header: Id, fields: u32 = 0, managed: bool = false, dynamic: bool = false, flags: bool = true, bytes: bool = true },
    get_field: struct { dst: Id, table: Id, owner: Id, field: Id },
    set_field: struct { src: Id, table: Id, owner: Id, field: Id },
    nop,
    reserve: struct { table: Id, limit: Id, successor: bool = false, owner: Id },
    load: struct { dst: Id, table: Id, index: Operand, owner: Id, integer_key: bool },
    store: struct { table: Id, index: Operand, value: Operand, owner: Id, integer_key: bool = true, key: ?i64 = null, list: bool = false, boolean: bool = false },
    len: struct { dst: Id, table: Id, owner: Id },
    check_table: struct { src: Id, info: []const u8, read: bool },
    check_number: struct { src: Id, proven: bool = false, comparison: bool = false, right: bool = false },
    logical_not: struct { dst: Id, src: Id },
};
pub const Test = union(enum) { truth: Id, present: Id, compare: struct { x: Operand, y: Operand, op: Binary, left: Kind = .unknown, right: Kind = .unknown } };
pub const Term = union(enum) {
    exit,
    unreachable_block,
    jump: Id,
    branch: struct { condition: Test, yes: Id, no: Id },
    counted: struct { base: Id, advance: bool, integral: bool, body: Id, done: Id, initial: ?i64, step: ?i64, limit: ?i64 },
};
pub const Frame = struct { target: Id, name: []const u8, caller_line: u32, parent: ?*const Frame };
pub const Block = struct { dispatch: ?struct { src: Id, target: Id } = null, frame: ?*const Frame = null, typed: bool = false, live: []const u64 = &.{}, base: Id = 0, first: usize = 0, end: usize = 0, term: Term = .unreachable_block, line: u32 = 1 };
pub const Graph = struct {
    arena: std.mem.Allocator,
    options: *@import("passes.zig").Options,
    blocks: std.ArrayList(Block) = .empty,
    ops: std.ArrayList(Inst) = .empty,
    count: Id = 0,
    proof_line: u32 = 1,
    general: bool = false,
    functions: bool = false,
    fields: []Field = &.{},
    pub const Field = struct { owner: Id, name: []const u8, slot: Id };
    pub fn reserve(self: *Graph, n: usize) !Id {
        if (n > 65536 - self.blocks.items.len) return error.ProofBudget;
        const start = self.blocks.items.len;
        for (0..n) |_| try self.blocks.append(self.arena, .{});
        return @intCast(start);
    }
    pub fn regs(self: *Graph, n: usize) !Id {
        const first = self.count;
        if (n > 32768 - first) return error.ProofBudget;
        self.count += @intCast(n);
        return first;
    }
    pub fn add(self: *Graph, op: Inst) !void {
        if (self.ops.items.len >= 131072) return error.ProofBudget;
        try self.ops.append(self.arena, op);
    }
};
