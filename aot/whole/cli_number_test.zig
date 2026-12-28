const std = @import("std");
const pages = @import("../../src/nativegen_mcode.zig");
const arith = @import("../../src/arith.zig");
const Value = @import("../../src/value.zig").Value;
const x = @import("../../src/x64.zig");
const Result = extern struct { bits: u64, kind: u64 };
fn parser(plain: bool) !pages.ExecPage {
    var a = x.Assembler.init(std.testing.allocator);
    defer a.deinit();
    try @import("cli_number_parse.zig").emit(&a, plain);
    try a.resolve();
    return pages.mapExecutable(a.code.items);
}
fn check(page: pages.ExecPage, s: []const u8, b: u8) !void {
    const run = page.entry(fn ([*]const u8, usize, u32) callconv(.c) Result);
    const got = run(s.ptr, s.len, b);
    const want: Result = if (b == 0) blk: {
        const v = arith.strToNumber(s);
        break :blk if (v.isInt()) .{ .kind = 1, .bits = @bitCast(v.asInt()) } else if (v.isFloat()) .{ .kind = 2, .bits = @bitCast(v.asFloat()) } else .{ .kind = 0, .bits = 0 };
    } else blk: {
        const text = try @import("../../src/string.zig").String.create(std.testing.allocator, s);
        defer text.destroy(std.testing.allocator);
        const v = arith.toNumber(Value.heap(&text.header), b);
        break :blk if (v.isInt()) .{ .kind = 1, .bits = @bitCast(v.asInt()) } else .{ .kind = 0, .bits = 0 };
    };
    try std.testing.expect(got.kind == want.kind and got.bits == want.bits);
}
test "aot.cli number tagged primitive against production numeral grammar" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    var page = try parser(true);
    defer page.deinit();
    var explicit = try parser(false);
    defer explicit.deinit();
    const inputs = [_][]const u8{ "", "-", "+", "\t\n", "0", "42", "-0", "00.0", "-0.0", "  +010\r", "1\x002", "12_3", "1..2", "0x", "0x.", "0x1.p+", "0x.C", "0xff", "-0Xfffffffffffffffff", "-9223372036854775808", "9223372036854775808", "18446744073709551615", "zYz", "-1e-99999999999", ".e1", "-1e+309", "1.7976931348623157e308", "2.4703282292062328e-324", "0x1.00000000000008000001p0", "0x0.fffffffffffff8p-1022", "0x1p-1075", "0x1.0000000000000001p-1075", "1.00000000000000011102230246251565404236316680908203125" };
    for (inputs) |s| {
        try check(page, s, 0);
        for (2..37) |b| {
            try check(page, s, @intCast(b));
            try check(explicit, s, @intCast(b));
        }
    }
}
test "aot.cli number compact endpoints and bounded sticky suffix" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    var page = try parser(true);
    defer page.deinit();
    var buf: [131071]u8 = undefined;
    for (0..651) |i| {
        const q = @as(i32, @intCast(i)) - 342;
        for ([_]u64{ 1, 9999999999999999999, 1234567890123456789, 5000000000000000001 }) |m| try check(page, try std.mem.print(&buf, "{d}e{d}", .{ m, q }), 0);
    }
    const tie = "1.00000000000000011102230246251565404236316680908203125";
    @memset(&buf, '0');
    @memcpy(buf[0..tie.len], tie);
    for ([_]usize{ 147, 148, 149, 275, 276, 277, 800, 801, 900, buf.len }) |n| {
        for ([_]u8{ '0', '1', '_', 'e', 255 }) |c| {
            buf[n - 1] = c;
            try check(page, buf[0..n], 0);
        }
        buf[n - 1] = '0';
    }
}
fn admitted(source: [:0]const u8) !bool {
    const gpa = std.testing.allocator;
    var diags = @import("../../src/diag.zig").Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try @import("../../src/parser.zig").parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = @import("../../src/gc.zig").Heap.init(gpa);
    defer heap.deinit();
    var chunk = try @import("../../src/compiler.zig").compileWithOptions(gpa, &heap, source, tree.root, &diags, .{ .known_globals = &@import("globals.zig").reserved });
    defer chunk.deinit();
    try std.testing.expect(!diags.hasErrors());
    var options = @import("passes.zig").Options{};
    const image = try @import("cli_number.zig").compile(gpa, chunk.proto, "123", &options) orelse return false;
    defer gpa.free(image);
    return true;
}
test "aot.cli number prove aliases, result windows and failure paths before any emission" {
    for ([_][:0]const u8{
        "local p=print;local f=tonumber;local a=arg;local s=a[1];local n=f(s,nil);p(n,f('10',2.0),f(a[0]))",
        "print('before');print(tonumber(arg[-1],36))",
        "local n=tonumber(arg[3]);local t=n;n=tonumber(nil);print(t,n,t)",
    }) |src| try std.testing.expect(try admitted(src));
    for ([_][:0]const u8{
        "print(tonumber(arg[1],1))",          "print(tonumber(arg[1],37))",                         "print(tonumber(arg[1],2.5))",                    "print(tonumber(1,16))", "print(tonumber(arg[1],arg[2]))",
        "arg[2]='3';print(tonumber(arg[2]))", "print(tonumber(arg[1]));print(setmetatable({},{}))", "local f=print;f(tonumber(arg[1]));f=arg;f('1')",
    }) |src| try std.testing.expect(!try admitted(src));
}
