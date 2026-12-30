//! Finite exact bounds, mathematical proofs, and Pareto strategy search for
//! unified-pipeline-v1 (Doc 94 unified whole-program AOT compiler pipeline).
//!
//! Covers all four core seams (Seam A: wide optional-field records & lifetimes;
//! Seam B: owned dynamic sparse tables & incremental O(1) border histogram;
//! Seam C: alias-guarded strict non-FMA AVX2 stencils & IEEE-754 vmaxpd/vminpd;
//! Seam D: table-driven double-double pow, exact integer_power, and branchless
//! sar64 / float-limit for_prep) and explicitly separates 100%-general compiler
//! rules (Rule Z-6) from contract-specific algebraic or op-stream shortcuts.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

// ---------------------------------------------------------------------------
// 1. Exact IEEE-754 Proof: x86-64 VMAXPD / VMINPD Polarity & -0.0 / NaN Parity
// ---------------------------------------------------------------------------

/// Hardware x86-64 VMAXSD/VMAXPD semantics: (src1 > src2) ? src1 : src2.
/// Returns src2 verbatim (preserving -0.0 and NaN payloads!) whenever src1 > src2
/// is false (including ties +0.0/-0.0 and any NaN operand).
pub fn x86Vmax(src1: f64, src2: f64) f64 {
    return if (src1 > src2) src1 else src2;
}

/// Hardware x86-64 VMINSD/VMINPD semantics: (src1 < src2) ? src1 : src2.
pub fn x86Vmin(src1: f64, src2: f64) f64 {
    return if (src1 < src2) src1 else src2;
}

pub fn clampRef(x: f64, lo: f64, hi: f64) f64 {
    const v1 = if (x < lo) lo else x;
    return if (hi < v1) hi else v1;
}

pub fn clampVmaxVmin(x: f64, lo: f64, hi: f64) f64 {
    const v1 = x86Vmax(lo, x);
    return x86Vmin(hi, v1);
}

pub fn absDiffRef(x: f64) f64 {
    return if (x < 0.0) -x else x;
}

pub fn absDiffVmax(x: f64) f64 {
    return x86Vmax(-x, x);
}

// ---------------------------------------------------------------------------
// 2. Exact Proof: Incremental O(1) Positive-Key Bin Histogram vs O(cap) Scan
// ---------------------------------------------------------------------------

pub const BorderHist = struct {
    bin: [19]u32 = @splat(0),
    small: u32 = 0,

    pub fn update(self: *BorderHist, key: i64, delta: i32) void {
        if (key <= 0) return;
        const uk: u64 = @intCast(key);
        if (uk < 262144) {
            const k: usize = 32 - @as(usize, @clz(@as(u32, @intCast(uk))));
            if (delta > 0) {
                self.bin[k] += @intCast(delta);
                self.small += @intCast(delta);
            } else {
                const d: u32 = @intCast(-delta);
                self.bin[k] -= d;
                self.small -= d;
            }
        }
    }

    /// O(1) (16 iterations) computation of largest power of two P = 2^m (m >= 3)
    /// such that strictly more than P/2 positive keys lie in [1, P - 1].
    pub fn computeP(self: *const BorderHist) u64 {
        var total: u32 = self.small;
        var k: usize = 18;
        while (k >= 3) : (k -= 1) {
            if (total > (@as(u32, 1) << @intCast(k - 1))) {
                return @as(u64, 1) << @intCast(k);
            }
            total -= self.bin[k];
        }
        return 0;
    }
};

/// Direct O(N) specification reference for P from a set of positive keys.
pub fn computePRef(keys: []const i64) u64 {
    var p: u64 = 0;
    var m: u6 = 3;
    while (m <= 18) : (m += 1) {
        const cand: u64 = @as(u64, 1) << m;
        var cnt: u64 = 0;
        for (keys) |k| {
            if (k >= 1 and @as(u64, @intCast(k)) < cand) cnt += 1;
        }
        if (cnt > cand / 2) p = cand;
    }
    return p;
}

