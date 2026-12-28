const std = @import("std");
const pages = @import("../../src/nativegen_mcode.zig");
const x = @import("../../src/x64.zig");
const arith = @import("../../src/arith.zig");
const Value = @import("../../src/value.zig").Value;
const proof = @import("cli_arith.zig");
const Result = extern struct { bits: u64, kind: u64 };
const Entry = fn (u64, u64, u64, u64, u64) callconv(.c) Result;

fn kernel(code: proof.Code, left: proof.Kind, right: proof.Kind) !pages.ExecPage {
    var a = x.Assembler.init(std.testing.allocator);
    defer a.deinit();
    var bodies = @import("cli_arith_ops.zig").Bodies{};
    try bodies.call(&a, .{ .code = code, .left = .{ .kind = left }, .right = .{ .kind = right }, .line = 1 });
    try a.ret();
    try bodies.emit(&a);
    for (bodies.faults.entries, 0..) |entry, i| if (entry) |label| {
        a.bind(label);
        try a.movRegImm32(.rdx, 0);
        try a.movRegImm32(.rax, @intCast(i));
        try a.ret();
    };
    try a.resolve();
    return pages.mapExecutable(a.code.items);
}
fn number(bits: u64, kind: u64) Value {
    return if (kind == 1) Value.int(@bitCast(bits)) else Value.float(@bitCast(bits));
}
fn check(run: *const Entry, code: proof.Code, a: u64, b: u64, ka: u64, kb: u64) !void {
    const got = run(0, a, ka, b, kb);
    const l = number(a, ka);
    const r = number(b, kb);
    const want = switch (code) {
        .add => arith.add(l, r),
        .sub => arith.sub(l, r),
        .mul => arith.mul(l, r),
        .neg => arith.neg(l),
        .div => arith.div(l, r),
        .idiv => arith.floorDiv(l, r),
        .mod => arith.mod(l, r),
        .floor => if (l.isInt()) l else blk: {
            const n = @floor(l.asFloat());
            break :blk if (@import("../../src/value.zig").floatAsExactInt(n)) |i| Value.int(i) else Value.float(n);
        },
    };
    const v = want catch |err| {
        try std.testing.expect(err == error.DivisionByZero and got.kind == 0 and got.bits == 0);
        return;
    };
    // Debug LLVM may commute ADD/MUL or choose a different NaN payload.
    // The frozen scalar ABI instead gives the left NaN priority explicitly.
    const nan = 0x7ff0000000000000;
    const mask = 0x7fffffffffffffff;
    const quiet = 1 << 51;
    const bits: u64 = if (v.isInt()) @bitCast(v.asInt()) else if (code == .neg) a ^ (1 << 63) else if (ka == 2 and a & mask > nan) a | quiet else if (code != .floor and kb == 2 and b & mask > nan) b | quiet else @bitCast(v.asFloat());
    errdefer std.debug.print("{s} {x}/{d} {x}/{d}: got {x}/{d} want {x}\n", .{ @tagName(code), a, ka, b, kb, got.bits, got.kind, bits });
    try std.testing.expectEqual(bits, got.bits);
    try std.testing.expectEqual(@as(u64, if (v.isInt()) 1 else 2), got.kind);
}
test "aot.cli arithmetic tag splits, signed traps and strict binary64" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    const values = [_]u64{ 0, 1, 2, 3, 0x8000000000000000, 0x7fffffffffffffff, 0xffffffffffffffff, 0x7ff0000000000000, 0xfff0000000000000, 0x7ff8000000000012, 0xfff0000000000003, 0x3ff0000000000000, 0x3fefffffffffffff, 0xc3e0000000000000, 0x43e0000000000000, 0x7fefffffffffffff, 0x0010000000000000, 0xab39a7396d620fb5, 0x80226a50fae18762 };
    for ([_]proof.Code{ .add, .sub, .mul, .neg, .div, .idiv, .mod, .floor }) |code| {
        var page = try kernel(code, .dynamic, .dynamic);
        defer page.deinit();
        const run = page.entry(Entry);
        const failed = run(0, 0, 0, 0, 1);
        try std.testing.expect(failed.kind == 0 and failed.bits == @as(u64, if (code == .floor) 4 else 1));
        for (values) |a| for (values) |b| for (1..3) |ka| for (1..3) |kb| try check(run, code, a, b, ka, kb);
    }
}
test "aot.cli bounded remainder including both subnormal packing failures and all exponent gaps" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    var page = try kernel(.mod, .float, .float);
    defer page.deinit();
    const run = page.entry(Entry);
    var state: u64 = 0x10005678;
    for (0..32768) |i| {
        state = state *% 6364136223846793005 +% 1;
        const a = state;
        state = state *% 6364136223846793005 +% 1;
        try check(run, .mod, a, state, 2, 2);
        if (i <= 2097) {
            const largest: u64 = 0x7fefffffffffffff;
            const divisor: u64 = if (i <= 2045) ((2046 - i) << 52) | 0x7654321 else @as(u64, 1) << @intCast(2097 - i);
            try check(run, .mod, largest, divisor, 2, 2);
        }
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
    const image = try proof.compile(gpa, chunk.proto, "123", &options) orelse return false;
    defer gpa.free(image);
    return true;
}
test "aot.cli arithmetic closes aliases, windows and literal forms; rejects mutation and unknown calls" {
    for ([_][:0]const u8{
        "local f=math.floor;local t=tonumber;local x=t(arg[1]);local y=x;x=-x;print(f(y),x,3-x,x+1,2.0*x,x/2,x//5,x%3)",
        "print('first'); print(math.floor(tonumber(arg[1],2)))",
        "print(1//0)",
        "print(nil+1)",
        "print(math.floor(nil))",
    }) |src| try std.testing.expect(try admitted(src));
    for ([_][:0]const u8{
        "math.floor=print;print(math.floor(3))", "local x=tonumber(arg[1]);if x then print(x+1) end", "print(math.ceil(tonumber(arg[1])+1))", "arg[1]='2';print(tonumber(arg[1])+1)", "print(tonumber(arg[1])^2)", "print(tonumber(arg[1],37)+1)", "print(tonumber(arg[1])+1);print(setmetatable({},{}))",
    }) |src| try std.testing.expect(!try admitted(src));
}
test "aot.cli statically selected operand tags need no runtime tag input" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    const kinds = [_]proof.Kind{ .integer, .float, .dynamic };
    for ([_]proof.Code{ .add, .sub, .mul, .div, .idiv, .mod }) |code| for (kinds) |left| for (kinds) |right| {
        if (left == .dynamic and right == .dynamic) continue;
        var page = try kernel(code, left, right);
        defer page.deinit();
        const run = page.entry(Entry);
        const a: u64 = if (left == .float) @bitCast(@as(f64, -17.5)) else @bitCast(@as(i64, -17));
        const b: u64 = if (right == .float) @bitCast(@as(f64, 3.25)) else 3;
        const ka: u64 = if (left == .float) 2 else 1;
        const kb: u64 = if (right == .float) 2 else 1;
        try check(run, code, a, b, ka, kb);
        const expected = run(0, a, ka, b, kb);
        const poisoned = run(0, a, if (left == .dynamic) ka else 0, b, if (right == .dynamic) kb else 0);
        try std.testing.expectEqual(expected, poisoned);
    };
}
