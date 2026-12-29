const std = @import("std");
const builtin = @import("builtin");
const C = @import("cases.zig");
const support = @import("ring_common");
pub const debug = @import("jit_unwind").debug;

extern fn loop_int_pipeline(?*const C.LoopIntIn, ?*C.LoopIntOut) callconv(.c) u32;
extern fn loop_fp_blend(?*const C.LoopFpIn, ?*C.LoopFpOut) callconv(.c) u32;
extern fn loop_cross_call(?*const C.LoopCallIn, ?*C.LoopCallOut) callconv(.c) u32;

const DivMod = struct { q: i64, r: i64 };

fn floorDivMod(x: i64, d: i64) DivMod {
    if (x == std.math.minInt(i64) and d == -1) return .{ .q = std.math.minInt(i64), .r = 0 };
    const qt = @divTrunc(x, d);
    const rt = @rem(x, d);
    if (rt != 0 and ((rt ^ d) < 0)) {
        return .{ .q = qt - 1, .r = rt + d };
    }
    return .{ .q = qt, .r = rt };
}

fn clampI64(v: i64, lo: i64, hi: i64) i64 {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

fn intOracle(in: C.LoopIntIn, out: *C.LoopIntOut) C.Status {
    const work: u64 = @as(u64, in.passes) * @as(u64, in.n);
    if (in.n > 262144 or in.passes == 0 or in.passes > 64 or work > 4194304 or in.mode > 2) return .bad_args;
    if (in.n > 0 and (in.src == null or in.dst == null)) return .bad_args;
    switch (in.mode) {
        0 => if (in.div_kind > 1) return .bad_args,
        1 => if (in.div_kind != 0 or in.clamp_lo > in.clamp_hi) return .bad_args,
        2 => {
            if (in.div_kind > 2) return .bad_args;
            if (in.div_kind == 2 and in.n > 0 and in.aux == null) return .bad_args;
        },
        else => return .bad_args,
    }
    const n: usize = in.n;
    const src = in.src;
    const aux = in.aux;
    const dst = in.dst;
    switch (in.mode) {
        0 => {
            for (0..in.passes) |p| {
                const step_add: u64 = @as(u64, @bitCast(in.add)) +% @as(u64, p);
                for (0..n) |i| {
                    const x: u64 = @bitCast(src.?[i]);
                    const y: i64 = @bitCast(x *% @as(u64, @bitCast(in.mul)) +% step_add);
                    dst.?[i] = y;
                }
            }
            var msum: u64 = 0;
            var asum: u64 = 0;
            for (0..n) |i| {
                const u: u64 = @bitCast(dst.?[i]);
                msum +%= u;
                asum +%= u *% @as(u64, i + 1);
            }
            out.* = .{ .main_sum = msum, .aux_sum = asum, .final_acc = 0, .completed = in.n, .fault_pass = 0 };
            return .ok;
        },
        1 => {
            var acc: i64 = in.init_acc;
            for (0..in.passes) |p| {
                for (0..n) |i| {
                    const raw: i64 = @bitCast(@as(u64, @bitCast(acc)) *% @as(u64, @bitCast(in.mul)) +% @as(u64, @bitCast(src.?[i])) +% @as(u64, @bitCast(in.add)));
                    if (in.divisor == 0) {
                        out.* = .{ .main_sum = 0, .aux_sum = 0, .final_acc = acc, .completed = @intCast(i), .fault_pass = @intCast(p) };
                        return .div_zero;
                    }
                    const dm = floorDivMod(raw, in.divisor);
                    const r = clampI64(dm.r, in.clamp_lo, in.clamp_hi);
                    dst.?[i] = r;
                    acc = r;
                }
            }
            var msum: u64 = 0;
            var asum: u64 = 0;
            for (0..n) |i| {
                const u: u64 = @bitCast(dst.?[i]);
                msum +%= u;
                asum +%= u *% @as(u64, i + 1);
            }
            out.* = .{ .main_sum = msum, .aux_sum = asum, .final_acc = acc, .completed = in.n, .fault_pass = 0 };
            return .ok;
        },
        2 => {
            var qsum: u64 = 0;
            var rsum: u64 = 0;
            for (0..in.passes) |p| {
                for (0..n) |i| {
                    const x: i64 = @bitCast(@as(u64, @bitCast(src.?[i])) +% @as(u64, p));
                    const d: i64 = switch (in.div_kind) {
                        0 => in.divisor,
                        1 => 7,
                        else => aux.?[i],
                    };
                    if (d == 0) {
                        out.* = .{ .main_sum = qsum, .aux_sum = rsum, .final_acc = 0, .completed = @intCast(i), .fault_pass = @intCast(p) };
                        return .div_zero;
                    }
                    const dm = floorDivMod(x, d);
                    dst.?[i] = dm.q;
                    qsum +%= @bitCast(dm.q);
                    rsum +%= @as(u64, @bitCast(dm.r)) *% @as(u64, i + 1);
                }
            }
            out.* = .{ .main_sum = qsum, .aux_sum = rsum, .final_acc = 0, .completed = in.n, .fault_pass = 0 };
            return .ok;
        },
        else => unreachable,
    }
}

inline fn strictMul(a: f64, b: f64) f64 {
    @setFloatMode(.strict);
    return a * b;
}

inline fn strictAdd(a: f64, b: f64) f64 {
    @setFloatMode(.strict);
    return a + b;
}

inline fn strictSub(a: f64, b: f64) f64 {
    @setFloatMode(.strict);
    return a - b;
}

fn fpOracle(in: C.LoopFpIn, out: *C.LoopFpOut) C.Status {
    @setFloatMode(.strict);
    const work: u64 = @as(u64, in.passes) * @as(u64, in.n);
    if (in.pad != 0 or in.n > 262144 or in.passes == 0 or in.passes > 64 or work > 4194304 or in.mode > 2) return .bad_args;
    if (in.n > 0 and (in.a == null or in.b == null or in.c == null or in.dst == null)) return .bad_args;
    const n: usize = in.n;
    const a = in.a;
    const b = in.b;
    const c = in.c;
    const dst = in.dst;
    var ordered: f64 = 0.0;
    switch (in.mode) {
        0 => {
            for (0..in.passes) |p| {
                for (0..n) |i| {
                    const x = if (p == 0) a.?[i] else dst.?[i];
                    const t1 = strictMul(x, in.alpha);
                    const t2 = strictAdd(t1, b.?[i]);
                    const t3 = strictMul(c.?[i], in.beta);
                    const v = strictSub(t2, t3);
                    const v1 = if (v < in.lo) in.lo else v;
                    const v2 = if (in.hi < v1) in.hi else v1;
                    dst.?[i] = v2;
                }
            }
        },
        1 => {
            var acc = in.init_sum;
            for (0..in.passes) |_| {
                for (0..n) |i| {
                    const t1 = strictMul(a.?[i], in.alpha);
                    const t2 = strictAdd(t1, b.?[i]);
                    const t3 = strictMul(c.?[i], in.beta);
                    const v = strictSub(t2, t3);
                    acc = strictAdd(acc, v);
                    dst.?[i] = acc;
                }
            }
            ordered = acc;
        },
        2 => {
            for (0..in.passes) |p| {
                for (0..n) |i| {
                    const x = if (p == 0) a.?[i] else dst.?[i];
                    const y = b.?[i];
                    const z = c.?[i];
                    dst.?[i] = if (x < y) strictAdd(x, z) else strictSub(y, z);
                }
            }
        },
        else => unreachable,
    }
    var bsum: u64 = 0;
    var bxor: u64 = 0;
    for (0..n) |i| {
        const u: u64 = @bitCast(dst.?[i]);
        bsum +%= u;
        bxor ^= u ^ (@as(u64, i + 1) *% 0x9e3779b185ebca87);
    }
    out.* = .{ .ordered_sum = ordered, .bit_sum = bsum, .bit_xor = bxor, .count = work };
    return .ok;
}

fn callDigest(recs: []const C.LoopRecord, params: C.LoopParams, state: C.LoopState) u64 {
    var h: u64 = @as(u64, @bitCast(state.acc)) ^
        (@as(u64, @bitCast(state.count)) *% 0x9e3779b185ebca87) ^
        @as(u64, @bitCast(state.wsum)) ^
        (state.events *% 0xc2b2ae3d27d4eb4f) ^
        @as(u64, @bitCast(params.bias)) ^
        (@as(u64, @bitCast(params.scale)) << 1) ^
        (@as(u64, @bitCast(params.divisor)) << 2);
    for (recs) |r| {
        h = h *% 0x9e3779b185ebca87 +% (@as(u64, @bitCast(r.val)) ^ @as(u64, @bitCast(r.weight)));
    }
    return h;
}

fn callOracle(in: C.LoopCallIn, out: *C.LoopCallOut) u32 {
    @setFloatMode(.strict);
    const work: u64 = @as(u64, in.passes) * @as(u64, in.n);
    if (in.params == null or in.state == null or in.pad != 0 or in.n > 131072 or
        in.passes == 0 or in.passes > 64 or work > 2097152 or in.mode > 2) return @backingInt(C.Status.bad_args);
    if (in.n > 0 and in.recs == null) return @backingInt(C.Status.bad_args);
    if ((in.mode == 2) != (in.callback != null)) return @backingInt(C.Status.bad_args);
    const params = in.params.?;
    const state = in.state.?;
    if (in.mode != 2 and params.clamp_lo > params.clamp_hi) return @backingInt(C.Status.bad_args);
    const n: usize = in.n;
    var empty_recs: [0]C.LoopRecord = .{};
    const recs: []C.LoopRecord = if (n > 0) in.recs.?[0..n] else &empty_recs;
    for (0..in.passes) |p| {
        for (0..n) |i| {
            const rec = &recs[i];
            if (in.mode == 2) {
                const st = in.callback.?(rec, params, state);
                if (st != 0) {
                    out.* = .{ .digest = 0, .completed = @intCast(i), .fault_pass = @intCast(p) };
                    return st;
                }
            } else {
                switch (rec.tag) {
                    0 => {
                        const v0: i64 = @bitCast(@as(u64, @bitCast(rec.val)) *% @as(u64, @bitCast(params.scale)) +% @as(u64, @bitCast(params.bias)));
                        const v = clampI64(v0, params.clamp_lo, params.clamp_hi);
                        rec.val = v;
                        state.acc = @bitCast(@as(u64, @bitCast(state.acc)) +% @as(u64, @bitCast(v)));
                        state.events +%= 1;
                    },
                    1 => {
                        if (params.divisor == 0) {
                            out.* = .{ .digest = 0, .completed = @intCast(i), .fault_pass = @intCast(p) };
                            return @backingInt(C.Status.div_zero);
                        }
                        const sum: i64 = @bitCast(@as(u64, @bitCast(rec.val)) +% @as(u64, @bitCast(params.bias)));
                        const r = floorDivMod(sum, params.divisor).r;
                        rec.val = r;
                        state.acc = @bitCast(@as(u64, @bitCast(state.acc)) +% (@as(u64, @bitCast(r)) *% @as(u64, @bitCast(params.scale))));
                        state.events +%= 1;
                    },
                    2 => {
                        const d0: i64 = if (rec.key < rec.val)
                            @bitCast(@as(u64, @bitCast(rec.val)) -% @as(u64, @bitCast(rec.key)))
                        else
                            @bitCast(@as(u64, @bitCast(rec.key)) -% @as(u64, @bitCast(rec.val)));
                        const d = clampI64(d0, params.clamp_lo, params.clamp_hi);
                        rec.val = d;
                        state.acc ^= d;
                        state.events +%= 1;
                    },
                    3 => {
                        var w = strictMul(rec.weight, params.gain);
                        if (w < 0.0) w = -w;
                        rec.weight = w;
                        state.wsum = strictAdd(state.wsum, w);
                        state.count +%= 1;
                        state.events +%= 1;
                    },
                    else => {
                        out.* = .{ .digest = 0, .completed = @intCast(i), .fault_pass = @intCast(p) };
                        return @backingInt(C.Status.bad_args);
                    },
                }
                if (in.mode == 1) {
                    if ((rec.flags & 1) != 0) {
                        const delta: i64 = (rec.key & 15) - 7;
                        params.bias = @bitCast(@as(u64, @bitCast(params.bias)) +% @as(u64, @bitCast(delta)));
                        params.scale ^= 1;
                    }
                    if ((rec.flags & 2) != 0) {
                        const step: i64 = @as(i64, @intCast((rec.flags >> 2) & 3)) - 1;
                        params.divisor = @bitCast(@as(u64, @bitCast(params.divisor)) +% @as(u64, @bitCast(step)));
                    }
                }
            }
        }
    }
    out.* = .{ .digest = callDigest(recs, params.*, state.*), .completed = in.n, .fault_pass = 0 };
    return 0;
}

fn defaultCallback(rec: *C.LoopRecord, params: *C.LoopParams, state: *C.LoopState) callconv(.c) u32 {
    const v0: i64 = @bitCast(@as(u64, @bitCast(rec.val)) *% @as(u64, @bitCast(params.scale)) +% @as(u64, @bitCast(params.bias)));
    const v = clampI64(v0, params.clamp_lo, params.clamp_hi);
    rec.val = v;
    state.acc = @bitCast(@as(u64, @bitCast(state.acc)) +% @as(u64, @bitCast(v)));
    state.events +%= 1;
    if ((rec.flags & 1) != 0) {
        const delta: i64 = (rec.key & 15) - 7;
        params.bias = @bitCast(@as(u64, @bitCast(params.bias)) +% @as(u64, @bitCast(delta)));
        params.scale ^= 1;
    }
    return 0;
}

fn alignCheckCallback() callconv(.naked) void {
    // At SysV call entry, rsp % 16 must be 8 (return address pushed on 16-byte aligned stack).
    asm volatile (
        \\mov %%rsp, %%rax
        \\and $15, %%eax
        \\cmp $8, %%eax
        \\jne 1f
        \\jmp %[cb:P]
        \\1:
        \\mov $0xdeadbeef, %%eax
        \\ret
        :
        : [cb] "i" (&defaultCallback),
    );
}

fn faultCallback(rec: *C.LoopRecord, params: *C.LoopParams, state: *C.LoopState) callconv(.c) u32 {
    if (state.events == 5) return @backingInt(C.Status.callback_err);
    return defaultCallback(rec, params, state);
}

// Strict Linux x86-64 seccomp filter: ONLY write(1), exit(60), clock_gettime(228), exit_group(231).
// All judge buffers are pre-allocated BEFORE restrict(), so ANY syscall by the candidate fails immediately!
fn restrict() !void {
    const linux = std.os.linux;
    const Ins = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
    const Program = extern struct { len: u16, filter: [*]const Ins };
    const allow = [_]u32{ 1, 60, 228, 231 };
    var filter: [allow.len + 5]Ins = undefined;
    filter[0] = .{ .code = 0x20, .k = 4 };
    filter[1] = .{ .code = 0x15, .k = 0xc000003e, .jf = allow.len + 1 };
    filter[2] = .{ .code = 0x20, .k = 0 };
    for (allow, 0..) |nr, i| filter[i + 3] = .{ .code = 0x15, .k = nr, .jt = @intCast(allow.len - i) };
    filter[allow.len + 3] = .{ .code = 6, .k = 0x80000000 };
    filter[allow.len + 4] = .{ .code = 6, .k = 0x7fff0000 };
    const prog = Program{ .len = filter.len, .filter = &filter };
    if (linux.prctl(38, 1, 0, 0, 0) != 0 or linux.seccomp(1, 0, &prog) != 0) return error.FilterFailed;
}

fn guardedStack() !usize {
    const linux = std.os.linux;
    const page = 4096;
    const size = 32768;
    const base = linux.mmap(null, size + 2 * page, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (base >= 0 -% @as(usize, 4095)) return error.GuardAllocationFailed;
    if (linux.mprotect(@ptrFromInt(base + page), size + page, .{ .READ = true, .WRITE = true }) != 0) {
        _ = linux.munmap(@ptrFromInt(base), size + 2 * page);
        return error.GuardProtectionFailed;
    }
    return base + page + size;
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
        \\mov %%rsp, (%%rcx)
        \\mov %%rcx, %%rsp
        \\call *%%rdx
        \\mov (%%rsp), %%rsp
        \\pushfq
        \\pop %%rcx
        \\cld
        \\test $1024, %%ecx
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
        \\cmpb $0, 4(%%rsp)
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

const Checked = *const fn (?*const anyopaque, ?*anyopaque, *const anyopaque, usize) callconv(.c) u32;

fn call(in: ?*const anyopaque, out: ?*anyopaque, entry: *const anyopaque, stack: usize) !u32 {
    const f: Checked = @ptrCast(&checkedCall);
    const status = f(in, out, entry, stack);
    try support.checkControls(support.Fp.read());
    if (status == 0xffff_ffff) return error.BadAbi;
    return status;
}

fn sample(index: usize, ns: u64) !void {
    var buf: [96]u8 = undefined;
    try support.writeAll(1, try std.mem.print(&buf, "1 {d} {d}\n", .{ index, ns }));
}

const Pool = struct {
    const max_n: usize = 262144 + 8;
    const max_rec: usize = 131072;
    i_src: []i64,
    i_aux: []i64,
    i_dst_exp: []i64,
    i_dst_got: []i64,
    i_work: []i64,
    f_a: []f64,
    f_b: []f64,
    f_c: []f64,
    f_dst_exp: []f64,
    f_dst_got: []f64,
    f_work: []f64,
    r_init: []C.LoopRecord,
    r_exp: []C.LoopRecord,
    r_got: []C.LoopRecord,

    fn init(allocator: std.mem.Allocator) !Pool {
        return .{
            .i_src = try allocator.alloc(i64, max_n),
            .i_aux = try allocator.alloc(i64, max_n),
            .i_dst_exp = try allocator.alloc(i64, max_n),
            .i_dst_got = try allocator.alloc(i64, max_n),
            .i_work = try allocator.alloc(i64, max_n),
            .f_a = try allocator.alloc(f64, max_n),
            .f_b = try allocator.alloc(f64, max_n),
            .f_c = try allocator.alloc(f64, max_n),
            .f_dst_exp = try allocator.alloc(f64, max_n),
            .f_dst_got = try allocator.alloc(f64, max_n),
            .f_work = try allocator.alloc(f64, max_n),
            .r_init = try allocator.alloc(C.LoopRecord, max_rec),
            .r_exp = try allocator.alloc(C.LoopRecord, max_rec),
            .r_got = try allocator.alloc(C.LoopRecord, max_rec),
        };
    }
};

fn setupIntSlices(alias: C.AliasKind, n: usize, src_init: []const i64, work: []i64, dst_out: []i64) struct { src: ?[*]const i64, dst: ?[*]i64, check_slice: []i64 } {
    const sentinel: i64 = @bitCast(@as(u64, 0x55aa_55aa_1357_2468));
    if (n == 0) return .{ .src = null, .dst = null, .check_slice = dst_out[0..0] };
    switch (alias) {
        .disjoint => {
            @memset(dst_out[0..n], sentinel);
            return .{ .src = src_init.ptr, .dst = dst_out.ptr, .check_slice = dst_out[0..n] };
        },
        .inplace => {
            @memcpy(work[0..n], src_init[0..n]);
            return .{ .src = work.ptr, .dst = work.ptr, .check_slice = work[0..n] };
        },
        .forward1 => {
            @memcpy(work[0 .. n + 1], src_init[0 .. n + 1]);
            return .{ .src = work.ptr, .dst = work[1..].ptr, .check_slice = work[1 .. n + 1] };
        },
        .forward3 => {
            @memcpy(work[0 .. n + 3], src_init[0 .. n + 3]);
            return .{ .src = work.ptr, .dst = work[3..].ptr, .check_slice = work[3 .. n + 3] };
        },
        .backward1 => {
            @memcpy(work[0 .. n + 1], src_init[0 .. n + 1]);
            return .{ .src = work[1..].ptr, .dst = work.ptr, .check_slice = work[0..n] };
        },
    }
}

fn runIntCase(pool: *Pool, c: C.IntCase, seed: u32, mode_idx: usize, stack: usize, timed_idx: ?usize) !void {
    const base_in = C.fillInt(c, seed, mode_idx, pool.i_src, pool.i_aux);
    const sentinel_out: C.LoopIntOut = .{ .main_sum = 11, .aux_sum = 22, .final_acc = 33, .completed = 44, .fault_pass = 55 };

    const exp_s = setupIntSlices(c.alias, c.n, pool.i_src, pool.i_work, pool.i_dst_exp);
    var in_exp = base_in;
    in_exp.src = exp_s.src;
    in_exp.aux = if (c.n > 0) pool.i_aux.ptr else null;
    in_exp.dst = exp_s.dst;
    var out_exp = sentinel_out;
    const want = intOracle(in_exp, &out_exp);
    // Preserve expected dst bytes in i_dst_exp[0..c.n]
    if (c.n > 0 and c.alias != .disjoint) @memcpy(pool.i_dst_exp[0..c.n], exp_s.check_slice);

    const got_s = setupIntSlices(c.alias, c.n, pool.i_src, pool.i_work, pool.i_dst_got);
    var in_got = base_in;
    in_got.src = got_s.src;
    in_got.aux = if (c.n > 0) pool.i_aux.ptr else null;
    in_got.dst = got_s.dst;
    var out_got = sentinel_out;
    const status = try call(&in_got, &out_got, &loop_int_pipeline, stack);
    if (status != @backingInt(want) or
        !std.mem.eql(u8, std.mem.asBytes(&out_exp), std.mem.asBytes(&out_got)) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(pool.i_dst_exp[0..c.n]), std.mem.sliceAsBytes(got_s.check_slice)))
        return error.WrongIntResult;

    if (timed_idx) |idx| for (0..support.samples) |_| {
        const s = setupIntSlices(c.alias, c.n, pool.i_src, pool.i_work, pool.i_dst_got);
        in_got.src = s.src;
        in_got.dst = s.dst;
        out_got = sentinel_out;
        const t0 = try support.now();
        const st = loop_int_pipeline(&in_got, &out_got);
        const t1 = try support.now();
        try support.checkControls(support.Fp.read());
        if (st != status or
            !std.mem.eql(u8, std.mem.asBytes(&out_exp), std.mem.asBytes(&out_got)) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(pool.i_dst_exp[0..c.n]), std.mem.sliceAsBytes(s.check_slice)))
            return error.WrongIntResult;
        try sample(idx, t1 - t0);
    };
}

fn setupFpSlices(alias: C.AliasKind, n: usize, a_init: []const f64, work: []f64, dst_out: []f64) struct { a: ?[*]const f64, dst: ?[*]f64, check_slice: []f64 } {
    const sentinel: f64 = @bitCast(@as(u64, 0x7ff8_0000_0000_cafe));
    if (n == 0) return .{ .a = null, .dst = null, .check_slice = dst_out[0..0] };
    switch (alias) {
        .disjoint => {
            @memset(dst_out[0..n], sentinel);
            return .{ .a = a_init.ptr, .dst = dst_out.ptr, .check_slice = dst_out[0..n] };
        },
        .inplace => {
            @memcpy(work[0..n], a_init[0..n]);
            return .{ .a = work.ptr, .dst = work.ptr, .check_slice = work[0..n] };
        },
        .forward1 => {
            @memcpy(work[0 .. n + 1], a_init[0 .. n + 1]);
            return .{ .a = work.ptr, .dst = work[1..].ptr, .check_slice = work[1 .. n + 1] };
        },
        .forward3 => {
            @memcpy(work[0 .. n + 3], a_init[0 .. n + 3]);
            return .{ .a = work.ptr, .dst = work[3..].ptr, .check_slice = work[3 .. n + 3] };
        },
        .backward1 => {
            @memcpy(work[0 .. n + 1], a_init[0 .. n + 1]);
            return .{ .a = work[1..].ptr, .dst = work.ptr, .check_slice = work[0..n] };
        },
    }
}

fn runFpCase(pool: *Pool, c: C.FpCase, seed: u32, mode_idx: usize, stack: usize, timed_idx: ?usize) !void {
    const base_in = C.fillFp(c, seed, mode_idx, pool.f_a, pool.f_b, pool.f_c);
    const sentinel_out: C.LoopFpOut = .{ .ordered_sum = -999.0, .bit_sum = 13, .bit_xor = 17, .count = 19 };

    const exp_s = setupFpSlices(c.alias, c.n, pool.f_a, pool.f_work, pool.f_dst_exp);
    var in_exp = base_in;
    in_exp.a = exp_s.a;
    in_exp.b = if (c.n > 0) pool.f_b.ptr else null;
    in_exp.c = if (c.n > 0) pool.f_c.ptr else null;
    in_exp.dst = exp_s.dst;
    var out_exp = sentinel_out;
    const want = fpOracle(in_exp, &out_exp);
    if (c.n > 0 and c.alias != .disjoint) @memcpy(pool.f_dst_exp[0..c.n], exp_s.check_slice);

    const got_s = setupFpSlices(c.alias, c.n, pool.f_a, pool.f_work, pool.f_dst_got);
    var in_got = base_in;
    in_got.a = got_s.a;
    in_got.b = if (c.n > 0) pool.f_b.ptr else null;
    in_got.c = if (c.n > 0) pool.f_c.ptr else null;
    in_got.dst = got_s.dst;
    var out_got = sentinel_out;
    const status = try call(&in_got, &out_got, &loop_fp_blend, stack);
    if (status != @backingInt(want) or
        !std.mem.eql(u8, std.mem.asBytes(&out_exp), std.mem.asBytes(&out_got)) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(pool.f_dst_exp[0..c.n]), std.mem.sliceAsBytes(got_s.check_slice)))
        return error.WrongFpResult;

    if (timed_idx) |idx| for (0..support.samples) |_| {
        const s = setupFpSlices(c.alias, c.n, pool.f_a, pool.f_work, pool.f_dst_got);
        in_got.a = s.a;
        in_got.dst = s.dst;
        out_got = sentinel_out;
        const t0 = try support.now();
        const st = loop_fp_blend(&in_got, &out_got);
        const t1 = try support.now();
        try support.checkControls(support.Fp.read());
        if (st != status or
            !std.mem.eql(u8, std.mem.asBytes(&out_exp), std.mem.asBytes(&out_got)) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(pool.f_dst_exp[0..c.n]), std.mem.sliceAsBytes(s.check_slice)))
            return error.WrongFpResult;
        try sample(idx, t1 - t0);
    };
}

