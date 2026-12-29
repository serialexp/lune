const std = @import("std");
const shared = @import("ring_common");
const C = @import("cases.zig");
pub const debug = @import("jit_unwind").debug;

const K: i64 = 6364136223846793005;

const DispatchIn = extern struct {
    steps: u64,
    m: u64,
    seed: i64,
    factor: f64,
    probe: i64,
    rounds: u32,
    flags: u32,
};

const DispatchOut = extern struct {
    sum_acc: i64 = 0,
    sum_limit: i64 = 0,
    total_hits: u64 = 0,
    sum_scale: f64 = 0,
    probe_acc: i64 = 0,
    probe_scale: f64 = 0,
    probe_hits: u64 = 0,
    fault_step: u64 = 0,
    probe_present: u8 = 0,
    pad: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
};

const RecurseIn = extern struct {
    tail_steps: u64,
    n: u64,
    seed: i64,
    factor: f64,
    mode: u32,
    pad: u32 = 0,
};

const RecurseOut = extern struct {
    tail_sum: i64 = 0,
    tail_peak: i64 = 0,
    tail_scale: f64 = 0,
    tree_sum: i64 = 0,
    tree_peak: i64 = 0,
    tree_scale: f64 = 0,
};

comptime {
    if (@sizeOf(DispatchIn) != 48) @compileError("DispatchIn size");
    if (@sizeOf(DispatchOut) != 72) @compileError("DispatchOut size");
    if (@sizeOf(RecurseIn) != 40) @compileError("RecurseIn size");
    if (@sizeOf(RecurseOut) != 48) @compileError("RecurseOut size");
    if (@offsetOf(DispatchOut, "fault_step") != 56) @compileError("DispatchOut.fault_step offset");
    if (@offsetOf(DispatchOut, "probe_present") != 64) @compileError("DispatchOut.probe_present offset");
}

extern fn closure_dispatch(?*const DispatchIn, ?*DispatchOut) callconv(.c) u32;
extern fn closure_recurse(?*const RecurseIn, ?*RecurseOut) callconv(.c) u32;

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

// Run target function (*rdx) on a hardware-guarded 64 KiB stack (top in rcx,
// 16-byte aligned, with a PROT_NONE page 65536 bytes below rcx), checking
// callee-saved registers, DF=0, and empty x87 tag word.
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
        \\mov %%rsp, (%%rcx)
        \\mov %%rcx, %%rsp
        \\call *%%rdx
        \\mov (%%rsp), %%rsp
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

const CheckedDispatchFn = *const fn (?*const DispatchIn, ?*DispatchOut, *const anyopaque, usize) callconv(.c) u32;
const CheckedRecurseFn = *const fn (?*const RecurseIn, ?*RecurseOut, *const anyopaque, usize) callconv(.c) u32;

fn callDispatchChecked(in: ?*const DispatchIn, out: ?*DispatchOut, stack_top: usize) !u32 {
    const f: CheckedDispatchFn = @ptrCast(&checkedCall);
    const st = f(in, out, @ptrCast(&closure_dispatch), stack_top);
    try shared.checkControls(shared.Fp.read());
    if (st == 0xffff_ffff) return error.BadAbi;
    return st;
}

fn callRecurseChecked(in: ?*const RecurseIn, out: ?*RecurseOut, stack_top: usize) !u32 {
    const f: CheckedRecurseFn = @ptrCast(&checkedCall);
    const st = f(in, out, @ptrCast(&closure_recurse), stack_top);
    try shared.checkControls(shared.Fp.read());
    if (st == 0xffff_ffff) return error.BadAbi;
    return st;
}

