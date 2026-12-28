//! Closed straight-line provenance. A result names a conversion, not a
//! register: reassigning the original local cannot invalidate aliases.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const value = @import("../../src/value.zig");
const String = @import("../../src/string.zig").String;
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const Options = @import("passes.zig").Options;
const emit = @import("cli_number_emit.zig");
pub const Fact = union(enum) {
    unknown,
    print,
    number,
    arg,
    argv: i64,
    literal: u32,
    integer: i64,
    float: f64,
    result: u32,
    nil,
    boolean: bool,
    pub fn integral(f: Fact) ?i64 {
        return switch (f) {
            .integer => f.integer,
            .float => value.floatAsExactInt(f.float),
            else => null,
        };
    }
};
pub fn bytes(v: value.Value) ?[]const u8 {
    if (!v.isHeap() or v.heapType() != .string) return null;
    return String.fromHeader(v.asHeap()).bytes();
}
pub fn known(v: value.Value, b: u32) Fact {
    if (v.isInt()) return .{ .integer = v.asInt() };
    if (v.isFloat()) return .{ .float = v.asFloat() };
    if (v.isNil()) return .nil;
    if (v.isBool()) return .{ .boolean = v.asBool() };
    return if (bytes(v) != null) .{ .literal = b } else .unknown;
}
pub const Op = union(enum) {
    parse: struct { input: Fact, base: u8, line: u32 },
    show: Fact,
    tab,
    line,
};
pub const Plan = struct {
    ops: std.ArrayList(Op) = .empty,
    kinds: rt.Kinds = .{ .span = true, .integer = true },
    count: u32 = 0,
    plain: bool = false,
    missing: bool = false,
    fn prove(self: *Plan, gpa: std.mem.Allocator, p: *const bc.Proto) !bool {
        if (p.protos.len != 0 or p.upvalues.len != 0 or p.code.len < 3) return false;
        const regs = try gpa.alloc(Fact, p.num_registers);
        defer gpa.free(regs);
        @memset(regs, .unknown);
        try self.ops.ensureTotalCapacityPrecise(gpa, p.code.len);
        var top: ?usize = null;
        for (p.code, 0..) |ins, pc| {
            const a: usize = ins.a;
            const b = ins.b;
            const c = ins.c;
            if (ins.op == .ret or ins.op == .halt) return b == 0 and top == null and pc + 1 == p.code.len and self.count != 0;
            if (a >= regs.len or (top != null and (ins.op != .call or b != bc.all_results))) return false;
            regs[a] = switch (ins.op) {
                .get_global => blk: {
                    const name = bytes(p.constants[b]) orelse return false;
                    if (std.mem.eql(u8, name, "print")) break :blk .print;
                    if (std.mem.eql(u8, name, "tonumber")) break :blk .number;
                    if (std.mem.eql(u8, name, "arg")) break :blk .arg;
                    return false;
                },
                .load_const => known(p.constants[b], b),
                .load_int => .{ .integer = ins.aux },
                .load_bool => .{ .boolean = b != 0 },
                .load_nil => .nil,
                .move => if (b < regs.len) regs[b] else return false,
                .neg => if (b >= regs.len) return false else switch (regs[b]) {
                    .integer => |n| .{ .integer = -%n },
                    .float => |n| .{ .float = -n },
                    else => return false,
                },
                .get_index => if (b < regs.len and c < regs.len and regs[b] == .arg) .{ .argv = regs[c].integral() orelse return false } else return false,
                .call => blk: {
                    const end = if (b == bc.all_results) top orelse return false else a + 1 + b;
                    top = null;
                    if (end < a + 1 or end > regs.len) return false;
                    const args = regs[a + 1 .. end];
                    if (regs[a] == .print) {
                        if (c != 0) return false;
                        for (args, 0..) |f, i| {
                            switch (f) {
                                .result, .integer, .nil, .boolean => {},
                                .literal => |k| self.kinds.direct_span = self.kinds.direct_span or bytes(p.constants[k]).?.len >= rt.block,
                                .float => self.kinds.floats += 1,
                                else => return false,
                            }
                            if (i != 0) try self.ops.append(gpa, .tab);
                            try self.ops.append(gpa, .{ .show = f });
                        }
                        try self.ops.append(gpa, .line);
                        break :blk .unknown;
                    }
                    if (regs[a] != .number or args.len < 1 or args.len > 2 or (c > 1 and c != bc.all_results)) return false;
                    const input = args[0];
                    var base: u8 = 0;
                    if (args.len == 2 and args[1] != .nil) {
                        const n = args[1].integral() orelse return false;
                        if (n < 2 or n > 36) return false;
                        base = @intCast(n);
                    }
                    if (input != .literal and input != .argv and !(input == .nil and base == 0)) return false;
                    if (c == bc.all_results) top = a + 1;
                    self.missing = self.missing or (base != 0 and input == .argv and input.argv != 0);
                    self.plain = self.plain or base == 0;
                    if (base == 0) self.kinds.floats += 1;
                    try self.ops.append(gpa, .{ .parse = .{ .input = input, .base = base, .line = p.spans[pc].line } });
                    self.count += 1;
                    break :blk if (c == 0) .unknown else .{ .result = self.count - 1 };
                },
                else => return false,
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
    try emit.program(&a, p, path, plan, options);
    try a.resolve();
    options.ops = plan.ops.items.len;
    options.bodies = 1;
    options.note(.constants);
    return try a.code.toOwnedSlice(gpa);
}
