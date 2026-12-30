const std = @import("std");
const builtin = @import("builtin");
const C = @import("cases.zig");
const support = @import("ring_common");
pub const debug = @import("jit_unwind").debug;

extern fn ba_bulk_fill(?*const C.BaBulkIn, ?*C.BaBulkOut) callconv(.c) u32;
extern fn ba_strided_sweep(?*const C.BaStrideIn, ?*C.BaStrideOut) callconv(.c) u32;
extern fn ba_dynamic_ops(?*const C.BaDynIn) callconv(.c) u32;
extern fn ba_round_churn(?*const C.BaChurnIn, ?*C.BaChurnOut) callconv(.c) u32;

inline fn mix64(h: u64, x: u64) u64 {
    return (h ^ x) *% 0x9e3779b185ebca87 +% 0x517cc1b727220a95;
}

// Reference border(S) directly implementing the exact TASK.md specification.
fn borderSlice(buf: []const u8) u64 {
    var bins: [22]u32 = @splat(0);
    for (buf, 0..) |v, idx0| {
        if (v != 0) {
            const k: u32 = @intCast(idx0 + 1);
            const b: usize = 31 - @as(usize, @clz(k));
            bins[b] += 1;
        }
    }
    return borderFromBins(buf, &bins);
}

fn isPresent(buf: []const u8, k: u64) bool {
    if (k == 0 or k > buf.len) return false;
    return buf[@intCast(k - 1)] != 0;
}

fn borderFromBins(buf: []const u8, bins: *const [22]u32) u64 {
    var sum: u64 = @as(u64, bins[0]) + @as(u64, bins[1]) + @as(u64, bins[2]);
    var best_p: u64 = if (sum > 4) 8 else 0;
    var m: usize = 4;
    while (m <= 22) : (m += 1) {
        sum += bins[m - 1];
        const p: u64 = @as(u64, 1) << @intCast(m);
        if (sum > (p >> 1)) best_p = p;
    }

    if (best_p > 0 and !isPresent(buf, best_p - 1)) {
        var lo: u64 = 0;
        var hi: u64 = best_p - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (!isPresent(buf, mid)) {
                hi = mid;
            } else {
                lo = mid;
            }
        }
        return lo;
    } else {
        var i: u64 = if (best_p > 0) best_p - 1 else 0;
        var j: u64 = i + 1;
        while (isPresent(buf, j)) {
            i = j;
            j = j * 2;
        }
        while (j - i > 1) {
            const mid = i + (j - i) / 2;
            if (!isPresent(buf, mid)) {
                j = mid;
            } else {
                i = mid;
            }
        }
        return i;
    }
}

fn bulkOracle(allocator: std.mem.Allocator, in: C.BaBulkIn, out: *C.BaBulkOut) !C.Status {
    if (in.n > 2000000 or in.fill_count > 32 or in.patch_count > 1024 or in.query_count > 65536)
        return .bad_args;
    if ((in.fill_count > 0 and in.fills == null) or
        (in.patch_count > 0 and in.patches == null) or
        (in.query_count > 0 and in.queries == null))
        return .bad_args;

    const fills = if (in.fill_count == 0) &[_]C.BaFillCmd{} else in.fills.?[0..in.fill_count];
    const patches = if (in.patch_count == 0) &[_]C.BaPatch{} else in.patches.?[0..in.patch_count];
    const queries = if (in.query_count == 0) &[_]i64{} else in.queries.?[0..in.query_count];

    var total_fill_writes: u64 = 0;
    for (fills) |f| {
        if (f.pad != 0 or f.val > C.BA_TRUE or f.stop > in.n) return .bad_args;
        if (f.start <= f.stop) {
            if (f.start == 0) return .bad_args;
            total_fill_writes += @as(u64, f.stop - f.start) + 1;
            if (total_fill_writes > 4000000) return .bad_args;
        }
    }
    for (patches) |p| {
        if (p.pad != 0 or p.val > C.BA_TRUE or p.index < 1 or p.index > @as(i64, in.n))
            return .bad_args;
    }

    const buf = try allocator.alloc(u8, in.n);
    defer allocator.free(buf);
    @memset(buf, 0);

    var writes: u64 = 0;
    for (fills) |f| {
        if (f.start <= f.stop) {
            const len: usize = @as(usize, f.stop - f.start) + 1;
            @memset(buf[f.start - 1 .. f.stop], @intCast(f.val));
            writes += len;
        }
    }
    for (patches) |p| {
        buf[@intCast(p.index - 1)] = @intCast(p.val);
        writes += 1;
    }

    var true_count: u64 = 0;
    var false_count: u64 = 0;
    for (buf) |v| {
        if (v == C.BA_TRUE) true_count += 1 else if (v == C.BA_FALSE) false_count += 1;
    }
    var h: u64 = 0;
    for (queries) |q| {
        const s: u64 = if (q >= 1 and q <= @as(i64, in.n)) buf[@intCast(q - 1)] else 0;
        h = mix64(h, s);
    }
    out.* = .{
        .border = borderSlice(buf),
        .true_count = true_count,
        .false_count = false_count,
        .query_digest = h,
        .writes = writes,
    };
    return .ok;
}

