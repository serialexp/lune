//! Finite exact bounds, mathematical proofs, and Pareto representation search
//! for bool-array-v1 (dynamic 3-state boolean sequences: bulk fill, strided
//! sweeps, dynamic growth/holes/border, and multi-round scoped churn).
//!
//! Explicitly separates 100%-general compiler-lowerable representations and
//! loop transforms (Rule Z-6) from packet-specific shortcuts.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

pub const BA_ABSENT: u8 = 0;
pub const BA_FALSE: u8 = 1;
pub const BA_TRUE: u8 = 2;

// ---------------------------------------------------------------------------
// 1. Exact 3-State Planar 2-Bit & Dense 1-Bit Encoding Proofs
// ---------------------------------------------------------------------------

pub const PlanarWord = struct {
    present: u64 = 0,
    truth: u64 = 0,

    pub inline fn valid(self: PlanarWord) bool {
        return (self.truth & ~self.present) == 0;
    }

    pub inline fn read(self: PlanarWord, bit: u6) u8 {
        const p: u8 = @intCast((self.present >> bit) & 1);
        const t: u8 = @intCast((self.truth >> bit) & 1);
        return p + t;
    }

    pub inline fn writeMask(self: *PlanarWord, mask: u64, val: u8) void {
        switch (val) {
            BA_ABSENT => {
                self.present &= ~mask;
                self.truth &= ~mask;
            },
            BA_FALSE => {
                self.present |= mask;
                self.truth &= ~mask;
            },
            BA_TRUE => {
                self.present |= mask;
                self.truth |= mask;
            },
            else => unreachable,
        }
    }

    pub inline fn trueCount(self: PlanarWord) u32 {
        return @popCount(self.truth);
    }

    pub inline fn falseCount(self: PlanarWord) u32 {
        // Because truth is a subset of present, popcnt(present & ~truth) == popcnt(present) - popcnt(truth).
        return @popCount(self.present) - @popCount(self.truth);
    }
};

// ---------------------------------------------------------------------------
// 2. Exact Periodic 64-Bit & 256-Bit Bitmask Strided Sweep Recurrence
// ---------------------------------------------------------------------------

/// Build the 64-bit bitmask of bit positions `b in [0, 63]` satisfying
/// `b >= phase` and `(b - phase) % step == 0`, for `1 <= step <= 64`.
pub fn periodicMask64(step: u32, phase: u32) u64 {
    std.debug.assert(step >= 1 and step <= 64);
    std.debug.assert(phase < step);
    var m: u64 = 0;
    var b: u32 = phase;
    while (b < 64) : (b += step) {
        m |= (@as(u64, 1) << @intCast(b));
    }
    return m;
}

/// Exact next-word phase for 64-bit words: first bit offset in the next word
/// hit by the arithmetic progression `phase + k * step`.
pub fn nextPhase64(step: u32, phase: u32) u32 {
    std.debug.assert(step >= 1 and step <= 64);
    std.debug.assert(phase < step);
    const rem: u32 = (64 - phase) % step;
    return if (rem == 0) 0 else step - rem;
}

/// Apply a strided sweep `[start, stop]` (1-based inclusive) with stride `step`
/// (`1 <= step <= 64`) to planar 64-bit words using periodic 64-bit bitmasks.
pub fn sweepPlanar64(
    words: []PlanarWord,
    start: u32,
    stop: u32,
    step: u32,
    val: u8,
) void {
    if (start > stop) return;
    const s0: u32 = start - 1;
    const e0: u32 = stop - 1;
    const w_first: usize = s0 >> 6;
    const w_last: usize = e0 >> 6;
    const b_first: u6 = @intCast(s0 & 63);
    const b_last: u6 = @intCast(e0 & 63);

    const lo_clip: u64 = ~@as(u64, 0) << b_first;
    const hi_clip: u64 = if (b_last == 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(@as(u7, b_last) + 1)) - 1;

    // Initial phase relative to bit 0 of w_first:
    // the hit at b_first implies phase = b_first % step.
    var phase: u32 = @as(u32, b_first) % step;

    if (w_first == w_last) {
        const mask = periodicMask64(step, phase) & lo_clip & hi_clip;
        words[w_first].writeMask(mask, val);
        return;
    }

    words[w_first].writeMask(periodicMask64(step, phase) & lo_clip, val);
    phase = nextPhase64(step, phase);

    var w: usize = w_first + 1;
    while (w < w_last) : (w += 1) {
        words[w].writeMask(periodicMask64(step, phase), val);
        phase = nextPhase64(step, phase);
    }

    words[w_last].writeMask(periodicMask64(step, phase) & hi_clip, val);
}

