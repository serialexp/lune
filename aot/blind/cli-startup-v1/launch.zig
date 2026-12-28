//! Trusted transport inside the sandbox, outside wait4/strace: generate the
//! identical raw arguments, then replace this process with the measurement tool.
const std = @import("std");
const shared = @import("ring_common");
const C = @import("cases.zig");
pub const debug = @import("jit_unwind").debug;
pub export fn main(argc: c_int, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) callconv(.c) c_int {
    if (argc < 4 or argc > 20) return 125;
    const seed = shared.parseSeed(argv[1].?) catch return 125;
    const mode = shared.parseSeed(argv[2].?) catch return 125;
    if (mode > C.modes) return 125;
    var c: C.Case = undefined;
    C.make(&c, mode - 1, seed);
    var args: [280:null]?[*:0]const u8 = @splat(null);
    const n: usize = @intCast(argc - 3);
    @memcpy(args[0..n], argv[3..][0..n]);
    for (c.args[1..c.count], n..) |s, i| args[i] = s;
    _ = std.c.execve(args[0].?, &args, env);
    return 125;
}
