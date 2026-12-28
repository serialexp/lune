//! Native CFG emission. The process stack is the argument base, with a
//! bounded private spill frame and scratch for leaf outputs below it.
const std = @import("std");
const x = @import("../../src/x64.zig");
const ir = @import("ir.zig");
const V = @import("machine.zig").ValueCode;
const Label = x.Label;
const Asm = x.Assembler;
const Literal = struct { label: Label, bytes: []const u8 };
const Code = struct {
    a: *Asm,
    v: V,
    labels: []Label,
    write: Label,
    fail: Label,
    parse: Label,
    decimal: Label,
    has_parse: bool = false,
    has_decimal: bool = false,
    pool: std.ArrayList(Literal) = .empty,
    fn call(self: *Code, l: Label) !void {
        try self.a.code.append(self.a.gpa, 0xe8);
        try self.a.recordFixup(l);
    }
    fn literal(self: *Code, s: []const u8) !void {
        if (s.len == 0) return;
        const a = self.a;
        const l = try a.label();
        try self.pool.append(a.gpa, .{ .label = l, .bytes = s });
        try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x35 });
        try a.recordFixup(l);
        try a.movRegImm32(.rdx, @intCast(s.len));
        try self.call(self.write);
    }
    fn argument(self: *Code, i: u16, parse: ?ir.Id) !void {
        const a = self.a;
        const none = try a.label();
        const done = try a.label();
        try a.cmpQwordMemImm32(.rbp, 0, i);
        try a.jcc(.be, none);
        try a.movRegMem(.rdi, .rbp, 8 + 8 * @as(i32, i));
        if (parse) |dst| {
            self.has_parse = true;
            try self.call(self.parse);
            try a.jmp(done);
            a.bind(none);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.rdx, .rdx);
            a.bind(done);
            try self.v.save(dst, .rax, .rdx);
        } else {
            try a.movRegReg(.rsi, .rdi);
            try a.movRegReg(.rdx, .rdi);
            const loop = try a.label();
            try a.subRegImm32(.rdx, 1);
            a.bind(loop);
            try a.addRegImm32(.rdx, 1);
            try a.cmpByteMemImm(.rdx, 0, 0);
            try a.jcc(.ne, loop);
            try a.subRegReg(.rdx, .rsi);
            try self.call(self.write);
            try a.jmp(done);
            a.bind(none);
            try self.literal("nil");
            a.bind(done);
        }
    }
    fn print(self: *Code, id: ir.Id, kind: ir.Kind) !void {
        const a = self.a;
        if (kind == .boolean) {
            const no = try a.label();
            const done = try a.label();
            try self.v.truth(id, false);
            try a.jcc(.e, no);
            try self.literal("true");
            try a.jmp(done);
            a.bind(no);
            try self.literal("false");
            a.bind(done);
            return;
        }
        if (kind != .int) return error.UnsupportedOutputType;
        self.has_decimal = true;
        try self.v.read(id, .rdi);
        try a.movRegReg(.rsi, .rsp);
        try a.addRegImm32(.rsi, 256);
        try a.xorRegReg(.rdx, .rdx);
        try self.call(self.decimal);
        try a.movRegReg(.rsi, .rax);
        try a.movRegReg(.rdx, .rsp);
        try a.addRegImm32(.rdx, 256);
        try a.subRegReg(.rdx, .rax);
        try self.call(self.write);
    }
    fn op(self: *Code, ins: ir.Inst) !void {
        const a = self.a;
        const v = self.v;
        switch (ins) {
            .fold => |f| try @import("recurrence.zig").emit(v, f),
            .copy => |c| {
                try v.load(c.src, .rax, .r8);
                try v.save(c.dst, .rax, .r8);
            },
            .binary => |b| {
                try v.binary(b.op, b.x, b.y, self.fail);
                try v.save(b.dst, .rax, .r8);
            },
            .parse => |p| try self.argument(p.index, p.dst),
            .text => |t| try self.literal(t),
            .argument => |i| try self.argument(i, null),
            .print => |p| try self.print(p.src, p.kind),
            .logical_not => |n| {
                try v.truth(n.src, false);
                try v.boolean(.e);
                try v.write(n.dst, .rax);
                try v.tag(n.dst, 3);
            },
            .array => |t| {
                if (t.size == 0) return error.UnprovedTableExtent;
                try a.movRegReg(.rax, .rsp);
                try a.subRegImm32(.rax, @intCast(t.size * 16 + 16));
                try a.movRegReg(.rsp, .rax);
                try a.subRegImm32(.rsp, 256);
                try a.movMemImm32(.rax, 0, 0);
                try a.movMemImm32(.rax, 8, @intCast(t.size));
                try v.write(t.dst, .rax);
                try v.tag(t.dst, 4);
            },
            .len => |l| {
                try v.read(l.table, .rcx);
                try a.movRegMem(.rax, .rcx, 0);
                try v.write(l.dst, .rax);
                try v.tag(l.dst, 1);
            },
            .store => |s| {
                try v.read(s.table, .r10);
                try v.load(s.index, .rcx, .r9);
                try v.load(s.value, .rax, .r8);
                try a.cmpRegImm32(.rcx, 1);
                try a.jcc(.l, self.fail);
                try a.cmpRegMem(.rcx, .r10, 8);
                try a.jcc(.g, self.fail);
                const old = try a.label();
                try a.cmpRegMem(.rcx, .r10, 0);
                try a.jcc(.le, old);
                try a.movMemReg(.r10, 0, .rcx);
                a.bind(old);
                try a.shlRegImm8(.rcx, 4);
                try a.addRegReg(.r10, .rcx);
                try a.movMemReg(.r10, 0, .rax);
                try a.movMemReg(.r10, 8, .r8);
            },
            .load => |l| {
                try v.read(l.table, .r10);
                try v.load(l.index, .rcx, .r9);
                try a.cmpRegImm32(.rcx, 1);
                try a.jcc(.l, self.fail);
                try a.cmpRegMem(.rcx, .r10, 0);
                try a.jcc(.g, self.fail);
                try a.shlRegImm8(.rcx, 4);
                try a.addRegReg(.r10, .rcx);
                try a.movRegMem(.rax, .r10, 0);
                try a.movRegMem(.r8, .r10, 8);
                try v.save(l.dst, .rax, .r8);
            },
        }
    }
    fn term(self: *Code, t: ir.Term, next: usize) !void {
        const a = self.a;
        const v = self.v;
        switch (t) {
            .exit => try exit(a, 0),
            .unreachable_block => {},
            .jump => |j| if (j != next) try a.jmp(self.labels[j]),
            .branch => |b| {
                switch (b.condition) {
                    .compare => |c| {
                        try v.binary(c.op, c.x, c.y, self.fail);
                        try a.cmpRegImm32(.rax, 0);
                    },
                    .truth => |id| try v.truth(id, false),
                    .present => |id| try v.truth(id, true),
                }
                if (b.yes == next) try a.jcc(.e, self.labels[b.no]) else {
                    try a.jcc(.ne, self.labels[b.yes]);
                    if (b.no != next) try a.jmp(self.labels[b.no]);
                }
            },
            .counted => |c| {
                const r = c.base;
                const done = self.labels[c.done];
                const descend = try a.label();
                const within = try a.label();
                const integer = try a.label();
                const check = try a.label();
                try v.load(.{ .reg = r }, .rax, .r8);
                try v.load(.{ .reg = r + 2 }, .rcx, .r9);
                try a.cmpRegImm32(.r8, 2);
                try a.jcc(.e, check);
                try a.cmpRegImm32(.r9, 2);
                try a.jcc(.ne, integer);
                a.bind(check);
                try v.number(.rax, .r8, x.xmm0);
                try v.number(.rcx, .r9, x.xmm1);
                try a.xorpdRegReg(x.xmm2, x.xmm2);
                try a.ucomisdRegReg(x.xmm1, x.xmm2);
                try a.jcc(.e, self.fail);
                if (c.advance) try a.addsdRegReg(x.xmm0, x.xmm1);
                try a.movqRegXmm(.rax, x.xmm0);
                try a.movRegImm32(.r8, 2);
                const compare = try a.label();
                try a.jmp(compare);
                a.bind(integer);
                try a.cmpRegImm32(.rcx, 0);
                try a.jcc(.e, self.fail);
                if (c.advance) {
                    try a.addRegReg(.rax, .rcx);
                    try a.jcc(.o, done);
                }
                a.bind(compare);
                try v.save(r, .rax, .r8);
                try a.cmpRegImm32(.rcx, 0);
                try a.jcc(.l, descend);
                try v.binary(.le, .{ .reg = r }, .{ .reg = r + 1 }, self.fail);
                try a.jmp(within);
                a.bind(descend);
                try v.binary(.ge, .{ .reg = r }, .{ .reg = r + 1 }, self.fail);
                a.bind(within);
                try a.cmpRegImm32(.rax, 0);
                try a.jcc(.e, done);
                try v.load(.{ .reg = r }, .rax, .r8);
                try v.save(r + 3, .rax, .r8);
                if (c.body != next) try a.jmp(self.labels[c.body]);
            },
        }
    }
};
fn exit(a: *Asm, status: u32) !void {
    try a.movRegImm32(.rdi, status);
    try a.movRegImm32(.rax, 60);
    try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
}
pub fn emit(gpa: std.mem.Allocator, g: *ir.Graph) ![]u8 {
    var a = Asm.init(gpa);
    defer a.deinit();
    try @import("startup.zig").emit(&a);
    const homes = try @import("allocation.zig").Homes.init(g);
    var c = Code{ .a = &a, .v = .{ .a = &a, .homes = homes.physical }, .labels = try g.arena.alloc(Label, g.blocks.items.len), .write = try a.label(), .fail = try a.label(), .parse = try a.label(), .decimal = try a.label() };
    defer c.pool.deinit(gpa);
    for (c.labels) |*l| l.* = try a.label();
    try a.movRegReg(.rbp, .rsp);
    try a.subRegImm32(.rsp, @intCast(g.count * 16 + 256));
    for (g.blocks.items, 0..) |block, i| {
        a.bind(c.labels[i]);
        for (g.ops.items[block.first..block.end]) |ins| try c.op(ins);
        try c.term(block.term, i + 1);
    }
    a.bind(c.fail);
    try exit(&a, 1);
    a.bind(c.write);
    const done = try a.label();
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, done);
    const retry = try a.label();
    a.bind(retry);
    try a.movRegImm32(.rdi, 1);
    try a.movRegImm32(.rax, 1);
    try a.code.appendSlice(gpa, &.{ 0x0f, 0x05 });
    try a.cmpRegImm32(.rax, -4);
    try a.jcc(.e, retry);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.le, c.fail);
    try a.addRegReg(.rsi, .rax);
    try a.subRegReg(.rdx, .rax);
    try a.jcc(.ne, retry);
    a.bind(done);
    try a.ret();
    for (c.pool.items) |t| {
        a.bind(t.label);
        try a.code.appendSlice(gpa, t.bytes);
    }
    if (c.has_parse) {
        a.bind(c.parse);
        try a.code.appendSlice(gpa, @embedFile("number-leaf"));
    }
    if (c.has_decimal) {
        a.bind(c.decimal);
        try a.code.appendSlice(gpa, @embedFile("decimal-leaf"));
    }
    try a.resolve();
    return a.code.toOwnedSlice(gpa);
}