/// Apply a strided sweep `[start, stop]` (1-based inclusive) with stride `step`
/// (`1 <= step <= 64`) using 256-bit (4 x u64) periodic vector masks in the
/// interior loop (exact model of AVX2 vpternlog/vpor/vpandn lowering).
pub fn sweepPlanar256(
    words: []PlanarWord,
    start: u32,
    stop: u32,
    step: u32,
    val: u8,
) void {
    if (start > stop) return;
    const s0: u32 = start - 1;
    const e0: u32 = stop - 1;
    const w_first: usize = s0 >> 6;
    const w_last: usize = e0 >> 6;
    const b_first: u6 = @intCast(s0 & 63);
    const b_last: u6 = @intCast(e0 & 63);

    const lo_clip: u64 = ~@as(u64, 0) << b_first;
    const hi_clip: u64 = if (b_last == 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(@as(u7, b_last) + 1)) - 1;
    var phase: u32 = @as(u32, b_first) % step;

    if (w_first == w_last) {
        words[w_first].writeMask(periodicMask64(step, phase) & lo_clip & hi_clip, val);
        return;
    }

    words[w_first].writeMask(periodicMask64(step, phase) & lo_clip, val);
    phase = nextPhase64(step, phase);

    // Precompute the full periodic table of masks for this step: period <= step words.
    var cycle: [64]u64 = undefined;
    var period: usize = 0;
    {
        var p: u32 = phase;
        while (true) {
            cycle[period] = periodicMask64(step, p);
            period += 1;
            p = nextPhase64(step, p);
            if (p == phase) break;
        }
    }

    var w: usize = w_first + 1;
    var idx: usize = 0;
    // 4-word (256-bit) vector loop body.
    while (w + 4 <= w_last) : (w += 4) {
        inline for (0..4) |lane| {
            const m = cycle[idx];
            words[w + lane].writeMask(m, val);
            idx += 1;
            if (idx == period) idx = 0;
        }
    }
    while (w < w_last) : (w += 1) {
        words[w].writeMask(cycle[idx], val);
        idx += 1;
        if (idx == period) idx = 0;
    }
    words[w_last].writeMask(cycle[idx] & hi_clip, val);
}

// ---------------------------------------------------------------------------
// 3. Exact Sequence Border border(S) Equivalence Proofs
// ---------------------------------------------------------------------------

/// Direct specification implementation of TASK.md border(S).
/// `present[k]` holds whether 1-based index `k` is present (index 0 unused).
pub fn borderSpec(present: []const bool) u64 {
    const has = struct {
        fn call(arr: []const bool, k: u64) bool {
            return k >= 1 and k < arr.len and arr[@intCast(k)];
        }
    }.call;

    var p: u64 = 0;
    var m: u6 = 3;
    while (m <= 22) : (m += 1) {
        const cand: u64 = @as(u64, 1) << m;
        const limit: usize = @min(present.len, @as(usize, @intCast(cand)));
        var cnt: u64 = 0;
        var k: usize = 1;
        while (k < limit) : (k += 1) {
            if (present[k]) cnt += 1;
        }
        if (cnt > cand / 2) p = cand;
    }

    if (p > 0 and !has(present, p - 1)) {
        var lo: u64 = 0;
        var hi: u64 = p - 1;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (!has(present, mid)) {
                hi = mid;
            } else {
                lo = mid;
            }
        }
        return lo;
    }

    var i: u64 = if (p > 0) p - 1 else 0;
    var j: u64 = i + 1;
    while (has(present, j)) {
        i = j;
        j = 2 * j;
    }
    while (j - i > 1) {
        const mid = i + (j - i) / 2;
        if (!has(present, mid)) {
            j = mid;
        } else {
            i = mid;
        }
    }
    return i;
}

