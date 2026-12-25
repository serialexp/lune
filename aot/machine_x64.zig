//! Register-assigned x86-64-v3 leaf instructions. The failure exit sits
//! 31 bytes before entry, matching the independent SysV witness layout.
const std = @import("std");
const x = @import("../src/x64.zig");
const m = @import("machine.zig");
const Asm = x.Assembler;
pub const start = 64;
pub const RM = union(enum) { reg: u4, mem: m.Mem, rip: x.Label };

pub fn bytes(a: *Asm, data: []const u8) !void {
    try a.code.appendSlice(a.gpa, data);
}

pub fn vex(a: *Asm, map: u2, pp: u2, w: bool, wide: bool, opcode: u8, reg: u4, v: u4, rm: RM) !void {
    const b = switch (rm) {
        .reg => |r| r >= 8,
        .mem => |mem| @backingInt(mem.base) >= 8,
        .rip => false,
    };
    const r: u8 = if (reg < 8) 0x80 else 0;
    const flags: u8 = (@as(u8, ~v) << 3) | (@as(u8, @intFromBool(wide)) << 2) | pp;
    if (map == 1 and !w and !b) {
        try bytes(a, &.{ 0xc5, r | flags, opcode });
    } else {
        const inv_b: u8 = if (b) 0 else 0x20;
        try bytes(a, &.{ 0xc4, r | 0x40 | inv_b | map, (@as(u8, @intFromBool(w)) << 7) | flags, opcode });
    }
    const field: u8 = @as(u8, reg & 7) << 3;
    switch (rm) {
        .reg => |n| try bytes(a, &.{0xc0 | field | (n & 7)}),
        .mem => |mem| try a.modrmMem(@truncate(reg), mem.base, mem.disp),
        .rip => |label| {
            try bytes(a, &.{field | 5});
            try a.recordFixup(label);
        },
    }
}

pub fn literal(a: *Asm, value: u64) !void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, value, .little);
    try bytes(a, &buf);
}

