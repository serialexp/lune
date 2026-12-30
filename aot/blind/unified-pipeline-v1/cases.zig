const std = @import("std");

pub const Status = enum(u32) {
    ok = 0,
    bad_args = 1,
    oom = 2,
    key_nil = 3,
    key_nan = 4,
    div_zero = 5,
    depth_limit = 6,
    bad_handler = 7,
};

pub const Tag = enum(u64) {
    nil = 0,
    i64 = 1,
    f64 = 2,
    boolean = 3,
    str = 4,
    _,
};

pub const UpVal = extern struct {
    bits: u64 = 0,
    tag: Tag = .nil,

    pub fn int(v: i64) UpVal {
        return .{ .bits = @bitCast(v), .tag = .i64 };
    }
    pub fn float(v: f64) UpVal {
        return .{ .bits = @bitCast(v), .tag = .f64 };
    }
    pub fn boolean(b: bool) UpVal {
        return .{ .bits = @intFromBool(b), .tag = .boolean };
    }
    pub fn str(id: u64) UpVal {
        return .{ .bits = id, .tag = .str };
    }
};

pub const UpRecOp = extern struct {
    kind: u32 = 0,
    id: u32 = 0,
    field: u32 = 0,
    aux: u32 = 0,
    ival: i64 = 0,
    fval: f64 = 0.0,
};

pub const UpRecordIn = extern struct {
    ops: ?[*]const UpRecOp = null,
    count: u32 = 0,
    max_recs: u32 = 1,
    cells: u32 = 1,
    rounds: u32 = 1,
};

pub const UpRecordOut = extern struct {
    present_hash: u64 = 0,
    absent_count: u64 = 0,
    alias_hits: u64 = 0,
    cell_digest: u64 = 0,
    live_recs: u32 = 0,
    completed: u32 = 0,
};

pub const UpTblOp = extern struct {
    target: u32 = 0,
    action: u32 = 0,
    key: UpVal = .{},
    value: UpVal = .{},
};

pub const UpTblObs = extern struct {
    value: UpVal = .{},
    status: u64 = 0,
};

pub const UpTableIn = extern struct {
    ops: ?[*]const UpTblOp = null,
    obs: ?[*]UpTblObs = null,
    count: u32 = 0,
    tables: u32 = 1,
};

pub const UpArrayIn = extern struct {
    src: ?[*]const f64 = null,
    aux: ?[*]const f64 = null,
    dst: ?[*]f64 = null,
    n: u32 = 0,
    passes: u32 = 1,
    mode: u32 = 0,
    pad: u32 = 0,
    alpha: f64 = 1.0,
    beta: f64 = 1.0,
    gamma: f64 = 0.0,
    lo: f64 = -1e9,
    hi: f64 = 1e9,
    init_acc: f64 = 0.0,
};

pub const UpArrayOut = extern struct {
    ordered_acc: f64 = 0.0,
    bit_sum: u64 = 0,
    bit_xor: u64 = 0,
    count: u64 = 0,
};

pub const UpNumericIn = extern struct {
    xs: ?[*]const f64 = null,
    ys: ?[*]const f64 = null,
    ia: ?[*]const i64 = null,
    ib: ?[*]const i64 = null,
    dst_f: ?[*]f64 = null,
    dst_i: ?[*]i64 = null,
    n: u32 = 0,
    mode: u32 = 0,
};

pub const UpNumericOut = extern struct {
    hash_f: u64 = 0,
    hash_i: u64 = 0,
    exact_int_count: u64 = 0,
    completed: u32 = 0,
    pad: u32 = 0,
};

pub const UpComposedIn = extern struct {
    rounds: u32 = 0,
    n: u32 = 0,
    depth_limit: u32 = 64,
    req_depth: u32 = 0,
    seed: u32 = 0,
    fault: u32 = 0,
};

pub const UpComposedOut = extern struct {
    digest_a: u64 = 0,
    digest_b: u64 = 0,
    digest_c: u64 = 0,
    digest_d: u64 = 0,
    border_sum: u64 = 0,
    rec_fold: u64 = 0,
};

pub const Header = extern struct {
    kind: u32 = 0,
    w: [7]u32 = .{ 0, 0, 0, 0, 0, 0, 0 },
    f: [6]f64 = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 },
};

comptime {
    if (@sizeOf(UpVal) != 16 or @sizeOf(UpRecOp) != 32 or @sizeOf(UpRecordIn) != 24 or
        @sizeOf(UpRecordOut) != 40 or @sizeOf(UpTblOp) != 40 or @sizeOf(UpTblObs) != 24 or
        @sizeOf(UpTableIn) != 24 or @sizeOf(UpArrayIn) != 88 or @sizeOf(UpArrayOut) != 32 or
        @sizeOf(UpNumericIn) != 56 or @sizeOf(UpNumericOut) != 32 or @sizeOf(UpComposedIn) != 24 or
        @sizeOf(UpComposedOut) != 48 or @sizeOf(Header) != 80)
        @compileError("C ABI size mismatch");
}

