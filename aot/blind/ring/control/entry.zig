// Keep sum(a) + weigh(a) as one weighted sum. Replacing a single slot
// changes just its contribution, so the total cost is O(t + n).
export fn ring(n: u32, t: u32) u32 {
    if (n == 0) return 0;

    var data: [4096]u8 = undefined;
    // At most 12 * t * (t + 3) / 2, below 2^27 for valid t.
    var weighted: u32 = 0;
    var i: u32 = 0;
    while (i < t) : (i += 1) {
        const value = (i + 1) % 13;
        data[i] = @intCast(value);
        weighted += value * (i + 2);
    }

    var check: u32 = 0;
    var slot: u32 = 0;
    var round: u32 = 1;
    while (round <= n) : (round += 1) {
        check = @intCast((31 * @as(u64, check) + weighted) % 1_000_000_007);

        // Increment first: the zero-based slot for round r is r % t.
        slot += 1;
        if (slot == t) slot = 0;
        const weight = slot + 2;
        const value = round % 13;
        weighted -= @as(u32, data[slot]) * weight;
        weighted += value * weight;
        data[slot] = @intCast(value);
    }
    return check;
}
