//! NUL-terminated argv. A float candidate is never confused with nil.
pub const Result = extern struct { bits: i64 = 0, kind: u64 = 0 };
fn space(c: u8) bool {
    return c == 32 or (c -% 9 <= 4);
}
pub export fn number(s: [*:0]const u8) linksection(".entry") Result {
    const r = integer(s);
    return if (r.kind == 2) floating(s) else r;
}
fn integer(s: [*:0]const u8) Result {
    var i: usize = 0;
    while (space(s[i])) i += 1;
    const neg = s[i] == '-';
    i += @intFromBool(neg or s[i] == '+');
    const hex = s[i] == '0' and s[i + 1] | 32 == 'x';
    if (hex) i += 2;
    const start = i;
    var x: u64 = 0;
    if (hex) {
        while (true) : (i += 1) {
            const d = s[i] -% '0';
            const a = (s[i] | 32) -% 'a';
            if (d > 9 and a > 5) break;
            x = (x << 4) | (if (d <= 9) d else a + 10);
        }
    } else {
        while (s[i] -% '0' <= 9) : (i += 1) {
            if (x >= 922337203685477581) return .{ .kind = 2 };
            x = x * 10 + (s[i] - '0');
        }
        if (x > 9223372036854775807 + @as(u64, @intFromBool(neg))) return .{ .kind = 2 };
    }
    if (s[i] == '.' or (s[i] | 32) == (if (hex) @as(u8, 'p') else 'e')) return .{ .kind = 2 };
    if (start == i) return .{};
    while (space(s[i])) i += 1;
    if (s[i] != 0) return .{};
    return .{ .bits = @bitCast(if (neg) 0 -% x else x), .kind = 1 };
}
fn digit(c: u8, hex: bool) ?u8 {
    if (c -% '0' <= 9) return c - '0';
    if (hex and (c | 32) -% 'a' <= 5) return (c | 32) - 'a' + 10;
    return null;
}
fn result(bits: u64, negative: bool) Result {
    return .{ .kind = 2, .bits = @bitCast(bits | (@as(u64, @intFromBool(negative)) << 63)) };
}
const ten = blk: {
    var t: [23]f64 = undefined;
    t[0] = 1;
    for (1..23) |j| t[j] = t[j - 1] * 10;
    break :blk t;
};
fn floating(s: [*:0]const u8) Result {
    var i: usize = 0;
    while (space(s[i])) i += 1;
    const neg = s[i] == '-';
    i += @intFromBool(neg or s[i] == '+');
    const hex = s[i] == '0' and (s[i + 1] | 32) == 'x';
    if (hex) i += 2;
    const radix: u32 = if (hex) 16 else 10;
    const unit: i32 = if (hex) 4 else 1;
    var digits: usize = 0;
    var any = false;
    var point = false;
    var sticky = false;
    var scale: i32 = 0;
    var small: u64 = 0;
    var big: Big = undefined;
    while (true) : (i += 1) {
        if (s[i] == '.' and !point) {
            point = true;
            continue;
        }
        const d = digit(s[i], hex) orelse break;
        any = true;
        if (point) scale -= unit;
        if (d == 0 and digits == 0) continue;
        if (digits >= (if (hex) @as(usize, 270) else 800)) {
            sticky = sticky or d != 0;
            scale += unit;
            continue;
        }
        if (digits < 15) small = small * radix + d else {
            if (digits == 15) big.set(small);
            big.mulAdd(radix, d);
        }
        digits += 1;
    }
    if (!any) return .{};
    if ((s[i] | 32) == (if (hex) @as(u8, 'p') else 'e')) {
        i += 1;
        const minus = s[i] == '-';
        i += @intFromBool(minus or s[i] == '+');
        const start = i;
        var e: i32 = 0;
        while (s[i] -% '0' <= 9) : (i += 1) if (e < 1000000) {
            e = e * 10 + (s[i] - '0');
        };
        if (i == start) return .{};
        scale += if (minus) -e else e;
    }
    while (space(s[i])) i += 1;
    if (s[i] != 0) return .{};
    if (digits == 0) return result(0, neg);
    if (digits <= 15) {
        if (!hex and @abs(scale) <= 22) {
            const f: f64 = @floatFromInt(small);
            return result(@bitCast(if (scale < 0) f / ten[@abs(scale)] else f * ten[@abs(scale)]), neg);
        }
        big.set(small);
    }
    var den: Big = undefined;
    den.set(1);
    if (!hex) {
        const order = scale + @as(i32, @intCast(digits));
        if (order > 309) return result(0x7ff0000000000000, neg);
        if (order < -323) return result(0, neg);
        const side = if (scale < 0) &den else &big;
        var fives = @abs(scale);
        while (fives >= 13) : (fives -= 13) side.mulAdd(1220703125, 0);
        while (fives > 0) : (fives -= 1) side.mulAdd(5, 0);
    }
    return result(rounded(&big, &den, scale, sticky), neg);
}

