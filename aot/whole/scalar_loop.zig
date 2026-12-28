//! Loop-local allocation for single-entry, straight-line numeric while loops.
//! Check incoming types once, preserve IEEE evaluation order, and materialize
//! only at the exit. A failed guard enters the original graph before effects.
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
const Id = ir.Id;
const miss = error.NotScalar;
const Slot = struct { id: Id, kind: ir.Kind, reg: x.Reg, input: bool = false, written: bool = false };
const Plan = struct {
    slots: [16]Slot = undefined,
    n: usize = 0,
    ints: usize = 0,
    floats: usize = 0,
    constants: [4]u64 = undefined,
    constant_count: usize = 0,
    fn remember(self: *Plan, o: ir.Operand) void {
        if (o != .float or self.constant_count == self.constants.len) return;
        const bits: u64 = @bitCast(o.float);
        for (self.constants[0..self.constant_count]) |k| if (k == bits) return;
        self.constants[self.constant_count] = bits;
        self.constant_count += 1;
    }
    fn cached(self: *const Plan, o: ir.Operand) ?x.Reg {
        if (o != .float) return null;
        for (self.constants[0..self.constant_count], 0..) |k, i| if (k == @as(u64, @bitCast(o.float))) return @fromBackingInt(@intCast(15 - i));
        return null;
    }
    fn find(self: *const Plan, id: Id) ?Slot {
        for (self.slots[0..self.n]) |s| if (s.id == id) return s;
        return null;
    }
    fn add(self: *Plan, id: Id, kind: ir.Kind, input: bool) !void {
        for (self.slots[0..self.n]) |*s| if (s.id == id) {
            if (s.kind != kind) return miss;
            if (!input) s.written = true;
            return;
        };
        const gp = [_]x.Reg{ .rdi, .rsi, .r8, .r9, .r10, .r11, .rdx };
        const r = if (kind == .float) blk: {
            if (self.floats == 12) return miss;
            self.floats += 1;
            break :blk @as(x.Reg, @fromBackingInt(@intCast(3 + self.floats)));
        } else blk: {
            if (self.ints == gp.len) return miss;
            self.ints += 1;
            break :blk gp[self.ints - 1];
        };
        if (self.n == self.slots.len) return miss;
        self.slots[self.n] = .{ .id = id, .kind = kind, .reg = r, .input = input, .written = !input };
        self.n += 1;
    }
    fn read(self: *Plan, operand: ir.Operand, kind: ir.Kind) !void {
        if (operand == .reg) try self.add(operand.reg, kind, true);
    }
    fn analyze(self: *Plan, ops: []const ir.Inst) !void {
        for (ops) |op| switch (op) {
            .copy => |c| {
                if (c.kind != .int and c.kind != .float) return miss;
                try self.read(c.src, c.kind);
                try self.add(c.dst, c.kind, false);
            },
            .binary => |b| {
                if ((b.left != .int and b.left != .float) or (b.right != .int and b.right != .float)) return miss;
                if (b.op != .add and b.op != .sub and b.op != .mul and b.op != .div) return miss;
                self.remember(b.x);
                self.remember(b.y);
                try self.read(b.x, b.left);
                try self.read(b.y, b.right);
                try self.add(b.dst, if (b.left == .float or b.right == .float or b.op == .div) .float else .int, false);
            },
            else => return miss,
        };
    }
    fn loadFloat(self: *const Plan, a: *x.Assembler, o: ir.Operand, dst: x.Reg) !void {
        if (self.cached(o)) |saved| return a.movapsRegReg(dst, saved);
        switch (o) {
            .reg => |id| {
                const s = self.find(id).?;
                if (s.kind == .int) try a.cvtsi2sdRegReg(dst, s.reg) else if (dst != s.reg) try a.movapsRegReg(dst, s.reg);
            },
            .float => |n| try a.movsdRegRip(dst, try a.constF64(@bitCast(n))),
            .int => |n| try a.movsdRegRip(dst, try a.constF64(@bitCast(@as(f64, @floatFromInt(n))))),
            else => unreachable,
        }
    }
    fn loadInt(self: *const Plan, a: *x.Assembler, o: ir.Operand, dst: x.Reg) !void {
        if (o == .reg) {
            const r = self.find(o.reg).?.reg;
            if (r != dst) try a.movRegReg(dst, r);
        } else try a.movRegImm64(dst, o.int);
    }
    fn emit(self: *const Plan, v: V, op: ir.Inst) !void {
        const a = v.a;
        switch (op) {
            .copy => |c| {
                const s = self.find(c.dst).?;
                if (s.kind == .int) try self.loadInt(a, c.src, s.reg) else try self.loadFloat(a, c.src, s.reg);
            },
            .binary => |b| {
                const dst = self.find(b.dst).?;
                if (dst.kind == .int) {
                    if (b.x == .reg and b.x.reg == b.dst and b.y == .int and b.y.int >= -2147483648 and b.y.int <= 2147483647) {
                        const k: i32 = @intCast(b.y.int);
                        switch (b.op) {
                            .add => try a.addRegImm32(dst.reg, k),
                            .sub => try a.subRegImm32(dst.reg, k),
                            .mul => try a.imulRegRegImm32(dst.reg, dst.reg, k),
                            else => unreachable,
                        }
                        return;
                    }
                    try self.loadInt(a, b.x, .rax);
                    try self.loadInt(a, b.y, .rcx);
                    switch (b.op) {
                        .add => try a.addRegReg(.rax, .rcx),
                        .sub => try a.subRegReg(.rax, .rcx),
                        .mul => try a.imulRegReg(.rax, .rcx),
                        else => unreachable,
                    }
                    try a.movRegReg(dst.reg, .rax);
                } else {
                    const right = self.cached(b.y) orelse if (b.y == .reg and b.right == .float) self.find(b.y.reg).?.reg else blk: {
                        try self.loadFloat(a, b.y, x.xmm1);
                        break :blk x.xmm1;
                    };
                    const result = if (dst.reg == right) x.xmm0 else dst.reg;
                    try self.loadFloat(a, b.x, result);
                    switch (b.op) {
                        .add => try a.addsdRegReg(result, right),
                        .sub => try a.subsdRegReg(result, right),
                        .mul => try a.mulsdRegReg(result, right),
                        .div => try a.divsdRegReg(result, right),
                        else => unreachable,
                    }
                    if (result != dst.reg) try a.movapsRegReg(dst.reg, result);
                }
            },
            else => unreachable,
        }
    }
};
pub fn emit(g: *const ir.Graph, v: V, id: usize, labels: []const x.Label) !void {
    const blocks = g.blocks.items;
    const entry = blocks[id];
    if (entry.term != .branch) return;
    const branch = entry.term.branch;
    if (branch.condition != .compare or branch.yes != id + 1 or branch.no <= id + 2 or branch.no >= blocks.len) return;
    for (g.ops.items[entry.first..entry.end]) |op| if (op != .check_number) return;
    const c = branch.condition.compare;
    if (c.x != .reg or c.y != .reg or c.op != .lt) return;
    const tail = blocks[branch.no - 1];
    if (tail.term != .jump or tail.term.jump != id) return;
    var plan = Plan{};
    plan.add(c.x.reg, .int, true) catch return;
    plan.add(c.y.reg, .int, true) catch return;
    for (blocks[id + 1 .. branch.no], id + 1..) |b, j| {
        if (b.term != .jump or (j + 1 != branch.no and b.term.jump != j + 1)) return;
        plan.analyze(g.ops.items[b.first..b.end]) catch return;
    }
    try @import("quotient.zig").emit(g, v, id, branch.no, c.x.reg, c.y.reg, labels);
    const a = v.a;
    const fallback = try a.label();
    const loop = try a.label();
    for (plan.slots[0..plan.n]) |s| if (s.input) {
        try a.cmpQwordMemImm32(.rbp, V.offset(s.id) + 8, if (s.kind == .int) 1 else 2);
        try a.jcc(.ne, fallback);
        if (s.kind == .int) try v.read(s.id, s.reg) else {
            try v.read(s.id, .rax);
            try a.movqXmmReg(s.reg, .rax);
        }
    };
    const lhs = plan.find(c.x.reg).?.reg;
    const rhs = plan.find(c.y.reg).?.reg;
    try a.cmpRegReg(lhs, rhs);
    try a.jcc(.ge, labels[branch.no]);
    plan.constant_count = @min(plan.constant_count, 12 - plan.floats);
    for (plan.constants[0..plan.constant_count], 0..) |bits, j| try a.movsdRegRip(@fromBackingInt(@intCast(15 - j)), try a.constF64(bits));
    a.bind(loop);
    for (blocks[id + 1 .. branch.no]) |b| for (g.ops.items[b.first..b.end]) |op| try plan.emit(v, op);
    try a.cmpRegReg(lhs, rhs);
    try a.jcc(.l, loop);
    for (plan.slots[0..plan.n]) |s| if (s.written) {
        if (s.kind == .int) try v.write(s.id, s.reg) else {
            try a.movqRegXmm(.rax, s.reg);
            try v.write(s.id, .rax);
        }
        try v.tag(s.id, if (s.kind == .int) 1 else 2);
    };
    try a.jmp(labels[branch.no]);
    a.bind(fallback);
}
