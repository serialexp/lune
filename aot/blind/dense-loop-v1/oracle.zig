const C = @import("cases.zig");
const V = C.Value;
// Independent exact comparison via binary128: every i64 and f64 is exact.
fn wide(v: V) f128 {
    return if (v.kind == 0) @floatFromInt(v.i()) else @floatCast(v.f());
}
var a: [65536]u64 = undefined;
var b: [65536]u64 = undefined;
pub fn solve(x: C.Input) C.Result {
    return fill(x, null);
}
pub fn fill(x: C.Input, cells: ?[]u64) C.Result {
    if (x.n > 0x0fffffffffffffff) return .{ .status = 5 };
    if (x.n > 65536) return .{ .status = 6 };
    if (x.first.kind > 1) return .{ .status = 1 };
    if (x.limit.kind > 1) return .{ .status = 2 };
    if (x.step.kind > 1) return .{ .status = 3 };
    if (x.step.f() == 0) return .{ .status = 4 };
    const fp = x.first.kind | x.step.kind;
    var i = if (fp == 1) V.float(x.first.f()) else x.first;
    const up = x.step.f() > 0;
    var n: usize = 0;
    while (n < x.n and (if (up) wide(i) <= wide(x.limit) else wide(i) >= wide(x.limit))) {
        n += 1;
        a[n - 1] = 3 * n + fp + @as(u64, if (i.f() < 0) 7 else 0);
        if (fp == 1) {
            i = V.float(i.f() + x.step.f());
        } else {
            const r = @addWithOverflow(i.i(), x.step.i());
            if (r[1] != 0) break;
            i = V.int(r[0]);
        }
    }
    var src = a[0..n];
    var dst = b[0..n];
    for (1..x.passes + 1) |pass| {
        for (0..n) |j| dst[j] = src[j] + (if (j == 0) 0 else src[j - 1]) + pass;
        const old = src;
        src = dst;
        dst = old;
    }
    var result = C.Result{ .count = n, .fp = fp };
    if (cells) |dest| @memcpy(dest[0..n], src);
    for (src) |v| result.sum += v;
    if (x.probe >= 1 and x.probe <= n) {
        result.present = 1;
        result.value = src[@intCast(x.probe - 1)];
    }
    return result;
}
