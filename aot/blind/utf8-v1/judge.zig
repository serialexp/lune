const std = @import("std");
const shared = @import("ring_common");
pub const debug = @import("jit_unwind").debug;
extern fn utf8(s: [*:0]const u8) u32;
comptime {
    if (!@import("builtin").is_test) @export(&runMain, .{ .name = "main" });
}
const modes = 18;
const calls = 32;
const Row = struct { text: [:0]const u8, want: u32 };
const Batch = [calls]Row;
var storage: [calls][131104]u8 = undefined;
const patterns = [_][]const u8{ "a", "é", "東", "🌠", "á東z🥥" };
fn inputs(mode: usize, seed: u32) Batch {
    var rows: Batch = undefined;
    var rng = shared.Rng{ .state = (@as(u64, seed) << 32) | mode };
    for (&rows, &storage, 0..) |*row, *buf, i| {
        const n = if (mode < 10) mode * 131071 / 9 else if (mode == 10) rng.uniform(0, 32) else rng.uniform(4, 131071);
        const s = buf[i..][0..n];
        const pattern = patterns[if (mode < 10 or mode >= 15) i % patterns.len else mode - 10];
        var pos: usize = 0;
        while (pos + pattern.len <= n) : (pos += pattern.len) @memcpy(s[pos..][0..pattern.len], pattern);
        @memset(s[pos..], 'x');
        if (mode == 15) s[0] = 0xff;
        if (mode == 16) s[n - 1] = 0x80 | 0x40;
        if (mode == 17) s[n - 1] = 0xe1;
        buf[i + n] = 0;
        row.* = .{ .text = buf[i .. i + n :0], .want = @intFromBool(std.unicode.utf8ValidateSlice(s)) };
    }
    return rows;
}
fn sample(batch: *const Batch) !u64 {
    var out: [calls]u32 = undefined;
    shared.Fp.prepare();
    const start = try shared.now();
    for (batch, &out) |row, *v| v.* = utf8(row.text.ptr);
    const stop = try shared.now();
    if (!shared.Fp.read().valid()) return error.BadFpControls;
    for (batch, out) |row, v| if (v != row.want) return error.WrongResult;
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}
fn run(seed: u32) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    var tiny: [5]u8 = .{ 1, 1, 0x80, 0x80, 0 };
    for (1..256) |a| for (1..256) |b| {
        tiny[0] = @intCast(a);
        tiny[1] = @intCast(b);
        for (1..5) |len| {
            const save = tiny[len];
            tiny[len] = 0;
            const s = tiny[0..len :0];
            const want = @intFromBool(std.unicode.utf8ValidateSlice(s));
            if (utf8(s.ptr) != want) return error.WrongResult;
            tiny[len] = save;
        }
    };
    var buf: [modes * shared.samples * 28]u8 = undefined;
    var used: usize = 0;
    for (0..modes) |mode| {
        const batch = inputs(mode, seed);
        _ = try sample(&batch);
        for (0..shared.samples) |_| {
            const ns = try sample(&batch);
            const line = try std.mem.print(buf[used..], "{d} {d} {d}\n", .{ batch.len, mode, ns });
            used += line.len;
        }
    }
    try shared.writeAll(1, buf[0..used]);
}
fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2) return 1;
    run(shared.parseSeed(argv[1]) catch return 1) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
test "all lengths and invalid regions" {
    for (0..modes) |mode| {
        const batch = inputs(mode, 1);
        for (batch) |row| {
            if (mode < 10) try std.testing.expectEqual(mode * 131071 / 9, row.text.len);
            try std.testing.expectEqual(@intFromBool(mode < 15), row.want);
        }
    }
}
