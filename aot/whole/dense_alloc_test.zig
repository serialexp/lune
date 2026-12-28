test "aot.dense zero, page slack, moving growth, failure preserves descriptor, release" {
    const std = @import("std");
    const pages = @import("../../src/nativegen_mcode.zig");
    if (!pages.is_x64_linux) return error.SkipZigTest;
    var a = @import("../../src/x64.zig").Assembler.init(std.testing.allocator);
    defer a.deinit();
    const labels = try @import("dense_alloc.zig").Labels.init(&a);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.e, labels.exact);
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.e, labels.grow);
    try a.jmp(labels.release);
    try labels.emit(&a);
    try a.resolve();
    var page = try pages.mapExecutable(a.code.items);
    defer page.deinit();
    const Descriptor = extern struct { data: ?[*]u64 = null, len: u64 = 0, capacity: u64 = 0 };
    const run = page.entry(fn (*Descriptor, u64, u64) callconv(.c) u64);
    var d = Descriptor{};
    defer _ = run(&d, 0, 2);
    try std.testing.expectEqual(0, run(&d, 0, 0));
    try std.testing.expect(d.data == null);
    try std.testing.expectEqual(0, run(&d, 1, 0));
    d.data.?[0] = 713;
    d.len = 1;
    for ([_]u64{ 511, 513, 8192, 262144 }) |n| {
        try std.testing.expectEqual(0, run(&d, n, 1));
        try std.testing.expect(d.capacity >= n * 8 and d.len == 1 and d.data.?[0] == 713);
    }
    const saved = d;
    for ([_]u64{ 1 << 61, (1 << 61) - 1 }) |n| {
        try std.testing.expectEqual(1, run(&d, n, 1));
        try std.testing.expectEqual(saved, d);
        try std.testing.expectEqual(713, d.data.?[0]);
    }
    try std.testing.expectEqual(0, run(&d, 0, 2));
    try std.testing.expectEqual(Descriptor{}, d);
}
