//! Operand contract: payloads in rax,rcx and discriminants in r8,r9.
//! Only unproved numeric joins need tag tests. No helper for arithmetic.
const x = @import("../../src/x64.zig");
const ir = @import("ir.zig");
const Asm = x.Assembler;
const Reg = x.Reg;
const Id = ir.Id;
pub const ValueCode = struct {
    a: *Asm,
    homes: []?Reg,
    xmm: []?Reg,
    pub fn offset(id: Id) i32 {
        return -16 * (@as(i32, @intCast(id)) + 1);
    }
    pub fn read(self: ValueCode, id: Id, r: Reg) !void {
        if (self.xmm[id]) |fp| return self.a.movqRegXmm(r, fp);
        if (self.homes[id]) |home| try self.a.movRegReg(r, home) else try self.a.movRegMem(r, .rbp, offset(id));
    }
    pub fn write(self: ValueCode, id: Id, r: Reg) !void {
        if (self.xmm[id]) |fp| return self.a.movqXmmReg(fp, r);
        if (self.homes[id]) |home| try self.a.movRegReg(home, r) else try self.a.movMemReg(.rbp, offset(id), r);
    }
    pub fn tag(self: ValueCode, id: Id, t: i32) !void {
        try self.a.movMemImm32(.rbp, offset(id) + 8, t);
    }
    pub fn load(self: ValueCode, v: ir.Operand, r: Reg, t: Reg) !void {
        const a = self.a;
        switch (v) {
            .reg => |id| {
                try self.read(id, r);
                try a.movRegMem(t, .rbp, offset(id) + 8);
            },
            .int => |n| {
                try a.movRegImm64(r, n);
                try a.movRegImm32(t, 1);
            },
            .float => |n| {
                try a.movRegImm64(r, @bitCast(n));
                try a.movRegImm32(t, 2);
            },
            .boolean => |b| {
                try a.movRegImm32(r, @intFromBool(b));
                try a.movRegImm32(t, 3);
            },
            .nil => {
                try a.xorRegReg(r, r);
                try a.xorRegReg(t, t);
            },
        }
    }
    pub fn save(self: ValueCode, id: Id, r: Reg, t: Reg) !void {
        try self.write(id, r);
        try self.a.movMemReg(.rbp, offset(id) + 8, t);
    }
    pub fn number(self: ValueCode, r: Reg, t: Reg, f: Reg) !void {
        const a = self.a;
        const done = try a.label();
        try a.movqXmmReg(f, r);
        try a.cmpRegImm32(t, 2);
        try a.jcc(.e, done);
        try a.cvtsi2sdRegReg(f, r);
        a.bind(done);
    }
    pub fn boolean(self: ValueCode, cond: x.Cond) !void {
        try self.a.setcc(cond, .rax);
        try self.a.movzxRegReg8(.rax, .rax);
    }
    pub fn truth(self: ValueCode, id: Id, present: bool) !void {
        const a = self.a;
        try self.load(.{ .reg = id }, .rax, .r8);
        if (!present) {
            const done = try a.label();
            try a.cmpRegImm32(.r8, 3);
            try a.jcc(.ne, done);
            try a.movRegReg(.r8, .rax);
            a.bind(done);
        }
        try a.cmpRegImm32(.r8, 0);
    }
    pub fn binary(self: ValueCode, op: ir.Binary, l: ir.Operand, r: ir.Operand, fail: ?x.Label) !void {
        const a = self.a;
        try self.load(l, .rax, .r8);
        if (op == .pow) {
            try self.number(.rax, .r8, x.xmm0);
            try @import("power.zig").emit(a, @import("power.zig").exponent(r).?);
            try a.movqRegXmm(.rax, x.xmm0);
            try a.movRegImm32(.r8, 2);
            return;
        }
        try self.load(r, .rcx, .r9);
        if (ir.bitwise(op)) return @import("bits.zig").emit(a, op, fail.?);
        const floating = try a.label();
        const done = try a.label();
        const cmp = switch (op) {
            .eq, .ne, .lt, .le, .gt, .ge => true,
            else => false,
        };
        if (op == .eq or op == .ne) {
            const numeric = try a.label();
            try a.cmpRegReg(.r8, .r9);
            try a.jcc(.e, numeric);
            try a.movRegReg(.r10, .r8);
            try a.addRegReg(.r10, .r9);
            try a.cmpRegImm32(.r10, 3);
            const different = try a.label();
            try a.jcc(.ne, different);
            try a.cmpRegImm32(.r8, 0);
            try a.jcc(.e, different);
            try a.cmpRegImm32(.r9, 0);
            try a.jcc(.ne, numeric);
            a.bind(different);
            try a.movRegImm32(.rax, @intFromBool(op == .ne));
            try a.movRegImm32(.r8, 3);
            try a.jmp(done);
            a.bind(numeric);
        }
        if (op != .div) {
            try a.cmpRegImm32(.r8, 2);
            try a.jcc(.e, floating);
            try a.cmpRegImm32(.r9, 2);
            try a.jcc(.e, floating);
            switch (op) {
                .add => try a.addRegReg(.rax, .rcx),
                .sub => try a.subRegReg(.rax, .rcx),
                .mul => try a.imulRegReg(.rax, .rcx),
                .neg => try a.negReg(.rax),
                .mod, .idiv => {
                    const normal = try a.label();
                    const ready = try a.label();
                    try a.cmpRegImm32(.rcx, 0);
                    try a.jcc(.e, fail.?);
                    try a.cmpRegImm32(.rcx, -1);
                    try a.jcc(.ne, normal);
                    if (op == .mod) try a.xorRegReg(.rdx, .rdx) else try a.negReg(.rax);
                    try a.jmp(ready);
                    a.bind(normal);
                    try a.cqo();
                    try a.idivReg(.rcx);
                    try a.cmpRegImm32(.rdx, 0);
                    try a.jcc(.e, ready);
                    try a.movRegReg(.r10, .rdx);
                    try a.xorRegReg(.r10, .rcx);
                    try a.jcc(.ns, ready);
                    if (op == .mod) try a.addRegReg(.rdx, .rcx) else try a.subRegImm32(.rax, 1);
                    a.bind(ready);
                    if (op == .mod) try a.movRegReg(.rax, .rdx);
                },
                .div => unreachable,
                else => {
                    if (op == .eq or op == .ne) {
                        try a.xorRegReg(.rax, .rcx);
                        try a.xorRegReg(.r8, .r9);
                        try a.orRegReg(.rax, .r8);
                    } else try a.cmpRegReg(.rax, .rcx);
                    try self.boolean(switch (op) {
                        .eq => .e,
                        .ne => .ne,
                        .lt => .l,
                        .le => .le,
                        .gt => .g,
                        .ge => .ge,
                        else => unreachable,
                    });
                },
            }
            try a.movRegImm32(.r8, if (cmp) 3 else 1);
            try a.jmp(done);
        }
        a.bind(floating);
        if (!cmp) {
            try self.number(.rax, .r8, x.xmm0);
            try self.number(.rcx, .r9, x.xmm1);
        }
        switch (op) {
            .add => try a.addsdRegReg(x.xmm0, x.xmm1),
            .sub => try a.subsdRegReg(x.xmm0, x.xmm1),
            .mul => try a.mulsdRegReg(x.xmm0, x.xmm1),
            .div => try a.divsdRegReg(x.xmm0, x.xmm1),
            .neg => {
                try a.movRegImm64(.rcx, -9223372036854775808);
                try a.xorRegReg(.rax, .rcx);
                try a.movqXmmReg(x.xmm0, .rax);
            },
            .idiv => {
                try a.divsdRegReg(x.xmm0, x.xmm1);
                try a.code.appendSlice(a.gpa, &.{ 0x66, 0x0f, 0x3a, 0x0b, 0xc0, 1 }); // roundsd floor
            },
            .mod => {
                try remainder(a);
                const nofix = try a.label();
                try a.xorpdRegReg(x.xmm2, x.xmm2);
                try a.ucomisdRegReg(x.xmm0, x.xmm2);
                try a.jcc(.e, nofix);
                try a.movqRegXmm(.rax, x.xmm0);
                try a.movqRegXmm(.rcx, x.xmm1);
                try a.xorRegReg(.rax, .rcx);
                try a.jcc(.ns, nofix);
                try a.addsdRegReg(x.xmm0, x.xmm1);
                a.bind(nofix);
            },
            else => {
                try compareExact(a);
                const ordered = try a.label();
                try a.jcc(.np, ordered);
                try a.movRegImm32(.rax, @intFromBool(op == .ne));
                try a.movRegImm32(.r8, 3);
                try a.jmp(done);
                a.bind(ordered);
                try self.boolean(switch (op) {
                    .eq => .e,
                    .ne => .ne,
                    .lt => .b,
                    .le => .be,
                    .gt => .a,
                    .ge => .ae,
                    else => unreachable,
                });
            },
        }
        if (!cmp) try a.movqRegXmm(.rax, x.xmm0);
        try a.movRegImm32(.r8, if (cmp) 3 else 2);
        a.bind(done);
    }
};

