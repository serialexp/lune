//! A bounded symbolic interpreter for a private, sequentially initialized ring.
//! It executes syntax once per proof phase, not once per runtime element/round.
//! Unmodeled effects fail closed. The only host interactions are loading the two
//! contract arguments and emitting the final carry.
const std = @import("std");
const ast = @import("../src/ast.zig");
const eval = @import("source_eval.zig");
const math = @import("source_ring_math.zig");
const Fold = @import("ring.zig").Fold;
const Error = math.Error;
const Number = math.Number;
const Range = math.Range;
const Axis = math.Axis;

const max_length = 4096;
const max_rounds = 1_000_000;
const max_u32 = 0xffffffff;
const bad = error.UnsupportedRing;

const Rem = struct {
    axis: Axis,
    divisor: u32, // zero encodes a modulus equal to the dynamic length
    offset: i64 = 0,
    range: Range,
};
const Value = union(enum) {
    number: Number,
    array,
    closure: struct { body: *const ast.FunctionBody, captures: usize },
    remainder: Rem,
    reduced: struct { numerator: Number, modulus: u32 },

    fn num(self: Value) Error!Number {
        return switch (self) {
            .number => self.number,
            .reduced => |r| if (r.numerator.constant()) |n| Number.literal(@mod(n, r.modulus)) else bad,
            else => bad,
        };
    }
};
const Binding = struct { name: []const u8, value: Value, mutable: bool };

