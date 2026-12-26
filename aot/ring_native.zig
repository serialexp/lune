//! Direct Linux SysV lowering of the measured 10fs straight path. No host
//! addresses in the image: rows, powers and Fold are co-located with code and
//! mapped RX. The Zig recovery address travels in a hidden third ABI argument.
const std = @import("std");
const builtin = @import("builtin");
const pages = @import("../src/nativegen_mcode.zig");
const ring = @import("ring.zig");

const Fallback = *const fn (*const ring.Fold, u32, u32) callconv(.c) u32;
const Entry = fn (u32, u32, Fallback) callconv(.c) u32;
const supported = pages.is_x64_linux and std.Target.x86.featureSetHas(builtin.cpu.features, .bmi2);
const max_n = 1_000_000;
const max_t = 4096;
const cutoff = 88;

pub const Kernel = struct {
    page: pages.ExecPage,

    pub fn run(self: *const Kernel, n: u32, t: u32) !u32 {
        if (n > max_n or t == 0 or t > max_t) return error.OutsideContract;
        return self.page.entry(Entry)(n, t, &ring.fallback);
    }

    pub fn deinit(self: *Kernel) void {
        self.page.deinit();
    }
};

const rows_at = 256; // 64-byte-aligned data following the fixed instruction area.
const row_size = @sizeOf([64]u64);
const low_at = rows_at + cutoff * row_size;
const high_at = low_at + @sizeOf([1024]u32);
const fold_at = high_at + @sizeOf([977]u64);
const image_len = fold_at + @sizeOf(ring.Fold);

// Fixed registers and instruction forms are intentional; use a single fixed
// scratch image and patch only local offsets and the two plan immediates.
const Encoder = struct {
    code: *[rows_at]u8,
    pos: usize = 0,

    fn bytes(e: *Encoder, comptime op: []const u8) void {
        @memcpy(e.code[e.pos..][0..op.len], op);
        e.pos += op.len;
    }

    fn imm32(e: *Encoder, imm: u32) void {
        std.mem.writeInt(u32, e.code[e.pos..][0..4], imm, .little);
        e.pos += 4;
    }

    fn patch(e: *Encoder, comptime T: type, end: usize, target: usize) void {
        const disp: T = @intCast(@as(isize, @intCast(target)) - @as(isize, @intCast(end)));
        const width = @sizeOf(T);
        std.mem.writeInt(T, e.code[end - width ..][0..width], disp, .little);
    }

    fn rip(e: *Encoder, comptime op: []const u8, target: usize) void {
        e.bytes(op);
        e.imm32(0);
        e.patch(i32, e.pos, target);
    }
};

