//! Independent forward oracle. Verify all bytes and the returned pointer.
const std = @import("std");
const shared = @import("ring_common");
pub const debug = @import("jit_unwind").debug;
const calls = 256;
const modes = 52;
const Input = struct { x: i64, width: u8 };
const Batch = [calls]Input;
extern fn decimal(x: i64, end: [*]u8, width: u8) [*]u8;
comptime {
    if (!@import("builtin").is_test) @export(&runMain, .{ .name = "main" });
}

fn anchor(j: usize) i64 {
    return @intCast(@divTrunc(@as(i128, j) * 0xffffffffffffffff, 9) - 0x8000000000000000);
}
fn inputs(mode: usize, seed: u32) Batch {
    var rng: shared.Rng = .{ .state = (@as(u64, seed) << 32) | mode };
    var batch: Batch = undefined;
    for (&batch) |*v| {
        const group = if (mode < 10) 0 else if (mode < 22) (mode - 10) / 4 else if (mode < 42) 1 + (mode - 22) / 10 else 3;
        v.width = switch (group) {
            0 => 0,
            1 => 8,
            2 => @intCast(rng.uniform(0, 255)),
            else => @intCast((mode - 42) * 255 / 9),
        };
        if (mode < 10 or (mode >= 22 and mode < 42)) {
            v.x = anchor(if (mode < 10) mode else (mode - 22) % 10);
        } else v.x = switch (if (mode >= 42) @as(usize, 1) else (mode - 10) % 4) {
            0 => 0,
            1 => @bitCast((@as(u64, rng.uniform(0, 0xffffffff)) << 32) | rng.uniform(0, 0xffffffff)),
            2 => blk: {
                var power: i64 = 1;
                for (0..rng.uniform(0, 18)) |_| power *= 10;
                const mag = power + @as(i64, rng.uniform(0, 2)) - 1;
                break :blk if (rng.uniform(0, 1) == 1) mag else -mag;
            },
            else => @as(i64, rng.uniform(0, 19998)) - 9999,
        };
    }
    return batch;
}
const Slot = struct {
    bytes: [320]u8,
    ptr: [*]u8,
    fn end(self: *Slot, i: usize) [*]u8 {
        return self.bytes[272 + i % 32 ..].ptr;
    }
    fn check(self: *Slot, i: usize, v: Input) !void {
        var buf: [20]u8 = undefined;
        const digits = try std.mem.print(&buf, "{d}", .{v.x});
        const n = @max(v.width, digits.len);
        const p = self.end(i) - n;
        if (self.ptr != p or !std.mem.allEqual(u8, p[0 .. n - digits.len], ' ') or !std.mem.eql(u8, (self.end(i) - digits.len)[0..digits.len], digits)) return error.WrongResult;
        if (!std.mem.allEqual(u8, self.bytes[0 .. 272 + i % 32 - n], 0xa5) or !std.mem.allEqual(u8, self.bytes[272 + i % 32 ..], 0xa5)) return error.OutOfBounds;
    }
};
fn sample(batch: *const Batch) !u64 {
    var slots: [calls]Slot = undefined;
    for (&slots) |*s| @memset(&s.bytes, 0xa5);
    shared.Fp.prepare();
    const start = try shared.now();
    for (batch, &slots, 0..) |v, *s, i| s.ptr = decimal(v.x, s.end(i), v.width);
    const stop = try shared.now();
    if (!shared.Fp.read().valid()) return error.BadFpControls;
    for (batch, &slots, 0..) |v, *s, i| try s.check(i, v);
    if (stop <= start) return error.ClockFailed;
    return stop - start;
}
fn run(seed: u32) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    var pre = inputs(11, seed);
    for (&pre, 0..) |*v, i| v.width = @intCast(i);
    _ = try sample(&pre);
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
test "signed endpoints, crossings and width sweep" {
    for (0..modes) |mode| {
        const batch = inputs(mode, 1);
        for (batch) |v| {
            if (mode == 0) try std.testing.expectEqual(-9223372036854775808, v.x);
            if (mode == 9) try std.testing.expectEqual(9223372036854775807, v.x);
            if (mode >= 22 and mode < 32) try std.testing.expectEqual(@as(u8, 8), v.width);
            if (mode >= 42) try std.testing.expectEqual((mode - 42) * 255 / 9, v.width);
        }
    }
}
