//! Static propagation over canonical, validated Mahina instructions. The only
//! residual effects today are stdout bytes and reads of process arguments.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const arith = @import("../../src/arith.zig");
const render = @import("../../src/io.zig");
const Output = @import("output.zig").Output;
const unsupported = error.UnsupportedOperation;

const Fact = union(enum) {
    constant: Value,
    arg,
    argument: u16,
    closure: *const bc.Proto,
    table: *Table,
    tonumber,
    io,
    write,
    print,

    fn known(self: Fact) !Value {
        return if (self == .constant) self.constant else unsupported;
    }
    fn truth(self: Fact) !bool {
        return switch (self) {
            .constant => |v| v.isTruthy(),
            .argument => unsupported,
            else => true,
        };
    }
};

// Only dense non-nil prefixes have a proved length.
const Table = struct {
    items: std.ArrayList(Fact) = .empty,

    fn put(self: *Table, gpa: std.mem.Allocator, key: i64, value: Fact) !void {
        if (key < 1 or key > self.items.items.len + 1 or value == .argument or
            (value == .constant and value.constant.isNil())) return unsupported;
        const i: usize = @intCast(key - 1);
        if (i == self.items.items.len) try self.items.append(gpa, value) else self.items.items[i] = value;
    }
};

fn string(v: Value) ?*String {
    if (!v.isHeap() or v.heapType() != .string) return null;
    return String.fromHeader(v.asHeap());
}

fn output(out: *Output, args: []const Fact, print: bool) !void {
    for (args, 0..) |arg, i| {
        if (print and i != 0) try out.literal("\t");
        if (print and arg == .argument) {
            try out.argument(arg.argument);
            continue;
        }
        const v = try arg.known();
        if (string(v)) |s| {
            try out.literal(s.bytes());
        } else {
            if (v.isHeap() or (!print and !v.isNumber())) return unsupported;
            var buf: [64]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try render.writeValue(&w, v);
            try out.literal(w.buffered());
        }
    }
    if (print) try out.literal("\n");
}

fn arithmetic(op: bc.OpCode, x: Value, y: Value) !Value {
    if (!x.isNumber() or !y.isNumber()) return unsupported;
    return switch (op) {
        .add => arith.add(x, y),
        .sub => arith.sub(x, y),
        .mul => arith.mul(x, y),
        .div => arith.div(x, y),
        .idiv => arith.floorDiv(x, y),
        .mod => arith.mod(x, y),
        .pow => arith.pow(x, y),
        .band => arith.band(x, y),
        .bor => arith.bor(x, y),
        .bxor => arith.bxor(x, y),
        .shl => arith.shl(x, y),
        .shr => arith.shr(x, y),
        .sar => arith.sar(x, y),
        else => unsupported,
    };
}

fn compare(rel: bc.CmpRel, x: Value, y: Value) !bool {
    return switch (rel) {
        .eq => arith.eq(x, y),
        .lt => arith.lt(x, y),
        .le => arith.le(x, y),
        .gt => arith.lt(y, x),
        .ge => arith.le(y, x),
    };
}

fn target(next: usize, delta: i32) usize {
    return @intCast(@as(i64, @intCast(next)) + delta);
}

pub const Location = struct { proto: *const bc.Proto, pc: usize = 0 };
const State = struct {
    arena: std.mem.Allocator,
    at: *Location,
    fuel: usize = 50_000,
    frames: [32][]Fact = @splat(&.{}),
};

pub fn lower(out: *Output, p: *const bc.Proto, at: *Location) !void {
    var arena = std.heap.ArenaAllocator.init(out.gpa);
    defer arena.deinit();
    var state = State{ .arena = arena.allocator(), .at = at };
    _ = try frame(&state, out, p, &.{}, 0);
}

