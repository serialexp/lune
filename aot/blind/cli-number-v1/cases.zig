const std = @import("std");
const shared = @import("ring_common");
pub const modes = 56;
pub const max = 256;
pub const Case = struct {
    data: [262144]u8 = undefined,
    offsets: [max + 1]usize = @splat(0),
    bases: [max]u8 = @splat(0),
    count: usize = 0,

    pub fn text(c: *const Case, i: usize) [:0]const u8 {
        return c.data[c.offsets[i] .. c.offsets[i + 1] - 1 :0];
    }
    fn add(c: *Case, s: []const u8, base: u8) void {
        const start = c.offsets[c.count];
        @memcpy(c.data[start..][0..s.len], s);
        c.data[start + s.len] = 0;
        c.bases[c.count] = base;
        c.count += 1;
        c.offsets[c.count] = start + s.len + 1;
    }
};
const integers = [_][]const u8{ "0", "-0", "+42", "-9223372036854775808", "9223372036854775807", "0000000000000000000000000007" };
const overflow = [_][]const u8{ "9223372036854775808", "-9223372036854775809", "18446744073709551615", "99999999999999999999999999999999" };
const hex = [_][]const u8{ "0x0", "-0x8000000000000000", "+0XFFFFFFFFFFFFFFFF", "0x10000000000000001", "0xdeadBEEF" };
const floats = [_][]const u8{ "0x.8", "-0x0.p0", "0x1p-1075", "0x1.fffffffffffffp1023", "0x1.00000000000008001p0", "0x1.0000000000000801p0", "0x1.fffffffffffff8p1023", "-0X1.Ap+3" };
const scientific = [_][]const u8{ "1.7976931348623157e308", "1.7976931348623159e308", "-2.4E+48", "-1e-400", "1e22", ".125", "1.", "-0.0" };
const tiny = [_][]const u8{ "5e-324", "-2e-324", "0x3p-1075", "0x5p-1075", "0x1.fffffffffffffp-1023", "2.2250738585072014e-308", "0x1.00000000000000001p-1075" };
const ties = [_][]const u8{ "1.00000000000000011102230246251565404236316680908203125", "1.000000000000000111022302462515654042363166809082031251", "0x1.00000000000008p0", "0x1.00000000000018p0", "9007199254740993.0", "9007199254740995.0" };
const invalid = [_][]const u8{ "", " ", "0x", "1e+", "-", "1 2", "nan", "INF", "0b101", "0o12", "1_2", "0x.p0", "0x1p-", "--1", "9x", "π" };
const spaces = [_][]const u8{ "\t\n\x0b\x0c\r -42 \r", "\n+0x1.8p2\t", "  9.5  ", "\x0b0Xab\x0c" };
const families = [_][]const []const u8{ &integers, &overflow, &hex, &floats, &scientific, &tiny, &ties, &invalid, &spaces };

pub fn make(c: *Case, mode: usize, seed: u32) void {
    c.* = .{};
    var rng = shared.Rng{ .state = (@as(u64, seed) << 32) | mode };
    var buf: [131071]u8 = undefined;
    if (mode < 10) {
        const n = mode * buf.len / 9;
        @memset(buf[0..n], '0');
        if (n > 0) buf[n - 1] = '7';
        c.add(buf[0..n], 0);
        return;
    }
    const count = if (mode < 14) mode - 9 else if (mode >= 26 and mode < 36) 1 + (mode - 26) * 255 / 9 else max;
    for (0..count) |i| {
        switch (mode) {
            10 => c.add("-42", 0),
            11 => c.add(floats[4 + i], 0),
            12 => c.add("101", @intCast(2 + i * 17)),
            23 => {
                const base: u8 = @intCast(i % 35 + 2);
                const digit = "0123456789abcdefghijklmnopqrstuvwxyz"[base - 1];
                @memset(buf[0..96], digit);
                const a = [_][]const u8{ "1", " -101 ", "0x10", "z", "A", "1.0", buf[0..96], "-0001" };
                c.add(a[i / 35], base);
            },
            36...45 => {
                const n = 1 + (mode - 36) * 899 / 9;
                buf[0] = '0';
                buf[1] = '.';
                for (buf[2..][0..n]) |*d| d.* = @intCast('0' + rng.uniform(0, 9));
                c.add(buf[0 .. n + 2], 0);
            },
            46...55 => {
                const e: i32 = @as(i32, @intCast((mode - 46) * 2200 / 9)) - 1100;
                c.add(std.mem.print(&buf, "{s}{d}", .{ switch (i % 4) {
                    0 => "0x1.01p",
                    1 => "-0x1.8p",
                    2 => "1.5e",
                    else => "-9e",
                }, e }) catch unreachable, 0);
            },
            else => {
                const group = if (mode >= 14 and mode <= 22) mode - 14 else if (mode == 25 and i % 2 == 0) 7 else rng.uniform(0, families.len - 1);
                const a = families[group];
                const base: u8 = if (mode == 24 and i % 3 == 0) @intCast(rng.uniform(2, 36)) else 0;
                c.add(a[(i + seed % a.len) % a.len], base);
            },
        }
    }
}
