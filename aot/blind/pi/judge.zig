//! Trusted caller for Leibniz v1. Link as a separate object with the system CRT.
const std = @import("std");
const builtin = @import("builtin");

pub const debug = @import("jit_unwind").debug;

const max_n = 50_000_000;
const sizes = [_]u32{ 50_000, 5_000_000 };
const samples = 13;
const Entry = *const fn (u32) callconv(.c) f64;
extern fn leibniz(n: u32) f64;

comptime {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64 or !builtin.abi.isGnu())
        @compileError("Leibniz judge requires Linux x86-64 with the GNU libc ABI");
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

fn next(state: *u32) u32 {
    state.* ^= state.* << 13;
    state.* ^= state.* >> 17;
    state.* ^= state.* << 5;
    return state.*;
}

// Bounded seeded coverage: small, medium, and four bands across the upper
// range. Keep these separate from the scored sizes, even on a seed collision.
fn varied(seed: u32) [64]u32 {
    const high_band = (max_n - 250_000) / 4;
    var state = seed;
    var ns: [64]u32 = undefined;
    for (ns[0..32]) |*n| n.* = 130 + next(&state) % (4097 - 130);
    for (ns[32..60]) |*n| n.* = 4097 + next(&state) % (250_001 - 4097);
    for (ns[60..], 0..) |*n, i| {
        const band: u32 = @intCast(i);
        n.* = 250_001 + high_band * band + next(&state) % high_band;
    }
    for (&ns) |*n| {
        if (n.* == sizes[0] or n.* == sizes[1]) n.* += 1;
    }
    return ns;
}

// Keep the guest recurrence literal: no reciprocal rewrite, reassociation,
// or fused denominator operation. Under the set controls, x86-64 uses binary64.
noinline fn oracle(n: u32) f64 {
    @setFloatMode(.strict);
    var sum: f64 = 0.0;
    var sign: f64 = 1.0;
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        sum = sum + sign / (2.0 * @as(f64, @floatFromInt(k)) + 1.0);
        sign = sign * -1.0;
    }
    return sum * 4.0;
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

fn bits(value: f64) u64 {
    return @bitCast(value);
}

fn expectedBits(n: u32) u64 {
    Fp.prepare();
    return bits(oracle(n));
}

fn verdict(fp: Fp, actual: u64, expected: u64) error{ BadFpControls, WrongResult }!void {
    if (!fp.valid()) return error.BadFpControls;
    if (actual != expected) return error.WrongResult;
}

fn writeAll(fd: c_int, data: []const u8) error{WriteFailed}!void {
    var left = data;
    while (left.len != 0) {
        const written = std.c.write(fd, left.ptr, left.len);
        if (written <= 0) return error.WriteFailed;
        left = left[@intCast(written)..];
    }
}

noinline fn checkResult(n: u32, actual: f64, expected: u64) !void {
    const fp = Fp.read();
    verdict(fp, bits(actual), expected) catch |err| {
        // Expected negative tests must not look like a failed runner protocol.
        if (builtin.is_test) return err;
        var buf: [192]u8 = undefined;
        const msg = std.mem.print(&buf, "leibniz({d}): {s} (got 0x{x}, expected 0x{x}; MXCSR 0x{x}, x87 CW 0x{x})\n", .{
            n, @errorName(err), bits(actual), expected, fp.mxcsr, fp.x87,
        }) catch unreachable;
        writeAll(2, msg) catch {};
        return err;
    };
}

fn check(entry: Entry, n: u32, expected: u64) !void {
    Fp.prepare();
    try checkResult(n, entry(n), expected);
}

fn now() error{ClockFailed}!u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return error.ClockFailed;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

noinline fn sample(entry: Entry, n: u32, expected: u64) !u64 {
    Fp.prepare();
    const start = try now();
    const actual = entry(n);
    const stop = try now();
    // SysV preserves FP control bits across the clock call as well. No setup,
    // validation or formatting is included in the measured interval.
    try checkResult(n, actual, expected);
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}

const Timings = [sizes.len][samples]u64;

fn judge(entry: Entry, seed: u32) !Timings {
    for (0..130) |i| {
        const n: u32 = @intCast(i);
        try check(entry, n, expectedBits(n));
    }
    for ([_]u32{ 255, 256, 257, 4095, 4096, 4097, 65_535, 65_536, 65_537, max_n - 1, max_n }) |n| {
        try check(entry, n, expectedBits(n));
    }
    for (varied(seed)) |n| try check(entry, n, expectedBits(n));

    var timings: Timings = undefined;
    for (sizes, &timings) |n, *row| {
        try check(entry, n - 1, expectedBits(n - 1));
        try check(entry, n + 1, expectedBits(n + 1));
        const expected = expectedBits(n);
        try check(entry, n, expected); // the single untimed warmup at this size
        for (row) |*elapsed| elapsed.* = try sample(entry, n, expected);
    }
    return timings;
}

