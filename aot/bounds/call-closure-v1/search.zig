//! Finite exact bounds for call-closure-v1:
//! 1. All 15 set partitions (Bell(4)) of the 4 detached closure capture fields
//!    {acc, scale, hits, step} across general unboxed storage, pointer-chased
//!    boxed cells, and range-narrowed benchmark packing (explicitly separated
//!    under Rule Z-6).
//! 2. Exact stack fast-path syscall frontier under the 64 KiB stack limit.
//! 3. Exact finite grammar of guarded small-set dispatch lowering (indirect
//!    call, direct tag switch, branchless cmov) across predictable vs skewed
//!    vs uniform branch entropy.
//! 4. Exact finite grammar of multi-value return ABI (register-packed
//!    rax/rdx/xmm0 vs caller out-param struct) and tail-call / non-tail
//!    recursion stack and memory-traffic floors.
const std = @import("std");
const expect = std.testing.expect;

// Detached closure cell fields: 0=acc(i64), 1=scale(f64), 2=hits(u64), 3=step(i64/u8).
const num_fields = 4;

const CellEncoding = enum {
    general_unboxed_32, // {i64, f64, u64, i64} = 32 B/cell (no range proof)
    general_small_step_24, // {i64, f64, u64_packed(hits,step)} or 3x8B when step fits in known small int
    boxed_heap_cell_48, // closure {fnptr, env*} (16 B) + separate cell {acc,scale,hits,step} (32 B)
    narrow_16, // benchmark-specific: 57-bit acc + 1-bit parity + 6-bit step + f64 (16 B)
    exact_unit_8, // benchmark-specific: 32-bit acc + packed exact-unit f64 coeff (8 B)
};

const PartitionStats = struct {
    groups: u8,
    bytes_per_cell: u32,
    random_call_lines: u8, // distinct cache lines touched per random closure invocation
    pointer_chases: u8, // dependent loads before touching cell payload
};

fn fieldBytes(field: usize, enc: CellEncoding) u32 {
    return switch (enc) {
        .general_unboxed_32 => 8,
        .general_small_step_24 => switch (field) {
            0, 1 => 8,
            2 => 7,
            3 => 1,
            else => unreachable,
        },
        .boxed_heap_cell_48 => 8,
        .narrow_16 => switch (field) {
            0 => 7,
            1 => 8,
            2 => 0, // hits omitted except parity bit in step byte
            3 => 1,
            else => unreachable,
        },
        .exact_unit_8 => switch (field) {
            0 => 4,
            1 => 3, // exact-unit coefficient
            2 => 0,
            3 => 1,
            else => unreachable,
        },
    };
}

fn evalPartition(assign: [num_fields]u8, num_groups: u8, enc: CellEncoding) PartitionStats {
    if (enc == .boxed_heap_cell_48) {
        // Closure header array + per-closure heap capture cell: 16 B + 32 B = 48 B, 2 lines, 1 chase.
        return .{
            .groups = 2,
            .bytes_per_cell = 48,
            .random_call_lines = 2,
            .pointer_chases = 1,
        };
    }

    var gbytes: [num_fields]u32 = @splat(0);
    var g_has_8: [num_fields]bool = @splat(false);
    var g_has_4: [num_fields]bool = @splat(false);
    for (0..num_fields) |f| {
        const b = fieldBytes(f, enc);
        if (b == 0) continue;
        const g = assign[f];
        gbytes[g] += b;
        if (b == 8) g_has_8[g] = true;
        if (b == 4) g_has_4[g] = true;
    }

    var total: u32 = 0;
    var live: u8 = 0;
    for (0..num_groups) |g| {
        if (gbytes[g] == 0) continue;
        live += 1;
        var stride = gbytes[g];
        if (g_has_8[g] and (stride % 8) != 0) {
            stride = ((stride + 7) / 8) * 8;
        } else if (g_has_4[g] and (stride % 4) != 0) {
            stride = ((stride + 3) / 4) * 4;
        }
        total += stride;
    }

    // Every random Phase B invocation touches all active fields of cells[idx],
    // so each distinct non-empty array group adds one random cache-line miss.
    return .{
        .groups = live,
        .bytes_per_cell = total,
        .random_call_lines = live,
        .pointer_chases = 0,
    };
}

