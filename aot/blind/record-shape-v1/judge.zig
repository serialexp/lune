const std = @import("std");
const shared = @import("ring_common");
const C = @import("cases.zig");
pub const debug = @import("jit_unwind").debug;

const K: i64 = 6364136223846793005;

const RetainedIn = extern struct {
    n: u64,
    seed: i64,
    factor: f64,
    probe: i64,
    passes: u32,
    flags: u32,
};

const RetainedOut = extern struct {
    sum_id: i64 = 0,
    sum_weight: i64 = 0,
    sum_bonus: i64 = 0,
    bonus_count: u64 = 0,
    active_count: u64 = 0,
    sum_scale: f64 = 0,
    probe_id: i64 = 0,
    probe_weight: i64 = 0,
    probe_scale: f64 = 0,
    probe_bonus: i64 = 0,
    probe_present: u8 = 0,
    probe_active: u8 = 0,
    probe_bonus_present: u8 = 0,
    pad: [5]u8 = .{ 0, 0, 0, 0, 0 },
};

const ChurnIn = extern struct {
    n: u64,
    seed: i64,
    factor: f64,
    mode: u32,
    pad: u32 = 0,
};

const ChurnOut = extern struct {
    sum_int: i64 = 0,
    bonus_count: u64 = 0,
    active_count: u64 = 0,
    sum_scale: f64 = 0,
    last_scale: f64 = 0,
};

comptime {
    if (@sizeOf(RetainedIn) != 40) @compileError("RetainedIn size");
    if (@sizeOf(RetainedOut) != 88) @compileError("RetainedOut size");
    if (@sizeOf(ChurnIn) != 32) @compileError("ChurnIn size");
    if (@sizeOf(ChurnOut) != 40) @compileError("ChurnOut size");
}

extern fn record_retained(*const RetainedIn, *RetainedOut) callconv(.c) u32;
extern fn record_churn(*const ChurnIn, *ChurnOut) callconv(.c) u32;

// Restrict process to allowed memory syscalls (mmap 9, munmap 11, mremap 25,
// madvise 28) plus trusted judge write (1), clock_gettime (228), exit (60/231).
// brk (12) is explicitly disallowed.
fn restrict() !void {
    const Ins = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
    const Program = extern struct { len: u16, filter: [*]const Ins };
    const allow = [_]u32{ 9, 11, 25, 28, 1, 228, 60, 231 };
    var filter: [allow.len + 5]Ins = undefined;
    filter[0] = .{ .code = 0x20, .k = 4 };
    filter[1] = .{ .code = 0x15, .k = 0xc000003e, .jf = allow.len + 1 };
    filter[2] = .{ .code = 0x20, .k = 0 };
    for (allow, 0..) |nr, i| filter[i + 3] = .{ .code = 0x15, .k = nr, .jt = @intCast(allow.len - i) };
    filter[allow.len + 3] = .{ .code = 6, .k = 0x80000000 };
    filter[allow.len + 4] = .{ .code = 6, .k = 0x7fff0000 };
    const prog = Program{ .len = filter.len, .filter = &filter };
    if (std.os.linux.prctl(38, 1, 0, 0, 0) != 0 or std.os.linux.seccomp(1, 0, &prog) != 0) return error.FilterFailed;
}

fn checkedCall() callconv(.naked) void {
    asm volatile (
        \\push %%rbp
        \\push %%rbx
        \\push %%r12
        \\push %%r13
        \\push %%r14
        \\push %%r15
        \\sub $520, %%rsp
        \\mov $-11, %%rbp
        \\mov $-12, %%rbx
        \\mov $-13, %%r12
        \\mov $-14, %%r13
        \\mov $-15, %%r14
        \\mov $-16, %%r15
        \\call *%%rdx
        \\pushfq
        \\pop %%rcx
        \\cld
        \\test $1024, %%rcx
        \\jnz 1f
        \\cmp $-11, %%rbp
        \\jne 1f
        \\cmp $-12, %%rbx
        \\jne 1f
        \\cmp $-13, %%r12
        \\jne 1f
        \\cmp $-14, %%r13
        \\jne 1f
        \\cmp $-15, %%r14
        \\jne 1f
        \\cmp $-16, %%r15
        \\jne 1f
        \\fxsave (%%rsp)
        \\cmpb $0,4(%%rsp)
        \\je 2f
        \\1: mov $-1, %%eax
        \\2: add $520, %%rsp
        \\pop %%r15
        \\pop %%r14
        \\pop %%r13
        \\pop %%r12
        \\pop %%rbx
        \\pop %%rbp
        \\ret
    );
}

