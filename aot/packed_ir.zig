//! Straight-line packed-buffer effects, independent of machine widths and registers.
const std = @import("std");

pub const Lane = struct { offset: u8, slot: u8 };

pub const Op = union(enum) {
    patch: u8, // Write the low byte of the runtime counter into the wire buffer.
    decode: Lane, // Wire BE32 to a native value slot.
    header: u8, // Write a BE16 count at output offset zero.
    encode: Lane, // Write the native slot as BE32 at the output offset.
    require_equal: u8, // Failure exits before the accumulator write.
    accumulate: struct { slot: u8, modulus: u32 },
};

// The full wire size (including the header) must fit require_equal's u8.
const max_words = (255 - 2) / 4;
const max_ops = 2 * max_words + 4;

pub const Program = struct {
    words: u8,
    disjoint: bool = true,
    ops: [max_ops]Op = undefined,
    len: usize = 0,

    pub fn append(self: *Program, op: Op) !void {
        if (self.len >= self.ops.len) return error.TooManyOperations;
        self.ops[self.len] = op;
        self.len += 1;
    }

    pub fn size(self: *const Program) u16 {
        return 2 + 4 * @as(u16, self.words);
    }

    pub fn validate(self: *const Program) !void {
        if (!self.disjoint or self.words == 0 or self.words > max_words) return error.InvalidRegions;
        if (self.len == 0 or self.len > self.ops.len) return error.InvalidEffects;
        const bytes = self.size();
        switch (self.ops[0]) {
            .patch => |offset| if (offset < 2 or offset >= bytes) return error.InvalidPatch,
            else => return error.InvalidPatch,
        }

        // Unique decode definitions and aligned output offsets fit into one
        // bitmap each. The bitmap is indexed by slot or output word respectively.
        var defined: u64 = 0;
        var encoded: u64 = 0;
        var header = false;
        var checked = false;
        for (self.ops[1..self.len], 1..) |op, i| {
            switch (op) {
                .patch => return error.InvalidPatch,
                .decode => |lane| {
                    if (checked or lane.slot >= self.words or lane.offset < 2 or lane.offset > bytes - 4) return error.InvalidDecode;
                    const bit = laneBit(lane.slot);
                    if (defined & bit != 0) return error.InvalidDecode;
                    defined |= bit;
                },
                .header => |count| {
                    if (checked or header or count != self.words) return error.InvalidHeader;
                    header = true;
                },
                .encode => |lane| {
                    if (checked or lane.slot >= self.words or defined & laneBit(lane.slot) == 0 or
                        lane.offset < 2 or lane.offset > bytes - 4 or (lane.offset - 2) % 4 != 0) return error.InvalidEncode;
                    const bit = laneBit((lane.offset - 2) / 4);
                    if (encoded & bit != 0) return error.InvalidEncode;
                    encoded |= bit;
                },
                .require_equal => |length| {
                    if (checked or !header or length != bytes or
                        @popCount(defined) != self.words or @popCount(encoded) != self.words) return error.InvalidComparison;
                    checked = true;
                },
                .accumulate => |acc| {
                    if (!checked or i != self.len - 1 or acc.slot >= self.words or
                        defined & laneBit(acc.slot) == 0 or acc.modulus < 2) return error.InvalidAccumulator;
                },
            }
        }
        if (!checked or self.ops[self.len - 1] != .accumulate) return error.InvalidAccumulator;
    }
};

fn laneBit(slot: u8) u64 {
    return @as(u64, 1) << @intCast(slot);
}