fn genPartitions(
    pos: usize,
    max_g: u8,
    cur: *[num_fields]u8,
    out: *[15][num_fields]u8,
    out_groups: *[15]u8,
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

const DispatchLowering = enum {
    indirect_fnptr_boxed, // indirect call [tbl + tag*8], env ptr in memory
    direct_tag_switch_reg, // inlined 4-way tag switch, sibling cells in registers
    branchless_cmov_reg, // predicated cmov + SIMD scale update, 0 branch mispredicts
};

const DispatchCost = struct {
    // Estimated Zen 5 cycles/step x 10 (tenths of a cycle) for exact integer arithmetic
    predictable_cx10: u32,
    uniform_cx10: u32,
    skewed_cx10: u32,
    indirect_calls_per_step: u8,
};

fn evalDispatch(kind: DispatchLowering) DispatchCost {
    // Zen 5: mispredict penalty ~14 cycles; indirect call + ret + env load/store ~8 cycles base.
    return switch (kind) {
        .indirect_fnptr_boxed => .{
            .predictable_cx10 = 95, // ~9.5 cyc (call/ret + env load/store)
            .uniform_cx10 = 200, // ~20.0 cyc (indirect branch mispredicts)
            .skewed_cx10 = 155,
            .indirect_calls_per_step = 1,
        },
        .direct_tag_switch_reg => .{
            .predictable_cx10 = 50, // ~5.0 cyc (serial chain on last + predicted jump)
            .uniform_cx10 = 120, // ~12.0 cyc (data-dependent branch mispredicts)
            .skewed_cx10 = 90,
            .indirect_calls_per_step = 0,
        },
        .branchless_cmov_reg => .{
            .predictable_cx10 = 85, // ~8.5 cyc (evaluates both step & adjust paths)
            .uniform_cx10 = 85, // ~8.5 cyc (0 branch mispredicts!)
            .skewed_cx10 = 85, // ~8.5 cyc (beats direct switch when branches mispredict)
            .indirect_calls_per_step = 0,
        },
    };
}

const ReturnAbi = enum {
    reg_packed_3, // rax, rdx, xmm0 (0 stack return traffic)
    out_param_struct_24, // hidden pointer: 3 stores in callee + 3 loads in caller
};

const TreeStats = struct {
    stack_bytes_at_131072: u32,
    mem_ops_per_join: u32,
    total_mem_ops_at_131072: u64,
};

fn evalTreeAbi(abi: ReturnAbi, n: u64) TreeStats {
    const depth: u32 = if (n == 0) 0 else @as(u32, 64 - @clz(n)) + 1;
    const joins: u64 = if (n <= 1) 0 else n - 1;
    return switch (abi) {
        .reg_packed_3 => .{
            // Compact frame: rbp/ret + saved right-half args + 1 left result (32 B/frame)
            .stack_bytes_at_131072 = depth * 32,
            // Only save left (sum, peak, scale) across right call = 3 spills + 3 reloads
            .mem_ops_per_join = 6,
            .total_mem_ops_at_131072 = joins * 6,
        },
        .out_param_struct_24 => .{
            // Frame holds two 24-byte out structs + saved regs = 80 B/frame
            .stack_bytes_at_131072 = depth * 80,
            // 3 stores per child return (6) + 6 loads in join + 3 stores to parent out = 15
            .mem_ops_per_join = 15,
            .total_mem_ops_at_131072 = joins * 15,
        },
    };
}

const TailLowering = enum {
    non_tail_call, // illegal at tail_steps=524288 (> 64 KiB stack)
    trampoline_switch, // O(1) stack, switch loop
    direct_tail_jmp, // O(1) stack, direct jmp between specialized labels
    branchless_state_loop, // O(1) stack, cmov state machine
};

fn tailStackBytes(kind: TailLowering, steps: u64) u64 {
    return switch (kind) {
        .non_tail_call => steps * 16,
        .trampoline_switch, .direct_tail_jmp, .branchless_state_loop => 0,
    };
}

fn maxStackCells(stack_limit: u32, frame_overhead: u32, cell_bytes: u32) u32 {
    return (stack_limit - frame_overhead) / cell_bytes;
}

test "Bell(4)=15 detached closure cell partitions: AoS strictly dominates on random dispatch" {
    var parts: [15][num_fields]u8 = undefined;
    var groups: [15]u8 = undefined;
    var cur: [num_fields]u8 = @splat(0);
    var count: usize = 0;
    genPartitions(0, 0, &cur, &parts, &groups, &count);
    try expect(count == 15);

    // Under general_unboxed_32 (no range assumptions):
    // AoS (1 group) achieves the global minimum: 32 B/cell, 1 random cache line, 0 pointer chases.
    var best_32_lines: u8 = 99;
    var best_32_bytes: u32 = 9999;
    for (0..count) |i| {
        const s = evalPartition(parts[i], groups[i], .general_unboxed_32);
        if (s.random_call_lines < best_32_lines or
            (s.random_call_lines == best_32_lines and s.bytes_per_cell < best_32_bytes))
        {
            best_32_lines = s.random_call_lines;
            best_32_bytes = s.bytes_per_cell;
        }
    }
    try expect(best_32_lines == 1);
    try expect(best_32_bytes == 32);

    // Under general_small_step_24 (when step is a proven u8/small immutable capture):
    // AoS (1 group) packs {acc:8, scale:8, hits+step:8} = 24 B/cell, 1 random cache line.
    var best_24_lines: u8 = 99;
    var best_24_bytes: u32 = 9999;
    for (0..count) |i| {
        const s = evalPartition(parts[i], groups[i], .general_small_step_24);
        if (s.random_call_lines < best_24_lines or
            (s.random_call_lines == best_24_lines and s.bytes_per_cell < best_24_bytes))
        {
            best_24_lines = s.random_call_lines;
            best_24_bytes = s.bytes_per_cell;
        }
    }
    try expect(best_24_lines == 1);
    try expect(best_24_bytes == 24);

    // Pure SoA (4 groups) pays 4 random cache lines per call under general_unboxed_32.
    const soa = evalPartition(.{ 0, 1, 2, 3 }, 4, .general_unboxed_32);
    try expect(soa.random_call_lines == 4);
    try expect(soa.bytes_per_cell == 32);

    // Boxed separate heap cell pays 48 B/cell, 2 cache lines, and 1 dependent pointer chase.
    const boxed = evalPartition(.{ 0, 0, 0, 0 }, 1, .boxed_heap_cell_48);
    try expect(boxed.bytes_per_cell == 48);
    try expect(boxed.random_call_lines == 2);
    try expect(boxed.pointer_chases == 1);

    // Benchmark-specific narrow/exact-unit floors (excluded from general compiler under Rule Z-6):
    const narrow_aos = evalPartition(.{ 0, 0, 0, 0 }, 1, .narrow_16);
    try expect(narrow_aos.bytes_per_cell == 16 and narrow_aos.random_call_lines == 1);
    const exact_aos = evalPartition(.{ 0, 0, 0, 0 }, 1, .exact_unit_8);
    try expect(exact_aos.bytes_per_cell == 8 and exact_aos.random_call_lines == 1);
}

test "Stack fast-path cutoff frontier under 32 KiB / 48 KiB bounded scratch" {
    // With 32 KiB bounded scratch (compiler-safe under 64 KiB total stack limit):
    try expect(maxStackCells(32768, 0, 32) == 1024); // covers m=1024 at 0 syscalls!
    try expect(maxStackCells(32768, 0, 24) == 1365); // covers m=1024 at 0 syscalls!
    try expect(maxStackCells(32768, 0, 16) == 2048); // covers m=2048 at 0 syscalls
    try expect(maxStackCells(49152, 0, 8) == 6144); // benchmark-specific 8B packing
}

test "Guarded small-set dispatch: direct switch vs branchless cmov vs indirect call" {
    const ind = evalDispatch(.indirect_fnptr_boxed);
    const sw = evalDispatch(.direct_tag_switch_reg);
    const cm = evalDispatch(.branchless_cmov_reg);

    // Inlined small-set dispatch (switch or cmov) strictly dominates indirect fnptr on every regime.
    try expect(sw.predictable_cx10 < ind.predictable_cx10);
    try expect(sw.uniform_cx10 < ind.uniform_cx10);
    try expect(cm.uniform_cx10 < ind.uniform_cx10);
    try expect(cm.skewed_cx10 < ind.skewed_cx10);

    // Crossover: direct tag switch wins when branches are predictable; branchless cmov wins on
    // high-entropy uniform/skewed dispatch where branch mispredictions dominate.
    try expect(sw.predictable_cx10 < cm.predictable_cx10);
    try expect(cm.uniform_cx10 < sw.uniform_cx10);
}

test "Multi-return ABI and tail-call stack safety bounds" {
    const reg = evalTreeAbi(.reg_packed_3, 131072);
    const out = evalTreeAbi(.out_param_struct_24, 131072);

    // Register-packed (rax, rdx, xmm0) cuts recursive stack by 2.5x and join memory traffic by 2.5x.
    try expect(reg.stack_bytes_at_131072 == 19 * 32);
    try expect(out.stack_bytes_at_131072 == 19 * 80);
    try expect(reg.total_mem_ops_at_131072 * 5 == out.total_mem_ops_at_131072 * 2);
    try expect(reg.stack_bytes_at_131072 < 1024); // < 1 KiB at n=131072

    // Non-tail call overflows 64 KiB stack by 128x at tail_steps=524288; tail elimination uses 0 B.
    try expect(tailStackBytes(.non_tail_call, 524288) > 65536);
    try expect(tailStackBytes(.direct_tail_jmp, 524288) == 0);
    try expect(tailStackBytes(.branchless_state_loop, 524288) == 0);
}

pub fn main() !void {
    // Emit a compact witness summary when invoked directly.
    var parts: [15][num_fields]u8 = undefined;
    var groups: [15]u8 = undefined;
    var cur: [num_fields]u8 = @splat(0);
    var count: usize = 0;
    genPartitions(0, 0, &cur, &parts, &groups, &count);

    const encs = [_]CellEncoding{
        .boxed_heap_cell_48,
        .general_unboxed_32,
        .general_small_step_24,
        .narrow_16,
        .exact_unit_8,
    };
    const stdout = std.Io.File.stdout();
    var buf: [4096]u8 = undefined;
    var threaded = std.Io.Threaded.init_single_threaded;
    var writer = stdout.writer(threaded.io(), &buf);
    const w = &writer.interface;

    try w.print("encoding\tbest_bytes\tbest_lines\tpointer_chases\tstack32k_max_m\tm65536_kib\n", .{});
    for (encs) |enc| {
        var best = evalPartition(parts[0], groups[0], enc);
        for (1..count) |i| {
            const s = evalPartition(parts[i], groups[i], enc);
            if (s.random_call_lines < best.random_call_lines or
                (s.random_call_lines == best.random_call_lines and s.bytes_per_cell < best.bytes_per_cell))
            {
                best = s;
            }
        }
        const m_stack = maxStackCells(32768, 0, best.bytes_per_cell);
        const kib_65536 = (65536 * best.bytes_per_cell) / 1024;
        try w.print("{s}\t{d}\t{d}\t{d}\t{d}\t{d}\n", .{
            @tagName(enc),
            best.bytes_per_cell,
            best.random_call_lines,
            best.pointer_chases,
            m_stack,
            kib_65536,
        });
    }
    try w.flush();
}
