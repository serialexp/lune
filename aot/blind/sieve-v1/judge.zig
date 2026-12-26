//! Independent full-domain mark table, outside candidate timing.
const std = @import("std");
const shared = @import("ring_common");
pub const debug = @import("jit_unwind").debug;
const limit = 4_000_000;
const calls = 8;
const Batch = [calls]u32;
const modes = 14;
extern fn sieve(n: u32) u32;

comptime {
    if (!@import("builtin").is_test) @export(&runMain, .{ .name = "main" });
}

// One process-local judge workspace, never passed to the candidate. Reuse
// marks as prefix counts once every composite has been struck.
var counts: [limit + 1]u32 = undefined;
fn oracle() void {
    @memset(&counts, 1);
    counts[0] = 0;
    counts[1] = 0;
    for (2..2001) |i| {
        if (counts[i] == 0) continue;
        var k = i * i;
        while (k <= limit) : (k += i) counts[k] = 0;
    }
    for (2..limit + 1) |i| counts[i] += counts[i - 1];
}

fn inputs(mode: usize, seed: u32) Batch {
    if (mode < 10) return @splat(@intCast(2 + (limit - 2) * mode / 9));
    if (mode == 10) return @splat(1_000_000);
    var rng: shared.Rng = .{ .state = (@as(u64, seed) << 32) | mode };
    const top: u32 = switch (mode) {
        11 => limit,
        12 => 4096,
        13 => 1999,
        else => unreachable,
    };
    var batch: Batch = undefined;
    for (0..batch.len) |i| {
        const j: u32 = @intCast(i);
        const x = rng.uniform(2 + (top - 1) * j / calls, 1 + (top - 1) * (j + 1) / calls);
        const slot = rng.uniform(0, j);
        if (slot != i) batch[i] = batch[slot];
        batch[slot] = if (mode == 13) x * x - 1 + rng.uniform(0, 2) else x;
    }
    return batch;
}

fn check(n: u32) !void {
    shared.Fp.prepare();
    const answer = sieve(n);
    if (!shared.Fp.read().valid()) return error.BadFpControls;
    if (answer != counts[n]) return error.WrongResult;
}

fn sample(batch: *const Batch) !u64 {
    var answers: Batch = undefined;
    const output: [*]volatile u32 = &answers;
    shared.Fp.prepare();
    const start = try shared.now();
    for (batch, 0..) |n, i| output[i] = sieve(n);
    const stop = try shared.now();
    if (!shared.Fp.read().valid()) return error.BadFpControls;
    for (batch, answers) |n, actual| if (actual != counts[n]) return error.WrongResult;
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}

fn run(seed: u32) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    oracle();
    for (2..258) |n| try check(@intCast(n));
    for ([_]u32{ 31, 64, 257, 997, 1999, 2000 }) |p| {
        try check(p * p - 1);
        try check(p * p);
        if (p < 2000) try check(p * p + 1);
    }
    var rng: shared.Rng = .{ .state = seed };
    for (0..32) |_| try check(rng.uniform(2, limit));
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

test "oracle matches independent tier zero counts" {
    oracle();
    for ([_]u32{ 2, 3, 4, 25, 1000, 1000000, limit }, [_]u32{ 1, 2, 2, 9, 168, 78498, 283146 }) |n, want| {
        try std.testing.expectEqual(want, counts[n]);
    }
}

test "fixed endpoints, board, repeatability and mixed strata" {
    for ([_]u32{ 2, 444446, 888890, 1333334, 1777778, 2222223, 2666667, 3111111, 3555555, limit, 1000000 }, 0..) |n, mode| {
        try std.testing.expectEqual(@as(Batch, @splat(n)), inputs(mode, 1));
    }
    for (11..14) |mode| {
        for ([_]u32{ 1, 42, 0xffffffff }) |seed| {
            const batch = inputs(mode, seed);
            try std.testing.expectEqual(batch, inputs(mode, seed));
            var seen: [8]bool = @splat(false);
            for (batch) |n| {
                try std.testing.expect(n >= 2 and n <= limit);
                const root: u32 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(n + 1))));
                if (mode == 13) try std.testing.expect(root * root + 1 >= n);
                const x = if (mode == 13) root else n;
                const span: u32 = if (mode == 13) 1998 else if (mode == 12) 4095 else limit - 1;
                try std.testing.expect(x >= 2 and x <= span + 1);
                const slot = ((x - 1) * 8 - 1) / span;
                try std.testing.expect(!seen[slot]);
                seen[slot] = true;
            }
        }
    }
}