fn nonneg(x: i64) u64 {
    return @as(u64, @bitCast(x)) & 0x7fff_ffff_ffff_ffff;
}

fn f64Eq(a: f64, b: f64) bool {
    if (std.math.isNan(b)) return std.math.isNan(a);
    return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
}

fn retainedEq(a: RetainedOut, b: RetainedOut) bool {
    if (a.sum_id != b.sum_id or a.sum_weight != b.sum_weight or a.sum_bonus != b.sum_bonus) return false;
    if (a.bonus_count != b.bonus_count or a.active_count != b.active_count) return false;
    if (!f64Eq(a.sum_scale, b.sum_scale)) return false;
    if (a.probe_present != b.probe_present or a.probe_active != b.probe_active or a.probe_bonus_present != b.probe_bonus_present) return false;
    if (a.probe_id != b.probe_id or a.probe_weight != b.probe_weight or a.probe_bonus != b.probe_bonus) return false;
    if (!f64Eq(a.probe_scale, b.probe_scale)) return false;
    return std.mem.eql(u8, &a.pad, &b.pad);
}

fn churnEq(a: ChurnOut, b: ChurnOut) bool {
    if (a.sum_int != b.sum_int or a.bonus_count != b.bonus_count or a.active_count != b.active_count) return false;
    return f64Eq(a.sum_scale, b.sum_scale) and f64Eq(a.last_scale, b.last_scale);
}

const OracleRow = struct {
    id: i64,
    weight: i64,
    scale: f64,
    bonus: i64,
    active: u8,
    bonus_present: u8,
};

// Scratch buffer for oracle (max scored n = 262144; ~10.5 MiB static BSS in judge).
var oracle_rows: [262144]OracleRow = undefined;

fn oracleRetained(in: RetainedIn) RetainedOut {
    var out: RetainedOut = .{};
    if (in.n == 0) return out;
    const n: usize = @intCast(in.n);
    const rows = oracle_rows[0..n];
    for (0..n) |idx| {
        const i: i64 = @intCast(idx + 1);
        const h: i64 = i *% K +% in.seed;
        const w: i64 = @intCast((nonneg(h) % 97) + 1);
        const sc: f64 = @as(f64, @floatFromInt((i & 15) + 1)) * in.factor;
        const act: u8 = if (((h >> 8) & 3) == 0) 1 else 0;
        const bp: u8 = if (((h >> 10) & 3) == 0) 1 else 0;
        const b: i64 = if (bp != 0) w *% 3 +% (i & 31) else 0;
        rows[idx] = .{
            .id = i +% (in.seed & 255),
            .weight = w,
            .scale = sc,
            .bonus = b,
            .active = act,
            .bonus_present = bp,
        };
    }
    const full = (in.flags & 1) != 0;
    for (1..in.passes + 1) |p_u| {
        const pass: i64 = @intCast(p_u);
        for (0..n) |idx| {
            const i: i64 = @intCast(idx + 1);
            const r = &rows[idx];
            if (r.active != 0) {
                r.scale = r.scale + in.factor;
                const t = (i +% pass +% in.seed) & 7;
                if (t == 0) {
                    if (r.bonus_present != 0) {
                        r.bonus_present = 0;
                    } else {
                        r.bonus_present = 1;
                        r.bonus = r.id +% pass *% 11;
                    }
                } else if (r.bonus_present != 0) {
                    r.bonus = r.bonus +% pass;
                }
            } else if (full) {
                r.scale = r.scale - in.factor;
                const t = (i +% pass +% in.seed) & 7;
                if (t == 0) {
                    if (r.bonus_present != 0) {
                        r.bonus_present = 0;
                    } else {
                        r.bonus_present = 1;
                        r.bonus = r.id -% pass *% 7;
                    }
                } else if (r.bonus_present != 0) {
                    r.bonus = r.bonus -% pass;
                }
            }
        }
        for (0..n) |idx| {
            const i: i64 = @intCast(idx + 1);
            const r = &rows[idx];
            if (full or r.active != 0) {
                const mix: i64 = r.weight *% 131 +% i +% in.seed +% pass;
                const j: usize = @intCast(nonneg(mix) % in.n);
                const other = rows[j];
                const jb: i64 = if (other.bonus_present != 0) other.bonus else 0;
                r.weight = r.weight +% (other.weight & 63) +% (jb & 31) +% pass;
                r.id = r.id +% (other.id & 255) +% jb;
            }
        }
    }
    var sum_scale: f64 = 0.0;
    for (rows) |r| {
        out.sum_id +%= r.id;
        out.sum_weight +%= r.weight;
        sum_scale = sum_scale + r.scale;
        if (r.active != 0) out.active_count += 1;
        if (r.bonus_present != 0) {
            out.bonus_count += 1;
            out.sum_bonus +%= r.bonus;
        }
    }
    out.sum_scale = sum_scale;
    if (in.probe >= 1 and @as(u64, @intCast(in.probe)) <= in.n) {
        const pr = rows[@intCast(in.probe - 1)];
        out.probe_present = 1;
        out.probe_id = pr.id;
        out.probe_weight = pr.weight;
        out.probe_scale = pr.scale;
        out.probe_active = pr.active;
        out.probe_bonus_present = pr.bonus_present;
        out.probe_bonus = if (pr.bonus_present != 0) pr.bonus else 0;
    }
    return out;
}

