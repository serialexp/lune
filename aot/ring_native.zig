//! Copy a linked, position-independent x86-64-v3 stencil and the source plan
//! into one registered mapping. All branches stay inside this image.
const std = @import("std");
const builtin = @import("builtin");
const pages = @import("../src/nativegen_mcode.zig");
const ring = @import("ring.zig");

const Entry = fn (u32, u32) callconv(.c) u32;
const supported = pages.is_x64_linux and std.Target.x86.featureSetHas(builtin.cpu.features, .bmi2);
const max_n = 1_000_000;
const max_t = 4096;
const cutoff = 8;

pub const Kernel = struct {
    page: pages.ExecPage,

    pub fn run(self: *const Kernel, n: u32, t: u32) !u32 {
        if (n > max_n or t == 0 or t > max_t) return error.OutsideContract;
        return self.page.entry(Entry)(n, t);
    }

    pub fn deinit(self: *Kernel) void {
        self.page.deinit();
    }
};

const data_at = 2048;
const stencil = @embedFile("ring-template");
const Values = @import("ring_layout.zig").Operands;
const Bound = @import("stencil.zig").Stencil(@embedFile("ring-bound"), Values);

fn operands(plan: *const ring.Plan) ?Values {
    const f = plan.fold;
    // The prefix imulq sign-extends its immediate. Period two has a
    // multiplier of 2^31, so keep that case on the ordinary stencil.
    if (plan.bucket_mul > 0x7fffffff) return null;
    const q = @import("reciprocal.zig").fullRange(f.modulus) orelse return null;
    return .{ .modulus = f.modulus, .period = f.period, .bucket = plan.bucket_mul, .reciprocal = q.multiplier, .shift = q.shift, .last = f.period - 1 };
}
const image_len = data_at + @sizeOf(ring.Plan);

/// `plan` must have been certified by ring.prepare. The image owns a snapshot
/// of its data; neither the caller's allocation nor the Kernel's address is
/// part of the emitted ABI.
pub fn build(gpa: std.mem.Allocator, plan: *const ring.Plan, observer: anytype) !Kernel {
    return materialize(gpa, plan, observer, stencil, operands(plan));
}

pub fn buildStencil(gpa: std.mem.Allocator, plan: *const ring.Plan, observer: anytype, comptime code: []const u8) !Kernel {
    return materialize(gpa, plan, observer, code, null);
}

fn materialize(gpa: std.mem.Allocator, plan: *const ring.Plan, observer: anytype, comptime code: []const u8, values: ?Values) !Kernel {
    if (comptime !supported) return error.UnsupportedTarget;
    const image = try gpa.alloc(u8, image_len);
    defer gpa.free(image);
    @memset(image[0..data_at], 0xcc);
    if (values) |v| Bound.fill(image[0..Bound.code.len], v) else @memcpy(image[0..code.len], code);
    @memcpy(image[data_at..], std.mem.asBytes(plan));
    if (@TypeOf(observer) != void) observer.mark(.emit);
    return .{ .page = try pages.mapExecutable(image) };
}

const measured_fold = ring.Fold{ .base = 31, .period = 13, .modulus = 1_000_000_007, .intercept = 1, .slope = 1, .initial = 0 };

fn incremental(f: ring.Fold, n: u32, t: u32) u32 {
    // Independent oracle uses the real slot sequence and ordinary remainder,
    // not the prepared coefficients or the phase solver.
    var slots: [max_t]u32 = undefined;
    var weighted: u64 = 0;
    for (slots[0..t], 1..) |*slot, i| {
        slot.* = @intCast(i % f.period);
        weighted += (@as(u64, i) * f.slope + f.intercept) * slot.*;
    }
    var checksum: u64 = f.initial;
    for (1..@as(usize, n) + 1) |r| {
        checksum = (f.base * checksum + weighted) % f.modulus;
        const i = r % t;
        const value: u32 = @intCast(r % f.period);
        const weight = @as(u64, i + 1) * f.slope + f.intercept;
        weighted = weighted - weight * slots[i] + weight * value;
        slots[i] = value;
    }
    return @intCast(checksum);
}