fn runCallCase(pool: *Pool, c: C.CallCase, seed: u32, mode_idx: usize, stack: usize, timed_idx: ?usize) !void {
    var init_params: C.LoopParams = .{};
    var init_state: C.LoopState = .{};
    const base_in = C.fillCall(c, seed, mode_idx, pool.r_init[0..c.n], &init_params, &init_state);
    const cb: ?C.LoopCallback = if (c.mode == .callback) @ptrCast(&alignCheckCallback) else null;
    const sentinel_out: C.LoopCallOut = .{ .digest = 777, .completed = 888, .fault_pass = 999 };

    @memcpy(pool.r_exp[0..c.n], pool.r_init[0..c.n]);
    var p_exp = init_params;
    var s_exp = init_state;
    var in_exp = base_in;
    in_exp.recs = if (c.n > 0) pool.r_exp.ptr else null;
    in_exp.params = &p_exp;
    in_exp.state = &s_exp;
    in_exp.callback = if (c.mode == .callback) &defaultCallback else null;
    var out_exp = sentinel_out;
    const want = callOracle(in_exp, &out_exp);

    @memcpy(pool.r_got[0..c.n], pool.r_init[0..c.n]);
    var p_got = init_params;
    var s_got = init_state;
    var in_got = base_in;
    in_got.recs = if (c.n > 0) pool.r_got.ptr else null;
    in_got.params = &p_got;
    in_got.state = &s_got;
    in_got.callback = cb;
    var out_got = sentinel_out;
    const status = try call(&in_got, &out_got, &loop_cross_call, stack);
    if (status != want or
        !std.mem.eql(u8, std.mem.asBytes(&out_exp), std.mem.asBytes(&out_got)) or
        !std.mem.eql(u8, std.mem.asBytes(&p_exp), std.mem.asBytes(&p_got)) or
        !std.mem.eql(u8, std.mem.asBytes(&s_exp), std.mem.asBytes(&s_got)) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(pool.r_exp[0..c.n]), std.mem.sliceAsBytes(pool.r_got[0..c.n])))
        return error.WrongCallResult;

    if (timed_idx) |idx| for (0..support.samples) |_| {
        @memcpy(pool.r_got[0..c.n], pool.r_init[0..c.n]);
        p_got = init_params;
        s_got = init_state;
        out_got = sentinel_out;
        const t0 = try support.now();
        const st = loop_cross_call(&in_got, &out_got);
        const t1 = try support.now();
        try support.checkControls(support.Fp.read());
        if (st != status or
            !std.mem.eql(u8, std.mem.asBytes(&out_exp), std.mem.asBytes(&out_got)) or
            !std.mem.eql(u8, std.mem.asBytes(&p_exp), std.mem.asBytes(&p_got)) or
            !std.mem.eql(u8, std.mem.asBytes(&s_exp), std.mem.asBytes(&s_got)))
            return error.WrongCallResult;
        try sample(idx, t1 - t0);
    };
}