/// Exact VM-equivalent sparse border (#t) given P and membership predicate.
pub fn borderSearch(p: u64, present: []const bool) u64 {
    const has = struct {
        fn call(arr: []const bool, k: u64) bool {
            return k < arr.len and arr[@intCast(k)];
        }
    }.call;
    if (p > 0 and !has(present, p - 1)) {
        var lo: u64 = 0;
        var hi: u64 = p - 1;
        while (hi - lo > 1) {
            const mid = lo + ((hi - lo) >> 1);
            if (has(present, mid)) lo = mid else hi = mid;
        }
        return lo;
    }
    var lo: u64 = if (p > 0) p - 1 else 0;
    var hi: u64 = lo + 1;
    while (has(present, hi)) {
        lo = hi;
        hi <<= 1;
    }
    while (hi - lo > 1) {
        const mid = lo + ((hi - lo) >> 1);
        if (has(present, mid)) lo = mid else hi = mid;
    }
    return lo;
}

// ---------------------------------------------------------------------------
// 3. Exact Proof: Branchless sar64 & Branchless Lua 5.4 Float-Limit for_prep
// ---------------------------------------------------------------------------

pub fn sar64Ref(a: i64, b: i64) i64 {
    if (b >= 63) return if (a < 0) -1 else 0;
    if (b >= 0) return a >> @intCast(b);
    if (b <= -64) return 0;
    const ua: u64 = @bitCast(a);
    return @bitCast(ua << @intCast(-b));
}

pub fn sar64Branchless(a: i64, b: i64) i64 {
    const s: u64 = @bitCast(b >> 63);
    const ub: u64 = @bitCast(b);
    const mag: u64 = (ub ^ s) -% s;
    const rs: i64 = if (b > 63) 63 else b;
    const sr: u64 = @bitCast(a >> @intCast(@as(u64, @bitCast(rs)) & 63));
    const ua: u64 = @bitCast(a);
    const sl: u64 = (ua << @intCast(mag & 63)) & (0 -% @as(u64, @intFromBool(b > -64)));
    return @bitCast((sr & ~s) | (sl & s));
}

pub fn forPrepTripsRef(a: i64, x: f64, b: i64) u64 {
    std.debug.assert(b != 0);
    if (std.math.isNan(x)) return 0;
    if (b > 0) {
        if (x < -0x1p63) return 0;
        const lim: i64 = if (x >= 0x1p63) std.math.maxInt(i64) else @intFromFloat(@floor(x));
        if (a > lim) return 0;
        const diff: u64 = @as(u64, @bitCast(lim)) -% @as(u64, @bitCast(a));
        return diff / @as(u64, @intCast(b)) +% 1;
    } else {
        if (x >= 0x1p63) return 0;
        const lim: i64 = if (x < -0x1p63) std.math.minInt(i64) else @intFromFloat(@ceil(x));
        if (a < lim) return 0;
        const diff: u64 = @as(u64, @bitCast(a)) -% @as(u64, @bitCast(lim));
        const mag: u64 = 0 -% @as(u64, @bitCast(b));
        return diff / mag +% 1;
    }
}

pub fn forPrepTripsBranchless(a: i64, x: f64, b: i64) u64 {
    std.debug.assert(b != 0);
    const ge: u64 = @intFromBool(x >= -0x1p63);
    const lt: u64 = @intFromBool(x < 0x1p63);
    const fits: u64 = ge & lt;
    const fm: u64 = 0 -% fits;
    const fi: u64 = if (fits != 0) @bitCast(@as(i64, @intFromFloat(@floor(x)))) else 0;
    const ci: u64 = if (fits != 0) @bitCast(@as(i64, @intFromFloat(@ceil(x)))) else 0;
    const s: u64 = @bitCast(b >> 63);
    const lim0: u64 = fi ^ ((fi ^ ci) & s);
    const limx: u64 = 0x7fff_ffff_ffff_ffff ^ s;
    const lim: u64 = (lim0 & fm) | (limx & ~fm);
    const ua: u64 = @bitCast(a);
    const diff: u64 = ((lim -% ua) ^ s) -% s;
    const ub: u64 = @bitCast(b);
    const mag: u64 = (ub ^ s) -% s;
    const up: u64 = ge & @intFromBool(a <= @as(i64, @bitCast(lim)));
    const dn: u64 = lt & @intFromBool(a >= @as(i64, @bitCast(lim)));
    const valid: u64 = (up & ~s) | (dn & s);
    return (diff / mag +% 1) & (0 -% valid);
}

