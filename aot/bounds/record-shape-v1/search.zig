//! Finite exact bounds for record-shape-v1:
//! 1. All 52 set partitions (Bell(5)) of the five stored fields under generic
//!    unboxed 64-bit storage x control encodings x scale materialization.
//! 2. Exact bit-budget split (k_id, k_bonus) maximizing safe 64-bit row packing
//!    under worst-case 4-pass recurrence induction.
//! 3. Exact stack fast-path syscall frontier under the 64 KiB stack limit.
const std = @import("std");
const expect = std.testing.expect;

// Field indices: 0=id, 1=weight, 2=bonus, 3=ctrl, 4=scale.
const num_fields = 5;
const b2_read_mask: u5 = 0b01111; // id, weight, bonus, ctrl (scale is cold in B2)
const b1_sel_mask: u5 = 0b01100; // ctrl always read; bonus updated on active rows

const CtrlKind = enum {
    two_bytes, // active: u8, bonus_present: u8 (2 B/rec)
    one_byte, // packed flags: u8 (1 B/rec)
    two_bits, // packed 2-bit bitset (0.25 B/rec, rounded in quarter-bytes)
};

const ScaleKind = enum {
    stored_f64, // 8 B/rec stored in memory
    derived_pure, // 0 B/rec recomputed from (i & 15, active)
};

const PartitionStats = struct {
    groups: u8,
    bytes_x4: u32, // bytes per record * 4 (exact for 2-bit bitsets)
    b2_gather_lines: u8, // distinct arrays touched per random partner lookup
    b2_hot_bytes_x4: u32, // bytes/rec in arrays touched during B2
    b1_ctrl_bytes_x4: u32, // bytes/rec scanned unconditionally in selective B1
};

fn fieldSizeX4(field: usize, ctrl: CtrlKind, scale: ScaleKind) u32 {
    return switch (field) {
        0, 1, 2 => 32, // 8 bytes * 4
        3 => switch (ctrl) {
            .two_bytes => 8,
            .one_byte => 4,
            .two_bits => 1,
        },
        4 => switch (scale) {
            .stored_f64 => 32,
            .derived_pure => 0,
        },
        else => unreachable,
    };
}

fn evalPartition(assign: [num_fields]u8, num_groups: u8, ctrl: CtrlKind, scale: ScaleKind) PartitionStats {
    var group_size_x4: [num_fields]u32 = @splat(0);
    var group_has_b2: [num_fields]bool = @splat(false);
    var group_has_ctrl: [num_fields]bool = @splat(false);
    var group_has_u64: [num_fields]bool = @splat(false);

    for (0..num_fields) |f| {
        const g = assign[f];
        const sz = fieldSizeX4(f, ctrl, scale);
        if (sz == 0) continue;
        group_size_x4[g] += sz;
        if (sz == 32) group_has_u64[g] = true;
        if ((b2_read_mask & (@as(u5, 1) << @intCast(f))) != 0) group_has_b2[g] = true;
        if (f == 3) group_has_ctrl[g] = true;
    }

    // Align any group that contains an 8-byte scalar to an 8-byte stride (32 quarter-bytes)
    // unless it is a pure byte/sub-byte stream. Wait: unaligned packed structs can avoid
    // trailing pad, so model natural C/Zig ABI struct alignment when u64 + ctrl share a group.
    var total_x4: u32 = 0;
    var hot_x4: u32 = 0;
    var ctrl_scan_x4: u32 = 0;
    var gather_lines: u8 = 0;
    var live_groups: u8 = 0;
    for (0..num_groups) |g| {
        if (group_size_x4[g] == 0) continue;
        live_groups += 1;
        var stride_x4 = group_size_x4[g];
        if (group_has_u64[g] and (stride_x4 % 32) != 0) {
            stride_x4 = ((stride_x4 + 31) / 32) * 32;
        }
        total_x4 += stride_x4;
        if (group_has_b2[g]) {
            gather_lines += 1;
            hot_x4 += stride_x4;
        }
        if (group_has_ctrl[g]) {
            ctrl_scan_x4 += stride_x4;
        }
    }

    return .{
        .groups = live_groups,
        .bytes_x4 = total_x4,
        .b2_gather_lines = gather_lines,
        .b2_hot_bytes_x4 = hot_x4,
        .b1_ctrl_bytes_x4 = ctrl_scan_x4,
    };
}

fn genPartitions(
    pos: usize,
    max_g: u8,
    cur: *[num_fields]u8,
    out: *[52][num_fields]u8,
    out_groups: *[52]u8,
    count: *usize,
) void {
    if (pos == num_fields) {
        out[count.*] = cur.*;
        out_groups[count.*] = max_g;
        count.* += 1;
        return;
    }
    for (0..max_g) |g| {
        cur[pos] = @intCast(g);
        genPartitions(pos + 1, max_g, cur, out, out_groups, count);
    }
    cur[pos] = max_g;
    genPartitions(pos + 1, max_g + 1, cur, out, out_groups, count);
}

