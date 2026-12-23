//! System V: rdi = dst, rsi = src, rdx = word count, rcx = shuffle mask.
//! Both directions are the same involution. Inputs and outputs must be
//! disjoint, exactly 4*n accessible bytes each. Neither needs alignment.
const std = @import("std");
const builtin = @import("builtin");
const x64 = @import("../src/x64.zig");
const pages = @import("../src/nativegen_mcode.zig");
const Asm = x64.Assembler;
const lane = [_]u8{ 3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8, 15, 14, 13, 12 };
const mask align(32) = lane ++ lane;
const Swap = fn ([*]u8, [*]const u8, usize, [*]const u8) callconv(.c) void;

pub const Kind = enum {
    scalar,
    movbe,
    unroll4,
    ssse3,
    avx2,
    scalar10,
    simd10,
    avx10,
    tail10,
    overlap10,
    reverse10,
    split10,
    pub fn available(self: Kind) bool {
        const has = std.Target.x86.featureSetHas;
        return switch (self) {
            .movbe => has(builtin.cpu.features, .movbe),
            .ssse3, .simd10, .reverse10, .split10 => has(builtin.cpu.features, .ssse3),
            .avx2, .avx10, .tail10, .overlap10 => has(builtin.cpu.features, .avx2),
            else => true,
        };
    }
};
pub const kinds = [_]Kind{ .scalar, .movbe, .unroll4, .ssse3, .avx2, .scalar10, .simd10, .avx10, .reverse10, .split10, .tail10, .overlap10 };

pub const Kernel = struct {
    page: pages.ExecPage,
    pub fn run(self: *const Kernel, dst: [*]u8, src: [*]const u8, n: usize) void {
        self.page.entry(Swap)(dst, src, n, &mask);
    }
    pub fn deinit(self: *Kernel) void {
        self.page.deinit();
    }
};

// Only the forms needed by the reference. Keep experimental instructions
// local; use Mahina's assembler for branch fixups and executable mappings.
fn emit(a: *Asm, bytes: []const u8) !void {
    try a.code.appendSlice(a.gpa, bytes);
}
fn word(a: *Asm, off: u8, movbe: bool) !void {
    if (movbe) {
        try emit(a, &.{ 0x0f, 0x38, 0xf0, 0x46, off }); // movbe eax,[rsi+off]
    } else {
        try emit(a, &.{ 0x8b, 0x46, off, 0x0f, 0xc8 }); // mov eax,[rsi+off]; bswap eax
    }
    try emit(a, &.{ 0x89, 0x47, off }); // mov [rdi+off],eax
}
fn shuffle(a: *Asm, off: u8, wide: bool) !void {
    // Unaligned load; reverse within dwords using the mask in rcx; store.
    if (wide) {
        try emit(a, &.{ 0xc5, 0xfe, 0x6f, 0x46, off, 0xc4, 0xe2, 0x7d, 0x00, 0x01, 0xc5, 0xfe, 0x7f, 0x47, off });
    } else {
        try emit(a, &.{ 0xf3, 0x0f, 0x6f, 0x46, off, 0x66, 0x0f, 0x38, 0x00, 0x01, 0xf3, 0x0f, 0x7f, 0x47, off });
    }
}
fn block(a: *Asm, kind: Kind, width: u8) !void {
    const done = try a.label();
    const loop = try a.label();
    try emit(a, &.{ 0x48, 0x83, 0xfa, width }); // cmp rdx,width
    try a.jcc(.b, done);
    while (a.code.items.len % 16 != 0) try emit(a, &.{0x90});
    a.bind(loop);
    if (width == 1) try word(a, 0, kind == .movbe) else if (kind == .unroll4) {
        for (0..4) |i| try word(a, @intCast(i * 4), false);
    } else try shuffle(a, 0, width == 8);
    try emit(a, &.{ 0x48, 0x83, 0xc6, width * 4, 0x48, 0x83, 0xc7, width * 4, 0x48, 0x83, 0xea, width }); // advance both; sub rdx,width
    if (width == 1) try a.jcc(.ne, loop) else {
        try emit(a, &.{ 0x48, 0x83, 0xfa, width });
        try a.jcc(.ae, loop);
    }
    a.bind(done);
}
pub fn build(gpa: std.mem.Allocator, kind: Kind) !Kernel {
    if (!pages.is_x64_linux or !kind.available()) return error.UnsupportedTarget;
    var a = Asm.init(gpa);
    defer a.deinit();
    switch (kind) {
        .tail10, .overlap10 => {
            const fallback = try a.label();
            try emit(&a, &.{ 0x48, 0x83, 0xfa, 10 });
            try a.jcc(.ne, fallback);
            try shuffle(&a, 0, true);
            if (kind == .overlap10) {
                // Last eight words: legal only for disjoint buffers.
                try shuffle(&a, 8, true);
            } else {
                // vmovq xmm0,[rsi+32]; vpshufb xmm0,xmm0,[rcx]; vmovq [rdi+32],xmm0
                try emit(&a, &.{ 0xc5, 0xfa, 0x7e, 0x46, 32, 0xc4, 0xe2, 0x79, 0x00, 0x01, 0xc5, 0xf9, 0xd6, 0x47, 32 });
            }
            try emit(&a, &.{ 0xc5, 0xf8, 0x77 });
            try a.ret();
            a.bind(fallback);
        },
        .reverse10, .split10 => {
            // Move the two scalar words ahead of the vectors. In split10
            // they cover the freshly modified first byte, not the tail.
            const fallback = try a.label();
            try emit(&a, &.{ 0x48, 0x83, 0xfa, 10 });
            try a.jcc(.ne, fallback);
            const first: u8 = if (kind == .split10) 0 else 32;
            try word(&a, first, false);
            try word(&a, first + 4, false);
            const base: u8 = if (kind == .split10) 8 else 0;
            try shuffle(&a, base + 16, false);
            try shuffle(&a, base, false);
            try a.ret();
            a.bind(fallback);
        },
        .scalar10, .simd10, .avx10 => {
            // Runtime length specialization, not an unchecked fixed-size ABI.
            const fallback = try a.label();
            try emit(&a, &.{ 0x48, 0x83, 0xfa, 10 });
            try a.jcc(.ne, fallback);
            if (kind == .scalar10) {
                for (0..8) |i| try word(&a, @intCast(i * 4), false);
            } else if (kind == .simd10) {
                try shuffle(&a, 0, false);
                try shuffle(&a, 16, false);
            } else {
                try shuffle(&a, 0, true);
                try emit(&a, &.{ 0xc5, 0xf8, 0x77 }); // vzeroupper
            }
            try word(&a, 32, false);
            try word(&a, 36, false);
            try a.ret();
            a.bind(fallback);
        },
        .avx2 => {
            try block(&a, kind, 8);
            try emit(&a, &.{ 0xc5, 0xf8, 0x77 });
        },
        .unroll4, .ssse3 => try block(&a, kind, 4),
        else => {},
    }
    try block(&a, kind, 1);
    try a.ret();
    try a.resolve();
    return .{ .page = try pages.mapExecutable(a.code.items) };
}
