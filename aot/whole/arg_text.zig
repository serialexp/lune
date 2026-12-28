//! Linux argv strings are process-lifetime roots. Build one pool before
//! entry, interning with the image's immutable literals so equality and
//! table probes keep their usual pointer comparison. No allocation per use.
const std = @import("std");
const String = extern struct {
    len: usize,
    hash: u64,
    points: usize,

    fn bytes(s: *const String) []const u8 {
        return (@as([*]const u8, @ptrCast(s)) + 24)[0..s.len];
    }
};
fn insert(slots: []?*const String, s: *const String) *const String {
    var i = s.hash & (slots.len - 1);
    while (slots[i]) |other| : (i = (i + 1) & (slots.len - 1)) {
        if (other.hash != s.hash or other.len != s.len) continue;
        for (s.bytes(), other.bytes()) |a, b| {
            if (a != b) break;
        } else return other;
    }
    slots[i] = s;
    return s;
}

// The kernel already bounds aggregate argv bytes. Only argv[1..argc] is
// rewritten, after validation. Offsets are PC-relative, never host pointers.
export fn arguments(stack: [*]usize, literals: [*]const i32) linksection(".entry") callconv(.c) bool {
    const args = stack[2 .. stack[0] + 1];
    if (args.len == 0) return true;
    const count: usize = @intCast(literals[0]);
    var capacity: usize = 4;
    while (capacity < 2 * (count + args.len)) capacity *= 2;
    // Linux exec lays out the argument strings contiguously, but no such
    // assumption is needed: size each validated argument independently.
    var size = capacity * 8 + args.len * 32;
    for (args) |arg| {
        var p: [*]const volatile u8 = @ptrFromInt(arg);
        while (p[0] != 0) : (p += 1) size += 1;
    }
    const address = std.os.linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (@as(isize, @bitCast(address)) < 0) return false;
    const slots = @as([*]?*const String, @ptrFromInt(address))[0..capacity];
    var cursor = address + capacity * 8;
    for (0..count) |i| {
        const end = @intFromPtr(literals + i + 2);
        _ = insert(slots, @ptrFromInt(end - @as(usize, @intCast(-literals[i + 1]))));
    }
    for (args) |*arg| {
        const p: [*]const u8 = @ptrFromInt(arg.*);
        const dst: [*]u8 = @ptrFromInt(cursor + 24);
        var n: usize = 0;
        var points: usize = 0;
        while (p[n] != 0) : (n += 1) {
            dst[n] = p[n];
            points += @intFromBool(p[n] & 0xc0 != 0x80);
        }
        dst[n] = 0;
        const s: *String = @ptrFromInt(cursor);
        s.* = .{ .len = n, .points = points, .hash = @import("text_hash.zig").hash(dst[0..n]) };
        const canonical = insert(slots, s);
        arg.* = @intFromPtr(canonical);
        if (canonical == s) cursor += (n + 32) & ~@as(usize, 7);
    }
    return true;
}
