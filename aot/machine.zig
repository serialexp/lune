//! Small straight-line machine IR. SSA values have a bank and optional
//! precolor; XMM and YMM names occupy the same physical register.
const x = @import("../src/x64.zig");
pub const Id = u6;
pub const Bank = enum { gp, vec };
pub const Value = struct { bank: Bank, fixed: ?u4 = null, prefer: ?u4 = null };
pub const Mem = struct { base: x.Reg, disp: i32 = 0 };
pub const Width = enum(u8) { d = 4, q = 8, x = 16, y = 32 };
pub const Op = enum {
    load,
    patch,
    shl,
    merge_byte,
    mask,
    from_gp,
    vload,
    vstore,
    shuffle,
    shuffle_mem,
    vxor,
    vor,
    vtest,
    header,
    check,
    reject,
    bswap,
    movbe,
    add,
    imul,
    zero,
    mul,
    div,
    copy,
    sub,
    cmovb,
    store,
    success,
    clear,
    ret,
};
pub const Inst = struct {
    op: Op,
    dst: ?Id = null,
    lhs: ?Id = null,
    rhs: ?Id = null,
    mem: ?Mem = null,
    width: Width = .x,
    imm: u32 = 0,
    // A destructive definition must overwrite lhs on its last use.
    tied: bool = false,
    reuse: bool = false,
    // Implicit physical writes other than dst (e.g. MUL's low half).
    clobber: ?x.Reg = null,
};

pub const Program = struct {
    ops: [40]Inst = undefined,
    len: usize = 0,
    values: [64]Value = undefined,
    count: usize = 0,

    pub fn append(self: *Program, inst: Inst) !void {
        if (self.len == self.ops.len) return error.TooManyInstructions;
        self.ops[self.len] = inst;
        self.len += 1;
    }
    pub fn define(self: *Program, value: Value, inst: Inst) !Id {
        if (self.count == self.values.len) return error.TooManyValues;
        const id: Id = @intCast(self.count);
        var def = inst;
        def.dst = id;
        try self.append(def);
        self.values[id] = value;
        self.count += 1;
        return id;
    }
};

pub const Allocation = [64]u4;
fn bit(r: u4) u16 {
    return @as(u16, 1) << r;
}

/// The caller excludes ABI live-ins and callee saves via the two masks.
/// No splitting, spilling or silent register repair on an impossible tie.
pub fn allocate(p: *const Program, gp: u16, vec: u16) !Allocation {
    var last: [64]usize = @splat(0);
    var defined: [64]bool = @splat(false);
    for (p.ops[0..p.len], 0..) |inst, i| {
        for ([_]?Id{ inst.lhs, inst.rhs }) |input| if (input) |v| {
            if (!defined[v]) return error.UndefinedValue;
            last[v] = i;
        };
        if (inst.dst) |v| {
            if (v >= p.count or defined[v]) return error.InvalidDefinition;
            defined[v] = true;
            last[v] = i;
        }
    }
    var regs: Allocation = undefined;
    var free = [2]u16{ gp, vec };
    for (p.ops[0..p.len], 0..) |inst, i| {
        const before = free;
        for ([_]?Id{ inst.lhs, inst.rhs }) |input| if (input) |v| {
            if (last[v] == i) free[@backingInt(p.values[v].bank)] |= bit(regs[v]);
        };
        if (inst.clobber) |r| {
            if (free[0] & bit(@backingInt(r)) == 0) return error.LiveClobber;
        }
        if (inst.dst) |v| {
            const spec = p.values[v];
            const bank = @backingInt(spec.bank);
            var choices = free[bank];
            if (spec.fixed) |r| choices &= bit(r);
            if (inst.tied or inst.reuse) {
                const src = inst.lhs orelse return error.InvalidTie;
                if (p.values[src].bank != spec.bank) return error.InvalidTie;
                const same = choices & bit(regs[src]);
                if (inst.tied or same != 0) choices = same;
            }
            if (choices == 0) return error.SpillRequired;
            if (choices & before[bank] != 0) choices &= before[bank];
            if (spec.prefer) |r| {
                if (choices & bit(r) != 0) choices = bit(r);
            }
            regs[v] = @intCast(@ctz(choices));
            if (last[v] != i) free[bank] &= ~bit(regs[v]);
        }
    }
    return regs;
}

test "precolors, tied lifetimes, clobbers and bank isolation" {
    const testing = @import("std").testing;
    var p: Program = .{};
    const g = try p.define(.{ .bank = .gp, .fixed = 0 }, .{ .op = .load });
    const v = try p.define(.{ .bank = .vec }, .{ .op = .from_gp, .lhs = g });
    const next = try p.define(.{ .bank = .gp }, .{ .op = .shl, .lhs = g, .tied = true });
    try p.append(.{ .op = .vtest, .lhs = v });
    const regs = try allocate(&p, 1, 1);
    try testing.expect(regs[g] == 0 and regs[v] == 0 and regs[next] == 0);
    try testing.expectError(error.SpillRequired, allocate(&p, 2, 1));
    try p.append(.{ .op = .store, .lhs = g });
    try testing.expectError(error.SpillRequired, allocate(&p, 3, 1));
    p.ops[1].clobber = .rax;
    try testing.expectError(error.LiveClobber, allocate(&p, 3, 1));
    p.ops[0].lhs = 63;
    try testing.expectError(error.UndefinedValue, allocate(&p, 3, 1));
}