pub const RecPattern = enum { sweep, optional_edges, alias_growth, handler_fault, churn_rounds };
pub const RecSpec = struct {
    recs: u32,
    cells: u32 = 8,
    rounds: u32 = 1,
    pattern: RecPattern = .sweep,

    pub fn opCount(self: RecSpec) u32 {
        return switch (self.pattern) {
            .sweep => if (self.recs == 0) 0 else self.recs * 3,
            .optional_edges => 64 * 4,
            .alias_growth => 4096 * 3 + 512,
            .handler_fault => 64 * 2 + 1,
            .churn_rounds => self.recs * 2,
        };
    }

    pub fn maxRecs(self: RecSpec) u32 {
        return switch (self.pattern) {
            .sweep => @max(self.recs, 1),
            .optional_edges => 64,
            .alias_growth => 4096,
            .handler_fault => 64,
            .churn_rounds => @max(self.recs, 1),
        };
    }
};

pub const TblPattern = enum { sweep, edges, border_hole1, border_deletes, churn_waves, multi16 };
pub const TblSpec = struct {
    width: u32,
    tables: u32 = 2,
    pattern: TblPattern = .sweep,
    full: bool = false,

    pub fn opCount(self: TblSpec) u32 {
        return switch (self.pattern) {
            .sweep => if (self.width == 0) 0 else self.width * 3 + 8,
            .edges => @as(u32, edge_tbl_ops.len) + 20,
            .border_hole1 => 80 + 256 + 1024 + 4 + 32,
            .border_deletes => 512 + 4 + 112 + 80 + 512 + 24,
            .churn_waves => 256 * 48 * 3 + 16,
            .multi16 => 16 * 128 * 3 + 32,
        };
    }
};

pub const ArrSpec = struct {
    n: u32,
    passes: u32 = 2,
    mode: u32 = 0,
    alias_kind: u32 = 0, // 0=disjoint, 1=inplace, 2=fwd+1, 3=fwd+3, 4=bwd-1
    cancel: bool = false,

    pub fn extra(self: ArrSpec) u32 {
        return switch (self.alias_kind) {
            2, 4 => 1,
            3 => 3,
            else => 0,
        };
    }
};

pub const NumPattern = enum { pow_frac, pow_specials, pow_int_fast, int_sar_floor, div_zero };
pub const NumSpec = struct {
    n: u32,
    mode: u32,
    pattern: NumPattern,
};

pub const Case = union(enum) {
    rec: RecSpec,
    tbl: TblSpec,
    arr: ArrSpec,
    num: NumSpec,
    composed: UpComposedIn,
};

pub const mixed_names = [_][]const u8{
    "rec-optional-edges",
    "rec-alias-growth",
    "rec-handler-fault",
    "rec-churn-rounds",
    "tbl-edges",
    "tbl-border-hole1",
    "tbl-border-deletes",
    "tbl-churn-waves",
    "tbl-multi-16",
    "arr-alias-fwd1",
    "arr-alias-fwd3",
    "arr-ordered-cancel",
    "arr-backward-alias",
    "num-pow-specials",
    "num-pow-int-fast",
    "num-int-sar-floor",
    "num-div-zero",
    "composed-full",
    "composed-depth-fault",
    "composed-key-fault",
};

pub const modes: usize = 50 + mixed_names.len;

fn sample(anchor: usize, high: u32) u32 {
    return @as(u32, @intCast(anchor)) * high / 9;
}