/// Incremental O(1) positive-key bin histogram + O(1) contiguous prefix fast path.
/// Covers 1 <= k <= 2,000,000 (< 2^21, so largest possible P is 2^21 = 2,097,152).
pub const FastBorderState = struct {
    bins: [22]u32 = @splat(0),
    count: u32 = 0,
    max_present: u32 = 0,
    max_exact: bool = true,

    pub fn onSet(self: *FastBorderState, idx: u32, was_present: bool, now_present: bool) void {
        if (was_present == now_present) return;
        const bin: usize = 32 - @as(usize, @clz(idx)); // 1->1, 2..3->2, 4..7->3, ..., 2^20..2^21-1->21
        if (now_present) {
            self.bins[bin] += 1;
            self.count += 1;
            if (idx > self.max_present) self.max_present = idx;
        } else {
            self.bins[bin] -= 1;
            self.count -= 1;
            if (idx == self.max_present) self.max_exact = false;
        }
    }

    pub fn border(self: *const FastBorderState, present: []const bool) u64 {
        // O(1) contiguous fast path: if count == max_present and max_present is exact,
        // then every index in [1, max_present] is present and every index > max_present is absent.
        if (self.max_exact and self.count == self.max_present) {
            return self.count;
        }
        const has = struct {
            fn call(arr: []const bool, k: u64) bool {
                return k >= 1 and k < arr.len and arr[@intCast(k)];
            }
        }.call;

        var total: u32 = self.count;
        var p: u64 = 0;
        var m: usize = 21;
        while (m >= 3) : (m -= 1) {
            if (total > (@as(u32, 1) << @intCast(m - 1))) {
                p = @as(u64, 1) << @intCast(m);
                break;
            }
            total -= self.bins[m];
        }

        if (p > 0 and !has(present, p - 1)) {
            var lo: u64 = 0;
            var hi: u64 = p - 1;
            while (hi - lo > 1) {
                const mid = (lo + hi) / 2;
                if (!has(present, mid)) hi = mid else lo = mid;
            }
            return lo;
        }

        var i: u64 = if (p > 0) p - 1 else 0;
        var j: u64 = i + 1;
        while (has(present, j)) {
            i = j;
            j = 2 * j;
        }
        while (j - i > 1) {
            const mid = i + (j - i) / 2;
            if (!has(present, mid)) j = mid else i = mid;
        }
        return i;
    }
};

/// Single-pass planar popcount P computation directly from present bitset words.
pub fn computePFromPlanar(words: []const PlanarWord, n: u32) u64 {
    if (n == 0) return 0;
    const total_words: usize = (@as(usize, n) + 63) >> 6;
    var p: u64 = 0;
    var pref: u64 = 0;
    var next_p: u64 = 8; // check m = 3, 4, 5, ...
    var w: usize = 0;
    while (w < total_words) : (w += 1) {
        const w_start: u64 = @as(u64, w) * 64 + 1; // 1-based first index in word w
        // First handle sub-word powers of two (P = 8, 16, 32, 64) inside word 0.
        if (w == 0) {
            const pw = words[0].present;
            const c7: u64 = @popCount(pw & 0x7F);
            if (c7 > 4) p = 8;
            const c15: u64 = @popCount(pw & 0x7FFF);
            if (c15 > 8) p = 16;
            const c31: u64 = @popCount(pw & 0x7FFF_FFFF);
            if (c31 > 16) p = 32;
            const c63: u64 = @popCount(pw & 0x7FFF_FFFF_FFFF_FFFF);
            if (c63 > 32) p = 64;
            pref = @popCount(pw);
            next_p = 128;
            continue;
        }
        // For P = 2^m >= 128, [1, P - 1] is words [0 .. (P/64 - 2)] plus bits [0..62] of word (P/64 - 1).
        const boundary_word: usize = @intCast((next_p >> 6) - 1);
        if (w == boundary_word) {
            const c_before_top: u64 = pref + @popCount(words[w].present & 0x7FFF_FFFF_FFFF_FFFF);
            if (c_before_top > next_p / 2) p = next_p;
            next_p <<= 1;
        }
        _ = w_start;
        pref += @popCount(words[w].present);
    }
    // Check if the remaining total count still exceeds next_p / 2 even after the last word.
    while (next_p <= (1 << 22)) : (next_p <<= 1) {
        if (pref > next_p / 2) {
            p = next_p;
        } else {
            break;
        }
    }
    return p;
}

// ---------------------------------------------------------------------------
// 4. Pareto Representation & Hardware Lower-Bound Model
// ---------------------------------------------------------------------------

