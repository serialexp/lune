const std = @import("std");
pub const debug = @import("jit_unwind").debug;

fn generate(t: u32) Row {
    const c = raw(t);
    const inv = C.inverse(t);
    return .{ .a = @intCast(c.a), .anchors = .{
        @intCast(@mod(@as(i64, @intCast(c.u[0])) * inv, C.prime)),
        @intCast(@mod(@as(i64, @intCast(c.u[6])) * inv, C.prime)),
    } };
}
var rows: [4096]Row = undefined;

// Force one anchor to zero by rotation. A backward walk of k steps
// coalesces its leading correction with the anchor; forward needs k+1.
fn bound() !void {
    var best: usize = 14;
    var minimizers: usize = 0;
    for (1..13) |second| {
        var worst: usize = 0;
        for (0..13) |b| {
            const w = walk(b, second);
            const cost: usize = @intCast(if (w.start < 0) -w.start else w.start + 1);
            if (cost != @min(b + 1, 13 - b, (13 + b - second) % 13 + 1, 13 - (13 + b - second) % 13)) return error.WrongWalk;
            worst = @max(worst, cost);
        }
        if (worst < best) {
            best = worst;
            minimizers = 0;
        }
        if (worst == best) minimizers += 1;
        if ((worst == 4) != (second >= 5 and second <= 8)) return error.WrongMinimizer;
    }
    if (best != 4 or minimizers != 4) return error.WrongBound;
}

pub fn main() !void {
    try bound();
    var buf: [262144]u8 = undefined;
    var used: usize = 0;
    for (1..4097) |i| {
        const r = generate(@intCast(i));
        used += (try std.mem.print(buf[used..], ".{{.a={d},.anchors=.{{{d},{d}}}}},\n", .{ r.a, r.anchors[0], r.anchors[1] })).len;
    }
    std.debug.print("const rows = [4096]Row{{\n{s}}};\n", .{buf[0..used]});
}

test "full-range minimax anchor bound and sparse power indexing" {
    try bound();
    var x: u64 = 1;
    for (0..1_000_001) |i| {
        const n: u32 = @intCast(i);
        try std.testing.expect(phase(n) == n % 13 and bucket(n) == (n % 13) * 16 / 13);
        try std.testing.expect(longPower(n) == x);
        x = x * 31 % m;
    }
}

test "all lengths, all quotient phases, prefix, transition and endpoints" {
    for (1..4097) |i| {
        const t: u32 = @intCast(i);
        rows[t - 1] = generate(t);
        const c = raw(t);
        var s: u64 = 0;
        for (1..i + 1) |k| s += (k + 1) * (k % 13);
        var check: u64 = 0;
        for (0..i + 1) |k| {
            const n: u32 = @intCast(k);
            try std.testing.expect(evaluate(true, true, n, t) == check);
            if (n == t) try std.testing.expect(evaluate(true, false, n, t) == check);
            if (n == t) try std.testing.expect(evaluate(false, false, n, t) == check);
            if (n > 0 and n < t) s = s - (k + 2) * ((k + 1) % 13) + (k + 2) * (k % 13);
            check = (31 * check + s) % m;
        }
        for ([_]u32{ 999_999, 1_000_000 }) |n| {
            const j = n % t;
            const b = n / t % 13;
            const expected = (longPower(n) * c.a + longPower(j) * c.u[b] + c.k[b] + j * c.slope[n % 13] + c.constant[n % 13]) % m;
            try std.testing.expect(evaluate(true, true, n, t) == expected);
        }
        for (1..14) |q| {
            for ([_]usize{ 0, 1, i / 2, i - 1 }) |j| {
                const n: u32 = @intCast(q * i + j);
                const expected = (longPower(n) * c.a + longPower(n % t) * c.u[n / t % 13] + c.k[n / t % 13] + (n % t) * c.slope[n % 13] + c.constant[n % 13]) % m;
                try std.testing.expect(evaluate(true, true, n, t) == expected);
                try std.testing.expect(evaluate(false, false, n, t) == expected);
            }
        }
    }
}
