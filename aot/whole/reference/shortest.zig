const digits = @import("digits.zig");
pub export fn shortest(bits: u64, out: [*]u8) linksection(".entry") u32 {
    return digits.convert(true, bits, 0, out);
}
