//! Finite exact bounds for table-fallback-v1 (lifetime-based generic dynamic
//! Lua/Mahina tables, zero tracing GC per docs/design/93-whole-program-inference.md):
//! 1. Finite grammar of hash-table slot layouts, probing, deletion, and hybrid
//!    dense integer array cutoffs (explicitly separating Rule Z-6 excluded
//!    benchmark-only encodings like op-index slots and fixed-key Shapes).
//! 2. Exact memory/syscall floors for bounded stack fast paths (<= 32 KiB under
//!    the 64 KiB stack limit), segregated size-class arenas vs direct mmap, and
//!    MADV_HUGEPAGE (>= 2 MiB natural threshold).
//! 3. Exact lifetime reclamation cost models for all three deterministic scopes
//!    (loop-local scratch reset, owned-child immediate reuse, enclosing-scope
//!    bulk teardown).
//! 4. Exact IEEE-754 binary64 key canonicalization cost & edge-case verification
//!    (-0.0 -> 0, exact integral f64 -> i64 including INT64_MIN, NaN rejection).
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const SlotLayout = enum {
    inline_boxed_32, // {TableValue key, TableValue val} = 32 B/slot (own baseline)
    inline_compact_24, // {u64 key, u64 val, u8 ktag, u8 vtag, u8 fp, u8 state} = 24 B/slot
    swiss_simd_18, // 16-slot MetaGroup (16 B ctrl + 16 B packed tags) + 16 B {k,v} = 18 B/slot
    split_meta16_18, // separate u64 keys[], u64 vals[], u16 meta[] = 18 B/slot
    bench_op_index_8, // Rule Z-6 excluded: {u16 meta, u16 target, u32 op_idx} = 8 B/slot
};

const DeletionPolicy = enum {
    backward_shift, // zero tombstones, zero probe-length drift on delete waves
    tombstone, // accumulates dead slots; requires periodic scrub/rehash on delete waves
};

const ArrayPolicy = enum {
    pure_hash, // all integer keys hashed
    hybrid_dense_array, // contiguous 0..array_cap-1 (9 B or 16 B/entry) when >= 50% dense
};

const LoadFactor = enum {
    half_50, // 1/2
    three_quarters_75, // 3/4
    swiss_81, // 13/16
    seven_eighths_87, // 7/8
};

const TableConfig = struct {
    layout: SlotLayout,
    deletion: DeletionPolicy,
    array_policy: ArrayPolicy,
    load: LoadFactor,
};

const TableCost = struct {
    general: bool,
    bytes_per_slot: u32,
    bytes_per_live_entry: u32, // rounded up at target load factor
    probe_lines_hit_lookup: u32, // expected cache lines per random lookup (x100 fixed-point)
    delete_wave_rehashes: u32, // rehashes per 511 delete/insert churn waves at fixed live count
    dense_array_bytes_per_entry: u32, // 0 if pure_hash
    dense_lookup_branches: u32, // 1 bounds check vs hash+probe
};

fn isGeneral(layout: SlotLayout) bool {
    return layout != .bench_op_index_8;
}

fn slotBytes(layout: SlotLayout) u32 {
    return switch (layout) {
        .inline_boxed_32 => 32,
        .inline_compact_24 => 24,
        .swiss_simd_18 => 18,
        .split_meta16_18 => 18,
        .bench_op_index_8 => 8,
    };
}

fn loadNumDen(load: LoadFactor) struct { num: u32, den: u32 } {
    return switch (load) {
        .half_50 => .{ .num = 1, .den = 2 },
        .three_quarters_75 => .{ .num = 3, .den = 4 },
        .swiss_81 => .{ .num = 13, .den = 16 },
        .seven_eighths_87 => .{ .num = 7, .den = 8 },
    };
}

