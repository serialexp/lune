//! Fixed-domain ordered factor rank. Serialize zero-based addends; never
//! persist a process address or expose an unguarded entry to the caller.
const std = @import("std");
const pages = @import("../src/nativegen_mcode.zig");
const rank = @import("rank.zig");
const stencil = @embedFile("rank-template");
const data_at = 3976;
const offsets = [_]usize{ 0x1d, 0x38 };
const Entry = fn (u32) callconv(.c) u32;
const supported = pages.is_x64_linux and std.Target.x86.featureSetHasAll(@import("builtin").cpu.features, .{ .avx2, .bmi2, .popcnt });

pub const Kernel = struct {
    page: pages.ExecPage,
    image: []const u8,
    gpa: std.mem.Allocator,

    pub fn deinit(self: *Kernel) void {
        self.page.deinit();
        self.gpa.free(self.image);
        self.* = undefined;
    }

    pub fn run(self: *const Kernel, n: i64) !u32 {
        if (n < 2 or n > rank.limit) return error.OutsideContract;
        return self.page.entry(Entry)(@intCast(n));
    }
};

pub fn build(gpa: std.mem.Allocator, effects: rank.Effects, observer: anytype) !Kernel {
    if (comptime !supported) return error.UnsupportedTarget;
    comptime {
        if (stencil.len != 3972 or std.mem.readInt(u32, stencil[offsets[0]..][0..4], .little) != data_at + @offsetOf(rank.Directory, "small") or
            std.mem.readInt(u32, stencil[offsets[1]..][0..4], .little) != data_at - 64) @compileError("unexpected rank relocations");
    }
    var directory: rank.Directory = undefined;
    try rank.prepare(gpa, effects, &directory);
    if (@TypeOf(observer) != void) observer.mark(.prove);
    const image = try gpa.alloc(u8, data_at + @sizeOf(rank.Directory));
    errdefer gpa.free(image);
    @memcpy(image[0..stencil.len], stencil);
    @memset(image[stencil.len..data_at], 0);
    @memcpy(image[data_at..], std.mem.asBytes(&directory));
    if (@TypeOf(observer) != void) observer.mark(.emit);
    return .{ .page = try pages.mapImage(image, &offsets), .image = image, .gpa = gpa };
}

test "hand-built monotone reduction matches isolated reference image and every result" {
    if (!supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var effects = rank.Effects{ .first = 2, .initial = true, .marked = true, .multiple = 2, .stride = 1, .cleared = false, .seed = 0, .increment = 1 };
    var kernel = try build(gpa, effects, {});
    defer kernel.deinit();
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(kernel.image, &hash, .{});
    try std.testing.expectEqualSlices(u8, "263c2cdfc4fd994d025d1952cc6425d1e0a9c5b9f9f0793ac1c7a37d330f0568", &std.fmt.bytesToHex(hash, .lower));
    try std.testing.expectError(error.OutsideContract, kernel.run(1));
    try std.testing.expectError(error.OutsideContract, kernel.run(4000001));
    effects.multiple = 3;
    try std.testing.expectError(error.UnsupportedReduction, build(gpa, effects, {}));
    const marks = try gpa.alloc(bool, rank.limit + 1);
    defer gpa.free(marks);
    @memset(marks, true);
    var count: u32 = 0;
    for (2..marks.len) |n| {
        if (marks[n]) {
            count += 1;
            var j = n + n;
            while (j < marks.len) : (j += n) marks[j] = false;
        }
        try std.testing.expect(try kernel.run(@intCast(n)) == count);
    }
}

test "absolute relocations reject truncated fields and out-of-image targets" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    try std.testing.expectError(error.MmapFailed, pages.mapImage(&.{ 0, 0, 0, 0 }, &.{1}));
    try std.testing.expectError(error.MmapFailed, pages.mapImage(&.{ 4, 0, 0, 0 }, &.{0}));
}