fn allocGuardedStack() !usize {
    const total: usize = 4096 + 65536 + 4096;
    const raw = std.os.linux.mmap(null, total, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (raw > std.math.maxInt(usize) - 4095) return error.StackAllocFailed;
    const rc = std.os.linux.mprotect(@ptrFromInt(raw), 4096, .{});
    if (rc != 0) return error.StackGuardFailed;
    return raw + 4096 + 65536;
}

fn nonneg(x: i64) u64 {
    return @as(u64, @bitCast(x)) & 0x7fff_ffff_ffff_ffff;
}

fn f64Eq(a: f64, b: f64) bool {
    if (std.math.isNan(b)) return std.math.isNan(a);
    return @as(u64, @bitCast(a)) == @as(u64, @bitCast(b));
}

fn dispatchEq(a: DispatchOut, b: DispatchOut) bool {
    if (a.sum_acc != b.sum_acc or a.sum_limit != b.sum_limit or a.total_hits != b.total_hits) return false;
    if (!f64Eq(a.sum_scale, b.sum_scale)) return false;
    if (a.probe_present != b.probe_present or a.fault_step != b.fault_step) return false;
    if (a.probe_acc != b.probe_acc or !f64Eq(a.probe_scale, b.probe_scale) or a.probe_hits != b.probe_hits) return false;
    for (a.pad) |p| if (p != 0) return false;
    return true;
}

fn recurseEq(a: RecurseOut, b: RecurseOut) bool {
    if (a.tail_sum != b.tail_sum or a.tail_peak != b.tail_peak or !f64Eq(a.tail_scale, b.tail_scale)) return false;
    if (a.tree_sum != b.tree_sum or a.tree_peak != b.tree_peak or !f64Eq(a.tree_scale, b.tree_scale)) return false;
    return true;
}

const DetachedCell = struct {
    acc: i64,
    scale: f64,
    hits: u64,
    step: i64,
};

var oracle_cells: [65536]DetachedCell = undefined;

const OracleDispatchResult = struct {
    status: u32,
    out: DispatchOut,
};

fn oracleDispatch(in: DispatchIn) OracleDispatchResult {
    var acc0: i64 = in.seed;
    var limit0: i64 = @intCast((nonneg(in.seed *% K +% 1) % 4096) + 256);
    var scale0: f64 = in.factor;
    var hits0: u64 = 0;

    var acc1: i64 = in.seed ^ K;
    var limit1: i64 = @intCast((nonneg(in.seed *% K +% 2) % 4096) + 256);
    var scale1: f64 = -in.factor;
    var hits1: u64 = 0;

    const fault_inject = (in.flags & 1) != 0;
    const skew = (in.flags & 2) != 0;
    const seed2: i64 = @bitCast(@as(u64, @bitCast(in.seed)) << 1);
    const half_f: f64 = in.factor * 0.5;
    const quarter_f: f64 = in.factor * 0.25;

    var last: i64 = in.seed;
    var s: u64 = 1;
    while (s <= in.steps) : (s += 1) {
        const mix: i64 = last *% 131 +% @as(i64, @bitCast(s)) +% seed2;
        const mix_u: u64 = @bitCast(mix);
        const tag: u32 = if (!skew)
            @intCast(mix_u & 3)
        else
            @intCast(((mix_u >> 1) +% (s & 3)) & 3);
        const delta: i64 = @as(i64, @intCast((mix_u >> 2) & 255)) - 128;

        switch (tag) {
            0 => {
                hits0 +%= 1;
                acc0 = acc0 +% delta +% (limit0 & 63);
                if (acc0 > limit0) {
                    acc0 = acc0 -% limit0;
                    scale0 = scale0 + in.factor;
                } else {
                    scale0 = scale0 - half_f;
                }
                last = acc0;
            },
            1 => {
                hits0 +%= 1;
                limit0 = limit0 +% (delta & 127) -% 32;
                if (limit0 < 64) limit0 = 64 +% (limit0 & 63);
                const sh: u64 = (@as(u64, @bitCast(delta)) << 3) +% hits0;
                acc0 = acc0 ^ @as(i64, @bitCast(sh));
                scale0 = scale0 + quarter_f;
                last = acc0 +% limit0;
            },
            2 => {
                hits1 +%= 1;
                acc1 = acc1 +% delta +% (limit1 & 63);
                if (acc1 > limit1) {
                    acc1 = acc1 -% limit1;
                    scale1 = scale1 + in.factor;
                } else {
                    scale1 = scale1 - half_f;
                }
                last = acc1;
            },
            3 => {
                if (fault_inject) {
                    var err_out: DispatchOut = .{};
                    err_out.fault_step = s;
                    return .{ .status = 4, .out = err_out };
                }
                hits1 +%= 1;
                limit1 = limit1 +% (delta & 127) -% 32;
                if (limit1 < 64) limit1 = 64 +% (limit1 & 63);
                const sh: u64 = (@as(u64, @bitCast(delta)) << 3) +% hits1;
                acc1 = acc1 ^ @as(i64, @bitCast(sh));
                scale1 = scale1 + quarter_f;
                last = acc1 +% limit1;
            },
            else => unreachable,
        }
    }

    const m: usize = @intCast(in.m);
    if (m > 0) {
        for (0..m) |idx0| {
            const i: u64 = idx0 + 1;
            const h: i64 = @as(i64, @bitCast(i)) *% K +% in.seed +% last;
            oracle_cells[idx0] = .{
                .acc = @as(i64, @bitCast(i)) +% (h & 511) -% 256,
                .step = @intCast((nonneg(h) % 61) + 3),
                .scale = @as(f64, @floatFromInt((i & 15) + 1)) * in.factor,
                .hits = 0,
            };
        }
        var r: u32 = 1;
        while (r <= in.rounds) : (r += 1) {
            const r_i64: i64 = @intCast(r);
            var i: u64 = 1;
            while (i <= in.m) : (i += 1) {
                const u = nonneg(last *% 131 +% @as(i64, @bitCast(i)) +% in.seed +% r_i64);
                const idx0: usize = @intCast(u % in.m);
                const arg_x: i64 = @as(i64, @intCast((@as(u64, @bitCast(last)) >> 3) & 127)) - 64;
                var cell = &oracle_cells[idx0];
                cell.hits +%= 1;
                cell.acc = cell.acc +% arg_x +% cell.step *% r_i64;
                if (((cell.acc +% @as(i64, @bitCast(cell.hits))) & 1) == 0) {
                    cell.scale = cell.scale + in.factor;
                } else {
                    cell.scale = cell.scale - half_f;
                }
                last = cell.acc;
            }
        }
    }

    var out: DispatchOut = .{};
    out.sum_acc = acc0 +% acc1;
    out.sum_limit = limit0 +% limit1 +% last;
    out.total_hits = hits0 +% hits1;
    out.sum_scale = (0.0 + scale0) + scale1;
    for (0..m) |idx0| {
        const cell = oracle_cells[idx0];
        out.sum_acc = out.sum_acc +% cell.acc;
        out.total_hits = out.total_hits +% cell.hits;
        out.sum_scale = out.sum_scale + cell.scale;
    }
    if (in.probe >= 1 and @as(u64, @intCast(in.probe)) <= in.m) {
        const cell = oracle_cells[@intCast(in.probe - 1)];
        out.probe_present = 1;
        out.probe_acc = cell.acc;
        out.probe_scale = cell.scale;
        out.probe_hits = cell.hits;
    }
    return .{ .status = 0, .out = out };
}

const Triple = struct {
    sum: i64,
    peak: i64,
    scale: f64,
};

fn oracleReduce(lo: u64, hi: u64, base_plus_seed: i64, factor: f64, eighth_f: f64, mode: u32) Triple {
    if (lo == hi) {
        const h: i64 = @as(i64, @bitCast(lo)) *% K +% base_plus_seed;
        const w: i64 = @as(i64, @intCast(nonneg(h) & 511)) - 256;
        var s: f64 = @as(f64, @floatFromInt((lo & 15) + 1)) * factor;
        if (mode == 1 and (lo & 1) == 0) s = -s;
        return .{ .sum = w, .peak = w, .scale = s };
    }
    const mid = lo + ((hi - lo) >> 1);
    const l = oracleReduce(lo, mid, base_plus_seed, factor, eighth_f, mode);
    const r = oracleReduce(mid + 1, hi, base_plus_seed, factor, eighth_f, mode);
    const mix: i64 = @as(i64, @intCast((@as(u64, @bitCast(l.sum ^ r.sum)) & 31))) - 16;
    const sum: i64 = l.sum +% r.sum +% mix;
    const cand: i64 = if (l.peak > r.peak) l.peak else r.peak;
    const peak: i64 = if (sum > cand) sum else cand;
    const scale: f64 = if (mode == 0) l.scale + r.scale else (l.scale - r.scale) + eighth_f;
    return .{ .sum = sum, .peak = peak, .scale = scale };
}

fn oracleRecurse(in: RecurseIn) RecurseOut {
    const State = enum { a, b, c };
    var st: State = .a;
    var rem: u64 = in.tail_steps;
    var sum: i64 = in.seed;
    var peak: i64 = in.seed;
    var scale: f64 = in.factor;
    const half_f: f64 = in.factor * 0.5;
    const quarter_f: f64 = in.factor * 0.25;
    const eighth_f: f64 = in.factor * 0.125;

    while (rem > 0) : (rem -= 1) {
        const rem_i: i64 = @bitCast(rem);
        switch (st) {
            .a => {
                const v: i64 = @as(i64, @intCast(@as(u64, @bitCast(sum *% 5 +% rem_i)) & 255)) - 120;
                sum = sum +% v;
                if (sum > peak) peak = sum;
                scale = scale + in.factor;
                st = if ((@as(u64, @bitCast(sum)) & 1) == 0) .b else .c;
            },
            .b => {
                const v: i64 = @as(i64, @intCast(@as(u64, @bitCast(sum *% 3 -% rem_i)) & 127)) - 60;
                sum = sum -% v;
                if (sum > peak) peak = sum;
                scale = scale - half_f;
                st = if (((@as(u64, @bitCast(sum)) >> 1) & 1) == 0) .c else .a;
            },
            .c => {
                const v: i64 = @as(i64, @intCast(@as(u64, @bitCast(sum ^ rem_i)) & 63)) + 1;
                sum = if (in.mode == 0) sum +% v else sum -% v;
                if (sum > peak) peak = sum;
                scale = if (in.mode == 0) scale + quarter_f else scale - quarter_f;
                st = if (((@as(u64, @bitCast(sum)) >> 2) & 1) == 0) .a else .b;
            },
        }
    }

    var out: RecurseOut = .{
        .tail_sum = sum,
        .tail_peak = peak,
        .tail_scale = scale,
        .tree_sum = 0,
        .tree_peak = 0,
        .tree_scale = 0.0,
    };
    if (in.n > 0) {
        const t = oracleReduce(1, in.n, sum +% in.seed, in.factor, eighth_f, in.mode);
        out.tree_sum = t.sum;
        out.tree_peak = t.peak;
        out.tree_scale = t.scale;
    }
    return out;
}

fn checkDispatchCase(in: DispatchIn, stack_top: usize) !void {
    const want = oracleDispatch(in);
    var out: DispatchOut = undefined;
    @memset(std.mem.asBytes(&out), 0xa5);
    const st = try callDispatchChecked(&in, &out, stack_top);
    if (st != want.status) return error.WrongStatus;
    if (!dispatchEq(out, want.out)) return error.WrongDispatch;
}

fn checkRecurseCase(in: RecurseIn, stack_top: usize) !void {
    const want = oracleRecurse(in);
    var out: RecurseOut = undefined;
    @memset(std.mem.asBytes(&out), 0x5a);
    const st = try callRecurseChecked(&in, &out, stack_top);
    if (st != 0) return error.WrongStatus;
    if (!recurseEq(out, want)) return error.WrongRecurse;
}

fn verifyAll(seed: u32, stack_top: usize) !void {
    // 1. NULL pointer checks
    {
        var dout: DispatchOut = undefined;
        @memset(std.mem.asBytes(&dout), 0x5a);
        const snap_d = dout;
        const din = DispatchIn{ .steps = 4, .m = 4, .seed = 1, .factor = 0.5, .probe = 1, .rounds = 1, .flags = 0 };
        if (try callDispatchChecked(null, &dout, stack_top) != 2) return error.WrongStatus;
        if (!std.mem.eql(u8, std.mem.asBytes(&dout), std.mem.asBytes(&snap_d))) return error.ClobberedOut;
        if (try callDispatchChecked(&din, null, stack_top) != 2) return error.WrongStatus;
        if (try callDispatchChecked(null, null, stack_top) != 2) return error.WrongStatus;

        var rout: RecurseOut = undefined;
        @memset(std.mem.asBytes(&rout), 0x3c);
        const snap_r = rout;
        const rin = RecurseIn{ .tail_steps = 4, .n = 4, .seed = 1, .factor = 0.5, .mode = 0 };
        if (try callRecurseChecked(null, &rout, stack_top) != 2) return error.WrongStatus;
        if (!std.mem.eql(u8, std.mem.asBytes(&rout), std.mem.asBytes(&snap_r))) return error.ClobberedOut;
        if (try callRecurseChecked(&rin, null, stack_top) != 2) return error.WrongStatus;
        if (try callRecurseChecked(null, null, stack_top) != 2) return error.WrongStatus;
    }

    // 2. Dispatch BAD_ARGS / OVERFLOW / OOM precedence & untouched *out
    for (C.dispatch_failures) |f| {
        const in: DispatchIn = .{ .steps = f.steps, .m = f.m, .seed = 17, .factor = 0.25, .probe = 1, .rounds = f.rounds, .flags = f.flags };
        var out: DispatchOut = undefined;
        @memset(std.mem.asBytes(&out), 0x5a);
        const snap = out;
        const st = try callDispatchChecked(&in, &out, stack_top);
        if (st != f.status) return error.WrongStatus;
        if (!std.mem.eql(u8, std.mem.asBytes(&out), std.mem.asBytes(&snap))) return error.ClobberedOut;
    }

    // 3. Recurse BAD_ARGS / OVERFLOW precedence & untouched *out
    for (C.recurse_failures) |f| {
        const in: RecurseIn = .{ .tail_steps = f.tail_steps, .n = f.n, .seed = 17, .factor = 0.25, .mode = f.mode, .pad = f.pad };
        var out: RecurseOut = undefined;
        @memset(std.mem.asBytes(&out), 0x3c);
        const snap = out;
        const st = try callRecurseChecked(&in, &out, stack_top);
        if (st != f.status) return error.WrongStatus;
        if (!std.mem.eql(u8, std.mem.asBytes(&out), std.mem.asBytes(&snap))) return error.ClobberedOut;
    }

    // 4. CALL_ERR exact fault_step, precedence over OOM, and non-faulting flags=1 edges
    {
        // seed=2 hits tag==3 on step 1!
        try checkDispatchCase(.{ .steps = 1, .m = 16, .seed = 2, .factor = 0.25, .probe = 1, .rounds = 1, .flags = 1 }, stack_top);
        // seed=1 hits tag==3 on a later step; also m = 1<<26 proves CALL_ERR precedes OOM!
        {
            const in: DispatchIn = .{ .steps = 64, .m = 1 << 26, .seed = 1, .factor = 0.25, .probe = 1, .rounds = 1, .flags = 1 };
            const want = oracleDispatch(.{ .steps = 64, .m = 0, .seed = 1, .factor = 0.25, .probe = 1, .rounds = 1, .flags = 1 });
            if (want.status != 4 or want.out.fault_step <= 1) return error.OracleMismatch;
            var out: DispatchOut = undefined;
            @memset(std.mem.asBytes(&out), 0xa5);
            const st = try callDispatchChecked(&in, &out, stack_top);
            if (st != 4 or !dispatchEq(out, want.out)) return error.WrongCallErr;
        }
        // Skewed dispatch with fault_inject
        try checkDispatchCase(.{ .steps = 64, .m = 64, .seed = 7, .factor = -0.5, .probe = 5, .rounds = 2, .flags = 3 }, stack_top);
        // Non-faulting flags=1: steps=0 or steps=1 with seed=0 (tag==1 != 3)
        try checkDispatchCase(.{ .steps = 0, .m = 16, .seed = 2, .factor = 0.125, .probe = 8, .rounds = 1, .flags = 1 }, stack_top);
        try checkDispatchCase(.{ .steps = 1, .m = 16, .seed = 0, .factor = 0.125, .probe = 8, .rounds = 1, .flags = 1 }, stack_top);
    }

    // 5. OOM recovery: valid m=65536 succeeds cleanly right after OOM!
    try checkDispatchCase(.{ .steps = 32, .m = 65536, .seed = @intCast(seed), .factor = 0.125, .probe = 65536, .rounds = 1, .flags = 0 }, stack_top);

    // 6. Special IEEE binary64 values (-0.0, subnormal, 1e308->Inf, +Inf, -Inf, NaN)
    //    and INT64_MIN / INT64_MAX wrap edges + OOB probes
    const special_factors = [_]f64{
        -0.0,
        0.0,
        std.math.floatTrueMin(f64),
        1e308,
        std.math.inf(f64),
        -std.math.inf(f64),
        std.math.nan(f64),
    };
    const edge_seeds = [_]i64{ 0, 1, -1, std.math.minInt(i64), std.math.maxInt(i64) };
    for (special_factors, 0..) |fac, fi| {
        const s = edge_seeds[fi % edge_seeds.len];
        try checkDispatchCase(.{ .steps = 17, .m = 19, .seed = s, .factor = fac, .probe = 1, .rounds = 2, .flags = @intCast((fi & 1) * 2) }, stack_top);
        try checkDispatchCase(.{ .steps = 0, .m = 0, .seed = s, .factor = fac, .probe = 1, .rounds = 1, .flags = 0 }, stack_top);
        try checkRecurseCase(.{ .tail_steps = 0, .n = 0, .seed = s, .factor = fac, .mode = 0 }, stack_top);
        try checkRecurseCase(.{ .tail_steps = 0, .n = 1, .seed = s, .factor = fac, .mode = @intCast(fi & 1) }, stack_top);
        try checkRecurseCase(.{ .tail_steps = 31, .n = 33, .seed = s, .factor = fac, .mode = @intCast(fi & 1) }, stack_top);
    }

    // OOB probes (0, -1, m+1, INT64_MIN, INT64_MAX) and boundary sizes around stack-vs-mmap
    for ([_]i64{ 0, -1, 18, std.math.minInt(i64), std.math.maxInt(i64) }) |pr| {
        try checkDispatchCase(.{ .steps = 8, .m = 17, .seed = 123, .factor = 0.375, .probe = pr, .rounds = 1, .flags = 0 }, stack_top);
    }
    for ([_]u64{ 0, 1, 2, 3, 15, 16, 17, 63, 64, 511, 512, 513, 1023, 1024, 1025 }) |m| {
        try checkDispatchCase(.{ .steps = 7, .m = m, .seed = -999, .factor = -0.25, .probe = @intCast(if (m > 0) m else 1), .rounds = 2, .flags = 0 }, stack_top);
    }
    for ([_]u64{ 0, 1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65 }) |n| {
        try checkRecurseCase(.{ .tail_steps = n * 3, .n = n, .seed = std.math.minInt(i64) + @as(i64, @intCast(n)), .factor = 0.75, .mode = @intCast(n & 1) }, stack_top);
    }

    // 7. Hardware-guarded 64 KiB stack safety on deep tail-call chain & max divide-and-conquer depth!
    try checkRecurseCase(.{ .tail_steps = 524288, .n = 131072, .seed = @intCast(seed), .factor = 0.125, .mode = 0 }, stack_top);
    try checkRecurseCase(.{ .tail_steps = 524288, .n = 1, .seed = -@as(i64, @intCast(seed)), .factor = -0.25, .mode = 1 }, stack_top);

    // 8. VMA leak exhaustion under 512 MiB RLIMIT_AS:
    //    320 * (m = 65536, >= 1.6 MiB/call) > 512 MiB. Any leaked mmap exhausts RLIMIT_AS!
    {
        const leak_ok: DispatchIn = .{ .steps = 8, .m = 65536, .seed = 42, .factor = 0.125, .probe = 1, .rounds = 1, .flags = 0 };
        const want_ok = oracleDispatch(leak_ok);
        for (0..320) |_| {
            var out: DispatchOut = .{};
            const st = try callDispatchChecked(&leak_ok, &out, stack_top);
            if (st != 0 or !dispatchEq(out, want_ok.out)) return error.LeakExhausted;
        }
        const leak_err: DispatchIn = .{ .steps = 16, .m = 65536, .seed = 2, .factor = 0.125, .probe = 1, .rounds = 1, .flags = 1 };
        for (0..320) |_| {
            var out: DispatchOut = .{};
            const st = try callDispatchChecked(&leak_err, &out, stack_top);
            if (st != 4 or out.fault_step != 1) return error.LeakOnCallErr;
        }
    }

    // 9. Verify all 46 timed region cases on the 64 KiB guarded stack before timing
    for (0..C.modes) |mode| {
        const c = C.make(mode, seed);
        if (c.kind == .dispatch) {
            try checkDispatchCase(.{
                .steps = c.steps,
                .m = c.m,
                .seed = c.seed,
                .factor = c.factor,
                .probe = c.probe,
                .rounds = c.rounds,
                .flags = c.flags,
            }, stack_top);
        } else {
            try checkRecurseCase(.{
                .tail_steps = c.tail_steps,
                .n = c.n,
                .seed = c.seed,
                .factor = c.factor,
                .mode = c.mode,
            }, stack_top);
        }
    }
}

fn run(seed: u32, dump: bool) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    const stack_top = try allocGuardedStack();
    try restrict();
    if (!dump) try verifyAll(seed, stack_top);

    var buf: [4096]u8 = undefined;
    for (0..C.modes) |mode| {
        const c = C.make(mode, seed);
        if (dump) {
            const line = if (c.kind == .dispatch)
                try std.mem.print(
                    &buf,
                    "{d}\tdispatch\t{d}\t{d}\t{d}\t{s}\t{d}\t{d}\t{d}\n",
                    .{ mode + 1, c.steps, c.m, c.seed, C.factorString(c.factor), c.probe, c.rounds, c.flags },
                )
            else
                try std.mem.print(
                    &buf,
                    "{d}\trecurse\t{d}\t{d}\t{d}\t{s}\t{d}\n",
                    .{ mode + 1, c.tail_steps, c.n, c.seed, C.factorString(c.factor), c.mode },
                );
            try shared.writeAll(1, line);
            continue;
        }
        var used: usize = 0;
        if (c.kind == .dispatch) {
            const in: DispatchIn = .{
                .steps = c.steps,
                .m = c.m,
                .seed = c.seed,
                .factor = c.factor,
                .probe = c.probe,
                .rounds = c.rounds,
                .flags = c.flags,
            };
            const want = oracleDispatch(in);
            for (0..shared.samples + 1) |rep| {
                var out: DispatchOut = .{};
                const start = try shared.now();
                const st = closure_dispatch(&in, &out);
                const stop = try shared.now();
                try shared.checkControls(shared.Fp.read());
                if (st != 0 or !dispatchEq(out, want.out)) return error.WrongDispatch;
                if (rep != 0) used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ mode, stop - start })).len;
            }
        } else {
            const in: RecurseIn = .{
                .tail_steps = c.tail_steps,
                .n = c.n,
                .seed = c.seed,
                .factor = c.factor,
                .mode = c.mode,
            };
            const want = oracleRecurse(in);
            for (0..shared.samples + 1) |rep| {
                var out: RecurseOut = .{};
                const start = try shared.now();
                const st = closure_recurse(&in, &out);
                const stop = try shared.now();
                try shared.checkControls(shared.Fp.read());
                if (st != 0 or !recurseEq(out, want)) return error.WrongRecurse;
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
        shared.writeAll(2, std.mem.print(&msg, "call-closure: {s}\n", .{@errorName(err)}) catch unreachable) catch {};
        return 1;
    };
    return 0;
}