fn encode(code: *[rows_at]u8, bucket_mul: u32, modulus: u32) void {
    @memset(code, 0xcc);
    var e = Encoder{ .code = code };
    e.bytes(&.{ 0x55, 0x48, 0x89, 0xe5 }); // push rbp; mov rbp,rsp
    e.bytes(&.{ 0x83, 0xfe, cutoff + 1, 0x72, 0x06 }); // cmp esi,89; jb cached
    e.bytes(&.{ 0x5d, 0xe9 }); // pop rbp; jmp recovery
    e.imm32(0);
    const large_end = e.pos;

    // The reference uses absolute disp32 relocations. x86 cannot combine RIP
    // and a scaled index, so load the table base into otherwise-unused r9;
    // only those five relocated memory operands use the extra register.
    e.rip(&.{ 0x4c, 0x8d, 0x0d }, rows_at); // lea r9,[rip+rows]
    e.bytes(&.{ 0x89, 0xf0 }); // mov eax,esi
    e.bytes(&.{ 0x48, 0xc1, 0xe0, 9 }); // shl rax,9 (t * row_size)
    e.bytes(&.{ 0x89, 0xf9 }); // mov ecx,edi
    e.bytes(&.{ 0x49, 0x0f, 0xaf, 0x8c, 0x01 }); // imul rcx,[r9+rax-392]
    e.imm32(@bitCast(@as(i32, 15 * 8 - row_size)));
    e.bytes(&.{ 0x48, 0xc1, 0xe9, 32 }); // shr rcx,32: q = n / t
    e.bytes(&.{ 0x0f, 0x84 }); // je short prefix recovery; n,t,helper are still intact
    e.imm32(0);
    const prefix_end = e.pos;
    e.bytes(&.{ 0x49, 0x8d, 0x04, 0x01 }); // lea rax,[r9+rax]: one row past row base
    e.bytes(&.{ 0x0f, 0xaf, 0xf1, 0x89, 0xfa, 0x29, 0xf2 }); // imul esi,ecx; mov edx,edi; sub edx,esi: j = n - q*t
    e.bytes(&.{ 0x69, 0xc9 }); // imul ecx,ecx,bucket_mul
    e.imm32(bucket_mul);
    e.bytes(&.{ 0x69, 0xf7 }); // imul esi,edi,bucket_mul
    e.imm32(bucket_mul);
    e.bytes(&.{ 0xc1, 0xe9, 28, 0xc1, 0xee, 28 }); // shr ecx,28; shr esi,28: buckets for q,n
    e.bytes(&.{ 0x4c, 0x8b, 0x44, 0xf0, 0x80 }); // mov r8,[rax+rsi*8-128]: constant
    e.bytes(&.{ 0x4c, 0x03, 0x84, 0xc8, 0x80, 0xfe, 0xff, 0xff }); // add r8,[rax+rcx*8-384]: + K
    e.bytes(&.{ 0x48, 0x8b, 0xb4, 0xf0, 0x00, 0xff, 0xff, 0xff }); // mov rsi,[rax+rsi*8-256]: slope
    e.bytes(&.{ 0x48, 0x0f, 0xaf, 0xf2, 0x4c, 0x01, 0xc6 }); // imul rsi,rdx; add rsi,r8: tail
    e.bytes(&.{ 0x45, 0x8b, 0x84, 0x91 }); // mov r8d,[r9+rdx*4+low]
    e.imm32(low_at - rows_at);
    e.bytes(&.{ 0x4c, 0x0f, 0xaf, 0x84, 0xc8, 0x00, 0xfe, 0xff, 0xff }); // imul r8,[rax+rcx*8-512]: block
    e.bytes(&.{ 0x89, 0xf9, 0xc1, 0xe9, 10 }); // mov ecx,edi; shr ecx,10: high digit
    e.bytes(&.{ 0x81, 0xe7, 0xff, 0x03, 0x00, 0x00 }); // and edi,1023: low digit
    e.bytes(&.{ 0x41, 0x8b, 0x94, 0xb9 }); // mov edx,[r9+rdi*4+low]
    e.imm32(low_at - rows_at);
    e.bytes(&.{ 0x49, 0x0f, 0xaf, 0x94, 0xc9 }); // imul rdx,[r9+rcx*8+high]
    e.imm32(high_at - rows_at);
    e.bytes(&.{0xb9}); // mov ecx,modulus
    e.imm32(modulus);
    e.bytes(&.{ 0xc4, 0xe2, 0xeb, 0xf6, 0xd1 }); // mulx rdx,rdx,rcx: high half, radix power
    e.bytes(&.{ 0x48, 0x0f, 0xaf, 0x90, 0x28, 0xfe, 0xff, 0xff }); // imul rdx,[rax-472]: A
    e.bytes(&.{ 0x48, 0x01, 0xf2, 0x4c, 0x01, 0xc2 }); // add rdx,rsi; add rdx,r8
    e.bytes(&.{ 0xc4, 0xe2, 0xfb, 0xf6, 0xc1 }); // mulx rax,rax,rcx: high half, result
    e.bytes(&.{ 0x5d, 0xc3 }); // pop rbp; ret

    e.patch(i32, prefix_end, e.pos);
    e.bytes(&.{0x5d}); // restore caller frame before tail-jumping
    e.patch(i32, large_end, e.pos); // large-length guard already popped rbp
    e.bytes(&.{ 0x48, 0x89, 0xd0, 0x89, 0xf2, 0x89, 0xfe }); // mov rax,rdx; mov edx,esi; mov esi,edi
    e.rip(&.{ 0x48, 0x8d, 0x3d }, fold_at); // lea rdi,[rip+fold]
    e.bytes(&.{ 0xff, 0xe0 }); // jmp rax: fallback(fold,n,t)
}

/// `plan` must have been certified by ring.prepare. The image owns a snapshot
/// of its data; neither the caller's allocation nor the Kernel's address is
/// part of the emitted ABI.
pub fn build(gpa: std.mem.Allocator, plan: *const ring.Plan, observer: anytype) !Kernel {
    if (comptime !supported) return error.UnsupportedTarget;
    const image = try gpa.alloc(u8, image_len);
    defer gpa.free(image);
    encode(image[0..rows_at], plan.bucket_mul, plan.fold.modulus);
    @memcpy(image[rows_at..low_at], std.mem.asBytes(&plan.rows));
    @memcpy(image[low_at..high_at], std.mem.asBytes(&plan.low));
    @memcpy(image[high_at..fold_at], std.mem.asBytes(&plan.high));
    @memcpy(image[fold_at..], std.mem.asBytes(&plan.fold));
    if (@TypeOf(observer) != void) observer.mark(.emit);
    return .{ .page = try pages.mapExecutable(image) };
}