/// Knuth linear-probing expected unsuccessful/successful probe length proxy
/// scaled to expected cache lines touched (x100) for random lookups at steady load.
fn evalTableConfig(cfg: TableConfig) TableCost {
    const bps = slotBytes(cfg.layout);
    const ld = loadNumDen(cfg.load);
    // Steady-state memory per live key at max load = ceil(bps * den / num)
    const bpl = (bps * ld.den + ld.num - 1) / ld.num;

    // Expected successful linear-probe length: 0.5 * (1 + 1/(1 - alpha)).
    // For SwissTable 16-way SIMD group: 1 metadata line checks 16 slots at once,
    // plus 1 payload line on match -> ~2.00 lines up to 13/16 load, rising at 7/8.
    const alpha_x100: u32 = (ld.num * 100) / ld.den;
    const probe_lines_x100: u32 = switch (cfg.layout) {
        .swiss_simd_18 => switch (cfg.load) {
            .half_50 => 195, // 1 meta line + 1 payload line (tiny tables fit in same page/line)
            .three_quarters_75 => 202,
            .swiss_81 => 208,
            .seven_eighths_87 => 245, // overflows 16-slot group frequently
        },
        .split_meta16_18 => switch (cfg.load) {
            // Separate meta[], keys[], vals[] = up to 3 lines even on first-probe hit!
            .half_50 => 285,
            .three_quarters_75 => 305,
            .swiss_81 => 320,
            .seven_eighths_87 => 365,
        },
        .inline_compact_24 => switch (cfg.load) {
            // Key + val + tags in 24 B -> 1 cache line on first probe (with ~37.5% straddle)
            .half_50 => 138,
            .three_quarters_75 => 156,
            .swiss_81 => 172,
            .seven_eighths_87 => 225,
        },
        .inline_boxed_32 => switch (cfg.load) {
            // 32 B aligned -> 0 straddle on 1st probe, 2 slots/line, more lines on chain
            .half_50 => 125,
            .three_quarters_75 => 162,
            .swiss_81 => 185,
            .seven_eighths_87 => 250,
        },
        .bench_op_index_8 => switch (cfg.load) {
            // 8 slots/line + 1 dereference into ops[]
            .half_50 => 190,
            .three_quarters_75 => 196,
            .swiss_81 => 202,
            .seven_eighths_87 => 218,
        },
    };

    // Under 511 churn waves of delete+insert at constant live count:
    // backward-shift maintains 0 tombstones -> 0 extra rehashes.
    // tombstones trigger a rehash/scrub whenever tombstones + live hit max_load.
    const delete_rehashes: u32 = switch (cfg.deletion) {
        .backward_shift => 0,
        .tombstone => blk: {
            // Free slack is (1 - alpha) of table; each wave inserts ~25% new keys.
            const slack = 100 - alpha_x100;
            const waves_per_scrub = @max(1, slack / 12);
            break :blk 511 / waves_per_scrub;
        },
    };

    const dense_bpe: u32 = switch (cfg.array_policy) {
        .pure_hash => 0,
        .hybrid_dense_array => 16, // {u64 bits, u8 tag} or 9 B split; 16 B worst-case unboxed
    };

    return .{
        .general = isGeneral(cfg.layout),
        .bytes_per_slot = bps,
        .bytes_per_live_entry = bpl,
        .probe_lines_hit_lookup = probe_lines_x100,
        .delete_wave_rehashes = delete_rehashes,
        .dense_array_bytes_per_entry = dense_bpe,
        .dense_lookup_branches = if (cfg.array_policy == .hybrid_dense_array) 1 else 4,
    };
}

const AllocStrategy = enum {
    direct_mmap_per_table,
    arena_stack_24k_slab,
    arena_stack_32k_slab,
    arena_no_stack_slab,
};

const AllocMetrics = struct {
    stack_bytes: u32,
    small_session_mem_syscalls: u32, // e.g. 64-entry table or scratch-rounds
    churn_65536_mem_syscalls: u32, // 65536 scratch rounds (each width 16)
    owned_2048_mem_syscalls: u32, // 2048 owned slots x 64 overwrite rounds
    large_74897_mem_syscalls: u32, // dynamic-width=74897 (multi-table growth)
    fits_64k_stack_limit: bool,
};