fn printTimings(timings: Timings) !void {
    // At most seven digits for n, 20 for a u64, plus four separators/marker
    // bytes per row. Publish nothing unless every checked call succeeded.
    var buf: [sizes.len * samples * 31]u8 = undefined;
    var used: usize = 0;
    for (sizes, &timings) |n, *row| {
        for (row) |elapsed| {
            const line = try std.mem.print(buf[used..], "{d} 0 {d}\n", .{ n, elapsed });
            used += line.len;
        }
    }
    try writeAll(1, buf[0..used]);
}

fn run(seed: u32) !void {
    // Match the earlier trial's no-child limit; the runner supplies isolation
    // and the CPU, address-space, file and output limits.
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    try printTimings(try judge(leibniz, seed));
}

fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    const seed = if (argc == 2) parseSeed(argv[1]) else error.InvalidSeed;
    const result = if (seed) |s| run(s) else |err| err;
    result catch |err| {
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "pi judge: {s}\n", .{@errorName(err)}) catch unreachable;
        writeAll(2, msg) catch {};
        return 1;
    };
    return 0;
}

test "decimal nonzero u32 seed, no signs, whitespace or trailing data" {
    try std.testing.expectEqual(@as(u32, 1), try parseSeed("1"));
    try std.testing.expectEqual(@as(u32, 42), try parseSeed("0042"));
    try std.testing.expectEqual(@as(u32, 0xffff_ffff), try parseSeed("4294967295"));
    for ([_][*:0]const u8{ "", "0", "00", "+1", "-1", " 1", "1 ", "1x", "0x1", "4294967296", "18446744073709551616" }) |arg| {
        try std.testing.expectError(error.InvalidSeed, parseSeed(arg));
    }
}

test "variation is deterministic within a seed and covers the intended bands" {
    const a = varied(1);
    try std.testing.expectEqual(a, varied(1));
    const b = varied(0xffff_ffff);
    for (a, b, 0..) |n, m, i| {
        const min: u32 = if (i < 32) 130 else if (i < 60) 4097 else 250_001 + 12_437_500 * @as(u32, @intCast(i - 60));
        const max: u32 = if (i < 32) 4096 else if (i < 60) 250_000 else min + 12_437_499;
        try std.testing.expect(n >= min and n <= max and m >= min and m <= max and max <= max_n);
    }
    try std.testing.expect(a[60] != b[60]);
}

test "ordered oracle matches the benchmark's tier-0 hexadecimal results" {
    for ([_]struct { u32, f64 }{
        .{ 0, 0x0p+0 },
        .{ 1, 0x1p+2 },
        .{ 2, 0x1.5555555555556p+1 },
        .{ 3, 0x1.bbbbbbbbbbbbcp+1 },
        .{ 17, 0x1.99a593c3f710bp+1 },
        .{ 129, 0x1.931db8423fcfdp+1 },
        .{ sizes[0], 0x1.921f0d7e9688cp+1 },
        .{ sizes[1], 0x1.921fb396c3a5fp+1 },
        .{ max_n, 0x1.921fb5194ff42p+1 },
    }) |case| try std.testing.expectEqual(bits(case[1]), expectedBits(case[0]));
}

test "validator rejects different bits and control changes, not sticky flags" {
    Fp.prepare();
    const clean = Fp.read();
    try std.testing.expectEqual(Fp{ .mxcsr = Fp.mxcsr_default, .x87 = Fp.x87_default }, clean);
    try verdict(.{ .mxcsr = clean.mxcsr | 0x20, .x87 = clean.x87 }, 0, 0);
    try std.testing.expectError(error.WrongResult, verdict(clean, bits(-0.0), bits(0.0)));
    try std.testing.expectError(error.WrongResult, verdict(clean, bits(4.0) + 1, bits(4.0)));
    for ([_]u32{ 0x40, 0x80, 0x2000, 0x8000 }) |flag| {
        try std.testing.expectError(error.BadFpControls, verdict(.{ .mxcsr = clean.mxcsr ^ flag, .x87 = clean.x87 }, 0, 0));
    }
    for ([_]u16{ 0x20, 0x100, 0x400 }) |flag| {
        try std.testing.expectError(error.BadFpControls, verdict(.{ .mxcsr = clean.mxcsr, .x87 = clean.x87 ^ flag }, 0, 0));
    }
}

test "calls enter with clean controls and actual control mutations are rejected" {
    const stub = struct {
        fn clean(n: u32) callconv(.c) f64 {
            const fp = Fp.read();
            if (fp.mxcsr != Fp.mxcsr_default or fp.x87 != Fp.x87_default) return -1;
            return oracle(n);
        }
        fn dirty(_: u32) callconv(.c) f64 {
            const ftz: u32 = Fp.mxcsr_default | 0x8000;
            const round_down: u16 = Fp.x87_default | 0x400;
            asm volatile (
                \\ldmxcsr (%[mxcsr])
                \\fldcw (%[x87])
                :
                : [mxcsr] "r" (&ftz),
                  [x87] "r" (&round_down),
                : .{ .memory = true });
            return 4.0;
        }
    };
    defer Fp.prepare();
    _ = stub.dirty(1);
    try check(stub.clean, 2, bits(0x1.5555555555556p+1));
    try std.testing.expectError(error.BadFpControls, check(stub.dirty, 1, bits(4.0)));
    try std.testing.expectError(error.BadFpControls, sample(stub.dirty, 1, bits(4.0)));
}
