//! Derive an alternating quotient fold by interpreting one symbolic turn of
//! a straight numeric loop. Entry guards establish the initial accumulator,
//! phase, counter and certificate domain. No local or source name is used.
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
const grid = @import("../grid.zig");
const Id = ir.Id;
const max_terms = 50_000_000;
const Expr = union(enum) {
    initial: Id,
    integer: i64,
    constant: f64,
    scaled: u32,
    den: struct { stride: u32, bias: u32 },
    term: struct { sign: Id, stride: u32, bias: u32 },
    sum: struct { acc: Id, sign: Id, stride: u32, bias: u32 },
    flip: Id,
    increment,
};
const miss = error.NoFold;
fn positive(v: Expr) !u32 {
    if (v != .constant or !(v.constant >= 1 and v.constant <= 2147483647) or @trunc(v.constant) != v.constant) return miss;
    return @intFromFloat(v.constant);
}
fn read(f: []const Expr, o: ir.Operand) !Expr {
    return switch (o) {
        .reg => |r| f[r],
        .int => |n| .{ .integer = n },
        .float => |n| .{ .constant = n },
        else => miss,
    };
}
fn binary(op: ir.Binary, l: Expr, r: Expr, index: Id) !Expr {
    if (op == .div and l == .initial and r == .den) return .{ .term = .{ .sign = l.initial, .stride = r.den.stride, .bias = r.den.bias } };
    if (op == .add) {
        if (l == .initial and r == .term) return .{ .sum = .{ .acc = l.initial, .sign = r.term.sign, .stride = r.term.stride, .bias = r.term.bias } };
        if (l == .initial and l.initial == index and r == .integer and r.integer == 1) return .increment;
        if (l == .scaled) return .{ .den = .{ .stride = l.scaled, .bias = try positive(r) } };
        if (r == .scaled) return .{ .den = .{ .stride = r.scaled, .bias = try positive(l) } };
    }
    if (op == .mul) {
        const a = if (l == .initial) l else r;
        const b = if (l == .initial) r else l;
        if (a != .initial) return miss;
        if (a.initial == index) return .{ .scaled = try positive(b) };
        if (b == .constant and b.constant == -1) return .{ .flip = a.initial };
    }
    return miss;
}
fn live(b: ir.Block, id: Id) bool {
    if (id < b.base or (id - b.base) / 64 >= b.live.len) return true;
    const i = id - b.base;
    return b.live[i / 64] & (@as(u64, 1) << @intCast(i % 64)) != 0;
}
const Effect = struct { acc: Id, phase: Id, fold: grid.Fold };
fn derive(g: *const ir.Graph, header: usize, end: Id, index: Id, bound: Id) !Effect {
    const blocks = g.blocks.items;
    if (g.count > 512 or end - header > 128) return miss;
    var facts: [512]Expr = undefined;
    for (facts[0..g.count], 0..) |*f, i| f.* = .{ .initial = @intCast(i) };
    for (blocks[header + 1 .. end]) |b| for (g.ops.items[b.first..b.end]) |op| switch (op) {
        .copy => |v| {
            const e = try read(&facts, v.src);
            facts[v.dst] = e;
        },
        .binary => |v| {
            const e = try binary(v.op, try read(&facts, v.x), try read(&facts, v.y), index);
            facts[v.dst] = e;
        },
        else => return miss,
    };
    if (facts[index] != .increment or facts[bound] != .initial or facts[bound].initial != bound) return miss;
    var candidate: ?Effect = null;
    for (facts[0..g.count], 0..) |e, k| {
        if (e == .initial and e.initial == k) continue;
        const r: Id = @intCast(k);
        if (e == .sum and e.sum.acc == r) {
            const s = e.sum;
            if (candidate != null or facts[s.sign] != .flip or facts[s.sign].flip != s.sign) return miss;
            candidate = .{ .acc = r, .phase = s.sign, .fold = .{ .numerator = 1, .stride = s.stride, .intercept = s.bias, .scale = 1 } };
        } else if (live(blocks[end], r)) return miss;
    }
    var effect = candidate orelse return miss;
    // Discover a constant phase from the straight predecessor. Its value is
    // guarded below, so this search is a profitability hint, not a proof.
    var i = header;
    while (i != 0 and header - i < 32) {
        i -= 1;
        const b = blocks[i];
        if (b.term != .jump or b.term.jump != i + 1) break;
        for (g.ops.items[b.first..b.end]) |op| if (op == .copy and op.copy.dst == effect.phase and op.copy.src == .float) {
            effect.fold.numerator = op.copy.src.float;
            return effect;
        };
    }
    return miss;
}
pub fn emit(g: *const ir.Graph, v: V, header: usize, end: Id, index: Id, bound: Id, labels: []const x.Label) !void {
    const e = derive(g, header, end, index, bound) catch return;
    const plan = grid.certify(e.fold, max_terms, max_terms, .filtered, null) catch return;
    const a = v.a;
    var image = x.Assembler.init(a.gpa);
    defer image.deinit();
    try @import("../grid_native.zig").emit(&image, &plan);
    const fallback = try a.label();
    const kernel = try a.label();
    for ([_]Id{ index, bound, e.acc, e.phase }, [_]i32{ 1, 1, 2, 2 }) |id, kind| {
        try a.cmpQwordMemImm32(.rbp, V.offset(id) + 8, kind);
        try a.jcc(.ne, fallback);
    }
    try v.read(index, .rax);
    try v.read(e.acc, .rcx);
    try a.orRegReg(.rax, .rcx);
    try a.jcc(.ne, fallback);
    try v.read(e.phase, .rax);
    try a.movRegImm64(.rcx, @bitCast(e.fold.numerator));
    try a.cmpRegReg(.rax, .rcx);
    try a.jcc(.ne, fallback);
    try v.read(bound, .rdi);
    try a.cmpRegImm32(.rdi, max_terms);
    try a.jcc(.a, fallback);
    try a.code.append(a.gpa, 0xe8);
    try a.recordFixup(kernel);
    try a.movqRegXmm(.rax, x.xmm0);
    try v.write(e.acc, .rax);
    try a.jmp(labels[end]);
    try @import("elf.zig").alignLeaf(a);
    a.bind(kernel);
    try a.code.appendSlice(a.gpa, image.code.items);
    a.bind(fallback);
}