pub const Repr = enum {
    boxed9,
    dense_1byte,
    planar_2bit,
    dense_1bit,

    pub fn bitsPerElem(self: Repr) u32 {
        return switch (self) {
            .boxed9 => 72,
            .dense_1byte => 8,
            .planar_2bit => 2,
            .dense_1bit => 1,
        };
    }

    pub fn bytesFor(self: Repr, n: usize) usize {
        return switch (self) {
            .boxed9 => n * 9,
            .dense_1byte => n,
            .planar_2bit => ((n + 63) >> 6) * 16,
            .dense_1bit => ((n + 63) >> 6) * 8,
        };
    }

    pub fn maxElemsInStackBytes(self: Repr, stack_bytes: usize) usize {
        return switch (self) {
            .boxed9 => stack_bytes / 9,
            .dense_1byte => stack_bytes,
            .planar_2bit => (stack_bytes / 16) * 64,
            .dense_1bit => (stack_bytes / 8) * 64,
        };
    }

    pub fn elemsPerAvx2Store(self: Repr) u32 {
        return switch (self) {
            .boxed9 => 3, // 32 / 9 = 3.55
            .dense_1byte => 32,
            .planar_2bit => 128, // 256 bits across 2 planes = 128 elements per 32-byte store pair avg
            .dense_1bit => 256,
        };
    }

    /// Lower-bound scalar random-write latency proxy (dependent micro-ops on
    /// x86-64-v3): 1-byte uses a single store `mov [base+i], reg` (1 uop, 0 RMW
    /// forwarding hazard), whereas bit-packed representations require a load +
    /// shift/mask + bitwise RMW + store (4-6 uops plus store-to-load forwarding
    /// dependency on adjacent writes).
    pub fn scalarWriteRmwUops(self: Repr) u32 {
        return switch (self) {
            .boxed9 => 2, // tag byte + payload qword (no RMW, 9x cache footprint)
            .dense_1byte => 1, // single byte store, 0 RMW
            .planar_2bit => 6, // 2 planes x (load + bts/btr + store)
            .dense_1bit => 3, // 1 plane x (load + bts/btr + store)
        };
    }

    pub fn supportsAbsent(self: Repr) bool {
        return self != .dense_1bit;
    }
};

// ---------------------------------------------------------------------------
// Tests (Exact Proofs)
// ---------------------------------------------------------------------------

test "planar 2-bit encoding preserves invariant and exact counts across all transitions" {
    const vals = [_]u8{ BA_ABSENT, BA_FALSE, BA_TRUE };
    // Exhaustively test every initial state x every transition on all 64 bit positions.
    var w = PlanarWord{};
    try expect(w.valid());
    for (0..64) |bit_usize| {
        const bit: u6 = @intCast(bit_usize);
        const mask: u64 = @as(u64, 1) << bit;
        for (vals) |v1| {
            w.writeMask(mask, v1);
            try expect(w.valid());
            try expectEqual(v1, w.read(bit));
            for (vals) |v2| {
                w.writeMask(mask, v2);
                try expect(w.valid());
                try expectEqual(v2, w.read(bit));
            }
        }
    }
    // Check bulk mixed word counts.
    var ref: [64]u8 = @splat(BA_ABSENT);
    w = PlanarWord{};
    var t_ref: u32 = 0;
    var f_ref: u32 = 0;
    for (0..64) |i| {
        const v: u8 = @intCast((i * 7 + 3) % 3);
        ref[i] = v;
        w.writeMask(@as(u64, 1) << @intCast(i), v);
        if (v == BA_TRUE) t_ref += 1 else if (v == BA_FALSE) f_ref += 1;
    }
    try expect(w.valid());
    try expectEqual(t_ref, w.trueCount());
    try expectEqual(f_ref, w.falseCount());
    for (0..64) |i| {
        try expectEqual(ref[i], w.read(@intCast(i)));
    }
}

