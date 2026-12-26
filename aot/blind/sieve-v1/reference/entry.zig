// Count survivors at distinct floor quotients. No state survives the call.
export fn sieve(n: u32) u32 {
    if (n == 2) return 1;
    const root: u32 = @intFromFloat(@sqrt(@as(f64, @floatFromInt(n))));
    var low: [2001]u32 = undefined;
    var high: [2001]u32 = undefined;
    var i: u32 = 1;
    while (i <= root) : (i += 1) {
        low[i] = (i - 1) >> 1;
        high[i] = (n / i - 1) >> 1;
    }
    // Initially count odd integers >= 3. For each odd prime remove
    // p*q with q >= p still present, before changing any smaller counts.
    var p: u32 = 3;
    var prior: u32 = 0;
    while (p <= root) : (p += 2) {
        if (low[p] == prior) continue;
        const square = p * p;
        const last = @min(root, n / square);
        var j: u32 = 1;
        var d = p;
        while (j <= last and d <= root) : ({
            j += 1;
            d += p;
        }) high[j] -= high[d] - prior;
        while (j <= last) : ({
            j += 1;
            d += p;
        }) high[j] -= low[n / d] - prior;
        var k = root;
        while (k >= square) : (k -= 1) low[k] -= low[k / p] - prior;
        prior += 1;
    }
    return high[1] + 1;
}