pub fn make(index: usize, seed: u32) Case {
    if (index < 10) return .{ .rec = .{ .recs = sample(index, 16384), .cells = 8, .rounds = 1 } };
    if (index < 10 + mixed_names.len) return switch (index - 10) {
        0 => .{ .rec = .{ .recs = 64, .cells = 4, .rounds = 2, .pattern = .optional_edges } },
        1 => .{ .rec = .{ .recs = 4096, .cells = 16, .rounds = 1, .pattern = .alias_growth } },
        2 => .{ .rec = .{ .recs = 64, .cells = 4, .rounds = 1, .pattern = .handler_fault } },
        3 => .{ .rec = .{ .recs = 2048, .cells = 8, .rounds = 16, .pattern = .churn_rounds } },
        4 => .{ .tbl = .{ .width = 32, .tables = 2, .pattern = .edges, .full = true } },
        5 => .{ .tbl = .{ .width = 1024, .tables = 4, .pattern = .border_hole1, .full = true } },
        6 => .{ .tbl = .{ .width = 512, .tables = 3, .pattern = .border_deletes, .full = true } },
        7 => .{ .tbl = .{ .width = 48, .tables = 2, .pattern = .churn_waves } },
        8 => .{ .tbl = .{ .width = 128, .tables = 16, .pattern = .multi16 } },
        9 => .{ .arr = .{ .n = 16384, .passes = 4, .mode = 0, .alias_kind = 2 } },
        10 => .{ .arr = .{ .n = 16384, .passes = 4, .mode = 0, .alias_kind = 3 } },
        11 => .{ .arr = .{ .n = 16384, .passes = 2, .mode = 1, .alias_kind = 0, .cancel = true } },
        12 => .{ .arr = .{ .n = 16384, .passes = 4, .mode = 2, .alias_kind = 4 } },
        13 => .{ .num = .{ .n = 64, .mode = 0, .pattern = .pow_specials } },
        14 => .{ .num = .{ .n = 32768, .mode = 0, .pattern = .pow_int_fast } },
        15 => .{ .num = .{ .n = 16384, .mode = 2, .pattern = .int_sar_floor } },
        16 => .{ .num = .{ .n = 128, .mode = 2, .pattern = .div_zero } },
        17 => .{ .composed = .{ .rounds = 16, .n = 1024, .depth_limit = 64, .req_depth = 48, .seed = seed, .fault = 0 } },
        18 => .{ .composed = .{ .rounds = 8, .n = 256, .depth_limit = 128, .req_depth = 129, .seed = seed, .fault = 0 } },
        19 => .{ .composed = .{ .rounds = 4, .n = 256, .depth_limit = 32, .req_depth = 16, .seed = seed, .fault = 1 + (seed & 1) } },
        else => unreachable,
    };
    const i = index - 10 - mixed_names.len;
    return switch (i / 10) {
        0 => .{ .tbl = .{ .width = sample(i % 10, 32768), .tables = 2, .pattern = .sweep } },
        1 => .{ .arr = .{ .n = sample(i % 10, 131072), .passes = 2, .mode = 0, .alias_kind = 0 } },
        2 => .{ .num = .{ .n = sample(i % 10, 32768), .mode = 1, .pattern = .pow_frac } },
        3 => .{ .composed = .{ .rounds = sample(i % 10, 128), .n = 256, .depth_limit = 64, .req_depth = 24, .seed = seed, .fault = 0 } },
        else => unreachable,
    };
}

fn nextRng(state: *u64) u64 {
    state.* = state.* *% 6364136223846793005 +% 1442695040888963407;
    return state.*;
}

