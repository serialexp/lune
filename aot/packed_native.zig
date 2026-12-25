//! Checked handoff from packed_lower.Plan to typed machine instructions.
const std = @import("std");
const x = @import("../src/x64.zig");
const m = @import("machine.zig");
const enc = @import("machine_x64.zig");
const pages = @import("../src/nativegen_mcode.zig");
const builtin = @import("builtin");

pub const Reduction = enum { direct, divide, early };
pub const Plan = struct {
    count: u8 = 10,
    first: u8 = 8,
    last: u8 = 32,
    patch: u8 = 2,
    checksum: u8 = 2,
    rebuild: bool = false,
    mask: bool = false,
    clean: bool = false,
    reduction: Reduction = .direct,
    modulus: u32 = 1000000007,

    pub fn validate(self: Plan) !void {
        if (self.count == 0 or self.count > 16 or self.modulus < 2) return error.InvalidPlan;
        const n = self.count * 4;
        if (self.patch < 2 or self.patch >= n + 2 or self.checksum < 2 or self.checksum > n - 2 or self.checksum % 4 != 2) return error.InvalidPlan;
        if (!width(self.first) or self.first > n or (self.last != 0 and (!width(self.last) or self.last >= n)) or self.first + self.last < n) return error.InvalidPlan;
        if (self.rebuild and (self.patch != 2 or self.checksum != 2 or self.first != 8 or n < 9)) return error.InvalidPlan;
        if (self.reduction == .early and self.modulus >= 1 << 31) return error.InvalidPlan;
        const limit: u128 = 0xffffffff + @as(u128, if (self.reduction == .direct) self.modulus - 1 else 0);
        const base = @as(u128, 1) << 64;
        if (self.reduction != .divide and limit * (@as(u128, self.magic()) * self.modulus - base) >= base) return error.InvalidPlan;
    }
    fn width(n: u8) bool {
        return n == 4 or n == 8 or n == 16 or n == 32;
    }
    fn magic(self: Plan) u64 {
        return 0xffffffffffffffff / @as(u64, self.modulus) + 1;
    }
};

const vec: m.Value = .{ .bank = .vec };
const gp: m.Value = .{ .bank = .gp };
const acc: m.Value = .{ .bank = .gp, .fixed = @backingInt(x.Reg.rax) };
const high: m.Value = .{ .bank = .gp, .fixed = @backingInt(x.Reg.rdx) };
const accumulator: m.Mem = .{ .base = .r8 };

