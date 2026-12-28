const std = @import("std");
const shared = @import("ring_common");
const C = @import("cases.zig");
pub const debug = @import("jit_unwind").debug;
const Sink = *const fn (c_int, [*]const u8, usize) callconv(.c) i64;
extern fn validate_argv(usize, ?[*]const [*:0]const u8, Sink) callconv(.c) c_int;
const State = struct {
    fault: C.Fault = .none,
    n: usize = 0,
    calls: usize = 0,
    bad: bool = false,
    failed: bool = false,
};
var state = State{};
fn sink(fd: c_int, bytes: [*]const u8, len: usize) callconv(.c) i64 {
    state.calls += 1;
    const left = C.diagnostic[state.n..];
    if (state.failed or fd != 2 or len == 0 or len > left.len or !std.mem.eql(u8, bytes[0..len], left[0..len])) {
        state.bad = true;
        return -5;
    }
    if (state.fault == .interrupt and state.calls % 3 == 1) return -4;
    if ((state.fault == .negative or state.fault == .zero) and state.calls > 1) {
        state.failed = true;
        return if (state.fault == .negative) -5 else 0;
    }
    const n = if (state.fault == .none) len else @min(len, 5);
    state.n += n;
    return @intCast(n);
}

fn sample(c: *const C.Case, valid: bool) !u64 {
    const input = c.data;
    const args = c.args;
    state = .{ .fault = c.fault };
    shared.Fp.prepare();
    const start = try shared.now();
    const status = validate_argv(c.count, &c.args, sink);
    const end = try shared.now();
    try shared.checkControls(shared.Fp.read());
    if (end <= start) return error.ClockFailed;
    if (!std.mem.eql(u8, input[0..c.used], c.data[0..c.used]) or !std.mem.eql([*:0]const u8, args[0..c.count], c.args[0..c.count])) return error.Mutation;
    if (state.bad) return error.BadSink;
    if (valid) {
        if (status != 0 or state.calls != 0) return error.Rejected;
    } else if (c.fault == .zero or c.fault == .negative) {
        if (status != 2 or !state.failed or state.calls != 2) return error.BadFailure;
    } else if (status != 1 or state.n != C.diagnostic.len) return error.BadDiagnostic;
    return end - start;
}

// A caller owes neither vector padding nor an argv sentinel. Put NUL and
// the last pointer at page ends, and poison the string after a bad one.
fn guarded() !void {
    const page = 4096;
    const mem = try std.posix.mmap(null, 4 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    for ([_]usize{ 1, 3 }) |i| {
        if (std.c.mprotect(@ptrCast(@alignCast(&mem[i * page])), page, .{}) != 0) return error.Protection;
    }
    const args: [*][*:0]const u8 = @ptrCast(@alignCast(&mem[3 * page - 16]));
    args[0] = @ptrCast(&mem[page]);
    @memset(mem[0..page], 'x');
    mem[page - 1] = 0;
    for (0..65) |n| {
        args[1] = @ptrCast(&mem[page - 1 - n]);
        state = .{};
        if (validate_argv(2, args, sink) != 0 or state.calls != 0) return error.GuardedAscii;
    }
    mem[page - 2] = 0xf1;
    const more = [_][*:0]const u8{ args[0], args[1], args[0] };
    state = .{};
    if (validate_argv(3, &more, sink) != 1 or state.bad or state.n != C.diagnostic.len) return error.GuardedCut;
}

fn run(seed: u32) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    state = .{};
    for (0..2) |n| if (validate_argv(n, null, sink) != 0 or state.calls != 0) return error.Empty;
    var c: C.Case = undefined;
    // Every lead, crossed with endpoints around all continuation restrictions.
    for (1..256) |lead| {
        for ([_]u8{ 1, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xff }) |second| {
            c = .{};
            c.args[0] = "";
            const s = [_]u8{ @intCast(lead), second, 0x80, 0x80 };
            c.arg(s[0..if (lead < 0xe0) @as(usize, 2) else if (lead < 0xf0) @as(usize, 3) else 4]);
            _ = try sample(&c, c.valid());
        }
    }
    for (0..128) |i| {
        C.make(&c, 39 + i % 2, seed +% @as(u32, @intCast(i + 1)));
        _ = try sample(&c, c.valid());
    }
    try guarded();
    var buf: [32768]u8 = undefined;
    var used: usize = 0;
    for (0..C.modes) |i| {
        C.make(&c, i, seed);
        const valid = c.valid();
        _ = try sample(&c, valid);
        for (0..shared.samples) |_| {
            const ns = try sample(&c, valid);
            used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ i, ns })).len;
        }
    }
    try shared.writeAll(1, buf[0..used]);
}
comptime {
    if (!@import("builtin").is_test) @export(&mainC, .{ .name = "main" });
}
fn mainC(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2) return 1;
    run(shared.parseSeed(argv[1]) catch return 1) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}

test "startup RFC 3629 classes, anchors and holdouts" {
    var c: C.Case = undefined;
    for (0..C.modes) |i| {
        C.make(&c, i, 4294967295);
        try std.testing.expect(c.valid() == (i < 15 or i == 39 or (i >= 43 and i < 54)));
        if (i == 9) try std.testing.expect(c.used == 32769);
        if (i == 10) try std.testing.expect(c.count == 1);
        if (i == 53 or i == 63) try std.testing.expect(c.count == 257);
    }
    try std.testing.expect(C.diagnostic.len == 56);
}
