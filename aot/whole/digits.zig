//! Exact decimal expansion with independent decimal midpoint boundaries.
//! This file is concatenated with one leaf entry for isolated measurement.
const Digits = struct {
    bytes: [800]u8 = undefined,
    n: usize = 0,
    exponent: i32 = 0,
    fn make(self: *Digits, m: u64, e: i32) void {
        var limbs: [88]u32 = undefined;
        const base = 1000000000;
        limbs[0] = @intCast(m % base);
        limbs[1] = @intCast(m / base);
        var n: usize = if (limbs[1] != 0) 2 else 1;
        var k = @abs(e);
        while (k != 0) {
            const chunk = @min(k, if (e < 0) @as(u32, 13) else 30);
            const factor = if (e < 0) fives[chunk] else @as(u32, 1) << @intCast(chunk);
            var carry: u64 = 0;
            for (limbs[0..n]) |*x| {
                carry += @as(u64, x.*) * factor;
                x.* = @intCast(carry % base);
                carry /= base;
            }
            while (carry != 0) {
                limbs[n] = @intCast(carry % base);
                n += 1;
                carry /= base;
            }
            k -= chunk;
        }
        var i: usize = 0;
        while (n > 0) {
            n -= 1;
            var v = limbs[n];
            var j: usize = 9;
            while (j > 0) {
                j -= 1;
                self.bytes[i + j] = '0' + @as(u8, @intCast(v % 10));
                v /= 10;
            }
            i += 9;
        }
        var start: usize = 0;
        while (self.bytes[start] == '0') start += 1;
        self.n = i - start;
        self.exponent = @as(i32, @intCast(self.n)) - 1 + @min(0, e);
        if (start != 0) {
            for (0..self.n) |j| self.bytes[j] = self.bytes[j + start];
        }
        while (self.bytes[self.n - 1] == '0') self.n -= 1;
    }
    fn rounded(self: *const Digits, p: usize, up: bool) Small {
        var x = Small{ .n = @min(p, self.n), .e = self.exponent };
        for (0..x.n) |i| x.d[i] = @as(*const volatile u8, &self.bytes[i]).*;
        if (up and p < self.n) {
            while (x.n != 0 and x.d[x.n - 1] == '9') x.n -= 1;
            if (x.n == 0) {
                x.n = 1;
                x.d[0] = '1';
                x.e += 1;
            } else x.d[x.n - 1] += 1;
        }
        while (x.n > 1 and x.d[x.n - 1] == '0') x.n -= 1;
        return x;
    }
    fn roundUp(self: *const Digits, p: usize) bool {
        if (p >= self.n) return false;
        return self.bytes[p] > '5' or (self.bytes[p] == '5' and (p + 1 < self.n or self.bytes[p - 1] & 1 != 0));
    }
};
const fives = blk: {
    var t: [14]u32 = undefined;
    t[0] = 1;
    for (1..14) |i| t[i] = t[i - 1] * 5;
    break :blk t;
};
const Small = struct {
    d: [17]u8 = undefined,
    n: usize,
    e: i32,
    fn cmp(x: Small, b: *const Digits) i32 {
        if (x.e != b.exponent) return x.e - b.exponent;
        for (0..@min(x.n, b.n)) |i| if (x.d[i] != b.bytes[i]) return @as(i32, x.d[i]) - b.bytes[i];
        return @as(i32, @intCast(x.n)) - @as(i32, @intCast(b.n));
    }
    fn render(x: Small, out: [*]u8, scientific: bool, pad: bool) u32 {
        var pos: u32 = 0;
        const point = if (scientific) 1 else x.e + 1;
        if (point <= 0) {
            out[0] = '0';
            out[1] = '.';
            pos = 2;
            for (0..@abs(point)) |_| {
                @as(*volatile u8, &out[pos]).* = '0';
                pos += 1;
            }
        }
        for (0..x.n) |i| {
            if (i > 0 and i == point) {
                out[pos] = '.';
                pos += 1;
            }
            out[pos] = x.d[i];
            pos += 1;
        }
        while (pos < point) {
            @as(*volatile u8, &out[pos]).* = '0';
            pos += 1;
        }
        if (scientific) {
            out[pos] = 'e';
            out[pos + 1] = if (x.e < 0) '-' else '+';
            pos += 2;
            const mag = @abs(x.e);
            if (mag >= 100) {
                out[pos] = '0' + @as(u8, @intCast(mag / 100));
                pos += 1;
            }
            if (mag >= 10 or pad) {
                out[pos] = '0' + @as(u8, @intCast(mag / 10 % 10));
                pos += 1;
            }
            out[pos] = '0' + @as(u8, @intCast(mag % 10));
            pos += 1;
        }
        return pos;
    }
};
pub fn convert(comptime shortest_mode: bool, bits: u64, p: u8, out: [*]u8) u32 {
    const raw = bits & 0x7fffffffffffffff;
    const field = raw >> 52;
    const fraction = raw & 0xfffffffffffff;
    const neg = bits >> 63 != 0 and (shortest_mode or raw <= 0x7ff0000000000000);
    if (neg) out[0] = '-';
    const sign: u32 = @intFromBool(neg);
    const dst = out + sign;
    if (raw == 0) {
        dst[0] = '0';
        return sign + 1;
    }
    if (field == 2047) {
        @memcpy(dst[0..3], if (fraction == 0) "inf" else "nan");
        return sign + 3;
    }
    const m = fraction | if (field == 0) @as(u64, 0) else 1 << 52;
    const e = @as(i32, @intCast(@max(field, 1))) - 1075;
    var exact: Digits = undefined;
    exact.make(m, e);
    if (!shortest_mode) {
        const x = exact.rounded(p, exact.roundUp(p));
        return sign + x.render(dst, x.e < -4 or x.e >= p, true);
    }
    var lower: Digits = undefined;
    var upper: Digits = undefined;
    lower.make(m * 4 - (if (field > 1 and fraction == 0) @as(u64, 1) else 2), e - 2);
    upper.make(m * 4 + 2, e - 2);
    const mag: f64 = @bitCast(raw);
    const scientific = mag < 1e-7 or mag >= 1e21;
    const inc = m & 1 == 0;
    for (1..18) |k| {
        const up = exact.roundUp(k);
        inline for (.{ false, true }) |other| {
            const x = exact.rounded(k, up != other);
            const lo = x.cmp(&lower);
            const hi = x.cmp(&upper);
            if ((lo > 0 or (lo == 0 and inc)) and (hi < 0 or (hi == 0 and inc))) return sign + x.render(dst, scientific, false);
        }
    }
    unreachable;
}
