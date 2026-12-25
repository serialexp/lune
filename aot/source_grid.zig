//! Extract one named local callable, not the effects of its enclosing script.
//! Symbolically execute its straight-line iteration in assignment order.
const std = @import("std");
const ast = @import("../src/ast.zig");
const eval = @import("source_eval.zig");
const grid = @import("grid.zig");
const native = @import("grid_native.zig");
const eql = std.mem.eql;

const Affine = struct { stride: u32, intercept: u32 };
const Value = union(enum) {
    constant: f64,
    index,
    advanced,
    affine: Affine,
    amplitude,
    flipped,
    quotient: Affine,
    sum,
    accumulated: Affine,
    scaled: f64,
};

fn coefficient(n: f64) !u32 {
    if (!(n >= 1 and n <= 2147483647 and @trunc(n) == n)) return error.InvalidCoefficient;
    return @intFromFloat(n);
}

fn combine(op: ast.BinaryOp, lhs: Value, rhs: Value) !Value {
    if (op == .div and lhs == .amplitude and rhs == .affine) return .{ .quotient = rhs.affine };
    if (op != .add and op != .mul) return error.UnsupportedOperation;
    const a = if (lhs == .constant or lhs == .quotient) rhs else lhs;
    const b = if (lhs == .constant or lhs == .quotient) lhs else rhs;
    if (op == .add and a == .sum and b == .quotient) return .{ .accumulated = b.quotient };
    if (b != .constant) return error.UnsupportedOperation;
    const n = b.constant;
    if (op == .mul) switch (a) {
        .amplitude => if (n == -1) return .flipped,
        .sum => return .{ .scaled = n },
        .index => return .{ .affine = .{ .stride = try coefficient(n), .intercept = 0 } },
        else => {},
    } else switch (a) {
        .index => if (n == 1) return .advanced,
        .affine => |f| if (f.intercept == 0) return .{ .affine = .{ .stride = f.stride, .intercept = try coefficient(n) } },
        else => {},
    }
    return error.UnsupportedOperation;
}

const State = struct {
    names: [3][]const u8 = undefined,
    values: [3]Value = undefined,
    len: usize = 0,

    fn slot(self: *const State, node: *const ast.Expr) !usize {
        if (node.data != .name) return error.ExpectedLocal;
        for (self.names[0..self.len], 0..) |name, i| if (eql(u8, name, node.data.name)) return i;
        return error.UnknownLocal;
    }

    fn expr(self: *const State, node: *const ast.Expr) anyerror!Value {
        return switch (node.data) {
            .int => |i| if (i >= -2147483647 and i <= 2147483647) .{ .constant = @floatFromInt(i) } else error.InvalidCoefficient,
            .float => |n| .{ .constant = n },
            .name => self.values[try self.slot(node)],
            .paren => |inner| self.expr(inner),
            .unary => |u| blk: {
                if (u.op != .neg) return error.UnsupportedOperation;
                const v = try self.expr(u.operand);
                if (v == .amplitude) break :blk .flipped;
                if (v != .constant) return error.UnsupportedOperation;
                break :blk .{ .constant = -v.constant };
            },
            .binary => |b| combine(b.op, try self.expr(b.lhs), try self.expr(b.rhs)),
            else => error.UnsupportedEffect,
        };
    }
};

