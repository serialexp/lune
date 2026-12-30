const std = @import("std");

pub const BA_ABSENT: u32 = 0;
pub const BA_FALSE: u32 = 1;
pub const BA_TRUE: u32 = 2;

pub const Status = enum(u32) {
    ok = 0,
    bad_args = 1,
    oom = 2,
};

pub const BA_OP_READ: u32 = 0;
pub const BA_OP_WRITE: u32 = 1;
pub const BA_OP_BORDER: u32 = 2;

pub const BA_CHURN_VARY_SIZE: u32 = 1 << 0;
pub const BA_CHURN_CLEAR_HOLES: u32 = 1 << 1;
pub const BA_CHURN_OOM_PROBE: u32 = 1 << 2;

pub const BaFillCmd = extern struct {
    start: u32 = 0,
    stop: u32 = 0,
    val: u32 = 0,
    pad: u32 = 0,
};

pub const BaPatch = extern struct {
    index: i64 = 0,
    val: u32 = 0,
    pad: u32 = 0,
};

pub const BaBulkIn = extern struct {
    fills: ?[*]const BaFillCmd = null,
    patches: ?[*]const BaPatch = null,
    queries: ?[*]const i64 = null,
    n: u32 = 0,
    fill_count: u32 = 0,
    patch_count: u32 = 0,
    query_count: u32 = 0,
};

pub const BaBulkOut = extern struct {
    border: u64 = 0,
    true_count: u64 = 0,
    false_count: u64 = 0,
    query_digest: u64 = 0,
    writes: u64 = 0,
};

pub const BaSweep = extern struct {
    start: u32 = 0,
    stop: u32 = 0,
    step: u32 = 1,
    val: u32 = 0,
    cond_idx: u32 = 0,
    pad: u32 = 0,
};

pub const BaStrideIn = extern struct {
    sweeps: ?[*]const BaSweep = null,
    queries: ?[*]const i64 = null,
    n: u32 = 0,
    sweep_count: u32 = 0,
    query_count: u32 = 0,
    init_val: u32 = 0,
};

pub const BaStrideOut = extern struct {
    border: u64 = 0,
    true_count: u64 = 0,
    false_count: u64 = 0,
    spot_digest: u64 = 0,
    writes: u64 = 0,
};

pub const BaDynOp = extern struct {
    index: i64 = 0,
    target: u32 = 0,
    action: u32 = 0,
    val: u32 = 0,
    pad: u32 = 0,
};

pub const BaDynObs = extern struct {
    value: u64 = 0,
    status: u32 = 0,
    pad: u32 = 0,
};

pub const BaDynIn = extern struct {
    ops: ?[*]const BaDynOp = null,
    obs: ?[*]BaDynObs = null,
    seqs: u32 = 1,
    count: u32 = 0,
};

pub const BaChurnIn = extern struct {
    rounds: u32 = 0,
    max_n: u32 = 0,
    strides: u32 = 1,
    seed: u32 = 0,
    flags: u32 = 0,
    pad: u32 = 0,
};

pub const BaChurnOut = extern struct {
    digest: u64 = 0,
    border_sum: u64 = 0,
    true_sum: u64 = 0,
    false_sum: u64 = 0,
    completed_rounds: u64 = 0,
};

// 32-byte wire header for standalone caller.S and Mahina scripts.mah.
pub const Header = extern struct {
    kind: u32 = 0,
    w: [7]u32 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(BaFillCmd) == 16);
    std.debug.assert(@sizeOf(BaPatch) == 16);
    std.debug.assert(@sizeOf(BaBulkIn) == 40);
    std.debug.assert(@sizeOf(BaBulkOut) == 40);
    std.debug.assert(@sizeOf(BaSweep) == 24);
    std.debug.assert(@sizeOf(BaStrideIn) == 32);
    std.debug.assert(@sizeOf(BaStrideOut) == 40);
    std.debug.assert(@sizeOf(BaDynOp) == 24);
    std.debug.assert(@sizeOf(BaDynObs) == 16);
    std.debug.assert(@sizeOf(BaDynIn) == 24);
    std.debug.assert(@sizeOf(BaChurnIn) == 24);
    std.debug.assert(@sizeOf(BaChurnOut) == 40);
    std.debug.assert(@sizeOf(Header) == 32);
}

