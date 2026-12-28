const std = @import("std");
const shared = @import("ring_common");
const numeral = @import("numeral");
const C = @import("cases.zig");
pub const debug = @import("jit_unwind").debug;
const Result = extern struct { bits: u64 = 0, kind: u64 = 0 };
extern fn parse_number(?[*]const u8, usize, c_uint) callconv(.c) Result;
fn oracle(s: []const u8, base: u8) Result {
    if (base != 0) return .{ .kind = 1, .bits = @bitCast(numeral.parseBase(s, base) orelse return .{}) };
    return switch (numeral.parse(std.mem.trim(u8, s, numeral.space)) orelse return .{}) {
        .int => |x| .{ .kind = 1, .bits = @bitCast(x) },
        .float => |x| .{ .kind = 2, .bits = @bitCast(x) },
    };
}
fn check(a: Result, b: Result) !void {
    if (a.kind != b.kind) return error.WrongTag;
    if (a.bits != b.bits) return error.WrongBits;
}
fn guarded() !void {
    const page = 4096;
    const mem = try std.posix.mmap(null, 3 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    for ([_]usize{ 0, 2 }) |i| if (std.c.mprotect(@ptrCast(@alignCast(&mem[i * page])), page, .{}) != 0) return error.Protection;
    const b = mem[page..][0..page];
    @memset(b, '1');
    for (0..37) |base| {
        if (base == 1) continue;
        try check(parse_number(null, 0, @intCast(base)), .{});
        for (0..65) |n| {
            const want = oracle(b[0..n], @intCast(base));
            try check(parse_number(b.ptr, n, @intCast(base)), want);
            try check(parse_number(b.ptr + page - n, n, @intCast(base)), want);
        }
        for (0..256) |byte| {
            const x = [_]u8{ '1', @intCast(byte), '0' };
            const want = oracle(&x, @intCast(base));
            try check(parse_number(&x, x.len, @intCast(base)), want);
        }
    }
    // Vector suffix loads must stop at the span even in the full-precision
    // retry. Cross every alignment with both sides of a midpoint.
    for ([_][]const u8{ "1.00000000000000011102230246251565404236316680908203125", "0x1.00000000000008", "0.1234567890123456789" }) |prefix| {
        for (0..65) |n| {
            const tail = b[page - prefix.len - n - 1 ..];
            @memcpy(tail[0..prefix.len], prefix);
            @memset(tail[prefix.len..], '0');
            for ("01z") |last| {
                tail[tail.len - 1] = last;
                const want = oracle(tail, 0);
                try check(parse_number(tail.ptr, tail.len, 0), want);
            }
        }
    }
    var scratch: [131071]u8 = undefined;
    for (2..37) |base| {
        @memset(&scratch, "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"[base - 1]);
        const want = oracle(&scratch, @intCast(base));
        try check(parse_number(&scratch, scratch.len, @intCast(base)), want);
    }
    for ([_][]const u8{ "0x1.00000000000008", "1.00000000000000011102230246251565404236316680908203125", "0x1p-", "0x1p+", "-1e", "-0x", "0x1.00000000000000001p-1075" }) |prefix| {
        @memcpy(scratch[0..prefix.len], prefix);
        @memset(scratch[prefix.len..], '0');
        for ("01z") |last| {
            scratch[scratch.len - 1] = last;
            const want = oracle(&scratch, 0);
            try check(parse_number(&scratch, scratch.len, 0), want);
        }
    }
}
fn sample(c: *const C.Case, expected: []const Result) !u64 {
    var got: [C.max]Result = undefined;
    const before = c.data;
    shared.Fp.prepare();
    const start = try shared.now();
    for (0..c.count) |i| {
        const s = c.text(i);
        got[i] = parse_number(s.ptr, s.len, c.bases[i]);
    }
    const stop = try shared.now();
    try shared.checkControls(shared.Fp.read());
    if (stop <= start) return error.ClockFailed;
    const n = c.offsets[c.count];
    if (!std.mem.eql(u8, before[0..n], c.data[0..n])) return error.Mutation;
    for (expected, got[0..c.count]) |a, b| try check(a, b);
    return stop - start;
}
fn run(seed: u32, export_cases: bool) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    if (!export_cases) try guarded();
    var c: C.Case = undefined;
    var expected: [C.max]Result = undefined;
    var buf: [32768]u8 = undefined;
    for (0..C.modes) |mode| {
        C.make(&c, mode, seed);
        var used: usize = 0;
        if (export_cases) {
            for (c.bases[0..c.count]) |base| used += (try std.mem.print(buf[used..], "{d} ", .{base})).len;
            buf[used] = '\n';
            used += 1;
        } else {
            for (0..c.count) |i| expected[i] = oracle(c.text(i), c.bases[i]);
            _ = try sample(&c, expected[0..c.count]);
            for (0..shared.samples) |_| {
                const ns = try sample(&c, expected[0..c.count]);
                used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ mode, ns })).len;
            }
        }
        try shared.writeAll(1, buf[0..used]);
    }
}
comptime {
    if (!@import("builtin").is_test) @export(&mainC, .{ .name = "main" });
}
fn mainC(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2 and !(argc == 3 and std.mem.eql(u8, std.mem.span(argv[2]), "cases"))) return 1;
    run(shared.parseSeed(argv[1]) catch return 1, argc == 3) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
test "tagged conversion boundaries and sampling plan" {
    try check(oracle("0x1.00000000000008001p0", 0), .{ .kind = 2, .bits = 0x3ff0000000000001 });
    try check(oracle("-0x1p-1075", 0), .{ .kind = 2, .bits = 1 << 63 });
    try check(oracle("+FFFFFFFFFFFFFFFF", 16), .{ .kind = 1, .bits = 0xffffffffffffffff });
    try check(oracle("1\x000", 10), .{});
    var c: C.Case = undefined;
    for (0..C.modes) |mode| {
        C.make(&c, mode, 4294967295);
        try std.testing.expect(c.count > 0 and c.count <= C.max);
        if (mode == 9) try std.testing.expect(c.text(0).len == 131071);
        if (mode == 23) for (2..37) |base| try std.testing.expect(c.bases[base - 2] == base);
        if (mode == 45) try std.testing.expect(c.text(0).len == 902);
    }
}
