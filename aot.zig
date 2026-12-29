//! Standalone packed-buffer experiment, not part of the Mahina VM.
pub const debug = @import("jit_unwind").debug;
const std = @import("std");
const k = @import("aot/kernels.zig");
pub const compiler = @import("aot/compiler.zig");

test {
    _ = @import("aot/whole/source_file.zig");
    _ = @import("aot/whole/cli_startup.zig");
    _ = @import("aot/whole/cli_print_test.zig");
    _ = @import("aot/whole/cli_number_test.zig");
    _ = @import("aot/whole/cli_arith_test.zig");
    _ = @import("aot/whole/dense_loop_test.zig");
    _ = @import("aot/whole/record_shape_test.zig");
    _ = @import("aot/whole/call_closure_test.zig");
    _ = @import("aot/whole/table_fallback_test.zig");
    _ = @import("aot/whole/dense_alloc_test.zig");
    _ = @import("aot/whole/cross_call_loop_test.zig");
    _ = @import("aot/whole/power.zig");
    _ = @import("aot/whole/roots.zig");
    _ = @import("aot/whole/order_flow.zig");
    _ = @import("aot/packed_native.zig");
    _ = @import("aot/packed_lower.zig");
    _ = @import("aot/selection.zig");
    _ = @import("aot/source_affine.zig");
    _ = @import("aot/grid_native.zig");
    _ = @import("aot/rank_native.zig");
    _ = @import("aot/ring.zig");
    _ = @import("aot/ring_native.zig");
    _ = @import("aot/source_ring.zig");
    _ = @import("aot/source_grid.zig");
    _ = compiler;
}

fn decode(kernel: *const k.Kernel, wire: []const u8, values: []u32) bool {
    if (wire.len < 2) return false;
    const n = @as(usize, wire[0]) * 256 + wire[1];
    if (values.len != n or wire.len != 2 + 4 * n) return false;
    kernel.run(@ptrCast(values.ptr), wire.ptr + 2, n);
    return true;
}
fn encode(kernel: *const k.Kernel, values: []const u32, wire: []u8) bool {
    const n = values.len;
    if (n > 65535 or wire.len != 2 + 4 * n) return false;
    wire[0] = @intCast(n / 256);
    wire[1] = @truncate(n);
    kernel.run(wire.ptr + 2, @ptrCast(values.ptr), n);
    return true;
}
const expect = std.testing.expect;
fn pattern(i: usize) u32 {
    const edge = [_]u32{ 0, 1, 0x7fffffff, 0x80000000, 0xffffffff, 0x80402010 };
    return if (i < edge.len) edge[i] else @as(u32, @intCast(i)) *% 2654435761;
}
test "invalid lengths preserve destinations; exact sizes through U16 max match independent arithmetic" {
    var words: [65536]u32 = undefined;
    var buf: [3 + 4 * 65536]u8 = undefined;
    const wire = buf[1..];
    for (k.kinds) |kind| {
        if (!kind.available()) continue;
        var kernel = try k.build(std.testing.allocator, kind);
        defer kernel.deinit();
        @memset(&words, 0xaaaaaaaa);
        @memset(wire, 0xaa);
        wire[0] = 0;
        wire[1] = 2;
        for ([_]usize{ 0, 1, 2, 6, 9, 11 }) |len| {
            try expect(!decode(&kernel, wire[0..len], words[0..2]));
            try expect(!encode(&kernel, words[0..2], wire[0..len]));
        }
        try expect(!decode(&kernel, wire[0..10], words[0..1]));
        try expect(!encode(&kernel, &words, wire));
        try expect(wire[0] == 0 and wire[1] == 2);
        for (wire[2..]) |b| try expect(b == 0xaa);
        for (words) |x| try expect(x == 0xaaaaaaaa);
        for (0..36) |i| {
            const n = switch (i) {
                34 => @as(usize, 256),
                35 => @as(usize, 65535),
                else => i,
            };
            const out = wire[0 .. 2 + 4 * n];
            for (words[0..n], 0..) |*x, j| x.* = pattern(j);
            try expect(encode(&kernel, words[0..n], out));
            try expect(out[0] == n / 256 and out[1] == n % 256);
            for (words[0..n], 0..) |x, j| {
                for (0..4) |b| try expect(out[2 + j * 4 + b] == @as(u8, @truncate(x >> @intCast(24 - b * 8))));
            }
            @memset(words[0..n], 0xaabbccdd);
            try expect(decode(&kernel, out, words[0..n]));
            for (words[0..n], 0..) |x, j| try expect(x == pattern(j));
        }
    }
}

