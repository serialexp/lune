//! Offline selection proxies; a score neither proves legality nor performs measurement.
const std = @import("std");
const machine_graph = @import("machine_graph.zig");
const packed_native = @import("packed_native.zig");

pub const Model = enum { dependency, count };
pub const Bottleneck = enum {
    delivery,
    recurrence,
    consumer,
    retired_instructions,

    pub fn label(self: Bottleneck) []const u8 {
        return switch (self) {
            .retired_instructions => "retired instructions",
            else => @tagName(self),
        };
    }
};
pub const Score = struct { estimate: f64, bottleneck: Bottleneck };

pub const Recurrence = enum { product, divide, conditional };
pub const Consumers = struct { disjoint: ?f64, overlap: ?f64 };
pub const Profile = struct {
    ipc: f64,
    recurrences: [@typeInfo(Recurrence).@"enum".field_names.len]?f64,
    width8: Consumers,
    width16: Consumers,
    width32: Consumers,
    source: []const u8,
};

/// AMD Ryzen 9 9900X, isolated-smt-idle, binary64 values replayed by
/// `ryzen` in `aot/cost/path_score.py` against the public calibration archive.
/// The source ID hashes the concatenation of the ASCII hex digests of these
/// pinned inputs, in order (see aot/cost/path_score.py:ryzen):
/// - ryzen-constraints-v1.json: 6c93332f3a668152e5413101e6f4401ffac7e1336b02ad35735f145aac525a74
///   pins ryzen-measured-v1.json: 33ed622ee4bad3a507940fbee1773e0520cb5e0d2f42fb23af6a1bdfb9e19fdd
/// - isolated-mixed-v1/summary.json: 286914a84d12262155155fb78910709398fe5902981b2d6adac36037132442e3
/// - isolated-readers-v1/summary.json: e2a6892ebed4346e915578157e96f224c34b2ed2ecfbee5c0a9f9c9bde553646
/// No final candidate timings or archive dependency at compile/run time.
pub const ryzen: Profile = .{
    .ipc = 7.0938973921972535,
    .recurrences = .{ 8.003363746636253, 11.004152495847505, 3.472176777823222 },
    .width8 = .{ .disjoint = 4.5020592479407515, .overlap = 31.008349991650007 },
    .width16 = .{ .disjoint = 4.502066497933502, .overlap = 31.00815674184326 },
    .width32 = .{ .disjoint = 4.502047747952252, .overlap = 31.00837924162076 },
    .source = "a3b45ac679fa0b9ab0cb93fdf287050ebd0babf7c6cc08373d43ff1357df1dd8",
};

const Graph = machine_graph.Graph;
const Edge = machine_graph.Edge;
const Operation = machine_graph.Operation;
const Space = machine_graph.Space;

comptime {
    if (machine_graph.max_operations > 64) @compileError("score path mask does not cover machine graph");
}