pub const bulk_axis_points: usize = 10;
pub const mixed_count: usize = 18;
pub const stride_axis_points: usize = 10;
pub const dyn_axis_points: usize = 10;
pub const churn_axis_points: usize = 10;
pub const modes: usize = bulk_axis_points + mixed_count + stride_axis_points + dyn_axis_points + churn_axis_points;

pub fn axisPoint(lo: u32, hi: u32, j: usize) u32 {
    const k: u64 = @min(@as(u64, 9), @as(u64, hi - lo));
    const span: u64 = hi - lo;
    return @intCast(@as(u64, lo) + (span / k) * j + ((span % k) * j) / k);
}

pub const BulkVariant = enum(u8) {
    axis,
    small_256,
    med_4096,
    med_65536,
    false_only,
    edges,
};

pub const BulkSpec = struct {
    n: u32,
    variant: BulkVariant,
    fill_count: u32,
    patch_count: u32,
    query_count: u32,
};

pub const StrideVariant = enum(u8) {
    axis,
    single_3,
    single_7,
    multi_16,
    multi_64,
    edges,
};

pub const StrideSpec = struct {
    n: u32,
    variant: StrideVariant,
    sweep_count: u32,
    query_count: u32,
    init_val: u32,
};

pub const DynVariant = enum(u8) {
    axis,
    sparse_jump,
    border_hole1,
    holes_refill,
    multi_16,
    edges,
};

pub const DynSpec = struct {
    seqs: u32,
    count: u32,
    variant: DynVariant,
    full: bool = false,
};

pub const Case = union(enum) {
    bulk: BulkSpec,
    stride: StrideSpec,
    dyn: DynSpec,
    churn: BaChurnIn,
};