test "guard both ends of exact payloads against vector overreads and overwrites" {
    const p = std.heap.pageSize();
    const mem = try std.posix.mmap(null, 5 * p, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(mem);
    for ([_]usize{ p, 3 * p }) |offset| {
        try expect(std.posix.errno(std.os.linux.mprotect(mem.ptr + offset, p, .{ .READ = true, .WRITE = true })) == .SUCCESS);
    }
    for (k.kinds) |kind| {
        if (!kind.available()) continue;
        var kernel = try k.build(std.testing.allocator, kind);
        defer kernel.deinit();
        for (0..34) |n| {
            for ([_]usize{ p, 2 * p - 4 * n }) |off| {
                const src = mem[off..][0 .. 4 * n];
                const dst = mem[off + 2 * p ..][0 .. 4 * n];
                @memset(src, 0x5a);
                @memset(dst, 0xa5);
                kernel.run(dst.ptr, src.ptr, n);
                try std.testing.expectEqualSlices(u8, src, dst);
            }
        }
    }
}
const linux = std.os.linux;
fn now() u64 {
    var t: linux.timespec = undefined;
    if (linux.clock_gettime(.THREAD_CPUTIME_ID, &t) != 0) @panic("clock_gettime");
    return @intCast(t.sec * 1000000000 + t.nsec);
}

// Materialize both buffers. The indirect calls escape their contents to
// machine code opaque to Zig; validate all 42 bytes on every iteration.
noinline fn roundTrip(kernel: *const k.Kernel, rounds: usize, comptime mode: Mode) !u64 {
    var wire: [42]u8 align(64) = undefined;
    var out: [42]u8 align(64) = undefined;
    var values: [10]u32 align(64) = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    if (!encode(kernel, &values, &wire)) return error.BadSetup;
    var sum: u64 = 0;
    var left = rounds;
    while (left != 0) : (left -= 1) {
        if (mode == .wide_store or mode == .matched) {
            // Only legal here: bytes 3..5 are invariant and known. Avoid a
            // one-byte store immediately before a wider overlapping read.
            const first: *align(1) u32 = @ptrCast(wire[2..6]);
            first.* = 0x01000000 | @as(u32, @truncate(left & 255));
        } else wire[2] = @truncate(left);
        if (!decode(kernel, &wire, &values) or !encode(kernel, &values, &out) or !same(&wire, &out, mode)) return error.Mismatch;
        sum = (sum + values[0]) % 1000000007;
    }
    return sum;
}

test "board checksum matches Mahina" {
    for (k.kinds) |kind| {
        if (!kind.available()) continue;
        var kernel = try k.build(std.testing.allocator, kind);
        defer kernel.deinit();
        inline for (.{ Mode.roundtrip, Mode.split_compare, Mode.wide_store, Mode.matched }) |mode| {
            try expect(try roundTrip(&kernel, 50000, mode) == 981878781);
        }
    }
}

const Mode = enum { payload, roundtrip, split_compare, wide_store, matched };
fn same(a: *const [42]u8, b: *const [42]u8, comptime mode: Mode) bool {
    if (mode == .roundtrip) return std.mem.eql(u8, a, b);
    if (mode == .matched) {
        // Match the scalar prefix and two vector stores of split10.
        return std.mem.eql(u8, a[0..2], b[0..2]) and
            std.mem.eql(u8, a[2..6], b[2..6]) and
            std.mem.eql(u8, a[6..10], b[6..10]) and
            std.mem.eql(u8, a[10..26], b[10..26]) and
            std.mem.eql(u8, a[26..], b[26..]);
    }
    // Compare on store boundaries rather than loading across header/payload.
    return std.mem.eql(u8, a[0..2], b[0..2]) and std.mem.eql(u8, a[2..34], b[2..34]) and std.mem.eql(u8, a[34..], b[34..]);
}

test "every comparison observes every byte" {
    const a: [42]u8 = @splat(0);
    var b = a;
    for (&b) |*byte| {
        byte.* = 1;
        try expect(!same(&a, &b, .roundtrip));
        try expect(!same(&a, &b, .split_compare));
        try expect(!same(&a, &b, .matched));
        byte.* = 0;
    }
}
const samples = 13;
fn measure(kernels: []const k.Kernel, names: []const k.Kind, comptime mode: Mode, n: usize, rounds: usize) !void {
    var wire: [2 + 4 * 65535]u8 align(64) = undefined;
    const src = wire[2..];
    var dst: [4 * 65535]u8 align(64) = undefined;
    for (src[0 .. 4 * n], 0..) |*b, i| b.* = @truncate(pattern(i / 4) >> @intCast(8 * (i % 4)));
    const expected: u64 = if (mode == .payload) 0 else switch (rounds) {
        50000 => 981878781,
        1000000 => 20553769,
        else => return error.MissingBoardOracle,
    };
    var times: [k.kinds.len][samples]u64 = undefined;
    for (0..samples + 1) |rep| {
        for (0..kernels.len) |i| {
            const idx = (i + rep) % kernels.len;
            const kernel = &kernels[idx];
            if (mode == .payload) @memset(dst[0 .. 4 * n], 0xcd);
            const start = now();
            switch (mode) {
                .payload => for (0..rounds) |_| kernel.run(&dst, src, n),
                else => {
                    const sum = try roundTrip(kernel, rounds, mode);
                    if (sum != expected) return error.BadChecksum;
                },
            }
            const elapsed = now() - start;
            if (mode == .payload) for (0..4 * n) |j| {
                if (dst[j] != src[j ^ 3]) return error.BadPayload;
            };
            if (rep != 0) times[idx][rep - 1] = elapsed;
        }
    }
    for (names, 0..) |kind, i| {
        const raw = times[i];
        std.mem.sort(u64, &times[i], {}, std.sort.asc(u64));
        std.debug.print("{s} {d} {d} {s} {d} {d} {d} {any}\n", .{ @tagName(mode), n, rounds, @tagName(kind), times[i][samples / 2], times[i][0], times[i][samples - 1], raw });
    }
}

pub fn main() !void {
    var kernels: [k.kinds.len]k.Kernel = undefined;
    var names: [k.kinds.len]k.Kind = undefined;
    var count: usize = 0;
    defer for (kernels[0..count]) |*kernel| kernel.deinit();
    for (k.kinds) |kind| {
        if (!kind.available()) continue;
        const start = now();
        kernels[count] = try k.build(std.heap.c_allocator, kind);
        const elapsed = now() - start;
        names[count] = kind;
        const code = kernels[count].page.code;
        count += 1;
        std.debug.print("code {s} {d} {d} {x}\n", .{ @tagName(kind), code.len, elapsed, code });
    }
    std.debug.print("mode words rounds variant median_ns min_ns max_ns raw_ns\n", .{});
    for ([_]usize{ 50000, 1000000 }) |rounds| {
        inline for (.{ Mode.roundtrip, Mode.split_compare, Mode.wide_store, Mode.matched }) |mode| {
            try measure(kernels[0..count], names[0..count], mode, 10, rounds);
        }
        try measure(kernels[0..count], names[0..count], .payload, 10, rounds);
    }
    for ([_]usize{ 1, 3, 4, 7, 8, 9, 11, 16, 32, 256, 65535 }) |n| {
        try measure(kernels[0..count], names[0..count], .payload, n, @min(500000, 8000000 / n));
    }
}
