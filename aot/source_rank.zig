//! Callable extraction for a private mark array and integer limit. Only a
//! direct call on a fresh literal is eligible. The host still evaluates the
//! enclosing chunk, including argument conversion, clamping and output.
const std = @import("std");
const ast = @import("../src/ast.zig");
const eval = @import("source_eval.zig");
const rank = @import("rank.zig");
const same = std.mem.eql;
const bad = error.UnsupportedEffects;
const Expr = *const ast.Expr;

fn named(e: Expr, name: []const u8) bool {
    return e.data == .name and same(u8, e.data.name, name);
}

fn integer(e: Expr) !i64 {
    return if (e.data == .int) e.data.int else bad;
}

fn distinct(name: []const u8, live: []const []const u8) !void {
    if (same(u8, name, "_ENV")) return bad;
    for (live) |other| if (same(u8, other, name)) return bad;
}

fn element(e: Expr, array: []const u8, key: []const u8) bool {
    return e.data == .index and named(e.data.index.obj, array) and named(e.data.index.key, key);
}

fn store(body: ast.Block, array: []const u8, key: []const u8) !bool {
    if (body.len != 1 or body[0].data != .assign) return bad;
    const a = body[0].data.assign;
    if (a.targets.len != 1 or a.values.len != 1 or !element(a.targets[0], array, key) or a.values[0].data != .bool) return bad;
    return a.values[0].data.bool;
}

fn coefficient(e: Expr, index: []const u8) !i64 {
    if (named(e, index)) return 1;
    if (e.data != .binary) return bad;
    const b = e.data.binary;
    if (b.op == .add and named(b.lhs, index) and named(b.rhs, index)) return 2;
    if (b.op != .mul) return bad;
    if (named(b.lhs, index)) return integer(b.rhs);
    if (named(b.rhs, index)) return integer(b.lhs);
    return bad;
}

fn addition(s: ast.Stmt.Data, carry: []const u8) !i64 {
    if (s == .compound_assign) {
        const a = s.compound_assign;
        if (a.op != .add or !named(a.target, carry)) return bad;
        return integer(a.value);
    }
    if (s != .assign) return bad;
    const a = s.assign;
    if (a.targets.len != 1 or a.values.len != 1 or !named(a.targets[0], carry) or a.values[0].data != .binary) return bad;
    const b = a.values[0].data.binary;
    if (b.op != .add) return bad;
    if (named(b.lhs, carry)) return integer(b.rhs);
    if (named(b.rhs, carry)) return integer(b.lhs);
    return bad;
}