pub fn make(index: usize, seed: u32) Case {
    std.debug.assert(index < modes);
    // 0..9: Axis 0 (bulk-n, 0..2000000)
    if (index < 10) {
        const n = axisPoint(0, 2000000, index);
        if (n == 0) {
            return .{ .bulk = .{ .n = 0, .variant = .axis, .fill_count = 0, .patch_count = 0, .query_count = 32 } };
        }
        return .{ .bulk = .{ .n = n, .variant = .axis, .fill_count = 3, .patch_count = 16, .query_count = 128 } };
    }
    // 10..27: 18 mixed regimes (after axis 0 per coverage.mah)
    if (index < 28) {
        return switch (index - 10) {
            // Seam A (5)
            0 => .{ .bulk = .{ .n = 256, .variant = .small_256, .fill_count = 4, .patch_count = 16, .query_count = 64 } },
            1 => .{ .bulk = .{ .n = 4096, .variant = .med_4096, .fill_count = 6, .patch_count = 32, .query_count = 128 } },
            2 => .{ .bulk = .{ .n = 65536, .variant = .med_65536, .fill_count = 4, .patch_count = 64, .query_count = 256 } },
            3 => .{ .bulk = .{ .n = 32768, .variant = .false_only, .fill_count = 1, .patch_count = 16, .query_count = 128 } },
            4 => .{ .bulk = .{ .n = 128, .variant = .edges, .fill_count = 3, .patch_count = 8, .query_count = 32 } },
            // Seam B (5)
            5 => .{ .stride = .{ .n = 262144, .variant = .single_3, .sweep_count = 1, .query_count = 128, .init_val = BA_TRUE } },
            6 => .{ .stride = .{ .n = 262144, .variant = .single_7, .sweep_count = 1, .query_count = 128, .init_val = BA_FALSE } },
            7 => .{ .stride = .{ .n = 65536, .variant = .multi_16, .sweep_count = 16, .query_count = 128, .init_val = BA_TRUE } },
            8 => .{ .stride = .{ .n = 65536, .variant = .multi_64, .sweep_count = 54, .query_count = 256, .init_val = BA_TRUE } },
            9 => .{ .stride = .{ .n = 256, .variant = .edges, .sweep_count = 6, .query_count = 64, .init_val = BA_ABSENT } },
            // Seam C (5)
            10 => .{ .dyn = .{ .seqs = 1, .count = 160, .variant = .sparse_jump, .full = true } },
            11 => .{ .dyn = .{ .seqs = 2, .count = 96, .variant = .border_hole1, .full = true } },
            12 => .{ .dyn = .{ .seqs = 1, .count = 4096, .variant = .holes_refill, .full = false } },
            13 => .{ .dyn = .{ .seqs = 16, .count = 32768, .variant = .multi_16, .full = false } },
            14 => .{ .dyn = .{ .seqs = 4, .count = 64, .variant = .edges, .full = true } },
            // Seam D (3)
            15 => .{ .churn = .{ .rounds = 1024, .max_n = 2048, .strides = 6, .seed = seed ^ 0x1111, .flags = BA_CHURN_VARY_SIZE } },
            16 => .{ .churn = .{ .rounds = 64, .max_n = 65536, .strides = 12, .seed = seed ^ 0x2222, .flags = BA_CHURN_VARY_SIZE } },
            17 => .{ .churn = .{ .rounds = 128, .max_n = 16384, .strides = 10, .seed = seed ^ 0x3333, .flags = BA_CHURN_VARY_SIZE | BA_CHURN_CLEAR_HOLES } },
            else => unreachable,
        };
    }
    // 28..37: Axis 1 (stride-n, 0..524288)
    if (index < 38) {
        const n = axisPoint(0, 524288, index - 28);
        if (n == 0) {
            return .{ .stride = .{ .n = 0, .variant = .axis, .sweep_count = 0, .query_count = 32, .init_val = BA_TRUE } };
        }
        return .{ .stride = .{ .n = n, .variant = .axis, .sweep_count = 20, .query_count = 128, .init_val = BA_TRUE } };
    }
    // 38..47: Axis 2 (dyn-ops, 0..131072)
    if (index < 48) {
        const count = axisPoint(0, 131072, index - 38);
        return .{ .dyn = .{ .seqs = 1, .count = count, .variant = .axis, .full = count <= 256 } };
    }
    // 48..57: Axis 3 (churn-rounds, 0..512)
    const rounds = axisPoint(0, 512, index - 48);
    return .{ .churn = .{
        .rounds = rounds,
        .max_n = 8192,
        .strides = 8,
        .seed = seed ^ (@as(u32, @intCast(index)) *% 0x9e3779b1),
        .flags = BA_CHURN_VARY_SIZE,
    } };
}

const Prng = struct {
    state: u64,
    fn init(seed: u32, salt: u64) Prng {
        var x: u64 = (@as(u64, seed) << 32) ^ salt ^ 0x9e3779b97f4a7c15;
        x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
        x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
        return .{ .state = (x ^ (x >> 31)) | 1 };
    }
    fn next(self: *Prng) u64 {
        var x = self.state;
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        self.state = x;
        return x;
    }
    fn range(self: *Prng, lo: u32, hi: u32) u32 {
        if (hi <= lo) return lo;
        return lo + @as(u32, @intCast(self.next() % (@as(u64, hi - lo) + 1)));
    }
};

