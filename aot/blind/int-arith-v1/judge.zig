const std = @import("std");
const shared = @import("ring_common");
const vm = @import("mahina");
const Value = vm.value.Value;
const C = @import("cases.zig");
pub const debug = @import("jit_unwind").debug;
const Number = extern struct {
    bits: u64 = 0,
    kind: u32 = 0,
    status: u32 = 0,
    fn value(n: Number) Value {
        return switch (n.kind) {
            1 => Value.int(@bitCast(n.bits)),
            2 => Value.float(@bitCast(n.bits)),
            else => Value.nil(),
        };
    }
    fn number(v: Value) Number {
        return if (v.isInt()) .{ .kind = 1, .bits = @bitCast(v.asInt()) } else if (v.isFloat()) .{ .kind = 2, .bits = @bitCast(v.asFloat()) } else .{};
    }
};
extern fn arithmetic(u32, Number, Number) callconv(.c) Number;
fn oracle(op: C.Op, x: Number, y: Number) Number {
    const a = x.value();
    const b = y.value();
    const ar = vm.arith;
    const v = switch (op) {
        .add => ar.add(a, b),
        .sub => ar.sub(a, b),
        .mul => ar.mul(a, b),
        .neg => ar.neg(a),
        .div => ar.div(a, b),
        .idiv => ar.floorDiv(a, b),
        .mod => ar.mod(a, b),
        .floor => if (x.kind == 0) return .{ .status = 3 } else return Number.number(vm.stdlib_math.floorOf(a)),
    };
    const result = Number.number(v catch |err| return .{ .status = if (err == error.DivisionByZero) 1 else 2 });
    return result;
}
fn check(got: Number, want: Number) !void {
    if (got.status != want.status) return error.WrongStatus;
    if (got.kind != want.kind) return error.WrongTag;
    if (got.bits != want.bits) return error.WrongBits;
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
        \\call arithmetic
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
        \\1: mov $-1, %%rdx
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
fn cross(x: Number, y: Number) !void {
    for (0..8) |i| {
        const op: C.Op = @fromBackingInt(@intCast(i));
        const want = oracle(op, x, y);
        const probe: *const fn (u32, Number, Number) callconv(.c) Number = @ptrCast(&checkedCall);
        const got = probe(@intCast(i), x, y);
        if (got.status == 0xffffffff) return error.BadAbi;
        try shared.checkControls(shared.Fp.read());
        check(got, want) catch |err| {
            var buf: [180]u8 = undefined;
            try shared.writeAll(2, try std.mem.print(&buf, "{s} {x}/{d} {x}/{d} got {x} want {x}: ", .{ @tagName(op), x.bits, x.kind, y.bits, y.kind, got.bits, want.bits }));
            return err;
        };
    }
}
fn preflight(seed: u32) !void {
    shared.Fp.prepare();
    const edge = [_]u64{ 0, 1, 2, 3, 7, 0xffffffffffffffff, 0xfffffffffffffffe, 0x8000000000000000, 0x7fffffffffffffff, 0x8000000000000001, 0x0010000000000000, 0xfffffffffffff, 0x3ff0000000000000, 0xbff0000000000000, 0x43dfffffffffffff, 0x43e0000000000000, 0xc3e0000000000000, 0xc3e0000000000001, 0x7fefffffffffffff, 0x7ff0000000000000, 0xfff0000000000000, 0x7ff8000000000123, 0xfff0000000000042 };
    for (0..3) |k| for (0..3) |j| for (edge) |x| for (edge) |y| try cross(.{ .kind = @intCast(k), .bits = x }, .{ .kind = @intCast(j), .bits = y });
    var rng = shared.Rng{ .state = seed };
    for (0..16384) |_| {
        const x = (@as(u64, rng.uniform(0, 0xffffffff)) << 32) | rng.uniform(0, 0xffffffff);
        const y = (@as(u64, rng.uniform(0, 0xffffffff)) << 32) | rng.uniform(0, 0xffffffff);
        try cross(.{ .kind = rng.uniform(1, 2), .bits = x }, .{ .kind = rng.uniform(1, 2), .bits = y });
    }
    try shared.checkControls(shared.Fp.read());
}
fn inputs(c: *const C.Case) [4]Number {
    var v: [4]Number = @splat(.{});
    for (c.args, 1..) |s, i| v[i] = Number.number(vm.arith.strToNumber(s));
    return v;
}
fn batch(c: *const C.Case, expected: []const Number) !u64 {
    var got: [256]Number = undefined;
    var v = inputs(c);
    shared.Fp.prepare();
    const start = try shared.now();
    for (c.steps[0..c.count], 0..) |s, i| {
        v[0] = arithmetic(@backingInt(s.op), v[s.x], v[s.y]);
        got[i] = v[0];
    }
    const stop = try shared.now();
    try shared.checkControls(shared.Fp.read());
    if (stop <= start) return error.ClockFailed;
    for (expected, got[0..c.count]) |a, b| try check(b, a);
    return stop - start;
}
fn run(seed: u32, export_cases: bool) !void {
    if (std.c.setrlimit(.NPROC, &.{ .cur = 0, .max = 0 }) != 0) return error.ProcessLimitFailed;
    if (!export_cases) try preflight(seed);
    var c: C.Case = undefined;
    var expected: [256]Number = undefined;
    var buf: [4096]u8 = undefined;
    for (0..C.modes) |mode| {
        C.make(&c, mode, seed);
        var used: usize = 0;
        if (export_cases) {
            for (c.args) |s| used += (try std.mem.print(buf[used..], "{s} ", .{s})).len;
            for (c.steps[0..c.count]) |s| {
                buf[used] = '0' + @backingInt(s.op);
                buf[used + 1] = '0' + s.x;
                buf[used + 2] = '0' + s.y;
                used += 3;
            }
            buf[used] = '\n';
            used += 1;
        } else {
            var v = inputs(&c);
            for (c.steps[0..c.count], 0..) |s, i| {
                v[0] = oracle(s.op, v[s.x], v[s.y]);
                expected[i] = v[0];
            }
            _ = try batch(&c, expected[0..c.count]);
            for (0..shared.samples) |_| {
                const ns = try batch(&c, expected[0..c.count]);
                used += (try std.mem.print(buf[used..], "1 {d} {d}\n", .{ mode, ns })).len;
            }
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
test "arithmetic region plan and FMA-sensitive split rounding" {
    var c: C.Case = undefined;
    for (0..C.modes) |mode| {
        C.make(&c, mode, 1);
        try std.testing.expect(c.count >= 1 and c.count <= 256);
        if (mode == 43) {
            const v = inputs(&c);
            const product = oracle(.mul, v[1], v[2]);
            try check(oracle(.add, product, v[3]), .{ .kind = 2 });
            try std.testing.expect(@mulAdd(f64, v[1].value().asFloat(), v[2].value().asFloat(), -1.0) == -0x1p-54);
        }
    }
    const min = Number{ .kind = 1, .bits = 1 << 63 };
    const minus = Number{ .kind = 1, .bits = 0xffffffffffffffff };
    try check(oracle(.idiv, min, minus), min);
    try check(oracle(.mod, min, minus), .{ .kind = 1 });
    try check(oracle(.floor, .{ .kind = 2, .bits = 1 << 63 }, .{}), .{ .kind = 1 });
}
