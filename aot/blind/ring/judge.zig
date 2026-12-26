//! Trusted ring-v1 caller, linked separately with the system CRT.
const std = @import("std");
const builtin = @import("builtin");

pub const debug = @import("jit_unwind").debug;

const max_n = 1_000_000;
const max_t = 4096;
const modulus = 1_000_000_007;
const samples = 13;
const Input = struct { n: u32, t: u32 };
const Entry = *const fn (u32, u32) callconv(.c) u32;
extern fn ring(n: u32, t: u32) u32;

const batches = [_]struct { count: usize, board: Input, min_n: u32, max_n: u32 }{
    .{ .count = 256, .board = .{ .n = 20000, .t = 64 }, .min_n = 18000, .max_n = 22000 },
    .{ .count = 512, .board = .{ .n = 80000, .t = 16 }, .min_n = 72000, .max_n = 88000 },
};
const max_batch = batches[batches.len - 1].count;
const Timings = [batches.len][samples]u64;

comptime {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64 or !builtin.abi.isGnu())
        @compileError("ring judge requires Linux x86-64 with the GNU libc ABI");
    if (!builtin.is_test) @export(&runMain, .{ .name = "main" });
}

fn parseSeed(arg: [*:0]const u8) error{InvalidSeed}!u32 {
    var value: u32 = 0;
    var i: usize = 0;
    while (arg[i] != 0) : (i += 1) {
        const digit = arg[i];
        if (digit < '0' or digit > '9') return error.InvalidSeed;
        const expanded = @as(u64, value) * 10 + (digit - '0');
        if (expanded > 0xffff_ffff) return error.InvalidSeed;
        value = @intCast(expanded);
    }
    if (value == 0) return error.InvalidSeed;
    return value;
}

const Rng = struct {
    state: u64,

    fn next(self: *Rng) u64 {
        // SplitMix64: full-period counter followed by a bijective mixer.
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    fn uniform(self: *Rng, low: u32, high: u32) u32 {
        const span = @as(u64, high) - low + 1;
        const threshold = (0 -% span) % span;
        while (true) {
            const draw = self.next();
            if (draw >= threshold) return low + @as(u32, @intCast(draw % span));
        }
    }
};

fn fillInputs(index: usize, seed: u32, inputs: []Input) void {
    const batch = batches[index];
    // Isolate the score streams from each other and from preflight coverage.
    var rng: Rng = .{ .state = (@as(u64, index + 1) << 32) | seed };
    inputs[0] = batch.board;
    for (inputs[1..]) |*input| input.* = .{ .n = rng.uniform(batch.min_n, batch.max_n), .t = batch.board.t };
}

// Independent translation of the benchmark: actual table, separate sum and
// weigh traversals, then checksum, then write. Only used for bounded cases.
fn literal(input: Input) u32 {
    var storage: [max_t]u8 = undefined;
    const data = storage[0..input.t];
    for (data, 1..) |*value, i| value.* = @intCast(i % 13);
    var checksum: u64 = 0;
    for (1..@as(usize, input.n) + 1) |round| {
        var sum: u64 = 0;
        for (data) |value| sum += value;
        var weigh: u64 = 0;
        for (data, 1..) |value, i| weigh += value * i;
        checksum = (checksum * 31 + sum + weigh) % modulus;
        data[round % input.t] = @intCast(round % 13);
    }
    return @intCast(checksum);
}

// O(n+t) time, O(1) scratch. Each cell contributes (i+1)*data[i], for
// one-based i. When round r overwrites a cell, its previous write (if any)
// was exactly t rounds ago. The current checksum must see the old value.
// A contribution sum is at most 12*t*(t+3)/2; use u64 for check * 31.
fn incremental(input: Input) u32 {
    var weighted: u32 = 0;
    var i: u32 = 1;
    while (i <= input.t) : (i += 1) weighted += (i + 1) * (i % 13);
    var checksum: u64 = 0;
    var round: u32 = 1;
    while (round <= input.n) : (round += 1) {
        checksum = (checksum * 31 + weighted) % modulus;
        const slot = round % input.t + 1;
        const old = if (round > input.t) (round - input.t) % 13 else slot % 13;
        weighted = weighted - (slot + 1) * old + (slot + 1) * (round % 13);
    }
    return @intCast(checksum);
}

const Fp = struct {
    const mxcsr_default: u32 = 0x1f80;
    const x87_default: u16 = 0x037f;
    const mxcsr_sticky: u32 = 0x3f;

    mxcsr: u32,
    x87: u16,

    fn prepare() void {
        const mxcsr = mxcsr_default;
        const x87 = x87_default;
        asm volatile (
            \\fnclex
            \\fldcw (%[x87])
            \\ldmxcsr (%[mxcsr])
            :
            : [x87] "r" (&x87),
              [mxcsr] "r" (&mxcsr),
            : .{ .memory = true });
    }

    fn read() Fp {
        var mxcsr: u32 = undefined;
        var x87: u16 = undefined;
        asm volatile (
            \\fnstcw (%[x87])
            \\stmxcsr (%[mxcsr])
            :
            : [x87] "r" (&x87),
              [mxcsr] "r" (&mxcsr),
            : .{ .memory = true });
        return .{ .mxcsr = mxcsr, .x87 = x87 };
    }

    fn valid(fp: Fp) bool {
        return fp.x87 == x87_default and fp.mxcsr & ~mxcsr_sticky == mxcsr_default;
    }
};

fn writeAll(fd: c_int, data: []const u8) error{WriteFailed}!void {
    var left = data;
    while (left.len != 0) {
        const written = std.c.write(fd, left.ptr, left.len);
        if (written <= 0) return error.WriteFailed;
        left = left[@intCast(written)..];
    }
}

fn checkControls(fp: Fp) error{BadFpControls}!void {
    if (fp.valid()) return;
    if (!builtin.is_test) {
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "ring: BadFpControls (MXCSR 0x{x}, x87 CW 0x{x})\n", .{ fp.mxcsr, fp.x87 }) catch unreachable;
        writeAll(2, msg) catch {};
    }
    return error.BadFpControls;
}