pub fn fillBulk(spec: BulkSpec, seed: u32, fills: []BaFillCmd, patches: []BaPatch, queries: []i64) void {
    std.debug.assert(fills.len == spec.fill_count);
    std.debug.assert(patches.len == spec.patch_count);
    std.debug.assert(queries.len == spec.query_count);
    var rng = Prng.init(seed, @as(u64, spec.n) *% 131 +% @backingInt(spec.variant));

    switch (spec.variant) {
        .axis => {
            if (spec.n > 0) {
                const q1: u32 = @max(1, spec.n / 4);
                const q3: u32 = @max(q1, (spec.n / 4) * 3);
                const h1: u32 = @max(1, spec.n / 2);
                const h2: u32 = @max(h1, @min(spec.n, (spec.n / 8) * 5));
                fills[0] = .{ .start = 1, .stop = spec.n, .val = if ((seed & 1) != 0) BA_TRUE else BA_FALSE };
                fills[1] = .{ .start = q1, .stop = q3, .val = if ((seed & 1) != 0) BA_FALSE else BA_TRUE };
                fills[2] = .{ .start = h1, .stop = h2, .val = BA_TRUE };
                for (patches) |*p| {
                    p.* = .{
                        .index = @intCast(rng.range(1, spec.n)),
                        .val = if ((rng.next() & 1) != 0) BA_TRUE else BA_FALSE,
                    };
                }
            }
        },
        .small_256, .med_4096, .med_65536 => {
            fills[0] = .{ .start = 1, .stop = spec.n, .val = BA_TRUE };
            for (fills[1..], 1..) |*f, idx| {
                const a = rng.range(1, spec.n);
                const b = rng.range(a, spec.n);
                f.* = .{ .start = a, .stop = b, .val = if ((idx & 1) != 0) BA_FALSE else BA_TRUE };
            }
            for (patches) |*p| {
                p.* = .{
                    .index = @intCast(rng.range(1, spec.n)),
                    .val = if ((rng.next() & 1) != 0) BA_TRUE else BA_FALSE,
                };
            }
        },
        .false_only => {
            fills[0] = .{ .start = 1, .stop = spec.n, .val = BA_FALSE };
            for (patches, 0..) |*p, idx| {
                p.* = .{
                    .index = @intCast(rng.range(1, spec.n)),
                    .val = if ((idx & 3) == 0) BA_TRUE else BA_FALSE,
                };
            }
        },
        .edges => {
            // Contiguous 1..128 filled TRUE, empty range (start > stop), suffix cleared 101..128,
            // patches re-fill 101..104 so final present set is contiguous 1..104 (border == 104).
            fills[0] = .{ .start = 1, .stop = 128, .val = BA_TRUE };
            fills[1] = .{ .start = 50, .stop = 40, .val = BA_FALSE }; // valid empty range
            fills[2] = .{ .start = 101, .stop = 128, .val = BA_ABSENT };
            patches[0] = .{ .index = 1, .val = BA_FALSE };
            patches[1] = .{ .index = 100, .val = BA_FALSE };
            patches[2] = .{ .index = 101, .val = BA_TRUE };
            patches[3] = .{ .index = 102, .val = BA_FALSE };
            patches[4] = .{ .index = 103, .val = BA_TRUE };
            patches[5] = .{ .index = 104, .val = BA_FALSE };
            patches[6] = .{ .index = 128, .val = BA_ABSENT };
            patches[7] = .{ .index = 64, .val = BA_FALSE };
        },
    }

    for (queries, 0..) |*q, idx| {
        if (spec.variant == .edges) {
            const edge_qs = [_]i64{
                0,            -1,  -999999999999, 1,  2,  64,  99,  100, 101, 102, 103, 104, 105, 127, 128, 129,
                999999999999, -42, 3,             50, 40, 106, 120, 1,   104, 105, 0,   128, 129, 64,  100, 101,
            };
            q.* = edge_qs[idx % edge_qs.len];
        } else if (spec.n == 0) {
            q.* = @as(i64, @intCast(idx)) - 16;
        } else if ((idx & 7) == 0) {
            q.* = 0;
        } else if ((idx & 7) == 1) {
            q.* = -@as(i64, @intCast(rng.range(1, 1000)));
        } else if ((idx & 7) == 2) {
            q.* = @as(i64, spec.n) + @as(i64, @intCast(rng.range(1, 100)));
        } else {
            q.* = @intCast(rng.range(1, spec.n));
        }
    }
}

const small_primes = [_]u32{
    2,   3,   5,   7,   11,  13,  17,  19,  23,  29,  31,  37,  41,  43,  47,  53,
    59,  61,  67,  71,  73,  79,  83,  89,  97,  101, 103, 107, 109, 113, 127, 131,
    137, 139, 149, 151, 157, 163, 167, 173, 179, 181, 191, 193, 197, 199, 211, 223,
    227, 229, 233, 239, 241, 251,
};