pub fn roundTrip(words: u8, patch: u8, slot: u8, modulus: u32) !Program {
    if (words == 0 or words > max_words) return error.InvalidRegions;
    var program: Program = .{ .words = words };
    try program.append(.{ .patch = patch });
    for (0..words) |i| try program.append(.{ .decode = .{ .offset = @intCast(2 + 4 * i), .slot = @intCast(i) } });
    try program.append(.{ .header = words });
    for (0..words) |i| try program.append(.{ .encode = .{ .offset = @intCast(2 + 4 * i), .slot = @intCast(i) } });
    try program.append(.{ .require_equal = @intCast(program.size()) });
    try program.append(.{ .accumulate = .{ .slot = slot, .modulus = modulus } });
    try program.validate();
    return program;
}

const testing = std.testing;

test "packed IR represents full u8 byte lengths without overflow" {
    var program = try roundTrip(63, 253, 62, 0xffffffff);
    try testing.expectEqual(254, program.size());
    try testing.expectEqual(130, program.len);
    try testing.expectError(error.TooManyOperations, program.append(.{ .patch = 2 }));
    try program.validate();
    try testing.expectError(error.InvalidRegions, roundTrip(0, 2, 0, 2));
    try testing.expectError(error.InvalidRegions, roundTrip(64, 2, 0, 2));
    try testing.expectError(error.InvalidPatch, roundTrip(2, 10, 0, 2));
    try testing.expectError(error.InvalidAccumulator, roundTrip(2, 2, 2, 2));
    try testing.expectError(error.InvalidAccumulator, roundTrip(2, 2, 0, 1));
}

test "packed IR validates bounds, effect order, and complete materialization" {
    const valid = try roundTrip(2, 2, 0, 97);
    var invalid = valid;
    invalid.disjoint = false;
    try testing.expectError(error.InvalidRegions, invalid.validate());
    invalid = valid;
    invalid.len -= 1;
    try testing.expectError(error.InvalidAccumulator, invalid.validate());
    invalid = valid;
    invalid.len = 0;
    try testing.expectError(error.InvalidEffects, invalid.validate());

    const Case = struct { index: usize, op: Op, err: anyerror };
    for ([_]Case{
        .{ .index = 0, .op = .{ .patch = 1 }, .err = error.InvalidPatch },
        .{ .index = 1, .op = .{ .decode = .{ .offset = 7, .slot = 0 } }, .err = error.InvalidDecode },
        .{ .index = 2, .op = valid.ops[1], .err = error.InvalidDecode },
        .{ .index = 3, .op = .{ .header = 1 }, .err = error.InvalidHeader },
        .{ .index = 4, .op = .{ .encode = .{ .offset = 3, .slot = 0 } }, .err = error.InvalidEncode },
        .{ .index = 5, .op = valid.ops[4], .err = error.InvalidEncode },
        .{ .index = 5, .op = valid.ops[6], .err = error.InvalidComparison },
        .{ .index = 6, .op = .{ .require_equal = 9 }, .err = error.InvalidComparison },
        .{ .index = 6, .op = valid.ops[7], .err = error.InvalidAccumulator },
        .{ .index = 7, .op = valid.ops[6], .err = error.InvalidComparison },
    }) |case| {
        invalid = valid;
        invalid.ops[case.index] = case.op;
        try testing.expectError(case.err, invalid.validate());
    }
}

test "packed IR allows interleaved operations and noncanonical lane mapping" {
    var program: Program = .{ .words = 2 };
    for ([_]Op{
        .{ .patch = 9 },
        .{ .decode = .{ .offset = 3, .slot = 1 } },
        .{ .encode = .{ .offset = 2, .slot = 1 } },
        .{ .header = 2 },
        .{ .decode = .{ .offset = 3, .slot = 0 } },
        .{ .encode = .{ .offset = 6, .slot = 0 } },
        .{ .require_equal = 10 },
        .{ .accumulate = .{ .slot = 1, .modulus = 97 } },
    }) |op| try program.append(op);
    try program.validate();

    // Move the first encode before its decode to test the use-before-def guard.
    const decode = program.ops[1];
    program.ops[1] = program.ops[2];
    program.ops[2] = decode;
    try testing.expectError(error.InvalidEncode, program.validate());
}
