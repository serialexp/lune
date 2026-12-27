//! Survivor-count reduction over a private Boolean array. The reduction
//! consumes semantic effects, not a source name, input sample or AST.
const std = @import("std");
pub const limit = 4_000_000;
pub const Effects = struct {
    first: i64,
    initial: bool,
    marked: bool,
    multiple: i64,
    stride: i64,
    cleared: bool,
    seed: i64,
    increment: i64,
};

// Both passes cover [first,n] ascending. For each retained i, clear
// multiple*i, (multiple+stride)*i,... and add increment. Every composite
// has an earlier prime divisor, while no prime can have been cleared.
pub fn certify(e: Effects) !void {
    if (e.first != 2 or e.initial != e.marked or e.cleared == e.marked or
        e.multiple != 2 or e.stride != 1 or e.seed != 0 or e.increment != 1)
        return error.UnsupportedReduction;
}

const blocks = 62504; // include the final row's padding in its minimum
pub const rows = blocks / 8 - 8;
pub const Directory = extern struct {
    counts: [rows]u64,
    small: [64]u64,
};

// Keep one bit per odd. Snapshot survivor counts at each tier; a later
// count equal to an earlier one proves identical masks by monotonicity.
const Workspace = struct {
    bits: [blocks]u32,
    checkpoints: [blocks][3]u8,

    fn mark(self: *Workspace) !void {
        @memset(&self.bits, 0xffffffff);
        var primes: usize = 0;
        var p: usize = 3;
        while (p * p < 64 * blocks) : (p += 2) {
            if (self.bits[p / 64] & bit(p) == 0) continue;
            var n = p * p;
            while (n < 64 * blocks) : (n += 2 * p) self.bits[n / 64] &= ~bit(n);
            primes += 1;
            if (primes <= 192 and primes % 64 == 0) {
                for (&self.checkpoints, self.bits) |*row, bits| row[primes / 64 - 1] = @popCount(bits);
            }
        }
        if (primes != 302) return error.InvalidBasis;
    }

    fn bit(n: usize) u32 {
        return @as(u32, 1) << @truncate(n / 2);
    }

    fn pack(self: *const Workspace, out: *Directory) !void {
        // Odd slot 1 stands for 2, which is present in every legal query.
        var count: u32 = 0;
        for (&out.small, self.bits[0..64]) |*slot, bits| {
            slot.* = (@as(u64, count) << 32) | bits;
            count += @popCount(bits);
        }
        for (&out.counts, 0..) |*slot, row| {
            var residual: [8]u32 = undefined;
            var tags: [8]u32 = undefined;
            var low: u32 = 0xffffffff;
            for (0..8) |k| {
                const b = 64 + 8 * row + k;
                if (count < 4 * b) return error.UnrepresentablePrefix;
                residual[k] = count - @as(u32, @intCast(4 * b));
                low = @min(low, residual[k]);
                const size = @popCount(self.bits[b]);
                const t = self.checkpoints[b];
                tags[k] = if (t[0] == size) 0 else if (t[1] == size) 1 else if (t[2] == size) 2 else 3;
                count += size;
            }
            if (low > 65535) return error.UnrepresentablePrefix;
            var word: u64 = low;
            for (residual, tags, 0..) |r, tag, k| {
                const delta = r - low;
                if (delta > 27) return error.UnrepresentablePrefix;
                const code = delta + 12 * (if (delta < 12) tag else 3);
                word |= @as(u64, code) << @intCast(16 + k * 6);
            }
            slot.* = word;
        }
    }
};

pub fn prepare(gpa: std.mem.Allocator, effects: Effects, directory: *Directory) !void {
    try certify(effects);
    const work = try gpa.create(Workspace);
    defer gpa.destroy(work);
    try work.mark();
    try work.pack(directory);
}
