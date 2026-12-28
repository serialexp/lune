const std = @import("std");
const shared = @import("ring_common");
pub const Event = extern struct { kind: u64, bits: u64 = 0, data: ?[*]const u8 = null };
pub const modes = 10 + 19 + 12 + 10 + 10 + 10 + 2;
pub const diagnostic = "mahina: runtime error: 'for' step is zero at program.lua:1\n";
pub const blob = @as([32768]u8, @splat(120));
pub const Stream = struct {
    events: [1024]Event = undefined,
    count: usize = 0,
    line: usize = 0,
    fault: usize = 0,
    pub fn push(self: *Stream, kind: u64, bits: u64) void {
        self.events[self.count] = .{ .kind = kind, .bits = bits };
        self.count += 1;
    }
    pub fn bytes(self: *Stream, kind: u64, text: []const u8) void {
        self.events[self.count] = .{ .kind = kind, .bits = text.len, .data = text.ptr };
        self.count += 1;
    }
};
const special = [_]u64{ 0, 1, 0x7ff0000000000000, 0x7ff8000000000000, 0x7ff0000000000001, 0x7fefffffffffffff, 0x0010000000000000, 0xfffffffffffff };
const powers = [_]f64{ 1e-300, 1e-99, 1e-8, 1e-7, 1e-4, 1e-3, 1, 10, 1e15, 1e17, 1e21, 1e100, 1e308 };
fn draw(rng: *shared.Rng) u64 {
    return (@as(u64, rng.uniform(0, 0xffffffff)) << 32) | rng.uniform(0, 0xffffffff);
}
pub fn make(mode: usize, seed: u32) Stream {
    var s: Stream = .{};
    var rng = shared.Rng{ .state = (@as(u64, seed) << 32) | mode };
    if (mode >= 51 and mode < 61) {
        const n = (mode - 51) * 32768 / 9;
        s.bytes(2, blob[0..n]);
        s.push(6, 0);
        return s;
    }
    if (mode == 71 or mode == 72) {
        for (0..256) |i| {
            s.push(if (mode == 71) rng.uniform(0, 1) else 1, draw(&rng));
            if (i % 4 == 3) s.push(6, 0);
        }
        return s;
    }
    if (mode >= 61) {
        const n = (mode - 61) * 63 / 9;
        for (0..n) |i| s.push(i % 2, draw(&rng));
        s.push(6, 0);
        return s;
    }
    if (mode >= 35 and mode <= 37) {
        s.bytes(2, blob[0 .. 4095 + mode - 36]);
        s.push(6, 0);
        return s;
    }
    if (mode == 38) s.line = 1;
    if (mode == 39 or mode == 40) s.fault = mode - 38;
    const arity: usize = if (mode == 34 or mode >= 38) 8 else 4;
    for (0..64) |i| {
        const u = draw(&rng);
        const sign = (i % 2) << 63;
        switch (mode) {
            0...9 => s.push(1, sign | ((mode * 2047 / 9) << 52) | (u & 0xfffffffffffff)),
            10...28 => {
                var lo: u64 = 1;
                for (0..mode - 10) |_| lo *= 10;
                const hi = if (mode == 28) @as(u64, 0x7fffffffffffffff) else lo * 10 - 1;
                const x = switch (i % 8) {
                    0, 1 => lo,
                    2, 3 => hi,
                    else => lo + u % (hi - lo + 1),
                };
                s.push(0, if (i % 2 == 0) x else 0 -% x);
            },
            29 => s.push(0, ([_]u64{ 0, 0x7fffffffffffffff, 0x8000000000000000, 1, 0xffffffffffffffff })[i % 5]),
            30 => s.push(1, sign | special[(i / 2) % special.len]),
            31 => s.push(1, sign | (@as(u64, @bitCast(powers[(i / 3) % powers.len])) + i % 3 - 1)),
            // At 2^50 the ulp is .25: decimals ending .2 and .3 both
            // round to .25, while .7 and .8 both round to .75.
            32 => s.push(1, sign | (1073 << 52) | (i / 2 * 2 + 1)),
            33 => s.push(1, sign | (u & 0xfffffffffffff)),
            34, 38...40 => switch (i % 8) {
                0 => s.bytes(2, ""),
                1 => s.bytes(2, "abc\x00\t\n"),
                2...4 => s.push(i % 8 + 1, 0),
                else => s.push(i % 2, u),
            },
            41...50 => s.push(1, sign | (((i * 2047 / 63) << 52)) | ((mode - 41) * 0xfffffffffffff / 9)),
            else => unreachable,
        }
        if (i % arity == arity - 1) s.push(6, 0);
    }
    if (mode == 40) s.bytes(7, diagnostic);
    return s;
}