/// Mirrors path-max-v1 and count-v1; null means no applicable estimate.
/// graph is the validated periodic graph of the allocated plan, including the caller.
pub fn score(model: Model, profile: *const Profile, plan: packed_native.Plan, graph: *const Graph) ?Score {
    if (graph.operations.len == 0) return null;
    const count: f64 = @floatFromInt(graph.operations.len);
    if (model == .count) return .{ .estimate = count, .bottleneck = .retired_instructions };

    // These are the source-level calibration keys. In particular, even a
    // disjoint load at another offset is not a calibrated consumer.
    if (plan.count != 10 or plan.patch != 2 or plan.checksum != 2 or plan.modulus != 1000000007) return null;
    if (graph.operations.len > machine_graph.max_operations) return null;
    const start, const stop = graph.body_range;
    if (start >= stop or stop > graph.operations.len) return null;

    var carry: ?Edge = null;
    var wire: [2]Edge = undefined;
    var wire_count: usize = 0;
    for (graph.edges) |edge| switch (edge.space) {
        .checksum => {
            if (carry != null) return null;
            carry = edge;
        },
        .wire => {
            if (wire_count == wire.len) return null;
            wire[wire_count] = edge;
            wire_count += 1;
        },
        else => {},
    };
    const recurrence = recurrencePath(graph, carry orelse return null) orelse return null;
    const width = consumerWidth(graph, wire[0..wire_count]) orelse return null;
    const consumers = switch (width) {
        8 => profile.width8,
        16 => profile.width16,
        32 => profile.width32,
        else => return null,
    };
    const carried = profile.recurrences[@backingInt(recurrence)] orelse return null;
    const consumer = (if (wire_count == 0) consumers.disjoint else consumers.overlap) orelse return null;
    const delivery = count / profile.ipc;
    for ([_]f64{ delivery, carried, consumer }) |cost| {
        if (!std.math.isFinite(cost) or cost <= 0) return null;
    }
    // Strict comparison preserves Python dict iteration tie order.
    var result: Score = .{ .estimate = delivery, .bottleneck = .delivery };
    if (carried > result.estimate) result = .{ .estimate = carried, .bottleneck = .recurrence };
    if (consumer > result.estimate) result = .{ .estimate = consumer, .bottleneck = .consumer };
    return result;
}

fn bit(index: usize) u64 {
    return @as(u64, 1) << @as(u6, @intCast(index));
}

fn inBody(graph: *const Graph, index: u8) bool {
    return graph.body_range[0] <= index and index < graph.body_range[1];
}

fn matchesSlice(slice: machine_graph.Slice, space: Space, start: u32, size: u8) bool {
    return slice.space.eql(space) and slice.start == start and slice.size == size;
}

fn reads(op: Operation, space: Space, start: u32, size: u8) bool {
    for (op.reads) |slice| if (matchesSlice(slice, space, start, size)) return true;
    return false;
}

fn writes(op: Operation, space: Space, start: u32, size: u8) bool {
    for (op.writes) |slice| if (matchesSlice(slice, space, start, size)) return true;
    return false;
}

/// Zero-distance edges in consumer order form a topological sweep. The
/// intersection isolates the recurrence; the independent DIV zero-high and
/// early pre-reduction are not charged as parts of the carried path.
fn recurrencePath(graph: *const Graph, carry: Edge) ?Recurrence {
    const start = carry.consumer;
    const stop = carry.producer;
    if (carry.distance != 1 or carry.start != 0 or carry.size != 8 or start >= stop or
        !inBody(graph, start) or !inBody(graph, stop)) return null;

    var forward = bit(start);
    for (start + 1..stop + 1) |i| {
        for (graph.predecessors(i)) |edge| {
            if (edge.distance == 0 and forward & bit(edge.producer) != 0) {
                forward |= bit(i);
                break;
            }
        }
    }
    var backward = bit(stop);
    var i: usize = stop;
    while (i > start) : (i -= 1) {
        if (backward & bit(i) == 0) continue;
        for (graph.predecessors(i)) |edge| {
            if (edge.distance == 0 and edge.producer >= start) backward |= bit(edge.producer);
        }
    }
    const path = forward & backward;
    const ops = graph.operations;
    if (ops[start].op != .add or !reads(ops[start], .checksum, 0, 8) or
        ops[stop].op != .mov or !writes(ops[stop], .checksum, 0, 8)) return null;
    if (stop - start == 3 and reads(ops[start], .{ .gp = .rax }, 0, 8) and
        reads(ops[stop], .{ .gp = .rdx }, 0, 8))
    {
        const first = ops[start + 1];
        const last = ops[start + 2];
        if (first.op == .imul and last.op == .mul and
            path == (bit(start) | bit(start + 1) | bit(start + 2) | bit(stop))) return .product;
        if (first.op == .xor and last.op == .div and
            path == (bit(start) | bit(start + 2) | bit(stop))) return .divide;
    }
    // The conditional form can either store the ADD register or rename the
    // destination to the saved copy. The latter can interleave independent ops.
    if (@popCount(path) != 5 or !reads(ops[start], .{ .gp = .rdx }, 0, 8)) return null;
    var interior = path & ~(bit(start) | bit(stop));
    for ([_]machine_graph.Op{ .mov, .sub, .cmovb }) |op| {
        if (ops[@ctz(interior)].op != op) return null;
        interior &= interior - 1;
    }
    if (reads(ops[stop], .{ .gp = .rax }, 0, 8)) return .conditional;
    if (reads(ops[stop], .{ .gp = .rdx }, 0, 8) and stop - start == 4 and
        start >= graph.body_range[0] + 2 and ops[start - 2].op == .imul and ops[start - 1].op == .mul) return .conditional;
    return null;
}