fn verifyExtra(pool: *Pool, seed: u32, stack: usize) !void {
    // 1. Null and bad-argument checks leave output sentinels untouched
    var iout: C.LoopIntOut = .{ .main_sum = 101, .aux_sum = 102, .final_acc = 103, .completed = 104, .fault_pass = 105 };
    const iout_init = iout;
    if (try call(null, &iout, &loop_int_pipeline, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&iout), std.mem.asBytes(&iout_init))) return error.WrongBadArgs;
    if (try call(&C.LoopIntIn{ .n = 1, .passes = 1 }, &iout, &loop_int_pipeline, stack) != 1) return error.WrongBadArgs;
    if (try call(&C.LoopIntIn{ .n = 0, .passes = 0 }, &iout, &loop_int_pipeline, stack) != 1) return error.WrongBadArgs;
    if (try call(&C.LoopIntIn{ .n = 1, .passes = 1, .mode = 1, .src = pool.i_src.ptr, .dst = pool.i_dst_got.ptr, .clamp_lo = 10, .clamp_hi = 5 }, &iout, &loop_int_pipeline, stack) != 1) return error.WrongBadArgs;
    if (!std.mem.eql(u8, std.mem.asBytes(&iout), std.mem.asBytes(&iout_init))) return error.BadArgsMutatedOut;

    var fout: C.LoopFpOut = .{ .ordered_sum = 1.25, .bit_sum = 201, .bit_xor = 202, .count = 203 };
    const fout_init = fout;
    if (try call(null, &fout, &loop_fp_blend, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&fout), std.mem.asBytes(&fout_init))) return error.WrongBadArgs;
    if (try call(&C.LoopFpIn{ .n = 0, .passes = 1, .pad = 1 }, &fout, &loop_fp_blend, stack) != 1) return error.WrongBadArgs;
    if (!std.mem.eql(u8, std.mem.asBytes(&fout), std.mem.asBytes(&fout_init))) return error.BadArgsMutatedOut;

    var cout: C.LoopCallOut = .{ .digest = 301, .completed = 302, .fault_pass = 303 };
    const cout_init = cout;
    if (try call(null, &cout, &loop_cross_call, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&cout), std.mem.asBytes(&cout_init))) return error.WrongBadArgs;
    var p0: C.LoopParams = .{};
    var s0: C.LoopState = .{};
    if (try call(&C.LoopCallIn{ .params = &p0, .state = &s0, .mode = 2, .callback = null }, &cout, &loop_cross_call, stack) != 1) return error.WrongBadArgs;
    if (try call(&C.LoopCallIn{ .params = &p0, .state = &s0, .mode = 0, .callback = &defaultCallback }, &cout, &loop_cross_call, stack) != 1) return error.WrongBadArgs;
    if (!std.mem.eql(u8, std.mem.asBytes(&cout), std.mem.asBytes(&cout_init))) return error.BadArgsMutatedOut;

    // 2. Odd & prime tail lengths across all modes and overlap distances
    const lengths = [_]u32{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33 };
    const aliases = [_]C.AliasKind{ .disjoint, .inplace, .forward1, .forward3, .backward1 };
    for (lengths, 0..) |len, li| {
        for (aliases, 0..) |al, ai| {
            try runIntCase(pool, .{ .n = len, .passes = 2, .mode = .affine, .narrow = (li & 1) == 0 and al == .disjoint, .alias = al }, seed, 200 + li * 7 + ai, stack, null);
            try runFpCase(pool, .{ .n = len, .passes = 2, .mode = .vector_clamp, .alias = al, .traps = true }, seed, 400 + li * 7 + ai, stack, null);
            try runFpCase(pool, .{ .n = len, .passes = 2, .mode = .select, .alias = al, .traps = true }, seed, 600 + li * 7 + ai, stack, null);
        }
        try runIntCase(pool, .{ .n = len, .passes = 2, .mode = .recurrence }, seed, 800 + li, stack, null);
        try runIntCase(pool, .{ .n = len, .passes = 1, .mode = .floordiv, .div_kind = .invariant }, seed, 850 + li, stack, null);
        try runIntCase(pool, .{ .n = len, .passes = 1, .mode = .floordiv, .div_kind = .const7 }, seed, 900 + li, stack, null);
        try runIntCase(pool, .{ .n = len, .passes = 1, .mode = .floordiv, .div_kind = .array, .fault_zero = (len >= 5) }, seed, 950 + li, stack, null);
        try runFpCase(pool, .{ .n = len, .passes = 1, .mode = .ordered_sum, .cancel = (len >= 8) }, seed, 1000 + li, stack, null);
        try runCallCase(pool, .{ .n = len, .passes = 2, .mode = .pure_hoist }, seed, 1050 + li, stack, null);
        try runCallCase(pool, .{ .n = len, .passes = 2, .mode = .stateful_effect }, seed, 1100 + li, stack, null);
    }

    // 2b. Custom non-canonical NaN payload preservation in vector clamp and select
    {
        const nan1: f64 = @bitCast(@as(u64, 0x7ff8_0000_0000_1234));
        const nan2: f64 = @bitCast(@as(u64, 0xfff8_0000_0000_5678));
        const fa = [_]f64{ nan1, 1.5, -0.0, 0.0, nan2 };
        const fb = [_]f64{ 2.5, nan2, -0.0, 0.0, 3.0 };
        const fc = [_]f64{ 1.25, 0.5, 0.0, -0.0, 1.0 };
        var fexp: [5]f64 = undefined;
        var fgot: [5]f64 = undefined;
        var oe: C.LoopFpOut = .{};
        var og: C.LoopFpOut = .{};
        var fin: C.LoopFpIn = .{ .a = &fa, .b = &fb, .c = &fc, .dst = &fexp, .alpha = 1.0, .beta = 0.0, .lo = 0.0, .hi = -0.0, .n = 5, .passes = 1, .mode = 0 };
        _ = fpOracle(fin, &oe);
        fin.dst = &fgot;
        if (try call(&fin, &og, &loop_fp_blend, stack) != 0 or
            !std.mem.eql(u8, std.mem.asBytes(&oe), std.mem.asBytes(&og)) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(&fexp), std.mem.sliceAsBytes(&fgot)))
            return error.WrongNanPayload;
        fin.mode = 2;
        fin.dst = &fexp;
        _ = fpOracle(fin, &oe);
        fin.dst = &fgot;
        if (try call(&fin, &og, &loop_fp_blend, stack) != 0 or
            !std.mem.eql(u8, std.mem.asBytes(&oe), std.mem.asBytes(&og)) or
            !std.mem.eql(u8, std.mem.sliceAsBytes(&fexp), std.mem.sliceAsBytes(&fgot)))
            return error.WrongNanSelect;
    }

    // 3. Exhaustive signed floor_divmod edges including INT64_MIN / -1, negative divisors, div-by-zero prefix
    const edge_x = [_]i64{ std.math.minInt(i64), std.math.minInt(i64), std.math.minInt(i64) + 1, std.math.maxInt(i64), -13, -7, -1, 0, 1, 7, 13, 14 };
    const edge_d = [_]i64{ -1, 2, -2, -7, 7, -7, 7, -3, -7, -7, -7, 0 };
    @memcpy(pool.i_src[0..edge_x.len], &edge_x);
    @memcpy(pool.i_aux[0..edge_d.len], &edge_d);
    const sent: i64 = @bitCast(@as(u64, 0xdead_beef_cafe_babe));
    @memset(pool.i_dst_exp[0..edge_x.len], sent);
    @memset(pool.i_dst_got[0..edge_x.len], sent);
    var in_e: C.LoopIntIn = .{ .src = pool.i_src.ptr, .aux = pool.i_aux.ptr, .dst = pool.i_dst_exp.ptr, .n = edge_x.len, .passes = 1, .mode = 2, .div_kind = 2 };
    var out_e: C.LoopIntOut = .{};
    const st_e = intOracle(in_e, &out_e);
    in_e.dst = pool.i_dst_got.ptr;
    var out_g: C.LoopIntOut = .{};
    const st_g = try call(&in_e, &out_g, &loop_int_pipeline, stack);
    if (st_g != @backingInt(st_e) or st_g != @backingInt(C.Status.div_zero) or
        out_g.completed != edge_x.len - 1 or
        !std.mem.eql(u8, std.mem.asBytes(&out_e), std.mem.asBytes(&out_g)) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(pool.i_dst_exp[0..edge_x.len]), std.mem.sliceAsBytes(pool.i_dst_got[0..edge_x.len])))
        return error.WrongFloorDivEdge;

    // 4. Recurrence div-by-zero with n > 0 vs n == 0
    in_e = .{ .src = pool.i_src.ptr, .dst = pool.i_dst_got.ptr, .divisor = 0, .clamp_lo = -10, .clamp_hi = 10, .n = 4, .passes = 1, .mode = 1 };
    if (try call(&in_e, &out_g, &loop_int_pipeline, stack) != @backingInt(C.Status.div_zero) or out_g.completed != 0) return error.WrongRecDivZero;
    in_e.n = 0;
    in_e.src = null;
    in_e.dst = null;
    if (try call(&in_e, &out_g, &loop_int_pipeline, stack) != 0) return error.WrongEmptyRec;

    // 5. Invalid record tag mid-array and callback error mid-array with exact prefix preservation
    const p_cb: C.LoopParams = .{ .scale = 3, .bias = 11, .divisor = 5, .clamp_lo = -1000, .clamp_hi = 1000, .gain = 1.0 };
    const s_cb: C.LoopState = .{ .acc = 7, .count = 0, .wsum = 0.0, .events = 0 };
    for (0..12) |i| {
        pool.r_init[i] = .{ .key = @intCast(i * 3), .val = @intCast(i + 1), .weight = 1.5, .tag = @intCast(i & 3), .flags = @intCast(i & 1) };
    }
    pool.r_init[7].tag = 9; // invalid tag mid-array
    @memcpy(pool.r_exp[0..12], pool.r_init[0..12]);
    @memcpy(pool.r_got[0..12], pool.r_init[0..12]);
    var p1 = p_cb;
    var s1 = s_cb;
    var p2 = p_cb;
    var s2 = s_cb;
    var co1: C.LoopCallOut = .{};
    var co2: C.LoopCallOut = .{};
    const st1 = callOracle(.{ .recs = pool.r_exp.ptr, .params = &p1, .state = &s1, .n = 12, .passes = 1, .mode = 0 }, &co1);
    const st2 = try call(&C.LoopCallIn{ .recs = pool.r_got.ptr, .params = &p2, .state = &s2, .n = 12, .passes = 1, .mode = 0 }, &co2, &loop_cross_call, stack);
    if (st2 != st1 or st2 != 1 or co2.completed != 7 or
        !std.mem.eql(u8, std.mem.asBytes(&co1), std.mem.asBytes(&co2)) or
        !std.mem.eql(u8, std.mem.asBytes(&s1), std.mem.asBytes(&s2)) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(pool.r_exp[0..12]), std.mem.sliceAsBytes(pool.r_got[0..12])))
        return error.WrongBadTagPrefix;

    // Callback error mid-array
    pool.r_init[7].tag = 1;
    @memcpy(pool.r_exp[0..12], pool.r_init[0..12]);
    @memcpy(pool.r_got[0..12], pool.r_init[0..12]);
    p1 = p_cb;
    s1 = s_cb;
    p2 = p_cb;
    s2 = s_cb;
    const st3 = callOracle(.{ .recs = pool.r_exp.ptr, .params = &p1, .state = &s1, .callback = &faultCallback, .n = 12, .passes = 1, .mode = 2 }, &co1);
    const st4 = try call(&C.LoopCallIn{ .recs = pool.r_got.ptr, .params = &p2, .state = &s2, .callback = &faultCallback, .n = 12, .passes = 1, .mode = 2 }, &co2, &loop_cross_call, stack);
    if (st4 != st3 or st4 != @backingInt(C.Status.callback_err) or co2.completed != 5 or
        !std.mem.eql(u8, std.mem.asBytes(&co1), std.mem.asBytes(&co2)) or
        !std.mem.eql(u8, std.mem.asBytes(&p1), std.mem.asBytes(&p2)) or
        !std.mem.eql(u8, std.mem.asBytes(&s1), std.mem.asBytes(&s2)) or
        !std.mem.eql(u8, std.mem.sliceAsBytes(pool.r_exp[0..12]), std.mem.sliceAsBytes(pool.r_got[0..12])))
        return error.WrongCallbackFault;
}

