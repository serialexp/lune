pub const shortest_mode = false;
pub const debug = @import("jit_unwind").debug;
const judge = @import("float_judge");
comptime {
    if (!@import("builtin").is_test) @export(&judge.runMain, .{ .name = "main" });
}
test "float regions and precision crossings" {
    try judge.verify();
}
