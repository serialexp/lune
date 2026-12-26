//! Trusted ring-v1 caller, linked separately with the system CRT.
//! To replay historical operator pins for this source and the object, use
//! the historical checkout (e.g. 5af2542b), before the ring-v2 sharing refactor.
const std = @import("std");
const builtin = @import("builtin");

pub const debug = @import("jit_unwind").debug;

const shared = @import("common.zig");
const samples = shared.samples;
const Input = shared.Input;
const Entry = shared.Entry;
const Rng = shared.Rng;
const Fp = shared.Fp;
const parseSeed = shared.parseSeed;
const incremental = shared.incremental;
const literal = shared.literal;
const writeAll = shared.writeAll;
const checkControls = shared.checkControls;
const check = shared.check;
const preflight = shared.preflight;
const callBatch = shared.callBatch;
const checkBatch = shared.checkBatch;
const sample = shared.sample;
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

fn fillInputs(index: usize, seed: u32, inputs: []Input) void {
    const batch = batches[index];
    // Isolate the score streams from each other and from preflight coverage.
    var rng: Rng = .{ .state = (@as(u64, index + 1) << 32) | seed };
    inputs[0] = batch.board;
    for (inputs[1..]) |*input| input.* = .{ .n = rng.uniform(batch.min_n, batch.max_n), .t = batch.board.t };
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