pub fn fillRec(spec: RecSpec, seed: u32, ops: []UpRecOp) void {
    var st: u64 = @as(u64, seed) ^ 0x1234_5678_9abc_def0;
    var k: usize = 0;
    switch (spec.pattern) {
        .sweep => {
            for (0..spec.recs) |_| {
                const r = nextRng(&st);
                ops[k] = .{
                    .kind = 0,
                    .field = @intCast((r & 0xFFFF)),
                    .ival = @bitCast(r),
                    .fval = @as(f64, @floatFromInt(@as(i32, @intCast(r & 511)) - 256)) * 0.25,
                };
                k += 1;
            }
            for (0..spec.recs) |j| {
                const r = nextRng(&st);
                if ((j & 3) == 0) {
                    ops[k] = .{ .kind = 1, .id = @intCast(j), .field = @intCast(r & 7), .ival = @bitCast(r ^ 0x5555) };
                } else if ((j & 3) == 1) {
                    ops[k] = .{ .kind = 2, .id = @intCast(j), .field = @intCast(8 + (r & 7)), .fval = @as(f64, @floatFromInt(@as(i32, @intCast(j & 255)) - 128)) * 0.125 };
                } else if ((j & 3) == 2) {
                    ops[k] = .{ .kind = 3, .id = @intCast(j), .field = @intCast(r & 15) };
                } else {
                    const aux_r: u32 = @intCast((j ^ 1) % spec.recs);
                    const cell: u32 = @intCast((r >> 8) % spec.cells);
                    ops[k] = .{ .kind = 4, .id = @intCast(j), .field = @intCast((j >> 2) & 3), .aux = aux_r | (cell << 16) };
                }
                k += 1;
            }
            for (0..spec.recs) |j| {
                const aux_r: u32 = if ((j & 3) == 0) @intCast(j) else @intCast((j * 7 + 3) % spec.recs);
                const cell: u32 = @intCast(j % spec.cells);
                ops[k] = .{ .kind = 4, .id = @intCast(j), .field = @intCast(j & 3), .aux = aux_r | (cell << 16) };
                k += 1;
            }
        },
        .optional_edges => {
            for (0..64) |j| {
                const mask: u32 = if (j == 0) 0 else if (j == 1) 0xFFFF else @intCast((j * 1009 + seed) & 0xFFFF);
                ops[k] = .{
                    .kind = 0,
                    .field = mask,
                    .ival = if (j == 2) std.math.minInt(i64) else @as(i64, @intCast(j)) * -13,
                    .fval = if (j == 3) -0.0 else if (j == 4) @bitCast(@as(u64, 0x7ff8000000000000)) else @as(f64, @floatFromInt(j)) * 0.5,
                };
                k += 1;
            }
            for (0..64) |j| {
                ops[k] = .{ .kind = 3, .id = @intCast(j), .field = @intCast(j & 15) };
                k += 1;
            }
            for (0..64) |j| {
                const fval: f64 = if (j == 5) -0.0 else @as(f64, @floatFromInt(@as(i32, @intCast(j)) - 32)) * 0.25;
                ops[k] = .{ .kind = 2, .id = @intCast(j), .field = @intCast(8 + (j & 7)), .fval = fval };
                k += 1;
            }
            for (0..64) |j| {
                const cell: u32 = @intCast(j & 3);
                const aux_r: u32 = if ((j & 1) == 0) @intCast(j) else @intCast((j + 17) & 63);
                ops[k] = .{ .kind = 4, .id = @intCast(j), .field = @intCast(j & 3), .aux = aux_r | (cell << 16) };
                k += 1;
            }
        },
        .alias_growth => {
            // Create 4096 records across multiple growth boundaries while mutating early handles 0..15!
            for (0..4096) |j| {
                ops[k] = .{
                    .kind = 0,
                    .field = @intCast(((j * 37 + seed) & 0xFFFF) | 0x0101),
                    .ival = @as(i64, @intCast(j)) * 11 - @as(i64, seed),
                    .fval = @as(f64, @floatFromInt(@as(i32, @intCast(j & 127)) - 64)) * 0.25,
                };
                k += 1;
                const early: u32 = @intCast(j & 15);
                const cell: u32 = @intCast(j & 15);
                if (early <= j) {
                    ops[k] = .{ .kind = 4, .id = early, .field = @intCast(j & 3), .aux = early | (cell << 16) };
                } else {
                    ops[k] = .{ .kind = 4, .id = @intCast(j), .field = 0, .aux = @intCast(j) };
                }
                k += 1;
                ops[k] = .{ .kind = 1, .id = @intCast(j), .field = @intCast(j & 7), .ival = @as(i64, @intCast(j)) * 3 + 1 };
                k += 1;
            }
            for (0..512) |j| {
                const id: u32 = @intCast((j * 7) & 4095);
                const aux_r: u32 = @intCast(j & 15);
                const cell: u32 = @intCast(j & 15);
                ops[k] = .{ .kind = 4, .id = id, .field = 3, .aux = aux_r | (cell << 16) };
                k += 1;
            }
        },
        .handler_fault => {
            for (0..64) |j| {
                ops[k] = .{ .kind = 0, .field = 0xFFFF, .ival = @intCast(j), .fval = @floatFromInt(j) };
                k += 1;
            }
            for (0..64) |j| {
                ops[k] = .{ .kind = 4, .id = @intCast(j), .field = @intCast(j & 3), .aux = @intCast(j) };
                k += 1;
            }
            ops[k] = .{ .kind = 4, .id = 17, .field = 4, .aux = 17 };
            k += 1;
        },
        .churn_rounds => {
            for (0..spec.recs) |j| {
                ops[k] = .{
                    .kind = 0,
                    .field = @intCast(((j * 53 + seed) & 0xFFFF)),
                    .ival = @as(i64, @intCast(j)) * 7,
                    .fval = @as(f64, @floatFromInt(j & 63)) * 0.5,
                };
                k += 1;
            }
            for (0..spec.recs) |j| {
                const cell: u32 = @intCast(j % spec.cells);
                ops[k] = .{ .kind = 4, .id = @intCast(j), .field = @intCast(j & 3), .aux = @as(u32, @intCast(j)) | (cell << 16) };
                k += 1;
            }
        },
    }
    std.debug.assert(k == ops.len);
}

fn tPut(target: u32, key: UpVal, val: UpVal) UpTblOp {
    return .{ .target = target, .action = 1, .key = key, .value = val };
}
fn tGet(target: u32, key: UpVal) UpTblOp {
    return .{ .target = target, .action = 0, .key = key };
}
fn tBorder(target: u32) UpTblOp {
    return .{ .target = target, .action = 2 };
}