fn consumerWidth(graph: *const Graph, wire: []const Edge) ?u8 {
    if (wire.len == 0) return 8; // The reconstructed-prefix proxy is fixed at eight bytes.
    if (wire.len != 2) return null;
    const vector, const scalar = .{ wire[0], wire[1] };
    if (vector.producer != scalar.producer or !inBody(graph, vector.producer) or
        !inBody(graph, vector.consumer) or !inBody(graph, scalar.consumer)) return null;
    const ops = graph.operations;
    if (ops[scalar.consumer].op != .movbe or !writes(ops[scalar.consumer], .{ .gp = .rax }, 0, 4)) return null;
    for (wire) |edge| {
        if (edge.distance != 0 or edge.start != 2 or edge.size != 1 or
            edge.input >= ops[edge.consumer].reads.len) return null;
    }
    if (!matchesSlice(ops[scalar.consumer].reads[scalar.input], .wire, 2, 4)) return null;
    const width = ops[vector.consumer].reads[vector.input].size;
    if (width != 8 and width != 16 and width != 32) return null;

    // Just overlapping a load is not enough: it must drive a packed test and
    // its rejecting branch through a zero-distance ZF dependency.
    var live = bit(vector.consumer);
    for (graph.edges) |edge| {
        if (edge.distance != 0 or !inBody(graph, edge.consumer) or live & bit(edge.producer) == 0) continue;
        if (edge.space == .zf and ops[edge.producer].op == .vptest and ops[edge.consumer].op == .jne) return width;
        live |= bit(edge.consumer);
    }
    return null;
}

fn testGraph(plan: packed_native.Plan) !Graph {
    const body = try packed_native.lower(plan);
    const regs = try packed_native.allocate(&body);
    return machine_graph.build(std.testing.allocator, &body, &regs, plan.count);
}

test "both scores agree exactly with Python over all 48 calibrated plans" {
    // Golden observations from aot/cost/optimize.py --direct --model both,
    // with the immutable profile above (not measured candidate timings).
    const variants = [_]struct {
        first: u8,
        last: u8,
        rebuild: bool = false,
        instructions: u8 = 36,
        overlap: ?f64,
    }{
        .{ .first = 8, .last = 32, .overlap = 31.008349991650007 },
        .{ .first = 16, .last = 32, .overlap = 31.00815674184326 },
        .{ .first = 32, .last = 8, .overlap = 31.00837924162076 },
        .{ .first = 8, .last = 32, .rebuild = true, .instructions = 39, .overlap = null },
    };
    const early = [3]f64{ 5.92058182941817, 6.061548063451936, 6.202514297485702 };
    for (variants) |v| {
        for ([_]packed_native.Reduction{ .direct, .divide, .early }) |reduction| {
            for ([_]bool{ false, true }) |mask| {
                for ([_]bool{ false, true }) |clean| {
                    const plan: packed_native.Plan = .{
                        .first = v.first,
                        .last = v.last,
                        .rebuild = v.rebuild,
                        .reduction = reduction,
                        .mask = mask,
                        .clean = clean,
                    };
                    var graph = try testGraph(plan);
                    defer graph.deinit();
                    const extra = @as(u8, @intFromBool(mask)) + @intFromBool(clean);
                    const n = v.instructions + extra + @as(u8, if (reduction == .early) 3 else 0);
                    try std.testing.expectEqual(Score{
                        .estimate = @floatFromInt(n),
                        .bottleneck = .retired_instructions,
                    }, score(.count, &ryzen, plan, &graph).?);
                    const expected: Score = if (v.overlap) |cost|
                        .{ .estimate = cost, .bottleneck = .consumer }
                    else switch (reduction) {
                        .direct => .{ .estimate = 8.003363746636253, .bottleneck = .recurrence },
                        .divide => .{ .estimate = 11.004152495847505, .bottleneck = .recurrence },
                        .early => .{ .estimate = early[extra], .bottleneck = .delivery },
                    };
                    try std.testing.expectEqual(expected, score(.dependency, &ryzen, plan, &graph).?);
                }
            }
        }
    }
}