// Every binary64 rounding boundary is a dyadic with at most 768 significant
// decimal digits. Beyond 800 digits only equality with a midpoint matters.
// Decimal order in [-324,308] bounds both scaled operands below 2700 bits.
const Big = struct {
    limbs: [88]u32,
    n: usize,
    fn set(self: *Big, v: u64) void {
        self.limbs[0] = @truncate(v);
        self.limbs[1] = @truncate(v >> 32);
        self.n = if (v >> 32 != 0) 2 else 1;
    }
    fn mulAdd(self: *Big, m: u32, d: u32) void {
        var carry: u64 = d;
        for (self.limbs[0..self.n]) |*x| {
            carry += @as(u64, x.*) * m;
            x.* = @truncate(carry);
            carry >>= 32;
        }
        if (carry != 0) {
            self.limbs[self.n] = @intCast(carry);
            self.n += 1;
        }
    }
    fn bits(self: *const Big) i32 {
        return @as(i32, @intCast(self.n * 32)) - @clz(self.limbs[self.n - 1]);
    }
    fn shift(self: *Big, n: u32) void {
        var k = n;
        while (k > 0) {
            const amount: u5 = @intCast(@min(k, 31));
            self.mulAdd(@as(u32, 1) << amount, 0);
            k -= amount;
        }
    }
    fn cmp(self: *const Big, b: *const Big) i32 {
        if (self.n != b.n) return if (self.n > b.n) 1 else -1;
        var j = self.n;
        while (j != 0) {
            j -= 1;
            if (self.limbs[j] != b.limbs[j]) return if (self.limbs[j] > b.limbs[j]) 1 else -1;
        }
        return 0;
    }
    fn sub(self: *Big, b: *const Big) void {
        var borrow: u64 = 0;
        for (self.limbs[0..self.n], 0..) |*x, j| {
            const t = @as(u64, x.*) -% borrow -% (if (j < b.n) b.limbs[j] else 0);
            x.* = @truncate(t);
            borrow = t >> 63;
        }
        while (self.n > 1 and self.limbs[self.n - 1] == 0) self.n -= 1;
    }
};
fn rounded(num: *Big, den: *Big, scale: i32, sticky: bool) u64 {
    const diff = num.bits() - den.bits();
    if (diff < 0) num.shift(@abs(diff)) else den.shift(@abs(diff));
    var e = scale + diff;
    if (num.cmp(den) < 0) {
        num.mulAdd(2, 0);
        e -= 1;
    }
    if (e > 1023) return 0x7ff0000000000000;
    if (e < -1075) return 0;
    var q: u64 = 0;
    const count: usize = @intCast(@min(53, e + 1075));
    for (0..count) |_| {
        q <<= 1;
        if (num.cmp(den) >= 0) {
            num.sub(den);
            q += 1;
        }
        num.mulAdd(2, 0);
    }
    const c = num.cmp(den);
    if (c > 0 or (c == 0 and (sticky or q & 1 != 0))) q += 1;
    return q + (@as(u64, @intCast(@max(0, e + 1022))) << 52);
}
