//! Symbolic semantics for private big-endian buffers. The evaluator owns
//! bindings and control flow; nothing in this module depends on source names.
const std = @import("std");
const ast = @import("../src/ast.zig");
const eval = @import("source_eval.zig");
const ir = @import("packed_ir.zig");

pub const Loop = struct {
    program: ir.Program,
    wire: [66]u8 = @splat(0),
    checksum: u32,
    steps: usize,

    pub fn input(self: *const Loop) []const u8 {
        return self.wire[0 .. 2 + 4 * self.program.words];
    }
};

// Consecutive base-256 digits, MSB first. Reject permutations as soon as
// they're formed, rather than storing an expression tree per scalar lane.
const Bytes = struct { offset: u8, len: u8 = 1 };
const Word = struct { slot: u8, skipped: u8 = 0 };
const Digit = struct { slot: u8, index: u8 };
const Value = eval.Value(Effects.Symbol);
const Cell = eval.Cell(Effects.Symbol);
const Table = eval.Table;

fn sym(s: Effects.Symbol) Value {
    return .{ .symbol = s };
}

fn at(i: u8) Digit {
    return .{ .slot = (i - 2) / 4, .index = (i - 2) % 4 };
}

const Effects = struct {
    pub const Symbol = union(enum) {
        left,
        low,
        carry,
        bytes: Bytes,
        shift: Bytes,
        word: Word,
        digit: Digit,
        sum: u8,
        reduced: struct { slot: u8, modulus: u32 },
    };

    carry: *Cell,
    program: ir.Program = .{ .words = 0 },
    wire: ?*Table = null,
    values: ?*Table = null,
    out: ?*Table = null,
    defined: [16]bool = @splat(false),
    decoded: u8 = 0,
    encoded: u8 = 0,
    compared: [66]bool = @splat(false),
    modulus: ?u32 = null,

    pub fn read(self: *Effects, table: *Table, index: usize) !Value {
        if (index >= table.items().len) return error.OutOfBounds;
        const i: u8 = @intCast(index);
        if (table == self.wire) {
            if (i < 2) return .{ .integer = table.items()[i] };
            return sym(.{ .bytes = .{ .offset = i } });
        }
        if (table == self.values and self.defined[i]) return sym(.{ .word = .{ .slot = i } });
        if (table == self.out and i < self.encoded) {
            if (i < 2) return .{ .integer = self.wire.?.items()[i] };
            return sym(.{ .digit = at(i) });
        }
        return error.ReadBeforeDefinition;
    }

    pub fn write(self: *Effects, table: *Table, index: usize, v: Value) !void {
        const items = table.items();
        if (self.modulus != null or index >= items.len) return error.InvalidStore;
        const i: u8 = @intCast(index);
        if (self.wire == null) {
            if (v != .symbol or v.symbol != .low or i < 2) return error.InvalidPatch;
            for (items) |byte| if (byte < 0 or byte > 255) return error.NotBytes;
            const count = items[0] * 256 + items[1];
            if (count < 1 or count > 16 or items.len != 2 + count * 4) return error.InvalidExtent;
            self.wire = table;
            self.program.words = @intCast(count);
            return self.program.append(.{ .patch = i });
        }
        if (v == .symbol and v.symbol == .bytes) {
            if (self.values == null) self.values = table;
            if (table != self.values or table == self.wire or items.len != self.program.words or
                self.out != null or self.defined[i]) return error.InvalidDestination;
            const bytes = v.symbol.bytes;
            if (bytes.len != 4 or bytes.offset != 2 + 4 * i) return error.InvalidLane;
            self.defined[i] = true;
            self.decoded += 1;
            return self.program.append(.{ .decode = .{ .offset = bytes.offset, .slot = i } });
        }
        if (self.out == null) self.out = table;
        if (self.decoded != self.program.words or table != self.out or table == self.wire or
            table == self.values or items.len != self.wire.?.items().len or i != self.encoded) return error.InvalidOutput;
        if (i < 2) {
            if (v != .integer or v.integer != self.wire.?.items()[i]) return error.InvalidHeader;
            if (i == 1) try self.program.append(.{ .header = self.program.words });
        } else {
            const digit = at(i);
            if (v != .symbol or v.symbol != .digit or v.symbol.digit.slot != digit.slot or
                v.symbol.digit.index != digit.index) return error.InvalidDigit;
            if (digit.index == 3) try self.program.append(.{ .encode = .{ .slot = digit.slot, .offset = i - 3 } });
        }
        self.encoded += 1;
    }

    pub fn exactUnsigned(_: *Effects, v: Value) bool {
        return v == .symbol and v.symbol == .word;
    }

    pub fn binary(self: *Effects, op: ast.BinaryOp, lhs: Value, rhs: Value) !Value {
        if (lhs != .symbol) return error.UnsupportedArithmetic;
        const a = lhs.symbol;
        switch (op) {
            .mod => if (rhs == .integer) {
                const n = rhs.integer;
                if (n == 256 and a == .left) return sym(.low);
                if (n == 256 and a == .word) return sym(.{ .digit = .{ .slot = a.word.slot, .index = 3 - a.word.skipped } });
                if (a == .sum and n > 1 and n < 1 << 32) return sym(.{ .reduced = .{ .slot = a.sum, .modulus = @intCast(n) } });
            },
            .mul => if (a == .bytes and a.bytes.len < 4 and rhs == .integer and rhs.integer == 256) {
                return sym(.{ .shift = a.bytes });
            },
            .add => if (rhs == .symbol) {
                const b = rhs.symbol;
                if (a == .shift and b == .bytes and b.bytes.len == 1 and b.bytes.offset == a.shift.offset + a.shift.len)
                    return sym(.{ .bytes = .{ .offset = a.shift.offset, .len = a.shift.len + 1 } });
                if (a == .carry and b == .word and b.word.skipped == 0) return sym(.{ .sum = b.word.slot });
            },
            .idiv => if (a == .word and a.word.skipped == 0 and rhs == .integer) {
                const slot = a.word.slot;
                return switch (rhs.integer) {
                    256, 65536 => sym(.{ .word = .{ .slot = slot, .skipped = if (rhs.integer == 256) 1 else 2 } }),
                    16777216 => sym(.{ .digit = .{ .slot = slot, .index = 0 } }),
                    else => error.InvalidShift,
                };
            },
            .eq, .ne => if (rhs == .symbol) {
                const b = rhs.symbol;
                const src, const dst = if (a == .bytes) .{ a, b } else .{ b, a };
                if (src != .bytes or src.bytes.len != 1 or dst != .digit or
                    src.bytes.offset != 2 + 4 * dst.digit.slot + dst.digit.index) return error.UnprovenEquality;
                self.compared[src.bytes.offset] = true;
                return .{ .boolean = op == .eq };
            },
            else => {},
        }
        return error.UnsupportedArithmetic;
    }

    pub fn assign(self: *Effects, cell: *Cell, value: Value) !void {
        if (cell != self.carry) return;
        if (self.modulus != null or value != .symbol or value.symbol != .reduced or self.wire == null or
            self.encoded != self.wire.?.items().len) return error.InvalidCarry;
        for (self.compared[2..self.encoded]) |equal| if (!equal) return error.IncompleteComparison;
        const update = value.symbol.reduced;
        try self.program.append(.{ .require_equal = self.encoded });
        try self.program.append(.{ .accumulate = .{ .slot = update.slot, .modulus = update.modulus } });
        self.modulus = update.modulus;
    }
};

