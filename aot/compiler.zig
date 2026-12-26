//! In-process compiler. The only inputs are the source, target policy and
//! allocator. Reporting, calibration and differential checks are not phases.
const std = @import("std");
const native = @import("packed_native.zig");
const source = @import("source_packed.zig");
const selection = @import("selection.zig");

pub const Options = selection.Options;
pub const Profile = @import("score.zig").Profile;
pub const ryzen = @import("score.zig").ryzen;

pub const Executable = struct {
    kernel: native.Kernel,
    loop: source.Loop,
    ranking: selection.Ranking,

    pub fn deinit(self: *Executable) void {
        self.kernel.deinit();
        self.* = undefined;
    }

    /// Repeated invocations share code but never share mutable program state.
    /// Fix caller placement modulo a cache line across unrelated relinks.
    /// The indirect call runs once per trip; see cost/README.md, Packed caller placement.
    pub fn run(self: *const Executable, rounds: u32) align(64) !u64 {
        if (rounds == 0) return error.InvalidCountdown;
        var left = rounds;
        var wire = self.loop.wire;
        var checksum: u64 = self.loop.checksum;
        var values: [16]u32 = undefined;
        var out: [66]u8 = undefined;
        const entry = self.kernel.entry();
        while (left != 0) : (left -= 1) {
            if (entry(&wire, &values, &out, left, &checksum) != 1) return error.UnexpectedExit;
        }
        return checksum;
    }
};

pub fn compile(gpa: std.mem.Allocator, text: [:0]const u8, options: Options) !Executable {
    return compileObserved(gpa, text, options, {});
}

pub fn compileObserved(gpa: std.mem.Allocator, text: [:0]const u8, options: Options, observer: anytype) !Executable {
    const loop = try source.derive(gpa, text);
    if (@TypeOf(observer) != void) observer.mark(.derive);
    const ranking = try selection.rank(&loop.program, options);
    if (@TypeOf(observer) != void) observer.mark(.rank);
    return emit(gpa, &loop, &ranking);
}

pub fn emit(gpa: std.mem.Allocator, loop: *const source.Loop, ranking: *const selection.Ranking) !Executable {
    const plan = try ranking.best();
    if (loop.checksum >= plan.modulus or loop.wire[0] != 0 or loop.wire[1] != plan.count) return error.InvalidState;
    return .{ .kernel = try native.build(gpa, plan), .loop = loop.*, .ranking = ranking.* };
}

const testing = std.testing;
const input = @embedFile("../bench/small_array.lua");

test "compile once, release analysis and reuse native code with fresh initial state" {
    var exe = compile(testing.allocator, input, .{}) catch |err| switch (err) {
        error.UnsupportedTarget => return error.SkipZigTest,
        else => return err,
    };
    defer exe.deinit();
    try testing.expect(exe.loop.program.len == 24 and exe.ranking.len == 48);
    try testing.expect(exe.loop.input().len == 42 and exe.loop.input()[41] == 10);
    try testing.expectError(error.InvalidCountdown, exe.run(0));
    try testing.expectEqual(625103884, try exe.run(257));
    try testing.expectEqual(16777217, try exe.run(1));
    try testing.expectEqual(625103884, try exe.run(257));
}

test "no emission on invalid source or absent profile fact" {
    try testing.expectError(error.InvalidSource, compile(testing.allocator, "\x00", .{}));
    var profile = ryzen;
    profile.recurrences = @splat(null);
    try testing.expectError(error.UnsupportedModel, compile(testing.allocator, input, .{ .profile = &profile }));
}