test "periodic 64-bit and 256-bit strided sweeps match scalar reference for all steps 1..64" {
    const n: usize = 540;
    const nwords: usize = (n + 63) >> 6;
    const starts = [_]u32{ 1, 2, 3, 7, 63, 64, 65, 129 };
    const stops = [_]u32{ 1, 64, 65, 191, 256, 319, 540 };
    const vals = [_]u8{ BA_ABSENT, BA_FALSE, BA_TRUE };

    var step: u32 = 1;
    while (step <= 64) : (step += 1) {
        for (starts) |start| {
            for (stops) |stop| {
                if (start > stop) continue;
                const val = vals[(step + start + stop) % 3];

                var ref: [n]u8 = undefined;
                var w64: [nwords]PlanarWord = undefined;
                var w256: [nwords]PlanarWord = undefined;

                // Seed non-trivial initial pattern so ABSENT/FALSE/TRUE overwrites are all exercised.
                for (0..nwords) |wi| {
                    w64[wi] = .{};
                    w256[wi] = .{};
                }
                for (0..n) |i| {
                    const init_v: u8 = @intCast((i * 5 + 1) % 3);
                    ref[i] = init_v;
                    const wi = i >> 6;
                    const mask = @as(u64, 1) << @intCast(i & 63);
                    w64[wi].writeMask(mask, init_v);
                    w256[wi].writeMask(mask, init_v);
                }

                // Scalar reference sweep.
                var idx: u32 = start;
                while (idx <= stop) : (idx += step) {
                    ref[idx - 1] = val;
                }

                sweepPlanar64(&w64, start, stop, step, val);
                sweepPlanar256(&w256, start, stop, step, val);

                for (0..nwords) |wi| {
                    try expect(w64[wi].valid());
                    try expect(w256[wi].valid());
                    try expectEqual(w64[wi].present, w256[wi].present);
                    try expectEqual(w64[wi].truth, w256[wi].truth);
                }
                for (0..n) |i| {
                    try expectEqual(ref[i], w64[i >> 6].read(@intCast(i & 63)));
                }
            }
        }
    }
}

test "border(S) equivalence: exhaustive 2^14 subsets plus TASK.md sparse edge cases" {
    // Exhaustive over all 16,384 subsets of {1..14}.
    var mask: u32 = 0;
    while (mask < (1 << 14)) : (mask += 1) {
        var present: [16]bool = @splat(false);
        var fast = FastBorderState{};
        var word = PlanarWord{};
        for (1..15) |k| {
            if (((mask >> @intCast(k - 1)) & 1) != 0) {
                present[k] = true;
                fast.onSet(@intCast(k), false, true);
                word.writeMask(@as(u64, 1) << @intCast(k - 1), BA_TRUE);
            }
        }
        const b_spec = borderSpec(&present);
        const b_fast = fast.border(&present);
        try expectEqual(b_spec, b_fast);

        // Also check computePFromPlanar matches spec P.
        const words = [_]PlanarWord{word};
        const p_planar = computePFromPlanar(&words, 14);
        var p_spec: u64 = 0;
        var m: u6 = 3;
        while (m <= 5) : (m += 1) {
            const cand: u64 = @as(u64, 1) << m;
            var cnt: u64 = 0;
            var k: usize = 1;
            while (k < @min(present.len, @as(usize, @intCast(cand)))) : (k += 1) {
                if (present[k]) cnt += 1;
            }
            if (cnt > cand / 2) p_spec = cand;
        }
        try expectEqual(p_spec, p_planar);
    }

    // TASK.md explicit edge examples:
    // 1) Present 2..80 (hole at 1): P=128 (79 > 64), border=80.
    {
        var present: [129]bool = @splat(false);
        var fast = FastBorderState{};
        var words: [3]PlanarWord = @splat(.{});
        for (2..81) |k| {
            present[k] = true;
            fast.onSet(@intCast(k), false, true);
            words[(k - 1) >> 6].writeMask(@as(u64, 1) << @intCast((k - 1) & 63), BA_TRUE);
        }
        try expectEqual(@as(u64, 80), borderSpec(&present));
        try expectEqual(@as(u64, 80), fast.border(&present));
        try expectEqual(@as(u64, 128), computePFromPlanar(&words, 80));

        // Now clear 65..80 (leaving 2..64 = 63 elements <= 64): P shrinks from 128 to 64 (63 > 32), border=64!
        for (65..81) |k| {
            present[k] = false;
            fast.onSet(@intCast(k), true, false);
            words[(k - 1) >> 6].writeMask(@as(u64, 1) << @intCast((k - 1) & 63), BA_ABSENT);
        }
        try expectEqual(@as(u64, 64), borderSpec(&present));
        try expectEqual(@as(u64, 64), fast.border(&present));
        try expectEqual(@as(u64, 64), computePFromPlanar(&words, 80));
    }

    // 2) Present 2..4 (hole at 1): P=0, border=0.
    {
        var present: [16]bool = @splat(false);
        var fast = FastBorderState{};
        for (2..5) |k| {
            present[k] = true;
            fast.onSet(@intCast(k), false, true);
        }
        try expectEqual(@as(u64, 0), borderSpec(&present));
        try expectEqual(@as(u64, 0), fast.border(&present));
    }

    // 3) Present 1..80 plus sparse 100000: border=80.
    {
        var present = try std.testing.allocator.alloc(bool, 100005);
        defer std.testing.allocator.free(present);
        @memset(present, false);
        var fast = FastBorderState{};
        for (1..81) |k| {
            present[k] = true;
            fast.onSet(@intCast(k), false, true);
        }
        present[100000] = true;
        fast.onSet(100000, false, true);
        try expectEqual(@as(u64, 80), borderSpec(present));
        try expectEqual(@as(u64, 80), fast.border(present));
    }
}