test "oracle self-consistency, edge semantics, and exact reciprocals" {
    // 1. Empty dispatch with -0.0: scale0 = -0.0, scale1 = +0.0, (0.0 + -0.0) + 0.0 == +0.0
    const d0 = oracleDispatch(.{ .steps = 0, .m = 0, .seed = 1, .factor = -0.0, .probe = 1, .rounds = 1, .flags = 0 });
    try std.testing.expectEqual(@as(u32, 0), d0.status);
    try std.testing.expectEqual(@as(u64, 0), @as(u64, @bitCast(d0.out.sum_scale)));
    try std.testing.expectEqual(@as(u8, 0), d0.out.probe_present);

    // 2. CALL_ERR exact fault_step == 1 on seed == 2
    const ce1 = oracleDispatch(.{ .steps = 10, .m = 8, .seed = 2, .factor = 0.25, .probe = 1, .rounds = 1, .flags = 1 });
    try std.testing.expectEqual(@as(u32, 4), ce1.status);
    try std.testing.expectEqual(@as(u64, 1), ce1.out.fault_step);
    try std.testing.expectEqual(@as(i64, 0), ce1.out.sum_acc);

    // 3. CALL_ERR exact fault_step > 1 on seed == 1
    const ce2 = oracleDispatch(.{ .steps = 64, .m = 8, .seed = 1, .factor = 0.25, .probe = 1, .rounds = 1, .flags = 1 });
    try std.testing.expectEqual(@as(u32, 4), ce2.status);
    try std.testing.expect(ce2.out.fault_step > 1 and ce2.out.fault_step <= 64);

    // 4. Recurse -0.0 preservation on tail_steps=0, n=1
    const r0 = oracleRecurse(.{ .tail_steps = 0, .n = 1, .seed = 5, .factor = -0.0, .mode = 0 });
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(r0.tail_scale)));
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(r0.tree_scale)));

    // 5. Recurse NaN propagation
    const rn = oracleRecurse(.{ .tail_steps = 16, .n = 16, .seed = 7, .factor = std.math.nan(f64), .mode = 1 });
    try std.testing.expect(std.math.isNan(rn.tail_scale));
    try std.testing.expect(std.math.isNan(rn.tree_scale));

    // 6. Verify exact magic multiplier for u % 61 over 0..2^63-1
    const m61: u64 = 0x864b_8a7d_e6d1_d609;
    const max_u: u64 = 0x7fff_ffff_ffff_ffff;
    for ([_]u64{ 0, 1, 60, 61, 62, 121, 122, 1000000, max_u - 61, max_u - 1, max_u }) |u| {
        const q: u64 = @intCast((@as(u128, u) * m61) >> 69);
        try std.testing.expectEqual(u / 61, q);
    }

    // 7. Verify runtime exact reciprocal algebra for non-power-of-2 m >= 3 over 0..2^63-1
    for ([_]u64{ 3, 5, 7, 17, 61, 511, 7281, 29127, 65535 }) |m| {
        const k: u6 = @intCast(63 - @clz(m));
        const num: u128 = @as(u128, 1) << (@as(u7, 64) + k);
        const recip: u64 = @intCast(num / m + 1);
        for ([_]u64{ 0, 1, m - 1, m, m + 1, max_u - m, max_u - 1, max_u }) |u| {
            const q: u64 = @intCast((@as(u128, u) * recip) >> (@as(u7, 64) + k));
            try std.testing.expectEqual(u / m, q);
        }
    }
}
