//! Bounded partial evaluation of a closed Mahina chunk on the production AST.
//! Code outside the proven subset fails closed if reached. The caller supplies
//! the semantics of its symbols and decides whether the resulting proof suffices.
const std = @import("std");
const ast = @import("../src/ast.zig");
const compiler = @import("../src/compiler.zig");
const Diagnostics = @import("../src/diag.zig").Diagnostics;
const Heap = @import("../src/gc.zig").Heap;
const parser = @import("../src/parser.zig");
const Allocator = std.mem.Allocator;

const max_source = 32_768;
const max_steps = 50_000;
const max_call_depth = 12;
const max_captures = 16_384;
const max_items = 66;
pub const int_bound = 1 << 53;

pub const Builtin = enum { arg, tonumber, math, floor, assertion, output, first, input };
const builtins = [_]struct { name: []const u8, value: Builtin }{
    .{ .name = "arg", .value = .arg },
    .{ .name = "tonumber", .value = .tonumber },
    .{ .name = "math", .value = .math },
    .{ .name = "assert", .value = .assertion },
    .{ .name = "print", .value = .output },
};
const builtin_names: [builtins.len][]const u8 = names: {
    var names: [builtins.len][]const u8 = undefined;
    for (builtins, &names) |builtin, *name| name.* = builtin.name;
    break :names names;
};

/// Owns the returned AST arena, but borrows `source` as the parser does. Compile
/// the entire chunk (including dead arms) without running any bytecode.
pub fn parse(gpa: Allocator, source: [:0]const u8) !ast.Ast {
    return parseWithGlobals(gpa, source, &builtin_names);
}