fn checkResult(input: Input, actual: u32, expected: u32) error{WrongResult}!void {
    if (actual == expected) return;
    if (!builtin.is_test) {
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "ring({d}, {d}): WrongResult (got {d}, expected {d})\n", .{ input.n, input.t, actual, expected }) catch unreachable;
        writeAll(2, msg) catch {};
    }
    return error.WrongResult;
}

fn check(entry: Entry, input: Input, expected: u32) !void {
    Fp.prepare();
    const actual = entry(input.n, input.t);
    try checkControls(Fp.read());
    try checkResult(input, actual, expected);
}

fn checkLiteral(entry: Entry, input: Input) !void {
    const expected = literal(input);
    if (incremental(input) != expected) return error.OracleDisagreement;
    try check(entry, input, expected);
}

fn preflight(entry: Entry, seed: u32) !void {
    for (1..21) |t| {
        for (0..34) |n| try checkLiteral(entry, .{ .n = @intCast(n), .t = @intCast(t) });
    }
    for ([_]u32{ 31, 32, 33, 63, 64, 65, 127, 128, 129, 255, 256, 257, 4095, 4096 }) |t| {
        for ([_]u32{ 0, 1, 2 }) |n| try checkLiteral(entry, .{ .n = n, .t = t });
    }
    for ([_]Input{
        .{ .n = 63, .t = 64 },     .{ .n = 64, .t = 64 },     .{ .n = 65, .t = 64 },
        .{ .n = 257, .t = 37 },    .{ .n = 4095, .t = 4096 }, .{ .n = 4096, .t = 4096 },
        .{ .n = 4097, .t = 4096 },
    }) |input| try checkLiteral(entry, input);

    var rng: Rng = .{ .state = seed };
    for (0..12) |_| {
        try checkLiteral(entry, .{ .n = rng.uniform(34, 257), .t = rng.uniform(21, 127) });
    }
    for (0..12) |_| {
        const input: Input = .{ .n = rng.uniform(258, 8192), .t = rng.uniform(128, max_t) };
        try check(entry, input, incremental(input));
    }
    for (0..8) |i| {
        const lo = 100_001 + @as(u32, @intCast(i)) * 100_000;
        const input: Input = .{ .n = rng.uniform(lo, lo + 99_999), .t = rng.uniform(1, 64) };
        try check(entry, input, incremental(input));
    }
    for ([_]Input{
        .{ .n = max_n - 1, .t = 1 }, .{ .n = max_n, .t = 1 },
        .{ .n = max_n, .t = 3 },     .{ .n = max_n, .t = max_t },
    }) |input| try check(entry, input, incremental(input));
}

fn now() error{ClockFailed}!u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return error.ClockFailed;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

inline fn callBatch(entry: Entry, inputs: []const Input, actual: [*]volatile u32) void {
    // Materialize every answer, in order, inside the interval. Validation,
    // FP checks, oracle work and printing are outside it.
    for (inputs, 0..) |input, i| actual[i] = entry(input.n, input.t);
}

fn checkBatch(inputs: []const Input, actual: []const u32, expected: []const u32) !void {
    try checkControls(Fp.read());
    for (inputs, actual, expected) |input, got, want| try checkResult(input, got, want);
}

