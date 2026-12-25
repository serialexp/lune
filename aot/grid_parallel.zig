//! Exact parity certificate. See grid-proof.md for the range and error bounds.
const grid = @import("grid.zig");
const filter = @import("grid_filter.zig");
const Vec = @Vector(4, f64);
const Words = @Vector(4, u64);

fn bits(x: f64) u64 {
    return @bitCast(x);
}

/// The even-bias translations alternate with decreasing absolute value.
/// Reserve space for all permitted corrections plus the first rejecting one.
pub fn interior(p: *const grid.Plan) bool {
    @setFloatMode(.strict);
    const radius = 1 << 51;
    const center = bits(p.bias);
    const high = bits(p.bias + p.fold.term(2));
    const low = bits(p.bias + p.fold.term(3));
    if (high >= center + radius - 1 or low <= center - radius + 1) return false;
    const peak = bits(p.prefix) + (high - center);
    const trough = peak - (center - low);
    const margin = p.events.len + 2;
    return peak <= center + radius - margin and trough >= center - radius + margin;
}

const Scan = struct {
    plan: *grid.Plan,
    parity: u64,
    stats: ?*grid.Stats,

    fn ordered(self: *Scan, k: u32, even: u64, odd: u64) !void {
        const step = odd - even;
        if (self.parity != 0 and step != 1) {
            const p = self.plan;
            if (p.count == p.events.len) return error.EventBudget;
            p.events[p.count] = .{ .index = k, .delta = if (step == 0) -1 else 1 };
            p.count += 1;
            self.parity = 0;
        } else self.parity ^= even & 1;
    }

    // Every range starts at an even index. Only tie blocks require lane order.
    fn exact(self: *Scan, start: u32, end: u32) !void {
        @setFloatMode(.strict);

        const f = self.plan.fold;
        const z = self.plan.bias;
        const w: f64 = @bitCast(bits(z) + 1);
        const a = f.numerator;
        const num: Vec = .{ a, -a, a, -a };
        const stride: Vec = @splat(@as(f64, @floatFromInt(f.stride)) * 16);
        var den: [4]Vec = undefined;
        inline for (0..4) |i| {
            const k = start + @as(u32, i * 4);
            den[i] = .{ f.denominator(k), f.denominator(k + 1), f.denominator(k + 2), f.denominator(k + 3) };
        }
        var acc: Words = @splat(0);
        var k = start;
        var evaluated = start;
        defer if (self.stats) |s| {
            s.exact += evaluated - start;
        };
        while (end - k >= 16) : (k += 16) {
            evaluated = k + 16;
            var even: [4]Words = undefined;
            var odd: [4]Words = undefined;
            var flags: Words = @splat(0);
            inline for (0..4) |i| {
                const x = num / den[i];
                den[i] += stride;
                even[i] = @bitCast(@as(Vec, @splat(z)) + x);
                odd[i] = @bitCast(@as(Vec, @splat(w)) + x);
                flags |= (even[i] +% @as(Words, @splat(1))) ^ odd[i];
            }
            if (@reduce(.Or, flags) == 0) {
                acc ^= even[0] ^ even[1] ^ even[2] ^ even[3];
            } else {
                if (self.stats) |s| s.tie_blocks += 1;
                self.parity ^= @reduce(.Xor, acc) & 1;
                acc = @splat(0);
                for (even, odd, 0..) |ev, od, i| {
                    const a0: [4]u64 = ev;
                    const a1: [4]u64 = od;
                    for (a0, a1, 0..) |y, w1, j| try self.ordered(k + @as(u32, @intCast(4 * i + j)), y, w1);
                }
            }
        }
        self.parity ^= @reduce(.Xor, acc) & 1;
        while (k < end) : (k += 1) {
            evaluated = k + 1;
            const x = f.term(k);
            try self.ordered(k, bits(z + x), bits(w + x));
        }
    }
};

pub fn scan(p: *grid.Plan, filtered: bool, stats: ?*grid.Stats) !void {
    var state = Scan{ .plan = p, .parity = bits(p.prefix) & 1, .stats = stats };
    var k: u32 = 2;
    if (filtered) {
        // Advance to a denominator at least 2^17 strides wide, in even steps.
        const skip = (1 << 17) -| (p.fold.intercept / p.fold.stride);
        k = @min(p.limit, @max(2, skip + (skip & 1)));
        try state.exact(2, k);
        while (p.limit - k >= 128) {
            const block = filter.Block.init(p, k) orelse break;
            const end = k + block.length();
            if (stats) |s| s.attempted += block.length();
            if (block.parity()) |bit| {
                state.parity ^= bit;
            } else {
                if (stats) |s| s.replayed += block.length();
                try state.exact(k, end);
            }
            k = end;
        }
    }
    if (k < p.limit) try state.exact(k, p.limit);
}
test "odd halfway carries signed corrections and enforces event capacity" {
    const t = @import("std").testing;
    var plan: grid.Plan = .{ .prefix = 0.75, .bias = 0.75, .fold = .{ .numerator = 1, .stride = 2, .intercept = 1, .scale = 1 }, .limit = 1024 };
    var state: Scan = .{ .plan = &plan, .parity = 1, .stats = null };
    for (0..256) |i| {
        const up = i % 2 == 0;
        try state.ordered(@intCast(2 * i), 2, if (up) 4 else 2);
        try t.expectEqual(@as(i32, if (up) 1 else -1), plan.events[i].delta);
        try t.expectEqual(0, state.parity);
        try state.ordered(@intCast(2 * i + 1), 3, 4);
    }
    try t.expectError(error.EventBudget, state.ordered(512, 2, 4));
}
test "a full event buffer rejects during first exact block replay" {
    const t = @import("std").testing;
    const f: grid.Fold = .{ .numerator = 1, .stride = 2, .intercept = 1, .scale = 4 };
    const oracle = try grid.prove(f, 1024, 1024);
    try t.expectEqual(6, oracle.events[0].index);
    for ([_]bool{ false, true }) |filtered| {
        var plan = oracle;
        plan.count = plan.events.len;
        var stats: grid.Stats = .{};
        try t.expectError(error.EventBudget, scan(&plan, filtered, &stats));
        try t.expectEqual(16, stats.exact);
    }
}
