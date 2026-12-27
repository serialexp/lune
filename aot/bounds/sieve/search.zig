//! Independent work profile for sieve-v2's four-tag prefix directory.
const print = @import("std").debug.print;
const Histogram = [2][39]u32;
const Cuts = [3]usize;

// First strike wins: the index is the least odd prime factor's vector,
// numbered from one. Keep zero for a prime. Include directory padding.
var strikes: [62504 * 32]u8 = @splat(0);
fn profile(comptime slots: usize) Histogram {
    @memset(&strikes, 0);
    var primes: usize = 0;
    var split: usize = 0;
    var p: usize = 3;
    while (p * p < strikes.len * 2) : (p += 2) {
        if (strikes[p / 2] != 0) continue;
        if (primes == 240) split = p * p / 64;
        var i = p * p / 2;
        while (i < strikes.len) : (i += p) {
            if (strikes[i] == 0) strikes[i] = @intCast(1 + primes / 8);
        }
        primes += 1;
    }
    if (primes != 302 or split == 0) unreachable;
    var hist: Histogram = @splat(@splat(0));
    var total: usize = 0; // odd number 1 represents 2
    for (0..7813) |row| {
        var residual: [8]usize = undefined;
        var need: [8]usize = @splat(0);
        for (0..8) |k| {
            const b = row * 8 + k;
            residual[k] = total + 32 - 4 * k;
            for (strikes[b * 32 ..][0..32], 0..) |v, j| {
                total += @intFromBool(v == 0);
                if (j < slots) need[k] = @max(need[k], v);
            }
        }
        if (row < 8) continue;
        const lo = @reduce(.Min, @as(@Vector(8, usize), residual));
        _ = @as(u16, @intCast(lo - 32 - 32 * row));
        for (0..8) |k| {
            const b = row * 8 + k;
            const delta = residual[k] - lo;
            if (delta > 27) unreachable;
            if (b >= 62500) continue; // only m=0 at the upper limit
            const tail: usize = @intFromBool(b >= split);
            const last: usize = if (tail == 1) 38 else 30;
            if (need[k] > last) unreachable;
            hist[tail][if (delta < 12) need[k] else last] += 1;
        }
    }
    return hist;
}

fn cost(hist: Histogram, cuts: Cuts) u32 {
    var work: u32 = 0;
    for (hist, 0..) |bins, tail| {
        for (bins, 0..) |count, required| {
            const n = for (cuts) |cut| {
                if (cut >= required) break cut;
            } else 30 + 8 * tail;
            work += count * @as(u32, @intCast(n));
        }
    }
    return work;
}

const Result = struct { cuts: Cuts, work: u32, ties: usize, visited: usize };
fn search(hist: Histogram) Result {
    var best = Result{ .cuts = undefined, .work = 0xffffffff, .ties = 0, .visited = 0 };
    for (1..28) |a| {
        for (a + 1..29) |b| {
            for (b + 1..30) |c| {
                const cuts = Cuts{ a, b, c };
                const work = cost(hist, cuts);
                best.visited += 1;
                if (work < best.work) {
                    best.work = work;
                    best.cuts = cuts;
                    best.ties = 0;
                }
                best.ties += @intFromBool(work == best.work);
            }
        }
    }
    return best;
}

pub fn main() void {
    inline for (.{ 32, 31 }) |slots| {
        print("certified slots={d}\n", .{slots});
        report(profile(slots));
    }
}

fn report(hist: Histogram) void {
    const best = search(hist);
    var floor: usize = 0;
    for (hist) |bins| {
        print("{any}\n", .{bins});
        for (bins, 0..) |count, i| floor += count * i;
    }
    print("unrounded={d} reference={d} minimum={any}\n", .{ floor, cost(hist, .{ 8, 16, 24 }), best });
}

const expect = @import("std").testing.expect;

test "round up inclusively and distinguish the two final tiers" {
    var hist: Histogram = @splat(@splat(0));
    hist[0][8] = 1;
    hist[1][9] = 1;
    hist[0][25] = 1;
    hist[1][25] = 1;
    try expect(cost(hist, .{ 8, 16, 24 }) == 8 + 16 + 30 + 38);
    const tied = search(@splat(@splat(0)));
    try expect(tied.work == 0 and tied.ties == 3654);
}

test "full-block certificate and unique optimum" {
    const hist = profile(32);
    var blocks: usize = 0;
    for (hist) |bins| {
        for (bins) |count| blocks += count;
    }
    try expect(blocks == 62500 - 64);
    try expect(strikes[4097 / 2] == 1 and strikes[4099 / 2] == 0);
    try expect(cost(hist, .{ 8, 16, 24 }) == 1290212);
    const best = search(hist);
    try expect(best.visited == 3654 and best.ties == 1);
    try expect(best.work == 1281051 and cost(hist, .{ 10, 17, 25 }) == best.work);
}

test "omit only the never queried high bit, not its prefix contribution" {
    const hist = profile(31);
    const best = search(hist);
    try expect(cost(hist, .{ 8, 16, 24 }) == 1277312);
    try expect(best.ties == 1 and best.work == 1269232);
    try expect(cost(hist, .{ 10, 17, 25 }) == best.work);
}
