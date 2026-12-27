pub const debug = @import("jit_unwind").debug;
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    var args = init.minimal.args.iterate();
    defer args.deinit();
    _ = args.next();
    const script = args.next() orelse return error.ExpectedScript;
    if (args.next() != null) return error.ExtraArgument;
    return @import("aot/whole/compile.zig").file(init.io, init.gpa, script);
}