// Extract the two ordered passes. A pure scalar update and a store to
// disjoint later elements commute; accept either order, but no other effects.
fn reduce(f: *const ast.FunctionBody) !rank.Effects {
    if (f.is_async or f.is_vararg or f.params.len != 2 or f.body.len != 4) return bad;
    const array = f.params[0].name;
    const bound = f.params[1].name;
    for (f.params) |p| if (p.attrib != .none) return bad;
    try distinct(array, &.{});
    try distinct(bound, &.{array});
    const body = f.body;
    const init: usize = @intFromBool(body[0].data == .local);
    if (body[init].data != .numeric_for or body[1 - init].data != .local or body[2].data != .numeric_for or body[3].data != .return_) return bad;
    const decl = body[1 - init].data.local;
    if (decl.names.len != 1 or decl.values.len != 1 or decl.names[0].attrib != .none) return bad;
    const carry = decl.names[0].name;
    try distinct(carry, &.{ array, bound });
    const result = body[3].data.return_;
    if (result.len != 1 or !named(result[0], carry)) return bad;
    const fill = body[init].data.numeric_for;
    const scan = body[2].data.numeric_for;
    const first = try integer(fill.start);
    for ([_]@TypeOf(fill){ fill, scan }) |loop| {
        try distinct(loop.name, &.{ array, bound, carry });
        if (!named(loop.stop, bound) or try integer(loop.start) != first) return bad;
        if (loop.step) |step| if (try integer(step) != 1) return bad;
    }
    if (scan.body.len != 1 or scan.body[0].data != .if_) return bad;
    const guard = scan.body[0].data.if_;
    if (guard.else_body != null or guard.branches.len != 1) return bad;
    const branch = guard.branches[0];
    const positive = element(branch.cond, array, scan.name);
    if (!positive and !(branch.cond.data == .unary and branch.cond.data.unary.op == .not and element(branch.cond.data.unary.operand, array, scan.name))) return bad;
    const actions = branch.body;
    if (actions.len != 2) return bad;
    const inner: usize = @intFromBool(actions[0].data != .numeric_for);
    if (actions[inner].data != .numeric_for) return bad;
    const strike = actions[inner].data.numeric_for;
    try distinct(strike.name, &.{ array, bound, carry, scan.name });
    if (!named(strike.stop, bound)) return bad;
    return .{
        .first = first,
        .initial = try store(fill.body, array, fill.name),
        .marked = positive,
        .multiple = try coefficient(strike.start, scan.name),
        .stride = try coefficient(strike.step orelse return bad, scan.name),
        .cleared = try store(strike.body, array, strike.name),
        .seed = try integer(decl.values[0]),
        .increment = try addition(actions[1 - inner].data, carry),
    };
}
// Restrict the path to a single lexical binding. Between declaration and
// use, allow local scalar initialization and simple scalar clamps only.
// No intervening closure can capture and replace the selected function.
fn scalar(e: Expr, function: []const u8, fuel: u8) bool {
    if (fuel == 0) return false;
    const next = fuel - 1;
    return switch (e.data) {
        .int, .float, .bool, .string_raw, .nil => true,
        .name => |n| !same(u8, n, function),
        .index => |x| scalar(x.obj, function, next) and scalar(x.key, function, next),
        .binary => |b| scalar(b.lhs, function, next) and scalar(b.rhs, function, next),
        .call => |call| call.args.len == 1 and scalar(call.callee, function, next) and scalar(call.args[0], function, next),
        else => false,
    };
}

fn preserves(s: ast.Stmt.Data, name: []const u8) bool {
    switch (s) {
        .local => |a| return a.names.len == 1 and a.values.len == 1 and a.names[0].attrib == .none and !same(u8, a.names[0].name, name) and scalar(a.values[0], name, 32),
        .if_ => |g| {
            if (g.else_body != null or g.branches.len != 1) return false;
            const b = g.branches[0];
            if (!scalar(b.cond, name, 32) or b.body.len != 1 or b.body[0].data != .assign) return false;
            const a = b.body[0].data.assign;
            return a.targets.len == 1 and a.values.len == 1 and a.targets[0].data == .name and !named(a.targets[0], name) and scalar(a.values[0], name, 32);
        },
        else => return false,
    }
}

// Extract only the innermost call in the final argument position. No host
// function is evaluated by the compiler or assumed to have a particular value.
fn freshCall(expr: Expr, name: []const u8) bool {
    var e = expr;
    while (e.data == .call) {
        const call = e.data.call;
        if (named(call.callee, name)) return call.args.len == 2 and call.args[0].data == .table and call.args[0].data.table.len == 0 and call.args[1].data == .name and !named(call.args[1], name);
        if (call.args.len == 0 or call.callee.data != .field or call.callee.data.field.obj.data != .name or named(call.callee.data.field.obj, name)) return false;
        for (call.args[0 .. call.args.len - 1]) |arg| if (!scalar(arg, name, 32)) return false;
        e = call.args[call.args.len - 1];
    }
    return false;
}

pub fn derive(gpa: std.mem.Allocator, source: [:0]const u8, name: []const u8) !rank.Effects {
    var tree = try eval.parseWithGlobals(gpa, source, &.{ "arg", "tonumber", "io", "string", "print" });
    defer tree.deinit();
    try distinct(name, &.{});
    const root = tree.root;
    if (root.len < 2 or root[0].data != .local_function) return bad;
    const decl = root[0].data.local_function;
    if (!same(u8, decl.name, name)) return bad;
    for (root[1 .. root.len - 1]) |s| if (!preserves(s.data, name)) return bad;
    const call = switch (root[root.len - 1].data) {
        .call => |e| e,
        .return_ => |values| if (values.len == 1) values[0] else return bad,
        else => return bad,
    };
    if (!freshCall(call, name)) return bad;
    return reduce(decl.body);
}