test "Bell(5)=52 generic unboxed layouts: exact Pareto frontier on gather lines vs footprint" {
    var parts: [52][num_fields]u8 = undefined;
    var groups: [52]u8 = undefined;
    var cur: [num_fields]u8 = @splat(0);
    var count: usize = 0;
    genPartitions(0, 0, &cur, &parts, &groups, &count);
    try expect(count == 52);

    // Generic compiler regime (scale stored as f64, 1-byte packed ctrl):
    // 1. Minimize total bytes/rec, then B2 gather lines, then B2 hot bytes/rec.
    var min_bytes_x4: u32 = 9999;
    var min_bytes_best_lines: u8 = 99;
    var min_1line_total_x4: u32 = 9999;
    var min_1line_hot_x4: u32 = 9999;

    for (0..count) |i| {
        const s = evalPartition(parts[i], groups[i], .one_byte, .stored_f64);
        if (s.bytes_x4 < min_bytes_x4 or (s.bytes_x4 == min_bytes_x4 and s.b2_gather_lines < min_bytes_best_lines)) {
            min_bytes_x4 = s.bytes_x4;
            min_bytes_best_lines = s.b2_gather_lines;
        }
        if (s.b2_gather_lines == 1) {
            if (s.b2_hot_bytes_x4 < min_1line_hot_x4 or
                (s.b2_hot_bytes_x4 == min_1line_hot_x4 and s.bytes_x4 < min_1line_total_x4))
            {
                min_1line_hot_x4 = s.b2_hot_bytes_x4;
                min_1line_total_x4 = s.bytes_x4;
            }
        }
    }

    // Minimum generic unboxed footprint with 1-byte ctrl and stored f64 scale is 33 B/rec
    // (132 quarter-bytes), achieved by keeping ctrl separate from the 24B {id,weight,bonus}
    // struct (2 gather lines in B2, matching our handwritten reference entry.S!).
    try expect(min_bytes_x4 == 33 * 4);
    try expect(min_bytes_best_lines == 2);

    // Minimum 1-gather-line generic unboxed layout is {id,weight,bonus,ctrl} (32 B padded)
    // + cold scale (8 B) = 40 B/rec total, 32 B/rec B2 hot working set (better than naive
    // 40 B single AoS which drags scale into B2!).
    try expect(min_1line_hot_x4 == 32 * 4);
    try expect(min_1line_total_x4 == 40 * 4);

    // With 2-bit bitset ctrl + stored scale: minimum footprint drops to 32.25 B/rec (129/4).
    var min_2bit_x4: u32 = 9999;
    for (0..count) |i| {
        const s = evalPartition(parts[i], groups[i], .two_bits, .stored_f64);
        if (s.bytes_x4 < min_2bit_x4) min_2bit_x4 = s.bytes_x4;
    }
    try expect(min_2bit_x4 == 129);

    // With derived (0 B) scale + 1-byte ctrl: minimum footprint is 25 B/rec (2 gather lines),
    // and minimum 1-gather-line layout is 32 B/rec (24B + 1B + 7B align pad).
    var min_noscale_x4: u32 = 9999;
    var min_noscale_1line_x4: u32 = 9999;
    for (0..count) |i| {
        const s = evalPartition(parts[i], groups[i], .one_byte, .derived_pure);
        if (s.bytes_x4 < min_noscale_x4) min_noscale_x4 = s.bytes_x4;
        if (s.b2_gather_lines == 1 and s.bytes_x4 < min_noscale_1line_x4) min_noscale_1line_x4 = s.bytes_x4;
    }
    try expect(min_noscale_x4 == 25 * 4);
    try expect(min_noscale_1line_x4 == 32 * 4);
    _ = b1_sel_mask;
}

// Grammar 2: Exact worst-case 4-pass recurrence bounds for 64-bit row packing.
// Over 4 passes, starting from n records:
//   init: id in [1, n + 255], weight in [1, 97], bonus in [0, 3*97 + 31 = 322].
//   Each pass p in 1..4:
//     B1: bonus can stay (delta in [-p, +p]), clear to 0, or become id + [-7p, +11p].
//     B2: weight += [0..63] + [0..31] + p <= 94 + p; id += [0..255] + bonus.
const Range = struct {
    min_id: i128,
    max_id: i128,
    max_w: i128,
    min_b: i128,
    max_b: i128,
};

fn worstCase4Passes(n: i128) Range {
    var r = Range{
        .min_id = 1,
        .max_id = n + 255,
        .max_w = 97,
        .min_b = 0,
        .max_b = 3 * 97 + 31,
    };
    for (1..5) |pass| {
        const p: i128 = @intCast(pass);
        // B1 worst-case bounds on bonus:
        const b_lo = @min(@min(r.min_b - p, 0), r.min_id - 7 * p);
        const b_hi = @max(@max(r.max_b + p, 0), r.max_id + 11 * p);
        r.min_b = b_lo;
        r.max_b = b_hi;
        // B2 worst-case bounds on weight and id:
        r.max_w += 63 + 31 + p;
        r.min_id += r.min_b;
        r.max_id += 255 + r.max_b;
    }
    return r;
}