fn analyze(body: *const ast.FunctionBody) !grid.Fold {
    if (body.is_async or body.is_vararg or body.params.len != 1 or body.body.len < 3) return error.InvalidCallable;
    const param = body.params[0].name;
    const code = body.body;
    var state = State{};
    for (code[0 .. code.len - 2]) |stmt| {
        if (stmt.data != .local) return error.UnsupportedEffect;
        const decl = stmt.data.local;
        if (decl.names.len != decl.values.len or decl.names.len > 3 - state.len) return error.InvalidLocals;
        for (decl.names, decl.values) |binding, init| {
            if (binding.attrib != .none or eql(u8, binding.name, param) or eql(u8, binding.name, "_ENV")) return error.InvalidLocals;
            for (state.names[0..state.len]) |name| if (eql(u8, name, binding.name)) return error.InvalidLocals;
            if (init.data != .int and init.data != .float) return error.InvalidLocals;
            state.names[state.len] = binding.name;
            state.values[state.len] = try state.expr(init);
            state.len += 1;
        }
    }
    if (state.len != 3 or code[code.len - 2].data != .while_ or code[code.len - 1].data != .return_) return error.InvalidCallable;
    const loop = code[code.len - 2].data.while_;
    if (loop.cond.data != .binary) return error.InvalidBound;
    const cond = loop.cond.data.binary;
    if (cond.op != .lt or cond.rhs.data != .name or !eql(u8, cond.rhs.data.name, param)) return error.InvalidBound;
    const counter = try state.slot(cond.lhs);
    if (state.values[counter].constant != 0) return error.InvalidBound;
    state.values[counter] = .index;
    var carry: ?usize = null;
    var amplitude: ?usize = null;
    var numerator: f64 = undefined;
    for (&state.values, 0..) |*v, i| {
        if (i == counter) continue;
        if (v.constant == 0) {
            carry = i;
            v.* = .sum;
        } else {
            numerator = v.constant;
            amplitude = i;
            v.* = .amplitude;
        }
    }
    const sum = carry orelse return error.InvalidLocals;
    const sign = amplitude orelse return error.InvalidLocals;
    const result = code[code.len - 1].data.return_;
    if (result.len != 1) return error.InvalidOutput;
    const final = try state.expr(result[0]);
    const scale: f64 = switch (final) {
        .sum => 1,
        .scaled => |n| n,
        else => return error.InvalidOutput,
    };
    var written: [3]bool = @splat(false);
    for (loop.body) |stmt| {
        if (stmt.data != .assign) return error.UnsupportedEffect;
        const assign = stmt.data.assign;
        if (assign.targets.len != 1 or assign.values.len != 1) return error.UnsupportedEffect;
        const target = try state.slot(assign.targets[0]);
        if (written[target]) return error.MultipleWrites;
        written[target] = true;
        state.values[target] = try state.expr(assign.values[0]);
    }
    if (state.values[counter] != .advanced or state.values[sign] != .flipped or state.values[sum] != .accumulated) return error.InvalidRecurrence;
    const d = state.values[sum].accumulated;
    return .{ .numerator = numerator, .stride = d.stride, .intercept = d.intercept, .scale = scale };
}

pub fn derive(gpa: std.mem.Allocator, source: [:0]const u8, name: []const u8) !grid.Fold {
    var tree = try eval.parseWithGlobals(gpa, source, &.{ "arg", "tonumber", "io", "string", "print" });
    defer tree.deinit();
    var found: ?*ast.FunctionBody = null;
    for (tree.root) |stmt| {
        if (stmt.data != .local_function) continue;
        const decl = stmt.data.local_function;
        if (!eql(u8, decl.name, name)) continue;
        if (found != null) return error.AmbiguousFunction;
        found = decl.body;
    }
    return analyze(found orelse return error.MissingFunction);
}

pub fn compile(gpa: std.mem.Allocator, source: [:0]const u8, name: []const u8, limit: u32, budget: u32) !native.Kernel {
    return compileObserved(gpa, source, name, limit, budget, {});
}

pub fn compileObserved(gpa: std.mem.Allocator, source: [:0]const u8, name: []const u8, limit: u32, budget: u32, observer: anytype) !native.Kernel {
    const fold = try derive(gpa, source, name);
    if (@TypeOf(observer) != void) observer.mark(.derive);
    return native.buildObserved(gpa, fold, limit, budget, observer);
}

const t = std.testing;
const start = "local function f(m) local i, a, x = 0, 2.0, 0.0 while i<m do ";
const finish = " i=i+1 end return 3*x end";
test "infer effects from unchanged callable and a reordered, renamed variant" {
    const f = try derive(t.allocator, @embedFile("../bench/pi_leibniz.lua"), "leibniz");
    try t.expect(f.numerator == 1 and f.stride == 2 and f.intercept == 1 and f.scale == 4);
    const g = try derive(t.allocator, start ++ "x=a/(1+i*4)+x a=-a" ++ finish, "f");
    try t.expect(g.numerator == 2 and g.stride == 4 and g.scale == 3);
}

test "reject reordered dependencies, observable calls and missing updates" {
    try t.expectError(error.UnsupportedOperation, derive(t.allocator, start ++ "a=-a x=x+a/(2*i+1)" ++ finish, "f"));
    try t.expectError(error.UnsupportedEffect, derive(t.allocator, start ++ "print(x) x=x+a/(2*i+1) a=-a" ++ finish, "f"));
    try t.expectError(error.InvalidRecurrence, derive(t.allocator, start ++ "x=x+a/(2*i+1)" ++ finish, "f"));
    try t.expectError(error.MultipleWrites, derive(t.allocator, start ++ "x=x+a/(2*i+1) a=-a i=i+1" ++ finish, "f"));
}
