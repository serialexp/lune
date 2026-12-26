//! Trusted ring-v2 caller, linked separately with the system CRT.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("ring_common");

pub const debug = @import("jit_unwind").debug;

const Input = shared.Input;
const Rng = shared.Rng;
const anchor_count = 10;
const variants = 16;
const copies = 16;
pub const batch_count = variants * copies;
const mixed_mode = anchor_count;
const short_mode = mixed_mode + 1;
const transition_mode = short_mode + 1;
const fixed_n_mode = transition_mode + 1;
pub const mode_count = fixed_n_mode + anchor_count;
const Timings = [mode_count][shared.samples]u64;
const TimingBuffer = [mode_count * shared.samples * 28]u8;
extern fn ring(n: u32, t: u32) u32;

comptime {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64 or !builtin.abi.isGnu())
        @compileError("ring judge requires Linux x86-64 with the GNU libc ABI");
    if (!builtin.is_test and !@hasDecl(@import("root"), "ring_v2_input_consumer"))
        @export(&runMain, .{ .name = "main" });
}

fn nAnchor(i: u32) u32 {
    return shared.max_n * i / (anchor_count - 1);
}

fn tAnchor(i: u32) u32 {
    return 1 + 455 * i;
}

fn shuffle(rng: *Rng, items: anytype) void {
    var i = items.len;
    while (i > 1) {
        i -= 1;
        const j = rng.uniform(0, @intCast(i));
        const tmp = items[i];
        items[i] = items[j];
        items[j] = tmp;
    }
}

// Draw from disjoint inclusive, contiguous strata, covering the entire axis.
fn stratified(rng: *Rng, low: u32, high: u32, i: usize) u32 {
    const span = high - low + 1;
    const index: u32 = @intCast(i);
    return rng.uniform(low + span * index / variants, low + span * (index + 1) / variants - 1);
}

fn same(a: Input, b: Input) bool {
    return a.n == b.n and a.t == b.t;
}

fn fixedPairs(rng: *Rng, fixed_n: bool, index: u32) [variants]Input {
    var pairs: [variants]Input = undefined;
    for (0..anchor_count) |i| {
        pairs[i] = if (fixed_n)
            .{ .n = nAnchor(index), .t = tAnchor(@intCast(i)) }
        else
            .{ .n = nAnchor(@intCast(i)), .t = tAnchor(index) };
    }
    for (anchor_count..variants) |i| {
        // Uniform without replacement from the non-anchor values on this axis.
        draw: while (true) {
            const pair: Input = if (fixed_n)
                .{ .n = nAnchor(index), .t = rng.uniform(1, shared.max_t) }
            else
                .{ .n = rng.uniform(0, shared.max_n), .t = tAnchor(index) };
            for (pairs[0..i]) |prior| {
                if (same(prior, pair)) continue :draw;
            }
            pairs[i] = pair;
            break;
        }
    }
    return pairs;
}

fn fillPairs(mode: usize, rng: *Rng) [variants]Input {
    switch (mode) {
        0...anchor_count - 1 => return fixedPairs(rng, false, @intCast(mode)),
        fixed_n_mode...mode_count - 1 => return fixedPairs(rng, true, @intCast(mode - fixed_n_mode)),
        mixed_mode => {
            var lengths: [variants]u32 = undefined;
            for (&lengths, 0..) |*t, i| t.* = stratified(rng, 1, shared.max_t, i);
            shuffle(rng, &lengths);
            var pairs: [variants]Input = undefined;
            for (&pairs, lengths, 0..) |*pair, t, i| {
                pair.* = .{ .n = stratified(rng, 0, shared.max_n, i), .t = t };
            }
            return pairs;
        },
        short_mode => {
            var pairs: [variants]Input = undefined;
            for (&pairs, 0..) |*pair, i| {
                const t = stratified(rng, 1, shared.max_t, i);
                pair.* = .{ .n = rng.uniform(0, t - 1), .t = t };
            }
            return pairs;
        },
        transition_mode => {
            var offsets: [variants]u32 = undefined;
            for (&offsets, 0..) |*offset, i| offset.* = @intCast(i % 3);
            shuffle(rng, &offsets);
            var pairs: [variants]Input = undefined;
            for (&pairs, offsets, 0..) |*pair, offset, i| {
                const t = stratified(rng, 1, shared.max_t, i);
                pair.* = .{ .n = t - 1 + offset, .t = t };
            }
            return pairs;
        },
        else => unreachable,
    }
}

