//! SysV leaf lowering. Preserve the independent witness's layout, including
//! GAS short branches. Data follows code at a 32-byte boundary.
const std = @import("std");
const x = @import("../src/x64.zig");
const pages = @import("../src/nativegen_mcode.zig");
const grid = @import("grid.zig");
const enc = @import("machine_x64.zig");
const bytes = enc.bytes;
const vex = enc.vex;
const Asm = x.Assembler;

pub const Kernel = struct {
    page: pages.ExecPage,
    limit: u32,
    corrections: usize,

    pub fn deinit(self: *Kernel) void {
        self.page.deinit();
    }

    pub fn run(self: *const Kernel, n: u32) !f64 {
        if (n > self.limit) return error.OutsideCertificate;
        try checkControls();
        return self.page.entry(fn (u32) callconv(.c) f64)(n);
    }
};

fn checkControls() !void {
    // Sticky flags are not observable; require default control bits.
    var mxcsr: u32 = undefined;
    asm volatile ("stmxcsr %[out]"
        : [out] "=m" (mxcsr),
    );
    if (mxcsr & 0xffc0 != 0x1f80) return error.FloatEnvironment;
}

fn short(a: *Asm, opcode: u8) !usize {
    try bytes(a, &.{ opcode, 0 });
    return a.code.items.len;
}

fn patch(a: *Asm, end: usize, target: usize) !void {
    const distance = @as(i64, @intCast(target)) - @as(i64, @intCast(end));
    if (distance < -128 or distance > 127) return error.ShortBranchRange;
    a.code.items[end - 1] = @bitCast(@as(i8, @intCast(distance)));
}

/// Emit an already-certified image into a fresh, zero-based assembler.
pub fn emit(a: *Asm, p: *const grid.Plan) !void {
    const f = p.fold;
    var den: [8]x.Label = undefined;
    for (&den) |*l| l.* = try a.label();
    const stride = try a.label();
    const numerator = try a.label();
    const bias = try a.label();
    const scale = try a.label();
    const step = try a.label();
    const flip = try a.label();
    const events = try a.label();
    const loop = try a.label();
    const tail = try a.label();
    try vex(a, 1, 1, false, false, 0x57, 0, 0, .{ .reg = 0 }); // +0
    try bytes(a, &.{ 0x31, 0xc9, 0x83, 0xff, 34 }); // xor ecx,ecx; cmp edi,34
    try a.jcc(.b, tail);
    try bytes(a, &.{ 0x8d, 0x4f, 0xfe, 0x83, 0xe1, 0xe0 }); // (n-2) & -32
    try bytes(a, &.{ 0x89, 0xc8, 0xc1, 0xe8, 5 }); // eax = vector trips
    try vex(a, 1, 1, false, true, 0x28, 1, 0, .{ .rip = stride });
    try vex(a, 2, 1, false, true, 0x19, 2, 0, .{ .rip = numerator });
    try vex(a, 2, 1, false, true, 0x19, 3, 0, .{ .rip = bias });
    for (den, 4..) |l, i| try vex(a, 1, 1, false, true, 0x28, @intCast(i), 0, .{ .rip = l });
    try bytes(a, &.{ 0x66, 0x66, 0x2e, 0x0f, 0x1f, 0x84, 0, 0, 0, 0, 0, 0x90 }); // align 64
    a.bind(loop);
    for (4..12) |i| {
        const r: u4 = @intCast(i);
        try vex(a, 1, 1, false, true, 0x5e, 12, 2, .{ .reg = r }); // divide
        try vex(a, 1, 1, false, true, 0x58, r, r, .{ .reg = 1 }); // advance
        try vex(a, 1, 1, false, true, 0x58, 12, 12, .{ .reg = 3 }); // bias
        try vex(a, 1, 1, false, true, 0xd4, 0, 0, .{ .reg = 12 }); // accumulate bits
    }
    try bytes(a, &.{ 0xff, 0xc8 }); // dec eax
    try a.jcc(.ne, loop);
    try vex(a, 3, 1, false, true, 0x39, 0, 0, .{ .reg = 1 });
    try bytes(a, &.{1}); // upper half
    try vex(a, 1, 1, false, false, 0xd4, 0, 0, .{ .reg = 1 });
    try vex(a, 3, 1, true, false, 0x16, 0, 0, .{ .reg = 0 });
    try bytes(a, &.{1}); // high qword to rax
    try vex(a, 1, 1, true, false, 0x7e, 0, 0, .{ .reg = 2 }); // low to rdx
    try a.addRegReg(.rax, .rdx);
    try a.movRegImm64(.rdx, @bitCast(p.bias));
    try a.imulRegReg(.rdx, .rcx);
    try a.subRegReg(.rax, .rdx);
    try a.movRegImm64(.rdx, @bitCast(p.prefix));
    try a.addRegReg(.rax, .rdx);
    try bytes(a, &.{ 0x83, 0xc1, 2, 0x48, 0x8d, 0x15 }); // ecx += 2; lea rdx,events
    try a.recordFixup(events);
    const correct = a.code.items.len;
    try bytes(a, &.{ 0x3b, 0x0a }); // cmp ecx,[rdx]
    const ready = try short(a, 0x76);
    try bytes(a, &.{ 0x4c, 0x63, 0x42, 4 }); // sign extend correction
    try a.addRegReg(.rax, .r8);
    try bytes(a, &.{ 0x48, 0x83, 0xc2, 8 });
    try patch(a, try short(a, 0xeb), correct);
    try patch(a, ready, a.code.items.len);
    try vex(a, 1, 1, true, false, 0x6e, 0, 0, .{ .reg = 0 });
    a.bind(tail);
    try bytes(a, &.{ 0x39, 0xf9 }); // cmp ecx,edi
    const done = try short(a, 0x74);
    if (f.stride == 2 and f.intercept <= 127) {
        try bytes(a, &.{ 0x8d, 0x44, 0x09, @intCast(f.intercept) }); // lea eax,[2*rcx+b]
    } else {
        try a.imulRegRegImm32(.rax, .rcx, @intCast(f.stride));
        try a.addRegImm32(.rax, @intCast(f.intercept));
    }
    try vex(a, 1, 3, false, false, 0x2a, 1, 0, .{ .reg = 0 });
    try vex(a, 1, 3, false, false, 0x10, 2, 0, .{ .rip = numerator });
    const scalar = a.code.items.len;
    try vex(a, 1, 3, false, false, 0x5e, 3, 2, .{ .reg = 1 });
    try vex(a, 1, 3, false, false, 0x58, 0, 0, .{ .reg = 3 });
    try vex(a, 1, 3, false, false, 0x58, 1, 1, .{ .rip = step });
    try vex(a, 1, 3, false, false, 0x59, 2, 2, .{ .rip = flip });
    try bytes(a, &.{ 0xff, 0xc1, 0x39, 0xf9 }); // inc ecx; cmp ecx,edi
    try patch(a, try short(a, 0x72), scalar);
    try patch(a, done, a.code.items.len);
    try vex(a, 1, 3, false, false, 0x59, 0, 0, .{ .rip = scale });
    try bytes(a, &.{ 0xc5, 0xf8, 0x77 });
    try a.ret();
    while (a.code.items.len % 32 != 0) try bytes(a, &.{0});
    for (den, 0..) |l, i| {
        a.bind(l);
        for (0..4) |j| {
            const d = f.denominator(@intCast(2 + 4 * i + j));
            try enc.literal(a, @bitCast(if (j % 2 == 0) d else -d));
        }
    }
    a.bind(stride);
    const delta: f64 = @floatFromInt(f.stride);
    for (0..4) |j| try enc.literal(a, @bitCast(delta * (if (j % 2 == 0) @as(f64, 32) else -32)));
    for ([_]x.Label{ bias, numerator, scale, step, flip }, [_]f64{ p.bias, f.numerator, f.scale, delta, -1 }) |l, v| {
        a.bind(l);
        try enc.literal(a, @bitCast(v));
    }
    a.bind(events);
    for (p.events[0..p.count]) |event| try enc.literal(a, @as(u64, @as(u32, @bitCast(event.delta))) << 32 | event.index);
    try enc.literal(a, p.limit);
    try a.resolve();
}

