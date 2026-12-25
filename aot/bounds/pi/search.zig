//! Full-domain certificate for a fixed-grid translation, not a timed judge.
const std = @import("std");
pub const debug = @import("jit_unwind").debug;

const Stats = struct { ties: u32 = 0, changes: u32 = 0, correction: i64 = 0 };
const bias: f64 = 0.75;
// A tie rounds to an even grid point. Changing the bias parity exchanges
// which events need a correction, not the set of halfway quotients.
const Event = struct { k: u32, delta: i64 };
const Certificate = struct {
    events: [128]Event = undefined,
    len: usize = 0,

    fn append(self: *Certificate, k: u32, delta: i64) !void {
        if (self.len == self.events.len) return error.TooManyEvents;
        self.events[self.len] = .{ .k = k, .delta = delta };
        self.len += 1;
    }
};
const base: u64 = @bitCast(bias);

fn scan(n: u32, cert: *Certificate) !Stats {
    @setFloatMode(.strict);
    var stats: Stats = .{};
    var sum: f64 = 0;
    var translated: u64 = 0;
    for (0..n) |k| {
        const d: u64 = 2 * k + 1;
        const sign: f64 = if (k % 2 == 0) 1 else -1;
        const term = sign / @as(f64, @floatFromInt(d));
        sum += term;
        const bits: u64 = @bitCast(sum);
        if (k < 2) {
            translated = bits;
            continue;
        }
        if (!(sum > 0.5 and sum < 1)) return error.OutsideGrid;
        const even: u64 = @bitCast(bias + term);
        const odd: u64 = @bitCast(@as(f64, @bitCast(base + 1)) + term);
        translated +%= even -% base;
        const delta: i64 = @bitCast(bits -% translated);
        if (odd - even != 1) {
            stats.ties += 1;
            if (delta != 0) {
                stats.changes += 1;
                stats.correction += delta;
                if (delta != 1 and delta != -1) return error.BadCorrection;
                try cert.append(@intCast(k), delta);
            }
        } else if (delta != 0) return error.NonTieMismatch;
        translated = bits;
    }
    return stats;
}

// Steady-state grammar: signed denominator induction, literal divide,
// one biased translation and one packed integer accumulation per vector.
// Choose width, unroll and the bias parity. Minimize instructions per term,
// then the number of exceptional translations. No setup or tail in the cost.
const Plan = struct {
    width: u32,
    unroll: u32,
    odd: bool,
    exceptions: u32,

    fn instructions(self: Plan) u32 {
        return 4 * self.unroll + 2;
    }
    fn terms(self: Plan) u32 {
        return self.width * self.unroll;
    }
    fn better(self: Plan, other: Plan) bool {
        const lhs = self.instructions() * other.terms();
        const rhs = other.instructions() * self.terms();
        return lhs < rhs or (lhs == rhs and self.exceptions < other.exceptions);
    }
};

fn search(stats: Stats) Plan {
    var best: ?Plan = null;
    for ([_]u32{ 2, 4 }) |width| {
        for (1..9) |unroll| {
            for ([_]bool{ false, true }) |odd| {
                const plan = Plan{
                    .width = width,
                    .unroll = @intCast(unroll),
                    .odd = odd,
                    .exceptions = if (odd) stats.ties - stats.changes else stats.changes,
                };
                if (best == null or plan.better(best.?)) best = plan;
            }
        }
    }
    return best.?;
}

fn verify(source: []const u8, cert: *const Certificate) !void {
    const marker = ".Levents:\n";
    const start = std.mem.find(u8, source, marker) orelse return error.MissingEvents;
    var rest = source[start + marker.len ..];
    var buf: [64]u8 = undefined;
    for (cert.events[0..cert.len]) |event| {
        const row = try std.mem.print(&buf, "    .long {d}, {d}\n", .{ event.k, event.delta });
        if (!std.mem.startsWith(u8, rest, row)) return error.BadEvent;
        rest = rest[row.len..];
    }
    if (!std.mem.startsWith(u8, rest, "    .long 50000000, 0\n.text\n")) return error.BadSentinel;
}

pub fn main() !void {
    var cert: Certificate = .{};
    const s = try scan(50_000_000, &cert);
    const best = search(s);
    std.debug.print("ties={d} changes={d} net={d} minimum={d}/{d} odd={}\n", .{ s.ties, s.changes, s.correction, best.instructions(), best.terms(), best.odd });
    if (best.odd or best.width != 4 or best.unroll != 8) return error.WitnessChanged;
    try verify(@embedFile("entry.S"), &cert);
}

test "prefix before and through the first exceptional translation" {
    var cert: Certificate = .{};
    try std.testing.expect((try scan(0, &cert)).ties == 0);
    try std.testing.expect((try scan(6, &cert)).changes == 0);
    try std.testing.expect((try scan(7, &cert)).changes == 1);
    try std.testing.expect(cert.events[0].k == 6 and cert.events[0].delta == 1);
}

test "grammar minimizes hot work before exception count" {
    const plan = search(.{ .ties = 10, .changes = 7 });
    try std.testing.expect(plan.odd and plan.exceptions == 3);
    try std.testing.expect(plan.instructions() == 34 and plan.terms() == 32);
}
test "reject wrong correction and missing terminator" {
    var cert: Certificate = .{};
    try cert.append(6, 1);
    try std.testing.expectError(error.BadEvent, verify(".Levents:\n    .long 6, -1\n", &cert));
    try std.testing.expectError(error.BadSentinel, verify(".Levents:\n    .long 6, 1\n", &cert));
}