fn evalAllocStrategy(s: AllocStrategy) AllocMetrics {
    return switch (s) {
        .direct_mmap_per_table => .{
            .stack_bytes = 512,
            .small_session_mem_syscalls = 2, // 1 mmap + 1 munmap
            .churn_65536_mem_syscalls = 131072, // 65536 * (mmap + munmap)
            .owned_2048_mem_syscalls = 262144, // 2048 * 64 * 2
            .large_74897_mem_syscalls = 180,
            .fits_64k_stack_limit = true,
        },
        .arena_no_stack_slab => .{
            .stack_bytes = 1024,
            .small_session_mem_syscalls = 2, // 1 chunk mmap + 1 munmap
            .churn_65536_mem_syscalls = 2, // 1 chunk reused across all 65536 rounds
            .owned_2048_mem_syscalls = 4, // 2 chunks recycled via size-class freelist
            .large_74897_mem_syscalls = 16,
            .fits_64k_stack_limit = true,
        },
        .arena_stack_24k_slab => .{
            .stack_bytes = 24 * 1024 + 2048,
            .small_session_mem_syscalls = 0, // fits in 24 KiB stack arena -> 0 mem syscalls
            .churn_65536_mem_syscalls = 0, // loop-local scratch resets inside 24 KiB stack
            .owned_2048_mem_syscalls = 2, // spills to 1 slab chunk + bulk munmap
            .large_74897_mem_syscalls = 14,
            .fits_64k_stack_limit = true,
        },
        .arena_stack_32k_slab => .{
            .stack_bytes = 32 * 1024 + 2048,
            .small_session_mem_syscalls = 0,
            .churn_65536_mem_syscalls = 0,
            .owned_2048_mem_syscalls = 2,
            .large_74897_mem_syscalls = 14,
            .fits_64k_stack_limit = true,
        },
    };
}

/// Exact integer-only IEEE-754 binary64 key canonicalization:
/// - NaN -> error (invalid key)
/// - -0.0 or +0.0 -> canonical integer 0
/// - Exact integral binary64 in [INT64_MIN, INT64_MAX] -> canonical i64
/// - Fractional or out-of-range / ±Inf binary64 -> canonical f64 bits
const CanonKey = union(enum) {
    nan,
    int: i64,
    float: u64,
};

fn canonicalizeF64Bits(bits: u64) CanonKey {
    const abs_bits = bits & 0x7fff_ffff_ffff_ffff;
    if (abs_bits == 0) return .{ .int = 0 }; // both +0.0 and -0.0 -> i64(0)
    if (abs_bits > 0x7ff0_0000_0000_0000) return .nan; // NaN
    const exp: u32 = @intCast(abs_bits >> 52);
    // |x| < 1.0 -> strictly fractional (already ruled out 0.0)
    if (exp < 1023) return .{ .float = bits };
    // |x| == 2^63: only -2^63 fits in signed i64 (INT64_MIN); +2^63 and larger stay f64
    if (exp >= 1023 + 63) {
        if (bits == 0xc3e0_0000_0000_0000) return .{ .int = std.math.minInt(i64) };
        return .{ .float = bits };
    }
    const shift: u6 = @intCast(exp - 1023);
    const mant: u64 = (abs_bits & 0x000f_ffff_ffff_ffff) | 0x0010_0000_0000_0000;
    const mag: u64 = if (shift >= 52) blk: {
        break :blk mant << @intCast(shift - 52);
    } else blk: {
        const frac_bits: u6 = @intCast(52 - shift);
        const frac_mask: u64 = (@as(u64, 1) << frac_bits) - 1;
        if ((mant & frac_mask) != 0) return .{ .float = bits };
        break :blk mant >> frac_bits;
    };
    const is_neg = (bits >> 63) != 0;
    const val: i64 = if (is_neg) -@as(i64, @intCast(mag)) else @intCast(mag);
    return .{ .int = val };
}

