const std = @import("std");
const shared = @import("ring_common");
const C = @import("cases.zig");
const solve = @import("oracle.zig").solve;
pub const debug = @import("jit_unwind").debug;
const width = 65536 + 2;
var actual: [C.batch][width]u64 = undefined;
var expectedCells: [C.batch][width]u64 = undefined;
extern fn dense(*const C.Input, *C.Result, [*]u64) callconv(.c) void;
const Guarded = extern struct { left: u64, output: C.Result, right: u64 };
fn sample(xs: *const [C.batch]C.Input, want: *const [C.batch]C.Result) !u64 {
    var copy = xs.*;
    var out: [C.batch]Guarded = undefined;
    @memset(std.mem.asBytes(&out), 0xa5);
    @memset(std.mem.asBytes(&actual), 0xa5);
    shared.Fp.prepare();
    const start = try shared.now();
    for (&copy, &out, &actual) |*x, *y, *cells| dense(x, &y.output, cells[1..].ptr);
    const stop = try shared.now();
    try shared.checkControls(shared.Fp.read());
    if (!std.mem.eql(u8, std.mem.asBytes(xs), std.mem.asBytes(&copy))) return error.InputModified;
    for (&out, want) |*v, *expected| {
        if (v.left != 0xa5a5a5a5a5a5a5a5 or v.right != v.left) return error.OutOfBounds;
        if (!std.mem.eql(u8, std.mem.asBytes(&v.output), std.mem.asBytes(expected))) return error.WrongResult;
    }
    if (!std.mem.eql(u8, std.mem.asBytes(&actual), std.mem.asBytes(&expectedCells))) return error.WrongCells;
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}
fn run(seed: u32, dump: bool) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    var buf: [65536]u8 = undefined;
    var used: usize = 0;
    for (0..C.regions) |mode| {
        var xs: [C.batch]C.Input = undefined;
        var want: [C.batch]C.Result = undefined;
        @memset(std.mem.asBytes(&expectedCells), 0xa5);
        for (&xs, &want, 0..) |*x, *y, j| {
            x.* = C.make(mode, j, seed);
            y.* = @import("oracle.zig").fill(x.*, expectedCells[j][1..]);
        }
        if (dump) {
            for (&xs, &want, &expectedCells) |*x, *y, *cells| {
                var digest: u64 = 0;
                for (1..y.count + 1) |k| digest +%= k *% cells[k];
                const line = try std.mem.print(&buf, "{d} {d} {d} {d} {d} {d} {d} {d} {d}\t{d} {d} {d} {d} {d} {d} {d}\n", .{ @as(i64, @bitCast(x.n)), x.passes, x.first.i(), x.first.kind, x.limit.i(), x.limit.kind, x.step.i(), x.step.kind, x.probe, y.status, y.count, y.fp, y.sum, y.present, y.value, digest });
                try shared.writeAll(1, line);
            }
            continue;
        }
        _ = try sample(&xs, &want);
        for (0..shared.samples) |_| {
            const ns = try sample(&xs, &want);
            const line = try std.mem.print(buf[used..], "{d} {d} {d}\n", .{ C.batch, mode, ns });
            used += line.len;
        }
    }
    if (!dump) try shared.writeAll(1, buf[0..used]);
}
comptime {
    if (!@import("builtin").is_test) @export(&runMain, .{ .name = "main" });
}
fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2 and argc != 3) return 1;
    run(shared.parseSeed(argv[1]) catch return 1, argc == 3) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
test "crossed anchors, invalid extent, float limit, NaN step, empty and error precedence" {
    for (0..10) |k| for (0..10) |j| {
        try std.testing.expect(C.make(k, j, 1).n == k * 65536 / 9);
    };
    try std.testing.expect(solve(C.make(14, 1, 1)).status == 5);
    try std.testing.expect(solve(C.make(14, 0, 1)).status == 6);
    try std.testing.expect(solve(C.make(9, 2, 1)).count == 32768);
    try std.testing.expect(solve(C.make(11, 1, 1)).count == 1);
    try std.testing.expect(solve(C.make(12, 1, 1)).count == 0);
    var x = C.make(13, 1, 1);
    try std.testing.expect(solve(x).status == 4);
    x.limit.kind = 2;
    try std.testing.expect(solve(x).status == 2);
    x.first.kind = 3;
    try std.testing.expect(solve(x).status == 1);
}
