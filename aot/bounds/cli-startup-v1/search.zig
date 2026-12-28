//! Finite startup bounds. No cycle estimate or global x86 minimum.
const expect = @import("std").testing.expect;

// Language of NUL-free argument prefixes. End of input is a separate event.
const State = enum { ready, one, two, three, e0, ed, f0, f4, dead };
const states = [_]State{ .ready, .one, .two, .three, .e0, .ed, .f0, .f4, .dead };
fn step(s: State, b: u8) State {
    if (s == .ready) return switch (b) {
        1...127 => .ready,
        0xc2...0xdf => .one,
        0xe0 => .e0,
        0xed => .ed,
        0xe1...0xec, 0xee...0xef => .two,
        0xf0 => .f0,
        0xf4 => .f4,
        0xf1...0xf3 => .three,
        else => .dead,
    };
    if (b < 0x80 or b > 0xbf) return .dead;
    return switch (s) {
        .one => .ready,
        .two => .one,
        .three => .two,
        .e0 => if (b >= 0xa0) .one else .dead,
        .ed => if (b < 0xa0) .one else .dead,
        .f0 => if (b >= 0x90) .two else .dead,
        .f4 => if (b < 0x90) .two else .dead,
        .dead => .dead,
        .ready => unreachable,
    };
}

test "all nine strict argument states reachable and pairwise distinguishable" {
    var seen: [states.len]bool = @splat(false);
    for (1..256) |b| seen[@backingInt(step(.ready, @intCast(b)))] = true;
    for (seen) |v| try expect(v);
    var distinct: [states.len][states.len]bool = @splat(@splat(false));
    for (states, 0..) |s, i| {
        for (states, 0..) |t, j| distinct[i][j] = (s == .ready) != (t == .ready);
    }
    // At most three more bytes suffice to finish any viable incomplete scalar.
    for (0..3) |_| {
        const previous = distinct;
        for (states, 0..) |s, i| {
            for (states, 0..) |t, j| {
                for (1..256) |b| {
                    const a = step(s, @intCast(b));
                    const c = step(t, @intCast(b));
                    if (previous[@backingInt(a)][@backingInt(c)]) distinct[i][j] = true;
                }
            }
        }
    }
    for (0..states.len) |i| {
        for (0..states.len) |j| try expect(distinct[i][j] == (i != j));
    }
}

test "signed byte scan: exact instruction minimum per successful ASCII block" {
    var best: usize = 0;
    var width: usize = 1;
    var ties: usize = 0;
    for (1..17) |n| {
        // n-1 early cmp/jle pairs, one advance, final cmp/jg.
        const cost = (n - 1) * 2 + 3;
        if (best == 0 or cost * width < best * n) {
            best = cost;
            width = n;
            ties = 1;
        } else if (cost * width == best * n) ties += 1;
        for (0..n) |offset| {
            for (0..256) |value| {
                const b: i8 = @bitCast(@as(u8, @intCast(value)));
                const stop = if (offset == n - 1) !(b > 0) else b <= 0;
                try expect(stop == (value == 0 or value >= 128));
                if (stop) {
                    const next = if (offset == n - 1) n else offset + 1;
                    try expect(next - 1 == offset and (b == 0) == (value == 0));
                }
            }
        }
    }
    try expect(ties == 1 and best == 33 and width == 16);
}
// Check the transition language against scalar arithmetic rather than the
// lead-specific byte intervals used by the state machine. Nonzero ASCII only.
fn checkScalar(s: State, payload: u32, remaining: u8, minimum: u32) !void {
    if (remaining == 0) {
        const valid = payload >= minimum and payload <= 0x10ffff and
            !(payload >= 0xd800 and payload <= 0xdfff);
        try expect((s == .ready) == valid);
        return;
    }
    try expect(s != .ready);
    for (0..64) |low| {
        try checkScalar(step(s, @intCast(128 + low)), payload * 64 + @as(u32, @intCast(low)), remaining - 1, minimum);
    }
}

test "scalar arithmetic agrees for all lead payloads and continuation tuples" {
    for (1..256) |i| {
        const lead: u8 = @intCast(i);
        const s = step(.ready, lead);
        switch (lead) {
            1...127 => try expect(s == .ready),
            192...223 => try checkScalar(s, lead & 31, 1, 128),
            224...239 => try checkScalar(s, lead & 15, 2, 2048),
            240...247 => try checkScalar(s, lead & 7, 3, 65536),
            else => try expect(s == .dead),
        }
        for (states[1..]) |pending| {
            if (lead < 128 or lead >= 192 or pending == .dead) try expect(step(pending, lead) == .dead);
        }
    }
}