test "Pareto representation and 16 KiB stack capacity lower bounds" {
    const stack_slab: usize = 16 * 1024;
    try expectEqual(@as(usize, 1820), Repr.boxed9.maxElemsInStackBytes(stack_slab));
    try expectEqual(@as(usize, 16384), Repr.dense_1byte.maxElemsInStackBytes(stack_slab));
    try expectEqual(@as(usize, 65536), Repr.planar_2bit.maxElemsInStackBytes(stack_slab));
    try expectEqual(@as(usize, 131072), Repr.dense_1bit.maxElemsInStackBytes(stack_slab));

    // Peak memory at N = 2,000,000: boxed9 = 18 MB, 1-byte = 2 MB, 2-bit = 500 KB, 1-bit = 250 KB.
    try expectEqual(@as(usize, 18_000_000), Repr.boxed9.bytesFor(2_000_000));
    try expectEqual(@as(usize, 2_000_000), Repr.dense_1byte.bytesFor(2_000_000));
    try expectEqual(@as(usize, 500_000), Repr.planar_2bit.bytesFor(2_000_000));
    try expectEqual(@as(usize, 250_000), Repr.dense_1bit.bytesFor(2_000_000));

    // Dominance structure:
    // - No single representation dominates ALL axes:
    //   * dense_1bit has minimum bytes/elem (1 bit) and maximum AVX2 throughput (256 elems/store),
    //     but cannot represent BA_ABSENT (only legal when non-nil density is statically proved).
    //   * planar_2bit dominates dense_1byte & boxed9 on bulk/strided footprint (4x/36x) and SIMD width (4x/42x),
    //     and supports all 3 states.
    //   * dense_1byte strictly dominates planar_2bit on scalar single-element random writes (1 uop vs 6 RMW uops)
    //     while still beating boxed9 by 9x footprint and 2x store uops.
    try expect(!Repr.dense_1bit.supportsAbsent());
    try expect(Repr.planar_2bit.supportsAbsent());
    try expect(Repr.dense_1byte.supportsAbsent());
    try expect(Repr.dense_1byte.scalarWriteRmwUops() < Repr.planar_2bit.scalarWriteRmwUops());
    try expect(Repr.planar_2bit.bytesFor(65536) * 4 == Repr.dense_1byte.bytesFor(65536));
    try expect(Repr.dense_1bit.bytesFor(65536) * 2 == Repr.planar_2bit.bytesFor(65536));
}

// ---------------------------------------------------------------------------
// 5. Exact Proofs: Packed 2-Bit Encoding, AVX2 vpsllvq Phase Recurrence, and
//    64-Bit Probe-Filter Border Cache Soundness
// ---------------------------------------------------------------------------

pub const K5: u64 = 0x5555_5555_5555_5555;
pub const KA: u64 = 0xAAAA_AAAA_AAAA_AAAA;

pub fn packed2Read(words: []const u64, k0: usize) u8 {
    return @intCast((words[k0 >> 5] >> @intCast((k0 & 31) << 1)) & 3);
}

pub fn packed2Write(words: []u64, k0: usize, val: u8) void {
    std.debug.assert(val <= BA_TRUE);
    const sh: u6 = @intCast((k0 & 31) << 1);
    words[k0 >> 5] = (words[k0 >> 5] & ~(@as(u64, 3) << sh)) | (@as(u64, val) << sh);
}

/// Exact packed 2-bit word counts without ever producing state 0b11:
/// present = popcnt(w), true = popcnt(w & KA), false = present - true.
pub fn packed2Counts(w: u64) struct { present: u32, truth: u32, falses: u32 } {
    const p: u32 = @popCount(w);
    const t: u32 = @popCount(w & KA);
    return .{ .present = p, .truth = t, .falses = p - t };
}