test "ring native prefix, direct and reconstructed paths match the independent slot recurrence" {
    if (comptime !supported) return error.SkipZigTest;
    for ([_]ring.Fold{
        measured_fold,
        .{ .base = 31, .period = 2, .modulus = 1_000_000_007, .intercept = 1, .slope = 1, .initial = 7 },
        // Even lengths have unit multiplier: reconstruct from mean-zero anchors.
        .{ .base = 16777258, .period = 13, .modulus = 16777259, .intercept = 0, .slope = 1, .initial = 7 },
        .{ .base = 5, .period = 4, .modulus = 1_000_000_007, .intercept = 2, .slope = 0, .initial = 42 },
        .{ .base = 31, .period = 13, .modulus = 100160063, .intercept = 1, .slope = 1, .initial = 7 },
        .{ .base = 17, .period = 7, .modulus = 998244353, .intercept = 3, .slope = 2, .initial = 91 },
    }) |fold| {
        const plan = try ring.prepare(fold);
        var kernel = try build(std.testing.allocator, &plan, {});
        defer kernel.deinit();
        for (1..89) |i| {
            const t: u32 = @intCast(i);
            for ([_]u32{ 0, t - 1, t, t + 1, 13 * t + 3, 1023, 1024, 1025 }) |n|
                try std.testing.expectEqual(incremental(fold, n, t), try kernel.run(n, t));
        }
        for ([_]u32{ 1, 16, 64, cutoff, cutoff + 1, max_t }) |t|
            try std.testing.expectEqual(incremental(fold, max_n, t), try kernel.run(max_n, t));
        for ([_]u32{ 0, max_t - 1, max_t, max_t + 1 }) |n|
            try std.testing.expectEqual(incremental(fold, n, max_t), try kernel.run(n, max_t));
        try std.testing.expectError(error.OutsideContract, kernel.run(max_n + 1, 1));
        try std.testing.expectError(error.OutsideContract, kernel.run(0, 0));
        try std.testing.expectError(error.OutsideContract, kernel.run(0, max_t + 1));
    }
}

test "ring image owns the plan and uses deterministic bytes at different addresses" {
    if (comptime !supported) return error.SkipZigTest;
    const observer = struct {
        count: usize = 0,
        fn mark(self: *@This(), stage: enum { emit }) void {
            switch (stage) {
                .emit => self.count += 1,
            }
        }
    };
    var events: observer = .{};
    var plan = try ring.prepare(measured_fold);
    try std.testing.expectError(error.OutOfMemory, build(std.testing.failing_allocator, &plan, &events));
    try std.testing.expectEqual(@as(usize, 0), events.count);
    var first = try build(std.testing.allocator, &plan, &events);
    defer first.deinit();
    var second = try build(std.testing.allocator, &plan, &events);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 2), events.count);
    try std.testing.expect(first.page.code.ptr != second.page.code.ptr);
    try std.testing.expectEqualSlices(u8, first.page.code, second.page.code);
    // Reuse the source plan after emitting, including all coefficients and the
    // power tables. Previously mapped images must not depend on it.
    plan = try ring.prepare(.{ .base = 17, .period = 7, .modulus = 998244353, .intercept = 3, .slope = 2, .initial = 91 });
    for ([_]u32{ 1, 20000 }) |n| {
        try std.testing.expectEqual(incremental(measured_fold, n, 64), try first.run(n, 64));
    }
    try std.testing.expectEqual(incremental(measured_fold, 20000, max_t), try second.run(20000, max_t));
}
test "ring image contains the complete linked stencil and only source-owned data" {
    if (comptime !supported) return error.SkipZigTest;
    const plan = try ring.prepare(measured_fold);
    var kernel = try build(std.testing.allocator, &plan, {});
    defer kernel.deinit();
    var expected: [Bound.code.len]u8 = undefined;
    Bound.fill(&expected, operands(&plan).?);
    try std.testing.expectEqualSlices(u8, &expected, kernel.page.code[0..expected.len]);
    for (kernel.page.code[expected.len..data_at]) |byte| try std.testing.expectEqual(0xcc, byte);
    try std.testing.expectEqualSlices(u8, std.mem.asBytes(&plan), kernel.page.code[data_at..]);
}
test "sign-extended phase operand falls back to unchanged generic image" {
    if (comptime !supported) return error.SkipZigTest;
    var fold = measured_fold;
    fold.period = 2;
    const plan = try ring.prepare(fold);
    try std.testing.expect(operands(&plan) == null);
    var kernel = try build(std.testing.allocator, &plan, {});
    defer kernel.deinit();
    try std.testing.expectEqualSlices(u8, stencil, kernel.page.code[0..stencil.len]);
}