const Proof = struct {
    bindings: [128]Binding = undefined,
    len: usize = 0,
    // A closure sees its own locals and the root declarations that preceded it,
    // never the caller's locals or a root declaration that came afterward.
    frame: usize = 0,
    captures: usize = 0,
    depth: usize = 0,
    expr_depth: usize = 0,
    fuel: usize = 50_000,
    phase: enum { root, init, round } = .root,
    scan_active: bool = false,
    array_created: bool = false,
    period: u32 = 0,
    carry_slot: usize = undefined,
    effects: struct { carry: ?Value = null, stored: bool = false } = .{},

    fn tick(self: *Proof) Error!void {
        if (self.fuel == 0) return bad;
        self.fuel -= 1;
    }

    fn lookup(self: *const Proof, name: []const u8) ?usize {
        for (self.bindings[self.frame..self.len], self.frame..) |*binding, i| {
            if (same(binding.name, name)) return i;
        }
        for (self.bindings[0..self.captures], 0..) |*binding, i| {
            if (same(binding.name, name)) return i;
        }
        return null;
    }

    fn declare(self: *Proof, name: []const u8, value: Value, mutable: bool) Error!usize {
        if (self.len == self.bindings.len or self.lookup(name) != null or builtin(name)) return bad;
        const slot = self.len;
        self.bindings[slot] = .{ .name = name, .value = value, .mutable = mutable };
        self.len += 1;
        return slot;
    }

    fn expression(self: *Proof, expr: *const ast.Expr) Error!Value {
        try self.tick();
        if (self.expr_depth == 128) return bad;
        self.expr_depth += 1;
        defer self.expr_depth -= 1;
        return switch (expr.data) {
            .paren => |inner| self.expression(inner),
            .int => |x| .{ .number = try .literal(x) },
            .name => |name| self.bindings[self.lookup(name) orelse return bad].value,
            .unary => |unary| blk: {
                const operand = try self.expression(unary.operand);
                break :blk switch (unary.op) {
                    .neg => try binary(.sub, .{ .number = try .literal(0) }, operand),
                    .len => if (operand == .array and self.period != 0 and self.phase != .init) axis(.length) else bad,
                    else => bad,
                };
            },
            .binary => |op| binary(op.op, try self.expression(op.lhs), try self.expression(op.rhs)),
            .index => |ix| blk: {
                const obj = try self.expression(ix.obj);
                const key = try (try self.expression(ix.key)).num();
                if (obj != .array or !self.scan_active or self.effects.stored or !key.is(.index)) return bad;
                break :blk .{ .number = .term(.element, .{ .lo = 0, .hi = self.period - 1 }) };
            },
            .call => |invocation| self.call(invocation.callee, invocation.args),
            else => bad,
        };
    }

    fn call(self: *Proof, callee: *const ast.Expr, args: []const *ast.Expr) Error!Value {
        const proc = try self.expression(callee);
        if (proc != .closure or self.depth == 12) return bad;
        const closure = proc.closure;
        const body = closure.body;
        if (args.len != body.params.len or args.len > 16) return bad;
        var values: [16]Value = undefined;
        for (args, values[0..args.len]) |arg, *value| value.* = try self.expression(arg);
        const frame = self.frame;
        const captures = self.captures;
        const len = self.len;
        self.frame = len;
        self.captures = closure.captures;
        self.depth += 1;
        defer {
            self.depth -= 1;
            self.captures = captures;
            self.frame = frame;
            self.len = len;
        }
        for (body.params, values[0..args.len]) |param, value| {
            if (param.attrib == .close) return bad;
            _ = try self.declare(param.name, value, param.attrib == .none);
        }
        for (body.body) |stmt| {
            if (stmt.data == .return_) {
                if (stmt.data.return_.len != 1) return bad;
                return .{ .number = try (try self.expression(stmt.data.return_[0])).num() };
            }
            try self.statement(stmt);
        }
        return bad;
    }

    fn local(self: *Proof, stmt: ast.Stmt.Data) Error!void {
        const decl = stmt.local;
        if (decl.names.len != 1 or decl.values.len != 1 or decl.names[0].attrib == .close) return bad;
        const expr = unwrap(decl.values[0]);
        const value: Value = if (self.phase == .root and self.depth == 0) blk: {
            if (expr.data == .table) {
                if (self.array_created or expr.data.table.len != 0) return bad;
                self.array_created = true;
                break :blk .array;
            }
            if (try self.argument(expr)) |arg| break :blk arg;
            break :blk try self.expression(expr);
        } else try self.expression(expr);
        _ = try self.declare(decl.names[0].name, value, decl.names[0].attrib == .none);
    }

    fn assign(self: *Proof, target: *const ast.Expr, value: Value) Error!void {
        switch (target.data) {
            .name => |name| {
                const slot = self.lookup(name) orelse return bad;
                if (slot < self.frame or !self.bindings[slot].mutable) return bad;
                if (self.phase == .round and slot == self.carry_slot) {
                    if (self.depth != 0 or self.scan_active or self.effects.carry != null or self.effects.stored or value != .reduced) return bad;
                    self.effects.carry = value;
                } else if (self.depth == 0 and self.phase != .root and slot < self.captures) return bad;
                self.bindings[slot].value = value;
            },
            .index => |ix| {
                if (self.depth != 0 or self.scan_active or (try self.expression(ix.obj)) != .array or value != .remainder) return bad;
                const key = try self.expression(ix.key);
                const residue = value.remainder;
                if (residue.offset != 0 or residue.divisor == 0) return bad;
                switch (self.phase) {
                    .init => {
                        if (key != .number or !key.number.is(.index) or residue.axis != .index or self.period != 0) return bad;
                        self.period = residue.divisor;
                    },
                    .round => {
                        if (self.effects.carry == null or self.effects.stored or residue.axis != .round or residue.divisor != self.period) return bad;
                        if (key != .remainder or key.remainder.axis != .round or key.remainder.divisor != 0 or key.remainder.offset != 1) return bad;
                        self.effects.stored = true;
                    },
                    .root => return bad,
                }
            },
            else => return bad,
        }
    }

    fn statement(self: *Proof, stmt: ast.Stmt) Error!void {
        try self.tick();
        switch (stmt.data) {
            .local => try self.local(stmt.data),
            .assign => |a| {
                if (a.targets.len != 1 or a.values.len != 1) return bad;
                try self.assign(a.targets[0], try self.expression(a.values[0]));
            },
            .compound_assign => |a| {
                if (a.target.data != .name) return bad;
                try self.assign(a.target, try binary(a.op, try self.expression(a.target), try self.expression(a.value)));
            },
            .numeric_for => |loop| {
                if (self.phase != .round or self.scan_active or self.effects.stored) return bad;
                if ((try self.loopAxis(stmt.data)) != .length) return bad;
                try self.scan(loop.name, loop.body);
            },
            else => return bad,
        }
    }

    fn loopAxis(self: *Proof, stmt: ast.Stmt.Data) Error!Axis {
        const loop = stmt.numeric_for;
        if ((try (try self.expression(loop.start)).num()).constant() != @as(?i64, 1)) return bad;
        if (loop.step) |step| {
            if ((try (try self.expression(step)).num()).constant() != @as(?i64, 1)) return bad;
        }
        const stop = try (try self.expression(loop.stop)).num();
        if (stop.is(.rounds)) return .rounds;
        if (stop.is(.length)) return .length;
        return bad;
    }

    const Sink = struct { slot: usize, initial: Number, result: Number = undefined, prior: Range = undefined };

    fn scan(self: *Proof, name: []const u8, body: ast.Block) Error!void {
        // Find loops' preexisting destinations; all other bindings are either
        // invariant or introduced within the scan. This is not a guessed sample
        // iteration: each destination starts with a distinct symbolic old value.
        var storage: [32]Sink = undefined;
        var count: usize = 0;
        const len = self.len;
        for (body) |stmt| {
            try self.tick();
            const target = switch (stmt.data) {
                .local => continue,
                .assign => |a| if (a.targets.len == 1) a.targets[0] else return bad,
                .compound_assign => |a| a.target,
                else => return bad,
            };
            if (target.data != .name) return bad;
            const slot = self.lookup(target.data.name) orelse continue;
            if (slot < self.frame or (self.depth == 0 and slot < self.captures)) return bad;
            for (storage[0..count]) |sink| {
                if (sink.slot == slot) break;
            } else {
                if (count == storage.len) return bad;
                storage[count] = .{ .slot = slot, .initial = try self.bindings[slot].value.num() };
                if (storage[count].initial.prior_coeff != 0) return bad;
                count += 1;
            }
        }
        const sinks = storage[0..count];
        self.scan_active = true;
        defer self.scan_active = false;
        for (sinks) |*sink| sink.prior = sink.initial.range;
        try self.scanStep(name, body, sinks);
        for (sinks) |*sink| {
            var delta = try self.bindings[sink.slot].value.num();
            if (delta.prior_coeff != 1 or delta.prior != sink.slot) return bad;
            delta.prior_coeff = 0;
            if (!delta.only(&.{ .constant, .index, .element, .moment })) return bad;
            sink.prior = try sink.initial.range.binary(.add, try delta.scanPrefix(max_length - 1, self.period - 1));
            const result_range = try sink.initial.range.binary(.add, try delta.scanPrefix(max_length, self.period - 1));
            sink.result = try .integrate(sink.initial, delta, result_range);
        }
        // Recheck every intermediate (including unused locals) for any
        // iteration, with a proved interval for each independently carried sum.
        try self.scanStep(name, body, sinks);
        for (sinks) |sink| self.bindings[sink.slot].value = .{ .number = sink.result };
        self.len = len;
    }

    fn scanStep(self: *Proof, name: []const u8, body: ast.Block, sinks: []const Sink) Error!void {
        const len = self.len;
        defer self.len = len;
        _ = try self.declare(name, axis(.index), false);
        for (sinks) |sink| self.bindings[sink.slot].value = .{ .number = .{
            .range = sink.prior,
            .prior = sink.slot,
            .prior_coeff = 1,
        } };
        for (body) |stmt| try self.statement(stmt);
    }

    fn argument(self: *Proof, expr: *const ast.Expr) Error!?Value {
        const candidate = if (expr.data == .binary and expr.data.binary.op == .or_) unwrap(expr.data.binary.lhs) else expr;
        if (candidate.data != .call) return null;
        const call_expr = candidate.data.call;
        if (!named(call_expr.callee, "tonumber") or call_expr.args.len != 1) return null;
        var index = unwrap(call_expr.args[0]);
        if (index.data == .binary and index.data.binary.op == .and_) {
            if (!named(index.data.binary.lhs, "arg")) return bad;
            index = unwrap(index.data.binary.rhs);
        }
        if (index.data != .index or !named(index.data.index.obj, "arg")) return bad;
        // Both arguments are supplied as integers by the callable contract;
        // the fallback is unreachable. Only allow an exact integer expression.
        if (candidate != expr and (try (try self.expression(expr.data.binary.rhs)).num()).constant() == null) return bad;
        const slot = (try (try self.expression(index.data.index.key)).num()).constant() orelse return bad;
        return switch (slot) {
            1 => axis(.rounds),
            2 => axis(.length),
            else => bad,
        };
    }

    fn initArray(self: *Proof, stmt: ast.Stmt.Data) Error!void {
        if (self.period != 0 or !self.array_created) return bad;
        const len = self.len;
        self.phase = .init;
        // The body may create temporaries, but cannot mutate an outer local.
        self.captures = len;
        defer {
            self.len = len;
            self.phase = .root;
            self.captures = 0;
        }
        _ = try self.declare(stmt.numeric_for.name, axis(.index), false);
        for (stmt.numeric_for.body) |s| try self.statement(s);
        if (self.period == 0) return bad;
    }

    fn round(self: *Proof, stmt: ast.Stmt.Data, prior: Range) Error!Value {
        const len = self.len;
        const original = self.bindings[self.carry_slot].value;
        self.phase = .round;
        self.captures = len;
        self.effects = .{};
        defer {
            self.len = len;
            self.captures = 0;
            self.phase = .root;
            self.bindings[self.carry_slot].value = original;
        }
        self.bindings[self.carry_slot].value = .{ .number = .term(.carry, prior) };
        _ = try self.declare(stmt.numeric_for.name, axis(.round), false);
        for (stmt.numeric_for.body) |s| try self.statement(s);
        if (!self.effects.stored) return bad;
        return self.effects.carry orelse bad;
    }

    fn chunk(self: *Proof, body: ast.Block) Error!Fold {
        if (body.len < 2) return bad;
        const output = body[body.len - 1].data;
        if (output != .call or output.call.data != .call) return bad;
        const emit = output.call.data.call;
        if (!named(emit.callee, "print") or emit.args.len != 1) return bad;
        const result = unwrap(emit.args[0]);
        if (result.data != .name) return bad;

        for (body[0 .. body.len - 1], 0..) |stmt, ord| {
            try self.tick();
            switch (stmt.data) {
                .local => try self.local(stmt.data),
                .local_function => |decl| {
                    if (decl.body.is_async or decl.body.is_vararg) return bad;
                    const slot = self.len;
                    // Include the function's own cell as the lexical compiler does.
                    _ = try self.declare(decl.name, .{ .closure = .{ .body = decl.body, .captures = slot + 1 } }, true);
                },
                .numeric_for => switch (try self.loopAxis(stmt.data)) {
                    .length => try self.initArray(stmt.data),
                    .rounds => {
                        if (self.period == 0 or ord != body.len - 2) return bad;
                        self.carry_slot = self.lookup(result.data.name) orelse return bad;
                        const initial = (try self.bindings[self.carry_slot].value.num()).constant() orelse return bad;
                        const init = try unsigned(initial);
                        // The first pass yields the modulus. For the inductive proof
                        // the carry is either initial, or a residue of that modulus.
                        const candidate = try self.round(stmt.data, .{ .lo = initial, .hi = initial });
                        const modulus = candidate.reduced.modulus;
                        const checked = try self.round(stmt.data, .{ .lo = 0, .hi = @max(initial, @as(i64, modulus) - 1) });
                        const update = checked.reduced;
                        if (update.modulus != modulus or !update.numerator.only(&.{ .carry, .sum, .weighted })) return bad;
                        const base = try unsigned(update.numerator.get(.carry));
                        const intercept = try unsigned(update.numerator.get(.sum));
                        const slope = try unsigned(update.numerator.get(.weighted));
                        // The algebraically collected expression also has to be
                        // representable, independently of the source association.
                        const t: i128 = max_length;
                        const elem: i128 = self.period - 1;
                        _ = try Range.checked(0, @as(i128, base) * @max(initial, @as(i64, modulus) - 1) +
                            elem * (intercept * t + slope * @divExact(t * (t + 1), 2)));
                        return .{ .period = self.period, .base = base, .modulus = modulus, .intercept = intercept, .slope = slope, .initial = init };
                    },
                    else => return bad,
                },
                else => return bad,
            }
        }
        return bad;
    }
};

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn builtin(name: []const u8) bool {
    return same(name, "arg") or same(name, "tonumber") or same(name, "print") or same(name, "math") or same(name, "assert");
}

