//! Exercise the actual emitted renderer with an in-memory short-write sink.
const std = @import("std");
const x = @import("../../src/x64.zig");
const pages = @import("../../src/nativegen_mcode.zig");
const io = @import("../../src/io.zig");
const Value = @import("../../src/value.zig").Value;
const rt = @import("cli_print_rt.zig");
const testing = std.testing;
const save = [_]x.Reg{ .rbx, .rbp, .r12, .r13, .r14, .r15 };

fn enter(a: *x.Assembler) !void {
    for (save) |reg| try a.push(reg);
    try a.movRegReg(.r15, .rsi);
    try a.movRegReg(.r14, .rsi);
    try a.addRegImm32(.r14, rt.block);
}

fn leave(a: *x.Assembler) !void {
    for (0..save.len) |i| try a.pop(save[save.len - 1 - i]);
    try a.ret();
}

fn numeric(floats: usize) !pages.ExecPage {
    var a = x.Assembler.init(testing.allocator);
    defer a.deinit();
    const l = try rt.Labels.init(&a);
    try enter(&a);
    try rt.call(&a, if (floats == 0) l.integer else l.float);
    try a.movRegReg(.rax, .r15);
    try leave(&a);
    try rt.emit(&a, l, .{ .integer = floats == 0, .floats = floats });
    try a.resolve();
    return pages.mapExecutable(a.code.items);
}

fn compare(page: pages.ExecPage, v: Value) !void {
    const run = page.entry(fn (u64, [*]u8) callconv(.c) usize);
    var want: [32]u8 = undefined;
    var w = std.Io.Writer.fixed(&want);
    try io.writeValue(&w, v);
    var got: [32]u8 = undefined;
    const bits: u64 = if (v.isInt()) @bitCast(v.asInt()) else @bitCast(v.asFloat());
    const n = run(bits, &got) - @intFromPtr(&got);
    try testing.expectEqualStrings(w.buffered(), got[0..n]);
}

test "aot.cli print signed integer widths and extrema" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    var page = try numeric(0);
    defer page.deinit();
    try testing.expect(page.code.len < 1024);
    try compare(page, Value.int(std.math.minInt(i64)));
    try compare(page, Value.int(std.math.maxInt(i64)));
    var p: i64 = 1;
    for (0..19) |_| {
        for ([_]i64{ p - 1, p, p + 1 }) |n| {
            try compare(page, Value.int(n));
            try compare(page, Value.int(-n));
        }
        p *%= 10;
    }
}

test "aot.cli print both power strategies against tier zero over every exponent" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    for ([_]usize{ 255, 256 }) |count| {
        var page = try numeric(count);
        defer page.deinit();
        try testing.expect((page.code.len > 9872) == (count == 256));
        for ([_]f64{ 0, 1e-7, 1e-8, 1e20, 1e21, 5e-324, 1125899906842624.25, 1125899906842624.75 }) |f| {
            try compare(page, Value.float(f));
            try compare(page, Value.float(-f));
        }
        var seed: u64 = 7;
        for (0..2048) |e| {
            for (0..16) |i| {
                seed = seed *% 6364136223846793005 +% 1;
                const m: u64 = switch (i) {
                    0 => 0,
                    1 => 1,
                    2 => 0xfffffffffffff,
                    else => seed & 0xfffffffffffff,
                };
                const bits = (@as(u64, e) << 52) | m;
                try compare(page, Value.float(@bitCast(bits)));
                try compare(page, Value.float(@bitCast(bits | (1 << 63))));
            }
        }
    }
}
fn accepts(source: [:0]const u8) !bool {
    const gpa = testing.allocator;
    var diags = @import("../../src/diag.zig").Diagnostics.init(gpa);
    defer diags.deinit();
    var tree = try @import("../../src/parser.zig").parse(gpa, source, &diags);
    defer tree.deinit();
    var heap = @import("../../src/gc.zig").Heap.init(gpa);
    defer heap.deinit();
    var chunk = try @import("../../src/compiler.zig").compileWithOptions(gpa, &heap, source, tree.root, &diags, .{ .known_globals = &@import("globals.zig").reserved });
    defer chunk.deinit();
    try testing.expect(!diags.hasErrors());
    var options = @import("passes.zig").Options{};
    const code = try @import("cli_print.zig").compile(gpa, chunk.proto, &options) orelse return false;
    gpa.free(code);
    return true;
}

test "aot.cli print whole-proto proof and refusal" {
    try testing.expect(try accepts("print(); print(-3, -0.0, 1e999, -1e999, nil, false, true, 'x', 0x8000000000000000)"));
    try testing.expect(try accepts("local x=3; print(x); x=-x; print(x)"));
    for ([_][:0]const u8{ "", "print(arg[1])", "print(tonumber('3'))", "print(-'x')", "io.write('x')", "local x=print; x(1)", "print(1); print = nil", "print({})", "print(1); if arg[1] then print(2) end" }) |s| {
        try testing.expect(!try accepts(s));
    }
}

