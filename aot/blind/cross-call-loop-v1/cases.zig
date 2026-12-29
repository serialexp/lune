const std = @import("std");

pub const Status = enum(u32) {
    ok = 0,
    bad_args = 1,
    div_zero = 2,
    callback_err = 3,
};

pub const IntMode = enum(u32) {
    affine = 0,
    recurrence = 1,
    floordiv = 2,
};

pub const DivKind = enum(u32) {
    invariant = 0,
    const7 = 1,
    array = 2,
};

pub const FpMode = enum(u32) {
    vector_clamp = 0,
    ordered_sum = 1,
    select = 2,
};

pub const CallMode = enum(u32) {
    pure_hoist = 0,
    stateful_effect = 1,
    callback = 2,
};

pub const AliasKind = enum(u32) {
    disjoint = 0,
    inplace = 1,
    forward1 = 2,
    forward3 = 3,
    backward1 = 4,
};

pub const LoopIntIn = extern struct {
    src: ?[*]const i64 = null,
    aux: ?[*]const i64 = null,
    dst: ?[*]i64 = null,
    mul: i64 = 1,
    add: i64 = 0,
    divisor: i64 = 1,
    clamp_lo: i64 = std.math.minInt(i64),
    clamp_hi: i64 = std.math.maxInt(i64),
    init_acc: i64 = 0,
    n: u32 = 0,
    passes: u32 = 1,
    mode: u32 = 0,
    div_kind: u32 = 0,
};

pub const LoopIntOut = extern struct {
    main_sum: u64 = 0,
    aux_sum: u64 = 0,
    final_acc: i64 = 0,
    completed: u32 = 0,
    fault_pass: u32 = 0,
};

pub const LoopFpIn = extern struct {
    a: ?[*]const f64 = null,
    b: ?[*]const f64 = null,
    c: ?[*]const f64 = null,
    dst: ?[*]f64 = null,
    alpha: f64 = 1.0,
    beta: f64 = 1.0,
    lo: f64 = -1000.0,
    hi: f64 = 1000.0,
    init_sum: f64 = 0.0,
    n: u32 = 0,
    passes: u32 = 1,
    mode: u32 = 0,
    pad: u32 = 0,
};

pub const LoopFpOut = extern struct {
    ordered_sum: f64 = 0.0,
    bit_sum: u64 = 0,
    bit_xor: u64 = 0,
    count: u64 = 0,
};

pub const LoopRecord = extern struct {
    key: i64 = 0,
    val: i64 = 0,
    weight: f64 = 0.0,
    tag: u32 = 0,
    flags: u32 = 0,
};

pub const LoopParams = extern struct {
    scale: i64 = 1,
    bias: i64 = 0,
    divisor: i64 = 7,
    clamp_lo: i64 = -1000000,
    clamp_hi: i64 = 1000000,
    gain: f64 = 1.0,
};

pub const LoopState = extern struct {
    acc: i64 = 0,
    count: i64 = 0,
    wsum: f64 = 0.0,
    events: u64 = 0,
};

pub const LoopCallback = *const fn (*LoopRecord, *LoopParams, *LoopState) callconv(.c) u32;

pub const LoopCallIn = extern struct {
    recs: ?[*]LoopRecord = null,
    params: ?*LoopParams = null,
    state: ?*LoopState = null,
    callback: ?LoopCallback = null,
    n: u32 = 0,
    passes: u32 = 1,
    mode: u32 = 0,
    pad: u32 = 0,
};

pub const LoopCallOut = extern struct {
    digest: u64 = 0,
    completed: u32 = 0,
    fault_pass: u32 = 0,
};

pub const WireHeader = extern struct {
    kind: u32 = 0,
    n: u32 = 0,
    passes: u32 = 1,
    mode: u32 = 0,
    extra: u32 = 0,
    alias_kind: u32 = 0,
    full: u32 = 0,
    flags: u32 = 0,
    words: [8]u64 = .{ 0, 0, 0, 0, 0, 0, 0, 0 },
};