pub fn compareExact(a: *Asm) !void {
    // FILD m64 and FLD m64 preserve every signed integer and
    // binary64 exactly in the 64-bit significand. No rounding
    // through binary64 before comparing integers above 2^53.
    try a.movMemReg(.rsp, 0, .rax);
    try a.movMemReg(.rsp, 8, .rcx);
    inline for (.{ x.Reg.r9, x.Reg.r8 }, .{ 8, 0 }) |tag_reg, off| {
        const fp = try a.label();
        const loaded = try a.label();
        try a.cmpRegImm32(tag_reg, 2);
        try a.jcc(.e, fp);
        try a.code.appendSlice(a.gpa, &.{ 0xdf, 0x6c, 0x24, off });
        try a.jmp(loaded);
        a.bind(fp);
        try a.code.appendSlice(a.gpa, &.{ 0xdd, 0x44, 0x24, off });
        a.bind(loaded);
    }
    try a.code.appendSlice(a.gpa, &.{ 0xdf, 0xe9, 0xdd, 0xd8 }); // fucomip, fstp
}

pub fn remainder(a: *Asm) !void {
    // fprem reduces in chunks; C2 reports incomplete reduction.
    try a.movsdMemReg(.rsp, 0, x.xmm0);
    try a.movsdMemReg(.rsp, 8, x.xmm1);
    try a.code.appendSlice(a.gpa, &.{ 0xdd, 0x44, 0x24, 8, 0xdd, 0x04, 0x24 });
    const again = try a.label();
    a.bind(again);
    try a.code.appendSlice(a.gpa, &.{ 0xd9, 0xf8, 0xdf, 0xe0, 0xf6, 0xc4, 4 });
    try a.jcc(.ne, again);
    try a.code.appendSlice(a.gpa, &.{ 0xdd, 0x1c, 0x24, 0xdd, 0xd8 });
    try a.movsdRegMem(x.xmm0, .rsp, 0);
}

pub fn floorNumber(a: *Asm) !void {
    const ready = try a.label();
    const large = try a.label();
    try a.cmpRegImm32(.r8, 1);
    try a.jcc(.e, ready);
    try a.movqXmmReg(x.xmm0, .rax);
    try a.code.appendSlice(a.gpa, &.{ 0x66, 0x0f, 0x3a, 0x0b, 0xc0, 1 }); // roundsd floor
    try a.cvttsd2siRegReg(.rax, x.xmm0);
    try a.cvtsi2sdRegReg(x.xmm1, .rax);
    try a.ucomisdRegReg(x.xmm0, x.xmm1);
    try a.jcc(.ne, large);
    try a.jcc(.p, large);
    try a.movRegImm32(.r8, 1);
    try a.jmp(ready);
    a.bind(large);
    try a.movqRegXmm(.rax, x.xmm0);
    a.bind(ready);
}
