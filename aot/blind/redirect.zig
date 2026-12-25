//! Trusted stdio shim for proc.run's sandbox launches. File-backed stdout and
//! stderr are necessary for the sandbox's RLIMIT_FSIZE to cap both streams.
const std = @import("std");
const c = std.c;
pub const debug = @import("jit_unwind").debug;

fn redirect(fd: c_int, target: c_int) bool {
    if (fd < 0) return false;
    if (fd == target) return true;
    const result = c.dup2(fd, target);
    _ = c.close(fd);
    return result >= 0;
}

pub export fn main(argc: c_int, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) callconv(.c) c_int {
    if (argc < 4) return 125;
    const command = argv[3].?;
    if (command[0] != '/') return 125;
    if (!redirect(c.open("/dev/null", .{}), 0)) return 125;
    const flags: c.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true };
    if (!redirect(c.open(argv[1].?, flags, @as(c_uint, 0o600)), 1)) return 125;
    if (!redirect(c.open(argv[2].?, flags, @as(c_uint, 0o600)), 2)) return 125;
    _ = c.execve(command, argv + 3, env);
    return 125;
}