comptime {
    if (@sizeOf(LoopIntIn) != 88 or @sizeOf(LoopIntOut) != 32 or
        @sizeOf(LoopFpIn) != 88 or @sizeOf(LoopFpOut) != 32 or
        @sizeOf(LoopRecord) != 32 or @sizeOf(LoopParams) != 48 or
        @sizeOf(LoopState) != 32 or @sizeOf(LoopCallIn) != 48 or
        @sizeOf(LoopCallOut) != 16 or @sizeOf(WireHeader) != 96)
        @compileError("C ABI struct size mismatch");
}

pub const IntCase = struct {
    n: u32,
    passes: u32 = 1,
    mode: IntMode = .affine,
    div_kind: DivKind = .invariant,
    narrow: bool = false,
    alias: AliasKind = .disjoint,
    fault_zero: bool = false,
    full: bool = false,
};

pub const FpCase = struct {
    n: u32,
    passes: u32 = 1,
    mode: FpMode = .vector_clamp,
    alias: AliasKind = .disjoint,
    traps: bool = false,
    cancel: bool = false,
    full: bool = false,
};

pub const CallCase = struct {
    n: u32,
    passes: u32 = 1,
    mode: CallMode = .pure_hoist,
    fault_zero: bool = false,
    full: bool = false,
};

pub const Case = union(enum) {
    int_pipe: IntCase,
    fp_blend: FpCase,
    cross_call: CallCase,
};

pub const mixed_names = [_][]const u8{
    "int-tails",
    "int-narrow-simd",
    "int-wide-wrap",
    "int-alias-inplace",
    "int-alias-overlap1",
    "int-alias-overlap3",
    "int-recurrence",
    "int-floordiv-const7",
    "int-floordiv-array",
    "int-floordiv-fault",
    "fp-ieee-traps",
    "fp-cancel-order",
    "fp-select-alias",
    "call-stateful",
    "call-stateful-fault",
    "call-callback",
};

pub const modes: usize = 60 + mixed_names.len;

pub fn anchor(j: usize, lo: u32, hi: u32) u32 {
    const span: u64 = hi - lo;
    const k: u64 = @min(@as(u64, 9), span);
    return lo + @as(u32, @intCast((span / k) * j + ((span % k) * j) / k));
}

pub fn make(index: usize, seed: u32) Case {
    _ = seed;
    if (index < 10) return .{ .int_pipe = .{ .n = anchor(index, 0, 262144), .passes = 1, .mode = .affine } };
    if (index < 10 + mixed_names.len) return switch (index - 10) {
        0 => .{ .int_pipe = .{ .n = 17, .passes = 2, .mode = .affine, .full = true } },
        1 => .{ .int_pipe = .{ .n = 65536, .passes = 2, .mode = .affine, .narrow = true } },
        2 => .{ .int_pipe = .{ .n = 65536, .passes = 2, .mode = .affine, .narrow = false } },
        3 => .{ .int_pipe = .{ .n = 65536, .passes = 4, .mode = .affine, .alias = .inplace } },
        4 => .{ .int_pipe = .{ .n = 32768, .passes = 2, .mode = .affine, .alias = .forward1, .full = true } },
        5 => .{ .int_pipe = .{ .n = 32768, .passes = 2, .mode = .affine, .alias = .forward3, .full = true } },
        6 => .{ .int_pipe = .{ .n = 65536, .passes = 2, .mode = .recurrence } },
        7 => .{ .int_pipe = .{ .n = 131072, .passes = 1, .mode = .floordiv, .div_kind = .const7 } },
        8 => .{ .int_pipe = .{ .n = 65536, .passes = 1, .mode = .floordiv, .div_kind = .array } },
        9 => .{ .int_pipe = .{ .n = 1024, .passes = 1, .mode = .floordiv, .div_kind = .array, .fault_zero = true, .full = true } },
        10 => .{ .fp_blend = .{ .n = 512, .passes = 1, .mode = .vector_clamp, .traps = true, .full = true } },
        11 => .{ .fp_blend = .{ .n = 16384, .passes = 1, .mode = .ordered_sum, .cancel = true, .full = true } },
        12 => .{ .fp_blend = .{ .n = 65536, .passes = 2, .mode = .select, .alias = .inplace, .traps = true } },
        13 => .{ .cross_call = .{ .n = 16384, .passes = 4, .mode = .stateful_effect } },
        14 => .{ .cross_call = .{ .n = 1024, .passes = 2, .mode = .stateful_effect, .fault_zero = true, .full = true } },
        15 => .{ .cross_call = .{ .n = 16384, .passes = 2, .mode = .callback } },
        else => unreachable,
    };
    const rest = index - (10 + mixed_names.len);
    if (rest < 10) return .{ .int_pipe = .{ .n = anchor(rest, 0, 131072), .passes = 1, .mode = .floordiv, .div_kind = .invariant } };
    if (rest < 20) return .{ .fp_blend = .{ .n = anchor(rest - 10, 0, 262144), .passes = 1, .mode = .vector_clamp } };
    if (rest < 30) return .{ .fp_blend = .{ .n = anchor(rest - 20, 0, 131072), .passes = 1, .mode = .ordered_sum } };
    if (rest < 40) return .{ .cross_call = .{ .n = anchor(rest - 30, 0, 65536), .passes = 1, .mode = .pure_hoist } };
    if (rest < 50) return .{ .cross_call = .{ .n = 2048, .passes = anchor(rest - 40, 1, 64), .mode = .pure_hoist } };
    unreachable;
}