fn strideOracle(allocator: std.mem.Allocator, in: C.BaStrideIn, out: *C.BaStrideOut) !C.Status {
    if (in.n > 1048576 or in.sweep_count > 256 or in.query_count > 65536 or in.init_val > C.BA_TRUE)
        return .bad_args;
    if ((in.sweep_count > 0 and in.sweeps == null) or (in.query_count > 0 and in.queries == null))
        return .bad_args;

    const sweeps = if (in.sweep_count == 0) &[_]C.BaSweep{} else in.sweeps.?[0..in.sweep_count];
    const queries = if (in.query_count == 0) &[_]i64{} else in.queries.?[0..in.query_count];

    for (sweeps) |sw| {
        if (sw.pad != 0 or sw.val > C.BA_TRUE or sw.step == 0 or sw.stop > in.n or sw.cond_idx > in.n)
            return .bad_args;
        if (sw.start <= sw.stop and sw.start == 0) return .bad_args;
    }

    const buf = try allocator.alloc(u8, in.n);
    defer allocator.free(buf);
    var writes: u64 = 0;
    if (in.n > 0 and in.init_val != C.BA_ABSENT) {
        @memset(buf, @intCast(in.init_val));
        writes += in.n;
    } else {
        @memset(buf, 0);
    }

    for (sweeps) |sw| {
        if (sw.cond_idx != 0 and buf[sw.cond_idx - 1] != C.BA_TRUE) continue;
        if (sw.start <= sw.stop) {
            var idx: u64 = sw.start;
            while (idx <= sw.stop) : (idx += sw.step) {
                buf[@intCast(idx - 1)] = @intCast(sw.val);
                writes += 1;
            }
        }
    }

    var true_count: u64 = 0;
    var false_count: u64 = 0;
    for (buf) |v| {
        if (v == C.BA_TRUE) true_count += 1 else if (v == C.BA_FALSE) false_count += 1;
    }
    var h: u64 = 0;
    for (queries) |q| {
        const s: u64 = if (q >= 1 and q <= @as(i64, in.n)) buf[@intCast(q - 1)] else 0;
        h = mix64(h, s);
    }
    out.* = .{
        .border = borderSlice(buf),
        .true_count = true_count,
        .false_count = false_count,
        .spot_digest = h,
        .writes = writes,
    };
    return .ok;
}

const DynSeq = struct {
    data: []u8 = &.{},
    bins: [22]u32 = @splat(0),

    fn deinit(self: *DynSeq, allocator: std.mem.Allocator) void {
        if (self.data.len > 0) allocator.free(self.data);
    }

    fn write(self: *DynSeq, allocator: std.mem.Allocator, idx: usize, val: u8) !void {
        if (idx > self.data.len) {
            if (val == 0) return;
            var new_cap: usize = @max(@as(usize, 256), self.data.len * 2);
            while (new_cap < idx) new_cap *= 2;
            if (new_cap > 2000000) new_cap = 2000000;
            const next = try allocator.alloc(u8, new_cap);
            if (self.data.len > 0) {
                @memcpy(next[0..self.data.len], self.data);
                allocator.free(self.data);
            }
            @memset(next[self.data.len..], 0);
            self.data = next;
        }
        const old = self.data[idx - 1];
        self.data[idx - 1] = val;
        const b: usize = 31 - @as(usize, @clz(@as(u32, @intCast(idx))));
        if (old == 0 and val != 0) self.bins[b] += 1 else if (old != 0 and val == 0) self.bins[b] -= 1;
    }

    fn read(self: *const DynSeq, index: i64) u64 {
        if (index < 1 or index > @as(i64, @intCast(self.data.len))) return 0;
        return self.data[@intCast(index - 1)];
    }

    fn border(self: *const DynSeq) u64 {
        return borderFromBins(self.data, &self.bins);
    }
};