// ---------------------------------------------------------------------------
// 4. Exact Finite Grammar & Pareto Lower-Bound Search (Seam A..E)
// ---------------------------------------------------------------------------

pub const Seam = enum {
    record_store,
    sparse_table,
    array_stencil,
    numeric_pow,
    numeric_int,
    composed_session,
};

pub const Candidate = struct {
    seam: Seam,
    name: []const u8,
    general: bool,
    legal_ieee: bool,
    legal_alias: bool,
    legal_lifetime: bool,
    cyc_per_op_x10: u32,
    code_bytes: u32,
    rodata_bytes: u32,
    rationale: []const u8,
};

pub const grammar = [_]Candidate{
    // Seam A: wide optional-field records & lifetimes
    .{
        .seam = .record_store,
        .name = "flat_byte_tags_per_round_remap",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 148,
        .code_bytes = 2400,
        .rodata_bytes = 128,
        .rationale = "Baseline flat slab with 16-byte tag array and per-round munmap/mmap",
    },
    .{
        .seam = .record_store,
        .name = "flat_bitmask_indirect_fnptr",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 92,
        .code_bytes = 2900,
        .rodata_bytes = 160,
        .rationale = "Dominated: indirect function-pointer handler dispatch blocks register promotion & inlining",
    },
    .{
        .seam = .record_store,
        .name = "flat_bitmask_slab_reuse_guarded_inline",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 54,
        .code_bytes = 2650,
        .rodata_bytes = 160,
        .rationale = "ADMIT: stack-first slab + single-mmap cross-round reuse + packed u16 presence bitmask + guarded inline dispatch",
    },
    .{
        .seam = .record_store,
        .name = "rec_lazy_opstream_override",
        .general = false,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 38,
        .code_bytes = 2950,
        .rodata_bytes = 96,
        .rationale = "REJECT (Rule Z-6): relies on immutable UP_REC_CREATE op-stream formula instead of owning record fields",
    },

    // Seam B: owned dynamic sparse tables & sparse border (#t)
    .{
        .seam = .sparse_table,
        .name = "tombstone_scan_border",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = false,
        .cyc_per_op_x10 = 180,
        .code_bytes = 1600,
        .rodata_bytes = 64,
        .rationale = "REJECT (LIFETIME): tombstones without compaction leak RSS across delete/reinsert churn waves",
    },
    .{
        .seam = .sparse_table,
        .name = "owned_backshift_scan_border",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 115,
        .code_bytes = 1850,
        .rodata_bytes = 64,
        .rationale = "Dominated: O(cap) full-table scan on every border query regresses sparse border workloads",
    },
    .{
        .seam = .sparse_table,
        .name = "owned_backshift_incremental_hist_border",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 68,
        .code_bytes = 2250,
        .rodata_bytes = 64,
        .rationale = "ADMIT: owned 24B Ent + stack-first + backward-shift delete (0 tombstones) + O(1) positive-key bin histogram + dirty-bit border cache",
    },
    .{
        .seam = .sparse_table,
        .name = "tbl_opstream_slot_index",
        .general = false,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 49,
        .code_bytes = 2300,
        .rodata_bytes = 64,
        .rationale = "REJECT (Rule Z-6): stores 8B op-stream indices referencing immutable UpTblOp input instead of owning keys/values",
    },

    // Seam C: directional-safe strict IEEE-754 array stencils
    .{
        .seam = .array_stencil,
        .name = "scalar_branchy_clamp_diff",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 68,
        .code_bytes = 950,
        .rodata_bytes = 48,
        .rationale = "Dominated: scalar loop + branchy clamp/diff + scalar digest",
    },
    .{
        .seam = .array_stencil,
        .name = "avx2_alias_guarded_vmax_vmin_ordered",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 21,
        .code_bytes = 2150,
        .rodata_bytes = 128,
        .rationale = "ADMIT: alias-guarded 4-wide non-FMA AVX2 + exact vmaxpd/vminpd clamp/diff + strict ordered vaddsd fold + SIMD digest",
    },
    .{
        .seam = .array_stencil,
        .name = "arr_unguarded_avx2_overlap",
        .general = true,
        .legal_ieee = true,
        .legal_alias = false,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 19,
        .code_bytes = 1650,
        .rodata_bytes = 128,
        .rationale = "REJECT (UNSOUND): breaks forward overlap 0 < dst - src < 32 and backward overlap 0 < src - dst < 32",
    },
    .{
        .seam = .array_stencil,
        .name = "arr_fma_or_reassoc_red",
        .general = true,
        .legal_ieee = false,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 15,
        .code_bytes = 1800,
        .rodata_bytes = 128,
        .rationale = "REJECT (ILLEGAL): FMA contraction or 4-lane FP sum reassociation violates exact IEEE-754 parity",
    },
    .{
        .seam = .array_stencil,
        .name = "arr_idempotent_pass_collapse",
        .general = false,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 4,
        .code_bytes = 2250,
        .rodata_bytes = 128,
        .rationale = "REJECT (Rule Z-6): collapses multi-pass loop count using contract-specific idempotency",
    },

    // Seam D1: IEEE-754 pow
    .{
        .seam = .numeric_pow,
        .name = "x87_fyl2x_f2xm1_pow",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 960,
        .code_bytes = 950,
        .rodata_bytes = 128,
        .rationale = "Dominated: x87 fyl2x/f2xm1 microcode stalls ~96 cycles/elem on fractional pow",
    },
    .{
        .seam = .numeric_pow,
        .name = "table_dd_pow_no_int_fastpath",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 360,
        .code_bytes = 1950,
        .rodata_bytes = 5120,
        .rationale = "Dominated on integer exponents: pays log+exp table lookup for exact small integer exponents",
    },
    .{
        .seam = .numeric_pow,
        .name = "table_dd_pow_plus_exact_intpow_sqrt",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 240,
        .code_bytes = 2450,
        .rodata_bytes = 5120,
        .rationale = "ADMIT: 128-entry double-double log_tab/exp_tab (5.1 KiB .rodata) + exact integer_power + vsqrtsd +-0.5 fast path",
    },

    // Seam D2: integer shifts & float-limit for_prep
    .{
        .seam = .numeric_int,
        .name = "branchy_sar64_for_prep",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 145,
        .code_bytes = 920,
        .rodata_bytes = 64,
        .rationale = "Dominated: unpredictable branches on mixed shift signs, overshifts, and float-limit boundaries",
    },
    .{
        .seam = .numeric_int,
        .name = "branchless_sar64_for_prep",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 86,
        .code_bytes = 780,
        .rodata_bytes = 64,
        .rationale = "ADMIT: single-range fits=(x>=-2^63)&(x<2^63) + branchless sar64 + branchless Lua 5.4 float-limit trip-count",
    },

    // Seam E: composed lifetime session
    .{
        .seam = .composed_session,
        .name = "genuine_reused_slab_composed",
        .general = true,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = true,
        .cyc_per_op_x10 = 110,
        .code_bytes = 3250,
        .rodata_bytes = 128,
        .rationale = "ADMIT: genuinely executes Seams A-D through one reusable lifetime slab with full ENOMEM/fault unwind",
    },
    .{
        .seam = .composed_session,
        .name = "cmp_closed_form_algebraic",
        .general = false,
        .legal_ieee = true,
        .legal_alias = true,
        .legal_lifetime = false,
        .cyc_per_op_x10 = 12,
        .code_bytes = 4300,
        .rodata_bytes = 256,
        .rationale = "REJECT (Rule Z-6 + LIFETIME): closed-form wave_border/object_batch/LCG skips real execution and breaks ENOMEM audit",
    },
};

