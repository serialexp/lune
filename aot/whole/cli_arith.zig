//! Immutable result identities survive moves and reassignment. No bytes are
//! emitted until the entire straight-line program has been proved.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const number = @import("cli_number.zig");
const rt = @import("cli_print_rt.zig");
const Options = @import("passes.zig").Options;
pub const Kind = enum { dynamic, integer, float };
pub const Code = enum { add, sub, mul, div, idiv, mod, neg, floor };
pub const Operand = struct {
    fact: number.Fact = .unknown,
    kind: Kind = .dynamic,
    library: enum { none, math, floor } = .none,
    fn known(f: number.Fact) Operand {
        return .{ .fact = f, .kind = switch (f) {
            .integer => .integer,
            .float => .float,
            else => .dynamic,
        } };
    }
    fn numeric(v: Operand) bool {
        return switch (v.fact) {
            .integer, .float, .result, .nil, .boolean, .literal => true,
            else => false,
        };
    }
};
pub const Apply = struct { code: Code, left: Operand, right: Operand, line: u32 };
const Op = union(enum) { parse: struct { input: number.Fact, base: u8, line: u32 }, apply: Apply, show: Operand, tab, line };
pub const Plan = struct {
    ops: std.ArrayList(Op) = .empty,
    kinds: rt.Kinds = .{ .span = true, .integer = true },
    count: u32 = 0,
    arithmetic: bool = false,
    plain: bool = false,
    parses: bool = false,
    missing: bool = false,
    fn result(self: *Plan, kind: Kind) Operand {
        self.count += 1;
        return .{ .fact = .{ .result = self.count - 1 }, .kind = kind };
    }
    fn apply(self: *Plan, gpa: std.mem.Allocator, code: Code, left: Operand, right: Operand, line: u32) !?Operand {
        if (!left.numeric() or (code != .neg and code != .floor and !right.numeric())) return null;
        self.arithmetic = true;
        try self.ops.append(gpa, .{ .apply = .{ .code = code, .left = left, .right = right, .line = line } });
        return self.result(switch (code) {
            .neg => left.kind,
            .floor => if (left.kind == .integer) .integer else .dynamic,
            .div => .float,
            else => if (left.kind == .float or right.kind == .float) .float else if (left.kind == .integer and right.kind == .integer) .integer else .dynamic,
        });
    }
    fn prove(self: *Plan, gpa: std.mem.Allocator, p: *const bc.Proto) !bool {
        if (p.protos.len != 0 or p.upvalues.len != 0 or p.code.len < 3) return false;
        const regs = try gpa.alloc(Operand, p.num_registers);
        defer gpa.free(regs);
        @memset(regs, .{});
        try self.ops.ensureTotalCapacityPrecise(gpa, p.code.len);
        var top: ?usize = null;
        for (p.code, 0..) |ins, pc| {
            const a: usize = ins.a;
            const b = ins.b;
            const c = ins.c;
            const line = p.spans[pc].line;
            if (ins.op == .ret or ins.op == .halt) return b == 0 and top == null and pc + 1 == p.code.len and self.arithmetic;
            if (a >= regs.len or (top != null and (ins.op != .call or b != bc.all_results))) return false;
            regs[a] = switch (ins.op) {
                .get_global => blk: {
                    const name = number.bytes(p.constants[b]) orelse return false;
                    if (std.mem.eql(u8, name, "math")) break :blk .{ .library = .math };
                    if (std.mem.eql(u8, name, "print")) break :blk .{ .fact = .print };
                    if (std.mem.eql(u8, name, "arg")) break :blk .{ .fact = .arg };
                    if (std.mem.eql(u8, name, "tonumber")) break :blk .{ .fact = .number };
                    return false;
                },
                .get_field => if (b < regs.len and regs[b].library == .math and std.mem.eql(u8, number.bytes(p.constants[c]) orelse return false, "floor")) .{ .library = .floor } else return false,
                .load_const => Operand.known(number.known(p.constants[b], b)),
                .load_int => Operand.known(.{ .integer = ins.aux }),
                .load_bool => .{ .fact = .{ .boolean = b != 0 } },
                .load_nil => .{ .fact = .nil },
                .move => if (b < regs.len) regs[b] else return false,
                .neg => if (b >= regs.len) return false else switch (regs[b].fact) {
                    .integer => |v| Operand.known(.{ .integer = -%v }),
                    .float => |v| Operand.known(.{ .float = -v }),
                    else => try self.apply(gpa, .neg, regs[b], .{}, line) orelse return false,
                },
                .get_index => if (b < regs.len and c < regs.len and regs[b].fact == .arg) .{ .fact = .{ .argv = regs[c].fact.integral() orelse return false } } else return false,
                .call => blk: {
                    const end = if (b == bc.all_results) top orelse return false else a + 1 + b;
                    top = null;
                    if (end < a + 1 or end > regs.len) return false;
                    const args = regs[a + 1 .. end];
                    if (regs[a].fact == .print) {
                        if (c != 0) return false;
                        for (args, 0..) |v, i| {
                            if (!v.numeric()) return false;
                            if (v.fact == .literal and number.bytes(p.constants[v.fact.literal]).?.len >= rt.block) self.kinds.direct_span = true;
                            if (v.kind == .float or (v.kind == .dynamic and v.fact == .result)) self.kinds.floats += 1;
                            if (i != 0) try self.ops.append(gpa, .tab);
                            try self.ops.append(gpa, .{ .show = v });
                        }
                        try self.ops.append(gpa, .line);
                        break :blk .{};
                    }
                    if (c > 1 and c != bc.all_results) return false;
                    if (c == bc.all_results) top = a + 1;
                    if (regs[a].library == .floor) {
                        if (args.len != 1) return false;
                        break :blk try self.apply(gpa, .floor, args[0], .{}, line) orelse return false;
                    }
                    if (regs[a].fact != .number or args.len < 1 or args.len > 2) return false;
                    const input = args[0].fact;
                    var base: u8 = 0;
                    if (args.len == 2 and args[1].fact != .nil) {
                        const n = args[1].fact.integral() orelse return false;
                        if (n < 2 or n > 36) return false;
                        base = @intCast(n);
                    }
                    if (input != .literal and input != .argv and !(input == .nil and base == 0)) return false;
                    self.parses = true;
                    self.missing = self.missing or (base != 0 and input == .argv and input.argv != 0);
                    self.plain = self.plain or base == 0;
                    try self.ops.append(gpa, .{ .parse = .{ .input = input, .base = base, .line = line } });
                    break :blk self.result(.dynamic);
                },
                else => blk: {
                    const form = bc.arithFormOf(ins.op) orelse return false;
                    const code: Code = switch (form.base) {
                        .add => .add,
                        .sub => .sub,
                        .mul => .mul,
                        .div => .div,
                        .idiv => .idiv,
                        .mod => .mod,
                        else => return false,
                    };
                    if (b >= regs.len) return false;
                    const other = if (form.shape == .rr) (if (c < regs.len) regs[c] else return false) else Operand.known(number.known(p.constants[c], c));
                    const reverse = form.shape == .kr;
                    break :blk try self.apply(gpa, code, if (reverse) other else regs[b], if (reverse) regs[b] else other, line) orelse return false;
                },
            };
        }
        return false;
    }
};
pub fn compile(gpa: std.mem.Allocator, p: *const bc.Proto, path: []const u8, options: *Options) !?[]u8 {
    var plan = Plan{};
    defer plan.ops.deinit(gpa);
    if (!try plan.prove(gpa, p)) return null;
    var a = x.Assembler.init(gpa);
    defer a.deinit();
    try @import("cli_arith_emit.zig").program(&a, p, path, plan, options);
    try a.resolve();
    options.ops = plan.ops.items.len;
    options.bodies = 1;
    options.note(.constants);
    return try a.code.toOwnedSlice(gpa);
}