fn diagnostic(index: usize, err: anyerror) !void {
    var buf: [160]u8 = undefined;
    try support.writeAll(2, try std.mem.print(&buf, "cross-call-loop region {d}: {s}\n", .{ index + 1, @errorName(err) }));
}

fn run(allocator: std.mem.Allocator, seed: u32, timed: bool) !void {
    const stack = try guardedStack();
    var pool = try Pool.init(allocator);
    try restrict();
    support.Fp.prepare();
    try verifyExtra(&pool, seed, stack);
    for (0..C.modes) |i| {
        const mode = if (timed) i else null;
        switch (C.make(i, seed)) {
            .int_pipe => |c| runIntCase(&pool, c, seed, i, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
            .fp_blend => |c| runFpCase(&pool, c, seed, i, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
            .cross_call => |c| runCallCase(&pool, c, seed, i, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
        }
    }
    if (!timed) {
        var buf: [96]u8 = undefined;
        try support.writeAll(1, try std.mem.print(&buf, "{d} regions and argument/ABI/IEEE/alias checks passed\n", .{C.modes}));
    }
}

fn writeInput(allocator: std.mem.Allocator, fd: c_int, seed: u32, mode: usize, full: bool) !void {
    var pool = try Pool.init(allocator);
    switch (C.make(mode, seed)) {
        .int_pipe => |c| {
            const in = C.fillInt(c, seed, mode, pool.i_src, pool.i_aux);
            const total = c.n + C.aliasExtra(c.alias);
            var hdr: C.WireHeader = .{
                .kind = 0,
                .n = c.n,
                .passes = c.passes,
                .mode = in.mode,
                .extra = in.div_kind,
                .alias_kind = @backingInt(c.alias),
                .full = @intFromBool(full or c.full),
                .flags = 0,
            };
            hdr.words[0] = @bitCast(in.mul);
            hdr.words[1] = @bitCast(in.add);
            hdr.words[2] = @bitCast(in.divisor);
            hdr.words[3] = @bitCast(in.clamp_lo);
            hdr.words[4] = @bitCast(in.clamp_hi);
            hdr.words[5] = @bitCast(in.init_acc);
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (total > 0) try support.writeAll(fd, std.mem.sliceAsBytes(pool.i_src[0..total]));
            if (c.mode == .floordiv and c.div_kind == .array and c.n > 0) {
                try support.writeAll(fd, std.mem.sliceAsBytes(pool.i_aux[0..c.n]));
            }
        },
        .fp_blend => |c| {
            const in = C.fillFp(c, seed, mode, pool.f_a, pool.f_b, pool.f_c);
            const total = c.n + C.aliasExtra(c.alias);
            var hdr: C.WireHeader = .{
                .kind = 1,
                .n = c.n,
                .passes = c.passes,
                .mode = in.mode,
                .extra = 0,
                .alias_kind = @backingInt(c.alias),
                .full = @intFromBool(full or c.full),
                .flags = 0,
            };
            hdr.words[0] = @bitCast(in.alpha);
            hdr.words[1] = @bitCast(in.beta);
            hdr.words[2] = @bitCast(in.lo);
            hdr.words[3] = @bitCast(in.hi);
            hdr.words[4] = @bitCast(in.init_sum);
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (total > 0) try support.writeAll(fd, std.mem.sliceAsBytes(pool.f_a[0..total]));
            if (c.n > 0) {
                try support.writeAll(fd, std.mem.sliceAsBytes(pool.f_b[0..c.n]));
                try support.writeAll(fd, std.mem.sliceAsBytes(pool.f_c[0..c.n]));
            }
        },
        .cross_call => |c| {
            var params: C.LoopParams = .{};
            var state: C.LoopState = .{};
            _ = C.fillCall(c, seed, mode, pool.r_init[0..c.n], &params, &state);
            var hdr: C.WireHeader = .{
                .kind = 2,
                .n = c.n,
                .passes = c.passes,
                .mode = @backingInt(c.mode),
                .extra = 0,
                .alias_kind = 0,
                .full = @intFromBool(full or c.full),
                .flags = 0,
            };
            hdr.words[0] = @bitCast(params.scale);
            hdr.words[1] = @bitCast(params.bias);
            hdr.words[2] = @bitCast(params.divisor);
            hdr.words[3] = @bitCast(params.clamp_lo);
            hdr.words[4] = @bitCast(params.clamp_hi);
            hdr.words[5] = @bitCast(params.gain);
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            try support.writeAll(fd, std.mem.asBytes(&state));
            if (c.n > 0) try support.writeAll(fd, std.mem.sliceAsBytes(pool.r_init[0..c.n]));
        },
    }
}

fn modeList() !void {
    var buf: [48]u8 = undefined;
    for (0..C.modes) |i| try support.writeAll(1, try std.mem.print(&buf, "{d}\n", .{i + 1}));
}

fn cli(argc: c_int, argv: [*]const [*:0]const u8) !void {
    if (argc < 2 or argc > 6) return error.BadUsage;
    const allocator = std.heap.page_allocator;
    const seed = try support.parseSeed(argv[1]);
    if (argc == 2) return run(allocator, seed, true);
    const command = std.mem.span(argv[2]);
    if (argc == 3 and std.mem.eql(u8, command, "verify")) return run(allocator, seed, false);
    if (argc == 3 and std.mem.eql(u8, command, "cases")) return modeList();
    if (argc >= 4 and std.mem.eql(u8, command, "input")) {
        const i = try support.parseSeed(argv[3]);
        if (i == 0 or i > C.modes) return error.BadUsage;
        if (argc == 4) return writeInput(allocator, 1, seed, i - 1, false);
        const full = argc == 6 and std.mem.eql(u8, std.mem.span(argv[5]), "full");
        if (argc == 6 and !full) return error.BadUsage;
        const fd = std.os.linux.open(argv[4], .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd >= 0 -% @as(usize, 4095)) return error.OpenFailed;
        defer _ = std.os.linux.close(@intCast(fd));
        return writeInput(allocator, @intCast(fd), seed, i - 1, full);
    }
    return error.BadUsage;
}

fn mainC(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    cli(argc, argv) catch |err| {
        var buf: [128]u8 = undefined;
        const msg = std.mem.print(&buf, "judge error: {s}\n", .{@errorName(err)}) catch "judge error\n";
        support.writeAll(2, msg) catch {};
        return 1;
    };
    return 0;
}

comptime {
    if (!builtin.is_test) @export(&mainC, .{ .name = "main" });
}

test "oracle IEEE-754 FMA separation and cancellation order" {
    // 1. FMA vs separate mul+add divergence inside [0, 2]
    const a = [_]f64{ 1.0 + 0x1p-27, -0.0 };
    const b = [_]f64{ -0.5, -0.0 };
    const c = [_]f64{ 0.0, 0.0 };
    var dst = [_]f64{ 0.0, 0.0 };
    var out: C.LoopFpOut = .{};
    const st = fpOracle(.{
        .a = &a,
        .b = &b,
        .c = &c,
        .dst = &dst,
        .alpha = 1.0 - 0x1p-27,
        .beta = 0.5,
        .lo = 0.0,
        .hi = 2.0,
        .n = 2,
        .passes = 1,
        .mode = 0,
    }, &out);
    try std.testing.expectEqual(C.Status.ok, st);
    // Exact separate mul+add yields 0.5 (0x3fe0000000000000), NOT 0.5 - 2^-54!
    try std.testing.expectEqual(@as(u64, 0x3fe0_0000_0000_0000), @as(u64, @bitCast(dst[0])));
    // -0.0 < +0.0 is false -> preserves -0.0 sign bit!
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(dst[1])));

    // 2. Strict left-to-right cancellation order
    const ca = [_]f64{ 0, 0, 0, 0 };
    const cb = [_]f64{ 0x1p54, 1.0, -0x1p54, 1.0 };
    var cdst = [_]f64{ 0, 0, 0, 0 };
    const st2 = fpOracle(.{
        .a = &ca,
        .b = &cb,
        .c = &ca,
        .dst = &cdst,
        .alpha = 1.0,
        .beta = 0.0,
        .n = 4,
        .passes = 1,
        .mode = 1,
    }, &out);
    try std.testing.expectEqual(C.Status.ok, st2);
    try std.testing.expectEqual(@as(f64, 1.0), out.ordered_sum);
}

test "oracle floorDivMod edge cases" {
    try std.testing.expectEqual(DivMod{ .q = std.math.minInt(i64), .r = 0 }, floorDivMod(std.math.minInt(i64), -1));
    try std.testing.expectEqual(DivMod{ .q = -2, .r = 1 }, floorDivMod(-13, 7));
    try std.testing.expectEqual(DivMod{ .q = 1, .r = -6 }, floorDivMod(-13, -7));
    try std.testing.expectEqual(DivMod{ .q = -2, .r = -1 }, floorDivMod(13, -7));
    try std.testing.expectEqual(DivMod{ .q = 1, .r = 6 }, floorDivMod(13, 7));
}
