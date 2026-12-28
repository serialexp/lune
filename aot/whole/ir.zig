//! Typed mutable virtual registers. A block owns an ordered instruction list
//! followed by one terminator. Incoming edges share the same register homes,
//! so loop carries, including swaps via temporaries, need no edge copies.
const std = @import("std");

pub const Id = u32;
pub const Kind = enum { nil, boolean, mixed, int, float, numeric, optional, string, formatted, table, argument, builtin, library, closure, unknown };
pub const Library = enum {
    ipairs,
    inext,
    next,
    pairs,
    min,
    max,
    abs,
    fmod,
    floor,

    pub fn numeric(f: Library) bool {
        return switch (f) {
            .abs, .min, .max, .floor, .fmod => true,
            else => false,
        };
    }
    pub fn observesOrder(f: Library) bool {
        return f == .next or f == .pairs;
    }

    pub fn name(f: Library) []const u8 {
        return if (f == .inext) "@ipairs_iter" else @tagName(f);
    }
    pub fn value(f: Library) Type {
        return .{ .kind = .library, .info = @backingInt(f) };
    }
};
pub const Builtin = enum { arg, tonumber, print, io, write, math, string, format, assertion, raise };
pub const Type = struct {
    kind: Kind,
    info: u32 = 0,
    literal: ?i64 = null,
    pub fn numeric(t: Type) bool {
        return t.kind == .int or t.kind == .float or t.kind == .numeric;
    }
    pub fn tagged(t: Type) bool {
        return switch (t.kind) {
            .nil, .boolean, .mixed, .int, .float, .numeric, .optional, .string, .argument, .table, .closure, .library => true,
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
pub const open = @import("../../src/bytecode.zig").all_results;
pub const Span = struct { first: Id, count: u16, fixed: Id, kind: Kind = .unknown };
pub const Invoke = struct { method: bool = false, library: ?Library = null, table_step: bool = false, inputs: [2]Kind = @splat(.unknown), dst: Id, args: Span, want: u16, target: ?Id, info: []const u8, call_name: []const u8, result: Kind = .unknown, collects: bool = true, checked: bool = true };
pub const Summary = struct {
    result: Kind = .unknown,
    arity: ?u16 = null,
    mutates: bool = false,
    output: bool = false,
    collects: bool = false,
};
pub const Body = struct {
    graph: *Graph,
    name: []const u8,
    params: u16,
    registers: u32,
    variadic: bool,
    summary: Summary = .{},
    signature: [2]Kind = @splat(.unknown),
};
pub const Inst = union(enum) {
    copy: struct { dst: Id, src: Operand, same_tag: bool = false, kind: Kind = .unknown },
    binary: struct { dst: Id, same_tag: bool = false, x: Operand, y: Operand, op: Binary, left: Kind = .unknown, right: Kind = .unknown },
    parse: struct { dst: Id, index: u16 },
    text: []const u8,
    environment: struct { dst: Id, slots: u32, target: ?Id = null },
    get_slot: struct { dst: Id, env: Id, origin: ?Id = null, index: u32 = 0, capture: bool = false },
    put_slot: struct { src: Id, env: Id, origin: ?Id = null, index: u32 = 0, capture: bool = false },
    library: struct { dst: Id, function: Library },
    check_close: Id,
    invoke: Invoke,
    give: Span,
    spread: Id,
    vararg: struct { dst: Id, index: ?Id = null, length: bool = false },
    print_tail: struct { first: Id, tab: bool, tmp: Id },
    store_tail: struct { first: Id, table: Id, index: Id, tmp: Id, start: i32 },
    global_read: struct { dst: Id, id: Id },
    global_write: struct { src: Id, id: Id },
    check_global: struct { id: Id, name: []const u8 },
    literal_string: struct { dst: Id, bytes: []const u8 },
    clear_tail,
    format: struct { dst: Id, src: Id, tail: ?Id = null, guard: bool = false, precision: u8 = 0, width: u8 = 0, arg: u16 },
    buffer: Id,
    floor: struct { dst: Id, src: Id },
    assertion: Id,
    error_start,
    error_end,
    argument: u16,
    read_arg: struct { dst: Id, index: u16 },
    print: struct { src: Id, kind: Kind },
    array: struct { ordered: bool = false, dst: Id, size: u32, header: Id, fields: u32 = 0, managed: bool = false, dynamic: bool = false, flags: bool = true, bytes: bool = true },
    get_field: struct { dst: Id, table: Id, owner: Id, field: Id },
    set_field: struct { src: Id, table: Id, owner: Id, field: Id },
    nop,
    reserve: struct { table: Id, limit: Id, successor: bool = false, owner: Id },
    load: struct { dst: Id, table: Id, index: Operand, owner: Id, integer_key: bool, non_string_key: bool = false },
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
pub const Block = struct { frame: ?*const Frame = null, typed: bool = false, live: []const u64 = &.{}, base: Id = 0, first: usize = 0, end: usize = 0, term: Term = .unreachable_block, line: u32 = 1 };
pub const Graph = struct {
    arena: std.mem.Allocator,
    options: *@import("passes.zig").Options,
    blocks: std.ArrayList(Block) = .empty,
    ops: std.ArrayList(Inst) = .empty,
    count: Id = 0,
    proof_line: u32 = 1,
    general: bool = false,
    functions: bool = false,
    libraries: u64 = 0,
    ordered: bool = false,
    initial: [@typeInfo(Library).@"enum".field_names.len]?Id = @splat(null),
    bodies: []Body = &.{},
    globals: Id = 0,
    body: Id = 0,
    max_params: u16 = 0,
    needs_span: bool = false,
    environment_home: ?Id = null,
    fields: []Field = &.{},
    pub const Field = struct { owner: Id, name: []const u8, slot: Id };
    pub fn reserve(self: *Graph, n: usize) !Id {
        const start = self.blocks.items.len;
        for (0..n) |_| try self.blocks.append(self.arena, .{});
        return @intCast(start);
    }
    pub fn regs(self: *Graph, n: usize) !Id {
        const first = self.count;
        if (n > 0x07ffffff - first) return error.FrameDisplacementOverflow;
        self.count += @intCast(n);
        return first;
    }
    pub fn add(self: *Graph, op: Inst) !void {
        try self.ops.append(self.arena, op);
    }
};