test "missing paths never become a high cost and do not affect count" {
    const plan: packed_native.Plan = .{};
    var graph = try testGraph(plan);
    defer graph.deinit();
    var profile = ryzen;
    profile.recurrences[@backingInt(Recurrence.product)] = null;
    try std.testing.expectEqual(null, score(.dependency, &profile, plan, &graph));
    profile = ryzen;
    profile.width8.overlap = null;
    try std.testing.expectEqual(null, score(.dependency, &profile, plan, &graph));
    try std.testing.expectEqual(@as(f64, 36), score(.count, &profile, plan, &graph).?.estimate);

    const different = [_]packed_native.Plan{
        .{ .count = 4, .first = 16, .last = 0 },
        .{ .patch = 3 },
        .{ .checksum = 6 },
        .{ .modulus = 97, .reduction = .divide },
    };
    for (different) |other| {
        var other_graph = try testGraph(other);
        defer other_graph.deinit();
        try std.testing.expectEqual(null, score(.dependency, &ryzen, other, &other_graph));
        try std.testing.expect(score(.count, &ryzen, other, &other_graph) != null);
    }
}

test "first limiting cost wins ties" {
    const plan: packed_native.Plan = .{};
    var graph = try testGraph(plan);
    defer graph.deinit();
    var profile = ryzen;
    profile.ipc = 4;
    profile.recurrences[@backingInt(Recurrence.product)] = 9;
    profile.width8.overlap = 9;
    try std.testing.expectEqual(Score{ .estimate = 9, .bottleneck = .delivery }, score(.dependency, &profile, plan, &graph).?);
    profile.ipc = 6;
    try std.testing.expectEqual(Score{ .estimate = 9, .bottleneck = .recurrence }, score(.dependency, &profile, plan, &graph).?);
}

test "the same plan loses its estimate if the carried or consumer graph changes" {
    const plan: packed_native.Plan = .{};
    var original = try testGraph(plan);
    defer original.deinit();
    var graph = original; // Borrow allocations; only original owns them.
    var ops: [machine_graph.max_operations]Operation = undefined;
    @memcpy(ops[0..original.operations.len], original.operations);
    graph.operations = ops[0..original.operations.len];
    var i = graph.body_range[0];
    while (ops[i].op != .vptest) : (i += 1) {}
    ops[i].op = .cmp;
    try std.testing.expectEqual(null, score(.dependency, &ryzen, plan, &graph));
    ops[i] = original.operations[i];
    i = graph.body_range[0];
    while (ops[i].op != .imul) : (i += 1) {}
    ops[i].op = .mov;
    try std.testing.expectEqual(null, score(.dependency, &ryzen, plan, &graph));
    try std.testing.expectEqual(@as(f64, 36), score(.count, &ryzen, plan, &graph).?.estimate);
}

test "reconstructed prefix uses the eight-byte disjoint consumer proxy" {
    const plan: packed_native.Plan = .{ .rebuild = true, .reduction = .early };
    var graph = try testGraph(plan);
    defer graph.deinit();
    var profile = ryzen;
    profile.ipc = 100;
    try std.testing.expectEqual(Score{ .estimate = 4.5020592479407515, .bottleneck = .consumer }, score(.dependency, &profile, plan, &graph).?);
}