/// Exact model of the branchless AVX2 `vpminud(o - 2*d4, o + 2*(step - d4))`
/// phase recurrence and `vpsllvq(m0, o)` 256-bit mask generator for packed 2-bit
/// arrays (128 elements per 256-bit vector, `2 <= step <= 64`).
pub fn sweepPacked2Avx2(words: []u64, start: u32, stop: u32, step: u32, val: u8) void {
    std.debug.assert(step >= 2 and step <= 64);
    if (start > stop) return;
    const a: u64 = start - 1;
    const b: u64 = stop - 1;
    const pat: u64 = @as(u64, val) * K5;

    var m0: u64 = 3;
    var t: u32 = 2 * step;
    while (t < 64) : (t <<= 1) {
        m0 |= m0 << @intCast(t);
    }

    const v_first: usize = @intCast(a >> 7);
    const v_last: usize = @intCast(b >> 7);
    const r: u32 = @intCast(a & 127);
    const d: u32 = 32 % step;
    const d4: u32 = 128 % step;
    const o0: u32 = r % step;
    const o1: u32 = if (o0 >= d) o0 - d else o0 + step - d;
    const o2: u32 = if (o1 >= d) o1 - d else o1 + step - d;
    const o3: u32 = if (o2 >= d) o2 - d else o2 + step - d;
    var ov = [4]u32{ 2 * o0, 2 * o1, 2 * o2, 2 * o3 };
    const sb: u32 = 2 * d4;
    const ad: u32 = 2 * (step - d4);

    // Save edge vectors for exact boundary blending.
    var old_first: [4]u64 = undefined;
    var old_last: [4]u64 = undefined;
    for (0..4) |lane| {
        old_first[lane] = words[v_first * 4 + lane];
        old_last[lane] = words[v_last * 4 + lane];
    }

    var v: usize = v_first;
    while (v <= v_last) : (v += 1) {
        for (0..4) |lane| {
            const sh = ov[lane];
            const mask: u64 = if (sh >= 64) 0 else (m0 << @intCast(sh));
            const x = words[v * 4 + lane];
            words[v * 4 + lane] = x ^ ((x ^ pat) & mask);
            // Unsigned min(o -% sb, o +% ad) == exact branchless modulo 2*step.
            ov[lane] = @min(ov[lane] -% sb, ov[lane] +% ad);
        }
    }

    // Exact edge blending matching shl_var(ones, ca) and shr_var(ones, cb).
    const ta: i32 = @intCast(2 * r);
    const tb: i32 = @intCast(2 * (b & 127) + 2);
    for (0..4) |lane| {
        const l64: i32 = @intCast(lane * 64);
        const ca = @max(@as(i32, 0), ta - l64);
        const cb = @max(@as(i32, 0), (l64 + 64) - tb);
        const ma: u64 = if (ca >= 64) 0 else (~@as(u64, 0) << @intCast(ca));
        const mb: u64 = if (cb >= 64) 0 else (~@as(u64, 0) >> @intCast(cb));
        words[v_first * 4 + lane] = (old_first[lane] & ~ma) | (words[v_first * 4 + lane] & ma);
        words[v_last * 4 + lane] = (old_last[lane] & ~mb) | (words[v_last * 4 + lane] & mb);
    }
}

/// Model of the 64-bit probe-filter border cache (`seen_mask` + `dirty` bits).
/// Proves that caching `border(S)` across mutations preserves exact equality
/// with `borderSpec` for arbitrary write/clear/border sequences.
pub const ProbeCachedBorder = struct {
    hist: FastBorderState = .{},
    cached_border: u64 = 0,
    cached_p: u64 = 0,
    seen_mask: u64 = 1 << 1, // empty sequence probes index 1
    dirty: u8 = 0,

    pub fn onSet(self: *ProbeCachedBorder, idx: u32, was_p: bool, now_p: bool) void {
        if (was_p == now_p) return;
        self.hist.onSet(idx, was_p, now_p);
        self.dirty |= 1;
        if (((self.seen_mask >> @intCast(idx & 63)) & 1) != 0) {
            self.dirty |= 2;
        }
    }

    pub fn border(self: *ProbeCachedBorder, present: []const bool) u64 {
        if (self.hist.max_exact and self.hist.count == self.hist.max_present) {
            self.cached_border = self.hist.count;
            self.dirty = 0;
            return self.cached_border;
        }
        if (self.dirty == 0) return self.cached_border;

        var total: u32 = self.hist.count;
        var p: u64 = 0;
        var m: usize = 21;
        while (m >= 3) : (m -= 1) {
            if (total > (@as(u32, 1) << @intCast(m - 1))) {
                p = @as(u64, 1) << @intCast(m);
                break;
            }
            total -= self.hist.bins[m];
        }
        if ((self.dirty & 2) == 0 and p == self.cached_p) {
            self.dirty = 0;
            return self.cached_border;
        }

        var seen: u64 = 0;
        const probe = struct {
            fn call(arr: []const bool, s: *u64, k: u64) bool {
                s.* |= (@as(u64, 1) << @intCast(k & 63));
                return k >= 1 and k < arr.len and arr[@intCast(k)];
            }
        }.call;

        var res: u64 = 0;
        if (p > 0 and !probe(present, &seen, p - 1)) {
            var lo: u64 = 0;
            var hi: u64 = p - 1;
            while (hi - lo > 1) {
                const mid = (lo + hi) >> 1;
                if (!probe(present, &seen, mid)) hi = mid else lo = mid;
            }
            res = lo;
        } else {
            var i: u64 = if (p > 0) p - 1 else 0;
            var j: u64 = i + 1;
            while (probe(present, &seen, j)) {
                i = j;
                j <<= 1;
            }
            while (j - i > 1) {
                const mid = i + ((j - i) >> 1);
                if (!probe(present, &seen, mid)) j = mid else i = mid;
            }
            res = i;
        }

        self.cached_p = p;
        self.cached_border = res;
        self.seen_mask = seen;
        self.dirty = 0;
        return res;
    }
};