/// The only dynamic input is a positive u32 countdown. All scratch values,
/// including lexical cells, die before the returned program leaves this call.
pub fn derive(gpa: std.mem.Allocator, source: [:0]const u8) !Loop {
    var tree = try eval.parse(gpa, source);
    defer tree.deinit();
    const root = tree.root;
    if (root.len < 2 or root[root.len - 2].data != .numeric_for or root[root.len - 1].data != .call) return error.ExpectedCountdown;
    var vm = try eval.Evaluator(Effects).init(gpa);
    defer vm.deinit();
    try vm.block(root[0 .. root.len - 2]);
    const loop = root[root.len - 2].data.numeric_for;
    const start = try vm.expr(loop.start);
    const stop = try vm.expr(loop.stop);
    const step = try vm.expr(loop.step orelse return error.ExpectedCountdown);
    if (start != .builtin or start.builtin != .input or stop != .integer or stop.integer != 1 or
        step != .integer or step.integer != -1 or std.mem.eql(u8, loop.name, "_ENV")) return error.ExpectedCountdown;
    const stmt = root[root.len - 1].data.call;
    if (stmt.data != .call) return error.InvalidOutput;
    const call = stmt.data.call;
    if (call.callee.data != .name or call.args.len != 1 or call.args[0].data != .name) return error.InvalidOutput;
    const printer = try vm.expr(call.callee);
    if (printer != .builtin or printer.builtin != .output) return error.InvalidOutput;
    const carry = vm.lookup(call.args[0].data.name) orelse return error.InvalidCarry;
    if (!carry.mutable or carry.value != .integer or carry.value.integer < 0) return error.InvalidCarry;
    const initial = carry.value.integer;
    try vm.freezeExcept(carry);
    carry.value = sym(.carry);
    var fx = Effects{ .carry = carry };
    vm.effects = &fx;
    try vm.loopBody(loop.name, sym(.left), loop.body);
    if (initial >= (fx.modulus orelse return error.InvalidCarry)) return error.InvalidCarry;
    try fx.program.validate();
    var result = Loop{ .program = fx.program, .checksum = @intCast(initial), .steps = vm.steps };
    for (fx.wire.?.items(), 0..) |byte, i| result.wire[i] = @intCast(byte);
    return result;
}
