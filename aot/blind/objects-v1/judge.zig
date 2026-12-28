const std = @import("std");
const shared = @import("ring_common");
pub const debug = @import("jit_unwind").debug;
const Node = extern struct { left: u32, right: u32, link: u32, mark: u32, field: u64, key: u64 };
const max = 32768;
const ops = [_]u32{ 0, 1, 2, 3, 0, 1, 2, 3, 3 };
extern fn objects(mode: u32, n: u32, nodes: [*]Node, requests: [*]const u32, out: [*]u32) u64;
var initial: [max]Node = undefined;
var nodes: [max + 2]Node = undefined;
var request: [max]u32 = undefined;
var answer: [max]u32 = undefined;
var out: [max + 2]u32 = undefined;
var work: [max]u32 = undefined;
fn prepare(mode: usize, n: u32, seed: u32) void {
    var rng: shared.Rng = .{ .state = seed };
    for (0..n) |i| {
        const j: u32 = @intCast(i);
        initial[i] = .{ .left = (j + 1) % n, .right = n, .link = n, .mark = 0, .field = rng.uniform(1, 0xffffffff), .key = 0 };
        work[i] = j;
        request[i] = rng.uniform(0, n - 1);
        answer[i] = 0;
    }
    switch (ops[mode]) {
        0 => {
            if (mode == 4) for (1..n) |i| {
                const j = rng.uniform(0, @intCast(i));
                const t = work[i];
                work[i] = work[j];
                work[j] = t;
            };
            request[0] = work[0];
            for (0..n) |i| {
                initial[work[i]].link = if (i + 1 == n) n else work[i + 1];
                initial[work[i]].mark = 1;
                answer[i] = work[i];
            }
            for (0..n) |i| {
                work[answer[i]] = @intCast(i);
            }
        },
        1 => for (0..n) |i| {
            if (mode == 5) request[i] %= 4;
            answer[i] = @truncate(initial[request[i]].field);
        },
        2 => {
            // Distinct keys in pairs sharing a starting bucket.
            for (0..n / 2) |i| {
                const k: u32 = @intCast(1 + i / 2 + (i % 2) * n);
                var pos: u32 = @intCast((@as(u64, k) * 2654435761) % n);
                while (initial[pos].key != 0) pos = (pos + 1) % n;
                initial[pos].key = k;
                initial[pos].field = k * 7;
            }
            for (0..n) |i| {
                const hit = mode != 6 and i % 2 == 0;
                request[i] = rng.uniform(1, n / 4) + n * (if (hit) rng.uniform(0, 1) else @as(u32, 2));
                answer[i] = if (hit) request[i] * 7 else 0;
            }
        },
        3 => {
            request[0] = 0;
            if (mode == 7) for (0..n) |i| {
                initial[i].left = @intCast((2 * i + 1) % n);
                initial[i].right = @intCast((2 * i + 2) % n);
            };
            if (mode == 8) initial[n / 8 - 1].left = n;
            // Independent FIFO oracle.
            var first: usize = 0;
            var end: usize = 1;
            work[0] = 0;
            answer[0] = 1;
            while (first < end) : (first += 1) {
                const node = initial[work[first]];
                for ([_]u32{ node.left, node.right }) |k| if (k < n and answer[k] == 0) {
                    work[end] = k;
                    end += 1;
                    answer[k] = 1;
                };
            }
        },
        else => unreachable,
    }
}
fn sample(mode: usize, n: u32) !u64 {
    @memcpy(nodes[1..][0..n], initial[0..n]);
    @memset(out[0 .. n + 2], 0xaaaaaaaa);
    nodes[0] = initial[0];
    nodes[n + 1] = initial[0];
    shared.Fp.prepare();
    const start = try shared.now();
    const sum = objects(ops[mode], n, nodes[1..].ptr, &request, out[1..].ptr);
    const stop = try shared.now();
    try shared.checkControls(shared.Fp.read());
    var want: u64 = 0;
    for (0..n) |i| {
        if (out[i + 1] != answer[i]) return error.WrongResult;
        want += answer[i];
        var expected = initial[i];
        if (ops[mode] == 0) {
            expected.field = work[i];
            expected.mark = 0;
        }
        if (ops[mode] == 3) {
            expected.link = nodes[i + 1].link;
            expected.mark = answer[i];
        }
        if (!same(nodes[i + 1], expected)) return error.WrongResult;
    }
    if (want != sum) return error.WrongResult;
    if (out[0] != 0xaaaaaaaa or out[n + 1] != 0xaaaaaaaa or !same(nodes[0], initial[0]) or !same(nodes[n + 1], initial[0])) return error.OutOfBounds;
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}
fn same(a: Node, b: Node) bool {
    return a.left == b.left and a.right == b.right and a.link == b.link and a.field == b.field and a.key == b.key and a.mark == b.mark;
}
fn run(seed: u32) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    var buf: [32768]u8 = undefined;
    var used: usize = 0;
    var n: u32 = 64;
    while (n <= max) : (n *= 2) for (0..ops.len) |mode| {
        prepare(mode, n, seed);
        _ = try sample(mode, n);
        for (0..shared.samples) |_| {
            const ns = try sample(mode, n);
            const line = try std.mem.print(buf[used..], "{d} {d} {d}\n", .{ n, mode, ns });
            used += line.len;
        }
    };
    try shared.writeAll(1, buf[0..used]);
}
comptime {
    if (!@import("builtin").is_test) @export(&runMain, .{ .name = "main" });
}
fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2) return 1;
    run(shared.parseSeed(argv[1]) catch return 1) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
test "mark oracle covers cycles, shared children and unreachable suffix" {
    for ([_]usize{ 3, 7, 8 }) |mode| {
        prepare(mode, max, 1);
        var count: usize = 0;
        for (answer) |v| count += v;
        try std.testing.expect(count == if (mode == 8) @as(usize, max / 8) else max);
    }
}
