//! Exact syscall minimum within a bounded, no-copy geometric growth grammar.
//! A successful reserve only: pressure retries are checked by the actual judge.
const expect = @import("std").testing.expect;
const limit = 262144;
const Policy = struct {
    first_pages: usize,
    factor: usize,
    fn next(p: Policy, old: usize, need: usize) usize {
        const goal = if (old == 0) p.first_pages else old * p.factor;
        return @max(goal, (need + 511) / 512);
    }
};
const Result = struct { calls: usize = 0, slack: usize = 0 };
fn simulate(p: Policy, words: usize) Result {
    var pages: usize = 0;
    var result = Result{};
    for (1..words + 1) |n| {
        if (n > pages * 512) {
            pages = p.next(pages, n);
            result.calls += 1;
        }
        result.slack += pages * 512 - n;
    }
    if (pages != 0) result.calls += 1;
    return result;
}
// Independent interval computation: sum slack at both ends of each full or
// partial capacity interval, rather than walking individual append calls.
fn intervals(p: Policy, words: usize) Result {
    if (words == 0) return .{};
    var capacity = p.first_pages * 512;
    var from: usize = 0;
    var result = Result{ .calls = 1 };
    while (from < words) {
        const to = @min(capacity, words);
        result.slack += (to - from) * (2 * capacity - from - 1 - to) / 2;
        result.calls += 1;
        from = to;
        capacity *= p.factor;
    }
    return result;
}
test "all 15 geometric policies; unique lexicographic witness at max growth" {
    var count: usize = 0;
    var best = Result{ .calls = 999 };
    var winner: Policy = undefined;
    var ties: usize = 0;
    for ([_]usize{ 1, 2, 4, 8, 16 }) |first| for (2..5) |factor| {
        count += 1;
        const p = Policy{ .first_pages = first, .factor = factor };
        for (0..10) |i| {
            const n = 256 + i * (limit - 256) / 9;
            const slow = simulate(p, n);
            const fast = intervals(p, n);
            try expect(slow.calls == fast.calls and slow.slack == fast.slack);
        }
        const r = simulate(p, limit);
        try expect(r.calls >= 5);
        if (r.calls < best.calls or (r.calls == best.calls and r.slack < best.slack)) {
            best = r;
            winner = p;
            ties = 0;
        }
        if (r.calls == best.calls and r.slack == best.slack) ties += 1;
    };
    try expect(count == 15 and ties == 1 and best.calls == 5);
    try expect(winner.first_pages == 8 and winner.factor == 4);
    try expect(best.slack == 20619067392);
}
test "winner transition boundaries and jumps; zero costs nothing" {
    const p = Policy{ .first_pages = 8, .factor = 4 };
    try expect(simulate(p, 0).calls == 0);
    for ([_]usize{ 4096, 16384, 65536, 262144 }, 2..) |end, calls| {
        try expect(simulate(p, end).calls == calls and simulate(p, end + 1).calls == calls + 1);
        try expect(p.next(end / 512, end * 4 + 1) == end / 128 + 1);
    }
}
