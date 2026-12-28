//! Repeatable 16-cell ramp tile: equal-width streams, each with one
//! recurrent packed value. Store/update all streams before advancing.
const expect = @import("std").testing.expect;

const Result = struct { cost: usize = 999, plans: usize = 0, ties: usize = 0, lanes: usize = 0, streams: usize = 0 };
fn search() Result {
    var best: Result = .{};
    for ([_]usize{ 1, 2, 4 }) |lanes| {
        for (1..5) |streams| {
            const width = lanes * streams;
            if (16 % width != 0) continue;
            const cost = 16 / width * (2 * streams + 3);
            best.plans += 1;
            if (cost < best.cost) {
                best.cost = cost;
                best.ties = 0;
                best.lanes = lanes;
                best.streams = streams;
            }
            if (cost == best.cost) best.ties += 1;
        }
    }
    return best;
}

test "exact minimum and unique witness over equal-width tilings" {
    const r = search();
    try expect(r.plans == 9 and r.ties == 1 and r.cost == 11);
    try expect(r.lanes == 4 and r.streams == 4);
}

test "five scalar updates include the first settled value after any offset transition" {
    for (1..5) |passes| {
        for (0..2) |fp| {
            for (0..2) |direction| {
                for (0..18) |split| {
                    var prev = [4]usize{ 0, 0, 0, 0 };
                    var last: usize = 0;
                    for (1..34) |j| {
                        var v = 3 * j + fp + 7 * @as(usize, @intFromBool((j <= split) != (direction == 1)));
                        for (0..passes) |i| {
                            const old = v;
                            v += prev[i] + i + 1;
                            prev[i] = old;
                        }
                        if (j > 5 and (j <= split or j > split + 5)) try expect(v == last + (@as(usize, 3) << @as(u3, @intCast(passes))));
                        last = v;
                    }
                }
            }
        }
    }
}
