//! Diagnostic output only. Never used to make a compilation decision.
const std = @import("std");
const compiler = @import("compiler.zig");
const native = @import("packed_native.zig");
const selection = @import("selection.zig");
const source = @import("source_packed.zig");
const cost = @import("score.zig");
const enc = @import("machine_x64.zig");
const cwd = std.Io.Dir.cwd;

const Candidate = struct {
    key: []const u8,
    instructions: usize,
    score: ?struct { estimate: f64, bottleneck: []const u8 },
    binary: ?[64]u8 = null,
    entry: ?usize = null,
    end: ?usize = null,
    body_bytes: ?usize = null,
};

fn digest(data: []const u8) [64]u8 {
    var bytes: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &bytes, .{});
    return std.fmt.bytesToHex(bytes, .lower);
}

pub fn mkdir(io: std.Io, path: []const u8) !void {
    try cwd().createDir(io, path, .fromMode(0o700));
}

fn file(io: std.Io, path: []const u8, data: []const u8) !void {
    try cwd().writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true } });
}

fn image(io: std.Io, root: []const u8, row: *Candidate, kernel: native.Kernel) !void {
    var path: [4096]u8 = undefined;
    try mkdir(io, try std.mem.print(&path, "{s}/{s}", .{ root, row.key }));
    try file(io, try std.mem.print(&path, "{s}/{s}/round_trip.bin", .{ root, row.key }), kernel.page.code);
    row.binary = digest(kernel.page.code);
    row.entry = enc.start;
    row.end = kernel.end;
    row.body_bytes = kernel.end - enc.start;
}

/// Normal reports export only the executed image. The separate audit mode
/// intentionally emits and checks all alternatives, including abstentions.
pub fn report(io: std.Io, gpa: std.mem.Allocator, root: []const u8, model: cost.Model, text: ?[]const u8, loop: *const source.Loop, rounds: u32, audit: bool) !void {
    const ranking = try selection.rank(&loop.program, .{ .model = model });
    var rows: [64]Candidate = undefined;
    var keys: [64][]const u8 = undefined;
    var result: ?u64 = null;
    try mkdir(io, root);
    for (0..ranking.len) |i| {
        const rec = ranking.at(i);
        keys[i] = rec.key();
        rows[i] = .{ .key = keys[i], .instructions = rec.instructions, .score = if (rec.score) |s| .{ .estimate = s.estimate, .bottleneck = s.bottleneck.label() } else null };
        if (i == 0 and ranking.supported != 0) {
            var exe = try compiler.emit(gpa, loop, &ranking);
            defer exe.deinit();
            if (audit) try native.verify(exe.kernel, rec.plan);
            if (text != null) result = try exe.run(rounds);
            try image(io, root, &rows[i], exe.kernel);
        } else if (audit) {
            var kernel = try native.build(gpa, rec.plan);
            defer kernel.deinit();
            try native.verify(kernel, rec.plan);
            try image(io, root, &rows[i], kernel);
        }
    }
    const dependency = model == .dependency;
    const wire = std.fmt.bytesToHex(loop.wire, .lower);
    const data = try std.json.Stringify.valueAlloc(gpa, .{
        .schema = "offline-selection-v2",
        .backend = "zig-native",
        .scorer = @as([]const u8, if (dependency) "path-max-v1" else "count-v1"),
        .unit = @as([]const u8, if (dependency) "cycles per trip" else "instructions"),
        .profile = if (dependency) cost.ryzen.source else null,
        .margin = ranking.margin,
        .candidates = rows[0..ranking.len],
        .shortlist = keys[0..ranking.shortlist],
        .unsupported = keys[ranking.supported..ranking.len],
        .frontend = if (text) |src| .{
            .source_sha256 = digest(src),
            .analysis_steps = loop.steps,
            .rounds = rounds,
            .initial_wire = wire[0 .. 2 * loop.input().len],
            .initial_checksum = loop.checksum,
            .words = loop.program.words,
            .effects = loop.program.ops[0..loop.program.len],
            .executed = if (result != null) keys[0] else null,
            .result = result,
        } else null,
    }, .{});
    defer gpa.free(data);
    var buf: [4096]u8 = undefined;
    try file(io, try std.mem.print(&buf, "{s}/selection.json", .{root}), data);
    const msg = try std.mem.print(&buf, "{s}: {d} candidates, {d} unsupported, {d} shortlisted, selected {s}, result {?d}\n", .{ @tagName(model), ranking.len, ranking.len - ranking.supported, ranking.shortlist, if (ranking.supported != 0) keys[0] else "none", result });
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}
