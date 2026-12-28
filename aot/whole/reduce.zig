//! Integer reductions on private byte arrays. Storage uses value+1 to
//! preserve nil. Subtract one per byte before summing; weighted reductions
//! form four full-width products so both accumulation paths wrap as i64.
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
const enc = @import("../machine_x64.zig");
const vex = enc.vex;
const Id = ir.Id;
const Effect = struct { table: Id, carry: Id, weighted: bool };
const Sym = union(enum) { initial: Id, index, item, product, sum: struct { carry: Id, weighted: bool } };
fn derive(g: *const ir.Graph, id: usize) ?Effect {
    const blocks = g.blocks.items;
    if (blocks[id].term != .counted or g.count > 512) return null;
    const t = blocks[id].term.counted;
    if (t.advance or t.initial != 1 or t.step != 1 or t.done <= id + 1 or t.done >= blocks.len or t.done - id > 24) return null;
    const last = t.done - 1;
    if (blocks[last].term != .counted or blocks[last].term.counted.body != t.body or blocks[last].first != blocks[last].end) return null;
    var values: [512]Sym = undefined;
    for (values[0..g.count], 0..) |*v, i| v.* = .{ .initial = @intCast(i) };
    values[t.base + 3] = .index;
    var table: ?Id = null;
    var effect: ?Effect = null;
    for (blocks[t.body..last], t.body..) |b, i| {
        if (b.term != .jump or b.term.jump != i + 1) return null;
        for (g.ops.items[b.first..b.end]) |op| switch (op) {
            .copy => |c| {
                if (c.dst < t.base + 4 or c.src != .reg) return null;
                values[c.dst] = values[c.src.reg];
            },
            .load => |l| {
                if (table != null or l.table >= t.base or l.dst < t.base + 4 or l.index != .reg or values[l.index.reg] != .index) return null;
                const arr = g.ops.items[blocks[l.owner].first].array;
                if (!arr.bytes or !arr.dynamic) return null;
                values[l.dst] = .item;
                table = l.table;
            },
            .check_number => |c| {
                // A converged numeric carry check is a no-op; without a
                // proof only item/product checks are covered by this fold.
                if (!c.proven and values[c.src] != .item and values[c.src] != .product) return null;
            },
            .binary => |bin| {
                if (bin.x != .reg or bin.y != .reg) return null;
                const lhs = values[bin.x.reg];
                const rhs = values[bin.y.reg];
                if (bin.op == .mul and bin.dst >= t.base + 4 and ((lhs == .index and rhs == .item) or (lhs == .item and rhs == .index))) {
                    values[bin.dst] = .product;
                    continue;
                }
                if (bin.op != .add or effect != null or bin.dst >= t.base) return null;
                const carry = if (lhs == .initial) lhs else rhs;
                const term = if (lhs == .initial) rhs else lhs;
                if (carry != .initial or carry.initial != bin.dst or (term != .item and term != .product)) return null;
                effect = .{ .carry = bin.dst, .table = table orelse return null, .weighted = term == .product };
                values[bin.dst] = .{ .sum = .{ .carry = bin.dst, .weighted = term == .product } };
            },
            else => return null,
        };
    }
    return effect;
}
pub fn emit(g: *const ir.Graph, v: V, id: usize, labels: []const x.Label) !void {
    const e = derive(g, id) orelse return;
    const t = g.blocks.items[id].term.counted;
    const a = v.a;
    const slow = try a.label();
    const loop = try a.label();
    const tail = try a.label();
    const scalar = try a.label();
    const finish = try a.label();
    const indices = try a.label();
    const steps = try a.label();
    try a.cmpQwordMemImm32(.rbp, V.offset(t.base + 1) + 8, 1);
    try a.jcc(.ne, slow);
    try a.cmpQwordMemImm32(.rbp, V.offset(e.carry) + 8, 1);
    try a.jcc(.ne, slow);
    try v.read(t.base + 1, .rdx);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.le, labels[t.done]);
    try v.read(e.table, .r10);
    try a.cmpRegMem(.rdx, .r10, 0);
    try a.jcc(.g, slow);
    if (e.weighted) {
        try a.cmpRegImm32(.rdx, 2147483647);
        try a.jcc(.a, slow);
    }
    try a.movRegMem(.rdi, .r10, 16);
    try a.addRegImm32(.rdi, 1);
    try v.read(e.carry, .rax);
    const width: i32 = if (e.weighted) 4 else 32;
    try a.movRegReg(.rcx, .rdx);
    try a.andRegImm32(.rcx, -width);
    try a.andRegImm32(.rdx, width - 1);
    try a.movRegImm32(.r8, 1);
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, tail);
    try vex(a, 1, 1, false, true, 0xef, 0, 0, .{ .reg = 0 }); // zero
    try vex(a, 1, 1, false, true, 0xef, 1, 1, .{ .reg = 1 }); // accumulator
    try vex(a, 1, 1, false, true, 0x74, 2, 2, .{ .reg = 2 }); // all -1
    if (e.weighted) try vex(a, 1, 1, false, true, 0x6f, 3, 0, .{ .rip = indices });
    a.bind(loop);
    if (e.weighted) {
        try vex(a, 2, 1, false, true, 0x32, 4, 0, .{ .mem = .{ .base = .rdi } }); // vpmovzxbq
        try vex(a, 1, 1, false, true, 0xd4, 4, 4, .{ .reg = 2 });
        try vex(a, 1, 1, false, true, 0xf4, 4, 4, .{ .reg = 3 }); // vpmuludq
        try vex(a, 1, 1, false, true, 0xd4, 3, 3, .{ .rip = steps });
    } else {
        try vex(a, 1, 1, false, true, 0xfc, 4, 2, .{ .mem = .{ .base = .rdi } });
        try vex(a, 1, 1, false, true, 0xf6, 4, 4, .{ .reg = 0 }); // vpsadbw
    }
    try vex(a, 1, 1, false, true, 0xd4, 1, 1, .{ .reg = 4 });
    try a.addRegImm32(.rdi, width);
    try a.addRegImm32(.r8, width);
    try a.subRegImm32(.rcx, width);
    try a.jcc(.ne, loop);
    try vex(a, 3, 1, false, true, 0x39, 1, 0, .{ .reg = 2 });
    try enc.bytes(a, &.{1});
    try vex(a, 1, 1, false, false, 0xd4, 1, 1, .{ .reg = 2 });
    try vex(a, 3, 1, true, false, 0x16, 1, 0, .{ .reg = 1 });
    try enc.bytes(a, &.{1});
    try a.addRegReg(.rax, .rcx);
    try a.movqRegXmm(.rcx, x.xmm1);
    try a.addRegReg(.rax, .rcx);
    try enc.bytes(a, &.{ 0xc5, 0xf8, 0x77 });
    a.bind(tail);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, finish);
    a.bind(scalar);
    try a.movzxRegMem8(.rcx, .rdi, 0);
    try a.subRegImm32(.rcx, 1);
    if (e.weighted) try a.imulRegReg(.rcx, .r8);
    try a.addRegReg(.rax, .rcx);
    try a.addRegImm32(.rdi, 1);
    try a.addRegImm32(.r8, 1);
    try a.subRegImm32(.rdx, 1);
    try a.jcc(.ne, scalar);
    a.bind(finish);
    try v.write(e.carry, .rax);
    try a.jmp(labels[t.done]);
    if (e.weighted) {
        try @import("elf.zig").alignLeaf(a);
        a.bind(indices);
        for (1..5) |i| try enc.literal(a, i);
        a.bind(steps);
        for (0..4) |_| try enc.literal(a, 4);
    }
    a.bind(slow);
}