fn oracleChurn(in: ChurnIn) ChurnOut {
    var out: ChurnOut = .{};
    if (in.n == 0) return out;
    var prev: i64 = in.seed;
    var sum_scale: f64 = 0.0;
    var last_scale: f64 = 0.0;
    for (1..in.n + 1) |idx| {
        const i: i64 = @bitCast(idx);
        const m: i64 = (i ^ prev) *% K +% in.seed;
        const id: i64 = i +% (prev & 255);
        const weight: i64 = @intCast((nonneg(m) % 31) + 1);
        var scale: f64 = @as(f64, @floatFromInt(weight)) * in.factor;
        var active: u8 = if (((m >> 6) & 1) != 0) 1 else 0;
        var bp: u8 = if (((m >> 7) & 3) == 0) 1 else 0;
        var bonus: i64 = if (bp != 0) id +% weight *% 3 else 0;
        if (in.mode == 0) {
            if (active != 0) {
                scale = scale + in.factor;
                if (bp != 0) {
                    bonus +%= weight;
                } else if ((weight & 3) == 0) {
                    bp = 1;
                    bonus = weight *% 5;
                }
            }
        } else {
            if (active != 0) {
                scale = scale + in.factor;
                if (bp != 0) {
                    bp = 0;
                } else {
                    bp = 1;
                    bonus = id -% weight;
                }
            } else {
                scale = scale - in.factor;
                active = if ((weight & 1) == 0) 1 else 0;
            }
        }
        const bval: i64 = if (bp != 0) bonus else 0;
        const contrib: i64 = id +% weight *% 7 +% bval;
        out.sum_int +%= contrib;
        prev +%= contrib;
        sum_scale = sum_scale + scale;
        last_scale = scale;
        if (active != 0) out.active_count += 1;
        if (bp != 0) out.bonus_count += 1;
    }
    out.sum_scale = sum_scale;
    out.last_scale = last_scale;
    return out;
}

fn probeRetained(in: *const RetainedIn, out: *RetainedOut, want: u32) !void {
    const call: *const fn (*const RetainedIn, *RetainedOut, *const anyopaque) callconv(.c) u32 = @ptrCast(&checkedCall);
    const got = call(in, out, &record_retained);
    if (got == 0xffffffff) return error.BadAbi;
    try shared.checkControls(shared.Fp.read());
    if (got != want) return error.WrongStatus;
}