pub fn emit(a: *Asm, p: *const m.Program, regs: *const m.Allocation, reciprocal: u64, modulus: u32) !usize {
    const fail = try a.label();
    const mask = try a.label();
    const magic = try a.label();
    const divisor = try a.label();
    while (a.code.items.len < start - 31) try bytes(a, &.{0xcc});
    a.bind(fail);
    try bytes(a, &.{ 0x31, 0xc0 }); // xor eax,eax
    try a.ret();
    while (a.code.items.len < start) try bytes(a, &.{0xcc});
    for (p.ops[0..p.len]) |op| {
        const d = if (op.dst) |id| regs[id] else 0;
        const l = if (op.lhs) |id| regs[id] else 0;
        const r = if (op.rhs) |id| regs[id] else 0;
        const dst: x.Reg = @fromBackingInt(@intCast(d));
        const src: x.Reg = @fromBackingInt(@intCast(l));
        const wide = op.width == .y;
        switch (op.op) {
            .load => try a.movRegMem(dst, op.mem.?.base, op.mem.?.disp),
            .patch => try a.movByteMemReg(op.mem.?.base, op.mem.?.disp, .rcx),
            .shl => try a.shlRegImm8(dst, @intCast(op.imm)),
            .merge_byte => {
                if (dst != .rax) return error.BadAssignment;
                try bytes(a, &.{ 0x88, 0xc8 });
            },
            .mask => try vex(a, 1, 1, false, true, 0x6f, d, 0, .{ .rip = mask }),
            .from_gp => try vex(a, 1, 1, true, false, 0x6e, d, 0, .{ .reg = l }),
            .vload, .vstore => {
                const load = op.op == .vload;
                const opcode: u8 = switch (op.width) {
                    .d => if (load) 0x6e else 0x7e,
                    .q => if (load) 0x7e else 0xd6,
                    .x, .y => if (load) 0x6f else 0x7f,
                };
                const pp: u2 = if (op.width == .d or (op.width == .q and !load)) 1 else 2;
                try vex(a, 1, pp, false, wide, opcode, if (load) d else l, 0, .{ .mem = op.mem.? });
            },
            .shuffle, .shuffle_mem => try vex(a, 2, 1, false, wide, 0, d, l, if (op.op == .shuffle) .{ .reg = r } else .{ .rip = mask }),
            .vxor, .vor => try vex(a, 1, 1, false, wide, if (op.op == .vxor) 0xef else 0xeb, d, l, .{ .reg = r }),
            .vtest => try vex(a, 2, 1, false, wide, 0x17, l, 0, .{ .reg = l }),
            .header => try a.movWordMemImm(op.mem.?.base, op.mem.?.disp, @intCast(op.imm)),
            .check => {
                if (@backingInt(op.mem.?.base) >= 8) return error.BadAssignment;
                try bytes(a, &.{ 0x66, 0x81 });
                try a.modrmMem(7, op.mem.?.base, op.mem.?.disp);
                try bytes(a, &.{ @truncate(op.imm), @truncate(op.imm >> 8) });
            },
            .reject => {
                const back = a.code.items.len + 2 - a.labelOffset(fail);
                if (back <= 128) try bytes(a, &.{ 0x75, @as(u8, 0) -% @as(u8, @intCast(back)) }) else try a.jcc(.ne, fail);
            },
            .bswap => {
                if (dst != .rax) return error.BadAssignment;
                try bytes(a, &.{ 0x0f, 0xc8 });
            },
            .movbe => {
                if (dst != .rax or @backingInt(op.mem.?.base) >= 8) return error.BadAssignment;
                try bytes(a, &.{ 0x0f, 0x38, 0xf0 });
                try a.modrmMem(0, op.mem.?.base, op.mem.?.disp);
            },
            .add => try a.addRegMem(dst, op.mem.?.base, op.mem.?.disp),
            .imul => {
                if (dst != .rax) return error.BadAssignment;
                try bytes(a, &.{ 0x48, 0x0f, 0xaf, 0x05 });
                try a.recordFixup(magic);
            },
            .zero => {
                if (dst != .rdx) return error.BadAssignment;
                try bytes(a, &.{ 0x31, 0xd2 });
            },
            .mul, .div => {
                if (src != .rax or dst != .rdx or (op.op == .div and r != 2)) return error.BadAssignment;
                try bytes(a, &.{ 0x48, 0xf7, if (op.op == .mul) 0x25 else 0x35 });
                try a.recordFixup(divisor);
            },
            .copy => try a.movRegReg(dst, src),
            .sub => try a.subRegImm32(dst, @intCast(op.imm)),
            .cmovb => try a.cmovccRegReg(.b, dst, @fromBackingInt(@intCast(r))),
            .store => try a.movMemReg(op.mem.?.base, op.mem.?.disp, src),
            .success => try a.movRegImm32(.rax, 1),
            .clear => try bytes(a, &.{ 0xc5, 0xf8, 0x77 }),
            .ret => try a.ret(),
        }
    }
    const end = a.code.items.len;
    while (a.code.items.len % 64 != 0) try bytes(a, &.{0xcc});
    a.bind(mask);
    for (0..32) |i| try bytes(a, &.{@intCast((i % 16) ^ 3)});
    a.bind(magic);
    try literal(a, reciprocal);
    a.bind(divisor);
    try literal(a, modulus);
    try a.resolve();
    return end;
}

test "VEX extension bits, SIB and forced zero displacement" {
    var a = Asm.init(std.testing.allocator);
    defer a.deinit();
    try vex(&a, 1, 1, false, true, 0xef, 8, 9, .{ .reg = 10 });
    try vex(&a, 1, 2, false, true, 0x6f, 15, 0, .{ .mem = .{ .base = .r12, .disp = 32 } });
    try vex(&a, 1, 2, false, true, 0x6f, 0, 0, .{ .mem = .{ .base = .r13 } });
    try std.testing.expectEqualSlices(u8, &.{ 0xc4, 0x41, 0x35, 0xef, 0xc2, 0xc4, 0x41, 0x7e, 0x6f, 0x7c, 0x24, 0x20, 0xc4, 0xc1, 0x7e, 0x6f, 0x45, 0x00 }, a.code.items);
}
