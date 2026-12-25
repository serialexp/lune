//! Legalize packed effects into a bounded, deterministic set of x86-64-v3 plans.
const std = @import("std");
const ir = @import("packed_ir.zig");
const native = @import("packed_native.zig");

const widths = [_]u8{ 4, 8, 16, 32 };
const choices = [_]bool{ false, true };

pub fn plans(program: *const ir.Program, buf: *[64]native.Plan) ![]native.Plan {
    try program.validate();
    if (program.words > 16) return error.UnsupportedSize;
    // The regions are disjoint, each lane has one definition, and both
    // directions map to the same byte offsets. The overlapping blocks thus
    // write identical values and can compare their registers without reloading.
    for (program.ops[0..program.len]) |op| {
        const lane = switch (op) {
            .decode, .encode => |lane| lane,
            else => continue,
        };
        if (lane.offset != 2 + 4 * lane.slot) return error.UnsupportedLaneMapping;
    }
    const patch = program.ops[0].patch;
    const acc = program.ops[program.len - 1].accumulate;
    const checksum = 2 + 4 * acc.slot;
    const payload = program.words * 4;

    // ceil(B/p) is exact over [0, limit] when limit*(magic*p - B) < B.
    // With early reduction the two reduced operands sum to less than 2p;
    // the single subtract must also fit a sign-extended imm32.
    const base: u128 = 1 << 64;
    const limit: u128 = 0xffffffff;
    const modulus: u128 = acc.modulus;
    const magic = 0xffffffffffffffff / @as(u64, acc.modulus) + 1;
    const excess = @as(u128, magic) * modulus - base;
    const direct = (limit + modulus - 1) * excess < base;
    const early = modulus < 1 << 31 and limit * excess < base;

    var len: usize = 0;
    for (widths) |first| {
        if (first > payload) break;
        const last = if (first == payload) 0 else trailingWidth(payload, first) orelse continue;
        // The shifted prefix load reads one extra byte (discarded), which
        // still has to lie within the payload.
        const rebuild = patch == 2 and checksum == 2 and first == 8 and payload >= 9;
        for (choices[0..if (rebuild) 2 else 1]) |prefix| {
            for (choices) |mask| {
                for ([_]native.Reduction{ .direct, .divide, .early }) |method| {
                    if ((method == .direct and !direct) or (method == .early and !early)) continue;
                    for (choices) |clean| {
                        // At most four leading widths and one additional
                        // rebuild prefix: (4+1)*2*3*2 <= 64.
                        buf[len] = .{
                            .count = program.words,
                            .first = first,
                            .last = last,
                            .patch = patch,
                            .checksum = checksum,
                            .rebuild = prefix,
                            .mask = mask,
                            .clean = clean,
                            .reduction = method,
                            .modulus = acc.modulus,
                        };
                        len += 1;
                    }
                }
            }
        }
    }
    return buf[0..len];
}

fn trailingWidth(payload: u8, first: u8) ?u8 {
    // Choose the narrowest right-aligned block covering the remainder, but
    // not one that would cover the entire payload by itself.
    for (widths) |width| {
        if (width >= payload) break;
        if (width >= payload - first) return width;
    }
    return null;
}

pub fn key(plan: native.Plan, buf: *[80]u8) []const u8 {
    const patch = if (plan.rebuild) "rebuild" else "byte";
    const mask = if (plan.mask) "reg" else "mem";
    const method = @tagName(plan.reduction);
    const clean = @intFromBool(plan.clean);
    if (plan.last == 0) return std.mem.print(buf, "{d}-{s}-{s}-{s}-vzu{d}", .{
        plan.first, patch, mask, method, clean,
    }) catch unreachable;
    return std.mem.print(buf, "{d}+{d}-{s}-{s}-{s}-vzu{d}", .{
        plan.first, plan.last, patch, mask, method, clean,
    }) catch unreachable;
}

const testing = std.testing;