const nan_val = UpVal{ .bits = 0x7ff8000000000000, .tag = .f64 };
const edge_tbl_ops = [_]UpTblOp{
    tPut(0, .{}, .{}),
    tGet(0, .{}),
    tPut(0, nan_val, .{}),
    tGet(0, nan_val),
    tPut(0, .{}, UpVal.int(11)),
    tPut(0, nan_val, UpVal.int(12)),
    tPut(0, UpVal.float(-0.0), UpVal.int(13)),
    tGet(0, UpVal.int(0)),
    tPut(0, UpVal.int(3), UpVal.float(-0.0)),
    tGet(0, UpVal.float(3.0)),
    tPut(0, UpVal.float(0x1p63), UpVal.int(14)),
    tPut(0, UpVal.float(-0x1p63), UpVal.int(15)),
    tGet(0, UpVal.int(std.math.minInt(i64))),
    tGet(0, UpVal.float(0x1p63)),
    tGet(0, UpVal.int(std.math.maxInt(i64))),
    tPut(0, UpVal.float(0x1p-1074), UpVal.int(16)),
    tGet(0, UpVal.float(0x1p-1074)),
    tPut(0, UpVal.float(std.math.inf(f64)), UpVal.int(17)),
    tPut(0, UpVal.float(-std.math.inf(f64)), UpVal.int(18)),
    tGet(0, UpVal.float(std.math.inf(f64))),
    tGet(0, UpVal.float(-std.math.inf(f64))),
    tPut(0, UpVal.boolean(false), UpVal.boolean(true)),
    tPut(0, UpVal.boolean(true), UpVal.str(99)),
    tGet(0, UpVal.boolean(false)),
    tGet(0, UpVal.boolean(true)),
    tPut(0, UpVal.str(7), UpVal.int(21)),
    tGet(0, UpVal.str(7)),
    tPut(0, UpVal.float(3.0), .{}),
    tGet(0, UpVal.int(3)),
    tBorder(0),
};