fn dynOracle(allocator: std.mem.Allocator, ops: []const C.BaDynOp, obs: []C.BaDynObs, seq_count: u32) !C.Status {
    if (seq_count == 0 or seq_count > 16 or ops.len > 262144) return .bad_args;
    var seqs: [16]DynSeq = @splat(.{});
    defer for (0..seq_count) |t| seqs[t].deinit(allocator);

    for (ops, 0..) |op, i| {
        if (op.pad != 0 or op.target >= seq_count or op.action > C.BA_OP_BORDER) return .bad_args;
        var s = &seqs[op.target];
        switch (op.action) {
            C.BA_OP_READ => {
                if (op.val != 0) return .bad_args;
                obs[i] = .{ .value = s.read(op.index), .status = 0, .pad = 0 };
            },
            C.BA_OP_WRITE => {
                if (op.val > C.BA_TRUE or op.index < 1 or op.index > 2000000) return .bad_args;
                try s.write(allocator, @intCast(op.index), @intCast(op.val));
                obs[i] = .{ .value = 0, .status = 0, .pad = 0 };
            },
            C.BA_OP_BORDER => {
                if (op.val != 0) return .bad_args;
                obs[i] = .{ .value = s.border(), .status = 0, .pad = 0 };
            },
            else => unreachable,
        }
    }
    return .ok;
}

fn churnOracle(allocator: std.mem.Allocator, in: C.BaChurnIn, out: *C.BaChurnOut) !C.Status {
    if (in.pad != 0 or (in.flags & ~@as(u32, 7)) != 0 or in.rounds > 2048 or in.max_n > 262144 or
        in.strides == 0 or in.strides > 16 or @as(u64, in.rounds) * @as(u64, in.max_n) > 4194304)
        return .bad_args;
    out.* = .{};
    if (in.rounds == 0 or in.max_n == 0) return .ok;

    const buf = try allocator.alloc(u8, in.max_n);
    defer allocator.free(buf);

    var r: u32 = 1;
    while (r <= in.rounds) : (r += 1) {
        const n_r: u32 = if ((in.flags & C.BA_CHURN_VARY_SIZE) == 0 or in.max_n < 4)
            in.max_n
        else blk: {
            const lo: u32 = in.max_n / 4;
            const span: u64 = @as(u64, in.max_n - lo) + 1;
            break :blk lo + @as(u32, @intCast((@as(u64, r) * 997 + @as(u64, in.seed)) % span));
        };
        const init_r: u8 = if (((r ^ in.seed) & 1) != 0) C.BA_TRUE else C.BA_FALSE;
        @memset(buf[0..n_r], init_r);

        var k: u32 = 1;
        while (k <= in.strides) : (k += 1) {
            const step: u64 = k + 1;
            const start: u64 = if ((k & 1) != 0) step else step * 2;
            const v: u8 = if ((k & 1) != 0) C.BA_FALSE else C.BA_TRUE;
            var idx: u64 = start;
            while (idx <= n_r) : (idx += step) {
                buf[@intCast(idx - 1)] = v;
            }
        }
        if ((in.flags & C.BA_CHURN_CLEAR_HOLES) != 0 and n_r >= 8) {
            const drop: u32 = (r % 5) + 1;
            @memset(buf[n_r - drop .. n_r], 0);
        }

        var t_cnt: u64 = 0;
        var f_cnt: u64 = 0;
        for (buf[0..n_r]) |v| {
            if (v == C.BA_TRUE) t_cnt += 1 else if (v == C.BA_FALSE) f_cnt += 1;
        }
        const b = borderSlice(buf[0..n_r]);
        const s1: u64 = buf[0];
        const s2: u64 = if (n_r / 2 > 0) buf[n_r / 2 - 1] else 0;
        const s3: u64 = if (n_r > 1) buf[n_r - 2] else 0;
        const s4: u64 = buf[n_r - 1];
        const pack: u64 = s1 | (s2 << 2) | (s3 << 4) | (s4 << 6);

        out.digest = mix64(out.digest, b);
        out.digest = mix64(out.digest, t_cnt);
        out.digest = mix64(out.digest, f_cnt);
        out.digest = mix64(out.digest, pack);
        out.border_sum += b;
        out.true_sum += t_cnt;
        out.false_sum += f_cnt;
        out.completed_rounds += 1;
    }
    return .ok;
}