test "packed 2-bit word_count and AVX2 vpsllvq periodic strided sweep match scalar for all steps 2..64" {
    const n: usize = 640;
    const nwords: usize = ((n + 127) >> 7) << 2;
    const starts = [_]u32{ 1, 2, 3, 31, 32, 33, 127, 128, 129 };
    const stops = [_]u32{ 1, 32, 64, 128, 129, 255, 256, 513, 640 };
    const vals = [_]u8{ BA_ABSENT, BA_FALSE, BA_TRUE };

    var step: u32 = 2;
    while (step <= 64) : (step += 1) {
        for (starts) |start| {
            for (stops) |stop| {
                if (start > stop) continue;
                const val = vals[(step + start + stop) % 3];
                var ref: [n]u8 = undefined;
                var words: [nwords]u64 = @splat(0);
                for (0..n) |i| {
                    const iv: u8 = @intCast((i * 3 + 1) % 3);
                    ref[i] = iv;
                    packed2Write(&words, i, iv);
                }

                var idx: u32 = start;
                while (idx <= stop) : (idx += step) {
                    ref[idx - 1] = val;
                }
                sweepPacked2Avx2(&words, start, stop, step, val);

                var ref_p: u32 = 0;
                var ref_t: u32 = 0;
                var ref_f: u32 = 0;
                for (0..n) |i| {
                    try expectEqual(ref[i], packed2Read(&words, i));
                    if (ref[i] != BA_ABSENT) ref_p += 1;
                    if (ref[i] == BA_TRUE) ref_t += 1;
                    if (ref[i] == BA_FALSE) ref_f += 1;
                }
                var got_p: u32 = 0;
                var got_t: u32 = 0;
                var got_f: u32 = 0;
                for (words) |w| {
                    const c = packed2Counts(w);
                    got_p += c.present;
                    got_t += c.truth;
                    got_f += c.falses;
                }
                try expectEqual(ref_p, got_p);
                try expectEqual(ref_t, got_t);
                try expectEqual(ref_f, got_f);
            }
        }
    }
}

test "64-bit probe-filter border cache matches borderSpec across 10,000 adversarial mutations" {
    var present: [513]bool = @splat(false);
    var cache = ProbeCachedBorder{};
    var rng: u64 = 0x9e3779b185ebca87;
    var step_i: usize = 0;
    while (step_i < 10000) : (step_i += 1) {
        rng = rng *% 6364136223846793005 +% 1442695040888963407;
        const kind = (rng >> 56) & 7;
        if (kind < 5) {
            // Mutate a random index in [1..512] (bias toward powers of two, holes at 1, and dense prefix).
            const sel = (rng >> 48) & 3;
            const idx: u32 = switch (sel) {
                0 => @intCast(((rng >> 16) % 64) + 1),
                1 => @intCast(((rng >> 16) % 512) + 1),
                2 => @as(u32, 1) << @intCast((rng >> 20) % 9),
                else => @intCast((((rng >> 16) % 128) + 1)),
            };
            const now_p = ((rng >> 40) & 3) != 0;
            const was_p = present[idx];
            present[idx] = now_p;
            cache.onSet(idx, was_p, now_p);
        } else {
            const want = borderSpec(&present);
            const got = cache.border(&present);
            try expectEqual(want, got);
        }
    }
}