pub fn fillTbl(spec: TblSpec, seed: u32, ops: []UpTblOp) void {
    var k: usize = 0;
    switch (spec.pattern) {
        .sweep => {
            if (spec.width == 0) return;
            for (1..spec.width + 1) |i| {
                const key = switch (i & 3) {
                    0 => UpVal.int(@intCast(i)),
                    1 => UpVal.int(-4099 * @as(i64, @intCast(i)) - @as(i64, seed)),
                    2 => UpVal.float(@as(f64, @floatFromInt(i)) + 0.5),
                    else => UpVal.str(i ^ seed),
                };
                const val = switch ((i + seed) & 3) {
                    0 => UpVal.int(@as(i64, @intCast(i)) * 13 + seed),
                    1 => UpVal.float(@as(f64, @floatFromInt(i)) * 0.25),
                    2 => UpVal.boolean((i & 1) == 1),
                    else => UpVal.str(i * 3),
                };
                ops[k] = tPut(@intCast(i % spec.tables), key, val);
                k += 1;
            }
            for (1..spec.width + 1) |i| {
                const key = switch (i & 3) {
                    0 => UpVal.int(@intCast(i)),
                    1 => UpVal.int(-4099 * @as(i64, @intCast(i)) - @as(i64, seed)),
                    2 => UpVal.float(@as(f64, @floatFromInt(i)) + 0.5),
                    else => UpVal.str(i ^ seed),
                };
                ops[k] = tGet(@intCast(i % spec.tables), key);
                k += 1;
            }
            // Populate dense 1..min(width, 256) on table 0 and query border
            for (1..spec.width + 1) |i| {
                if (i <= 256) {
                    ops[k] = tPut(0, UpVal.int(@intCast(i)), UpVal.int(@intCast(i * 5)));
                } else {
                    ops[k] = tGet(0, UpVal.int(@intCast((i & 255) + 1)));
                }
                k += 1;
            }
            ops[k] = tBorder(0);
            k += 1;
            ops[k] = tBorder(if (spec.tables > 1) 1 else 0);
            k += 1;
            ops[k] = tPut(0, UpVal.int(1), .{});
            k += 1;
            ops[k] = tBorder(0);
            k += 1;
            ops[k] = tPut(0, UpVal.int(100000), UpVal.int(77));
            k += 1;
            ops[k] = tBorder(0);
            k += 1;
            ops[k] = tGet(0, UpVal.int(100000));
            k += 1;
            ops[k] = tGet(0, UpVal.int(1));
            k += 1;
        },
        .edges => {
            for (edge_tbl_ops) |op| {
                ops[k] = op;
                k += 1;
            }
            for (2..18) |i| {
                ops[k] = tPut(1, UpVal.int(@intCast(i)), UpVal.boolean(true));
                k += 1;
            }
            ops[k] = tBorder(1);
            k += 1;
            ops[k] = tGet(1, UpVal.int(1));
            k += 1;
            ops[k] = tGet(1, UpVal.int(17));
            k += 1;
            ops[k] = tBorder(0);
            k += 1;
        },
        .border_hole1 => {
            // Table 0: 2..80 -> 80; Table 1: 2..256 -> 256; Table 2: 2..1024 -> 1024; Table 3: sparse {10,20,30} -> 0
            for (2..81) |i| {
                ops[k] = tPut(0, UpVal.int(@intCast(i)), UpVal.boolean(true));
                k += 1;
            }
            for (2..257) |i| {
                ops[k] = tPut(1, UpVal.int(@intCast(i)), UpVal.int(@intCast(i)));
                k += 1;
            }
            for (2..1025) |i| {
                ops[k] = tPut(2, UpVal.int(@intCast(i)), UpVal.int(@intCast(i ^ seed)));
                k += 1;
            }
            for ([_]i64{ 10, 20, 30 }) |key| {
                ops[k] = tPut(3, UpVal.int(key), UpVal.int(key));
                k += 1;
            }
            // Mixed non-positive / string keys must not affect border
            for (0..4) |t| {
                ops[k] = tPut(@intCast(t), UpVal.int(0), UpVal.int(999));
                k += 1;
                ops[k] = tPut(@intCast(t), UpVal.int(-7), UpVal.int(888));
                k += 1;
                ops[k] = tPut(@intCast(t), UpVal.str(t + 1), UpVal.int(777));
                k += 1;
                ops[k] = tBorder(@intCast(t));
                k += 1;
            }
            // Fill remaining exact slots up to opCount
            while (k < ops.len) : (k += 1) {
                const t: u32 = @intCast(k & 3);
                ops[k] = if ((k & 1) == 0) tGet(t, UpVal.int(1)) else tBorder(t);
            }
        },
        .border_deletes => {
            // Table 0: 1..512, delete interior holes 1, 5, 17, 33 -> border 512; delete 401..512 -> border 400; delete all -> 0
            for (1..513) |i| {
                ops[k] = tPut(0, UpVal.int(@intCast(i)), UpVal.int(@intCast(i)));
                k += 1;
            }
            ops[k] = tBorder(0);
            k += 1;
            for ([_]i64{ 1, 5, 17, 33 }) |h| {
                ops[k] = tPut(0, UpVal.int(h), .{});
                k += 1;
            }
            ops[k] = tBorder(0);
            k += 1;
            for (401..513) |i| {
                ops[k] = tPut(0, UpVal.int(@intCast(i)), .{});
                k += 1;
            }
            ops[k] = tBorder(0);
            k += 1;
            // Table 1: 1..80 + sparse key 100000 -> border 80
            for (1..81) |i| {
                ops[k] = tPut(1, UpVal.int(@intCast(i)), UpVal.int(@intCast(i)));
                k += 1;
            }
            ops[k] = tPut(1, UpVal.int(100000), UpVal.int(99));
            k += 1;
            ops[k] = tBorder(1);
            k += 1;
            // Clear table 0 completely -> border 0
            for (1..513) |i| {
                ops[k] = tPut(0, UpVal.int(@intCast(i)), .{});
                k += 1;
            }
            while (k < ops.len) : (k += 1) {
                ops[k] = if ((k & 1) == 0) tBorder(0) else tBorder(1);
            }
        },
        .churn_waves => {
            for (0..256) |w| {
                const base: i64 = @as(i64, @intCast(w)) * 64 + 1;
                for (0..48) |j| {
                    ops[k] = tPut(0, UpVal.int(base + @as(i64, @intCast(j))), UpVal.int(@intCast(w * 48 + j)));
                    k += 1;
                }
                for (0..48) |j| {
                    ops[k] = tGet(0, UpVal.int(base + @as(i64, @intCast(j))));
                    k += 1;
                }
                for (0..48) |j| {
                    ops[k] = tPut(0, UpVal.int(base + @as(i64, @intCast(j))), .{});
                    k += 1;
                }
            }
            while (k < ops.len) : (k += 1) {
                ops[k] = tBorder(0);
            }
        },
        .multi16 => {
            for (0..16) |t| {
                for (1..129) |i| {
                    ops[k] = tPut(@intCast(t), UpVal.int(@intCast(i)), UpVal.int(@as(i64, @intCast(t * 1000 + i))));
                    k += 1;
                }
                for (1..129) |i| {
                    const key = if ((i & 3) == 0) UpVal.int(-@as(i64, @intCast(i)) * 4099) else UpVal.int(@intCast(i));
                    ops[k] = tPut(@intCast(t), key, UpVal.int(@intCast(i * 7 + seed)));
                    k += 1;
                }
                for (1..129) |i| {
                    ops[k] = tGet(@intCast(t), UpVal.int(@intCast(i)));
                    k += 1;
                }
            }
            for (0..16) |t| {
                ops[k] = tBorder(@intCast(t));
                k += 1;
            }
            while (k < ops.len) : (k += 1) {
                ops[k] = tGet(@intCast(k & 15), UpVal.int(@intCast((k & 63) + 1)));
            }
        },
    }
    std.debug.assert(k == ops.len);
}

