//! Finite bounds for the register-only arithmetic packet, not a CPU cost model.
const expect = @import("std").testing.expect;

// All ordered binary threshold trees, unit cost per conditional jump.
const Shape = struct { height: u8, sum: u8 };
fn enumerate(n: u8, out: *[429]Shape) usize {
    if (n == 1) {
        out[0] = .{ .height = 0, .sum = 0 };
        return 1;
    }
    var count: usize = 0;
    var left: [429]Shape = undefined;
    var right: [429]Shape = undefined;
    for (1..n) |i| {
        const split: u8 = @intCast(i);
        const a = enumerate(split, &left);
        const b = enumerate(n - split, &right);
        for (left[0..a]) |l| for (right[0..b]) |r| {
            out[count] = .{ .height = 1 + @max(l.height, r.height), .sum = n + l.sum + r.sum };
            count += 1;
        };
    }
    return count;
}

test "unique minimum height and total depth over all eight-op threshold trees" {
    var trees: [429]Shape = undefined;
    const count = enumerate(8, &trees);
    try expect(count == trees.len);
    var winners: usize = 0;
    for (trees) |t| {
        try expect(t.height >= 3 and t.sum >= 24);
        if (t.height == 3 or t.sum == 24) {
            try expect(t.height == 3 and t.sum == 24);
            winners += 1;
        }
    }
    try expect(winners == 1);
    for (0..8) |op| {
        const top: usize = if (op >= 4) 4 else 0;
        const base = top + @as(usize, if (op >= top + 2) 2 else 0);
        try expect(base + @as(usize, @intFromBool(op != base)) == op);
    }
}

fn checkPower(x: i64, y: i64) !void {
    const d = @abs(y);
    const k: u6 = @intCast(@ctz(d));
    const r: i64 = @bitCast(@as(u64, @bitCast(x)) & (d - 1));
    const q = x >> k;
    const quotient = if (y > 0) q else -%q -% @as(i64, @intFromBool(r != 0));
    const remainder = if (y < 0 and r != 0) r +% y else r;
    const exact: i128 = @divFloor(@as(i128, x), y);
    try expect(quotient == @as(i64, @truncate(exact)));
    try expect(remainder == x - exact * y);
}

test "signed powers through minus 2^63: independently widened floor and remainder" {
    const min = -(@as(i64, 1) << 62) * 2;
    for (0..64) |shift| {
        const d = @as(i128, 1) << @intCast(shift);
        for ([_]i128{ d, -d }) |y| {
            if (y > ~min) continue;
            for ([_]i128{ min, ~min, -d, 0, d }) |anchor| {
                for (0..257) |offset| {
                    const x = anchor + @as(i128, offset) - 128;
                    if (x >= min and x <= ~min) try checkPower(@intCast(x), @intCast(y));
                }
            }
        }
    }
}

test "tag classifier and dual integer trap guard" {
    for (0..3) |x| for (0..3) |y| {
        try expect((x & y == 1) == (x == 1 and y == 1));
        try expect((x & y == 2) == (x == 2 and y == 2));
        try expect((x | y == 3) == (x != 0 and y != 0 and x != y));
    };
    for (0..65536) |v| {
        const y: u16 = @intCast(v);
        try expect((y +% 1 <= 1) == (y == 0 or y == 65535));
    }
}
// Check the actual large-gap schedule without enumerating mantissa data.
// Width b uniquely fixes s. Removing trailing zeroes from the divisor
// leaves n <= 2045, and normalized_gap = n + (53 - b).
test "every reachable large-gap schedule fits the register and division bounds" {
    var smallest: u32 = 32;
    var largest: u32 = 0;
    for (2..54) |width| for (0..2046) |gap| {
        const b: u32 = @intCast(width);
        const n: u32 = @intCast(gap);
        if (n + 53 - b <= 372) continue;
        const s = 61 - b;
        const target = n - 10 + s;
        var j: u5 = @intCast(26 - @clz(target));
        if (target >> j >= 61) j += 1;
        smallest = @min(smallest, j);
        largest = @max(largest, j);
        const initial: i32 = @as(i32, @intCast(target >> j)) - @as(i32, @intCast(s));
        try expect(initial >= -64 and initial < b);
        // a < 2m; m < 2^b. Even the largest shift preserves a^2 * 2^shift < m * 2^64.
        try expect(b + 2 + s + 1 <= 64);
        var k = initial;
        while (j > 0) {
            j -= 1;
            k = 2 * k + @as(i32, @intCast(s + ((target >> j) & 1)));
        }
        try expect(k + 10 == n);
    };
    try expect(smallest == 3 and largest == 6);
}
