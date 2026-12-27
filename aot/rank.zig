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

    // For odd p the mask repeats every p words. Combine coprime periods
    // while their product still fits in L1. Generate at compile invocation,
    // not tool build; restore the basis primes only after all clears.
    fn wheel(self: *Workspace, comptime factors: []const usize, comptime first: bool) void {
        const period = comptime blk: {
            var words: usize = 1;
            for (factors) |p| words *= p;
            break :blk words;
        };
        var mask: [period]u32 = @splat(0xffffffff);
        inline for (factors) |p| {
            var n: usize = p;
            while (n < 64 * period) : (n += 2 * p) mask[n / 64] &= ~bit(n);
        }
        var start: usize = 0;
        while (start < blocks) : (start += period) {
            const len = @min(period, blocks - start);
            const dst = self.bits[start..][0..len];
            if (first) {
                @memcpy(dst, mask[0..len]);
            } else {
                for (dst, mask[0..len]) |*word, keep| word.* &= keep;
            }
        }
    }

    fn mark(self: *Workspace) !void {
        const groups = .{ &[_]usize{ 3, 5, 7 }, &[_]usize{ 11, 13 }, &[_]usize{ 17, 19 }, &[_]usize{ 23, 29 } };
        inline for (groups, 0..) |group, i| self.wheel(group, i == 0);
        var primes: usize = 0;
        inline for (groups) |group| {
            inline for (group) |q| self.bits[0] |= bit(q);
            primes += group.len;
        }
        var p: usize = 31;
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

test "wheel phases preserve basis primes and reject every small-factor composite" {
    const work = try std.testing.allocator.create(Workspace);
    defer std.testing.allocator.destroy(work);
    try work.mark();
    for ([_]usize{ 3, 5, 7, 11, 13, 17, 19, 23, 29, 31 }) |p| {
        try std.testing.expect(work.bits[0] & Workspace.bit(p) != 0);
        var n = p * p;
        while (n < 64 * blocks) : (n += p * 2) {
            try std.testing.expect(work.bits[n / 64] & Workspace.bit(n) == 0);
        }
    }
}
