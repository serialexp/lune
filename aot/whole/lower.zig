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

pub fn lower(out: *Output, p: *const bc.Proto, at: *usize) !void {
    const regs = try out.gpa.alloc(Fact, p.num_registers);
    defer out.gpa.free(regs);
    @memset(regs, .{ .constant = Value.nil() });
    var next: usize = 0;
    var fuel: usize = 50_000;
    while (next < p.code.len) {
        at.* = next;
        if (fuel == 0) return error.ProofBudget;
        fuel -= 1;
        const ins = p.code[next];
        next += 1;
        const a = ins.a;
        const b = ins.b;
        const c = ins.c;
        if (bc.arithFormOf(ins.op)) |form| {
            const x = try regs[b].known();
            const y = if (form.shape == .rr) try regs[c].known() else p.constants[c];
            regs[a] = .{ .constant = if (form.shape == .kr) try arithmetic(form.base, y, x) else try arithmetic(form.base, x, y) };
        } else if (bc.condBranchOf(ins, at.*)) |branch| {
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
            .halt, .ret => return,
            .load_nil => regs[a] = .{ .constant = Value.nil() },
            .load_bool => regs[a] = .{ .constant = Value.boolean(b != 0) },
            .load_const => regs[a] = .{ .constant = p.constants[b] },
            .load_int => regs[a] = .{ .constant = Value.int(ins.aux) },
            .move => regs[a] = regs[b],
            .neg => regs[a] = .{ .constant = try arith.neg(try regs[b].known()) },
            .not => regs[a] = .{ .constant = Value.boolean(!try regs[b].truth()) },
            .len => regs[a] = .{ .constant = Value.int(@intCast((string(try regs[b].known()) orelse return unsupported).cpLen())) },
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
                regs[a] = if (std.mem.eql(u8, name, "print")) .print else if (std.mem.eql(u8, name, "io")) .io else if (std.mem.eql(u8, name, "arg")) .arg else return unsupported;
            },
            .get_field => {
                if (regs[b] != .io or !std.mem.eql(u8, (string(p.constants[c]) orelse return unsupported).bytes(), "write")) return unsupported;
                regs[a] = .write;
            },
            .get_index => {
                const i = try regs[c].known();
                if (regs[b] != .arg or !i.isInt() or i.asInt() < 1 or i.asInt() > 65535) return unsupported;
                regs[a] = .{ .argument = @intCast(i.asInt()) };
            },
            .call => {
                if (c != 0 or b == bc.all_results or (regs[a] != .write and regs[a] != .print)) return unsupported;
                try output(out, regs[a + 1 ..][0..b], regs[a] == .print);
            },
            else => return unsupported,
        }
    }
    return error.MissingTerminator;
}