noinline fn sample(entry: Entry, inputs: []const Input, actual: []u32, expected: []const u32) !u64 {
    Fp.prepare();
    const start = try now();
    callBatch(entry, inputs, actual.ptr);
    const stop = try now();
    // The clock call is also subject to SysV's FP control preservation.
    try checkBatch(inputs, actual, expected);
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}

fn judge(entry: Entry, seed: u32) !Timings {
    try preflight(entry, seed);
    var inputs: [max_batch]Input = undefined;
    var expected: [max_batch]u32 = undefined;
    var actual: [max_batch]u32 = undefined;
    var timings: Timings = undefined;
    for (batches, &timings, 0..) |batch, *row, index| {
        const ins = inputs[0..batch.count];
        const wants = expected[0..batch.count];
        const gots = actual[0..batch.count];
        fillInputs(index, seed, ins);
        for (ins, wants) |input, *want| want.* = incremental(input);
        Fp.prepare();
        callBatch(entry, ins, gots.ptr);
        try checkBatch(ins, gots, wants);
        for (row) |*elapsed| elapsed.* = try sample(entry, ins, gots, wants);
    }
    return timings;
}

// Pi protocol: <batch call count> <zero-based export mode> <thread CPU ns>.
const TimingBuffer = [batches.len * samples * 28]u8;
fn formatTimings(buf: *TimingBuffer, timings: Timings) ![]const u8 {
    var used: usize = 0;
    for (batches, timings) |batch, row| {
        for (row) |elapsed| {
            const line = try std.mem.print(buf[used..], "{d} 0 {d}\n", .{ batch.count, elapsed });
            used += line.len;
        }
    }
    return buf[0..used];
}

fn run(seed: u32) !void {
    // As in Pi, isolation and other limits are supplied by the runner.
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    const timings = try judge(ring, seed);
    var buf: TimingBuffer = undefined;
    try writeAll(1, try formatTimings(&buf, timings));
}

fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    const seed = if (argc == 2) parseSeed(argv[1]) else error.InvalidSeed;
    const result = if (seed) |s| run(s) else |err| err;
    result catch |err| {
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "ring judge: {s}\n", .{@errorName(err)}) catch unreachable;
        writeAll(2, msg) catch {};
        return 1;
    };
    return 0;
}

test "nonzero decimal u32 seed syntax" {
    try std.testing.expectEqual(@as(u32, 1), try parseSeed("1"));
    try std.testing.expectEqual(@as(u32, 42), try parseSeed("0042"));
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), try parseSeed("4294967295"));
    for ([_][*:0]const u8{ "", "0", "00", "+1", "-1", " 1", "1 ", "1x", "0x1", "4294967296", "18446744073709551616" }) |arg| {
        try std.testing.expectError(error.InvalidSeed, parseSeed(arg));
    }
}

test "batch inputs are deterministic, change with seed and begin at the board pairs" {
    var a: [max_batch]Input = undefined;
    var b: [max_batch]Input = undefined;
    try std.testing.expectEqual(@as(usize, 256), batches[0].count);
    try std.testing.expectEqual(@as(usize, 512), batches[1].count);
    for (batches, 0..) |batch, i| {
        const first = a[0..batch.count];
        const second = b[0..batch.count];
        fillInputs(i, 42, first);
        fillInputs(i, 42, second);
        try std.testing.expectEqual(batch.board, first[0]);
        for (first, second) |l, r| try std.testing.expectEqual(l, r);
        fillInputs(i, 0xffff_ffff, second);
        try std.testing.expectEqual(first[0], second[0]);
        var changed: usize = 0;
        for (first[1..], second[1..]) |l, r| {
            for ([_]Input{ l, r }) |input| {
                try std.testing.expectEqual(batch.board.t, input.t);
                try std.testing.expect(input.n >= batch.min_n and input.n <= batch.max_n);
            }
            if (l.n != r.n) changed += 1;
        }
        try std.testing.expect(changed > batch.count / 2);
    }
}

