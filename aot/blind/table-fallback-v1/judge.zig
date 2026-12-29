const std = @import("std");
const builtin = @import("builtin");
const C = @import("cases.zig");
const support = @import("ring_common");
pub const debug = @import("jit_unwind").debug;

extern fn table_dynamic_ops(?*const C.Dynamic) callconv(.c) u32;
extern fn table_lifetime_reclaim(?*const C.Lifetime, ?*C.Result) callconv(.c) u32;

fn valid(value: C.Value, tables: u32) bool {
    return switch (value.tag) {
        .nil => value.bits == 0,
        .boolean => value.bits <= 1,
        .handle => value.bits < tables,
        .int, .float, .string => true,
        else => false,
    };
}

fn normalize(value: C.Value) C.Value {
    if (value.tag != .float) return value;
    const x: f64 = @bitCast(value.bits);
    if (std.math.isNan(x)) return .{ .tag = .float, .bits = 0x7ff8000000000000 };
    if (x >= -0x1p63 and x < 0x1p63 and @trunc(x) == x) return C.Value.int(@intFromFloat(x));
    return value;
}

const Map = std.AutoHashMap(C.Value, C.Value);

fn dynamicOracle(allocator: std.mem.Allocator, ops: []const C.Op, observations: []C.Observation, tables: u32) !C.Status {
    var maps: [64]Map = undefined;
    for (maps[0..tables]) |*map| map.* = Map.init(allocator);
    defer for (maps[0..tables]) |*map| map.deinit();
    for (ops, observations) |op, *out| {
        if (op.target >= tables or op.action > 1 or !valid(op.key, tables) or
            (op.action == 1 and !valid(op.value, tables))) return .bad_args;
        const key = normalize(op.key);
        const bad: C.Status = if (key.tag == .nil) .key_nil else if (key.tag == .float and key.bits == 0x7ff8000000000000) .key_nan else .ok;
        out.* = .{};
        if (bad != .ok) {
            if (op.action == 1) out.status = @backingInt(bad);
        } else if (op.action == 0) {
            out.value = maps[op.target].get(key) orelse .{};
        } else if (op.value.tag == .nil) {
            _ = maps[op.target].remove(key);
        } else {
            try maps[op.target].put(key, op.value);
        }
    }
    return .ok;
}

fn observed(base: u64, width: u32) u64 {
    var out: u64 = 0;
    for (1..@as(u64, width) + 1) |j| {
        const p = (base + 7 * j) & 65535;
        const item: C.Value = switch (j % 4) {
            0 => C.Value.int(@intCast(p)),
            1 => C.Value.float(@as(f64, @floatFromInt(p)) + 0.5),
            2 => .{ .tag = .boolean, .bits = p & 1 },
            else => .{ .tag = .string, .bits = p & 1023 },
        };
        out +%= item.bits +% (@backingInt(item.tag) << 32);
    }
    return out;
}

fn lifetimeOracle(in: C.Lifetime, out: *C.Result) C.Status {
    const work = @as(u64, in.rounds) * (in.width + @as(u64, in.slots) * (in.width + 1));
    if (in.rounds > 65536 or in.width > 128 or in.slots > 2048 or in.shared > 16384 or
        in.fault > 3 or work > 4194304) return .bad_args;
    out.* = .{};
    switch (in.fault) {
        0 => {},
        1, 3 => return .key_nil,
        2 => return .key_nan,
        else => unreachable,
    }
    for (1..@as(u64, in.rounds) + 1) |r| {
        const base = @as(u64, in.seed) + 131 * r;
        out.scratch +%= observed(base, in.width);
        for (1..@as(u64, in.slots) + 1) |i| {
            const child = base + 17 * i;
            out.owned +%= observed(child, in.width);
            if (i % 2 != 0) out.owned +%= (child + 1) & 65535;
        }
    }
    const shared: u64 = in.shared;
    out.shared = shared * (shared + 1) * (2 * shared + 1) / 6;
    return .ok;
}

// Linux x86-64 seccomp. The enclosing sandbox also isolates files, PIDs,
// networking and resource limits. No fallback if this filter fails to install.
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

const Checked = *const fn (?*const anyopaque, ?*anyopaque, *const anyopaque, usize) callconv(.c) u32;

fn call(in: ?*const anyopaque, out: ?*anyopaque, entry: *const anyopaque, stack: usize) !u32 {
    const f: Checked = @ptrCast(&checkedCall);
    const status = f(in, out, entry, stack);
    try support.checkControls(support.Fp.read());
    if (status == 0xffff_ffff) return error.BadAbi;
    return status;
}