pub const SplitMix = struct {
    state: u64,

    pub fn init(seed: u32, salt: u64) SplitMix {
        return .{ .state = (@as(u64, seed) *% 0x9e3779b97f4a7c15) ^ salt ^ 0xd1b54a32d192ed03 };
    }

    pub fn next(self: *SplitMix) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    pub fn signed(self: *SplitMix) i64 {
        return @bitCast(self.next());
    }

    pub fn rangeI64(self: *SplitMix, lo: i64, hi: i64) i64 {
        const span: u64 = @intCast(@as(i128, hi) - @as(i128, lo) + 1);
        return lo + @as(i64, @intCast(self.next() % span));
    }

    pub fn unitFloat(self: *SplitMix) f64 {
        const mant = self.next() >> 11;
        return (@as(f64, @floatFromInt(mant)) * 0x1p-52) - 1.0;
    }
};

pub fn aliasExtra(a: AliasKind) u32 {
    return switch (a) {
        .disjoint, .inplace => 0,
        .forward1, .backward1 => 1,
        .forward3 => 3,
    };
}

pub fn fillInt(c: IntCase, seed: u32, mode_idx: usize, src_buf: []i64, aux_buf: []i64) LoopIntIn {
    var rng = SplitMix.init(seed, 0x1001 + mode_idx * 97);
    const total = c.n + aliasExtra(c.alias);
    for (0..total) |i| {
        if (c.mode == .affine and c.narrow) {
            src_buf[i] = rng.rangeI64(-1_000_000_000, 1_000_000_000);
        } else if (c.mode == .affine and !c.narrow and i % 16 == 0) {
            src_buf[i] = switch ((i / 16) % 4) {
                0 => std.math.minInt(i64),
                1 => std.math.maxInt(i64),
                2 => @as(i64, 1) << 40,
                else => -(@as(i64, 1) << 41),
            };
        } else if (c.mode == .floordiv and i % 32 == 0) {
            src_buf[i] = switch ((i / 32) % 4) {
                0 => std.math.minInt(i64),
                1 => std.math.maxInt(i64),
                2 => -1,
                else => 0,
            };
        } else {
            src_buf[i] = rng.signed();
        }
    }
    if (c.mode == .floordiv and c.div_kind == .array) {
        for (0..c.n) |i| {
            var d = rng.rangeI64(-97, 97);
            if (d == 0) d = -13;
            if (i % 32 == 0) d = -1; // hits INT64_MIN / -1 wrap
            aux_buf[i] = d;
        }
        if (c.fault_zero and c.n > 0) {
            const zpos: usize = (c.n / 2) + (@as(usize, seed) % @max(@as(usize, 1), c.n / 4));
            aux_buf[zpos] = 0;
        }
    }
    const mul: i64 = if (c.narrow)
        rng.rangeI64(-30000, 30000) | 1
    else
        rng.signed() | 1;
    const add: i64 = rng.signed();
    var divisor: i64 = rng.rangeI64(-63, 63);
    if (divisor == 0) divisor = 17;
    if (c.mode == .recurrence) {
        divisor = rng.rangeI64(3, 997);
        if ((seed & 1) != 0) divisor = -divisor;
    }
    const lo: i64 = -500;
    const hi: i64 = 500;
    return .{
        .mul = mul,
        .add = add,
        .divisor = divisor,
        .clamp_lo = lo,
        .clamp_hi = hi,
        .init_acc = rng.rangeI64(-1000, 1000),
        .n = c.n,
        .passes = c.passes,
        .mode = @backingInt(c.mode),
        .div_kind = if (c.mode == .affine) @intFromBool(c.narrow) else @backingInt(c.div_kind),
    };
}

