//! Trusted, full-domain comparison. Both entries use the ring-v2 SysV ABI
//! and its same indirect call, volatile result stores and CPU clock.
const std = @import("std");
pub const debug = @import("jit_unwind").debug;
pub const ring_v2_input_consumer = true;
const shared = @import("ring_common");
const judge = @import("aot/blind/ring-v2/judge.zig");
const fold = @import("aot/ring.zig");
const native = @import("aot/ring_native.zig");
const source = @import("aot/source_ring.zig");

extern fn ring(n: u32, t: u32) callconv(.c) u32;
extern fn matchedRow(t: u32, out: *[3]u32) callconv(.c) void;

const pair_count = 16;
const Entries = [2]shared.Entry;

fn requireResult(entry: shared.Entry, arm: usize, n: u32, t: u32, expected: u32) !void {
    const got = entry(n, t);
    if (got != expected) {
        var buf: [128]u8 = undefined;
        try shared.writeAll(2, try std.mem.print(&buf, "arm {d} ring({d}, {d}): got {d}, expected {d}\n", .{ arm, n, t, got, expected }));
        return error.RingMismatch;
    }
}

fn checkDomain(entries: Entries, plan: *const fold.Plan) !void {
    var slots: [shared.max_t]u8 = undefined;
    for (1..shared.max_t + 1) |length| {
        const t: u32 = @intCast(length);
        const row = &plan.rows[length - 1];
        var expected_row: [3]u32 = undefined;
        matchedRow(t, &expected_row);
        if (row.a != expected_row[0] or row.anchors[0] != expected_row[1] or row.anchors[1] != expected_row[2]) {
            var buf: [96]u8 = undefined;
            try shared.writeAll(2, try std.mem.print(&buf, "coefficient row disagreement at t={d}\n", .{t}));
            return error.RingRowMismatch;
        }

        // Independent direct-slot recurrence. Sweep every prefix and cover
        // each quotient phase at its starts/middle/end. The first 13 offsets
        // cover every absolute phase whenever the block is long enough.
        var weighted: u64 = 0;
        for (slots[0..length], 1..) |*slot, i| {
            slot.* = @intCast(i % 13);
            weighted += (i + 1) * slot.*;
        }
        var check: u64 = 0;
        var n: u32 = 0;
        var index: usize = 0;
        for (0..14) |q| {
            for (0..t) |j| {
                if (q == 0 or j < 13 or j == t / 2 or j == t - 1) {
                    for (entries, 0..) |entry, arm| try requireResult(entry, arm, n, t, @intCast(check));
                }
                check = (31 * check + weighted) % 1_000_000_007;
                n += 1;
                index += 1;
                if (index == length) index = 0;
                const new: u8 = @intCast(n % 13);
                const weight = index + 2;
                weighted = weighted - weight * slots[index] + weight * new;
                slots[index] = new;
            }
        }

        // Large n: compare against the independent hybrid at the endpoints,
        // at the radix boundaries, and in all quotient phases near max_n.
        for ([_]u32{ shared.max_n - 1, shared.max_n }) |high_n|
            try requireResult(entries[1], 1, high_n, t, entries[0](high_n, t));
        for ([_]u32{ 1024, 16384, 32768 }) |radix| {
            for (radix - 1..radix + 2) |r| {
                const high_n: u32 = @intCast(r);
                try requireResult(entries[1], 1, high_n, t, entries[0](high_n, t));
            }
        }
        const last_q = shared.max_n / t;
        for (last_q - 13..last_q) |q| {
            for ([_]usize{ 0, length / 2, length - 1 }) |j| {
                const high_n: u32 = @intCast(q * t + j);
                try requireResult(entries[1], 1, high_n, t, entries[0](high_n, t));
            }
        }
    }
}

fn warmup(entry: shared.Entry, batch: *const judge.Batch, actual: *[judge.batch_count]u32) !void {
    shared.Fp.prepare();
    shared.callBatch(entry, &batch.inputs, actual);
    try shared.checkBatch(&batch.inputs, actual, &batch.expected);
}

fn compare(entries: Entries, seed: u32, check: bool) !void {
    var oracle: judge.Oracle = .{};
    var batch: judge.Batch = undefined;
    var actual: [judge.batch_count]u32 = undefined;
    var buf: [2048]u8 = undefined;
    for (0..judge.mode_count) |mode| {
        judge.makeBatch(mode, seed, &oracle, &batch);
        if (check) {
            for (entries) |entry| try warmup(entry, &batch, &actual);
            continue;
        }
        for (0..pair_count) |pair| {
            var times: [2][shared.samples]u64 = undefined;
            for (0..2) |arm| {
                const k = arm ^ (pair & 1);
                try warmup(entries[k], &batch, &actual);
                for (&times[k]) |*elapsed|
                    elapsed.* = try shared.sample(entries[k], &batch.inputs, &actual, &batch.expected);
            }
            var used: usize = 0;
            for (times[0], times[1]) |a, b| {
                used += (try std.mem.print(buf[used..], "{d} {d} {d} {d} {d}\n", .{ mode, judge.batch_count, pair, a, b })).len;
            }
            try shared.writeAll(1, buf[0..used]);
        }
    }
}

fn control(gpa: std.mem.Allocator, plan: *const fold.Plan, name: []const u8) !native.Kernel {
    if (std.mem.eql(u8, name, "bound")) return native.build(gpa, plan, {});
    if (plan.fold.modulus != 1_000_000_007 or plan.fold.period != 13 or plan.bucket_mul != 330382100) return error.WrongControlPlan;
    inline for (.{ "old", "split", "mod", "period", "base", "constants", "splitmod", "all" }) |key| {
        if (std.mem.eql(u8, name, key)) return native.buildStencil(gpa, plan, {}, @embedFile("gap-" ++ key));
    }
    return error.UnknownControl;
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    defer args.deinit();
    _ = args.next();
    const action = args.next() orelse return error.ExpectedAction;
    const check = std.mem.eql(u8, action, "--check");
    if (!check and !std.mem.eql(u8, action, "--measure")) return error.ExpectedAction;
    const seed = try shared.parseSeed(args.next() orelse return error.MissingSeed);
    const variant = args.next();
    const reference = args.next() orelse "witness";
    if (args.next() != null) return error.UnexpectedArgument;

    const gpa = std.heap.c_allocator;
    const spec = try source.derive(gpa, @embedFile("bench/loop_ring.lua"));
    const plan = try fold.prepare(spec);
    var kernel = if (variant) |v| try control(gpa, &plan, v) else try native.build(gpa, &plan, {});
    defer kernel.deinit();
    var old = if (std.mem.eql(u8, reference, "old")) try control(gpa, &plan, "old") else if (std.mem.eql(u8, reference, "witness")) null else return error.UnknownReference;
    defer if (old) |*k| k.deinit();
    const Entry = fn (u32, u32) callconv(.c) u32;
    const entries: Entries = .{ if (old) |*k| k.page.entry(Entry) else &ring, kernel.page.entry(Entry) };
    for (entries) |entry| try shared.preflight(entry, seed);
    if (check) try checkDomain(entries, &plan);
    try compare(entries, seed, check);
}