// Linux x86-64 seccomp: allow write(1), mmap(9), munmap(11), madvise(28), exit(60), clock_gettime(228), exit_group(231)
fn restrict() !void {
    const linux = std.os.linux;
    const Ins = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
    const Program = extern struct { len: u16, filter: [*]const Ins };
    const allow = [_]u32{ 1, 9, 11, 28, 60, 228, 231 };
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

fn call(a: ?*const anyopaque, b: ?*anyopaque, target: *const anyopaque, stack: usize) !u32 {
    const Wrapper = *const fn (?*const anyopaque, ?*anyopaque, *const anyopaque, usize) callconv(.c) i32;
    const f: Wrapper = @ptrCast(&checkedCall);
    const rc = f(a, b, target, stack);
    try support.checkControls(support.Fp.read());
    if (rc < 0) return error.BadAbi;
    return @intCast(rc);
}

fn sample(mode: usize, elapsed: u64) !void {
    var buf: [64]u8 = undefined;
    try support.writeAll(1, try std.mem.print(&buf, "1 {d} {d}\n", .{ mode, @max(@as(u64, 1), elapsed) }));
}

fn nativeBulk(allocator: std.mem.Allocator, spec: C.BulkSpec, seed: u32, stack: usize, mode: ?usize) !void {
    const fills = try allocator.alloc(C.BaFillCmd, spec.fill_count);
    defer allocator.free(fills);
    const patches = try allocator.alloc(C.BaPatch, spec.patch_count);
    defer allocator.free(patches);
    const queries = try allocator.alloc(i64, spec.query_count);
    defer allocator.free(queries);
    C.fillBulk(spec, seed, fills, patches, queries);

    const input: C.BaBulkIn = .{
        .fills = if (fills.len == 0) null else fills.ptr,
        .patches = if (patches.len == 0) null else patches.ptr,
        .queries = if (queries.len == 0) null else queries.ptr,
        .n = spec.n,
        .fill_count = spec.fill_count,
        .patch_count = spec.patch_count,
        .query_count = spec.query_count,
    };
    const sentinel: C.BaBulkOut = .{ .border = 101, .true_count = 103, .false_count = 107, .query_digest = 109, .writes = 113 };
    var expected = sentinel;
    var got = sentinel;
    const want = try bulkOracle(allocator, input, &expected);
    const status = try call(&input, &got, &ba_bulk_fill, stack);
    if (status != @backingInt(want) or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
        return error.WrongBulkResult;
    if (mode) |index| for (0..support.samples) |_| {
        got = sentinel;
        const start = try support.now();
        const measured = ba_bulk_fill(&input, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
            return error.WrongBulkResult;
        try sample(index, stop - start);
    };
}

fn nativeStride(allocator: std.mem.Allocator, spec: C.StrideSpec, seed: u32, stack: usize, mode: ?usize) !void {
    const sweeps = try allocator.alloc(C.BaSweep, spec.sweep_count);
    defer allocator.free(sweeps);
    const queries = try allocator.alloc(i64, spec.query_count);
    defer allocator.free(queries);
    C.fillStride(spec, seed, sweeps, queries);

    const input: C.BaStrideIn = .{
        .sweeps = if (sweeps.len == 0) null else sweeps.ptr,
        .queries = if (queries.len == 0) null else queries.ptr,
        .n = spec.n,
        .sweep_count = spec.sweep_count,
        .query_count = spec.query_count,
        .init_val = spec.init_val,
    };
    const sentinel: C.BaStrideOut = .{ .border = 101, .true_count = 103, .false_count = 107, .spot_digest = 109, .writes = 113 };
    var expected = sentinel;
    var got = sentinel;
    const want = try strideOracle(allocator, input, &expected);
    const status = try call(&input, &got, &ba_strided_sweep, stack);
    if (status != @backingInt(want) or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
        return error.WrongStrideResult;
    if (mode) |index| for (0..support.samples) |_| {
        got = sentinel;
        const start = try support.now();
        const measured = ba_strided_sweep(&input, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
            return error.WrongStrideResult;
        try sample(index, stop - start);
    };
}

fn nativeDyn(allocator: std.mem.Allocator, ops: []const C.BaDynOp, seqs: u32, stack: usize, mode: ?usize) !void {
    const sentinel: C.BaDynObs = .{ .value = 0xfeedfacecafebeef, .status = 77, .pad = 99 };
    const expected = try allocator.alloc(C.BaDynObs, ops.len);
    defer allocator.free(expected);
    const got = try allocator.alloc(C.BaDynObs, ops.len);
    defer allocator.free(got);
    @memset(expected, sentinel);
    @memset(got, sentinel);

    const want = try dynOracle(allocator, ops, expected, seqs);
    const input: C.BaDynIn = .{
        .ops = if (ops.len == 0) null else ops.ptr,
        .obs = if (got.len == 0) null else got.ptr,
        .seqs = seqs,
        .count = @intCast(ops.len),
    };
    const status = try call(&input, null, &ba_dynamic_ops, stack);
    if (status != @backingInt(want) or !std.mem.eql(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got)))
        return error.WrongDynResult;
    if (mode) |index| for (0..support.samples) |_| {
        @memset(got, sentinel);
        const start = try support.now();
        const measured = ba_dynamic_ops(&input);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got)))
            return error.WrongDynResult;
        try sample(index, stop - start);
    };
}

fn nativeChurn(allocator: std.mem.Allocator, input: C.BaChurnIn, stack: usize, mode: ?usize) !void {
    const sentinel: C.BaChurnOut = .{ .digest = 101, .border_sum = 103, .true_sum = 107, .false_sum = 109, .completed_rounds = 113 };
    var expected = sentinel;
    var got = sentinel;
    const want = try churnOracle(allocator, input, &expected);
    const status = try call(&input, &got, &ba_round_churn, stack);
    if (status != @backingInt(want) or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
        return error.WrongChurnResult;
    if (mode) |index| for (0..support.samples) |_| {
        got = sentinel;
        const start = try support.now();
        const measured = ba_round_churn(&input, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got)))
            return error.WrongChurnResult;
        try sample(index, stop - start);
    };
}