pub fn fillStride(spec: StrideSpec, seed: u32, sweeps: []BaSweep, queries: []i64) void {
    std.debug.assert(sweeps.len == spec.sweep_count);
    std.debug.assert(queries.len == spec.query_count);
    var rng = Prng.init(seed, @as(u64, spec.n) *% 257 +% @backingInt(spec.variant));

    switch (spec.variant) {
        .axis => {
            for (sweeps, 0..) |*sw, idx| {
                if (idx < 16) {
                    const p = small_primes[idx];
                    const st: u32 = if (p * p <= spec.n) p * p else spec.n + 1;
                    sw.* = .{
                        .start = st,
                        .stop = spec.n,
                        .step = p,
                        .val = BA_FALSE,
                        .cond_idx = if (p <= spec.n) p else 0,
                    };
                } else {
                    const p = small_primes[idx - 16] * 2 + 1;
                    sw.* = .{
                        .start = if (p <= spec.n) p else spec.n + 1,
                        .stop = spec.n,
                        .step = p,
                        .val = BA_TRUE,
                        .cond_idx = 0,
                    };
                }
            }
        },
        .single_3 => {
            sweeps[0] = .{ .start = 3, .stop = spec.n, .step = 3, .val = BA_FALSE, .cond_idx = 0 };
        },
        .single_7 => {
            sweeps[0] = .{ .start = 7, .stop = spec.n, .step = 7, .val = BA_TRUE, .cond_idx = 0 };
        },
        .multi_16 => {
            for (sweeps, 0..) |*sw, idx| {
                const p = small_primes[idx];
                const is_clear = (idx % 3) != 2;
                sw.* = .{
                    .start = p * 2,
                    .stop = spec.n,
                    .step = p,
                    .val = if (is_clear) BA_FALSE else BA_TRUE,
                    .cond_idx = if (is_clear) p else 0,
                };
            }
        },
        .multi_64 => {
            for (sweeps, 0..) |*sw, idx| {
                const p = small_primes[idx];
                sw.* = .{
                    .start = p * p,
                    .stop = spec.n,
                    .step = p,
                    .val = BA_FALSE,
                    .cond_idx = p,
                };
            }
        },
        .edges => {
            sweeps[0] = .{ .start = 1, .stop = 200, .step = 1, .val = BA_TRUE, .cond_idx = 0 };
            sweeps[1] = .{ .start = 1, .stop = 200, .step = 2, .val = BA_FALSE, .cond_idx = 201 }; // cond_idx 201 is ABSENT -> skipped
            sweeps[2] = .{ .start = 2, .stop = 200, .step = 3, .val = BA_FALSE, .cond_idx = 1 }; // cond_idx 1 is TRUE -> runs
            sweeps[3] = .{ .start = 100, .stop = 50, .step = 5, .val = BA_FALSE, .cond_idx = 0 }; // empty range
            sweeps[4] = .{ .start = 1, .stop = 256, .step = 0xFFFFFFFF, .val = BA_FALSE, .cond_idx = 0 }; // huge step: only idx 1
            sweeps[5] = .{ .start = 181, .stop = 200, .step = 1, .val = BA_ABSENT, .cond_idx = 0 }; // suffix clear -> border == 180
        },
    }

    for (queries, 0..) |*q, idx| {
        if (spec.n == 0) {
            q.* = @as(i64, @intCast(idx)) - 16;
        } else if ((idx & 7) == 0) {
            q.* = 0;
        } else if ((idx & 7) == 1) {
            q.* = @as(i64, spec.n) + 1;
        } else if (idx < 16) {
            q.* = @intCast(@min(spec.n, @as(u32, @intCast(idx)) + 1));
        } else {
            q.* = @intCast(rng.range(1, spec.n));
        }
    }
}

