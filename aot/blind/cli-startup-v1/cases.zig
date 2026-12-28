//! Construct raw byte vectors in caller-owned storage. No text transport.
const std = @import("std");
const Rng = @import("ring_common").Rng;
pub const modes = 64;
pub const diagnostic = "mahina: error: command-line argument is not valid UTF-8\n";
pub const Fault = enum { none, short, interrupt, zero, negative };
pub const Case = struct {
    data: [65536]u8 = undefined,
    args: [257][*:0]const u8 = undefined,
    count: usize = 1,
    used: usize = 0,
    fault: Fault = .none,

    fn begin(c: *Case) void {
        c.args[c.count] = @ptrCast(&c.data[c.used]);
        c.count += 1;
    }
    fn append(c: *Case, s: []const u8) void {
        @memcpy(c.data[c.used..][0..s.len], s);
        c.used += s.len;
    }
    fn fill(c: *Case, n: usize) void {
        @memset(c.data[c.used..][0..n], 'A');
        c.used += n;
    }
    pub fn arg(c: *Case, s: []const u8) void {
        c.begin();
        c.append(s);
        c.append("\x00");
    }
    fn middle(c: *Case, prefix: usize, s: []const u8, suffix: usize) void {
        c.begin();
        c.fill(prefix);
        c.append(s);
        c.fill(suffix);
        c.append("\x00");
    }
    pub fn valid(c: *const Case) bool {
        for (c.args[1..c.count]) |s| if (!std.unicode.utf8ValidateSlice(std.mem.span(s))) return false;
        return true;
    }
};

const invalid = [_][]const u8{
    "\x80",         "\xbf",          "\xc0\x80",         "\xc1\xbf",         "\xe0\x9f\xbf", "\xf0\x8f\xbf\xbf",
    "\xed\xa0\x80", "\xed\xbf\xbf",  "\xf4\x90\x80\x80", "\xf5\x80\x80\x80", "\xff",         "\xc2",
    "\xe1",         "\xe1\x80",      "\xf1",             "\xf1\x80",         "\xf1\x80\x80", "\xc2x",
    "\xe1\x80x",    "\xf1\x80\x80x",
};
const valid_parts = [_][]const u8{ "hello", "\x01\x7f", "\xc2\x80\xdf\xbf", "\xe0\xa0\x80\xed\x9f\xbf\xee\x80\x80\xef\xbf\xbf", "\xf0\x90\x80\x80\xf4\x8f\xbf\xbf" };

pub fn make(c: *Case, i: usize, seed: u32) void {
    c.* = .{};
    c.args[0] = "\xff"; // deliberately invalid and outside the validation domain
    var rng = Rng{ .state = (@as(u64, seed) << 16) | i };
    switch (i) {
        0...9 => c.middle(i * 32768 / 9, "", 0),
        10 => {},
        11...14 => {
            c.begin();
            for (0..1024) |j| c.append(valid_parts[if (i == 14) j % valid_parts.len else i - 9]);
            c.append("\x00");
        },
        15...34 => c.arg(invalid[i - 15]),
        35...38 => {
            c.arg("\xff");
            c.fault = @fromBackingInt(@intCast(i - 34));
        },
        39, 40 => {
            for (0..64) |j| {
                c.begin();
                for (0..rng.uniform(1, 32)) |_| c.append(valid_parts[rng.uniform(0, 4)]);
                if (i == 40 and j == 51) c.append(invalid[rng.uniform(0, invalid.len - 1)]);
                c.append("\x00");
            }
        },
        41 => c.middle(16384, "\x80", 16383),
        42 => {
            c.arg("\xc2");
            c.arg("\x80");
        },
        43 => {
            for (0..256) |_| c.arg("");
        },
        44...53 => {
            const n = 1 + (i - 44) * 255 / 9;
            for (0..n) |j| c.arg(valid_parts[j % valid_parts.len]);
        },
        54...63 => {
            const prefix = (i - 54) * 32767 / 9;
            for (0..255) |_| c.arg("a");
            c.middle(prefix, "\xff", 32767 - prefix);
        },
        else => unreachable,
    }
}
