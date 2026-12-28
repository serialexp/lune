//! Pinned deterministic PRNG core (`Rng`) and GC-managed `RngObject` (doc 93 §7).
//!
//! Pure and wasm-clean: zero OS calls, zero `std.Random` version drift (Rule Z-1).
//! Used by both `math.rng([seed])` instances (`RngObject`) and `Vm.rng`
//! (`math.random` / `math.randomseed`), so all randomness in mahina shares one
//! bit-exact specification across platforms and execution tiers.
//!
//! Algorithm:
//!   - Engine: Xoshiro256++ (Blackman & Vigna), state `s: [4]u64` (never all zero).
//!   - Integer seeding: 4 steps of SplitMix64 (matches Zig 0.17.0 Xoshiro256.init).
//!   - Byte/string seeding: SHA-256 (FIPS 180-4) decoded as 4 little-endian `u64`s.
//!   - Float in `[0, 1)`: `(nextU64() >> 11) * 2^-53` (exact 53-bit dyadic double).
//!   - Integer in `[lo, hi]`: Mersenne-mask rejection sampling (`projectU64`) over
//!     the unsigned span, supporting the full `[minInt(i64), maxInt(i64)]` range.

const std = @import("std");
const object = @import("object.zig");

const GcHeader = object.GcHeader;

