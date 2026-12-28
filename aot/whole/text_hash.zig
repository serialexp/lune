//! Shared by immutable image literals and generated string producers.
pub fn hash(bytes: []const u8) u64 {
    return @import("std").hash.Wyhash.hash(0x2545_f491_4f6c_dd1d, bytes);
}
