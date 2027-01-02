pub const debug = @import("jit_unwind").debug;
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    defer args.deinit();
    _ = args.next();
    const passes = @import("aot/whole/passes.zig");
    var options = passes.Options{};
    var report = false;
    const script = while (args.next()) |arg| {
        if (std.mem.startsWith(u8, arg, "--load-eighths=")) {
            options.load_eighths = try std.fmt.parseUnsigned(u8, arg[15..], 10);
            if (options.load_eighths < 3 or options.load_eighths > 7) return error.InvalidLoad;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--slab-kib=")) {
            const kib = try std.fmt.parseUnsigned(u32, arg[11..], 10);
            if (kib < 8 or kib > 1024 or kib & (kib - 1) != 0) return error.InvalidSlabSize;
            options.slab_bytes = @intCast(kib * 1024);
            continue;
        }
        if (std.mem.eql(u8, arg, "--stress-gc")) {
            options.stress_gc = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--no-opt")) {
            options.no_opt = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--call-census")) {
            options.census = .{};
            continue;
        }
        if (std.mem.eql(u8, arg, "--code-map")) {
            options.map.arena = init.arena.allocator();
            continue;
        }
        if (std.mem.eql(u8, arg, "--report-passes")) {
            report = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--disable=")) {
            if (options.disabled != null) return error.ExtraArgument;
            options.disabled = std.meta.stringToEnum(passes.Pass, arg[10..]) orelse return error.UnknownPass;
            continue;
        }
        break arg;
    } else return error.ExpectedScript;
    if (args.next() != null) return error.ExtraArgument;
    // Exactly one source and one publication per invocation. Keep the
    // allocator injected, but reclaim the CLI's scratch in a single batch.
    try @import("aot/whole/compile.zig").file(init.io, init.arena.allocator(), script, &options);
    if (report) try options.report(init.io);
    if (options.map.arena != null) try options.map.report(init.io);
}