fn probeChurn(in: *const ChurnIn, out: *ChurnOut, want: u32) !void {
    const call: *const fn (*const ChurnIn, *ChurnOut, *const anyopaque) callconv(.c) u32 = @ptrCast(&checkedCall);
    const got = call(in, out, &record_churn);
    if (got == 0xffffffff) return error.BadAbi;
    try shared.checkControls(shared.Fp.read());
    if (got != want) return error.WrongStatus;
}

fn sentinelRetained() RetainedOut {
    return .{
        .sum_id = 0x1122334455667701,
        .sum_weight = 0x1122334455667702,
        .sum_bonus = 0x1122334455667703,
        .bonus_count = 77,
        .active_count = 88,
        .sum_scale = 42.5,
        .probe_id = 99,
        .probe_weight = 100,
        .probe_scale = -3.25,
        .probe_bonus = 101,
        .probe_present = 1,
        .probe_active = 1,
        .probe_bonus_present = 1,
        .pad = .{ 1, 2, 3, 4, 5 },
    };
}

fn sentinelChurn() ChurnOut {
    return .{
        .sum_int = 0x2233445566778801,
        .bonus_count = 55,
        .active_count = 66,
        .sum_scale = 19.25,
        .last_scale = -7.5,
    };
}

fn checkRetainedExact(in: RetainedIn) !void {
    var out = sentinelRetained();
    try probeRetained(&in, &out, 0);
    const want = oracleRetained(in);
    if (!retainedEq(out, want)) return error.WrongRetained;
}

fn checkChurnExact(in: ChurnIn) !void {
    var out = sentinelChurn();
    try probeChurn(&in, &out, 0);
    const want = oracleChurn(in);
    if (!churnEq(out, want)) return error.WrongChurn;
}