pub fn fillFp(c: FpCase, seed: u32, mode_idx: usize, a_buf: []f64, b_buf: []f64, c_buf: []f64) LoopFpIn {
    var rng = SplitMix.init(seed, 0x2002 + mode_idx * 131);
    const total = c.n + aliasExtra(c.alias);
    const alpha: f64 = if (c.traps) (1.0 - 0x1p-27) else 1.25 + rng.unitFloat() * 0.5;
    const beta: f64 = if (c.traps) 0.5 else 0.75 + rng.unitFloat() * 0.25;
    const lo: f64 = if (c.traps) 0.0 else -1.5;
    const hi: f64 = if (c.traps) -0.0 else 1.5;
    for (0..total) |i| {
        a_buf[i] = rng.unitFloat() * 4.0;
    }
    for (0..c.n) |i| {
        b_buf[i] = rng.unitFloat() * 2.0;
        c_buf[i] = rng.unitFloat() * 2.0;
    }
    if (c.traps and c.n >= 16) {
        // Adversarial FMA-contraction (0.5 vs 0.5-2^-54 inside [0, 2]), -0.0/+0.0, NaN payload, and subnormal traps
        a_buf[0] = 1.0 + 0x1p-27;
        b_buf[0] = -0.5;
        c_buf[0] = 0.0;
        a_buf[1] = -0.0;
        b_buf[1] = -0.0;
        c_buf[1] = 0.0;
        a_buf[2] = 0.0;
        b_buf[2] = 0.0;
        c_buf[2] = -0.0;
        a_buf[3] = @bitCast(@as(u64, 0x7ff8_0000_0000_0000));
        b_buf[3] = 2.5;
        c_buf[3] = 1.25;
        a_buf[4] = 1.5;
        b_buf[4] = @bitCast(@as(u64, 0x7ff8_0000_0000_0000));
        c_buf[4] = 0.5;
        a_buf[5] = @bitCast(@as(u64, 0x0000_0000_0000_0001)); // min subnormal
        b_buf[5] = -0.0;
        c_buf[5] = 0.0;
        a_buf[6] = std.math.inf(f64);
        b_buf[6] = -1.0;
        c_buf[6] = 0.0;
        a_buf[7] = -std.math.inf(f64);
        b_buf[7] = 1.0;
        c_buf[7] = 0.0;
    }
    if (c.cancel and c.n >= 8) {
        // Element 0 embeds exact FMA divergence (0.5 vs 0.5 - 2^-54 at acc = 0.0);
        // elements 4..n-1 embed strict left-to-right cancellation (+2^54, +1, -2^54, +1)
        // where left-to-right adds 1.0 per 4-tuple while any 2/4-lane reassociation adds 2.0!
        for (0..c.n) |i| {
            a_buf[i] = 0.0;
            c_buf[i] = 0.0;
            b_buf[i] = if (i < 4) 0.0 else switch (i & 3) {
                0 => 0x1p54,
                1 => 1.0,
                2 => -0x1p54,
                else => 1.0,
            };
        }
        a_buf[0] = 1.0 + 0x1p-27;
        b_buf[0] = -0.5;
        c_buf[0] = 0.0;
    }
    return .{
        .alpha = if (c.cancel) (1.0 - 0x1p-27) else alpha,
        .beta = if (c.cancel) 0.0 else beta,
        .lo = if (c.traps and c.mode == .vector_clamp) 0.0 else lo,
        .hi = if (c.traps and c.mode == .vector_clamp) 2.0 else hi,
        .init_sum = 0.0,
        .n = c.n,
        .passes = c.passes,
        .mode = @backingInt(c.mode),
        .pad = 0,
    };
}