pub fn build(gpa: std.mem.Allocator, fold: grid.Fold, limit: u32, budget: u32) !Kernel {
    return buildObserved(gpa, fold, limit, budget, {});
}

pub fn buildObserved(gpa: std.mem.Allocator, fold: grid.Fold, limit: u32, budget: u32, observer: anytype) !Kernel {
    if (!pages.is_x64_linux or !std.Target.x86.featureSetHas(@import("builtin").cpu.features, .avx2)) return error.UnsupportedTarget;
    try checkControls();
    const plan = if (@TypeOf(observer) == void)
        try grid.certify(fold, limit, budget, .filtered, null)
    else
        try grid.certify(fold, limit, budget, observer.strategy, &observer.stats);
    if (@TypeOf(observer) != void) observer.mark(.prove);
    var a = Asm.init(gpa);
    defer a.deinit();
    try emit(&a, &plan);
    if (@TypeOf(observer) != void) observer.mark(.emit);
    return .{ .page = try pages.mapExecutable(a.code.items), .limit = limit, .corrections = plan.count };
}

test "hand-built effects agree at every tail and reject uncertified calls" {
    for ([_]grid.Fold{
        .{ .numerator = 1, .stride = 2, .intercept = 1, .scale = 4 },
        .{ .numerator = 2, .stride = 4, .intercept = 1, .scale = 3 },
    }) |fold| {
        var kernel = build(std.testing.allocator, fold, 1024, 1024) catch |err| switch (err) {
            error.UnsupportedTarget => return error.SkipZigTest,
            else => return err,
        };
        defer kernel.deinit();
        var sum: f64 = 0;
        for (0..1025) |k| {
            const result = try kernel.run(@intCast(k));
            try std.testing.expect(@as(u64, @bitCast(result)) == @as(u64, @bitCast(sum * fold.scale)));
            sum += fold.term(@intCast(k));
        }
        try std.testing.expectError(error.OutsideCertificate, kernel.run(1025));
    }
}