const measured_fold = ring.Fold{ .base = 31, .period = 13, .modulus = 1_000_000_007, .intercept = 1, .slope = 1, .initial = 0 };

test "ring encoder matches 10fs straight-path bytes with PIC substitutions" {
    // Derived from bounds/10fs/validation.json's ring[0..0xb0]: replace the
    // five absolute operands with r9-based addressing, insert its RIP load,
    // and rebase the two branches to the local Zig recovery thunk.
    const expected = [_]u8{
        0x55, 0x48, 0x89, 0xe5, 0x83, 0xfe, 0x59, 0x72, 0x06, 0x5d, 0xe9, 0xa8,
        0x00, 0x00, 0x00, 0x4c, 0x8d, 0x0d, 0xea, 0x00, 0x00, 0x00, 0x89, 0xf0,
        0x48, 0xc1, 0xe0, 0x09, 0x89, 0xf9, 0x49, 0x0f, 0xaf, 0x8c, 0x01, 0x78,
        0xfe, 0xff, 0xff, 0x48, 0xc1, 0xe9, 0x20, 0x0f, 0x84, 0x85, 0x00, 0x00,
        0x00, 0x49, 0x8d, 0x04, 0x01, 0x0f, 0xaf, 0xf1, 0x89, 0xfa, 0x29, 0xf2,
        0x69, 0xc9, 0x14, 0x3b, 0xb1, 0x13, 0x69, 0xf7, 0x14, 0x3b, 0xb1, 0x13,
        0xc1, 0xe9, 0x1c, 0xc1, 0xee, 0x1c, 0x4c, 0x8b, 0x44, 0xf0, 0x80, 0x4c,
        0x03, 0x84, 0xc8, 0x80, 0xfe, 0xff, 0xff, 0x48, 0x8b, 0xb4, 0xf0, 0x00,
        0xff, 0xff, 0xff, 0x48, 0x0f, 0xaf, 0xf2, 0x4c, 0x01, 0xc6, 0x45, 0x8b,
        0x84, 0x91, 0x00, 0xb0, 0x00, 0x00, 0x4c, 0x0f, 0xaf, 0x84, 0xc8, 0x00,
        0xfe, 0xff, 0xff, 0x89, 0xf9, 0xc1, 0xe9, 0x0a, 0x81, 0xe7, 0xff, 0x03,
        0x00, 0x00, 0x41, 0x8b, 0x94, 0xb9, 0x00, 0xb0, 0x00, 0x00, 0x49, 0x0f,
        0xaf, 0x94, 0xc9, 0x00, 0xc0, 0x00, 0x00, 0xb9, 0x07, 0xca, 0x9a, 0x3b,
        0xc4, 0xe2, 0xeb, 0xf6, 0xd1, 0x48, 0x0f, 0xaf, 0x90, 0x28, 0xfe, 0xff,
        0xff, 0x48, 0x01, 0xf2, 0x4c, 0x01, 0xc2, 0xc4, 0xe2, 0xfb, 0xf6, 0xc1,
        0x5d, 0xc3,
    };
    const plan = try ring.prepare(measured_fold);
    var instructions: [rows_at]u8 = undefined;
    encode(&instructions, plan.bucket_mul, plan.fold.modulus);
    try std.testing.expectEqualSlices(u8, &expected, instructions[0..expected.len]);
}

fn incremental(f: ring.Fold, n: u32, t: u32) u32 {
    // Independent oracle uses the real slot sequence and ordinary remainder,
    // not either the prepared coefficients or the fallback's cycle solver.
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

test "ring native hot and recovery paths match the independent slot recurrence" {
    if (comptime !supported) return error.SkipZigTest;
    for ([_]ring.Fold{
        measured_fold,
        .{ .base = 17, .period = 7, .modulus = 998244353, .intercept = 3, .slope = 2, .initial = 91 },
    }) |fold| {
        const plan = try ring.prepare(fold);
        var kernel = try build(std.testing.allocator, &plan, {});
        defer kernel.deinit();
        for (1..cutoff + 1) |i| {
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
    // Reuse the source plan after emitting, including both immediates and the
    // recovery parameters. Previously mapped images must not depend on it.
    plan = try ring.prepare(.{ .base = 17, .period = 7, .modulus = 998244353, .intercept = 3, .slope = 2, .initial = 91 });
    for ([_]u32{ 1, 20000 }) |n| {
        try std.testing.expectEqual(incremental(measured_fold, n, 64), try first.run(n, 64));
    }
    try std.testing.expectEqual(incremental(measured_fold, 20000, max_t), try second.run(20000, max_t));
}
