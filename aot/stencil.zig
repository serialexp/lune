//! Resolve the linker's operand directory once at tool build time. Only
//! typed stores to the writable image remain at source compilation time.
const std = @import("std");

fn valid(blob: []const u8, widths: []const u8) bool {
    if (blob.len < 2) return false;
    const end = blob.len - 2;
    const size = std.mem.readInt(u16, blob[end..][0..2], .little);
    if (size == 0 or size > end or (end - size) % 4 != 0) return false;
    var previous: usize = 0;
    var i: usize = size;
    while (i < end) : (i += 4) {
        const offset = std.mem.readInt(u16, blob[i..][0..2], .little);
        const width = blob[i + 2];
        const key = blob[i + 3];
        if (key >= widths.len or width != widths[key] or offset < previous) return false;
        previous = @as(usize, offset) + width;
        if (previous > size) return false;
    }
    return true;
}

pub fn Stencil(comptime blob: []const u8, comptime Values: type) type {
    @setEvalBranchQuota(50000);
    const types = @typeInfo(Values).@"struct".field_types;
    const names = @typeInfo(Values).@"struct".field_names;
    var widths: [types.len]u8 = undefined;
    for (types, 0..) |T, i| widths[i] = switch (T) {
        u8, u32, u64 => @sizeOf(T),
        else => @compileError("unsupported binding type"),
    };
    if (!valid(blob, &widths)) @compileError("invalid stencil operand directory");
    const end = blob.len - 2;
    const size = std.mem.readInt(u16, blob[end..][0..2], .little);
    return struct {
        pub const code = blob[0..size];
        pub fn fill(out: *[size]u8, values: Values) void {
            @memcpy(out, code);
            inline for (0..(end - size) / 4) |j| {
                const i = size + 4 * j;
                const at = comptime std.mem.readInt(u16, blob[i..][0..2], .little);
                const key = blob[i + 3];
                const T = types[key];
                std.mem.writeInt(T, out[at..][0..@sizeOf(T)], @field(values, names[key]), .little);
            }
        }
    };
}

test "binding directory rejects overlapping, truncated and mis-typed operands" {
    const t = std.testing;
    const blob = "abcdef" ++ "\x01\x00\x04\x00" ++ "\x05\x00\x01\x01" ++ "\x06\x00";
    const S = Stencil(blob, struct { word: u32, byte: u8 });
    var out: [6]u8 = undefined;
    S.fill(&out, .{ .word = 0x12345678, .byte = 0x90 });
    try t.expectEqualSlices(u8, "a\x78\x56\x34\x12\x90", &out);
    try t.expect(!valid(blob, &.{4}));
    try t.expect(!valid(blob, &.{ 4, 4 }));
    try t.expect(!valid(blob[1..], &.{ 4, 1 }));
    try t.expect(!valid(blob[0..10] ++ "\x04\x00\x01\x01\x06\x00", &.{ 4, 1 }));
}
