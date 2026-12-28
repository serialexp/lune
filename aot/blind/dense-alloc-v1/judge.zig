const std = @import("std");
const shared = @import("ring_common");
const C = @import("cases.zig");
pub const debug = @import("jit_unwind").debug;
const Dense = extern struct {
    words: usize = 0,
    count: usize = 0,
    private: [2]usize = .{ 0, 0 },
    fn check(d: Dense, n: usize) !void {
        if (d.count != n or d.words & 7 != 0 or (d.words == 0) != (n == 0)) return error.InvalidStorage;
        if (n == 0 and (d.private[0] | d.private[1]) != 0) return error.NotCleared;
    }
    fn data(d: Dense) []volatile u64 {
        if (d.count == 0) return &.{};
        return @as([*]volatile u64, @ptrFromInt(d.words))[0..d.count];
    }
};
extern fn alloc_dense(*Dense, usize) callconv(.c) u32;
extern fn grow_dense(*Dense, usize) callconv(.c) u32;
extern fn free_dense(*Dense) callconv(.c) u32;

// Judge writes and times its samples and exits. Restrict the entire process
// before the first call. The narrower entrant-only rule additionally needs
// manual disassembly review and a standalone trace (no timing syscalls).
fn restrict() !void {
    const Ins = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
    const Program = extern struct { len: u16, filter: [*]const Ins };
    const allow = [_]u32{ 9, 11, 12, 25, 28, 1, 228, 60, 231 };
    var filter: [allow.len + 5]Ins = undefined;
    filter[0] = .{ .code = 0x20, .k = 4 }; // seccomp_data.arch
    filter[1] = .{ .code = 0x15, .k = 0xc000003e, .jf = allow.len + 1 };
    filter[2] = .{ .code = 0x20, .k = 0 };
    for (allow, 0..) |nr, i| filter[i + 3] = .{ .code = 0x15, .k = nr, .jt = @intCast(allow.len - i) };
    filter[allow.len + 3] = .{ .code = 6, .k = 0x80000000 };
    filter[allow.len + 4] = .{ .code = 6, .k = 0x7fff0000 };
    const prog = Program{ .len = filter.len, .filter = &filter };
    if (std.os.linux.prctl(38, 1, 0, 0, 0) != 0 or std.os.linux.seccomp(1, 0, &prog) != 0) return error.FilterFailed;
}
// Deliberately seed every callee-save register, and inspect DF and the x87
// tag word before returning to Zig. No instrumentation in timed samples.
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
fn probe(d: *Dense, n: usize, fnptr: *const anyopaque, want: u32) !void {
    const call: *const fn (*Dense, usize, *const anyopaque) callconv(.c) u32 = @ptrCast(&checkedCall);
    const got = call(d, n, fnptr);
    if (got == 0xffffffff) return error.BadAbi;
    try shared.checkControls(shared.Fp.read());
    if (got != want) return error.WrongStatus;
}
fn preflight(seed: u32) !void {
    shared.Fp.prepare();
    const initial = std.os.linux.syscall1(.brk, 0);
    var rng = shared.Rng{ .state = seed };
    var slots: [4]Dense = @splat(.{});
    for (&slots, 0..) |*d, i| {
        try probe(d, 0, &alloc_dense, 0);
        try d.check(0);
        try probe(d, 0, &free_dense, 0);
        try d.check(0);
        for (C.failures) |f| {
            try probe(d, f.n, &alloc_dense, f.status);
            try d.check(0);
        }
        const n = ([_]usize{ 0, 1, 511, 513 })[i];
        try probe(d, n, &alloc_dense, 0);
        try d.check(n);
        for (d.data(), 0..) |*v, k| v.* = pattern(i, k, seed);
    }
    // Invalid zero-to-nonzero growth must also leave the empty descriptor intact.
    for (C.failures) |f| {
        try probe(&slots[0], f.n, &grow_dense, f.status);
        try slots[0].check(0);
        try verify(&slots, seed);
    }
    for (0..128) |round| {
        const i = rng.uniform(0, 3);
        const d = &slots[i];
        const old = d.*;
        const f = C.failures[round % 4];
        try probe(d, f.n, &grow_dense, f.status);
        if (d.words != old.words or d.count != old.count or d.private[0] != old.private[0] or d.private[1] != old.private[1]) return error.FailureMutation;
        try verify(&slots, seed);
        const n = old.count + rng.uniform(1, 1025);
        try probe(d, n, &grow_dense, 0);
        try d.check(n);
        for (d.data()[old.count..], old.count..) |*v, k| v.* = pattern(i, k, seed);
        try verify(&slots, seed);
    }
    for ([_]usize{ 1, 3, 0, 2 }) |i| {
        try probe(&slots[i], 0, &free_dense, 0);
        try slots[i].check(0);
        try verify(&slots, seed);
    }
    // Keep one buffer live while recycling a second. A session-end-only
    // arena which never reuses internal frees eventually exhausts RLIMIT_AS.
    try probe(&slots[1], 513, &alloc_dense, 0);
    try slots[1].check(513);
    for (slots[1].data(), 0..) |*v, k| v.* = pattern(1, k, seed);
    // More than RLIMIT_AS cumulatively. No caller allocator or libc heap use.
    for (0..72) |_| {
        try probe(&slots[0], 1048576, &alloc_dense, 0);
        try slots[0].check(1048576);
        slots[0].data()[1048575] = seed;
        try probe(&slots[0], 0, &free_dense, 0);
        try slots[0].check(0);
    }
    try verify(&slots, seed);
    try probe(&slots[1], 0, &free_dense, 0);
    try slots[1].check(0);
    if (std.os.linux.syscall1(.brk, 0) != initial) return error.BreakLeak;
}
fn pattern(i: usize, k: usize, seed: u32) u64 {
    return ((i << 48) | (k << 24) | (seed & 0xffffff)) *% 0x9e3779b97f4a7c15;
}
fn verify(slots: []const Dense, seed: u32) !void {
    for (slots, 0..) |d, i| for (d.data(), 0..) |v, k| if (v != pattern(i, k, seed)) return error.WrongWord;
}
fn session(c: C.Session) !u64 {
    var slots: [4]Dense = @splat(.{});
    const live = slots[0..c.buffers];
    var sum: u64 = 0;
    for (1..c.cycles + 1) |cycle| {
        for (live, 1..) |*d, b| {
            const n = if (c.grow) 0 else c.n;
            if (alloc_dense(d, n) != 0) return error.AllocFailed;
            try d.check(n);
            if (c.grow) {
                for (1..c.n + 1) |k| {
                    if (grow_dense(d, k) != 0) return error.GrowFailed;
                    try d.check(k);
                    d.data()[k - 1] = k + b + cycle;
                }
            } else {
                for (d.data(), 1..) |*v, k| v.* = k + b + cycle;
            }
        }
        if (c.buffers == 2) {
            const a = live[0].data();
            const b = live[1].data();
            for (a, b) |v, *out| out.* = v +% out.*;
            for (b, a) |v, *out| out.* = v +% out.*;
        }
        for (live) |d| for (d.data()) |v| {
            sum +%= v;
        };
        for (live) |*d| {
            if (free_dense(d) != 0) return error.ReleaseFailed;
            try d.check(0);
        }
    }
    return sum;
}
fn oracle(c: C.Session) u64 {
    var sum: u64 = 0;
    for (1..c.cycles + 1) |cycle| for (1..c.buffers + 1) |b| {
        const weight = if (c.buffers == 2) 4 - b else 1;
        sum += weight * (c.n * (c.n + 1) / 2 + c.n * (cycle + b));
    };
    return sum;
}
fn run(seed: u32, export_cases: bool) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    try restrict();
    if (!export_cases) try preflight(seed);
    var buf: [512]u8 = undefined;
    for (0..C.modes) |mode| {
        const c = C.make(mode, seed);
        if (export_cases) {
            try shared.writeAll(1, try std.mem.print(&buf, "{d} {d} {d} {d}\n", .{ c.n, c.buffers, c.cycles, @intFromBool(c.grow) }));
            continue;
        }
        const expected = oracle(c);
        var used: usize = 0;
        for (0..shared.samples + 1) |rep| {
            const start = try shared.now();
            const actual = try session(c);
            const stop = try shared.now();
            try shared.checkControls(shared.Fp.read());
            if (actual != expected) return error.WrongDigest;
            if (rep != 0) used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ mode, stop - start })).len;
        }
        try shared.writeAll(1, buf[0..used]);
    }
}
comptime {
    if (!@import("builtin").is_test) @export(&mainC, .{ .name = "main" });
}
fn mainC(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    if (argc != 2 and !(argc == 3 and std.mem.eql(u8, std.mem.span(argv[2]), "cases"))) return 1;
    run(shared.parseSeed(argv[1]) catch return 1, argc == 3) catch |err| {
        shared.writeAll(2, @errorName(err)) catch {};
        return 1;
    };
    return 0;
}
test "all sessions bounded; exact overflow and pressure boundary" {
    for (0..C.modes) |i| {
        const c = C.make(i, 4294967295);
        try std.testing.expect(c.n * c.buffers <= 4194304 and c.cycles <= 32);
        try std.testing.expect((oracle(c) == 0) == (c.n == 0));
    }
    for (C.failures) |f| try std.testing.expect((@mulWithOverflow(f.n, @as(usize, 8))[1] == 1) == (f.status == 1));
    try std.testing.expect(oracle(.{ .n = 1, .buffers = 2 }) == 17);
}