fn maxSafeN(id_bits: u6, bonus_bits: u6) u64 {
    // Biased unsigned id in [0, 2^id_bits - 1] needs span (max_id - min_id + 1) <= 2^id_bits.
    // Signed two's-complement bonus needs min_b >= -2^(bonus_bits-1) and max_b < 2^(bonus_bits-1).
    const id_cap: i128 = @as(i128, 1) << id_bits;
    const b_hi_cap: i128 = (@as(i128, 1) << (bonus_bits - 1)) - 1;
    const b_lo_cap: i128 = -(@as(i128, 1) << (bonus_bits - 1));

    var lo: u64 = 0;
    var hi: u64 = 1 << 28;
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        const r = worstCase4Passes(mid);
        const id_ok = (r.max_id - r.min_id + 1) <= id_cap;
        const b_ok = r.min_b >= b_lo_cap and r.max_b <= b_hi_cap;
        if (id_ok and b_ok) lo = mid else hi = mid - 1;
    }
    return lo;
}

test "64-bit packed row bit budget: exact optimal split (id_bits, bonus_bits)" {
    // Weight max across 4 passes is 97 + (95+96+97+98) = 483 <= 511 -> 9 bits exact.
    const r0 = worstCase4Passes(262144);
    try expect(r0.max_w == 483);
    try expect(r0.max_w < (1 << 9));

    // Remaining bits in a 64-bit word:
    // Case A: store weight(9) + active(1) + present(1) = 11 bits -> 53 bits for (id, bonus).
    var best53_n: u64 = 0;
    var best53_id: u6 = 0;
    for (10..44) |ib| {
        const id_b: u6 = @intCast(ib);
        const bon_b: u6 = @intCast(53 - ib);
        const cap = maxSafeN(id_b, bon_b);
        if (cap > best53_n) {
            best53_n = cap;
            best53_id = id_b;
        }
    }
    // Optimal 53-bit split is 27 bits id + 26 bits signed bonus (or 26+27? exact search decides!).
    // With 4 passes, max_id ~ 16n while max_b ~ 8n -> id span is 2x bonus span,
    // and signed bonus needs 1 sign bit while biased id does not -> equal width (27/26 vs 26/27)!
    try expect(best53_id == 27 and best53_n >= 4_190_000);

    // Case B: omit active bit (recompute from h, as in Neon full mode): 54 bits for (id, bonus).
    var best54_n: u64 = 0;
    var best54_id: u6 = 0;
    for (10..45) |ib| {
        const id_b: u6 = @intCast(ib);
        const bon_b: u6 = @intCast(54 - ib);
        const cap = maxSafeN(id_b, bon_b);
        if (cap > best54_n) {
            best54_n = cap;
            best54_id = id_b;
        }
    }
    try expect(best54_id == 27 and best54_n >= 8_380_000);
}

// Grammar 3: Stack fast-path threshold vs syscall count over the 10 retained anchors.
const anchors = [_]u64{ 0, 29127, 58254, 87381, 116508, 145635, 174762, 203889, 233016, 262144 };
const small_sizes = [_]u64{ 0, 1, 16, 1024, 4096, 5120, 6144, 32768 };

fn syscallsFor(n: u64, bytes_per_rec: u64, stack_limit: u64) u64 {
    if (n == 0) return 0;
    if (n * bytes_per_rec <= stack_limit) return 0;
    return 2; // mmap + munmap
}

test "stack fast-path frontier under 48 KiB usable stack (64 KiB total limit)" {
    const stack_budget: u64 = 49152; // 48 KiB usable inside 64 KiB limit
    // At 33 B/rec (generic unboxed), n=1024 uses 33,792 B <= 48 KiB -> 0 syscalls!
    // At 8 B/rec (packed), n=6144 uses 49,152 B <= 48 KiB -> 0 syscalls!
    try expect(syscallsFor(1024, 33, stack_budget) == 0);
    try expect(syscallsFor(1024, 40, stack_budget) == 0);
    try expect(syscallsFor(4096, 8, stack_budget) == 0);
    try expect(syscallsFor(6144, 8, stack_budget) == 0);
    try expect(syscallsFor(32768, 8, stack_budget) == 2);

    // All 9 non-zero large retained anchors exceed 64 KiB even at 3.19 B/rec (min 92 KiB > 64 KiB),
    // proving a universal lower bound of >= 2 memory syscalls (acquire + release) on all 9 large anchors!
    var large_min_calls: u64 = 0;
    for (anchors[1..]) |n| {
        try expect(n * 3 > 65536);
        large_min_calls += syscallsFor(n, 8, stack_budget);
    }
    try expect(large_min_calls == 18);
    _ = small_sizes;
}