test "both ring oracles match unchanged tier-0 results" {
    for ([_]struct { u32, u32, u32 }{
        .{ 0, 1, 0 },
        .{ 0, 4096, 0 },
        .{ 1, 1, 2 },
        .{ 1, 13, 728 },
        .{ 1, 4096, 50380787 },
        .{ 2, 1, 64 },
        .{ 2, 2, 253 },
        .{ 3, 2, 7850 },
        .{ 4, 3, 612577 },
        .{ 12, 13, 848082218 },
        .{ 13, 13, 290549384 },
        .{ 14, 13, 7031647 },
        .{ 15, 16, 204895092 },
        .{ 16, 16, 351748668 },
        .{ 17, 16, 904209500 },
        .{ 64, 64, 134410529 },
        .{ 65, 64, 166739773 },
        .{ 257, 37, 240922193 },
        .{ 4095, 4096, 26590851 },
        .{ 4096, 4096, 874717643 },
        .{ 4097, 4096, 166648006 },
        .{ 20000, 64, 865981136 },
        .{ 80000, 16, 905003143 },
        .{ 999999, 1, 719544901 },
        .{ 1000000, 1, 305891777 },
        .{ 1000000, 3, 828922336 },
    }) |case| {
        const input: Input = .{ .n = case[0], .t = case[1] };
        try std.testing.expectEqual(case[2], literal(input));
        try std.testing.expectEqual(case[2], incremental(input));
    }
}

test "full preflight exercises both oracles; rejects a board-only entry" {
    const stub = struct {
        fn correct(n: u32, t: u32) callconv(.c) u32 {
            return incremental(.{ .n = n, .t = t });
        }
        fn boardOnly(n: u32, t: u32) callconv(.c) u32 {
            if (n == 20000 and t == 64) return 865981136;
            if (n == 80000 and t == 16) return 905003143;
            return 0;
        }
    };
    try preflight(stub.correct, 42);
    try std.testing.expectError(error.WrongResult, preflight(stub.boardOnly, 42));
}

test "timed batches materialize and check every result and verify FP controls" {
    const stub = struct {
        fn clean(n: u32, t: u32) callconv(.c) u32 {
            if (!Fp.read().valid()) return 0xffff_ffff;
            return n * 10 + t;
        }
        fn wrongLast(n: u32, t: u32) callconv(.c) u32 {
            return clean(n, t) + @as(u32, @intFromBool(n == 3));
        }
        fn dirty(n: u32, t: u32) callconv(.c) u32 {
            const mxcsr = Fp.mxcsr_default | 0x8000;
            const x87 = Fp.x87_default | 0x400;
            asm volatile (
                \\ldmxcsr (%[mxcsr])
                \\fldcw (%[x87])
                :
                : [mxcsr] "r" (&mxcsr),
                  [x87] "r" (&x87),
                : .{ .memory = true });
            return n * 10 + t;
        }
    };
    const inputs = [_]Input{ .{ .n = 2, .t = 3 }, .{ .n = 0, .t = 11 }, .{ .n = 3, .t = 1 } };
    const expected = [_]u32{ 23, 11, 31 };
    var got: [inputs.len]u32 = undefined;
    defer Fp.prepare();
    _ = stub.dirty(2, 3);
    _ = try sample(stub.clean, &inputs, &got, &expected);
    try std.testing.expectEqual(expected, got);
    try std.testing.expectError(error.WrongResult, sample(stub.wrongLast, &inputs, &got, &expected));
    try std.testing.expectEqual(@as(u32, 32), got[2]);
    try std.testing.expectError(error.BadFpControls, sample(stub.dirty, &inputs, &got, &expected));
    try std.testing.expectError(error.BadFpControls, check(stub.dirty, inputs[0], expected[0]));
}

test "FP rounding, masks, precision, FTZ and DAZ must be preserved, sticky flags need not" {
    defer Fp.prepare();
    Fp.prepare();
    const clean = Fp.read();
    try std.testing.expectEqual(Fp{ .mxcsr = Fp.mxcsr_default, .x87 = Fp.x87_default }, clean);
    try checkControls(.{ .mxcsr = clean.mxcsr | Fp.mxcsr_sticky, .x87 = clean.x87 });
    for ([_]u32{ 0x40, 0x80, 0x2000, 0x8000 }) |flag| {
        try std.testing.expectError(error.BadFpControls, checkControls(.{ .mxcsr = clean.mxcsr ^ flag, .x87 = clean.x87 }));
    }
    for ([_]u16{ 0x20, 0x100, 0x400 }) |flag| {
        try std.testing.expectError(error.BadFpControls, checkControls(.{ .mxcsr = clean.mxcsr, .x87 = clean.x87 ^ flag }));
    }
}

test "Pi protocol emits thirteen zero-mode rows for each batch size" {
    var buf: TimingBuffer = undefined;
    const rows = try formatTimings(&buf, .{ @splat(18446744073709551615), @splat(2) });
    var offset: usize = 0;
    for ([_][]const u8{ "256 0 18446744073709551615\n", "512 0 2\n" }) |line| {
        for (0..13) |_| {
            try std.testing.expectEqualStrings(line, rows[offset..][0..line.len]);
            offset += line.len;
        }
    }
    try std.testing.expectEqual(offset, rows.len);
}