fn nativeStream(allocator: std.mem.Allocator, ops: []const C.Op, tables: u32, stack: usize, mode: ?usize) !void {
    const expected = try allocator.alloc(C.Observation, ops.len);
    defer allocator.free(expected);
    const got = try allocator.alloc(C.Observation, ops.len);
    defer allocator.free(got);
    const sentinel = C.Observation{ .value = .{ .bits = 871, .tag = .handle }, .status = 999 };
    @memset(expected, sentinel);
    const expected_status = try dynamicOracle(allocator, ops, expected, tables);
    const input = C.Dynamic{ .ops = ops.ptr, .observations = got.ptr, .count = @intCast(ops.len), .tables = tables };
    @memset(got, sentinel);
    const status = try call(&input, null, &table_dynamic_ops, stack);
    if (status != @backingInt(expected_status) or !std.mem.eql(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got))) return error.WrongDynamicResult;
    if (mode) |index| for (0..support.samples) |_| {
        @memset(got, sentinel);
        const start = try support.now();
        const measured = table_dynamic_ops(&input);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(got))) return error.WrongDynamicResult;
        try sample(index, stop - start);
    };
}

fn nativeLifetime(input: C.Lifetime, stack: usize, mode: ?usize) !void {
    const sentinel: C.Result = .{ .scratch = 101, .owned = 103, .shared = 107 };
    var expected = sentinel;
    var got = sentinel;
    const want = lifetimeOracle(input, &expected);
    const status = try call(&input, &got, &table_lifetime_reclaim, stack);
    if (status != @backingInt(want) or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got))) return error.WrongLifetimeResult;
    if (mode) |index| for (0..support.samples) |_| {
        got = sentinel;
        const start = try support.now();
        const measured = table_lifetime_reclaim(&input, &got);
        const stop = try support.now();
        try support.checkControls(support.Fp.read());
        if (measured != status or !std.mem.eql(u8, std.mem.asBytes(&expected), std.mem.asBytes(&got))) return error.WrongLifetimeResult;
        try sample(index, stop - start);
    };
}

fn sample(index: usize, ns: u64) !void {
    var buf: [96]u8 = undefined;
    try support.writeAll(1, try std.mem.print(&buf, "1 {d} {d}\n", .{ index, ns }));
}