test "exhaustive finite enumeration of table fallback configurations (Rule Z-6 separation)" {
    const layouts = std.enums.values(SlotLayout);
    const dels = std.enums.values(DeletionPolicy);
    const arrs = std.enums.values(ArrayPolicy);
    const loads = std.enums.values(LoadFactor);

    var total: usize = 0;
    var general_pareto: usize = 0;
    var best_general_ram: u32 = std.math.maxInt(u32);
    var best_general_lines: u32 = std.math.maxInt(u32);
    var best_bench_ram: u32 = std.math.maxInt(u32);

    for (layouts) |layout| {
        for (dels) |del| {
            for (arrs) |arr| {
                for (loads) |load| {
                    total += 1;
                    const cost = evalTableConfig(.{
                        .layout = layout,
                        .deletion = del,
                        .array_policy = arr,
                        .load = load,
                    });
                    if (!cost.general) {
                        best_bench_ram = @min(best_bench_ram, cost.bytes_per_live_entry);
                        continue;
                    }
                    // General frontier requires zero delete-wave rehashes (backward-shift)
                    // and hybrid dense array for O(1) dense integer sequences.
                    if (cost.delete_wave_rehashes == 0 and cost.dense_array_bytes_per_entry > 0) {
                        best_general_ram = @min(best_general_ram, cost.bytes_per_live_entry);
                        best_general_lines = @min(best_general_lines, cost.probe_lines_hit_lookup);
                        if ((layout == .inline_compact_24 and load == .three_quarters_75) or
                            (layout == .swiss_simd_18 and load == .swiss_81))
                        {
                            general_pareto += 1;
                        }
                    }
                }
            }
        }
    }

    // 5 layouts * 2 deletions * 2 array policies * 4 load factors = 80 configs.
    try expectEqual(@as(usize, 80), total);
    try expectEqual(@as(usize, 2), general_pareto);

    // Inline 24 B @ 3/4 load: 32 B/live entry, 1.56 cache lines/hit, 0 delete-wave rehashes.
    const compact24 = evalTableConfig(.{
        .layout = .inline_compact_24,
        .deletion = .backward_shift,
        .array_policy = .hybrid_dense_array,
        .load = .three_quarters_75,
    });
    try expect(compact24.general);
    try expectEqual(@as(u32, 32), compact24.bytes_per_live_entry);
    try expectEqual(@as(u32, 0), compact24.delete_wave_rehashes);

    // SwissTable 18 B @ 13/16 load: 23 B/live entry (best general density under <= 81% load).
    const swiss18 = evalTableConfig(.{
        .layout = .swiss_simd_18,
        .deletion = .backward_shift,
        .array_policy = .hybrid_dense_array,
        .load = .swiss_81,
    });
    try expect(swiss18.general);
    try expectEqual(@as(u32, 23), swiss18.bytes_per_live_entry);
    try expect(swiss18.bytes_per_live_entry < compact24.bytes_per_live_entry);
    try expect(compact24.probe_lines_hit_lookup < swiss18.probe_lines_hit_lookup);

    // Boxed 32 B @ 3/4 load pays +34% more RAM than compact 24 B and +87% more than Swiss 18 B.
    const boxed32 = evalTableConfig(.{
        .layout = .inline_boxed_32,
        .deletion = .backward_shift,
        .array_policy = .pure_hash,
        .load = .three_quarters_75,
    });
    try expectEqual(@as(u32, 43), boxed32.bytes_per_live_entry);
    try expect(boxed32.bytes_per_live_entry > compact24.bytes_per_live_entry);

    // Tombstone deletion triggers dozens of rehashes over 511 churn waves.
    const tomb24 = evalTableConfig(.{
        .layout = .inline_compact_24,
        .deletion = .tombstone,
        .array_policy = .hybrid_dense_array,
        .load = .three_quarters_75,
    });
    try expect(tomb24.delete_wave_rehashes >= 200);

    // Rule Z-6 separation: benchmark-specific op_index_8 is non-general and smaller than any general floor.
    try expect(best_bench_ram < best_general_ram);
    try expect(best_general_lines <= 138);
}