pub fn fillCall(c: CallCase, seed: u32, mode_idx: usize, recs: []LoopRecord, params: *LoopParams, state: *LoopState) LoopCallIn {
    var rng = SplitMix.init(seed, 0x3003 + mode_idx * 157);
    var divisor: i64 = if (c.fault_zero) 3 else rng.rangeI64(5, 89);
    if (!c.fault_zero and (seed & 2) != 0) divisor = -divisor;
    params.* = .{
        .scale = rng.rangeI64(-19, 19) | 1,
        .bias = rng.rangeI64(-500, 500),
        .divisor = divisor,
        .clamp_lo = -100_000,
        .clamp_hi = 100_000,
        .gain = 0.875 + rng.unitFloat() * 0.25,
    };
    state.* = .{
        .acc = rng.rangeI64(-1000, 1000),
        .count = 0,
        .wsum = 0.0,
        .events = 0,
    };
    for (0..c.n) |i| {
        const tag: u32 = @intCast(rng.next() & 3);
        var flags: u32 = 0;
        if (c.mode == .stateful_effect) {
            if (i % 7 == 3) flags |= 1;
            if (c.fault_zero and i >= c.n / 3 and i < c.n / 3 + 5) {
                // flags bits [3:2] = 0 -> divisor += (0 - 1) = -1, stepping 3 -> 0!
                flags |= 2;
            }
        }
        recs[i] = .{
            .key = rng.rangeI64(-50_000, 50_000),
            .val = rng.rangeI64(-50_000, 50_000),
            .weight = rng.unitFloat() * 10.0,
            .tag = if (c.fault_zero and i > c.n / 3 + 5) 1 else tag,
            .flags = flags,
        };
    }
    return .{
        .recs = if (c.n > 0) recs.ptr else null,
        .params = params,
        .state = state,
        .callback = null,
        .n = c.n,
        .passes = c.passes,
        .mode = @backingInt(c.mode),
        .pad = 0,
    };
}

test "region count and endpoint sweeps match coverage plan" {
    try std.testing.expectEqual(@as(usize, 76), modes);
    try std.testing.expectEqual(@as(u32, 0), make(0, 1).int_pipe.n);
    try std.testing.expectEqual(@as(u32, 262144), make(9, 1).int_pipe.n);
    try std.testing.expectEqual(@as(u32, 0), make(26, 1).int_pipe.n);
    try std.testing.expectEqual(@as(u32, 131072), make(35, 1).int_pipe.n);
    try std.testing.expectEqual(@as(u32, 0), make(36, 1).fp_blend.n);
    try std.testing.expectEqual(@as(u32, 262144), make(45, 1).fp_blend.n);
    try std.testing.expectEqual(@as(u32, 0), make(46, 1).fp_blend.n);
    try std.testing.expectEqual(@as(u32, 131072), make(55, 1).fp_blend.n);
    try std.testing.expectEqual(@as(u32, 0), make(56, 1).cross_call.n);
    try std.testing.expectEqual(@as(u32, 65536), make(65, 1).cross_call.n);
    try std.testing.expectEqual(@as(u32, 1), make(66, 1).cross_call.passes);
    try std.testing.expectEqual(@as(u32, 64), make(75, 1).cross_call.passes);
}