pub fn lower(plan: Plan) !m.Program {
    try plan.validate();
    var p: m.Program = .{};
    var prefix: ?m.Id = null;
    if (plan.rebuild) prefix = try p.define(acc, .{ .op = .load, .mem = .{ .base = .rdi, .disp = 3 } });
    try p.append(.{ .op = .patch, .mem = .{ .base = .rdi, .disp = plan.patch } });
    if (plan.rebuild) {
        const shifted = try p.define(gp, .{ .op = .shl, .lhs = prefix, .imm = 8, .tied = true });
        prefix = try p.define(gp, .{ .op = .merge_byte, .lhs = shifted, .tied = true });
    }
    const mask = if (plan.mask) try p.define(.{ .bank = .vec, .prefer = 3 }, .{ .op = .mask, .width = .y }) else null;
    var diff: ?m.Id = null;
    for ([_]u8{ plan.first, plan.last }, 0..) |bytes, i| {
        if (bytes == 0) break;
        const w: m.Width = @fromBackingInt(@intCast(bytes));
        const off: i32 = if (i == 0) 0 else plan.count * 4 - bytes;
        const input = if (i == 0 and plan.rebuild)
            try p.define(vec, .{ .op = .from_gp, .lhs = prefix })
        else
            try p.define(vec, .{ .op = .vload, .width = w, .mem = .{ .base = .rdi, .disp = off + 2 } });
        const shuffle: m.Op = if (plan.mask) .shuffle else .shuffle_mem;
        const native = try p.define(vec, .{ .op = shuffle, .width = w, .lhs = input, .rhs = mask });
        try p.append(.{ .op = .vstore, .width = w, .lhs = native, .mem = .{ .base = .rsi, .disp = off } });
        const encoded = try p.define(vec, .{ .op = shuffle, .width = w, .lhs = native, .rhs = mask, .reuse = true });
        try p.append(.{ .op = .vstore, .width = w, .lhs = encoded, .mem = .{ .base = .rdx, .disp = off + 2 } });
        const delta = try p.define(vec, .{ .op = .vxor, .width = w, .lhs = encoded, .rhs = input, .reuse = i != 0 });
        diff = if (diff) |old| try p.define(vec, .{ .op = .vor, .width = .y, .lhs = old, .rhs = delta, .reuse = true }) else delta;
    }
    const header = @as(u32, plan.count) << 8;
    try p.append(.{ .op = .header, .mem = .{ .base = .rdx }, .imm = header });
    try p.append(.{ .op = .check, .mem = .{ .base = .rdi }, .imm = header });
    try p.append(.{ .op = .reject });
    try p.append(.{ .op = .vtest, .lhs = diff, .width = .y });
    try p.append(.{ .op = .reject });
    // Output pointer is dead. MUL/DIV require RAX and define both RDX:RAX.
    var word = if (prefix) |v| try p.define(acc, .{ .op = .bswap, .lhs = v, .tied = true }) else try p.define(acc, .{ .op = .movbe, .mem = .{ .base = .rdi, .disp = plan.checksum } });
    if (plan.reduction != .early) word = try p.define(acc, .{ .op = .add, .lhs = word, .mem = accumulator, .tied = true });
    var result: m.Id = undefined;
    if (plan.reduction == .divide) {
        const zero = try p.define(high, .{ .op = .zero });
        result = try p.define(high, .{ .op = .div, .lhs = word, .rhs = zero, .clobber = .rax });
    } else {
        const product = try p.define(acc, .{ .op = .imul, .lhs = word, .tied = true });
        result = try p.define(high, .{ .op = .mul, .lhs = product, .clobber = .rax });
    }
    if (plan.reduction == .early) {
        const added = try p.define(gp, .{ .op = .add, .lhs = result, .mem = accumulator, .tied = true });
        const saved = try p.define(gp, .{ .op = .copy, .lhs = added });
        const reduced = try p.define(gp, .{ .op = .sub, .lhs = added, .imm = plan.modulus, .tied = true });
        result = try p.define(gp, .{ .op = .cmovb, .lhs = reduced, .rhs = saved, .tied = true });
    }
    try p.append(.{ .op = .store, .lhs = result, .mem = accumulator });
    try p.append(.{ .op = .success });
    if (plan.clean) try p.append(.{ .op = .clear });
    try p.append(.{ .op = .ret });
    return p;
}

pub const Entry = fn ([*]u8, [*]u32, [*]u8, u32, *u64) callconv(.c) c_int;
pub const Kernel = struct {
    page: pages.ExecPage,
    end: usize,
    pub fn entry(self: Kernel) *const Entry {
        return @ptrCast(self.page.code.ptr + enc.start);
    }
    pub fn deinit(self: *Kernel) void {
        self.page.deinit();
    }
};

/// One assignment policy for both pricing and final emission. RDX is only
/// defined after the output stores; no callee-saved registers are available.
pub fn allocate(program: *const m.Program) !m.Allocation {
    return m.allocate(program, 0x605, 0xffff);
}

pub fn build(gpa: std.mem.Allocator, plan: Plan) !Kernel {
    const has = std.Target.x86.featureSetHas;
    if (!pages.is_x64_linux or !has(builtin.cpu.features, .avx2) or !has(builtin.cpu.features, .movbe)) return error.UnsupportedTarget;
    const program = try lower(plan);
    const regs = try allocate(&program);
    var a = x.Assembler.init(gpa);
    defer a.deinit();
    const end = try enc.emit(&a, &program, &regs, plan.magic(), plan.modulus);
    return .{ .page = try pages.mapExecutable(a.code.items), .end = end };
}

test "direct round trip" {
    var kernel = build(std.testing.allocator, .{}) catch |err| switch (err) {
        error.UnsupportedTarget => return error.SkipZigTest,
        else => return err,
    };
    defer kernel.deinit();
    var wire: [42]u8 = @splat(0);
    wire[1] = 10;
    var out: [42]u8 = undefined;
    var values: [10]u32 = undefined;
    var checksum: u64 = 0;
    try std.testing.expect(kernel.entry()(&wire, &values, &out, 1, &checksum) == 1);
    try std.testing.expect(checksum == 1 << 24);
}

