const digits = @import("digits.zig");
pub export fn significant(bits: u64, p: u8, out: [*]u8) linksection(".entry") u32 {
    return digits.convert(false, bits, p, out);
}