fn preflight(seed: u32) !void {
    shared.Fp.prepare();
    // 1. Failure status & untouched-out invariants for record_retained.
    for (C.retained_failures) |f| {
        const in: RetainedIn = .{ .n = f.n, .seed = seed, .factor = 0.25, .probe = 1, .passes = f.passes, .flags = f.flags };
        const sent = sentinelRetained();
        var out = sent;
        try probeRetained(&in, &out, f.status);
        if (!std.mem.eql(u8, std.mem.asBytes(&out), std.mem.asBytes(&sent))) return error.FailureMutation;
    }
    // 2. Failure status & untouched-out invariants for record_churn.
    for ([_]u32{ 2, 3, 0xffff_ffff }) |bad_mode| {
        const in: ChurnIn = .{ .n = 16, .seed = seed, .factor = 0.25, .mode = bad_mode };
        const sent = sentinelChurn();
        var out = sent;
        try probeChurn(&in, &out, 2);
        if (!std.mem.eql(u8, std.mem.asBytes(&out), std.mem.asBytes(&sent))) return error.FailureMutation;
    }
    // 3. Zero-element & single-element endpoints, probe OOB/in-bounds, pad zeroing.
    for ([_]u32{ 0, 1 }) |fl| {
        try checkRetainedExact(.{ .n = 0, .seed = seed, .factor = -0.0, .probe = 1, .passes = 1, .flags = fl });
        try checkRetainedExact(.{ .n = 1, .seed = seed, .factor = 0.125, .probe = 1, .passes = 4, .flags = fl });
        try checkRetainedExact(.{ .n = 1, .seed = seed, .factor = -0.0, .probe = 0, .passes = 2, .flags = fl });
        try checkRetainedExact(.{ .n = 1, .seed = seed, .factor = 0.25, .probe = 2, .passes = 2, .flags = fl });
        try checkRetainedExact(.{ .n = 1, .seed = seed, .factor = 0.25, .probe = -5, .passes = 2, .flags = fl });
    }
    // 4. Special FP (-0.0, subnormal, +Inf, -Inf, NaN, overflow-to-Inf) and int64 extremes.
    const special_factors = [_]f64{
        -0.0,
        0.0,
        std.math.floatTrueMin(f64),
        -std.math.floatTrueMin(f64),
        1e308,
        std.math.inf(f64),
        -std.math.inf(f64),
        std.math.nan(f64),
        0.1, // non-dyadic decimal rounding order sensitivity!
    };
    const special_seeds = [_]i64{
        0,
        -1,
        std.math.minInt(i64),
        std.math.maxInt(i64),
        @as(i64, @intCast(seed)),
    };
    for (special_factors) |fac| {
        for ([_]u32{ 0, 1 }) |fl| {
            try checkRetainedExact(.{ .n = 37, .seed = special_seeds[fl], .factor = fac, .probe = 19, .passes = 2, .flags = fl });
            try checkChurnExact(.{ .n = 37, .seed = special_seeds[fl + 2], .factor = fac, .mode = fl });
        }
    }
    // 5. Boundary sizes around stack-vs-mmap / page boundaries & present-zero bonus.
    for ([_]u64{ 2, 3, 7, 15, 16, 17, 63, 64, 65, 511, 512, 513, 1024, 1025 }) |n| {
        const s = special_seeds[@intCast(n % special_seeds.len)];
        try checkRetainedExact(.{ .n = n, .seed = s, .factor = 0.1, .probe = @intCast(n), .passes = 3, .flags = @intCast(n & 1) });
    }
    // Explicitly test a seed/probe where bonus == 0 while bonus_present == 1 (id = 1 + (-12 & 255) = 245, etc.,
    // and sweep n = 64 with seed = -11 where row[i].id + pass * 11 == 0 happens!).
    try checkRetainedExact(.{ .n = 64, .seed = -12, .factor = 0.25, .probe = 1, .passes = 4, .flags = 1 });
    try checkRetainedExact(.{ .n = 128, .seed = -256, .factor = 0.25, .probe = 12, .passes = 4, .flags = 0 });
    for ([_]u64{ 0, 1, 2, 30, 31, 32, 64, 513, 4096 }) |n| {
        try checkChurnExact(.{ .n = n, .seed = special_seeds[@intCast(n % special_seeds.len)], .factor = 0.1, .mode = @intCast(n & 1) });
    }
    // 6. VMA / memory leak exhaustion check: 72 calls at n = 262144 (~8-10 MiB each => >600 MiB cumulative)
    // under 512 MiB RLIMIT_AS. Any leaked mmap exhausts RLIMIT_AS and fails with OOM!
    // Also tests recovery after forced OOM right in the middle.
    const oom_in: RetainedIn = .{ .n = 1 << 26, .seed = 1, .factor = 0.5, .probe = 1, .passes = 1, .flags = 0 };
    for (0..72) |rep| {
        if (rep == 36) {
            const sent = sentinelRetained();
            var oom_out = sent;
            try probeRetained(&oom_in, &oom_out, 3);
            if (!std.mem.eql(u8, std.mem.asBytes(&oom_out), std.mem.asBytes(&sent))) return error.FailureMutation;
        }
        const in: RetainedIn = .{ .n = 262144, .seed = @intCast(rep + 1), .factor = 0.125, .probe = 1, .passes = 1, .flags = 0 };
        var out: RetainedOut = .{};
        try probeRetained(&in, &out, 0);
        if (out.probe_present != 1) return error.WrongRetained;
    }
}

