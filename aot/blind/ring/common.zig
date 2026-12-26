//! Shared checksum oracles, correctness preflight, and timing for the ring judges.
const std = @import("std");
const builtin = @import("builtin");

pub const max_n = 1_000_000;
pub const max_t = 4096;
const modulus = 1_000_000_007;
pub const samples = 13;
pub const Input = struct { n: u32, t: u32 };
pub const Entry = *const fn (u32, u32) callconv(.c) u32;

pub fn parseSeed(arg: [*:0]const u8) error{InvalidSeed}!u32 {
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

pub const Rng = struct {
    state: u64,

    fn next(self: *Rng) u64 {
        // SplitMix64: full-period counter followed by a bijective mixer.
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn uniform(self: *Rng, low: u32, high: u32) u32 {
        const span = @as(u64, high) - low + 1;
        const threshold = (0 -% span) % span;
        while (true) {
            const draw = self.next();
            if (draw >= threshold) return low + @as(u32, @intCast(draw % span));
        }
    }
};

// Independent translation of the benchmark: actual table, separate sum and
// weigh traversals, then checksum, then write. Only used for bounded cases.
pub fn literal(input: Input) u32 {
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
pub fn incremental(input: Input) u32 {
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

pub const Fp = struct {
    pub const mxcsr_default: u32 = 0x1f80;
    pub const x87_default: u16 = 0x037f;
    pub const mxcsr_sticky: u32 = 0x3f;

    mxcsr: u32,
    x87: u16,

    pub fn prepare() void {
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

    pub fn read() Fp {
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

    pub fn valid(fp: Fp) bool {
        return fp.x87 == x87_default and fp.mxcsr & ~mxcsr_sticky == mxcsr_default;
    }
};

pub fn writeAll(fd: c_int, data: []const u8) error{WriteFailed}!void {
    var left = data;
    while (left.len != 0) {
        const written = std.c.write(fd, left.ptr, left.len);
        if (written <= 0) return error.WriteFailed;
        left = left[@intCast(written)..];
    }
}

pub fn checkControls(fp: Fp) error{BadFpControls}!void {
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

pub fn check(entry: Entry, input: Input, expected: u32) !void {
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

pub fn preflight(entry: Entry, seed: u32) !void {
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

pub fn now() error{ClockFailed}!u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return error.ClockFailed;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

pub inline fn callBatch(entry: Entry, inputs: []const Input, actual: [*]volatile u32) void {
    // Materialize every answer, in order, inside the interval. Validation,
    // FP checks, oracle work and printing are outside it.
    for (inputs, 0..) |input, i| actual[i] = entry(input.n, input.t);
}

pub fn checkBatch(inputs: []const Input, actual: []const u32, expected: []const u32) !void {
    try checkControls(Fp.read());
    for (inputs, actual, expected) |input, got, want| try checkResult(input, got, want);
}

pub noinline fn sample(entry: Entry, inputs: []const Input, actual: []u32, expected: []const u32) !u64 {
    Fp.prepare();
    const start = try now();
    callBatch(entry, inputs, actual.ptr);
    const stop = try now();
    // The clock call is also subject to SysV's FP control preservation.
    try checkBatch(inputs, actual, expected);
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}
