//! Generate runtime arguments and operation-only programs from the same seed.
const std = @import("std");
const shared = @import("ring_common");
pub const Op = enum(u8) { add, sub, mul, neg, div, idiv, mod, floor };
pub const Step = struct { op: Op, x: u8, y: u8 }; // 0 = previous, 1..3 = argument
pub const Case = struct {
    args: [3][]const u8 = .{ "17", "3", "-7" },
    storage: [3][48]u8 = undefined,
    steps: [256]Step = undefined,
    count: usize = 0,
    fn add(c: *Case, op: Op, x: u8, y: u8) void {
        c.steps[c.count] = .{ .op = op, .x = x, .y = y };
        c.count += 1;
    }
    fn repeat(c: *Case, op: Op, n: usize, chain: bool) void {
        for (0..n) |i| c.add(op, if (chain and i != 0) 0 else 1, if (i % 2 == 0) 2 else 3);
    }
};
pub const modes = 82;
const min = "-9223372036854775808";
const maximum = "9223372036854775807";
const fma = [3][]const u8{ "0x1.0000002p0", "0x1.ffffffcp-1", "-1.0" };
const Sweep = struct { op: Op, args: [3][]const u8, chain: bool = false };
const dense = [_]Sweep{
    .{ .op = .add, .args = .{ maximum, "1", "-9" }, .chain = true },
    .{ .op = .sub, .args = .{ min, "1", "-9" }, .chain = true },
    .{ .op = .mul, .args = .{ maximum, "3037000501", "-19" }, .chain = true },
    .{ .op = .neg, .args = .{ min, "0", "0" }, .chain = true },
    .{ .op = .idiv, .args = .{ min, "-1", "-3" } },
    .{ .op = .mod, .args = .{ min, "-1", "3" } },
    .{ .op = .idiv, .args = .{ "-79231", "4096", "-8" } },
    .{ .op = .mod, .args = .{ "905234", min, "-4096" } },
    .{ .op = .add, .args = .{ "3.5", "1.25", "-2.75" }, .chain = true },
    .{ .op = .sub, .args = .{ "-5.0", "0.01", "-2.5" }, .chain = true },
    .{ .op = .mul, .args = .{ "-0.75", "1.125", "-0.875" }, .chain = true },
    .{ .op = .neg, .args = .{ "-0.0", "1", "1" }, .chain = true },
    .{ .op = .div, .args = .{ "-23.5", "1.1", "-0.9" }, .chain = true },
    .{ .op = .idiv, .args = .{ "-13.5", "2.0", "-3.0" } },
    .{ .op = .mod, .args = .{ "13.125", "3.25", "-4.125" } },
    .{ .op = .mod, .args = .{ "-13.125", "3.25", "-4.125" } },
    .{ .op = .mod, .args = .{ "1e300", "7", "-7" } },
    .{ .op = .mod, .args = .{ "-5e-322", "1.5e-323", "-5e-324" } },
    .{ .op = .mod, .args = .{ "5", "1e999", "-1e999" } },
    .{ .op = .mod, .args = .{ "-0.0", "0.0", "-3.5" } },
    .{ .op = .floor, .args = .{ "-0.0", "-5e-324", "3.875" } },
    .{ .op = .floor, .args = .{ "-0x1p63", "0x1p63", "-0x1.0000000000001p63" } },
    .{ .op = .floor, .args = .{ "1e999", "-1e999", maximum } },
    .{ .op = .div, .args = .{ "1", "0", "-0.0" } },
    .{ .op = .idiv, .args = .{ "1.0", "0", "-0.0" } },
};
pub fn make(c: *Case, mode: usize, seed: u32) void {
    c.* = .{};
    var rng = shared.Rng{ .state = (@as(u64, seed) << 32) | mode };
    if (mode < 10) {
        c.args = .{ maximum, "-13", "5" };
        c.repeat(.mul, 1 + mode * 255 / 9, true);
        return;
    }
    if (mode < 18) {
        c.args = .{ "-23", "7", "1" };
        c.add(@fromBackingInt(@intCast(mode - 10)), 1, 2);
        return;
    }
    if (mode < 43) {
        const row = dense[mode - 18];
        c.args = row.args;
        if (row.op == .floor) {
            for (0..256) |i| c.add(.floor, @intCast(1 + i % 3), 1);
        } else c.repeat(row.op, 256, row.chain);
        return;
    }
    switch (mode) {
        43 => {
            c.args = fma;
            for (0..128) |_| {
                c.add(.mul, 1, 2);
                c.add(.add, 0, 3);
            }
        },
        44 => {
            c.args = .{ "0.0", "0.0", "1" };
            for (0..128) |_| {
                c.add(.div, 1, 2);
                c.add(.floor, 0, 3);
            }
        },
        45...48 => {
            c.args = if (mode == 47) .{ "1", "1", "nil" } else .{ "1", "0", "nil" };
            c.add(.add, 1, 1);
            c.add(switch (mode) {
                45 => .idiv,
                46 => .mod,
                47 => .add,
                else => .floor,
            }, if (mode < 47) 1 else 3, 2);
        },
        49 => {
            c.args = .{ "9007199254740993", "-3.75", "7" };
            for (0..256) |i| {
                const op: Op = @fromBackingInt(@intCast(rng.uniform(0, 7)));
                c.add(op, if (i % 4 == 0) 1 else 0, if (i % 2 == 0) 2 else 3);
            }
        },
        50, 51 => {
            // Cross promotion direction and avoid a zero divisor even when
            // the preceding result becomes zero. Every fourth step resets.
            c.args = if (mode == 50) .{ "-0x1.fffffffffffffp62", "13", "-0.125" } else .{ "-9007199254740993", "1.03125", "-19" };
            for (0..256) |i| {
                const op: Op = @fromBackingInt(@intCast(rng.uniform(0, 7)));
                c.add(op, if (i % 4 == 0) 1 else 0, if (rng.uniform(0, 1) == 0) 2 else 3);
            }
        },
        52...61 => {
            const gap = (mode - 52) * 2097 / 9;
            c.args[0] = if (gap == 0) "0x1p-1074" else std.mem.print(&c.storage[0], "0x1.fffffffffffffp{d}", .{@as(i32, @intCast(gap)) - 1074}) catch unreachable;
            c.args[1] = "5e-324";
            c.args[2] = "-5e-324";
            c.repeat(.mod, 256, false);
        },
        62...71 => {
            const shift: u6 = @intCast((mode - 62) * 62 / 9);
            const y = @as(i64, 1) << shift;
            c.args[0] = maximum;
            c.args[1] = std.mem.print(&c.storage[1], "{d}", .{y}) catch unreachable;
            c.args[2] = std.mem.print(&c.storage[2], "{d}", .{-y}) catch unreachable;
            for (0..256) |i| c.add(if (i % 4 < 2) .idiv else .mod, 1, if (i % 2 == 0) 2 else 3);
        },
        72...81 => {
            const e = @as(i32, @intCast((mode - 72) * 2097 / 9)) - 1074;
            c.args[0] = std.mem.print(&c.storage[0], "0x1p{d}", .{e}) catch unreachable;
            c.args[1] = std.mem.print(&c.storage[1], "-0x1p{d}", .{e}) catch unreachable;
            for (0..256) |i| c.add(.floor, if (i % 2 == 0) 1 else 2, 1);
        },
        else => unreachable,
    }
}