fn run(seed: u32, export_cases: bool) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    try restrict();
    if (!export_cases) try preflight(seed);
    var buf: [512]u8 = undefined;
    for (0..C.modes) |mode| {
        const c = C.make(mode, seed);
        if (export_cases) {
            if (c.kind == .retained) {
                try shared.writeAll(1, try std.mem.print(&buf, "retained {d} {d} {s} {d} {d} {d}\n", .{
                    c.n, c.seed, C.factorString(c.factor), c.probe, c.passes, c.flags,
                }));
            } else {
                try shared.writeAll(1, try std.mem.print(&buf, "churn {d} {d} {s} {d}\n", .{
                    c.n, c.seed, C.factorString(c.factor), c.mode,
                }));
            }
            continue;
        }
        var used: usize = 0;
        if (c.kind == .retained) {
            const in: RetainedIn = .{
                .n = c.n,
                .seed = c.seed,
                .factor = c.factor,
                .probe = c.probe,
                .passes = c.passes,
                .flags = c.flags,
            };
            const want = oracleRetained(in);
            for (0..shared.samples + 1) |rep| {
                var out: RetainedOut = .{};
                const start = try shared.now();
                const st = record_retained(&in, &out);
                const stop = try shared.now();
                try shared.checkControls(shared.Fp.read());
                if (st != 0 or !retainedEq(out, want)) return error.WrongRetained;
                if (rep != 0) used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ mode, stop - start })).len;
            }
        } else {
            const in: ChurnIn = .{
                .n = c.n,
                .seed = c.seed,
                .factor = c.factor,
                .mode = c.mode,
            };
            const want = oracleChurn(in);
            for (0..shared.samples + 1) |rep| {
                var out: ChurnOut = .{};
                const start = try shared.now();
                const st = record_churn(&in, &out);
                const stop = try shared.now();
                try shared.checkControls(shared.Fp.read());
                if (st != 0 or !churnEq(out, want)) return error.WrongChurn;
                if (rep != 0) used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ mode, stop - start })).len;
            }
        }
        try shared.writeAll(1, buf[0..used]);
    }
}

comptime {
    if (!@import("builtin").is_test) @export(&mainC, .{ .name = "main" });
}

fn mainC(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2 and !(argc == 3 and std.mem.eql(u8, std.mem.span(argv[2]), "cases"))) return 2;
    const seed = shared.parseSeed(argv[1]) catch return 2;
    run(seed, argc == 3) catch |err| {
        var msg: [96]u8 = undefined;
        shared.writeAll(2, std.mem.print(&msg, "record-shape: {s}\n", .{@errorName(err)}) catch unreachable) catch {};
        return 1;
    };
    return 0;
}

test "oracle self-consistency and edge semantics" {
    // Verify signed zero, subnormal, overflow-to-Inf, NaN, and OOB probe in oracle.
    const z = oracleRetained(.{ .n = 0, .seed = 1, .factor = -0.0, .probe = 1, .passes = 1, .flags = 0 });
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(z.sum_scale)));
    try std.testing.expectEqual(@as(u8, 0), z.probe_present);

    // -0.0 preservation in probe_scale (row 1 with seed 0: h = K, (K>>8)&3 = (0x5851f42d4c957f)&3 = 3 => inactive,
    // scale = 2.0 * -0.0 = -0.0; flags=0 leaves scale = -0.0!).
    const nz = oracleRetained(.{ .n = 4, .seed = 0, .factor = -0.0, .probe = 1, .passes = 1, .flags = 0 });
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(nz.probe_scale)));
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(nz.sum_scale)));

    // NaN propagation
    const nn = oracleRetained(.{ .n = 8, .seed = 7, .factor = std.math.nan(f64), .probe = 3, .passes = 2, .flags = 1 });
    try std.testing.expect(std.math.isNan(nn.sum_scale));
    try std.testing.expect(std.math.isNan(nn.probe_scale));

    // Churn n = 0 and n = 1
    const c0 = oracleChurn(.{ .n = 0, .seed = 5, .factor = -0.0, .mode = 0 });
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(c0.last_scale)));
    const c1 = oracleChurn(.{ .n = 1, .seed = 0, .factor = -0.0, .mode = 0 });
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(c1.last_scale)));

    // Runtime exact reciprocal algebra check for non-power-of-2 n >= 3 over 0..2^63-1
    const max_u: u64 = 0x7fff_ffff_ffff_ffff;
    for ([_]u64{ 3, 5, 7, 17, 31, 97, 29127, 262143, 262145 }) |n| {
        const k: u6 = @intCast(63 - @clz(n));
        const num: u128 = @as(u128, 1) << (@as(u7, 64) + k);
        const m: u64 = @intCast(num / n + 1);
        for ([_]u64{ 0, 1, n - 1, n, n + 1, max_u - n, max_u - 1, max_u }) |u| {
            const q: u64 = @intCast((@as(u128, u) * m) >> (@as(u7, 64) + k));
            try std.testing.expectEqual(u / n, q);
        }
    }
}