fn verifyExtra(allocator: std.mem.Allocator, seed: u32, stack: usize) !void {
    // 1. Null pointers on all 4 exports
    if (try call(null, null, &ba_bulk_fill, stack) != 1 or
        try call(null, null, &ba_strided_sweep, stack) != 1 or
        try call(null, null, &ba_dynamic_ops, stack) != 1 or
        try call(null, null, &ba_round_churn, stack) != 1)
        return error.WrongNullError;

    // 2. Seam A bad args + untouched *out checks
    {
        const sent: C.BaBulkOut = .{ .border = 0x11, .true_count = 0x22, .false_count = 0x33, .query_digest = 0x44, .writes = 0x55 };
        var out = sent;
        const bad_null_fills: C.BaBulkIn = .{ .n = 16, .fill_count = 1 };
        if (try call(&bad_null_fills, &out, &ba_bulk_fill, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;

        const bad_fills = [_]C.BaFillCmd{.{ .start = 0, .stop = 10, .val = C.BA_TRUE }};
        const bad_start: C.BaBulkIn = .{ .fills = &bad_fills, .n = 16, .fill_count = 1 };
        if (try call(&bad_start, &out, &ba_bulk_fill, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;

        const bad_pad_f = [_]C.BaFillCmd{.{ .start = 1, .stop = 10, .val = C.BA_TRUE, .pad = 1 }};
        const bad_pad_in: C.BaBulkIn = .{ .fills = &bad_pad_f, .n = 16, .fill_count = 1 };
        if (try call(&bad_pad_in, &out, &ba_bulk_fill, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;

        const over_fills = [_]C.BaFillCmd{
            .{ .start = 1, .stop = 2000000, .val = C.BA_TRUE },
            .{ .start = 1, .stop = 2000000, .val = C.BA_FALSE },
            .{ .start = 1, .stop = 1, .val = C.BA_TRUE },
        };
        const over_in: C.BaBulkIn = .{ .fills = &over_fills, .n = 2000000, .fill_count = 3 };
        if (try call(&over_in, &out, &ba_bulk_fill, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;

        const bad_patch = [_]C.BaPatch{.{ .index = 17, .val = C.BA_TRUE }};
        const bad_patch_in: C.BaBulkIn = .{ .patches = &bad_patch, .n = 16, .patch_count = 1 };
        if (try call(&bad_patch_in, &out, &ba_bulk_fill, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;
    }

    // 3. Seam B bad args + untouched *out checks
    {
        const sent: C.BaStrideOut = .{ .border = 0xaa, .true_count = 0xbb, .false_count = 0xcc, .spot_digest = 0xdd, .writes = 0xee };
        var out = sent;
        const bad_init: C.BaStrideIn = .{ .n = 16, .init_val = 3 };
        if (try call(&bad_init, &out, &ba_strided_sweep, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;

        const bad_step_sw = [_]C.BaSweep{.{ .start = 1, .stop = 10, .step = 0, .val = C.BA_TRUE }};
        const bad_step_in: C.BaStrideIn = .{ .sweeps = &bad_step_sw, .n = 16, .sweep_count = 1 };
        if (try call(&bad_step_in, &out, &ba_strided_sweep, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;

        const bad_cond_sw = [_]C.BaSweep{.{ .start = 1, .stop = 10, .step = 2, .val = C.BA_TRUE, .cond_idx = 17 }};
        const bad_cond_in: C.BaStrideIn = .{ .sweeps = &bad_cond_sw, .n = 16, .sweep_count = 1 };
        if (try call(&bad_cond_in, &out, &ba_strided_sweep, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;
    }

    // 4. Seam C empty + bad args + mid-stream error preserving prefix and leaving tail untouched
    {
        const empty_in: C.BaDynIn = .{ .ops = null, .obs = null, .seqs = 16, .count = 0 };
        const bad_seqs: C.BaDynIn = .{ .ops = null, .obs = null, .seqs = 0, .count = 0 };
        const bad_cnt: C.BaDynIn = .{ .ops = null, .obs = null, .seqs = 1, .count = 1 };
        if (try call(&empty_in, null, &ba_dynamic_ops, stack) != 0 or
            try call(&bad_seqs, null, &ba_dynamic_ops, stack) != 1 or
            try call(&bad_cnt, null, &ba_dynamic_ops, stack) != 1)
            return error.WrongNullError;

        const mid_err_ops = [_]C.BaDynOp{
            .{ .index = 1, .target = 0, .action = C.BA_OP_WRITE, .val = C.BA_TRUE },
            .{ .index = 2, .target = 0, .action = C.BA_OP_WRITE, .val = C.BA_FALSE },
            .{ .index = 20000, .target = 0, .action = C.BA_OP_WRITE, .val = C.BA_TRUE }, // triggers mmap
            .{ .index = 2, .target = 0, .action = C.BA_OP_READ, .val = 0 },
            .{ .index = 0, .target = 0, .action = C.BA_OP_BORDER, .val = 0 },
            .{ .index = 0, .target = 0, .action = C.BA_OP_WRITE, .val = C.BA_TRUE }, // invalid index 0!
            .{ .index = 1, .target = 0, .action = C.BA_OP_READ, .val = 0 },
        };
        try nativeDyn(allocator, &mid_err_ops, 1, stack, null);

        const mid_pad_ops = [_]C.BaDynOp{
            .{ .index = 1, .target = 0, .action = C.BA_OP_WRITE, .val = C.BA_FALSE },
            .{ .index = 1, .target = 0, .action = C.BA_OP_READ, .val = 1 }, // non-zero val on READ!
            .{ .index = 0, .target = 0, .action = C.BA_OP_BORDER, .val = 0 },
        };
        try nativeDyn(allocator, &mid_pad_ops, 1, stack, null);
    }

    // 5. Seam D bad args untouched *out + zero rounds/max_n + OOM probe normal path
    {
        const sent: C.BaChurnOut = .{ .digest = 7, .border_sum = 8, .true_sum = 9, .false_sum = 10, .completed_rounds = 11 };
        var out = sent;
        const bad_flags: C.BaChurnIn = .{ .rounds = 2, .max_n = 64, .strides = 2, .seed = seed, .flags = 8 };
        const bad_work: C.BaChurnIn = .{ .rounds = 2048, .max_n = 4096, .strides = 2, .seed = seed, .flags = 0 };
        const bad_pad: C.BaChurnIn = .{ .rounds = 2, .max_n = 64, .strides = 2, .seed = seed, .flags = 0, .pad = 1 };
        if (try call(&bad_flags, &out, &ba_round_churn, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;
        if (try call(&bad_work, &out, &ba_round_churn, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;
        if (try call(&bad_pad, &out, &ba_round_churn, stack) != 1 or !std.mem.eql(u8, std.mem.asBytes(&sent), std.mem.asBytes(&out)))
            return error.WrongBadArgsMutation;

        try nativeChurn(allocator, .{ .rounds = 0, .max_n = 100, .strides = 2, .seed = seed, .flags = 0 }, stack, null);
        try nativeChurn(allocator, .{ .rounds = 10, .max_n = 0, .strides = 2, .seed = seed, .flags = 0 }, stack, null);
        try nativeChurn(allocator, .{ .rounds = 4, .max_n = 2048, .strides = 4, .seed = seed, .flags = C.BA_CHURN_VARY_SIZE | C.BA_CHURN_CLEAR_HOLES | C.BA_CHURN_OOM_PROBE }, stack, null);
        try nativeChurn(allocator, .{ .rounds = 3, .max_n = 3, .strides = 2, .seed = seed, .flags = C.BA_CHURN_VARY_SIZE | C.BA_CHURN_CLEAR_HOLES }, stack, null);
    }

    // 6. Seeded fuzz on Seam C including arbitrary deletes, shrinking P, hole-at-1, and sparse jumps
    {
        var rng: support.Rng = .{ .state = seed };
        const fuzz_ops = try allocator.alloc(C.BaDynOp, 8192);
        defer allocator.free(fuzz_ops);
        for (fuzz_ops, 0..) |*op, idx| {
            const t = rng.uniform(0, 3);
            if ((idx & 31) == 31) {
                op.* = .{ .index = 0, .target = t, .action = C.BA_OP_BORDER, .val = 0 };
            } else if ((idx & 3) == 0) {
                const k: i64 = @as(i64, @intCast(rng.uniform(0, 140))) - 4;
                op.* = .{ .index = k, .target = t, .action = C.BA_OP_READ, .val = 0 };
            } else {
                const k: i64 = if ((idx & 127) == 7)
                    @intCast(rng.uniform(1, 50000))
                else
                    @intCast(rng.uniform(1, 136));
                const v = rng.uniform(0, 2); // includes BA_ABSENT deletes!
                op.* = .{ .index = k, .target = t, .action = C.BA_OP_WRITE, .val = v };
            }
        }
        try nativeDyn(allocator, fuzz_ops, 4, stack, null);
    }
}

fn run(allocator: std.mem.Allocator, seed: u32, timed: bool) !void {
    const stack = try guardedStack();
    defer _ = std.os.linux.munmap(@ptrFromInt(stack - 36864), 40960);
    try restrict();
    support.Fp.prepare();
    try verifyExtra(allocator, seed, stack);
    for (0..C.modes) |i| {
        const mode = if (timed) i else null;
        switch (C.make(i, seed)) {
            .bulk => |s| nativeBulk(allocator, s, seed, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
            .stride => |s| nativeStride(allocator, s, seed, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
            .dyn => |s| {
                const ops = try allocator.alloc(C.BaDynOp, s.count);
                defer allocator.free(ops);
                C.fillDyn(s, seed, ops);
                nativeDyn(allocator, ops, s.seqs, stack, mode) catch |err| {
                    try diagnostic(i, err);
                    return err;
                };
            },
            .churn => |s| nativeChurn(allocator, s, stack, mode) catch |err| {
                try diagnostic(i, err);
                return err;
            },
        }
    }
    if (!timed) {
        var buf: [96]u8 = undefined;
        try support.writeAll(1, try std.mem.print(&buf, "{d} regions and argument/ABI/fuzz checks passed\n", .{C.modes}));
    }
}

fn diagnostic(index: usize, err: anyerror) !void {
    var buf: [160]u8 = undefined;
    try support.writeAll(2, try std.mem.print(&buf, "bool-array region {d}: {s}\n", .{ index + 1, @errorName(err) }));
}

fn writeInput(allocator: std.mem.Allocator, fd: c_int, seed: u32, mode: usize, full: bool) !void {
    switch (C.make(mode, seed)) {
        .bulk => |s| {
            const fills = try allocator.alloc(C.BaFillCmd, s.fill_count);
            defer allocator.free(fills);
            const patches = try allocator.alloc(C.BaPatch, s.patch_count);
            defer allocator.free(patches);
            const queries = try allocator.alloc(i64, s.query_count);
            defer allocator.free(queries);
            C.fillBulk(s, seed, fills, patches, queries);
            const hdr: C.Header = .{ .kind = 0, .w = .{ s.n, s.fill_count, s.patch_count, s.query_count, 0, 0, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (fills.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(fills));
            if (patches.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(patches));
            if (queries.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(queries));
        },
        .stride => |s| {
            const sweeps = try allocator.alloc(C.BaSweep, s.sweep_count);
            defer allocator.free(sweeps);
            const queries = try allocator.alloc(i64, s.query_count);
            defer allocator.free(queries);
            C.fillStride(s, seed, sweeps, queries);
            const hdr: C.Header = .{ .kind = 1, .w = .{ s.n, s.sweep_count, s.query_count, s.init_val, 0, 0, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (sweeps.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(sweeps));
            if (queries.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(queries));
        },
        .dyn => |s| {
            const ops = try allocator.alloc(C.BaDynOp, s.count);
            defer allocator.free(ops);
            C.fillDyn(s, seed, ops);
            const hdr: C.Header = .{ .kind = 2, .w = .{ s.seqs, s.count, @intFromBool(full or s.full), 0, 0, 0, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
            if (ops.len > 0) try support.writeAll(fd, std.mem.sliceAsBytes(ops));
        },
        .churn => |s| {
            const hdr: C.Header = .{ .kind = 3, .w = .{ s.rounds, s.max_n, s.strides, s.seed, s.flags, 0, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&hdr));
        },
    }
}

fn runMain(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    const allocator = std.heap.page_allocator;
    if (argc < 2) return 2;
    const seed = std.fmt.parseInt(u32, std.mem.span(argv[1]), 10) catch return 2;
    if (seed == 0) return 2;
    if (argc == 2) {
        run(allocator, seed, true) catch |err| {
            var buf: [128]u8 = undefined;
            const msg = std.mem.print(&buf, "judge failed: {s}\n", .{@errorName(err)}) catch "judge failed\n";
            support.writeAll(2, msg) catch {};
            return 1;
        };
        return 0;
    }
    const verb = std.mem.span(argv[2]);
    if (std.mem.eql(u8, verb, "cases") and argc == 3) {
        var buf: [48]u8 = undefined;
        for (0..C.modes) |i| {
            support.writeAll(1, std.mem.print(&buf, "{d}\n", .{i + 1}) catch return 1) catch return 1;
        }
        return 0;
    }
    if (std.mem.eql(u8, verb, "verify") and argc == 3) {
        run(allocator, seed, false) catch |err| {
            var buf: [128]u8 = undefined;
            const msg = std.mem.print(&buf, "verify failed: {s}\n", .{@errorName(err)}) catch "verify failed\n";
            support.writeAll(2, msg) catch {};
            return 1;
        };
        return 0;
    }
    if (std.mem.eql(u8, verb, "input") and (argc == 5 or argc == 6)) {
        const mode = std.fmt.parseInt(usize, std.mem.span(argv[3]), 10) catch return 2;
        if (mode == 0 or mode > C.modes) return 2;
        const full = argc == 6 and std.mem.eql(u8, std.mem.span(argv[5]), "full");
        const path = argv[4];
        const linux = std.os.linux;
        const fd_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        if (fd_rc >= 0 -% @as(usize, 4095)) return 1;
        const fd: c_int = @intCast(fd_rc);
        defer _ = linux.close(fd);
        writeInput(allocator, fd, seed, mode - 1, full) catch return 1;
        return 0;
    }
    return 2;
}

comptime {
    if (!builtin.is_test) @export(&runMain, .{ .name = "main" });
}

test "border examples from TASK.md" {
    // Empty
    try std.testing.expectEqual(@as(u64, 0), borderSlice(&.{}));
    // Contiguous 1..N (mixed FALSE and TRUE)
    var b10 = [_]u8{ 1, 2, 1, 1, 2, 2, 1, 2, 1, 2 };
    try std.testing.expectEqual(@as(u64, 10), borderSlice(&b10));
    // 2..80 present, index 1 absent -> P = 128 (79 > 64), border = 80
    var b80: [80]u8 = @splat(0);
    for (1..80) |i| b80[i] = C.BA_FALSE;
    try std.testing.expectEqual(@as(u64, 80), borderSlice(&b80));
    // 2..4 present, index 1 absent -> P = 0, border = 0
    var b4 = [_]u8{ 0, 1, 2, 1 };
    try std.testing.expectEqual(@as(u64, 0), borderSlice(&b4));
    // 1..80 plus 100000 -> border = 80
    const alloc = std.testing.allocator;
    const big = try alloc.alloc(u8, 100000);
    defer alloc.free(big);
    @memset(big, 0);
    @memset(big[0..80], C.BA_TRUE);
    big[99999] = C.BA_FALSE;
    try std.testing.expectEqual(@as(u64, 80), borderSlice(big));
}

test "oracles smoke across all 4 seams" {
    const alloc = std.testing.allocator;
    // Seam A
    const fills = [_]C.BaFillCmd{ .{ .start = 1, .stop = 10, .val = C.BA_FALSE }, .{ .start = 3, .stop = 6, .val = C.BA_TRUE } };
    const qs = [_]i64{ 0, 1, 3, 10, 11 };
    var bo: C.BaBulkOut = .{};
    try std.testing.expectEqual(C.Status.ok, try bulkOracle(alloc, .{ .fills = &fills, .queries = &qs, .n = 10, .fill_count = 2, .query_count = 5 }, &bo));
    try std.testing.expectEqual(@as(u64, 10), bo.border);
    try std.testing.expectEqual(@as(u64, 4), bo.true_count);
    try std.testing.expectEqual(@as(u64, 6), bo.false_count);
    try std.testing.expectEqual(@as(u64, 14), bo.writes);

    // Seam B
    const sws = [_]C.BaSweep{.{ .start = 2, .stop = 10, .step = 2, .val = C.BA_FALSE, .cond_idx = 2 }};
    var so: C.BaStrideOut = .{};
    try std.testing.expectEqual(C.Status.ok, try strideOracle(alloc, .{ .sweeps = &sws, .n = 10, .sweep_count = 1, .init_val = C.BA_TRUE }, &so));
    try std.testing.expectEqual(@as(u64, 10), so.border);
    try std.testing.expectEqual(@as(u64, 5), so.true_count);
    try std.testing.expectEqual(@as(u64, 5), so.false_count);
    try std.testing.expectEqual(@as(u64, 15), so.writes);

    // Seam C
    const ops = [_]C.BaDynOp{
        .{ .index = 2, .target = 0, .action = C.BA_OP_WRITE, .val = C.BA_FALSE },
        .{ .index = 2, .target = 0, .action = C.BA_OP_READ, .val = 0 },
        .{ .index = 1, .target = 0, .action = C.BA_OP_READ, .val = 0 },
        .{ .index = 0, .target = 0, .action = C.BA_OP_BORDER, .val = 0 },
    };
    var obs: [4]C.BaDynObs = undefined;
    try std.testing.expectEqual(C.Status.ok, try dynOracle(alloc, &ops, &obs, 1));
    try std.testing.expectEqual(@as(u64, C.BA_FALSE), obs[1].value);
    try std.testing.expectEqual(@as(u64, C.BA_ABSENT), obs[2].value);
    try std.testing.expectEqual(@as(u64, 0), obs[3].value);

    // Seam D
    var co: C.BaChurnOut = .{};
    try std.testing.expectEqual(C.Status.ok, try churnOracle(alloc, .{ .rounds = 5, .max_n = 32, .strides = 4, .seed = 7, .flags = C.BA_CHURN_VARY_SIZE | C.BA_CHURN_CLEAR_HOLES }, &co));
    try std.testing.expectEqual(@as(u64, 5), co.completed_rounds);
}