pub fn arrParams(spec: ArrSpec) [6]f64 {
    return if (spec.cancel)
        .{ 1.0, 1.0, 0.0, -1e18, 1e18, 1e16 }
    else
        .{ 1.375, -0.625, 0.25, -4096.0, 4096.0, 0.125 };
}

pub fn fillArr(spec: ArrSpec, seed: u32, src_pool: []f64, aux: []f64) void {
    var st: u64 = @as(u64, seed) ^ 0x55aa_55aa_1357_2468;
    for (src_pool, 0..) |*slot, i| {
        const r = nextRng(&st);
        if (spec.cancel) {
            slot.* = switch (i & 3) {
                0 => 1e16,
                1 => 1.0,
                2 => -1e16,
                else => if (i == 7) -0.0 else 0.125,
            };
        } else {
            slot.* = @as(f64, @floatFromInt(@as(i32, @intCast(r & 1023)) - 512)) * 0.0625;
        }
    }
    for (aux, 0..) |*slot, i| {
        const r = nextRng(&st);
        if (spec.cancel) {
            slot.* = if (i == 11) -0.0 else 0.0;
        } else {
            slot.* = @as(f64, @floatFromInt(@as(i32, @intCast(r & 511)) - 256)) * 0.0625;
        }
    }
    if (src_pool.len > 5 and !spec.cancel) {
        src_pool[3] = -0.0;
        aux[3] = -0.0;
    }
}

pub fn fillNumPow(spec: NumSpec, seed: u32, xs: []f64, ys: []f64) void {
    @setFloatMode(.strict);
    var st: u64 = @as(u64, seed) ^ 0x9e37_79b1_85eb_ca87;
    switch (spec.pattern) {
        .pow_specials => {
            const qnan: f64 = @bitCast(@as(u64, 0x7ff8000000000000));
            const pinf = std.math.inf(f64);
            const ninf = -std.math.inf(f64);
            const pairs = [_][2]f64{
                .{ 0.0, 0.0 },        .{ -0.0, -0.0 },       .{ qnan, 0.0 },       .{ pinf, -0.0 },
                .{ 1.0, qnan },       .{ 1.0, pinf },        .{ 1.0, ninf },       .{ 1.0, -7.5 },
                .{ qnan, 1.0 },       .{ qnan, 2.5 },        .{ 3.5, qnan },       .{ -0.0, 1.0 },
                .{ -5.25, 1.0 },      .{ pinf, 1.0 },        .{ ninf, 1.0 },       .{ 0.0, -3.0 },
                .{ -0.0, -3.0 },      .{ 0.0, -2.0 },        .{ -0.0, -2.0 },      .{ -0.0, -2.5 },
                .{ 0.0, 3.0 },        .{ -0.0, 3.0 },        .{ -0.0, 2.0 },       .{ -0.0, 2.5 },
                .{ -1.0, pinf },      .{ -1.0, ninf },       .{ 2.0, pinf },       .{ 2.0, ninf },
                .{ 0.5, pinf },       .{ 0.5, ninf },        .{ -0.5, pinf },      .{ -2.0, ninf },
                .{ pinf, 2.0 },       .{ pinf, -2.0 },       .{ ninf, 3.0 },       .{ ninf, 2.0 },
                .{ ninf, -3.0 },      .{ ninf, -2.0 },       .{ -2.0, 0.5 },       .{ -3.0, -1.5 },
                .{ 4.0, 0.5 },        .{ 9.0, -0.5 },        .{ 0.25, 0.5 },       .{ 0.25, -0.5 },
                .{ 2.0, 10.0 },       .{ 2.0, -10.0 },       .{ -2.0, 3.0 },       .{ -2.0, 4.0 },
                .{ -2.0, -3.0 },      .{ 3.0, 5.0 },         .{ 3.0, -3.0 },       .{ 1.5, 4.0 },
                .{ 1.5, -2.0 },       .{ 1e200, 3.0 },       .{ -1e200, 3.0 },     .{ -1e200, 2.0 },
                .{ 1e-200, 3.0 },     .{ -1e-200, 3.0 },     .{ -1e-200, 2.0 },    .{ 2.0, 1023.0 },
                .{ 2.0, -1022.0 },    .{ 2.0, -1074.0 },     .{ 0.5, 1022.0 },     .{ 1.25, 8.0 },
            };
            for (0..xs.len) |i| {
                const p = pairs[i % pairs.len];
                xs[i] = p[0];
                ys[i] = p[1];
            }
        },
        .pow_int_fast => {
            const bases = [_]f64{ 0.5, 1.0, 1.5, 2.0, 2.5, 3.0, -2.0, -1.5 };
            const exps = [_]f64{ -4.0, -3.0, -2.0, -1.0, 0.0, 1.0, 2.0, 3.0, 4.0, 5.0, 6.0 };
            for (0..xs.len) |i| {
                const r = nextRng(&st);
                xs[i] = bases[r & 7];
                ys[i] = exps[(r >> 3) % exps.len];
            }
        },
        .pow_frac => {
            const exps = [_]f64{ -3.75, -2.35, -1.65, -0.75, -0.25, 0.25, 0.35, 0.75, 1.35, 1.65, 2.35, 3.25 };
            for (0..xs.len) |i| {
                const r = nextRng(&st);
                var x: f64 = 0.25 + @as(f64, @floatFromInt(r & 511)) * 0.0625;
                const y: f64 = exps[(r >> 9) % exps.len];
                // Keep std.math.pow away from the 0x800 rounding boundary of the 12-bit mask
                // so any <=2 ULP implementation matches pinned tier-0 byte-for-byte in whole-process mode.
                var tries: u32 = 0;
                while (tries < 32) : (tries += 1) {
                    const v = std.math.pow(f64, x, y);
                    const bits: u64 = @bitCast(v);
                    const lo12 = bits & 0xFFF;
                    if (std.math.isFinite(v) and lo12 >= 0x100 and lo12 <= 0xEFF) break;
                    x += 0.03125;
                }
                xs[i] = x;
                ys[i] = y;
            }
        },
        else => unreachable,
    }
}