fn frame(state: *State, out: *Output, p: *const bc.Proto, args: []const Fact, depth: usize) anyerror!?Fact {
    if (depth == state.frames.len or p.num_registers > state.fuel) return error.ProofBudget;
    state.fuel -= p.num_registers;
    const slots = &state.frames[depth];
    if (slots.len < p.num_registers) slots.* = try state.arena.alloc(Fact, @max(p.num_registers, slots.len * 2));
    const regs = slots.*[0..p.num_registers];
    @memset(regs, .{ .constant = Value.nil() });
    const fixed = @min(args.len, p.num_params);
    @memcpy(regs[0..fixed], args[0..fixed]);
    var next: usize = 0;
    var top: ?usize = null;
    while (next < p.code.len) {
        state.at.* = .{ .proto = p, .pc = next };
        if (state.fuel == 0) return error.ProofBudget;
        state.fuel -= 1;
        const ins = p.code[next];
        next += 1;
        const a = ins.a;
        const b = ins.b;
        const c = ins.c;
        if (bc.arithFormOf(ins.op)) |form| {
            const x = try regs[b].known();
            const y = if (form.shape == .rr) try regs[c].known() else p.constants[c];
            regs[a] = .{ .constant = if (form.shape == .kr) try arithmetic(form.base, y, x) else try arithmetic(form.base, x, y) };
        } else if (bc.condBranchOf(ins, next - 1)) |branch| {
            const holds = switch (branch.cond) {
                .truthy => try regs[a].truth(),
                .not_nil => !(try regs[a].known()).isNil(),
                .compare => try compare(bc.cmpBranchOf(ins.op).?.rel, try regs[b].known(), bc.cmpConstant(ins, p) orelse try regs[c].known()),
            };
            if (branch.jumpsOn(holds)) next = @intCast(branch.target);
        } else if (bc.eqFormOf(ins.op)) |form| {
            const equal = arith.eq(try regs[b].known(), bc.eqConstant(ins, p) orelse try regs[c].known());
            regs[a] = .{ .constant = Value.boolean(equal != form.negate) };
        } else switch (ins.op) {
            .halt => return null,
            .ret => {
                if (depth == 0 or b == 0) return null;
                if (b != 1) return unsupported;
                return regs[a];
            },
            .closure => {
                const child = p.protos[b];
                if (child.upvalues.len != 0 or child.is_vararg) return unsupported;
                regs[a] = .{ .closure = child };
            },
            .new_table => {
                const table = try state.arena.create(Table);
                table.* = .{};
                regs[a] = .{ .table = table };
            },
            .set_list => {
                if (regs[c] != .table or b == bc.all_results or b > state.fuel) return unsupported;
                state.fuel -= b;
                for (regs[a..][0..b], 0..) |v, i| try regs[c].table.put(state.arena, @as(i64, ins.aux) + @as(i64, @intCast(i)), v);
            },
            .set_index => {
                const key = try regs[b].known();
                if (regs[a] != .table or !key.isInt()) return unsupported;
                try regs[a].table.put(state.arena, key.asInt(), regs[c]);
            },
            .load_nil => regs[a] = .{ .constant = Value.nil() },
            .load_bool => regs[a] = .{ .constant = Value.boolean(b != 0) },
            .load_const => regs[a] = .{ .constant = p.constants[b] },
            .load_int => regs[a] = .{ .constant = Value.int(ins.aux) },
            .move => regs[a] = regs[b],
            .neg => regs[a] = .{ .constant = try arith.neg(try regs[b].known()) },
            .not => regs[a] = .{ .constant = Value.boolean(!try regs[b].truth()) },
            .len => {
                const size = if (regs[b] == .table) regs[b].table.items.items.len else (string(try regs[b].known()) orelse return unsupported).cpLen();
                regs[a] = .{ .constant = Value.int(@intCast(size)) };
            },
            .jmp => next = target(next, ins.aux),
            .loop => {},
            .for_prep, .for_loop => {
                var index = try regs[a].known();
                const stop = try regs[a + 1].known();
                const step = try regs[a + 2].known();
                if (!index.isInt() or !stop.isInt() or !step.isInt() or step.asInt() == 0) return unsupported;
                if (ins.op == .for_loop) {
                    const sum = @addWithOverflow(index.asInt(), step.asInt());
                    if (sum[1] != 0) continue;
                    index = Value.int(sum[0]);
                }
                if (arith.forWithin(index, stop, step)) {
                    regs[a] = .{ .constant = index };
                    regs[a + 3] = regs[a];
                    if (ins.op == .for_loop) next = target(next, ins.aux);
                } else if (ins.op == .for_prep) next = target(next, ins.aux) + 1;
            },
            .get_global => {
                const name = (string(p.constants[b]) orelse return unsupported).bytes();
                regs[a] = if (std.mem.eql(u8, name, "print")) .print else if (std.mem.eql(u8, name, "io")) .io else if (std.mem.eql(u8, name, "arg")) .arg else if (std.mem.eql(u8, name, "tonumber")) .tonumber else return unsupported;
            },
            .get_field => {
                if (regs[b] != .io or !std.mem.eql(u8, (string(p.constants[c]) orelse return unsupported).bytes(), "write")) return unsupported;
                regs[a] = .write;
            },
            .get_index => {
                const i = try regs[c].known();
                if (!i.isInt()) return unsupported;
                const k = i.asInt();
                if (regs[b] == .table) {
                    const items = regs[b].table.items.items;
                    regs[a] = if (k > 0 and k <= items.len) items[@intCast(k - 1)] else .{ .constant = Value.nil() };
                } else if (regs[b] == .arg and k >= 1 and k <= 65535) {
                    regs[a] = .{ .argument = @intCast(k) };
                } else return unsupported;
            },
            .call => {
                const end = if (b == bc.all_results) top orelse return unsupported else @as(usize, a) + 1 + b;
                top = null;
                const inputs = regs[a + 1 .. end];
                if (inputs.len > state.fuel) return error.ProofBudget;
                state.fuel -= inputs.len;
                const value: ?Fact = switch (regs[a]) {
                    .print, .write => blk: {
                        if (c != 0) return unsupported;
                        try output(out, inputs, regs[a] == .print);
                        try out.boundary(p.spans[next - 1].line);
                        break :blk null;
                    },
                    .tonumber => if (inputs.len == 1) .{ .constant = arith.toNumber(try inputs[0].known(), null) } else return unsupported,
                    .closure => |child| try frame(state, out, child, inputs, depth + 1),
                    else => return unsupported,
                };
                if (c == bc.all_results) {
                    top = @as(usize, a) + @intFromBool(value != null);
                    if (value) |v| regs[a] = v;
                } else if (c == 1) {
                    regs[a] = value orelse .{ .constant = Value.nil() };
                } else if (c != 0) return unsupported;
            },
            else => return unsupported,
        }
    }
    return error.MissingTerminator;
}