fn verifyExtra(allocator: std.mem.Allocator, seed: u32, stack: usize) !void {
    if (try call(null, null, &table_dynamic_ops, stack) != 3 or
        try call(null, null, &table_lifetime_reclaim, stack) != 3) return error.WrongNullError;
    const empty: C.Dynamic = .{ .ops = null, .observations = null, .count = 0, .tables = 64 };
    const missing: C.Dynamic = .{ .ops = null, .observations = null, .count = 1, .tables = 1 };
    if (try call(&empty, null, &table_dynamic_ops, stack) != 0 or
        try call(&missing, null, &table_dynamic_ops, stack) != 3) return error.WrongNullError;
    try nativeLifetime(.{ .rounds = 65536, .width = 128, .slots = 1 }, stack, null);
    try nativeLifetime(.{ .rounds = 2, .slots = 2049 }, stack, null);
    const poison = C.Value{ .tag = .float, .bits = 0x7ff0000000000001 };
    const float_key = C.Value.float(7.5);
    const edges = [_]C.Op{
        .{ .action = 1, .key = float_key, .value = poison },
        .{ .action = 0, .key = float_key, .value = .{ .tag = @fromBackingInt(@intCast(99)) } },
        .{ .action = 1, .key = C.Value.int(9), .value = .{ .tag = .handle, .bits = 1 } },
        .{ .action = 0, .key = C.Value.int(9) },
    };
    try nativeStream(allocator, &edges, 1, stack, null);
    var rng: support.Rng = .{ .state = seed };
    const ops = try allocator.alloc(C.Op, 32768);
    defer allocator.free(ops);
    for (ops) |*op| {
        const key = rng.uniform(0, 127);
        op.* = .{
            .target = rng.uniform(0, 6),
            .action = rng.uniform(0, 1),
            .key = if (rng.uniform(0, 1) == 0) C.Value.int(key) else C.Value.float(@floatFromInt(key)),
            .value = if (rng.uniform(0, 3) == 0) .{} else C.Value.int(rng.uniform(0, 65535)),
        };
    }
    try nativeStream(allocator, ops, 7, stack, null);

    // Keep almost every maximum-length stream write live at once. Periodic
    // reads cross resizing boundaries and exercise the retained backing.
    const retained = try allocator.alloc(C.Op, 524288);
    defer allocator.free(retained);
    for (retained, 0..) |*op, i| {
        const key: i64 = @intCast(i);
        op.* = if (i % 1024 == 1023)
            .{ .action = 0, .key = C.Value.float(@floatFromInt(key - 1023)) }
        else
            .{ .action = 1, .key = C.Value.int(key), .value = C.Value.int(-key) };
    }
    try nativeStream(allocator, retained, 1, stack, null);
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
            .stream => |spec| {
                const ops = try allocator.alloc(C.Op, spec.len());
                defer allocator.free(ops);
                C.fill(spec, seed, ops);
                nativeStream(allocator, ops, spec.tables, stack, mode) catch |err| {
                    try diagnostic(i, err);
                    return err;
                };
            },
            .lifetime => |spec| nativeLifetime(spec, stack, mode) catch |err| {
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
    try support.writeAll(2, try std.mem.print(&buf, "table-fallback region {d}: {s}\n", .{ index + 1, @errorName(err) }));
}

fn writeInput(allocator: std.mem.Allocator, fd: c_int, seed: u32, mode: usize, full: bool) !void {
    switch (C.make(mode, seed)) {
        .stream => |spec| {
            var header = spec.header();
            if (full) header.words[2] = 1;
            const ops = try allocator.alloc(C.Op, spec.len());
            defer allocator.free(ops);
            C.fill(spec, seed, ops);
            try support.writeAll(fd, std.mem.asBytes(&header));
            try support.writeAll(fd, std.mem.sliceAsBytes(ops));
        },
        .lifetime => |in| {
            const header: C.Header = .{ .kind = 1, .words = .{ in.rounds, in.width, in.slots, in.shared, in.seed, in.fault, 0 } };
            try support.writeAll(fd, std.mem.asBytes(&header));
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
        if (i > C.modes) return error.BadUsage;
        if (argc == 4) return writeInput(allocator, 1, seed, i - 1, false);
        if (argc == 6 and !std.mem.eql(u8, std.mem.span(argv[5]), "full")) return error.BadUsage;
        const linux = std.os.linux;
        const fd = linux.openat(linux.AT.FDCWD, argv[4], .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
        if (fd >= 0 -% @as(usize, 4095)) return error.InputFileOpenFailed;
        defer _ = linux.close(@intCast(fd));
        return writeInput(allocator, @intCast(fd), seed, i - 1, argc == 6);
    }
    return error.BadUsage;
}

fn mainC(argc: c_int, argv: [*]const [*:0]const u8) callconv(.c) c_int {
    cli(argc, argv) catch |err| {
        var buf: [128]u8 = undefined;
        support.writeAll(2, std.mem.print(&buf, "table-fallback: {s}\n", .{@errorName(err)}) catch unreachable) catch {};
        return 1;
    };
    return 0;
}

comptime {
    if (!builtin.is_test) @export(&mainC, .{ .name = "main" });
}

test "normalization at both integer bounds and exceptional keys" {
    try std.testing.expectEqual(C.Value.int(0), normalize(C.Value.float(-0.0)));
    try std.testing.expectEqual(C.Value.int(3), normalize(C.Value.float(3.0)));
    try std.testing.expectEqual(C.Value.float(0x1p63), normalize(C.Value.float(0x1p63)));
    try std.testing.expectEqual(C.Value.int(-0x8000000000000000), normalize(C.Value.float(-0x1p63)));
    try std.testing.expectEqual(C.Value.float(0x1p-1074), normalize(C.Value.float(0x1p-1074)));
    try std.testing.expectEqual(@as(u64, 0x7ff8000000000000), normalize(.{ .tag = .float, .bits = 0xfff0000000000001 }).bits);
}

test "oracle preserves stored payloads and discriminates nil and NaN writes" {
    const nan = C.Value{ .tag = .float, .bits = 0xfff8000000000001 };
    const ops = [_]C.Op{
        .{ .action = 1, .key = .{} },
        .{ .action = 1, .key = nan },
        .{ .action = 0, .key = nan },
        .{ .action = 1, .key = C.Value.float(-0.0), .value = nan },
        .{ .action = 0, .key = C.Value.int(0) },
    };
    var outcomes: [ops.len]C.Observation = undefined;
    try std.testing.expectEqual(.ok, try dynamicOracle(std.testing.allocator, &ops, &outcomes, 1));
    try std.testing.expectEqual(@as(u64, 1), outcomes[0].status);
    try std.testing.expectEqual(@as(u64, 2), outcomes[1].status);
    try std.testing.expectEqual(C.Observation{}, outcomes[2]);
    try std.testing.expectEqual(nan, outcomes[4].value);
}