// Private test shim: (source, scratch, length, dest, result, line_mode).
// First attempt returns EINTR; later attempts accept at most 37 bytes or
// inject zero/error. Persist output cursor and entry stack in spare slack.
fn stream(buffered: bool) !pages.ExecPage {
    var a = x.Assembler.init(testing.allocator);
    defer a.deinit();
    const l = try rt.Labels.init(&a);
    try enter(&a);
    try a.movRegReg(.rbp, .rsi);
    try a.movRegReg(.r13, .r9);
    try a.movMemReg(.rbp, 4128, .rcx);
    try a.movMemReg(.rbp, 4136, .rsp);
    try a.movMemReg(.rbp, 4144, .r8);
    try a.movMemImm32(.rbp, 4152, 0);
    if (buffered) {
        // 129 KiB through the ordinary copy path, across 32 full drains.
        try a.movRegReg(.r12, .rdi);
        for (0..129) |_| {
            try a.movRegReg(.rsi, .r12);
            try a.movRegImm32(.rdx, 1024);
            try rt.call(&a, l.span);
            try a.addRegImm32(.r12, 1024);
        }
    } else {
        try a.movRegReg(.rsi, .rdi);
        try rt.call(&a, l.span);
    }
    try rt.call(&a, l.tab);
    try a.movRegImm64(.rdi, std.math.minInt(i64));
    try rt.call(&a, l.integer);
    try rt.call(&a, l.line);
    try rt.call(&a, l.line);
    try rt.call(&a, l.flush);
    try a.movRegImm32(.rdi, 0);
    a.bind(l.exit);
    try a.movRegReg(.rax, .rdi);
    try a.movRegMem(.rsp, .rbp, 4136);
    try leave(&a);
    a.bind(l.os_write);
    const next = try a.label();
    const copy = try a.label();
    try a.incMemQword(.rbp, 4152);
    try a.cmpQwordMemImm8(.rbp, 4152, 1);
    try a.jcc(.ne, next);
    try a.movRegImm32Sx(.rax, -4);
    try a.ret();
    a.bind(next);
    try a.movRegMem(.rax, .rbp, 4144);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.g, copy);
    try a.ret();
    a.bind(copy);
    try a.cmpRegReg(.rax, .rdx);
    try a.cmovccRegReg(.a, .rax, .rdx);
    try a.movRegReg(.rcx, .rax);
    try a.movRegMem(.rdi, .rbp, 4128);
    try a.push(.rsi);
    try rt.raw(&a, &.{ 0xf3, 0xa4 });
    try a.pop(.rsi);
    try a.movMemReg(.rbp, 4128, .rdi);
    try a.ret();
    try rt.renderers(&a, l, .{ .integer = true, .span = true, .direct_span = true });
    try a.resolve();
    return pages.mapExecutable(a.code.items);
}

test "aot.cli print binary spans, buffer edges, short writes, EINTR and fatal sink" {
    if (!pages.is_x64_linux) return error.SkipZigTest;
    var page = try stream(false);
    defer page.deinit();
    const run = page.entry(fn ([*]const u8, [*]u8, usize, [*]u8, i64, usize) callconv(.c) usize);
    var scratch: [4160]u8 align(8) = @splat(0);
    var src: [129 * 1024]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @truncate(i);
    var out: [src.len + 32]u8 = undefined;
    const suffix = "\t-9223372036854775808\n\n";
    for ([_]usize{ 0, 1, 4075, 4094, 4095, 4096, 4097, 32768, src.len }) |n| {
        for (0..2) |line| {
            @memset(&out, 0xaa);
            try testing.expect(run(&src, &scratch, n, &out, 37, line) == 0);
            try testing.expectEqualSlices(u8, src[0..n], out[0..n]);
            try testing.expectEqualStrings(suffix, out[n..][0..suffix.len]);
            try testing.expect(out[n + suffix.len] == 0xaa);
            if (n == 0) try testing.expect(scratch[4152] == 2 + line);
        }
    }
    var buffered = try stream(true);
    defer buffered.deinit();
    const run_buffered = buffered.entry(fn ([*]const u8, [*]u8, usize, [*]u8, i64, usize) callconv(.c) usize);
    @memset(&out, 0xaa);
    try testing.expect(run_buffered(&src, &scratch, src.len, &out, 4096, 0) == 0);
    try testing.expectEqualSlices(u8, &src, out[0..src.len]);
    try testing.expectEqualStrings(suffix, out[src.len..][0..suffix.len]);
    try testing.expect(scratch[4152] == 34); // EINTR, 32 full blocks, tail
    for ([_]i64{ 0, -5 }) |err| {
        try testing.expect(run(&src, &scratch, src.len, &out, err, 0) == 2);
        try testing.expect(scratch[4152] == 2);
    }
}
