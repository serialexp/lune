//! Numeric scaling: enumerate all contiguous, nonnegative-remainder layouts.
//! Generate exact 128-bit lower endpoints with integer arithmetic, offline.
const std = @import("std");
const expect = std.testing.expect;
const Layout = struct {
    stride: i32,
    bias: i32,
    count: i32,
    fn anchor(self: Layout, q: i32) i32 {
        return @divFloor(q + self.bias, self.stride) * self.stride - self.bias;
    }
};
fn search() Layout {
    @setEvalBranchQuota(10000);
    var winner: Layout = undefined;
    var minimum: i32 = 652;
    var stride: i32 = 1;
    while (stride <= 28) : (stride += 1) {
        var bias: i32 = 342;
        while (bias < 342 + stride) : (bias += 1) {
            const count = @divFloor(308 + bias, stride) + 1;
            if (count < minimum) {
                winner = .{ .stride = stride, .bias = bias, .count = count };
                minimum = count;
            }
        }
    }
    return winner;
}
const Power = struct { mantissa: u128, exponent: i32 };
fn power(comptime q: i32) Power {
    @setEvalBranchQuota(10000);
    var p: comptime_int = 1;
    for (0..@abs(q)) |_| p *= 5;
    var e: i32 = 0;
    while (p >> @as(u16, @intCast(e + 1)) != 0) e += 1;
    if (q < 0) e = -e - 1;
    const n = if (q < 0) 1 else p;
    const d = if (q < 0) p else 1;
    const num = n << @as(u16, @intCast(@max(0, 127 - e)));
    const den = d << @as(u16, @intCast(@max(0, e - 127)));
    const m = @divFloor(num, den);
    if (m < 1 << 127 or m >= 1 << 128 or m * den > num or (m + 1) * den <= num) @compileError("bad endpoint");
    return .{ .mantissa = m, .exponent = e };
}
fn table(comptime layout: Layout) [layout.count]Power {
    @setEvalBranchQuota(3000000);
    var out: [layout.count]Power = undefined;
    for (&out, 0..) |*v, i| v.* = power(@as(i32, @intCast(i)) * layout.stride - layout.bias);
    return out;
}
const best = search();
const dense = Layout{ .stride = 1, .bias = 342, .count = 651 };
test "all 406 layouts cover every exponent and the payload minimum is attained" {
    var layouts: usize = 0;
    var p: u128 = 1;
    for (1..29) |k| {
        try expect(p < 1 << 64);
        p *= 5;
        for (342..342 + k) |b| {
            layouts += 1;
            const l = Layout{ .stride = @intCast(k), .bias = @intCast(b), .count = @intCast((308 + b) / k + 1) };
            try expect(l.count >= best.count);
            for (0..651) |i| {
                const q = @as(i32, @intCast(i)) - 342;
                const a = l.anchor(q);
                try expect(a >= -l.bias and a <= (l.count - 1) * l.stride - l.bias);
                try expect(q - a >= 0 and q - a <= 27);
            }
        }
    }
    try expect(p >= 1 << 64 and layouts == 406);
    try expect(best.stride == 28 and best.bias == 342 and best.count == 24);
}
test "every normalized dense and factored exponent, including reciprocal endpoints" {
    const full = comptime table(dense);
    const sparse = comptime table(best);
    for (full, 0..) |v, i| {
        const q = @as(i32, @intCast(i)) - 342;
        try expect(v.exponent == @divFloor(152170 * q, 65536));
        if (i % 28 == 0) try expect(sparse[i / 28].mantissa == v.mantissa);
    }
}
test "balanced unsigned maximum reduction attains depth floor for four full vectors" {
    // Every binary tree root partitions n leaves into i and n-i.
    var depth: [5]u8 = .{ 0, 0, 255, 255, 255 };
    for (2..5) |n| for (1..n) |i| {
        depth[n] = @min(depth[n], 1 + @max(depth[i], depth[n - i]));
    };
    try expect(depth[2] == 1 and depth[3] == 2 and depth[4] == 2);
    for (0..256) |a| for (0..256) |b| {
        const x = @as(u8, @intCast(a)) -% '0';
        const y = @as(u8, @intCast(b)) -% '0';
        try expect((@max(x, y) <= 9) == (x <= 9 and y <= 9));
        try expect((@max(x, y) == 0) == (x == 0 and y == 0));
    };
}

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    _ = args.next();
    const mode = args.next() orelse return error.MissingLayout;
    if (args.next() != null) return error.ExtraArgument;
    const direct = std.mem.eql(u8, mode, "dense");
    if (!direct and !std.mem.eql(u8, mode, "compact")) return error.InvalidLayout;
    const full = comptime table(dense);
    const sparse = comptime table(best);
    const rows: []const Power = if (direct) &full else &sparse;
    var buf: [65536]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try w.writeAll("static const U coarse[] = {\n");
    for (rows) |v| try w.print(" ((U)0x{x}ULL << 64) | 0x{x}ULL,\n", .{ v.mantissa >> 64, @as(u64, @truncate(v.mantissa)) });
    try w.writeAll("};\n");
    if (!direct) {
        try w.writeAll("static const int16_t coarse_exp[] = {\n");
        for (rows) |v| try w.print(" {d},", .{v.exponent});
        try w.writeAll("\n};\n");
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, w.buffered());
}