/// Callable extraction can validate a surrounding host chunk without giving
/// the symbolic evaluator access to any of its additional host bindings.
pub fn parseWithGlobals(gpa: Allocator, source: [:0]const u8, globals: []const []const u8) !ast.Ast {
    if (source.len == 0 or source.len > max_source or std.mem.findScalar(u8, source, 0) != null) return error.InvalidSource;
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = parser.parse(gpa, source, &diags) catch |err| switch (err) {
        error.ParseError => return error.InvalidSource,
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer tree.deinit();
    if (diags.hasErrors()) return error.InvalidSource;

    var heap = Heap.init(gpa);
    defer heap.deinit();
    var chunk = compiler.compileWithOptions(gpa, &heap, source, tree.root, &diags, .{
        .known_globals = globals,
    }) catch |err| switch (err) {
        error.CompileError => return error.InvalidSource,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer chunk.deinit();
    if (diags.hasErrors()) return error.InvalidSource;
    return tree;
}

/// Dense one-based integer table with stable object identity. An effects
/// implementation sees the concrete extent and contents at the analysis seam;
/// while effects are installed, reads/writes go through it instead of storage.
pub const Table = struct {
    storage: []i64,
    len: usize,

    pub fn items(self: *const Table) []const i64 {
        return self.storage[0..self.len];
    }

    fn put(self: *Table, arena: Allocator, index: usize, value: i64) !void {
        if (index == self.len) {
            if (self.len == self.storage.len) {
                const bigger = try arena.alloc(i64, @min(max_items, @max(4, 2 * self.len)));
                @memcpy(bigger[0..self.len], self.items());
                self.storage = bigger;
            }
            self.len += 1;
        }
        self.storage[index] = value;
    }
};

pub fn Value(comptime Symbol: type) type {
    return union(enum) {
        integer: i64,
        boolean: bool,
        builtin: Builtin,
        table: *Table,
        closure: *const Closure(Symbol),
        quotient: Quotient,
        symbol: Symbol,

        const Quotient = struct {
            numerator: union(enum) { integer: i64, symbol: Symbol },
            divisor: i64,
        };
    };
}

pub fn Cell(comptime Symbol: type) type {
    return struct {
        value: Value(Symbol),
        mutable: bool,
    };
}

fn Bindings(comptime Symbol: type) type {
    return std.StringArrayHashMapUnmanaged(*Binding(Symbol));
}

fn Binding(comptime Symbol: type) type {
    return struct {
        cell: Cell(Symbol),
        name: []const u8,
        // While in scope, undo a declaration without cloning the environment.
        shadowed: ?*@This(),
        // Non-captured bindings are returned to the free list on scope exit.
        captured: bool = false,
        next: ?*@This() = null,
    };
}

fn Closure(comptime Symbol: type) type {
    return struct {
        body: *const ast.FunctionBody,
        captured: Bindings(Symbol),
    };
}

fn boundedInt(n: i64) !i64 {
    if (n <= -int_bound or n >= int_bound) return error.ExpectedBoundedInteger;
    return n;
}

/// Effects declares `Symbol` and five methods (indices are zero-based):
///   read(*Effects, *Table, usize) !Value(Symbol)
///   write(*Effects, *Table, usize, Value(Symbol)) !void
///   assign(*Effects, *Cell(Symbol), Value(Symbol)) !void
///   binary(*Effects, ast.BinaryOp, Value(Symbol), Value(Symbol)) !Value(Symbol)
///   exactUnsigned(*Effects, Value(Symbol)) bool
/// `exactUnsigned` proves exact binary64 scaling by any allowed divisor.
/// The evaluator, its tables and cells borrow the source and live until deinit.
/// An error may leave partially evaluated state; discard it instead of resuming.
pub fn Evaluator(comptime Effects: type) type {
    const Symbol = Effects.Symbol;
    const Val = Value(Symbol);
    const Slot = Binding(Symbol);
    const Map = Bindings(Symbol);
    const Proc = Closure(Symbol);
    return struct {
        const Self = @This();
        const Frame = struct {
            locals: Map = .empty,
            closure: ?*const Proc = null,
        };

        gpa: Allocator,
        arena: std.heap.ArenaAllocator,
        effects: ?*Effects = null,
        steps: usize = 0,
        depth: usize = 0,
        captures_left: usize = max_captures,
        free_cells: ?*Slot = null,
        captured_cells: ?*Slot = null,
        frames: [max_call_depth + 1]Frame = @splat(.{}),
        declarations: std.ArrayList(*Slot) = .empty,
        operands: std.ArrayList(Val) = .empty,

        pub fn init(gpa: Allocator) !Self {
            var self: Self = .{ .gpa = gpa, .arena = .init(gpa) };
            errdefer self.deinit();
            for (builtins) |entry| _ = try self.declare(entry.name, .{ .builtin = entry.value }, false);
            return self;
        }

        pub fn deinit(self: *Self) void {
            for (&self.frames) |*f| f.locals.deinit(self.gpa);
            self.declarations.deinit(self.gpa);
            self.operands.deinit(self.gpa);
            self.arena.deinit();
            self.* = undefined;
        }

        fn tick(self: *Self) !void {
            if (self.steps >= max_steps) return error.StepBudgetExceeded;
            self.steps += 1;
        }

        fn frame(self: *Self) *Frame {
            return &self.frames[self.depth];
        }

        pub fn lookup(self: *const Self, name: []const u8) ?*Cell(Symbol) {
            const f = &self.frames[self.depth];
            if (f.locals.get(name)) |binding| return &binding.cell;
            if (f.closure) |closure| if (closure.captured.get(name)) |binding| return &binding.cell;
            return null;
        }

        fn declare(self: *Self, name: []const u8, value: Val, mutable: bool) !*Slot {
            if (std.mem.eql(u8, name, "_ENV")) return error.UnsupportedBinding;
            const locals = &self.frame().locals;
            const prev = locals.get(name);
            try self.declarations.ensureUnusedCapacity(self.gpa, 1);
            const slot = if (self.free_cells) |free| take: {
                self.free_cells = free.next;
                break :take free;
            } else try self.arena.allocator().create(Slot);
            slot.* = .{ .cell = .{ .value = value, .mutable = mutable }, .name = name, .shadowed = prev };
            errdefer {
                slot.next = self.free_cells;
                self.free_cells = slot;
            }
            try locals.put(self.gpa, name, slot);
            self.declarations.appendAssumeCapacity(slot);
            return slot;
        }

        fn leave(self: *Self, mark: usize) void {
            const locals = &self.frame().locals;
            while (self.declarations.items.len > mark) {
                const slot = self.declarations.items[self.declarations.items.len - 1];
                self.declarations.items.len -= 1;
                if (slot.shadowed) |shadowed| {
                    locals.getPtr(slot.name).?.* = shadowed;
                } else {
                    _ = locals.swapRemove(slot.name);
                }
                if (!slot.captured) {
                    slot.next = self.free_cells;
                    self.free_cells = slot;
                }
            }
        }

        fn pin(self: *Self, slot: *Slot) void {
            if (slot.captured) return;
            slot.captured = true;
            slot.next = self.captured_cells;
            self.captured_cells = slot;
        }

        fn makeClosure(self: *Self, name: []const u8, body: *const ast.FunctionBody) !void {
            if (self.effects != null or body.is_async or body.is_vararg) return error.UnsupportedClosure;
            const closure = try self.arena.allocator().create(Proc);
            // A local function can recursively refer to this exact new cell.
            _ = try self.declare(name, .{ .closure = closure }, true);
            const f = self.frame();
            var count = f.locals.count();
            if (f.closure) |outer| {
                var iter = outer.captured.iterator();
                while (iter.next()) |entry| {
                    if (f.locals.get(entry.key_ptr.*) == null) count += 1;
                }
            }
            if (count > self.captures_left) return error.CaptureBudgetExceeded;
            self.captures_left -= count;

            var captured: Map = .empty;
            try captured.ensureTotalCapacity(self.arena.allocator(), count);
            var locals = f.locals.iterator();
            while (locals.next()) |entry| {
                const slot = entry.value_ptr.*;
                self.pin(slot);
                captured.putAssumeCapacityNoClobber(entry.key_ptr.*, slot);
            }
            if (f.closure) |outer| {
                var iter = outer.captured.iterator();
                while (iter.next()) |entry| {
                    if (f.locals.get(entry.key_ptr.*) == null) captured.putAssumeCapacityNoClobber(entry.key_ptr.*, entry.value_ptr.*);
                }
            }
            closure.* = .{ .body = body, .captured = captured };
        }

        pub const PreparedLoop = struct {
            name: []const u8,
            body: ast.Block,
            carry: *Cell(Symbol),
        };

        /// Evaluate the prefix and loop bounds in source order. Only a direct
        /// print of one live cell may observe state after the counted loop.
        pub fn prepareLoop(vm: *Self, root: ast.Block, direction: enum { ascending, descending }) !PreparedLoop {
            if (root.len < 2 or root[root.len - 2].data != .numeric_for or root[root.len - 1].data != .call) return error.ExpectedCountedLoop;
            try vm.block(root[0 .. root.len - 2]);
            const loop = root[root.len - 2].data.numeric_for;
            const start = try vm.expr(loop.start);
            const stop = try vm.expr(loop.stop);
            const step: Val = if (loop.step) |s| try vm.expr(s) else .{ .integer = 1 };
            if (std.mem.eql(u8, loop.name, "_ENV")) return error.ExpectedCountedLoop;
            switch (direction) {
                .ascending => if (start != .integer or start.integer != 1 or !isBuiltin(stop, .input) or
                    step != .integer or step.integer != 1) return error.ExpectedCountup,
                .descending => if (!isBuiltin(start, .input) or stop != .integer or stop.integer != 1 or
                    step != .integer or step.integer != -1) return error.ExpectedCountdown,
            }
            const stmt = root[root.len - 1].data.call;
            if (stmt.data != .call) return error.InvalidOutput;
            const call = stmt.data.call;
            if (call.callee.data != .name or call.args.len != 1 or call.args[0].data != .name) return error.InvalidOutput;
            const printer = try vm.expr(call.callee);
            if (printer != .builtin or printer.builtin != .output) return error.InvalidOutput;
            const carry = vm.lookup(call.args[0].data.name) orelse return error.InvalidCarry;
            if (!carry.mutable or carry.value != .integer or carry.value.integer < 0) return error.InvalidCarry;
            try vm.freezeExcept(carry);
            return .{ .name = loop.name, .body = loop.body, .carry = carry };
        }

        /// Close over the stage boundary: only the selected live cell can still
        /// be assigned. The pinned list includes shadowed and escaped cells,
        /// without a graph traversal (closures can contain themselves).
        pub fn freezeExcept(self: *Self, carry: *Cell(Symbol)) !void {
            if (self.depth != 0 or !carry.mutable or self.lookupOf(carry) == null) return error.InvalidCarry;
            var slot = self.captured_cells;
            while (slot) |s| : (slot = s.next) s.cell.mutable = &s.cell == carry;
            var visible = self.frame().locals.iterator();
            while (visible.next()) |entry| {
                const cell = &entry.value_ptr.*.cell;
                cell.mutable = cell == carry;
            }
        }

        fn lookupOf(self: *const Self, cell: *Cell(Symbol)) ?*Slot {
            var iter = self.frames[self.depth].locals.iterator();
            while (iter.next()) |entry| if (&entry.value_ptr.*.cell == cell) return entry.value_ptr.*;
            return null;
        }

        fn asInt(value: Val) !i64 {
            if (value != .integer) return error.ExpectedBoundedInteger;
            return boundedInt(value.integer);
        }

        fn isBuiltin(value: Val, builtin: Builtin) bool {
            return value == .builtin and value.builtin == builtin;
        }

        fn binary(self: *Self, op: ast.BinaryOp, a: Val, b: Val) anyerror!Val {
            if (op == .div) {
                // An integer below 2^53 scaled by a power of two is exact in
                // binary64. Only floor can consume the resulting quotient.
                const divisor = try asInt(b);
                if (divisor <= 0 or divisor & (divisor - 1) != 0) return error.InexactDivisor;
                return .{ .quotient = .{ .divisor = divisor, .numerator = switch (a) {
                    .integer => .{ .integer = try asInt(a) },
                    .symbol => sym: {
                        const fx = self.effects orelse return error.InvalidDivisionOperand;
                        if (!fx.exactUnsigned(a)) return error.InvalidDivisionOperand;
                        break :sym .{ .symbol = a.symbol };
                    },
                    else => return error.InvalidDivisionOperand,
                } } };
            }
            if (a == .boolean and b == .boolean and (op == .eq or op == .ne)) {
                return .{ .boolean = (a.boolean == b.boolean) == (op == .eq) };
            }
            if (a != .integer or b != .integer) {
                if (self.effects) |fx| return fx.binary(op, a, b);
                return error.UnsupportedArithmetic;
            }
            const lhs = try asInt(a);
            const rhs = try asInt(b);
            return switch (op) {
                .add => .{ .integer = try boundedInt(lhs + rhs) },
                .sub => .{ .integer = try boundedInt(lhs - rhs) },
                .mul => blk: {
                    const product, const overflow = @mulWithOverflow(lhs, rhs);
                    if (overflow != 0) return error.ExpectedBoundedInteger;
                    break :blk .{ .integer = try boundedInt(product) };
                },
                .mod => if (rhs > 0) .{ .integer = @mod(lhs, rhs) } else error.UnsupportedArithmetic,
                .idiv => if (rhs > 0) .{ .integer = @divFloor(lhs, rhs) } else error.UnsupportedArithmetic,
                .eq => .{ .boolean = lhs == rhs },
                .ne => .{ .boolean = lhs != rhs },
                .lt => .{ .boolean = lhs < rhs },
                .le => .{ .boolean = lhs <= rhs },
                .gt => .{ .boolean = lhs > rhs },
                .ge => .{ .boolean = lhs >= rhs },
                else => error.UnsupportedArithmetic,
            };
        }

        fn evalOperands(self: *Self, nodes: []const *ast.Expr) anyerror!void {
            const start = self.operands.items.len;
            try self.operands.ensureUnusedCapacity(self.gpa, nodes.len);
            // Reserve the whole range before recursion: nested calls can push
            // scratch above it but cannot consume its capacity. A nested call
            // can still relocate the buffer, so reacquire it after expr.
            self.operands.items.len = start + nodes.len;
            for (nodes, start..) |node, i| {
                const value = try self.expr(node);
                self.operands.items[i] = value;
            }
        }

        fn bind(self: *Self, names: []const ast.TypedName, args: []const Val) !void {
            if (names.len != args.len) return error.UnsupportedArity;
            for (names, args) |name, value| {
                if (name.attrib != .none) return error.UnsupportedBinding;
                _ = try self.declare(name.name, value, true);
            }
        }

        fn invoke(self: *Self, function: Val, args: []const Val) anyerror!Val {
            if (function == .builtin) switch (function.builtin) {
                .assertion => {
                    if (args.len != 1 or args[0] != .boolean or !args[0].boolean) return error.UnprovenAssertion;
                    return args[0];
                },
                .tonumber => {
                    if (args.len != 1 or !isBuiltin(args[0], .first)) return error.ExpectedFirstArgument;
                    return .{ .builtin = .input };
                },
                .floor => {
                    if (args.len != 1 or args[0] != .quotient) return error.UnsupportedFloor;
                    const q = args[0].quotient;
                    const numerator: Val = switch (q.numerator) {
                        .integer => |n| .{ .integer = n },
                        .symbol => |s| .{ .symbol = s },
                    };
                    return self.binary(.idiv, numerator, .{ .integer = q.divisor });
                },
                else => return error.UnknownCall,
            };
            if (function != .closure) return error.UnknownCall;
            if (self.depth >= max_call_depth) return error.CallDepthExceeded;
            const closure = function.closure;
            const mark = self.declarations.items.len;
            self.depth += 1;
            self.frame().closure = closure;
            defer {
                self.leave(mark);
                self.frame().locals.clearRetainingCapacity();
                self.frame().closure = null;
                self.depth -= 1;
            }
            // Arguments are no longer borrowed once bound; run may reallocate
            // the shared operand buffer while evaluating expressions in the body.
            try self.bind(closure.body.params, args);
            return (try self.run(closure.body.body)) orelse error.ExpectedReturn;
        }

        pub fn expr(self: *Self, node: *const ast.Expr) anyerror!Val {
            try self.tick();
            switch (node.data) {
                .int => |n| return .{ .integer = try boundedInt(n) },
                .bool => |b| return .{ .boolean = b },
                .name => |name| return (self.lookup(name) orelse return error.UnboundName).value,
                .paren => |inner| return self.expr(inner),
                .field => |f| {
                    if (!isBuiltin(try self.expr(f.obj), .math) or !std.mem.eql(u8, f.name, "floor")) return error.UnknownField;
                    return .{ .builtin = .floor };
                },
                .table => |fields| {
                    if (self.effects != null or fields.len > max_items) return error.UnsupportedTable;
                    const arena = self.arena.allocator();
                    const values = try arena.alloc(i64, fields.len);
                    for (fields, values) |field, *value| {
                        if (field != .positional) return error.UnsupportedTable;
                        value.* = try asInt(try self.expr(field.positional));
                    }
                    const table = try arena.create(Table);
                    table.* = .{ .storage = values, .len = fields.len };
                    return .{ .table = table };
                },
                .index => |ix| {
                    const object = try self.expr(ix.obj);
                    const key = try asInt(try self.expr(ix.key));
                    if (isBuiltin(object, .arg) and key == 1) return .{ .builtin = .first };
                    if (object != .table or key < 1 or key > object.table.len) return error.MissingDenseLane;
                    const i: usize = @intCast(key - 1);
                    if (self.effects) |fx| return fx.read(object.table, i);
                    return .{ .integer = object.table.storage[i] };
                },
                .unary => |u| {
                    const value = try self.expr(u.operand);
                    return switch (u.op) {
                        .neg => .{ .integer = -(try asInt(value)) },
                        .len => if (value == .table) .{ .integer = @intCast(value.table.len) } else error.UnsupportedUnary,
                        .not => if (value == .boolean) .{ .boolean = !value.boolean } else error.UnsupportedUnary,
                        .bnot => error.UnsupportedUnary,
                    };
                },
                .binary => |b| {
                    const a = try self.expr(b.lhs);
                    if (b.op == .and_ or b.op == .or_) {
                        // The caller's input contract guarantees tonumber(arg[1])
                        // succeeds, so this common default arm is unreachable.
                        if (isBuiltin(a, .input) or isBuiltin(a, .arg)) {
                            return if (b.op == .and_) self.expr(b.rhs) else a;
                        }
                        if (a != .boolean) return error.UnprovenCondition;
                        return if (a.boolean == (b.op == .and_)) self.expr(b.rhs) else a;
                    }
                    return self.binary(b.op, a, try self.expr(b.rhs));
                },
                .call => |call| {
                    const callee = try self.expr(call.callee);
                    const mark = self.operands.items.len;
                    defer self.operands.shrinkRetainingCapacity(mark);
                    try self.evalOperands(call.args);
                    return self.invoke(callee, self.operands.items[mark..]);
                },
                else => return error.UnsupportedExpression,
            }
        }

        /// Execute in the current scope. Top-level declarations remain visible
        /// to lookup/expr when this returns.
        pub fn block(self: *Self, body: ast.Block) anyerror!void {
            if (try self.run(body) != null) return error.UnsupportedReturn;
        }

        /// Execute one isolated iteration with the caller's symbolic control
        /// value. A real loop's iteration variable is immutable here too.
        pub fn loopBody(self: *Self, name: []const u8, value: Val, body: ast.Block) anyerror!void {
            if (try self.iteration(name, value, body) != null) return error.UnsupportedReturn;
        }

        fn nested(self: *Self, body: ast.Block) anyerror!?Val {
            const mark = self.declarations.items.len;
            defer self.leave(mark);
            return self.run(body);
        }

        fn iteration(self: *Self, name: []const u8, value: Val, body: ast.Block) anyerror!?Val {
            const mark = self.declarations.items.len;
            defer self.leave(mark);
            _ = try self.declare(name, value, false);
            return self.run(body);
        }

        fn run(self: *Self, body: ast.Block) anyerror!?Val {
            for (body) |node| {
                try self.tick();
                switch (node.data) {
                    .local_function => |decl| try self.makeClosure(decl.name, decl.body),
                    .local => |local| {
                        const mark = self.operands.items.len;
                        defer self.operands.shrinkRetainingCapacity(mark);
                        try self.evalOperands(local.values);
                        try self.bind(local.names, self.operands.items[mark..]);
                    },
                    .call => |call| _ = try self.expr(call),
                    .return_ => |values| {
                        if (self.depth == 0 or values.len != 1) return error.UnsupportedReturn;
                        return try self.expr(values[0]);
                    },
                    .if_ => |branching| {
                        const selected: ast.Block = select: {
                            for (branching.branches) |branch| {
                                const cond = try self.expr(branch.cond);
                                if (cond != .boolean) return error.UnprovenCondition;
                                if (cond.boolean) break :select branch.body;
                            }
                            break :select branching.else_body orelse &.{};
                        };
                        if (try self.nested(selected)) |returned| return returned;
                    },
                    .numeric_for => |loop| {
                        var i = try asInt(try self.expr(loop.start));
                        const stop = try asInt(try self.expr(loop.stop));
                        if (loop.step != null or std.mem.eql(u8, loop.name, "_ENV") or stop - i >= max_items) return error.UnboundedLoop;
                        while (i <= stop) : (i += 1) {
                            try self.tick();
                            if (try self.iteration(loop.name, .{ .integer = i }, loop.body)) |returned| return returned;
                        }
                    },
                    .assign => |assign| {
                        if (assign.targets.len != 1 or assign.values.len != 1) return error.ParallelAssignment;
                        switch (assign.targets[0].data) {
                            .name => |name| {
                                const cell = self.lookup(name) orelse return error.InvalidAssignment;
                                if (!cell.mutable) return error.InvalidAssignment;
                                const value = try self.expr(assign.values[0]);
                                if (self.effects) |fx| try fx.assign(cell, value);
                                cell.value = value;
                            },
                            .index => |ix| {
                                const object = try self.expr(ix.obj);
                                const key = try asInt(try self.expr(ix.key));
                                const value = try self.expr(assign.values[0]);
                                if (object != .table or key < 1 or key > max_items or key > object.table.len + 1) return error.NonDenseStore;
                                const i: usize = @intCast(key - 1);
                                if (self.effects) |fx| {
                                    try fx.write(object.table, i, value);
                                } else {
                                    try object.table.put(self.arena.allocator(), i, try asInt(value));
                                }
                            },
                            else => return error.UnsupportedStore,
                        }
                    },
                    else => return error.UnsupportedStatement,
                }
            }
            return null;
        }
    };
}

const TestEffects = struct {
    pub const Symbol = enum { lane };
    const V = Value(Symbol);
    table: *Table,
    carry: *Cell(Symbol),
    reads: usize = 0,
    writes: usize = 0,
    assignments: usize = 0,
    write_value: ?i64 = null,

    pub fn read(self: *@This(), table: *Table, i: usize) !V {
        if (table != self.table or i != 0) return error.BadRead;
        self.reads += 1;
        return .{ .symbol = .lane };
    }

    pub fn write(self: *@This(), table: *Table, i: usize, value: V) !void {
        if (table != self.table or i != 0 or value != .integer) return error.BadWrite;
        self.writes += 1;
        self.write_value = value.integer;
    }

    pub fn assign(self: *@This(), cell: *Cell(Symbol), _: V) !void {
        if (cell == self.carry) self.assignments += 1;
    }

    pub fn binary(_: *@This(), op: ast.BinaryOp, a: V, b: V) !V {
        if (op != .idiv or a != .symbol or b != .integer or b.integer != 4) return error.BadSymbolicOperation;
        return .{ .integer = 42 };
    }

    pub fn exactUnsigned(_: *@This(), value: V) bool {
        return value == .symbol;
    }
};
const TestEval = Evaluator(TestEffects);
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const test_gpa = std.testing.allocator;

fn expectExecError(source: [:0]const u8, err: anyerror) !void {
    var tree = try parse(test_gpa, source);
    defer tree.deinit();
    var vm = try TestEval.init(test_gpa);
    defer vm.deinit();
    try expectError(err, vm.block(tree.root));
}

test "source evaluator validates the whole chunk with the production frontend" {
    try expectError(error.InvalidSource, parse(test_gpa, ""));
    try expectError(error.InvalidSource, parse(test_gpa, "local x = 1\x00local y = 2"));
    var too_big: [max_source + 1:0]u8 = undefined;
    @memset(too_big[0..too_big.len], 32);
    too_big[too_big.len] = 0;
    try expectError(error.InvalidSource, parse(test_gpa, &too_big));
    try expectError(error.InvalidSource, parse(test_gpa, "if false then local = 1 end"));
    try expectError(error.InvalidSource, parse(test_gpa, "if false then break end"));
    try expectError(error.InvalidSource, parse(test_gpa, "if false then local x <const> = 1; x = 2 end"));
}

test "source evaluator uses stable lexical cells across rebindings, escaping closures and recursion" {
    const source =
        \\local x = 1
        \\local function add(n)
        \\    x = x + n
        \\    return x
        \\end
        \\local x, old = 20, x
        \\local function triangular(n)
        \\    if n == 0 then return 0 end
        \\    return n + triangular(n - 1)
        \\end
        \\local function make(n)
        \\    local function call(delta)
        \\        n = n + delta
        \\        return n
        \\    end
        \\    return call
        \\end
        \\local a, b = make(3), make(30)
        \\local out = {}
        \\for i = 1, 3 do
        \\    local x, y = i, x
        \\    out[i] = add(triangular(x)) + a(1) + b(2) + y + old
        \\end
        \\assert(out[1] == 59 and out[2] == 65 and out[3] == 74 and x == 20)
        \\assert(true or missing())
        \\assert(not (false and missing()))
    ;
    var tree = try parse(test_gpa, source);
    defer tree.deinit();
    var vm = try TestEval.init(test_gpa);
    defer vm.deinit();
    try vm.block(tree.root);
    try expect(vm.lookup("i") == null);
    try expect(vm.lookup("y") == null);
}

test "source evaluator admits only proven bounded operations" {
    try expectExecError("local x = (9007199254740991 * 9007199254740991)", error.ExpectedBoundedInteger);
    try expectExecError("local x = 9007199254740991 + 1", error.ExpectedBoundedInteger);
    try expectExecError("local x = 1 / 3", error.InexactDivisor);
    try expectExecError("local x = true / 2", error.InvalidDivisionOperand);
    try expectExecError("local x = 1 % 0", error.UnsupportedArithmetic);
    try expectExecError("local t = {1}; t[3] = 2", error.NonDenseStore);
    try expectExecError("local t = {1}; local x = t[0]", error.MissingDenseLane);
    try expectExecError("local t = {1}; local x = t[2]", error.MissingDenseLane);
    try expectExecError("local t = {a = 1}", error.UnsupportedTable);
    try expectExecError("local a, b = 1", error.UnsupportedArity);
    try expectExecError("local a, b = 1, 2; a, b = 3, 4", error.ParallelAssignment);
    try expectExecError("if 1 then end", error.UnprovenCondition);
    try expectExecError("print(2)", error.UnknownCall);
    try expectExecError("local function f() end; f()", error.ExpectedReturn);
}

test "source evaluator meters iteration, call depth and captures separately" {
    try expectExecError("for i = 1, 67 do end", error.UnboundedLoop);
    try expectExecError("for i = 1, 66 do for j = 1, 66 do for k = 1, 66 do end end end", error.StepBudgetExceeded);
    try expectExecError("local function f() return f() end; f()", error.CallDepthExceeded);
    try expectExecError("for i = 1, 66 do for j = 1, 66 do local function f() return i + j end end end", error.CaptureBudgetExceeded);
}

test "source evaluator freezes hidden captures and routes symbolic effects" {
    const source =
        \\local x = 0
        \\local function change_hidden()
        \\    x = 1
        \\    return true
        \\end
        \\local x, t, carry = 0, { 17 }, 0
        \\local count = tonumber(arg[1]) or missing()
        \\assert(math.floor(-9 / 4) == -3 and -9 % 4 == 3)
        \\for left = count, 1, -1 do
        \\    local k = math.floor(t[1] / 4)
        \\    t[1] = k
        \\    carry = k
        \\end
        \\change_hidden()
    ;
    var tree = try parse(test_gpa, source);
    defer tree.deinit();
    var vm = try TestEval.init(test_gpa);
    defer vm.deinit();
    try vm.block(tree.root[0 .. tree.root.len - 2]);
    const carry = vm.lookup("carry").?;
    const table = vm.lookup("t").?.value.table;
    try vm.freezeExcept(carry);
    try expect(!vm.lookup("x").?.mutable);
    try expectError(error.InvalidAssignment, vm.block(tree.root[tree.root.len - 1 ..]));
    var fx: TestEffects = .{ .table = table, .carry = carry };
    vm.effects = &fx;
    const loop = tree.root[tree.root.len - 2].data.numeric_for;
    try expectEqual(Builtin.input, (try vm.expr(loop.start)).builtin);
    try vm.loopBody(loop.name, .{ .symbol = .lane }, loop.body);
    try expectEqual(@as(i64, 42), carry.value.integer);
    try expectEqual(@as(?i64, 42), fx.write_value);
    try expectEqual(@as(usize, 1), fx.reads);
    try expectEqual(@as(usize, 1), fx.writes);
    try expectEqual(@as(usize, 1), fx.assignments);
    try std.testing.expectEqualSlices(i64, &.{17}, table.items());
    try expect(vm.lookup("left") == null);
    try expect(vm.lookup("k") == null);
}