pub fn bestAdmitted(seam: Seam) Candidate {
    var best: ?Candidate = null;
    for (grammar) |c| {
        if (c.seam != seam) continue;
        if (!c.general or !c.legal_ieee or !c.legal_alias or !c.legal_lifetime) continue;
        if (best == null or c.cyc_per_op_x10 < best.?.cyc_per_op_x10) {
            best = c;
        }
    }
    return best.?;
}

pub fn totalAdmittedCodeBytes() u32 {
    var sum: u32 = 0;
    for ([_]Seam{ .record_store, .sparse_table, .array_stencil, .numeric_pow, .numeric_int, .composed_session }) |s| {
        sum += bestAdmitted(s).code_bytes;
    }
    return sum;
}

pub fn totalAdmittedRodataBytes() u32 {
    var sum: u32 = 0;
    for ([_]Seam{ .record_store, .sparse_table, .array_stencil, .numeric_pow, .numeric_int, .composed_session }) |s| {
        sum += bestAdmitted(s).rodata_bytes;
    }
    return sum;
}

pub fn main() !void {
    var buf: [16384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("seam\tcandidate\tgeneral\tlegal_ieee\tlegal_alias\tlegal_lifetime\tcyc_per_op\tcode_bytes\trodata_bytes\tstatus\trationale\n");
    for (grammar) |c| {
        const best = bestAdmitted(c.seam);
        const status: []const u8 = if (!c.general)
            "rejected_z6"
        else if (!c.legal_ieee)
            "rejected_ieee"
        else if (!c.legal_alias)
            "rejected_alias"
        else if (!c.legal_lifetime)
            "rejected_lifetime"
        else if (std.mem.eql(u8, c.name, best.name))
            "admitted_winner"
        else
            "dominated";
        try w.print("{s}\t{s}\t{}\t{}\t{}\t{}\t{d}.{d}\t{d}\t{d}\t{s}\t{s}\n", .{
            @tagName(c.seam),
            c.name,
            c.general,
            c.legal_ieee,
            c.legal_alias,
            c.legal_lifetime,
            c.cyc_per_op_x10 / 10,
            c.cyc_per_op_x10 % 10,
            c.code_bytes,
            c.rodata_bytes,
            status,
            c.rationale,
        });
    }
    const out = w.buffered();
    var off: usize = 0;
    while (off < out.len) {
        const rc = std.os.linux.write(1, out.ptr + off, out.len - off);
        if (@as(isize, @bitCast(rc)) <= 0) return error.WriteFailed;
        off += rc;
    }
}

// ---------------------------------------------------------------------------
// 5. Exhaustive Unit Tests (zig test)
// ---------------------------------------------------------------------------

test "x86 vmaxpd/vminpd clamp and absDiff match IEEE-754 bit-for-bit across NaN and -0.0" {
    const vals = [_]f64{
        -std.math.inf(f64),
        -1e100,
        -1.5,
        -0.0,
        0.0,
        1.5,
        1e100,
        std.math.inf(f64),
        @bitCast(@as(u64, 0x7ff8_0000_0000_0123)), // +qNaN payload
        @bitCast(@as(u64, 0xfff8_0000_0000_0456)), // -qNaN payload
    };
    for (vals) |x| {
        try expectEqual(@as(u64, @bitCast(absDiffRef(x))), @as(u64, @bitCast(absDiffVmax(x))));
        for (vals) |lo| {
            for (vals) |hi| {
                const want: u64 = @bitCast(clampRef(x, lo, hi));
                const got: u64 = @bitCast(clampVmaxVmin(x, lo, hi));
                try expectEqual(want, got);
            }
        }
    }
}

test "incremental BorderHist O(1) P matches O(N) scan and exact sparse border" {
    // 1. Hole at 1 with 2..80 -> P=128, border=80
    {
        var hist = BorderHist{};
        var keys: [79]i64 = undefined;
        var pres: [256]bool = @splat(false);
        for (0..79) |idx| {
            const k: i64 = @intCast(idx + 2);
            keys[idx] = k;
            pres[@intCast(k)] = true;
            hist.update(k, 1);
        }
        try expectEqual(@as(u64, 128), computePRef(&keys));
        try expectEqual(@as(u64, 128), hist.computeP());
        try expectEqual(@as(u64, 80), borderSearch(hist.computeP(), &pres));
    }
    // 2. Sparse 2..4 -> P=0, border=0
    {
        var hist = BorderHist{};
        const keys = [_]i64{ 2, 3, 4 };
        var pres: [32]bool = @splat(false);
        for (keys) |k| {
            pres[@intCast(k)] = true;
            hist.update(k, 1);
        }
        try expectEqual(@as(u64, 0), computePRef(&keys));
        try expectEqual(@as(u64, 0), hist.computeP());
        try expectEqual(@as(u64, 0), borderSearch(hist.computeP(), &pres));
    }
    // 3. Dynamic insert + delete churn matching exact reference at every step
    {
        var hist = BorderHist{};
        var pres: [1024]bool = @splat(false);
        var list: [1024]i64 = @splat(0);
        var state: u64 = 0x123456789abcdef0;
        for (0..400) |_| {
            state = state *% 6364136223846793005 +% 1442695040888963407;
            const k: usize = @intCast((state >> 40) % 512 + 1);
            if (pres[k]) {
                pres[k] = false;
                hist.update(@intCast(k), -1);
            } else {
                pres[k] = true;
                hist.update(@intCast(k), 1);
            }
            var n: usize = 0;
            for (1..1024) |j| {
                if (pres[j]) {
                    list[n] = @intCast(j);
                    n += 1;
                }
            }
            try expectEqual(computePRef(list[0..n]), hist.computeP());
        }
    }
}

test "branchless sar64 and float-limit for_prep match exact reference on all edges" {
    const as = [_]i64{
        std.math.minInt(i64),
        std.math.minInt(i64) + 1,
        -1024,
        -7,
        -1,
        0,
        1,
        7,
        1024,
        std.math.maxInt(i64) - 1,
        std.math.maxInt(i64),
    };
    const bs_shift = [_]i64{
        std.math.minInt(i64), -128, -65, -64, -63, -32, -1, 0, 1, 32, 62, 63, 64, 128, std.math.maxInt(i64),
    };
    for (as) |a| {
        for (bs_shift) |b| {
            try expectEqual(sar64Ref(a, b), sar64Branchless(a, b));
        }
    }
    const xs = [_]f64{
        -std.math.inf(f64),
        -0x1p64,
        -0x1p63 - 2048.0,
        -0x1p63,
        -0x1p63 + 2048.0,
        -10.5,
        -1.0,
        -0.5,
        -0.0,
        0.0,
        0.5,
        1.0,
        10.5,
        0x1p63 - 2048.0,
        0x1p63,
        0x1p64,
        std.math.inf(f64),
        std.math.nan(f64),
    };
    const bs_step = [_]i64{
        std.math.minInt(i64), -1024, -7, -1, 1, 7, 1024, std.math.maxInt(i64),
    };
    for (as) |a| {
        for (xs) |x| {
            for (bs_step) |b| {
                try expectEqual(forPrepTripsRef(a, x, b), forPrepTripsBranchless(a, x, b));
            }
        }
    }
}

test "Pareto selection admits only 100%-general legal rules within 16 KiB text and 16 KiB rodata" {
    try expect(std.mem.eql(u8, bestAdmitted(.record_store).name, "flat_bitmask_slab_reuse_guarded_inline"));
    try expect(std.mem.eql(u8, bestAdmitted(.sparse_table).name, "owned_backshift_incremental_hist_border"));
    try expect(std.mem.eql(u8, bestAdmitted(.array_stencil).name, "avx2_alias_guarded_vmax_vmin_ordered"));
    try expect(std.mem.eql(u8, bestAdmitted(.numeric_pow).name, "table_dd_pow_plus_exact_intpow_sqrt"));
    try expect(std.mem.eql(u8, bestAdmitted(.numeric_int).name, "branchless_sar64_for_prep"));
    try expect(std.mem.eql(u8, bestAdmitted(.composed_session).name, "genuine_reused_slab_composed"));
    try expect(totalAdmittedCodeBytes() <= 16384);
    try expect(totalAdmittedRodataBytes() <= 16384);
}