pub fn fillDyn(spec: DynSpec, seed: u32, ops: []BaDynOp) void {
    std.debug.assert(ops.len == spec.count);
    var rng = Prng.init(seed, @as(u64, spec.count) *% 521 +% @backingInt(spec.variant));

    switch (spec.variant) {
        .axis => {
            var cur_len: u32 = 0;
            for (ops, 0..) |*op, idx| {
                if ((idx & 63) == 63) {
                    op.* = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
                } else if ((idx & 7) == 5 and cur_len > 0) {
                    const r = rng.range(0, cur_len + 8);
                    op.* = .{ .index = @as(i64, r) - 2, .target = 0, .action = BA_OP_READ, .val = 0 };
                } else if ((idx & 3) == 2 and cur_len > 0) {
                    // Overwrite existing index with TRUE/FALSE
                    const pos = rng.range(1, cur_len);
                    op.* = .{ .index = @intCast(pos), .target = 0, .action = BA_OP_WRITE, .val = if ((rng.next() & 1) != 0) BA_TRUE else BA_FALSE };
                } else {
                    cur_len += 1;
                    op.* = .{ .index = @intCast(cur_len), .target = 0, .action = BA_OP_WRITE, .val = if ((cur_len & 1) != 0) BA_TRUE else BA_FALSE };
                }
            }
        },
        .sparse_jump => {
            var pos: usize = 0;
            // Write 1..80
            var k: i64 = 1;
            while (k <= 80) : (k += 1) {
                ops[pos] = .{ .index = k, .target = 0, .action = BA_OP_WRITE, .val = if ((k & 1) != 0) BA_TRUE else BA_FALSE };
                pos += 1;
            }
            ops[pos] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            // Sparse jump to 100000 and 500000
            ops[pos] = .{ .index = 100000, .target = 0, .action = BA_OP_WRITE, .val = BA_TRUE };
            pos += 1;
            ops[pos] = .{ .index = 500000, .target = 0, .action = BA_OP_WRITE, .val = BA_FALSE };
            pos += 1;
            ops[pos] = .{ .index = 100000, .target = 0, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 500000, .target = 0, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 500001, .target = 0, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 81, .target = 0, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            // Fill 81..128
            k = 81;
            while (k <= 128) : (k += 1) {
                ops[pos] = .{ .index = k, .target = 0, .action = BA_OP_WRITE, .val = BA_TRUE };
                pos += 1;
            }
            ops[pos] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            while (pos < ops.len) : (pos += 1) {
                const q: i64 = @intCast((pos % 135));
                ops[pos] = .{ .index = q, .target = 0, .action = BA_OP_READ, .val = 0 };
            }
        },
        .border_hole1 => {
            var pos: usize = 0;
            // seq 0: 2..80 present, index 1 absent -> border == 80
            var k: i64 = 2;
            while (k <= 80) : (k += 1) {
                ops[pos] = .{ .index = k, .target = 0, .action = BA_OP_WRITE, .val = if ((k & 1) != 0) BA_TRUE else BA_FALSE };
                pos += 1;
            }
            ops[pos] = .{ .index = 1, .target = 0, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 1, .target = 0, .action = BA_OP_WRITE, .val = BA_FALSE };
            pos += 1;
            ops[pos] = .{ .index = 1, .target = 0, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            // seq 1: 2..4 present, index 1 absent -> border == 0; then write 1 -> border == 4
            ops[pos] = .{ .index = 2, .target = 1, .action = BA_OP_WRITE, .val = BA_TRUE };
            pos += 1;
            ops[pos] = .{ .index = 3, .target = 1, .action = BA_OP_WRITE, .val = BA_FALSE };
            pos += 1;
            ops[pos] = .{ .index = 4, .target = 1, .action = BA_OP_WRITE, .val = BA_TRUE };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 1, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 1, .target = 1, .action = BA_OP_WRITE, .val = BA_TRUE };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 1, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            while (pos < ops.len) : (pos += 1) {
                ops[pos] = .{ .index = @intCast(pos % 10), .target = @intCast(pos & 1), .action = BA_OP_READ, .val = 0 };
            }
        },
        .holes_refill => {
            var pos: usize = 0;
            // Fill 1..2048
            var k: i64 = 1;
            while (k <= 2048) : (k += 1) {
                ops[pos] = .{ .index = k, .target = 0, .action = BA_OP_WRITE, .val = if ((k & 1) != 0) BA_TRUE else BA_FALSE };
                pos += 1;
            }
            // Repeated hole-read-refill-read-border cycles (5 ops per cycle)
            while (pos + 5 <= 3800) {
                const idx: i64 = @intCast(rng.range(1, 2048));
                ops[pos] = .{ .index = idx, .target = 0, .action = BA_OP_WRITE, .val = BA_ABSENT };
                ops[pos + 1] = .{ .index = idx, .target = 0, .action = BA_OP_READ, .val = 0 };
                ops[pos + 2] = .{ .index = idx, .target = 0, .action = BA_OP_WRITE, .val = if ((rng.next() & 1) != 0) BA_TRUE else BA_FALSE };
                ops[pos + 3] = .{ .index = idx, .target = 0, .action = BA_OP_READ, .val = 0 };
                ops[pos + 4] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
                pos += 5;
            }
            // Suffix clear 2001..2048 -> border == 2000, then refill 2001..2048 -> border == 2048
            k = 2001;
            while (k <= 2048 and pos < ops.len) : (k += 1) {
                ops[pos] = .{ .index = k, .target = 0, .action = BA_OP_WRITE, .val = BA_ABSENT };
                pos += 1;
            }
            if (pos < ops.len) {
                ops[pos] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
                pos += 1;
            }
            k = 2001;
            while (k <= 2048 and pos < ops.len) : (k += 1) {
                ops[pos] = .{ .index = k, .target = 0, .action = BA_OP_WRITE, .val = BA_FALSE };
                pos += 1;
            }
            while (pos < ops.len) : (pos += 1) {
                ops[pos] = .{ .index = 0, .target = 0, .action = BA_OP_BORDER, .val = 0 };
            }
        },
        .multi_16 => {
            var lens: [16]u32 = @splat(0);
            for (ops, 0..) |*op, idx| {
                const t: u32 = @intCast(idx & 15);
                if ((idx & 127) >= 112) {
                    op.* = .{ .index = 0, .target = t, .action = BA_OP_BORDER, .val = 0 };
                } else if ((idx & 3) == 3 and lens[t] > 0) {
                    const p = rng.range(1, lens[t]);
                    op.* = .{ .index = @intCast(p), .target = t, .action = BA_OP_READ, .val = 0 };
                } else {
                    lens[t] += 1;
                    op.* = .{
                        .index = @intCast(lens[t]),
                        .target = t,
                        .action = BA_OP_WRITE,
                        .val = if (((lens[t] ^ t) & 1) != 0) BA_TRUE else BA_FALSE,
                    };
                }
            }
        },
        .edges => {
            var pos: usize = 0;
            // Empty border on seq 0..3
            for (0..4) |t| {
                ops[pos] = .{ .index = 0, .target = @intCast(t), .action = BA_OP_BORDER, .val = 0 };
                pos += 1;
            }
            // Out-of-bounds reads including 0, negative, INT64_MIN, INT64_MAX
            const oob = [_]i64{ 0, -1, -999999999, std.math.minInt(i64), std.math.maxInt(i64), 1, 2000000, 2000001 };
            for (oob) |k| {
                ops[pos] = .{ .index = k, .target = 0, .action = BA_OP_READ, .val = 0 };
                pos += 1;
            }
            // Write ABSENT beyond cap (no-op)
            ops[pos] = .{ .index = 2000000, .target = 1, .action = BA_OP_WRITE, .val = BA_ABSENT };
            pos += 1;
            ops[pos] = .{ .index = 2000000, .target = 1, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            // Write FALSE at 1 on seq 2, check read & border
            ops[pos] = .{ .index = 1, .target = 2, .action = BA_OP_WRITE, .val = BA_FALSE };
            pos += 1;
            ops[pos] = .{ .index = 1, .target = 2, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 2, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            // Write TRUE at max index 2000000 on seq 3 -> border == 0, read back, clear to ABSENT
            ops[pos] = .{ .index = 2000000, .target = 3, .action = BA_OP_WRITE, .val = BA_TRUE };
            pos += 1;
            ops[pos] = .{ .index = 2000000, .target = 3, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 2000001, .target = 3, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 3, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 2000000, .target = 3, .action = BA_OP_WRITE, .val = BA_ABSENT };
            pos += 1;
            ops[pos] = .{ .index = 2000000, .target = 3, .action = BA_OP_READ, .val = 0 };
            pos += 1;
            ops[pos] = .{ .index = 0, .target = 3, .action = BA_OP_BORDER, .val = 0 };
            pos += 1;
            // Fill remaining ops with contiguous 1..N writes and border on seq 2
            var k: i64 = 2;
            while (pos < ops.len) : (pos += 1) {
                if ((pos & 3) == 3) {
                    ops[pos] = .{ .index = 0, .target = 2, .action = BA_OP_BORDER, .val = 0 };
                } else {
                    ops[pos] = .{ .index = k, .target = 2, .action = BA_OP_WRITE, .val = if ((k & 1) != 0) BA_TRUE else BA_FALSE };
                    k += 1;
                }
            }
        },
    }
}

test "bool-array cases coverage and bounds" {
    try std.testing.expectEqual(@as(usize, 58), modes);
    const alloc = std.testing.allocator;
    for (0..modes) |i| {
        switch (make(i, 12345)) {
            .bulk => |s| {
                try std.testing.expect(s.n <= 2000000);
                try std.testing.expect(s.fill_count <= 32);
                try std.testing.expect(s.patch_count <= 1024);
                try std.testing.expect(s.query_count <= 65536);
                const fills = try alloc.alloc(BaFillCmd, s.fill_count);
                defer alloc.free(fills);
                const patches = try alloc.alloc(BaPatch, s.patch_count);
                defer alloc.free(patches);
                const queries = try alloc.alloc(i64, s.query_count);
                defer alloc.free(queries);
                fillBulk(s, 12345, fills, patches, queries);
                var total: u64 = 0;
                for (fills) |f| {
                    try std.testing.expectEqual(@as(u32, 0), f.pad);
                    try std.testing.expect(f.val <= BA_TRUE);
                    try std.testing.expect(f.stop <= s.n);
                    if (f.start <= f.stop) {
                        try std.testing.expect(f.start >= 1);
                        total += @as(u64, f.stop - f.start) + 1;
                    }
                }
                try std.testing.expect(total <= 4000000);
                for (patches) |p| {
                    try std.testing.expectEqual(@as(u32, 0), p.pad);
                    try std.testing.expect(p.val <= BA_TRUE);
                    try std.testing.expect(p.index >= 1 and p.index <= @as(i64, s.n));
                }
            },
            .stride => |s| {
                try std.testing.expect(s.n <= 1048576);
                try std.testing.expect(s.sweep_count <= 256);
                try std.testing.expect(s.query_count <= 65536);
                try std.testing.expect(s.init_val <= BA_TRUE);
                const sweeps = try alloc.alloc(BaSweep, s.sweep_count);
                defer alloc.free(sweeps);
                const queries = try alloc.alloc(i64, s.query_count);
                defer alloc.free(queries);
                fillStride(s, 12345, sweeps, queries);
                for (sweeps) |sw| {
                    try std.testing.expectEqual(@as(u32, 0), sw.pad);
                    try std.testing.expect(sw.val <= BA_TRUE);
                    try std.testing.expect(sw.step >= 1);
                    try std.testing.expect(sw.stop <= s.n);
                    try std.testing.expect(sw.cond_idx <= s.n);
                    if (sw.start <= sw.stop) try std.testing.expect(sw.start >= 1);
                }
            },
            .dyn => |s| {
                try std.testing.expect(s.seqs >= 1 and s.seqs <= 16);
                try std.testing.expect(s.count <= 262144);
                const ops = try alloc.alloc(BaDynOp, s.count);
                defer alloc.free(ops);
                fillDyn(s, 12345, ops);
                for (ops) |op| {
                    try std.testing.expectEqual(@as(u32, 0), op.pad);
                    try std.testing.expect(op.target < s.seqs);
                    try std.testing.expect(op.action <= BA_OP_BORDER);
                    if (op.action == BA_OP_WRITE) {
                        try std.testing.expect(op.val <= BA_TRUE);
                        try std.testing.expect(op.index >= 1 and op.index <= 2000000);
                    } else {
                        try std.testing.expectEqual(@as(u32, 0), op.val);
                    }
                }
            },
            .churn => |s| {
                try std.testing.expectEqual(@as(u32, 0), s.pad);
                try std.testing.expectEqual(@as(u32, 0), s.flags & ~@as(u32, 7));
                try std.testing.expect(s.rounds <= 2048);
                try std.testing.expect(s.max_n <= 262144);
                try std.testing.expect(s.strides >= 1 and s.strides <= 16);
                try std.testing.expect(@as(u64, s.rounds) * @as(u64, s.max_n) <= 4194304);
            },
        }
    }
}