fn unwrap(expr: *const ast.Expr) *const ast.Expr {
    var node = expr;
    while (node.data == .paren) node = node.data.paren;
    return node;
}

fn named(expr: *const ast.Expr, name: []const u8) bool {
    const node = unwrap(expr);
    return node.data == .name and same(node.data.name, name);
}

fn unsigned(n: i64) Error!u32 {
    if (n < 0 or n > max_u32) return bad;
    return @intCast(n);
}

fn axis(which: Axis) Value {
    const interval: Range = switch (which) {
        .rounds => .{ .lo = 0, .hi = max_rounds },
        .round => .{ .lo = 1, .hi = max_rounds },
        .length, .index => .{ .lo = 1, .hi = max_length },
        else => unreachable,
    };
    return .{ .number = .term(which, interval) };
}

fn binary(op: ast.BinaryOp, lhs: Value, rhs: Value) Error!Value {
    if (lhs == .remainder or rhs == .remainder) {
        const rem = if (lhs == .remainder) lhs.remainder else rhs.remainder;
        if (op != .add and !(op == .sub and lhs == .remainder)) return bad;
        const other = (try (if (lhs == .remainder) rhs else lhs).num()).constant() orelse return bad;
        const offset = if (op == .sub) -other else other;
        return .{ .remainder = .{
            .axis = rem.axis,
            .divisor = rem.divisor,
            .offset = rem.offset + offset,
            .range = try rem.range.binary(.add, .{ .lo = offset, .hi = offset }),
        } };
    }
    const a = try lhs.num();
    const b = try rhs.num();
    if (op != .mod) return .{ .number = try a.binary(op, b) };
    if (b.constant()) |divisor| {
        const m = try unsigned(divisor);
        if (m == 0) return bad;
        inline for ([_]Axis{ .index, .round }) |var_axis| {
            if (a.is(var_axis)) return .{ .remainder = .{ .axis = var_axis, .divisor = m, .range = .{ .lo = 0, .hi = m - 1 } } };
        }
        return .{ .reduced = .{ .numerator = a, .modulus = m } };
    }
    if (!a.is(.round) or !b.is(.length)) return bad;
    return .{ .remainder = .{ .axis = .round, .divisor = 0, .range = .{ .lo = 0, .hi = max_length - 1 } } };
}

