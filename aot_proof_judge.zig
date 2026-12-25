//! Isolated certificate oracle: compare the complete ordered plan, not a sum.
const grid = @import("aot/grid.zig");
const std = @import("std");
const builtin = @import("builtin");

pub const debug = @import("jit_unwind").debug;

const max_n = 50_000_000;
const sizes = [_]u32{ 5_000_000, max_n };
const samples = 13;
extern fn certify(a: f64, d: u32, b: u32, n: u32, out: *[256]u64) u32;

comptime {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64 or !builtin.abi.isGnu())
        @compileError("Proof judge requires Linux x86-64 with the GNU libc ABI");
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
fn now() error{ClockFailed}!u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0) return error.ClockFailed;
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

const Case = struct {
    a: f64 = 1,
    d: u32 = 2,
    b: u32 = 1,
    n: u32,

    fn oracle(c: Case) ?grid.Plan {
        Fp.prepare();
        return grid.prove(.{ .numerator = c.a, .stride = c.d, .intercept = c.b, .scale = 1 }, c.n, max_n) catch null;
    }

    fn check(c: Case, plan: ?*const grid.Plan, poison: u64) !u64 {
        var words: [258]u64 align(32) = @splat(poison);
        Fp.prepare();
        const start = try now();
        const count = certify(c.a, c.d, c.b, c.n, words[1..257]);
        const end = try now();
        if (!Fp.read().valid()) return error.BadFpControls;
        if (words[0] != poison or words[257] != poison) return error.Overwrite;
        if (plan) |p| {
            if (count != p.count) return error.WrongCount;
            for (p.events[0..p.count], 1..) |event, i| {
                const word = (@as(u64, @as(u32, @bitCast(event.delta))) << 32) | event.index;
                if (words[i] != word) return error.WrongEvent;
            }
        } else if (count != 0xffffffff) return error.ExpectedRejection;
        return end - start;
    }

    fn verify(c: Case, poison: u64) !void {
        const plan = c.oracle();
        _ = try c.check(if (plan) |*p| p else null, poison);
    }
};

const Timings = [sizes.len][samples]u64;
fn judge(seed: u32) !Timings {
    var state = seed;
    for (34..162) |i| try (Case{ .n = @intCast(i) }).verify(next(&state));
    for ([_]f64{ 0x1p-1074, 0x1p-1022, 0x1p-1021, 0x1p-1019, 0.75, 1.5, 0x1.fffffffffffffp1023 }) |a| {
        try (Case{ .a = a, .n = 4097 }).verify(next(&state));
    }
    for (0..256) |i| {
        const n = 34 + next(&state) % 100000;
        const b = 1 + next(&state) % 64;
        const d = if (i % 4 == 0) (2147483647 - b) / n else 1 + next(&state) % 128;
        const a: f64 = @bitCast((@as(u64, 1 + next(&state) % 2046) << 52) | (@as(u64, next(&state) & 0xfffff) << 32) | next(&state));
        try (Case{ .a = a, .d = d, .b = b, .n = n }).verify(next(&state));
    }
    try (Case{ .a = 2, .d = 4, .n = max_n - 1 }).verify(next(&state));
    var timings: Timings = undefined;
    for (sizes, &timings) |n, *row| {
        const c = Case{ .n = n };
        const plan = c.oracle() orelse return error.InvalidOracle;
        _ = try c.check(&plan, next(&state));
        for (row) |*elapsed| elapsed.* = try c.check(&plan, next(&state));
    }
    return timings;
}

fn printTimings(timings: Timings) !void {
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
    try printTimings(try judge(seed));
}

fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    const seed = if (argc == 2) parseSeed(argv[1]) else error.InvalidSeed;
    const result = if (seed) |s| run(s) else |err| err;
    result catch |err| {
        var buf: [96]u8 = undefined;
        const msg = std.mem.print(&buf, "proof judge: {s}\n", .{@errorName(err)}) catch unreachable;
        writeAll(2, msg) catch {};
        return 1;
    };
    return 0;
}
