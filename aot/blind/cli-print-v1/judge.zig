const std = @import("std");
const shared = @import("ring_common");
const C = @import("cases.zig");
const io = @import("mahina").io;
pub const debug = @import("jit_unwind").debug;
const Sink = *const fn (c_int, [*]const u8, usize) callconv(.c) i64;
extern fn run_print([*]const C.Event, usize, usize, Sink) callconv(.c) c_int;
export const program = [2]usize{ 0, 0 };
const Trace = struct {
    data: [65536]u8 = undefined,
    n: usize = 0,
    err: ?usize = null,
    calls: usize = 0,
    fault: usize = 0,
    bad: bool = false,
    // A write may end midway through a line but must not cross its LF.
    line_end: [8]usize = @splat(0),
    lines: usize = 0,
    fn add(self: *Trace, bytes: []const u8) void {
        @memcpy(self.data[self.n..][0..bytes.len], bytes);
        self.n += bytes.len;
    }
};
var got: Trace = .{};
// The public ABI permits streams much larger than the process capture cap.
// Validate full-size spans in-place, not by allocating an output per write.
var large_events: [65536]C.Event = undefined;
var large_bytes: [1048576]u8 = undefined;
var remaining: usize = 0;
var large_line: bool = false;
var large_calls: usize = 0;
fn largeSink(fd: c_int, src: [*]const u8, n: usize) callconv(.c) i64 {
    if (fd != 1 or n == 0 or n > remaining) return -1;
    const end = if (large_line and n == remaining) n - 1 else n;
    if (!std.mem.allEqual(u8, src[0..end], if (large_line) 'z' else '\n')) return -1;
    if (end != n and src[end] != '\n') return -1;
    remaining -= n;
    large_calls += 1;
    return @intCast(n);
}
fn boundaries() !void {
    @memset(&large_events, .{ .kind = 6 });
    @memset(&large_bytes, 'z');
    for (0..2) |k| {
        large_line = k == 1;
        large_calls = 0;
        remaining = if (large_line) large_bytes.len + 1 else large_events.len;
        if (large_line) large_events[0] = .{ .kind = 2, .bits = large_bytes.len, .data = &large_bytes };
        const max = (remaining + 4095) / 4096 + 1;
        if (run_print(&large_events, if (large_line) 2 else large_events.len, 0, largeSink) != 0 or remaining != 0 or large_calls > max) return error.LargeStream;
    }
    if (run_print(&large_events, 0, 0, largeSink) != 0) return error.EmptyStream;
}