pub const Oracle = struct {
    cases: [mode_count * variants]struct { input: Input, expected: u32 } = undefined,
    used: usize = 0,

    pub fn lookup(self: *Oracle, input: Input) u32 {
        for (self.cases[0..self.used]) |previous| {
            if (same(input, previous.input)) return previous.expected;
        }
        const expected = shared.incremental(input);
        self.cases[self.used] = .{ .input = input, .expected = expected };
        self.used += 1;
        return expected;
    }
};

fn makeOrder(rng: *Rng) [batch_count]u8 {
    var order: [batch_count]u8 = undefined;
    for (&order, 0..) |*slot, i| slot.* = @intCast(i % variants);
    shuffle(rng, &order);
    return order;
}

fn modeRng(mode: usize, seed: u32) Rng {
    // Independent stream per mode, separate from both v1 and preflight.
    return .{ .state = ((0x200 + @as(u64, mode)) << 32) | seed };
}

pub const Batch = struct {
    inputs: [batch_count]Input,
    expected: [batch_count]u32,
};

// Both the isolated judge and the trusted source/witness comparison use
// exactly this stream, shuffle, and independent oracle.
pub fn makeBatch(mode: usize, seed: u32, oracle: *Oracle, batch: *Batch) void {
    var rng = modeRng(mode, seed);
    const pairs = fillPairs(mode, &rng);
    var answers: [variants]u32 = undefined;
    for (pairs, &answers) |pair, *answer| answer.* = oracle.lookup(pair);
    for (makeOrder(&rng), &batch.inputs, &batch.expected) |slot, *input, *answer| {
        input.* = pairs[slot];
        answer.* = answers[slot];
    }
}

fn judge(entry: shared.Entry, seed: u32) !Timings {
    try shared.preflight(entry, seed);
    var oracle: Oracle = .{};
    var timings: Timings = undefined;
    for (&timings, 0..) |*row, mode| {
        var batch: Batch = undefined;
        makeBatch(mode, seed, &oracle, &batch);
        var actual: [batch_count]u32 = undefined;
        shared.Fp.prepare();
        shared.callBatch(entry, &batch.inputs, &actual);
        try shared.checkBatch(&batch.inputs, &actual, &batch.expected);
        for (row) |*elapsed| elapsed.* = try shared.sample(entry, &batch.inputs, &actual, &batch.expected);
    }
    return timings;
}

fn formatTimings(buf: *TimingBuffer, timings: Timings) ![]const u8 {
    var used: usize = 0;
    for (timings, 0..) |row, mode| {
        for (row) |elapsed| {
            const line = try std.mem.print(buf[used..], "{d} {d} {d}\n", .{ batch_count, mode, elapsed });
            used += line.len;
        }
    }
    return buf[0..used];
}

fn run(seed: u32) !void {
    // The isolated runner supplies the 10 CPU-second limit and other limits.
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    try measure(ring, seed);
}

/// Also used by the trusted offline compiler with its own mapped entry.
pub fn measure(entry: shared.Entry, seed: u32) !void {
    const timings = try judge(entry, seed);
    var buf: TimingBuffer = undefined;
    try shared.writeAll(1, try formatTimings(&buf, timings));
}

fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    const seed = if (argc == 2) shared.parseSeed(argv[1]) else error.InvalidSeed;
    const result = if (seed) |s| run(s) else |err| err;
    result catch |err| {
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "ring-v2 judge: {s}\n", .{@errorName(err)}) catch unreachable;
        shared.writeAll(2, msg) catch {};
        return 1;
    };
    return 0;
}

fn modePairs(mode: usize, seed: u32) [variants]Input {
    var rng = modeRng(mode, seed);
    return fillPairs(mode, &rng);
}

test "ring-v2 covers both orientations of the fixed 10 by 10 grid" {
    const ns = [_]u32{ 0, 111111, 222222, 333333, 444444, 555555, 666666, 777777, 888888, 1000000 };
    const ts = [_]u32{ 1, 456, 911, 1366, 1821, 2276, 2731, 3186, 3641, 4096 };
    for (ns, ts, 0..) |n, t, i| {
        const fixed_t = modePairs(i, 42);
        const fixed_n = modePairs(13 + i, 42);
        for (ns, ts, 0..) |other_n, other_t, j| {
            try std.testing.expectEqual(Input{ .n = other_n, .t = t }, fixed_t[j]);
            try std.testing.expectEqual(Input{ .n = n, .t = other_t }, fixed_n[j]);
        }
        for (fixed_t[10..], fixed_n[10..]) |t_case, n_case| {
            try std.testing.expectEqual(t, t_case.t);
            try std.testing.expectEqual(n, n_case.n);
        }
    }
}

