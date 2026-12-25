//! Rank legal alternatives without emitting or running them. The graph and
//! allocation scratch are per search, never allocated on the heap per plan.
const std = @import("std");
const native = @import("packed_native.zig");
const ir = @import("packed_ir.zig");
const lower = @import("packed_lower.zig");
const graphs = @import("machine_graph.zig");
const cost = @import("score.zig");

pub const Options = struct {
    model: cost.Model = .dependency,
    profile: *const cost.Profile = &cost.ryzen,
    margin: ?f64 = null,
    scorer: *const fn (cost.Model, *const cost.Profile, native.Plan, *const graphs.Graph) ?cost.Score = cost.score,
};

pub const Record = struct {
    plan: native.Plan,
    score: ?cost.Score,
    instructions: usize,
    name: [80]u8 = undefined,
    len: usize = 0,

    pub fn key(self: *const Record) []const u8 {
        return self.name[0..self.len];
    }
};

pub const Ranking = struct {
    records: [64]Record = undefined,
    order: [64]u8 = undefined,
    len: usize = 0,
    supported: usize = 0,
    shortlist: usize = 0,
    margin: f64,

    pub fn at(self: *const Ranking, i: usize) *const Record {
        return &self.records[self.order[i]];
    }

    pub fn best(self: *const Ranking) !native.Plan {
        if (self.supported == 0) return error.UnsupportedModel;
        return self.at(0).plan;
    }

    fn before(self: *const Ranking, left: u8, right: u8) bool {
        const a = &self.records[left];
        const b = &self.records[right];
        if (a.score) |x| {
            const y = b.score orelse return true;
            if (x.estimate != y.estimate) return x.estimate < y.estimate;
        } else if (b.score != null) return false;
        return std.mem.lessThan(u8, a.key(), b.key());
    }

    fn finish(self: *Ranking) void {
        std.mem.sortUnstable(u8, self.order[0..self.len], @as(*const Ranking, self), before);
        if (self.supported == 0) return;
        const ceiling = self.at(0).score.?.estimate + self.margin;
        while (self.shortlist < self.supported and self.at(self.shortlist).score.?.estimate <= ceiling)
            self.shortlist += 1;
    }
};

pub fn rank(program: *const ir.Program, options: Options) !Ranking {
    const margin = options.margin orelse switch (options.model) {
        .dependency => @as(f64, 1),
        .count => @as(f64, 0),
    };
    if (!std.math.isFinite(margin) or margin < 0) return error.InvalidMargin;
    var result = Ranking{ .margin = margin };
    var plans: [64]native.Plan = undefined;
    var scratch: [65536]u8 = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&scratch);
    for (try lower.plans(program, &plans), 0..) |plan, i| {
        pool.reset();
        const machine = try native.lower(plan);
        const regs = try native.allocate(&machine);
        var graph = try graphs.build(pool.allocator(), &machine, &regs, plan.count);
        defer graph.deinit();
        const score = options.scorer(options.model, options.profile, plan, &graph);
        if (score) |s| {
            if (!std.math.isFinite(s.estimate) or s.estimate <= 0) return error.InvalidScore;
            result.supported += 1;
        }
        const row = &result.records[i];
        row.* = .{ .plan = plan, .score = score, .instructions = graph.operations.len };
        row.len = lower.key(plan, &row.name).len;
        result.order[i] = @intCast(i);
        result.len += 1;
    }
    if (result.len == 0) return error.NoCandidates;
    result.finish();
    return result;
}

const testing = std.testing;

test "ranking keeps a best-relative band and abstains without fallback" {
    const program = try ir.roundTrip(10, 2, 0, 1000000007);
    const dep = try rank(&program, .{});
    try testing.expect(dep.len == 48 and dep.supported == 48 and dep.shortlist == 4);
    try testing.expect(std.mem.eql(u8, dep.at(0).key(), "8+32-rebuild-mem-early-vzu0"));
    const count = try rank(&program, .{ .model = .count });
    try testing.expect(count.shortlist == 6 and count.at(0).instructions == 36);
    try testing.expect(std.mem.eql(u8, count.at(0).key(), "16+32-byte-mem-direct-vzu0"));
    const other = try ir.roundTrip(3, 13, 2, 97);
    const unknown = try rank(&other, .{});
    try testing.expect(unknown.shortlist == 0 and unknown.supported == 0);
    try testing.expectError(error.UnsupportedModel, unknown.best());
    try testing.expectError(error.InvalidMargin, rank(&program, .{ .margin = -1 }));
}

test "scorer substitution cannot prune legal plans or chain ties" {
    const custom = struct {
        fn score(_: cost.Model, _: *const cost.Profile, p: native.Plan, _: *const graphs.Graph) ?cost.Score {
            if (p.mask) return null;
            return .{ .estimate = if (p.first == 8) 1 else if (p.first == 16) 2 else 3, .bottleneck = .delivery };
        }
    };
    const program = try ir.roundTrip(10, 2, 0, 1000000007);
    const result = try rank(&program, .{ .scorer = custom.score });
    try testing.expect(result.len == 48 and result.supported == 24 and result.shortlist == 18);
    try testing.expect(result.at(18).score.?.estimate == 3 and result.at(24).score == null);
}