/// Self-contained Xoshiro256++ PRNG state (32 bytes, never all-zero).
pub const Rng = struct {
    s: [4]u64,

    /// One step of SplitMix64 (Steele et al.).
    fn splitMix64(state: *u64) u64 {
        state.* +%= 0x9e3779b97f4a7c15;
        var z = state.*;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// Seed from a 64-bit integer via 4 steps of SplitMix64.
    pub fn seedInt(seed: u64) Rng {
        var st = seed;
        var s: [4]u64 = .{
            splitMix64(&st),
            splitMix64(&st),
            splitMix64(&st),
            splitMix64(&st),
        };
        if ((s[0] | s[1] | s[2] | s[3]) == 0) s[0] = 1;
        return .{ .s = s };
    }

    /// Seed from an arbitrary byte slice via SHA-256 → 4 little-endian `u64`s.
    pub fn seedBytes(bytes: []const u8) Rng {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        var s: [4]u64 = .{
            std.mem.readInt(u64, digest[0..8], .little),
            std.mem.readInt(u64, digest[8..16], .little),
            std.mem.readInt(u64, digest[16..24], .little),
            std.mem.readInt(u64, digest[24..32], .little),
        };
        if ((s[0] | s[1] | s[2] | s[3]) == 0) s[0] = 1;
        return .{ .s = s };
    }

    /// Construct from a serialized 4-word state; rejects the illegal all-zero
    /// fixed point.
    pub fn fromState(s: [4]u64) ?Rng {
        if ((s[0] | s[1] | s[2] | s[3]) == 0) return null;
        return .{ .s = s };
    }

    /// Advance the generator and return one uniform 64-bit word.
    pub fn nextU64(self: *Rng) u64 {
        const r = std.math.rotl(u64, self.s[0] +% self.s[3], 23) +% self.s[0];
        const t = self.s[1] << 17;

        self.s[2] ^= self.s[0];
        self.s[3] ^= self.s[1];
        self.s[1] ^= self.s[2];
        self.s[0] ^= self.s[3];

        self.s[2] ^= t;
        self.s[3] = std.math.rotl(u64, self.s[3], 45);
        return r;
    }

    /// Uniform IEEE-754 double in `[0, 1)` with 53 random bits (exact dyadic
    /// rational; consumes exactly one `nextU64()` draw).
    pub fn nextFloat(self: *Rng) f64 {
        const mantissa: u64 = self.nextU64() >> 11;
        return @as(f64, @floatFromInt(mantissa)) * (1.0 / 9007199254740992.0);
    }

    /// Uniform `u64` in `[0, span]` inclusive via Mersenne-mask rejection
    /// sampling (mirrors PUC Lua's `project`). `span == maxInt(u64)` accepts on
    /// the first draw; `span == 0` returns 0 after consuming one word.
    pub fn projectU64(self: *Rng, span: u64) u64 {
        var lim = span;
        var sh: u6 = 1;
        while (lim & (lim +% 1) != 0) : (sh = sh *% 2) lim |= lim >> sh;
        var r = self.nextU64() & lim;
        while (r > span) r = self.nextU64() & lim;
        return r;
    }

    /// Unbiased integer in `[lo, hi]` inclusive (caller ensures `lo <= hi`).
    /// Safe across the entire `[minInt(i64), maxInt(i64)]` range.
    pub fn nextIntRange(self: *Rng, lo: i64, hi: i64) i64 {
        std.debug.assert(lo <= hi);
        const span: u64 = @as(u64, @bitCast(hi)) -% @as(u64, @bitCast(lo));
        return @bitCast(@as(u64, @bitCast(lo)) +% self.projectU64(span));
    }

    /// Bernoulli trial with probability `p` (caller rejects `NaN`).
    pub fn nextBool(self: *Rng, p: f64) bool {
        std.debug.assert(!std.math.isNan(p));
        if (p <= 0.0) return false;
        if (p >= 1.0) return true;
        return self.nextFloat() < p;
    }
};

/// GC-managed PRNG heap object (`ObjectType.rng`). Leaf object: zero GC child
/// pointers, no destructor work.
pub const RngObject = struct {
    header: GcHeader,
    state: Rng,

    /// Raw allocation only — GC-linking is `gc.Heap.newRng`'s job.
    pub fn create(gpa: std.mem.Allocator, state: Rng) std.mem.Allocator.Error!*RngObject {
        const self = try gpa.create(RngObject);
        self.* = .{ .header = GcHeader.init(.rng), .state = state };
        return self;
    }

    pub fn destroy(self: *RngObject, gpa: std.mem.Allocator) void {
        gpa.destroy(self);
    }

    pub fn fromHeader(h: *GcHeader) *RngObject {
        std.debug.assert(h.type == .rng);
        return @alignCast(@fieldParentPtr("header", h));
    }
};

// ---------------------------------------------------------------------------
// Tests — pin exact bit-level vectors and boundary behaviour (Rule Z-3).
// ---------------------------------------------------------------------------

const testing = std.testing;

test "Rng.seedInt(0): pinned Xoshiro256++ golden sequence matches Zig 0.17.0" {
    var r = Rng.seedInt(0);
    var ref = std.Random.Xoshiro256.init(0);
    // Pinned literal words (verified against std.Random.Xoshiro256's own
    // sequence test) so future Zig upgrades can never silently drift the stream.
    const golden = [_]u64{
        0x53175d61490b23df,
        0x61da6f3dc380d507,
        0x5c0fdf91ec9a7bfc,
        0x02eebf8c3bbe5e1a,
        0x7eca04ebaf4a5eea,
        0x0543c37757f08d9a,
    };
    for (golden) |expected| {
        const got = r.nextU64();
        try testing.expectEqual(ref.next(), got);
        try testing.expectEqual(expected, got);
    }
}

test "Rng.seedBytes: SHA-256 seeding produces pinned golden sequence" {
    // SHA-256("abc") = ba7816bf 8f01cfea 414140de 5dae2223 b00361a3 96177a9c b410ff61 f20015ad
    // Little-endian u64 words of that exact FIPS 180-4 digest:
    var r = Rng.seedBytes("abc");
    try testing.expectEqual([4]u64{
        0xeacf018fbf1678ba,
        0x2322ae5dde404141,
        0x9c7a1796a36103b0,
        0xad1500f261ff10b4,
    }, r.s);
    const w0 = r.nextU64();
    const w1 = r.nextU64();
    // Re-seeding with the same bytes reproduces the exact stream.
    var r2 = Rng.seedBytes("abc");
    try testing.expectEqual(w0, r2.nextU64());
    try testing.expectEqual(w1, r2.nextU64());
    // Different strings yield distinct states.
    const r_empty = Rng.seedBytes("");
    try testing.expect(!std.mem.eql(u64, &r_empty.s, &Rng.seedBytes("abc").s));
}

test "Rng.fromState rejects all-zero fixed point and accepts any non-zero state" {
    try testing.expect(Rng.fromState(.{ 0, 0, 0, 0 }) == null);
    const ok = Rng.fromState(.{ 0, 0, 0, 1 }) orelse return error.TestUnexpectedResult;
    try testing.expectEqual([4]u64{ 0, 0, 0, 1 }, ok.s);
}

test "Rng.nextFloat produces values strictly in [0, 1) with exact dyadic spacing" {
    var r = Rng.seedInt(42);
    for (0..2000) |_| {
        const f = r.nextFloat();
        try testing.expect(f >= 0.0 and f < 1.0);
        // Multiply by 2^53 must be an exact integer.
        const scaled = f * 9007199254740992.0;
        try testing.expectEqual(@trunc(scaled), scaled);
    }
}

test "Rng.nextIntRange handles singletons, negative spans, and full i64 range" {
    var r = Rng.seedInt(99);
    try testing.expectEqual(@as(i64, 7), r.nextIntRange(7, 7));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), r.nextIntRange(std.math.minInt(i64), std.math.minInt(i64)));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), r.nextIntRange(std.math.maxInt(i64), std.math.maxInt(i64)));

    var saw_neg = false;
    var saw_pos = false;
    for (0..200) |_| {
        const x = r.nextIntRange(std.math.minInt(i64), std.math.maxInt(i64));
        if (x < 0) saw_neg = true;
        if (x > 0) saw_pos = true;
    }
    try testing.expect(saw_neg and saw_pos);

    var saw_lo = false;
    var saw_hi = false;
    for (0..200) |_| {
        const x = r.nextIntRange(-3, 2);
        try testing.expect(x >= -3 and x <= 2);
        if (x == -3) saw_lo = true;
        if (x == 2) saw_hi = true;
    }
    try testing.expect(saw_lo and saw_hi);
}

test "Rng.nextBool boundary probabilities" {
    var r = Rng.seedInt(7);
    const saved = r.s;
    try testing.expect(!r.nextBool(0.0));
    try testing.expect(!r.nextBool(-0.5));
    try testing.expect(!r.nextBool(-std.math.inf(f64)));
    try testing.expect(r.nextBool(1.0));
    try testing.expect(r.nextBool(1.5));
    try testing.expect(r.nextBool(std.math.inf(f64)));
    // Clamped boundaries do not advance the state.
    try testing.expectEqual(saved, r.s);
}

test "RngObject create/fromHeader/destroy leak-free" {
    const obj = try RngObject.create(testing.allocator, Rng.seedInt(1234));
    defer obj.destroy(testing.allocator);
    try testing.expectEqual(object.ObjectType.rng, obj.header.type);
    try testing.expectEqual(obj, RngObject.fromHeader(&obj.header));
}