test "ring-v2 mixed modes stratify lengths and cover short and transition paths" {
    for ([_]u32{ 1, 42, 0xffff_ffff }) |seed| {
        for (10..13) |mode| {
            const pairs = modePairs(mode, seed);
            var lengths: [variants]bool = @splat(false);
            var offsets: [3]usize = @splat(0);
            for (pairs, 0..) |pair, i| {
                const stratum = (pair.t - 1) / 256;
                try std.testing.expect(!lengths[stratum]);
                lengths[stratum] = true;
                switch (mode) {
                    10 => {
                        try std.testing.expect(pair.n >= 1_000_001 * i / 16);
                        try std.testing.expect(pair.n < 1_000_001 * (i + 1) / 16);
                    },
                    11 => try std.testing.expect(pair.n < pair.t),
                    12 => {
                        try std.testing.expect(pair.n >= pair.t - 1 and pair.n <= pair.t + 1);
                        offsets[pair.n + 1 - pair.t] += 1;
                    },
                    else => unreachable,
                }
            }
            if (mode == 12) try std.testing.expectEqual([3]usize{ 6, 5, 5 }, offsets);
        }
    }
}

test "ring-v2 distinct seeded pairs and sixteen copies in every shuffled batch" {
    for (0..mode_count) |mode| {
        var first = modeRng(mode, 42);
        var repeat = modeRng(mode, 42);
        const pairs = fillPairs(mode, &first);
        try std.testing.expectEqual(pairs, fillPairs(mode, &repeat));
        const changed = modePairs(mode, 0xffff_ffff);
        var differences: usize = 0;
        for (pairs, changed, 0..) |pair, other, i| {
            try std.testing.expect(pair.n <= shared.max_n and pair.t >= 1 and pair.t <= shared.max_t);
            for (pairs[0..i]) |prior| try std.testing.expect(!same(pair, prior));
            if (!same(pair, other)) differences += 1;
        }
        try std.testing.expect(differences >= 5);
        const order = makeOrder(&first);
        try std.testing.expectEqual(order, makeOrder(&repeat));
        var counts: [variants]usize = @splat(0);
        var moved: usize = 0;
        for (order, 0..) |slot, i| {
            try std.testing.expect(slot < variants);
            counts[slot] += 1;
            if (slot != i % variants) moved += 1;
        }
        try std.testing.expect(moved > batch_count / 2);
        try std.testing.expectEqual(@as([variants]usize, @splat(16)), counts);
    }
}

test "ring-v2 exposed batch preserves shuffled inputs and oracle answers" {
    var oracle: Oracle = .{};
    var batch: Batch = undefined;
    for (0..mode_count) |mode| {
        makeBatch(mode, 42, &oracle, &batch);
        var rng = modeRng(mode, 42);
        const pairs = fillPairs(mode, &rng);
        for (makeOrder(&rng), batch.inputs, batch.expected) |slot, input, expected| {
            try std.testing.expectEqual(pairs[slot], input);
            try std.testing.expectEqual(oracle.lookup(input), expected);
        }
    }
}

test "ring-v2 caches oracle results even across transposed batches" {
    var oracle: Oracle = .{};
    const fixed_t = modePairs(0, 42)[1];
    const fixed_n = modePairs(14, 42)[0];
    try std.testing.expectEqual(fixed_t, fixed_n);
    const expected = shared.incremental(fixed_t);
    try std.testing.expectEqual(expected, oracle.lookup(fixed_t));
    try std.testing.expectEqual(expected, oracle.lookup(fixed_n));
    try std.testing.expectEqual(@as(usize, 1), oracle.used);
    try std.testing.expectEqual(@as(u32, 2), oracle.lookup(.{ .n = 1, .t = 1 }));
    try std.testing.expectEqual(@as(usize, 2), oracle.used);
}

test "ring-v2 protocol emits thirteen 256-call rows per mode" {
    var timings: Timings = undefined;
    for (&timings, 0..) |*row, mode| {
        row.* = @splat(mode + 1);
        row[row.len - 1] = 18446744073709551615;
    }
    var buffer: TimingBuffer = undefined;
    const rows = try formatTimings(&buffer, timings);
    var offset: usize = 0;
    for (0..23) |mode| {
        var line: [28]u8 = undefined;
        const ordinary = try std.mem.print(&line, "256 {d} {d}\n", .{ mode, mode + 1 });
        for (0..12) |_| {
            try std.testing.expectEqualStrings(ordinary, rows[offset..][0..ordinary.len]);
            offset += ordinary.len;
        }
        const last = try std.mem.print(&line, "256 {d} 18446744073709551615\n", .{mode});
        try std.testing.expectEqualStrings(last, rows[offset..][0..last.len]);
        offset += last.len;
    }
    try std.testing.expectEqual(offset, rows.len);
}