pub fn fillNumIntEdges(spec: NumSpec, seed: u32, xs: []f64, ia: []i64, ib: []i64) void {
    var st: u64 = @as(u64, seed) ^ 0xfeed_face_cafebeef;
    const edge_f = [_]f64{
        -0.0,                 0.0,                   2.5,                   -2.5,
        -0x1p63,              0x1p63,                -0x1.0000000000001p63, 0x1.fffffffffffffp62,
        std.math.inf(f64),    -std.math.inf(f64),    @bitCast(@as(u64, 0x7ff8000000000000)),
        1e30,                 -1e30,                 100.75,                -100.75,
        0.125,
    };
    const edge_a = [_]i64{
        0, 1, -1, 42, -42, std.math.minInt(i64), std.math.maxInt(i64),
        std.math.maxInt(i64) - 2, std.math.minInt(i64) + 2, -1024, 1024, -7,
    };
    const edge_b = [_]i64{
        1, -1, 2, -2, 62, 63, 64, 100, -63, -64, -100, 7, -7, 3, -3,
    };
    for (0..xs.len) |i| {
        if (i < edge_f.len) {
            xs[i] = edge_f[i];
            ia[i] = edge_a[i % edge_a.len];
            ib[i] = edge_b[i % edge_b.len];
        } else {
            const r1 = nextRng(&st);
            const r2 = nextRng(&st);
            xs[i] = @as(f64, @floatFromInt(@as(i32, @intCast(r1 & 2047)) - 1024)) * 0.25;
            ia[i] = @bitCast(r2);
            const s: i64 = @as(i64, @intCast((r1 >> 11) % 140)) - 70;
            ib[i] = if (s == 0) 1 else s;
        }
    }
    if (spec.pattern == .div_zero and ib.len > 37) {
        ib[37] = 0;
    }
}

test "coverage plan invariants" {
    try std.testing.expectEqual(@as(usize, 70), modes);
    for (0..modes) |i| {
        const c = make(i, 20261230);
        switch (c) {
            .rec => |s| {
                try std.testing.expect(s.opCount() <= 262144);
                try std.testing.expect(@as(u64, s.rounds) * s.opCount() <= 524288);
            },
            .tbl => |s| try std.testing.expect(s.opCount() <= 262144),
            .arr => |s| {
                try std.testing.expect(s.n <= 262144);
                try std.testing.expect(@as(u64, s.passes) * s.n <= 2097152);
            },
            .num => |s| try std.testing.expect(s.n <= 65536),
            .composed => |s| {
                try std.testing.expect(s.rounds <= 256);
                try std.testing.expect(s.n <= 4096);
                try std.testing.expect(@as(u64, s.rounds) * s.n <= 262144);
            },
        }
    }
}

test "pow_frac boundary safety" {
    @setFloatMode(.strict);
    var xs: [1024]f64 = undefined;
    var ys: [1024]f64 = undefined;
    fillNumPow(.{ .n = 1024, .mode = 1, .pattern = .pow_frac }, 20261230, &xs, &ys);
    for (xs, ys) |x, y| {
        const v = std.math.pow(f64, x, y);
        const bits: u64 = @bitCast(v);
        const lo12 = bits & 0xFFF;
        try std.testing.expect(std.math.isFinite(v));
        try std.testing.expect(lo12 >= 0x100 and lo12 <= 0xEFF);
    }
}