pub fn derive(gpa: std.mem.Allocator, source: [:0]const u8) !Fold {
    // Parser, bytecode validation and symbolic proof have one lifetime.
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var tree = try eval.parse(scratch.allocator(), source);
    defer tree.deinit();
    var proof = Proof{};
    return proof.chunk(tree.root);
}

const testing = std.testing;

test "ring proof derives both unchanged reductions without fixing either input" {
    const spec = try derive(testing.allocator, @embedFile("../bench/loop_ring.lua"));
    try testing.expectEqual(Fold{ .period = 13, .base = 31, .modulus = 1_000_000_007, .intercept = 1, .slope = 1, .initial = 0 }, spec);
}

test "ring proof composes multiple reductions by their effects, not helper layout" {
    const spec = try derive(testing.allocator,
        \\local len = tonumber(arg[2])
        \\local rounds = tonumber(arg and arg[1]) or 0
        \\local p = 4 + 3
        \\local a = {}
        \\local alias = a
        \\for ix=1,len,1 do
        \\    local residue = ix % p
        \\    alias[ix] = residue
        \\end
        \\local function contribution(v, position)
        \\    return v * (position + 3)
        \\end
        \\local function collect()
        \\    local x = 12
        \\    local y = -12
        \\    for k=1,#alias do
        \\        local value = alias[k]
        \\        x += contribution(value, k)
        \\        y = y - 2 * value + value * k + k
        \\    end
        \\    return x + y
        \\end
        \\local c = 29
        \\for r=1,rounds do
        \\    local extra = 0
        \\    for j=1,len do
        \\        extra = extra - j + a[j] * 2
        \\    end
        \\    c = (extra + collect() + c * (3 + 2)) % 23
        \\    local key = 1 + r % #a
        \\    a[key] = r % p
        \\end
        \\print((c))
    );
    try testing.expectEqual(Fold{ .period = 7, .base = 5, .modulus = 23, .intercept = 3, .slope = 2, .initial = 29 }, spec);
}

