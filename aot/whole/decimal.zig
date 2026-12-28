const pairs = blk: {
    var bytes: [200]u8 = undefined;
    for (0..100) |i| {
        bytes[2 * i] = '0' + i / 10;
        bytes[2 * i + 1] = '0' + i % 10;
    }
    break :blk bytes;
};
pub export fn decimal(value: i64, end: [*]u8, width: u8) linksection(".entry") [*]u8 {
    var p = end;
    var x = @abs(value);
    while (x >= 100) {
        const i = (x % 100) * 2;
        p -= 2;
        @memcpy(p[0..2], pairs[i..][0..2]);
        x /= 100;
    }
    if (x >= 10) {
        p -= 2;
        @memcpy(p[0..2], pairs[x * 2 ..][0..2]);
    } else {
        p -= 1;
        p[0] = '0' + @as(u8, @intCast(x));
    }
    if (value < 0) {
        p -= 1;
        p[0] = '-';
    }
    // At most 255 bytes; keep this leaf independent of memset.
    while (@intFromPtr(p) > @intFromPtr(end) - width) {
        p -= 1;
        @as(*volatile u8, @ptrCast(p)).* = ' ';
    }
    return p;
}