fn sink(fd: c_int, src: [*]const u8, len: usize) callconv(.c) i64 {
    got.calls += 1;
    if (len == 0 or (fd != 1 and fd != 2) or (fd == 1 and got.err != null) or got.calls > 65536) {
        got.bad = true;
        return -1;
    }
    if (got.fault >= 3) {
        if (got.calls > 1) got.bad = true;
        return if (got.fault == 3) 0 else -5;
    }
    if (got.fault != 0 and got.calls % 3 == 1) return -4;
    const n = if (got.fault != 0) @min(len, 7) else len;
    if (n > got.data.len - got.n) {
        got.bad = true;
        return -1;
    }
    if (fd == 2 and got.err == null) got.err = got.n;
    if (got.lines < got.line_end.len) {
        const end = got.line_end[got.lines];
        if (end != 0 and got.n + n > end) got.bad = true;
        if (got.n + n == end) got.lines += 1;
    }
    got.add(src[0..n]);
    return @intCast(n);
}
fn oracle(s: *const C.Stream) !Trace {
    var want: Trace = .{};
    var first = true;
    for (s.events[0..s.count]) |e| {
        if (e.kind == 6) {
            want.add("\n");
            if (s.line == 1) {
                want.line_end[want.lines] = want.n;
                want.lines += 1;
            }
            first = true;
            continue;
        }
        if (e.kind == 7) want.err = want.n else if (!first) want.add("\t");
        first = false;
        var buf: [32]u8 = undefined;
        want.add(switch (e.kind) {
            0 => try std.mem.print(&buf, "{d}", .{@as(i64, @bitCast(e.bits))}),
            1 => io.formatFloat(&buf, @bitCast(e.bits)),
            2, 7 => if (e.bits == 0) "" else e.data.?[0..e.bits],
            3 => "nil",
            4 => "false",
            5 => "true",
            else => unreachable,
        });
    }
    return want;
}
fn sample(s: *const C.Stream, w: *const Trace) !u64 {
    var copy = s.*;
    got = .{ .fault = s.fault, .line_end = w.line_end };
    shared.Fp.prepare();
    const a = try shared.now();
    const code = run_print(&copy.events, s.count, s.line, sink);
    const z = try shared.now();
    try shared.checkControls(shared.Fp.read());
    if (!std.mem.eql(u8, std.mem.asBytes(&copy.events)[0 .. 24 * s.count], std.mem.asBytes(&s.events)[0 .. 24 * s.count])) return error.InputModified;
    if (s.line == 1 and got.lines != w.lines) return error.LineNotFlushed;
    if (got.bad) return error.InvalidSink;
    if (s.fault >= 3) {
        if (code != 2 or got.calls != 1) return error.BadFailure;
    } else {
        if (code != @as(c_int, @intFromBool(w.err != null)) or got.err != w.err or !std.mem.eql(u8, got.data[0..got.n], w.data[0..w.n])) return error.WrongOutput;
        if (s.line == 0 and s.fault == 0 and got.calls > (w.n + 4095) / 4096 + 1) return error.Unbuffered;
    }
    if (z <= a) return error.ClockFailed;
    return z - a;
}
fn dump(mode: usize, s: *const C.Stream) !void {
    var buf: [128]u8 = undefined;
    for (s.events[0..s.count]) |e| try shared.writeAll(1, try std.mem.print(&buf, "{d} {d} {d}\n", .{ mode, e.kind, @as(i64, @bitCast(e.bits)) }));
}
fn run(seed: u32, export_cases: bool) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    var buf: [32768]u8 = undefined;
    var used: usize = 0;
    if (!export_cases) {
        var failures = C.make(34, seed);
        const w = try oracle(&failures);
        for (3..5) |fault| {
            failures.fault = fault;
            _ = try sample(&failures, &w);
        }
        try boundaries();
        // A diagnostic need not follow an LF. Empty spans may be null.
        failures = .{};
        failures.push(2, 0);
        failures.push(4, 0);
        failures.bytes(7, "partial");
        failures.fault = 1;
        _ = try sample(&failures, &try oracle(&failures));
        failures.events[2] = .{ .kind = 7 };
        failures.fault = 0;
        // An empty diagnostic returns 1 but must not issue an empty write.
        const empty = try oracle(&failures);
        got = .{};
        if (run_print(&failures.events, failures.count, 0, sink) != 1 or got.bad or got.err != null or !std.mem.eql(u8, got.data[0..got.n], empty.data[0..empty.n])) return error.BadDiagnostic;
        for (0..128) |i| {
            const inputs = C.make(72, seed +% @as(u32, @intCast(i + 1)));
            const expected = try oracle(&inputs);
            _ = try sample(&inputs, &expected);
        }
    }
    for (0..C.modes) |mode| {
        const s = C.make(mode, seed);
        if (export_cases) {
            try dump(mode, &s);
            continue;
        }
        const w = try oracle(&s);
        _ = try sample(&s, &w);
        for (0..shared.samples) |_| {
            const ns = try sample(&s, &w);
            used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ mode, ns })).len;
        }
    }
    try shared.writeAll(1, buf[0..used]);
}
comptime {
    if (!@import("builtin").is_test) @export(&mainC, .{ .name = "main" });
}
fn mainC(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2 and argc != 3) return 1;
    run(shared.parseSeed(argv[1]) catch return 1, argc == 3) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
test "all stream shapes and measured endpoints" {
    for (0..C.modes) |i| {
        const s = C.make(i, 4294967295);
        const w = try oracle(&s);
        try std.testing.expect(w.n > 0 and w.n <= 32769);
        if (i == 40) try std.testing.expect(w.err != null);
        if (i == 61) try std.testing.expect(w.n == 1);
    }
}