const prelude =
    "local n=tonumber(arg[1]) local t=tonumber(arg[2]) local a={} " ++
    "for i=1,t do a[i]=i%7 end ";
const begin_round = "local c=0 for r=1,n do ";
const end_round = " a[r%t+1]=r%7 end print(c)";

test "ring proof rejects different order, aliases that write, and non-private effects" {
    const cases = [_][:0]const u8{
        prelude ++ begin_round ++ "a[r%t+1]=r%7 c=(c*2)%9 end print(c)",
        prelude ++ begin_round ++ "c=(c*2)%9 a[(r-1)%t+1]=r%7 end print(c)",
        prelude ++ begin_round ++ "c=(c*2)%9 a[r%t+1]=r%8 end print(c)",
        prelude ++ "local b=a local function mutate() b[1]=17 return 0 end " ++ begin_round ++ "c=(c*2+mutate())%9" ++ end_round,
        prelude ++ "local x=0 local function mutate() x=5 return 0 end " ++ begin_round ++ "c=(c*2+mutate())%9" ++ end_round,
        prelude ++ begin_round ++ "print(c) c=(c*2)%9" ++ end_round,
        prelude ++ begin_round ++ "c=(c*2)%9" ++ end_round ++ " print(c)",
        prelude ++ begin_round ++ "c=(c*2)%9" ++ end_round ++ " print(a)",
        prelude ++ begin_round ++ "local c=0 c=(c*2)%9" ++ end_round,
        prelude ++ "local print=tonumber " ++ begin_round ++ "c=(c*2)%9" ++ end_round,
        prelude ++ "local function f(a) return 0 end " ++ begin_round ++ "c=(c*2+f(a))%9" ++ end_round,
        "local n=tonumber(arg[1]) local t=tonumber(arg[2]) local a={} " ++
            "for i=1,t do a[i]=i%7 local z=1%(#a-t+1) end " ++ begin_round ++ "c=(c*2)%9" ++ end_round,
    };
    for (cases) |source| try testing.expectError(error.UnsupportedRing, derive(testing.allocator, source));
}