test "packed lowering preserves reference candidate order and names" {
    const program = try ir.roundTrip(10, 2, 0, 1_000_000_007);
    var buf: [64]native.Plan = undefined;
    var name: [80]u8 = undefined;
    const candidates = try plans(&program, &buf);
    try testing.expectEqual(48, candidates.len);
    // Boolean order: byte/rebuild, mem/reg and vzu0/vzu1. Reduction
    // order: direct/divide/early; the leading width is the outermost loop.
    try testing.expectEqualStrings("8+32-byte-mem-direct-vzu0", key(candidates[0], &name));
    try testing.expectEqualStrings("8+32-byte-mem-direct-vzu1", key(candidates[1], &name));
    try testing.expectEqualStrings("8+32-byte-mem-divide-vzu0", key(candidates[2], &name));
    try testing.expectEqualStrings("8+32-byte-mem-early-vzu0", key(candidates[4], &name));
    try testing.expectEqualStrings("8+32-byte-reg-direct-vzu0", key(candidates[6], &name));
    try testing.expectEqualStrings("8+32-rebuild-mem-direct-vzu0", key(candidates[12], &name));
    try testing.expectEqualStrings("16+32-byte-mem-direct-vzu0", key(candidates[24], &name));
    try testing.expectEqualStrings("32+8-byte-reg-early-vzu1", key(candidates[47], &name));

    const one = try ir.roundTrip(1, 5, 0, 17);
    const single_block = try plans(&one, &buf);
    try testing.expectEqualStrings("4-byte-mem-direct-vzu0", key(single_block[0], &name));
}

test "packed lowering covers every supported length within the candidate bound" {
    var buf: [64]native.Plan = undefined;
    for (1..17) |words| {
        const program = try ir.roundTrip(@intCast(words), 2, 0, 97);
        const candidates = try plans(&program, &buf);
        try testing.expect(candidates.len > 0);
        if (words == 9) try testing.expectEqual(60, candidates.len);
        for (candidates) |plan| {
            try plan.validate();
            const bytes = 4 * words;
            for (0..bytes) |i| {
                try testing.expect(i < plan.first or i >= bytes - plan.last);
            }
            if (plan.rebuild) try testing.expect(plan.first == 8 and words >= 3);
        }
    }
    const oversized = try ir.roundTrip(17, 2, 0, 97);
    try testing.expectError(error.UnsupportedSize, plans(&oversized, &buf));
}

test "packed lowering honors native modulus ranges and rebuild prerequisites" {
    const Case = struct { modulus: u32, methods: u3 };
    for ([_]Case{
        .{ .modulus = 2, .methods = 0b111 },
        .{ .modulus = 97, .methods = 0b111 },
        .{ .modulus = 1_000_000_007, .methods = 0b111 },
        .{ .modulus = 1 << 31, .methods = 0b011 },
        .{ .modulus = 0xffffffff, .methods = 0b010 },
    }) |case| {
        const program = try ir.roundTrip(16, 65, 15, case.modulus);
        var buf: [64]native.Plan = undefined;
        var methods: u3 = 0;
        for (try plans(&program, &buf)) |plan| {
            try plan.validate();
            try testing.expectEqual(62, plan.checksum);
            try testing.expectEqual(65, plan.patch);
            try testing.expectEqual(case.modulus, plan.modulus);
            try testing.expect(!plan.rebuild);
            methods |= switch (plan.reduction) {
                .direct => 0b001,
                .divide => 0b010,
                .early => 0b100,
            };
        }
        try testing.expectEqual(case.methods, methods);
    }

    const patches = [_]u8{ 3, 2 };
    const slots = [_]u8{ 0, 1 };
    for (patches, slots) |patch, slot| {
        const program = try ir.roundTrip(10, patch, slot, 97);
        var buf: [64]native.Plan = undefined;
        const candidates = try plans(&program, &buf);
        try testing.expectEqual(36, candidates.len);
        for (candidates) |plan| try testing.expect(!plan.rebuild);
    }
}

test "packed lowering rejects valid scalar programs with permuted or unaligned lanes" {
    const valid = try ir.roundTrip(2, 2, 0, 97);
    var buf: [64]native.Plan = undefined;
    var program = valid;
    // Independent lanes can be scheduled out of slot order in both directions.
    program.ops[1] = valid.ops[2];
    program.ops[2] = valid.ops[1];
    program.ops[4] = valid.ops[5];
    program.ops[5] = valid.ops[4];
    try testing.expectEqual(24, (try plans(&program, &buf)).len);

    program = valid;
    program.ops[4].encode.slot = 1;
    program.ops[5].encode.slot = 0;
    try program.validate();
    try testing.expectError(error.UnsupportedLaneMapping, plans(&program, &buf));

    program = valid;
    program.ops[1].decode.offset = 3;
    try program.validate();
    try testing.expectError(error.UnsupportedLaneMapping, plans(&program, &buf));

    program = valid;
    program.ops[0] = .{ .patch = 0 };
    try testing.expectError(error.InvalidPatch, plans(&program, &buf));
}