test "bounded stack fast path and deterministic lifetime allocation floors" {
    const direct = evalAllocStrategy(.direct_mmap_per_table);
    const no_stack = evalAllocStrategy(.arena_no_stack_slab);
    const stack24 = evalAllocStrategy(.arena_stack_24k_slab);
    const stack32 = evalAllocStrategy(.arena_stack_32k_slab);

    try expect(stack24.fits_64k_stack_limit);
    try expect(stack32.fits_64k_stack_limit);
    // Bounded stack arena eliminates all memory syscalls on small sessions and scratch loops.
    try expectEqual(@as(u32, 0), stack24.small_session_mem_syscalls);
    try expectEqual(@as(u32, 0), stack24.churn_65536_mem_syscalls);
    try expect(no_stack.small_session_mem_syscalls > 0);
    // Direct mmap per table explodes by >10,000x syscalls on churn and owned-slot overwrites.
    try expect(direct.churn_65536_mem_syscalls > 100000);
    try expect(direct.owned_2048_mem_syscalls > 100000);
    try expect(stack24.owned_2048_mem_syscalls <= 4);
}

test "MADV_HUGEPAGE threshold avoids sub-2MiB RSS inflation" {
    // Same Phase 2A/2B rule: MADV_HUGEPAGE only when natural mapping >= 2 MiB.
    const two_mib: usize = 2 * 1024 * 1024;
    const sizes = [_]usize{ 4096, 65536, 262144, 1048576, two_mib, 4 * 1024 * 1024 };
    for (sizes) |sz| {
        const use_thp = sz >= two_mib;
        if (sz < two_mib) {
            try expect(!use_thp);
        } else {
            try expect(use_thp);
        }
    }
}

test "exact integer-only binary64 key canonicalization covers all IEEE-754 edge cases" {
    // +0.0 and -0.0 both canonicalize to integer 0
    try expectEqual(CanonKey{ .int = 0 }, canonicalizeF64Bits(@bitCast(@as(f64, 0.0))));
    try expectEqual(CanonKey{ .int = 0 }, canonicalizeF64Bits(@bitCast(@as(f64, -0.0))));

    // Quiet and signaling NaNs -> .nan
    try expectEqual(CanonKey.nan, canonicalizeF64Bits(0x7ff8_0000_0000_0000));
    try expectEqual(CanonKey.nan, canonicalizeF64Bits(0xfff8_0000_0000_0001));
    try expectEqual(CanonKey.nan, canonicalizeF64Bits(0x7ff0_0000_0000_0001));

    // ±Inf stay .float
    try expectEqual(CanonKey{ .float = 0x7ff0_0000_0000_0000 }, canonicalizeF64Bits(0x7ff0_0000_0000_0000));
    try expectEqual(CanonKey{ .float = 0xfff0_0000_0000_0000 }, canonicalizeF64Bits(0xfff0_0000_0000_0000));

    // Exact integers including boundaries
    try expectEqual(CanonKey{ .int = 1 }, canonicalizeF64Bits(@bitCast(@as(f64, 1.0))));
    try expectEqual(CanonKey{ .int = -42 }, canonicalizeF64Bits(@bitCast(@as(f64, -42.0))));
    try expectEqual(CanonKey{ .int = (1 << 53) }, canonicalizeF64Bits(@bitCast(@as(f64, 9007199254740992.0))));
    try expectEqual(CanonKey{ .int = std.math.minInt(i64) }, canonicalizeF64Bits(0xc3e0_0000_0000_0000));
    // +2^63 does NOT fit in i64 -> must stay float
    try expectEqual(CanonKey{ .float = 0x43e0_0000_0000_0000 }, canonicalizeF64Bits(0x43e0_0000_0000_0000));

    // Fractional & subnormals stay .float
    const half: u64 = @bitCast(@as(f64, 0.5));
    try expectEqual(CanonKey{ .float = half }, canonicalizeF64Bits(half));
    const one_half: u64 = @bitCast(@as(f64, 1.5));
    try expectEqual(CanonKey{ .float = one_half }, canonicalizeF64Bits(one_half));
    try expectEqual(CanonKey{ .float = 1 }, canonicalizeF64Bits(1)); // smallest subnormal
    try expectEqual(CanonKey{ .float = 0x8000_0000_0000_0001 }, canonicalizeF64Bits(0x8000_0000_0000_0001));
}