test "ring proof rejects invalid domains, unsupported arithmetic and non-affine scans" {
    const unsupported = [_][:0]const u8{
        "local n=tonumber(arg[2]) local t=tonumber(arg[1]) local a={} " ++
            "for i=1,t do a[i]=i%7 end " ++ begin_round ++ "c=(c*2)%9" ++ end_round,
        prelude ++ begin_round ++ "c=(c*2)%0" ++ end_round,
        prelude ++ begin_round ++ "c=(c*2)%4294967296" ++ end_round,
        prelude ++ begin_round ++ "c=(c*2.0)%9" ++ end_round,
        prelude ++ begin_round ++ "c=(c*2+r)%9" ++ end_round,
        prelude ++ begin_round ++ "local s=0 for i=1,t do s=s+a[1] end c=(c+s)%9" ++ end_round,
        prelude ++ begin_round ++ "local s=0 for i=1,t do s=s+a[i]*i*i end c=(c+s)%9" ++ end_round,
        prelude ++ begin_round ++ "local s=0 for i=1,t do s=s*2+a[i] end c=(c+s)%9" ++ end_round,
        prelude ++ begin_round ++ "local s=0 for i=1,t do s=s-a[i] end c=(c+s)%9" ++ end_round,
        prelude ++ begin_round ++ "local s=0 for i=1,t-1 do s=s+a[i] end c=(c+s)%9" ++ end_round,
    };
    for (unsupported) |source| try testing.expectError(error.UnsupportedRing, derive(testing.allocator, source));
    const overflow = [_][:0]const u8{
        prelude ++ begin_round ++ "c=(c*2251799813685248)%9" ++ end_round,
        prelude ++ begin_round ++ "local x=9007199254740991+1 c=(c*2)%9" ++ end_round,
        prelude ++ begin_round ++ "local s=0 for i=1,t do local x=s*4503599627370496 s=s+a[i] end c=(c+s)%9" ++ end_round,
        prelude ++ begin_round ++ "local s=0 for i=1,t do s=s+4503599627370496*a[i] end c=(c+s)%9" ++ end_round,
    };
    for (overflow) |source| try testing.expectError(error.UnsafeIntermediate, derive(testing.allocator, source));
}

test "ring proof retains the zero-trip seed and accepts zero coefficients" {
    const expected = Fold{ .period = 7, .base = 0, .modulus = 9, .intercept = 0, .slope = 0, .initial = 29 };
    const prefix = prelude ++ "local c = 29 for r=1,n do ";
    try testing.expectEqual(expected, try derive(testing.allocator, prefix ++ "c=(0*c)%9" ++ end_round));
    try testing.expectEqual(expected, try derive(testing.allocator, prefix ++ "c=0%9" ++ end_round));
}
test "weighted scan bounds sum the indices instead of repeating the maximum" {
    const prefix = "local n=tonumber(arg[1]) local t=tonumber(arg[2]) local a={} for i=1,t do a[i]=i%13 end " ++ begin_round ++ "local s=0 for j=1,t do s=s+a[j]*j*";
    const suffix = " end c=(31*c+s)%1000000007 a[r%t+1]=r%13 end print(c)";
    const spec = try derive(testing.allocator, prefix ++ "70000000" ++ suffix);
    try testing.expectEqual(@as(u32, 70000000), spec.slope);
    try testing.expectError(error.UnsafeIntermediate, derive(testing.allocator, prefix ++ "90000000" ++ suffix));
}
