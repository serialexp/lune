//! Scalar effects for a counted loop with one modular affine carry. No
//! instruction selection: compose the proved transform by repeated squaring.
const std = @import("std");
const ast = @import("../src/ast.zig");
const eval = @import("source_eval.zig");

const Transform = struct {
    scale: u64 = 1,
    bias: u64 = 0,

    // Reduced operands and modulus fit u32, including after composition.
    fn apply(self: Transform, x: u64, modulus: u32) u64 {
        return (self.scale * x + self.bias) % modulus;
    }
};

pub const Loop = struct {
    initial: u32,
    transform: Transform,
    modulus: u32,
    steps: usize,

    pub fn run(self: Loop, trips: u32) u32 {
        var remaining = trips;
        var x: u64 = self.initial;
        var power = self.transform;
        while (remaining != 0) : (remaining >>= 1) {
            if (remaining & 1 != 0) x = power.apply(x, self.modulus);
            const squared = Transform{
                .scale = power.scale * power.scale % self.modulus,
                .bias = power.apply(power.bias, self.modulus),
            };
            power = squared;
        }
        return @intCast(x);
    }
};

const Val = eval.Value(Effects.Symbol);
const Effects = struct {
    pub const Symbol = union(enum) { counter, linear: Transform, reduced: Transform };

    // The modulus may only become known at the last assignment. Intersect
    // the safe input domains of ALL intermediates, even discarded results.
    max_input: u64 = eval.int_bound - 1,
    modulus: ?u32 = null,

    pub fn read(_: *Effects, table: *eval.Table, i: usize) !Val {
        return .{ .integer = table.items()[i] };
    }
    pub fn write(_: *Effects, _: *eval.Table, _: usize, _: Val) !void {
        return error.MutableTable;
    }
    pub fn assign(_: *Effects, _: *eval.Cell(Symbol), _: Val) !void {}
    pub fn exactUnsigned(_: *Effects, _: Val) bool {
        return false;
    }

    fn linear(v: Val) !Transform {
        if (v == .integer and v.integer >= 0) return .{ .scale = 0, .bias = @intCast(v.integer) };
        if (v == .symbol and v.symbol == .linear) return v.symbol.linear;
        return error.NotAffine;
    }

    pub fn binary(self: *Effects, op: ast.BinaryOp, a: Val, b: Val) !Val {
        const lhs = try linear(a);
        const rhs = try linear(b);
        if (op == .mod) {
            if (b != .integer or b.integer <= 0 or b.integer > 0xffffffff) return error.InvalidModulus;
            const m: u32 = @intCast(b.integer);
            if (self.modulus) |old| if (m != old) return error.InvalidModulus;
            self.modulus = m;
            return .{ .symbol = .{ .reduced = .{ .scale = lhs.scale % m, .bias = lhs.bias % m } } };
        }
        const scale: u128, const bias: u128 = switch (op) {
            .add => .{ lhs.scale + rhs.scale, lhs.bias + rhs.bias },
            .mul => if (lhs.scale == 0 or rhs.scale == 0) .{
                @as(u128, lhs.scale) * rhs.bias + @as(u128, rhs.scale) * lhs.bias,
                @as(u128, lhs.bias) * rhs.bias,
            } else return error.NotAffine,
            else => return error.NotAffine,
        };
        if (scale >= eval.int_bound or bias >= eval.int_bound) return error.UnsafeIntermediate;
        if (scale != 0) self.max_input = @min(self.max_input, @as(u64, @intCast((eval.int_bound - 1 - bias) / scale)));
        return .{ .symbol = .{ .linear = .{ .scale = @intCast(scale), .bias = @intCast(bias) } } };
    }
};

pub fn derive(gpa: std.mem.Allocator, source: [:0]const u8) !Loop {
    var tree = try eval.parse(gpa, source);
    defer tree.deinit();
    var vm = try eval.Evaluator(Effects).init(gpa);
    defer vm.deinit();
    const loop = try vm.prepareLoop(tree.root, .ascending);
    const initial = loop.carry.value.integer;
    loop.carry.value = .{ .symbol = .{ .linear = .{} } };
    var fx = Effects{};
    vm.effects = &fx;
    try vm.loopBody(loop.name, .{ .symbol = .counter }, loop.body);
    const result = loop.carry.value;
    if (result != .symbol or result.symbol != .reduced) return error.UnreducedCarry;
    const m = fx.modulus.?;
    if (initial >= m) return error.InvalidCarry;
    if (m - 1 > fx.max_input) return error.UnsafeIntermediate;
    return .{ .initial = @intCast(initial), .transform = result.symbol.reduced, .modulus = m, .steps = vm.steps };
}

const t = std.testing;
test "unchanged nested loops fold constant reads and inner induction variables" {
    const loop = try derive(t.allocator, @embedFile("../bench/loop_nest_seq.lua"));
    try t.expectEqual(1, loop.transform.scale);
    try t.expectEqual(1506, loop.transform.bias);
    try t.expectEqual(1000003, loop.modulus);
    try t.expectEqual(359730, loop.run(60000));
    try t.expectEqual((@as(u64, 0xffffffff) * 1506) % 1000003, loop.run(0xffffffff));
}

const prefix = "local x=2 for i=1,tonumber(arg[1]) do ";
const suffix = " end print(x)";
test "affine composition agrees with iteration including zero trips and large moduli" {
    const loop = try derive(t.allocator, prefix ++ "x=(31*x+7)%4294967295" ++ suffix);
    var x: u64 = 2;
    for (0..1025) |n| {
        try t.expectEqual(x, loop.run(@intCast(n)));
        x = (31 * x + 7) % 4294967295;
    }
}

test "affine proof rejects changing inputs, hidden writes and unsafe intermediate domains" {
    try t.expectError(error.NotAffine, derive(t.allocator, prefix ++ "x=(x+i)%9" ++ suffix));
    try t.expectError(error.NotAffine, derive(t.allocator, prefix ++ "x=(x*x)%9" ++ suffix));
    try t.expectError(error.MutableTable, derive(t.allocator, "local a={1} local b=a " ++ prefix ++ "b[1]=1 x=(x+a[1])%9" ++ suffix));
    try t.expectError(error.InvalidCarry, derive(t.allocator, prefix ++ "x=x%2" ++ suffix));
    try t.expectError(error.InvalidModulus, derive(t.allocator, prefix ++ "x=x%0" ++ suffix));
    try t.expectError(error.UnreducedCarry, derive(t.allocator, prefix ++ "x=x+1" ++ suffix));
    try t.expectError(error.UnsafeIntermediate, derive(t.allocator, prefix ++ "local y=x*4503599627370496 x=x%3" ++ suffix));
    _ = try derive(t.allocator, prefix ++ "x=(x*4503599627370495+1)%3" ++ suffix);
}