/// Independent byte arithmetic, including arbitrary payloads and a bad header.
/// Exercise both unaligned buffers and aligned destinations, with red zones.
pub fn verify(kernel: Kernel, plan: Plan) !void {
    const n: usize = plan.count;
    const size = 2 + 4 * n;
    var seed: u32 = 123456789;
    for (0..2048) |i| {
        var wire: [72]u8 align(64) = @splat(0xa5);
        var out: [72]u8 align(64) = @splat(0xcd);
        var values: [18]u32 align(64) = @splat(0xdeadbeef);
        const off = i % 3;
        const w = wire[off..][0..size];
        const valid = i % 17 != 0;
        w[0] = @intFromBool(!valid);
        w[1] = plan.count;
        for (w[2..]) |*byte| {
            seed = seed *% 1664525 +% 1013904223;
            byte.* = @truncate(seed >> 24);
        }
        const left: u32 = if (i == 0) 0xffffffff else @intCast(i);
        var sum: u64 = if (i % 2 == 0) plan.modulus - 1 else seed % plan.modulus;
        var expected = wire;
        expected[off + plan.patch] = @truncate(left);
        var encoded = out;
        @memcpy(encoded[off..][0..size], expected[off..][0..size]);
        encoded[off] = 0;
        const word = std.mem.readInt(u32, expected[off + plan.checksum ..][0..4], .big);
        const want = if (valid) (sum + word) % plan.modulus else sum;
        const ok = kernel.entry()(w.ptr, values[1..].ptr, out[off..].ptr, left, &sum);
        if (ok != @as(c_int, @intFromBool(valid)) or sum != want or !std.mem.eql(u8, &wire, &expected) or !std.mem.eql(u8, &out, &encoded)) return error.WrongResult;
        for (values, 0..) |v, j| {
            const ref: u32 = if (j == 0 or j > n) 0xdeadbeef else std.mem.readInt(u32, expected[off + 2 + 4 * (j - 1) ..][0..4], .big);
            if (v != ref) return error.WrongValue;
        }
    }
}

test "reject invalid extents, shifted overreads and unsupported reductions before emission" {
    for ([_]Plan{ .{ .count = 0 }, .{ .first = 7 }, .{ .last = 16 }, .{ .checksum = 3 }, .{ .patch = 42 }, .{ .count = 2, .last = 0, .rebuild = true }, .{ .modulus = 0 }, .{ .modulus = 0xffffffff }, .{ .modulus = 0x80000000, .reduction = .early } }) |bad| {
        try std.testing.expectError(error.InvalidPlan, lower(bad));
    }
}

test "guard both ends of direct input, materialized values and output" {
    const page = std.heap.pageSize();
    const mem = try std.posix.mmap(null, 7 * page, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    for ([_]usize{ 1, 3, 5 }) |i| {
        try std.testing.expect(std.posix.errno(std.os.linux.mprotect(mem.ptr + i * page, page, .{ .READ = true, .WRITE = true })) == .SUCCESS);
    }
    for ([_]Plan{ .{}, .{ .rebuild = true, .mask = true, .reduction = .early }, .{ .first = 16, .reduction = .divide }, .{ .first = 32, .last = 8, .clean = true } }) |plan| {
        var kernel = build(std.testing.allocator, plan) catch |err| switch (err) {
            error.UnsupportedTarget => return error.SkipZigTest,
            else => return err,
        };
        defer kernel.deinit();
        try verify(kernel, plan);
        for ([_]bool{ false, true }) |tail| {
            const w = mem[if (tail) 2 * page - 42 else page..][0..42];
            const v: [*]u32 = @ptrCast(@alignCast(mem.ptr + (if (tail) 4 * page - 40 else 3 * page)));
            const out = mem[if (tail) 6 * page - 42 else 5 * page..][0..42];
            @memset(w, 0xff);
            w[0] = 0;
            w[1] = 10;
            var checksum: u64 = 1000000006;
            try std.testing.expect(kernel.entry()(w, v, out, 255, &checksum) == 1);
            try std.testing.expectEqualSlices(u8, w, out);
            for (v[0..10]) |word| try std.testing.expect(word == 0xffffffff);
            try std.testing.expect(checksum == 0xfffffffe % 1000000007);
        }
    }
}
