//! Four independent scalar recurrence streams. Each independent live-out is
//! acc' = acc + slope * index + bias in Z/(2^64). No reassociation of FP,
//! division, memory or calls. Leave at least one iteration to the scalar
//! latch, even for the 2^64-element interval (whose count does not fit).
const x = @import("../../src/x64.zig");
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const Bank = @import("dense_loop_bank.zig").Bank;
const Id = @import("dense_loop_cfg.zig").Id;
const Form = struct {
    acc: i64 = 0,
    other: i64 = 0,
    x_bias: i64 = 0,
    x_slope: i64 = 0,
    slope: i64 = 0,
    bias: i64 = 0,
    fn plus(l: Form, r: Form) Form {
        return .{ .other = l.other +% r.other, .x_bias = l.x_bias +% r.x_bias, .x_slope = l.x_slope +% r.x_slope, .acc = l.acc +% r.acc, .slope = l.slope +% r.slope, .bias = l.bias +% r.bias };
    }
    fn scale(l: Form, k: i64) Form {
        return .{ .other = l.other *% k, .x_bias = l.x_bias *% k, .x_slope = l.x_slope *% k, .acc = l.acc *% k, .slope = l.slope *% k, .bias = l.bias *% k };
    }
    // Admit one invariant x and x*index, never higher powers.
    fn product(l: Form, r: Form) ?Form {
        if (l.acc != 0 or l.other != 0 or l.slope != 0 or l.x_slope != 0) return null;
        if (l.x_bias == 0) return r.scale(l.bias);
        if (r.acc != 0 or r.other != 0 or r.x_bias != 0 or r.x_slope != 0) return null;
        return r.scale(l.bias).plus(.{ .x_slope = l.x_bias *% r.slope, .x_bias = l.x_bias *% r.bias });
    }
};
const Row = struct { id: Id, f: Form };
fn lookup(rows: []const Row, id: Id) ?Form {
    for (rows) |row| if (row.id == id) return row.f;
    return null;
}
const Reduction = struct { slot: u16, delta: Form = .{} };
const Reductions = struct {
    items: [2]Reduction = undefined,
    count: usize = 0,
    invariant: ?u16 = null,
};
fn analyze(b: *const Bank) ?Reductions {
    if (b.kind != q.int or b.branch or b.used != 0 or b.last - b.h > 13) return null;
    const g = b.plan.graph;
    var reds = Reductions{};
    for (b.homes[0..b.count]) |s| if (s.slot < b.index - 3 and !b.scratch(s.slot)) {
        if (s.kind != q.int or s.loc.xmm) return null;
        if (!s.dirty) {
            if (reds.invariant != null) return null;
            reds.invariant = s.slot;
            continue;
        }
        if (reds.count == reds.items.len) return null;
        reds.items[reds.count] = .{ .slot = s.slot };
        reds.count += 1;
    };
    if (reds.count == 0) return null;
    var rows: [16]Row = undefined;
    var count: usize = 0;
    for (g.nodes[b.h + 1].args) |arg| {
        const f: Form = if (arg.reg == b.index) .{ .slope = 1 } else if (arg.reg == reds.invariant) .{ .x_bias = 1 } else if (arg.reg == reds.items[0].slot) .{ .acc = 1 } else if (reds.count == 2 and arg.reg == reds.items[1].slot) .{ .other = 1 } else continue;
        rows[count] = .{ .id = arg.id, .f = f };
        count += 1;
    }
    for (b.h + 1..b.last) |k| {
        const i = g.p.code[k];
        const n = g.nodes[k];
        if (b.typeOf(n.out) != q.int) return null;
        const val: Form = switch (i.op) {
            .load_int => .{ .bias = i.aux },
            .load_const => .{ .bias = g.p.constants[i.b].asInt() },
            .move => lookup(rows[0..count], n.b) orelse return null,
            .neg => (lookup(rows[0..count], n.b) orelse return null).scale(-1),
            else => blk: {
                const op = bc.arithFormOf(i.op) orelse return null;
                const l = lookup(rows[0..count], n.b) orelse return null;
                const r = if (op.shape == .rr) lookup(rows[0..count], n.c) orelse return null else Form{ .bias = g.p.constants[i.c].asInt() };
                break :blk switch (op.base) {
                    .add => l.plus(r),
                    .sub => if (op.shape == .kr) r.plus(l.scale(-1)) else l.plus(r.scale(-1)),
                    .mul => l.product(r) orelse r.product(l) orelse return null,
                    else => return null,
                };
            },
        };
        for (reds.items[0..reds.count]) |*red| if (i.a == red.slot) {
            red.delta = val;
        };
        if (i.op != .move) {
            rows[count] = .{ .id = n.out, .f = val };
            count += 1;
        }
    }
    for (reds.items[0..reds.count], 0..) |red, j| {
        if (red.delta.acc != @intFromBool(j == 0) or red.delta.other != @intFromBool(j == 1)) return null;
    }
    return reds;
}
pub fn emit(a: *x.Assembler, b: *const Bank, up: bool) !void {
    const reds = analyze(b) orelse return;
    const base = b.plan.reg(b.index - 3);
    // floor((distance >> 2)/abs(step)) is signed-representable, even
    // across the full signed interval. MIN step can only have a scalar tail.
    try a.push(.r13);
    try a.push(.r14);
    try a.push(.r15);
    try a.movRegReg(.r15, if (up) .r12 else .rbx);
    try a.subRegReg(.r15, if (up) .rbx else .r12);
    const skip = try a.label();
    try a.shrRegImm8(.r15, 2);
    if (b.step != 1 and b.step != -1) {
        try a.movRegReg(.rax, .r15);
        try a.cqo();
        try a.movRegMem(.rcx, .rbp, base + 32);
        if (!up) {
            try a.negReg(.rcx);
            try a.jcc(.o, skip);
        }
        try a.idivReg(.rcx);
        try a.movRegReg(.r15, .rax);
        try a.cmpRegImm32(.r15, 0);
    }
    try a.jcc(.e, skip);
    // Separate passes share the exact count, never each other's result.
    for (reds.items[0..reds.count]) |red| try reduce(a, b, reds.invariant, red);
    try a.shlRegImm8(.r15, 2);
    try a.imulRegMem(.r15, .rbp, base + 32);
    try a.addRegReg(.rbx, .r15);
    for (b.homes[0..b.count]) |s| if (s.slot < b.index - 3 and !b.scratch(s.slot)) try a.movRegMem(s.loc.r, .rbp, b.plan.reg(s.slot));
    a.bind(skip);
    try a.pop(.r15);
    try a.pop(.r14);
    try a.pop(.r13);
}
fn reduce(a: *x.Assembler, b: *const Bank, invariant: ?u16, red: Reduction) !void {
    const f = red.delta;
    const sums = [_]x.Reg{ .r8, .r9, .r10, .r11 };
    const terms = [_]x.Reg{ .rax, .rcx, .rdx, .rsi };
    try a.movRegReg(.r13, .r15);
    try a.movRegImm64(.r14, f.slope);
    try a.movRegImm64(.rax, f.bias);
    if (invariant) |slot| {
        try a.movRegImm64(.rcx, f.x_slope);
        try a.imulRegMem(.rcx, .rbp, b.plan.reg(slot));
        try a.addRegReg(.r14, .rcx);
        try a.movRegImm64(.rcx, f.x_bias);
        try a.imulRegMem(.rcx, .rbp, b.plan.reg(slot));
        try a.addRegReg(.rax, .rcx);
    }
    try a.movRegReg(.rcx, .rbx);
    try a.imulRegReg(.rcx, .r14);
    try a.addRegReg(.rax, .rcx);
    try a.imulRegMem(.r14, .rbp, b.plan.reg(b.index - 3) + 32);
    try a.movRegMem(sums[0], .rbp, b.plan.reg(red.slot));
    for (1..4) |j| {
        try a.xorRegReg(sums[j], sums[j]);
        try a.movRegReg(terms[j], terms[j - 1]);
        try a.addRegReg(terms[j], .r14);
    }
    try a.shlRegImm8(.r14, 2);
    const start = try a.label();
    a.bind(start);
    for (sums, terms) |sum, term| {
        try a.addRegReg(sum, term);
        try a.addRegReg(term, .r14);
    }
    try a.subRegImm32(.r13, 1);
    try a.jcc(.ne, start);
    for (sums[1..]) |sum| try a.addRegReg(sums[0], sum);
    try a.movMemReg(.rbp, b.plan.reg(red.slot), sums[0]);
}
