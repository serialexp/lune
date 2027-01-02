//! Stratum 6g: General 4-Wide AVX2 DAG Loop Vectorizer (G1, G2a, G3, G5).
//!
//! Zero direct `x64.zig` import; emits all 256-bit VEX ops through `u_avx2.zig` (Stratum 5).
//! Consumes `plan.VecLoopPlan` verified by `u_plan.Plan.verify()`:
//!   * Runs right AFTER `for_prep` (so zero-trip loops and numeric-for errors are already handled).
//!   * Allocates 16-byte-aligned stack scratch ONLY on the guarded fast path (`vmovdqu` for all stack spills).
//!   * Pass 1 (ZERO mutations): validates all invariant tags, closed-record schemas/fields, divisors
//!     (`|d| >= 2` and `d != INT64_MIN`), reduction accumulator tags, array kinds (`.dense_i64`,
//!     `.dense_f64`, `.boxed9`), `.boxed9` flags (`FLAG_TRACK_BORDER | FLAG_OWNS_CHILDREN == 0`),
//!     read/write bounds, and exact G3 runtime `TableHdr*` alias/overlap guards.
//!   * Pass 2: pre-reserves write arrays (`dense_reserve`) and initializes 32-byte reciprocal slots (`recip_store_rt`).
//!   * Main 4-wide AVX2 loop: checks `.boxed9` 4-byte tags before side effects (mid-loop bailout to scalar),
//!     evaluates the DAG with a 6-slot `ymm0..ymm5` register cache, pairs `int_fdiv`/`int_fmod` via
//!     `vec_fdiv_mod_rt`, preserves strict non-FMA IEEE-754 & quiet ordered `vcmppd`+`vblendvpd` NaN/`-0.0`
//!     semantics, and folds `f64` reductions strictly left-to-right (`emitOrderedSumFoldF64`).
//!   * Epilogue: folds `ymm8..ymm11`, monotonically updates written `Tbl.LEN_OR_MASK`, executes `vzeroupper`,
//!     restores `rsp`, updates `R[for_base]`/`R[for_base + 3]`, and either jumps to `after_loop_lbl` or
//!     falls cleanly into the scalar loop for the `0..3` tail / mid-loop bailout.

const std = @import("std");
const cfg = @import("u_cfg.zig");
const layout = @import("u_layout.zig");
const plan = @import("u_plan.zig");
const cache = @import("u_cache.zig");
const avx2 = @import("u_avx2.zig");

const CheckedAsm = cache.CheckedAsm;
const Reg = cache.Reg;
const Label = cache.Label;
const Tbl = layout.Tbl;

const off_inv_vals: i32 = 0; // max_vec_invs * 8 = 256
const off_arr_hdrs: i32 = off_inv_vals + @as(i32, plan.max_vec_invs) * 8;
const off_arr_data: i32 = off_arr_hdrs + @as(i32, plan.max_vec_arrs) * 8;
const off_arr_aux: i32 = off_arr_data + @as(i32, plan.max_vec_arrs) * 8;
const off_div_recips: i32 = off_arr_aux + @as(i32, plan.max_vec_arrs) * 8;
const off_limit: i32 = off_div_recips + @as(i32, plan.max_vec_divs) * 32;
const off_vec_limit: i32 = off_limit + 8;
const off_init: i32 = off_vec_limit + 8;
const off_saved_mod_ymm: i32 = off_init + 16; // 32-byte aligned
const off_tmp_ymm: i32 = off_saved_mod_ymm + 32; // 8 * 32 = 256 bytes
const off_const_ymms: i32 = off_tmp_ymm + 256; // 8 * 32 = 256 bytes
const off_node_spills: i32 = off_const_ymms + 256;
const off_extra_accs: i32 = off_node_spills + @as(i32, plan.max_vec_nodes) * 32;
const scratch_bytes: i32 = off_extra_accs + 128; // 32-byte aligned

const VecConstKind = enum(u3) {
    one = 0,
    abs_mask = 1,
    neg_mask = 2,
    min_norm = 3,
    min_pow36 = 4,
    hi_neg1 = 5,
    lo_neg24 = 6,
    hi_neg24 = 7,

    fn bits(self: VecConstKind) u64 {
        return switch (self) {
            .one => @bitCast(@as(f64, 1.0)),
            .abs_mask => 0x7fff_ffff_ffff_ffff,
            .neg_mask => 0x8000_0000_0000_0000,
            .min_norm => 0x0010_0000_0000_0000, // 2^-1022 (smallest positive normal f64)
            .min_pow36 => 0x3870_0000_0000_0000, // 2^-120 (biased exp 903; (2^-120)^6 = 2^-720 normal)
            .hi_neg1 => 0x7fd0_0000_0000_0000, // 2^1022 (|x| < 2^1022 => e <= 2044, 1/x normal)
            .lo_neg24 => 0x3c30_0000_0000_0000, // 2^-60 (biased exp 963)
            .hi_neg24 => 0x43b0_0000_0000_0000, // 2^60 (biased exp 1083)
        };
    }
};

const POW_G_POS_HALF: u8 = 1 << 0;
const POW_G_P2: u8 = 1 << 1;
const POW_G_P36: u8 = 1 << 2;
const POW_G_NEG1: u8 = 1 << 3;
const POW_G_NEG24: u8 = 1 << 4;

const cache_xmms = [6]Reg{
    cache.xmm0,
    cache.xmm1,
    cache.xmm2,
    cache.xmm3,
    cache.xmm4,
    cache.xmm5,
};

const acc_xmms = [4]Reg{
    cache.xmm8,
    cache.xmm9,
    cache.xmm10,
    cache.xmm11,
};

fn loadVecConst(a: *CheckedAsm, pinned: [8]?Reg, ck: VecConstKind, scratch: Reg) !Reg {
    const ci = @backingInt(ck);
    if (pinned[ci]) |pr| return pr;
    try avx2.vmovdquLoad(a, scratch, .rsp, off_const_ymms + @as(i32, @intCast(ci)) * 32);
    return scratch;
}

fn slotBit(r: Reg) u8 {
    for (cache_xmms, 0..) |x, i| {
        if (x == r) return @as(u8, 1) << @intCast(i);
    }
    return 0;
}

const VecRegAlloc = struct {
    slots: [6]?u8 = @splat(null),
    pinned_reg: [plan.max_vec_nodes]?Reg = @splat(null),
    spilled: [plan.max_vec_nodes]bool = @splat(false),
    last_use: [plan.max_vec_nodes]u16 = @splat(0),
    next_evict: u8 = 0,

    fn spillSlot(self: *VecRegAlloc, a: *CheckedAsm, s: usize, cur_step: u16) !void {
        if (self.slots[s]) |old_ni| {
            if (!self.spilled[old_ni] and self.last_use[old_ni] >= cur_step) {
                try avx2.vmovdquStore(a, .rsp, off_node_spills + @as(i32, old_ni) * 32, cache_xmms[s]);
                self.spilled[old_ni] = true;
            }
            self.slots[s] = null;
        }
    }

    fn pickSlot(self: *VecRegAlloc, a: *CheckedAsm, cur_step: u16, pin_mask: u8) !usize {
        // 1. Prefer empty slot
        for (0..6) |s| {
            if ((pin_mask & (@as(u8, 1) << @intCast(s))) != 0) continue;
            if (self.slots[s] == null) return s;
        }
        // 2. Prefer dead slot (last_use < cur_step)
        for (0..6) |s| {
            if ((pin_mask & (@as(u8, 1) << @intCast(s))) != 0) continue;
            if (self.slots[s]) |old_ni| {
                if (self.last_use[old_ni] < cur_step) {
                    self.slots[s] = null;
                    return s;
                }
            }
        }
        // 3. Prefer already-spilled live slot
        for (0..6) |s| {
            if ((pin_mask & (@as(u8, 1) << @intCast(s))) != 0) continue;
            if (self.slots[s]) |old_ni| {
                if (self.spilled[old_ni]) {
                    self.slots[s] = null;
                    return s;
                }
            }
        }
        // 4. Round-robin spill an unpinned live slot
        var tries: usize = 0;
        while (tries < 6) : (tries += 1) {
            const s: usize = (self.next_evict + tries) % 6;
            if ((pin_mask & (@as(u8, 1) << @intCast(s))) != 0) continue;
            self.next_evict = @intCast((s + 1) % 6);
            try self.spillSlot(a, s, cur_step);
            return s;
        }
        try self.spillSlot(a, 0, cur_step);
        return 0;
    }

    fn getNode(self: *VecRegAlloc, a: *CheckedAsm, ni: u8, cur_step: u16, pin_mask: u8) !Reg {
        if (self.pinned_reg[ni]) |pr| return pr;
        for (0..6) |s| {
            if (self.slots[s] == ni) return cache_xmms[s];
        }
        const s = try self.pickSlot(a, cur_step, pin_mask);
        try avx2.vmovdquLoad(a, cache_xmms[s], .rsp, off_node_spills + @as(i32, ni) * 32);
        self.slots[s] = ni;
        return cache_xmms[s];
    }

    fn allocDst(self: *VecRegAlloc, a: *CheckedAsm, ni: u8, cur_step: u16, pin_mask: u8) !Reg {
        const s = try self.pickSlot(a, cur_step, pin_mask);
        self.slots[s] = ni;
        return cache_xmms[s];
    }

    fn spillAll(self: *VecRegAlloc, a: *CheckedAsm, cur_step: u16) !void {
        for (0..6) |s| {
            try self.spillSlot(a, s, cur_step);
        }
    }
};

fn computeLastUses(vp: *const plan.VecLoopPlan) [plan.max_vec_nodes]u16 {
    var lu: [plan.max_vec_nodes]u16 = @splat(0);
    const mark = struct {
        fn set(arr: *[plan.max_vec_nodes]u16, ni: u8, step: u16) void {
            if (step > arr[ni]) arr[ni] = step;
        }
    }.set;

    for (vp.nodes[0..vp.node_count], 0..) |nd, ni_u| {
        const step: u16 = @intCast(ni_u);
        switch (nd.op) {
            .ind_var, .inv, .arr_load => {},
            .int_add => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_sub => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_mul => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_neg, .int_abs => |a_ni| mark(&lu, a_ni, step),
            .int_min => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_max => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_select => |o| {
                mark(&lu, o.cl, step);
                mark(&lu, o.cr, step);
                mark(&lu, o.vt, step);
                mark(&lu, o.vf, step);
            },
            .int_band => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_bor => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_bxor => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .int_shl_k => |o| mark(&lu, o.a, step),
            .int_shr_k => |o| mark(&lu, o.a, step),
            .int_fdiv => |o| mark(&lu, o.a, step),
            .int_fmod => |o| mark(&lu, o.a, step),
            .fp_add => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .fp_sub => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .fp_mul => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .fp_div => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .fp_floordiv => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .fp_neg, .fp_abs, .fp_floor, .fp_ceil, .fp_sqrt, .fp_pow_half, .fp_pow_neghalf, .fp_pow_neg1, .fp_pow_neg2, .fp_pow_neg3, .fp_pow_neg4, .fp_pow2, .fp_pow3, .fp_pow4, .fp_pow5, .fp_pow6 => |a_ni| mark(&lu, a_ni, step),
            .fp_min => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .fp_max => |o| {
                mark(&lu, o.a, step);
                mark(&lu, o.b, step);
            },
            .fp_select => |o| {
                mark(&lu, o.cl, step);
                mark(&lu, o.cr, step);
                mark(&lu, o.vt, step);
                mark(&lu, o.vf, step);
            },
            .int_to_f64 => |a_ni| mark(&lu, a_ni, step),
        }
    }
    const base_store: u16 = vp.node_count;
    for (vp.stores[0..vp.store_count], 0..) |st, si| {
        mark(&lu, st.val, base_store + @as(u16, @intCast(si)));
    }
    const base_red: u16 = base_store + vp.store_count;
    for (vp.reduces[0..vp.reduce_count], 0..) |rd, ri| {
        for (rd.vals[0..rd.val_count]) |v_ni| {
            mark(&lu, v_ni, base_red + @as(u16, @intCast(ri)));
        }
    }
    return lu;
}

/// Emits a guarded 4-wide AVX2 fast path right AFTER `for_prep` (before `pc_hoist_pre` / `header_pc`).
pub fn emitGuardedVecLoop(
    a: *CheckedAsm,
    f: *const cfg.FuncCfg,
    fl: *const layout.FuncLayout,
    vp: *const plan.VecLoopPlan,
    rtl: *const cache.RtLabels,
    for_base_reg: u16,
    after_loop_lbl: Label,
) !void {
    try a.flushAll();
    const fallback_no_frame = try a.label();
    const bail_frame = try a.label();

    // 0. Cheap pre-frame guard: init, limit, step are ints, step == 1, count >= 4, in-bounds index window.
    try cache.loadReg(a, f, fl, for_base_reg, .r8, .rax); // init
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, fallback_no_frame);
    try cache.loadReg(a, f, fl, for_base_reg + 1, .r9, .rax); // limit
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, fallback_no_frame);
    try cache.loadReg(a, f, fl, for_base_reg + 2, .rcx, .rax); // step
    try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
    try a.jcc(.ne, fallback_no_frame);
    try a.cmpRegImm32(.rcx, 1);
    try a.jcc(.ne, fallback_no_frame);

    const max_limit: i64 = @as(i64, 1 << 30) - @max(@as(i64, 0), @as(i64, vp.max_index_off));
    try a.movRegImm64(.rax, max_limit);
    try a.cmpRegReg(.r9, .rax);
    try a.jcc(.g, fallback_no_frame);

    if (vp.has_nil_fallback_read) {
        // `a[i - 1] or default` fast path requires `init == 1`, `limit >= 4`, and offsets within [-1, 1].
        if (vp.min_index_off < -1 or vp.max_index_off > 1) {
            try a.jmp(fallback_no_frame);
        }
        try a.cmpRegImm32(.r8, 1);
        try a.jcc(.ne, fallback_no_frame);
        try a.cmpRegImm32(.r9, 4);
        try a.jcc(.l, fallback_no_frame);
    } else {
        // Check `init >= 1 - min_index_off` and `limit >= 4 - min_index_off` BEFORE any arithmetic
        // so `init = INT64_MIN` or `limit = INT64_MIN` can never wrap in `init + min_index_off` or `limit - 3`.
        const min_init: i64 = @as(i64, 1) - @as(i64, vp.min_index_off);
        const min_limit: i64 = min_init + 3;
        try a.movRegImm64(.rax, min_init);
        try a.cmpRegReg(.r8, .rax);
        try a.jcc(.l, fallback_no_frame);
        try a.movRegImm64(.rax, min_limit);
        try a.cmpRegReg(.r9, .rax);
        try a.jcc(.l, fallback_no_frame);
        // `limit - 3 >= init` (overflow-free because `min_limit <= limit <= max_limit`).
        try a.movRegReg(.rax, .r9);
        try a.subRegImm32(.rax, 3);
        try a.cmpRegReg(.rax, .r8);
        try a.jcc(.l, fallback_no_frame);
    }

    // Allocate 16-byte-aligned stack scratch ONLY inside guarded fast path.
    try a.subRegImm32(.rsp, scratch_bytes);
    try a.movMemReg(.rsp, off_limit, .r9);
    try a.movMemReg(.rsp, off_init, .r8);
    try a.movRegReg(.r14, .r9);
    try a.subRegImm32(.r14, 3);
    try a.movMemReg(.rsp, off_vec_limit, .r14);
    try a.movRegReg(.rbx, .r8); // rbx = init

    // === Pass 1: Read-only guards (ZERO mutations before all guards pass!) ===

    // 1a. Resolve & validate all loop-invariant scalars / record fields / upvals.
    for (vp.invs[0..vp.inv_count], 0..) |inv, ii| {
        const want_tag: u32 = if (inv.kind == .float64) @backingInt(cfg.ValTag.float) else @backingInt(cfg.ValTag.int);
        switch (inv.src) {
            .reg => |r| {
                try cache.loadReg(a, f, fl, r, .rax, .rdx);
                try a.cmpRegImm32(.rdx, @intCast(want_tag));
                try a.jcc(.ne, bail_frame);
                try a.movMemReg(.rsp, off_inv_vals + @as(i32, @intCast(ii)) * 8, .rax);
            },
            .const_i64 => |k| {
                try a.movRegImm64(.rax, k);
                try a.movMemReg(.rsp, off_inv_vals + @as(i32, @intCast(ii)) * 8, .rax);
            },
            .const_f64 => |bits| {
                try a.movRegImm64(.rax, @bitCast(bits));
                try a.movMemReg(.rsp, off_inv_vals + @as(i32, @intCast(ii)) * 8, .rax);
            },
            .upval => |uid| {
                try a.movRegMem(.rcx, .rbp, layout.FrameHdr.CLOSURE_ENV);
                try a.movRegMem(.rcx, .rcx, layout.ClosureObj.cellOff(uid));
                try a.movRegMem(.rax, .rcx, 0);
                try a.movRegMem(.rdx, .rcx, 8);
                try a.cmpRegImm32(.rdx, @intCast(want_tag));
                try a.jcc(.ne, bail_frame);
                try a.movMemReg(.rsp, off_inv_vals + @as(i32, @intCast(ii)) * 8, .rax);
            },
            .record_field => |rf| {
                try cache.loadReg(a, f, fl, rf.tbl_reg, .rdi, .rdx);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
                try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.record));
                try a.jcc(.ne, bail_frame);
                try a.movRegMem32(.rax, .rdi, Tbl.SCHEMA_ID);
                try a.cmpRegImm32(.rax, @intCast(rf.schema_id));
                try a.jcc(.ne, bail_frame);
                try a.movRegMem(.rax, .rdi, Tbl.recFieldPayloadOff(rf.field_idx));
                try a.movRegMem(.rdx, .rdi, Tbl.recFieldTagOff(rf.field_idx));
                try a.cmpRegImm32(.rdx, @intCast(want_tag));
                try a.jcc(.ne, bail_frame);
                try a.movMemReg(.rsp, off_inv_vals + @as(i32, @intCast(ii)) * 8, .rax);
            },
            .tbl_const_elem => |te| {
                try cache.loadReg(a, f, fl, te.tbl_reg, .rdi, .rdx);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
                try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(te.kind));
                try a.jcc(.ne, bail_frame);
                try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
                try a.cmpRegImm32(.rax, @intCast(te.idx));
                try a.jcc(.l, bail_frame);
                try a.movRegMem(.rdi, .rdi, Tbl.DATA_PTR);
                try a.movRegMem(.rax, .rdi, @as(i32, @intCast(te.idx - 1)) * 8);
                try a.movMemReg(.rsp, off_inv_vals + @as(i32, @intCast(ii)) * 8, .rax);
            },
        }
    }

    // 1b. Validate all integer divisors (`|d| >= 2` and `d != INT64_MIN`; `d == 0` bails to scalar to throw exact Lua error!).
    for (vp.divs[0..vp.div_count]) |dv| {
        try a.movRegMem(.rax, .rsp, off_inv_vals + @as(i32, dv.inv_idx) * 8);
        try a.leaRegMem(.rcx, .rax, 1);
        try a.cmpRegImm32(.rcx, 2);
        try a.jcc(.be, bail_frame); // catches d = -1, 0, 1
        try a.movRegImm64(.rdx, std.math.minInt(i64));
        try a.cmpRegReg(.rax, .rdx);
        try a.jcc(.e, bail_frame); // catches d = INT64_MIN
    }

    // 1c. Validate reduction accumulator tags (guards speculative `{int, float}` accumulators before any mutation).
    for (vp.reduces[0..vp.reduce_count]) |red| {
        try cache.loadReg(a, f, fl, red.acc_reg, .rax, .rdx);
        if (red.kind == .f64_ordered_add and red.allow_int_entry) {
            const tag_ok = try a.label();
            try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
            try a.jcc(.e, tag_ok);
            try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.int));
            try a.jcc(.ne, bail_frame);
            try a.bindRawLabel(tag_ok);
        } else {
            const want_tag: i32 = if (red.kind == .f64_ordered_add) @backingInt(cfg.ValTag.float) else @backingInt(cfg.ValTag.int);
            try a.cmpRegImm32(.rdx, want_tag);
            try a.jcc(.ne, bail_frame);
        }
    }

    // 1d. Validate all array tables (tag, kind, flags, read bounds, write gap-free check).
    try a.movRegMem(.r9, .rsp, off_limit);
    for (vp.arrs[0..vp.arr_count], 0..) |arr, ai| {
        switch (arr.src) {
            .reg => |ar| {
                try cache.loadReg(a, f, fl, ar, .rdi, .rax);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
            },
            .upval => |uid| {
                try a.movRegMem(.rcx, .rbp, layout.FrameHdr.CLOSURE_ENV);
                try a.movRegMem(.rcx, .rcx, layout.ClosureObj.cellOff(uid));
                try a.movRegMem(.rdi, .rcx, 0);
                try a.movRegMem(.rax, .rcx, 8);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
            },
            .record_field => |rf| {
                try cache.loadReg(a, f, fl, rf.tbl_reg, .rdi, .rax);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
                try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.record));
                try a.jcc(.ne, bail_frame);
                try a.movRegMem32(.rax, .rdi, Tbl.SCHEMA_ID);
                try a.cmpRegImm32(.rax, @intCast(rf.schema_id));
                try a.jcc(.ne, bail_frame);
                try a.movRegMem(.rax, .rdi, Tbl.recFieldTagOff(rf.field_idx));
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
                try a.movRegMem(.rdi, .rdi, Tbl.recFieldPayloadOff(rf.field_idx));
            },
            .tbl_row => |tr| {
                try cache.loadReg(a, f, fl, tr.outer_tbl_reg, .rdi, .rax);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
                try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(layout.TableKind.boxed9));
                try a.jcc(.ne, bail_frame);
                try cache.loadReg(a, f, fl, tr.row_idx_reg, .rcx, .rax);
                try a.cmpRegImm32(.rax, @backingInt(cfg.ValTag.int));
                try a.jcc(.ne, bail_frame);
                try a.cmpRegImm32(.rcx, 1);
                try a.jcc(.l, bail_frame);
                try a.cmpRegMem(.rcx, .rdi, Tbl.CAP);
                try a.jcc(.g, bail_frame);
                try a.subRegImm32(.rcx, 1);
                try a.movRegMem(.rax, .rdi, Tbl.AUX_PTR);
                try a.addRegReg(.rax, .rcx);
                try a.movzxRegMem8(.rdx, .rax, 0);
                try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.table));
                try a.jcc(.ne, bail_frame);
                try a.movRegMem(.rax, .rdi, Tbl.DATA_PTR);
                try a.shlRegImm8(.rcx, 3);
                try a.addRegReg(.rax, .rcx);
                try a.movRegMem(.rdi, .rax, 0);
            },
        }
        try a.cmpByteMemImm(.rdi, Tbl.KIND, @backingInt(arr.kind));
        try a.jcc(.ne, bail_frame);
        try a.movMemReg(.rsp, off_arr_hdrs + @as(i32, @intCast(ai)) * 8, .rdi);

        if (arr.is_read) {
            try a.movRegReg(.rax, .r9);
            if (arr.max_read_off != 0) try a.addRegImm32(.rax, arr.max_read_off);
            if (arr.kind.isHoleFreeDense()) {
                try a.cmpRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
                try a.jcc(.g, bail_frame);
            } else {
                // `.boxed9`: verify capacity covers `limit + max_read_off` (per-chunk tag check handles holes!)
                try a.cmpRegMem(.rax, .rdi, Tbl.CAP);
                try a.jcc(.g, bail_frame);
            }
        }
        if (arr.is_written) {
            if (arr.kind == .boxed9) {
                try a.movzxRegMem8(.rax, .rdi, Tbl.FLAGS);
                try a.testRegImm32(.rax, Tbl.FLAG_TRACK_BORDER | Tbl.FLAG_OWNS_CHILDREN);
                try a.jcc(.ne, bail_frame);
            }
            // Gap-free contiguous write check: `init + min_write_off <= LEN_OR_MASK + 1`
            try a.movRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
            try a.incReg(.rax);
            try a.movRegReg(.rcx, .rbx);
            if (arr.min_write_off != 0) try a.addRegImm32(.rcx, arr.min_write_off);
            try a.cmpRegReg(.rcx, .rax);
            try a.jcc(.g, bail_frame);
        }
    }

    // 1e. Exact G3 runtime alias/overlap guards on `TableHdr*` BEFORE any allocation!
    // Every `TableHdr` owns a disjoint buffer, so overlap happens iff `hdr_a == hdr_b`.
    for (vp.stores[0..vp.store_count], 0..) |st, si| {
        const s_bit: u8 = @as(u8, 1) << @intCast(si);
        for (vp.reads[0..vp.read_count]) |rd| {
            const read_after_store = (rd.after_store_mask & s_bit) != 0;
            const raw_dep = (@as(i32, st.off) > @as(i32, rd.off)) and ((@as(i32, st.off) - @as(i32, rd.off)) < 4);
            if (read_after_store or raw_dep) {
                if (st.arr_idx == rd.arr_idx) {
                    // Statically identical array with RAW dependency -> always bail!
                    try a.jmp(bail_frame);
                } else {
                    try a.movRegMem(.rax, .rsp, off_arr_hdrs + @as(i32, st.arr_idx) * 8);
                    try a.cmpRegMem(.rax, .rsp, off_arr_hdrs + @as(i32, rd.arr_idx) * 8);
                    try a.jcc(.e, bail_frame);
                }
            }
        }
        var sj: usize = si + 1;
        while (sj < vp.store_count) : (sj += 1) {
            const st2 = vp.stores[sj];
            if (st.off != st2.off or (vp.has_forwarded_store and st.arr_idx != st2.arr_idx)) {
                try a.movRegMem(.rax, .rsp, off_arr_hdrs + @as(i32, st.arr_idx) * 8);
                try a.cmpRegMem(.rax, .rsp, off_arr_hdrs + @as(i32, st2.arr_idx) * 8);
                try a.jcc(.e, bail_frame);
            }
        }
    }

    // === Pass 2: All guards passed! Pre-reserve write arrays & init divisor reciprocals ===

    for (vp.arrs[0..vp.arr_count], 0..) |arr, ai| {
        if (!arr.is_written) continue;
        try a.movRegMem(.r9, .rsp, off_limit);
        if (arr.max_write_off != 0) try a.addRegImm32(.r9, arr.max_write_off);
        try a.movRegMem(.rdi, .rsp, off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
        const cap_ok = try a.label();
        try a.cmpRegMem(.r9, .rdi, Tbl.CAP);
        try a.jcc(.be, cap_ok);
        try a.movRegReg(.rsi, .r9);
        try a.movRegImm32(.rdx, arr.kind.reserveMode());
        try a.movRegImm32(.rcx, @backingInt(arr.kind));
        try a.callLabel(rtl.dense_reserve);
        try a.bindRawLabel(cap_ok);
    }

    for (vp.divs[0..vp.div_count], 0..) |dv, di| {
        try a.movRegMem(.rdi, .rsp, off_inv_vals + @as(i32, dv.inv_idx) * 8);
        try a.leaRegMem(.rsi, .rsp, off_div_recips + @as(i32, @intCast(di)) * 32);
        try a.callLabel(rtl.recip_store_rt);
    }

    // === Pass 3: Load post-reserve `DATA_PTR`/`AUX_PTR`, init accumulators & loop counters ===

    for (vp.arrs[0..vp.arr_count], 0..) |arr, ai| {
        try a.movRegMem(.rdi, .rsp, off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
        try a.movRegMem(.rax, .rdi, Tbl.DATA_PTR);
        try a.movMemReg(.rsp, off_arr_data + @as(i32, @intCast(ai)) * 8, .rax);
        if (arr.kind == .boxed9) {
            try a.movRegMem(.rax, .rdi, Tbl.AUX_PTR);
            try a.movMemReg(.rsp, off_arr_aux + @as(i32, @intCast(ai)) * 8, .rax);
        }
    }

    for (vp.reduces[0..vp.reduce_count], 0..) |red, ri| {
        if (ri < 4) {
            const acc = acc_xmms[ri];
            if (red.kind == .f64_ordered_add) {
                if (red.allow_int_entry) {
                    try cache.loadReg(a, f, fl, red.acc_reg, .rax, .rdx);
                    const is_flt = try a.label();
                    const got_acc = try a.label();
                    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                    try a.jcc(.e, is_flt);
                    try avx2.vpxor128(a, acc, acc, acc);
                    try avx2.vcvtsi2sdGpr(a, acc, acc, .rax);
                    try a.jmp(got_acc);
                    try a.bindRawLabel(is_flt);
                    try avx2.vmovqFromGpr(a, acc, .rax);
                    try a.bindRawLabel(got_acc);
                } else {
                    try cache.loadRegVal(a, f, fl, red.acc_reg, .rax);
                    try avx2.vmovqFromGpr(a, acc, .rax);
                }
            } else {
                try avx2.vpxor256(a, acc, acc, acc);
            }
        } else {
            const aoff = off_extra_accs + @as(i32, @intCast(ri - 4)) * 32;
            if (red.kind == .f64_ordered_add) {
                if (red.allow_int_entry) {
                    try cache.loadReg(a, f, fl, red.acc_reg, .rax, .rdx);
                    const is_flt = try a.label();
                    const got_acc = try a.label();
                    try a.cmpRegImm32(.rdx, @backingInt(cfg.ValTag.float));
                    try a.jcc(.e, is_flt);
                    try avx2.vpxor128(a, cache.xmm6, cache.xmm6, cache.xmm6);
                    try avx2.vcvtsi2sdGpr(a, cache.xmm6, cache.xmm6, .rax);
                    try a.jmp(got_acc);
                    try a.bindRawLabel(is_flt);
                    try avx2.vmovqFromGpr(a, cache.xmm6, .rax);
                    try a.bindRawLabel(got_acc);
                } else {
                    try cache.loadRegVal(a, f, fl, red.acc_reg, .rax);
                    try avx2.vmovqFromGpr(a, cache.xmm6, .rax);
                }
                try avx2.vmovdquStore(a, .rsp, aoff, cache.xmm6);
            } else {
                try avx2.vpxor256(a, cache.xmm6, cache.xmm6, cache.xmm6);
                try avx2.vmovdquStore(a, .rsp, aoff, cache.xmm6);
            }
        }
    }

    try a.movRegReg(.r13, .rbx);
    try a.subRegImm32(.r13, 1); // r13 = 0-based element index (i - 1)
    try a.movRegMem(.r14, .rsp, off_vec_limit);

    // Track a single affine `int_to_f64` target for stepping `ymm15` by `+4.0` in-register:
    // either `int_to_f64(ind_var)` (`iv_f64_inv == null`) OR `int_to_f64(inv_i64 + ind_var)` (`iv_f64_inv == inv_idx`).
    var uses_iv_f64 = false;
    var iv_f64_inv: ?u8 = null;
    var other_int_to_f64 = false;
    for (vp.nodes[0..vp.node_count]) |nd| {
        if (nd.op == .int_to_f64) {
            const cni = nd.op.int_to_f64;
            const child = vp.nodes[cni];
            var matched = false;
            var cand_inv: ?u8 = null;
            if (child.op == .ind_var) {
                matched = true;
            } else if (child.op == .int_add) {
                const pa = vp.nodes[child.op.int_add.a].op;
                const pb = vp.nodes[child.op.int_add.b].op;
                if (pa == .ind_var and pb == .inv and vp.invs[pb.inv].kind == .int64) {
                    matched = true;
                    cand_inv = pb.inv;
                } else if (pb == .ind_var and pa == .inv and vp.invs[pa.inv].kind == .int64) {
                    matched = true;
                    cand_inv = pa.inv;
                }
            }
            if (matched and (!uses_iv_f64 or iv_f64_inv == cand_inv)) {
                uses_iv_f64 = true;
                iv_f64_inv = cand_inv;
            } else {
                other_int_to_f64 = true;
            }
        }
    }
    const keep_iv_reg = (vp.div_count == 0 and vp.uses_ind_var);
    const keep_iv_f64 = (keep_iv_reg and uses_iv_f64);
    const keep_iv_f64_step = (keep_iv_f64 and !other_int_to_f64);
    if (keep_iv_f64) {
        if (iv_f64_inv) |k_inv| {
            // Guard `-2^50 <= inv <= 2^50 - 1` so `inv + j` neither overflows i64 nor loses precision in f64 (`|inv + j| < 2^51 << 2^53`).
            try a.movRegMem(.rax, .rsp, off_inv_vals + @as(i32, k_inv) * 8);
            try a.sarRegImm8(.rax, 50);
            try a.addRegImm32(.rax, 1);
            try a.cmpRegImm32(.rax, 1);
            try a.jcc(.a, bail_frame);
        }
    }
    if (keep_iv_reg) {
        try avx2.vpbroadcastqGpr(a, cache.xmm12, .rbx);
        try a.leaRip(.rax, rtl.ro_iota0123);
        try avx2.vmovdquLoad(a, cache.xmm6, .rax, 0);
        try avx2.vpaddq(a, cache.xmm12, cache.xmm12, cache.xmm6);
        try a.movRegImm32(.rax, 4);
        try avx2.vpbroadcastqGpr(a, cache.xmm14, .rax);
        if (keep_iv_f64) {
            // Exact 0-ULP conversion once in preheader (`|base + i| < 2^51 << 2^53`, so `f64(x) + 4.0 == f64(x + 4)`).
            if (iv_f64_inv) |k_inv| {
                try a.movRegMem(.rax, .rsp, off_inv_vals + @as(i32, k_inv) * 8);
                try avx2.vpbroadcastqGpr(a, cache.xmm6, .rax);
                try avx2.vpaddq(a, cache.xmm7, cache.xmm12, cache.xmm6);
                try avx2.emitCvtI64ToF64Avx2(a, cache.xmm15, cache.xmm7, cache.xmm6, cache.xmm0, cache.xmm13);
            } else {
                try avx2.emitCvtI64ToF64Avx2(a, cache.xmm15, cache.xmm12, cache.xmm6, cache.xmm7, cache.xmm13);
            }
            if (keep_iv_f64_step) {
                try a.movRegImm64(.rax, @bitCast(@as(f64, 4.0)));
                try avx2.vpbroadcastqGpr(a, cache.xmm13, .rax);
            }
        }
    }

    // Hoist frequently-used YMM constants & loop-invariant broadcasts into unused `ymm8..15`
    // (or preheader stack slots when `vp.div_count > 0` or registers are full), and pin array
    // `DATA_PTR`/`AUX_PTR`s in free caller-saved GPRs when `vp.div_count == 0`.
    var const_uses: [8]u16 = @splat(0);
    var inv_uses: [plan.max_vec_invs]u16 = @splat(0);
    for (vp.nodes[0..vp.node_count]) |nd| {
        switch (nd.op) {
            .inv => |ii| inv_uses[ii] += 1,
            .fp_neg => const_uses[@backingInt(VecConstKind.neg_mask)] += 1,
            .fp_abs => const_uses[@backingInt(VecConstKind.abs_mask)] += 1,
            .fp_pow_neghalf => const_uses[@backingInt(VecConstKind.one)] += 1,
            .fp_pow2 => const_uses[@backingInt(VecConstKind.min_norm)] += 1,
            .fp_pow3, .fp_pow4, .fp_pow5, .fp_pow6 => {
                const_uses[@backingInt(VecConstKind.abs_mask)] += 1;
                const_uses[@backingInt(VecConstKind.min_pow36)] += 1;
            },
            .fp_pow_neg1 => {
                const_uses[@backingInt(VecConstKind.abs_mask)] += 1;
                const_uses[@backingInt(VecConstKind.hi_neg1)] += 1;
                const_uses[@backingInt(VecConstKind.one)] += 1;
            },
            .fp_pow_neg2, .fp_pow_neg3, .fp_pow_neg4 => {
                const_uses[@backingInt(VecConstKind.abs_mask)] += 1;
                const_uses[@backingInt(VecConstKind.lo_neg24)] += 1;
                const_uses[@backingInt(VecConstKind.hi_neg24)] += 1;
                const_uses[@backingInt(VecConstKind.one)] += 1;
            },
            else => {},
        }
    }

    var free_ymms: [8]Reg = undefined;
    var free_ymm_count: usize = 0;
    if (vp.div_count == 0) {
        const used_accs: usize = @min(@as(usize, vp.reduce_count), 4);
        for (used_accs..4) |ri| {
            free_ymms[free_ymm_count] = acc_xmms[ri];
            free_ymm_count += 1;
        }
        if (!keep_iv_reg) {
            free_ymms[free_ymm_count] = cache.xmm12;
            free_ymm_count += 1;
            free_ymms[free_ymm_count] = cache.xmm14;
            free_ymm_count += 1;
            free_ymms[free_ymm_count] = cache.xmm15;
            free_ymm_count += 1;
            if (!other_int_to_f64) {
                free_ymms[free_ymm_count] = cache.xmm13;
                free_ymm_count += 1;
            }
        } else if (!keep_iv_f64) {
            free_ymms[free_ymm_count] = cache.xmm15;
            free_ymm_count += 1;
            if (!other_int_to_f64) {
                free_ymms[free_ymm_count] = cache.xmm13;
                free_ymm_count += 1;
            }
        }
    }

    var const_pinned: [8]?Reg = @splat(null);
    var inv_pinned: [plan.max_vec_invs]?Reg = @splat(null);
    // Greedily pin the highest-use items (`.inv` weighted x3 since each saves 3 insns + 1 cache slot).
    for (0..free_ymm_count) |fi| {
        var best_score: u16 = 0;
        var best_is_inv = false;
        var best_idx: usize = 0;
        for (0..vp.inv_count) |ii| {
            if (inv_pinned[ii] != null or inv_uses[ii] == 0) continue;
            const sc: u16 = inv_uses[ii] * 3;
            if (sc > best_score) {
                best_score = sc;
                best_is_inv = true;
                best_idx = ii;
            }
        }
        for (0..8) |ci| {
            if (const_pinned[ci] != null or const_uses[ci] == 0) continue;
            const sc: u16 = const_uses[ci] * 2;
            if (sc > best_score) {
                best_score = sc;
                best_is_inv = false;
                best_idx = ci;
            }
        }
        if (best_score == 0) break;
        if (best_is_inv) {
            inv_pinned[best_idx] = free_ymms[fi];
        } else {
            const_pinned[best_idx] = free_ymms[fi];
        }
    }

    // Materialize used constants once in preheader (pinned YMM or 32B stack slot).
    for (0..8) |ci| {
        if (const_uses[ci] == 0) continue;
        const ck: VecConstKind = @fromBackingInt(@intCast(ci));
        try a.movRegImm64(.rax, @bitCast(ck.bits()));
        if (const_pinned[ci]) |pr| {
            try avx2.vpbroadcastqGpr(a, pr, .rax);
        } else {
            try avx2.vpbroadcastqGpr(a, cache.xmm6, .rax);
            try avx2.vmovdquStore(a, .rsp, off_const_ymms + @as(i32, @intCast(ci)) * 32, cache.xmm6);
        }
    }
    // Materialize pinned `.inv` broadcasts once in preheader.
    for (0..vp.inv_count) |ii| {
        if (inv_pinned[ii]) |pr| {
            try a.movRegMem(.rax, .rsp, off_inv_vals + @as(i32, @intCast(ii)) * 8);
            try avx2.vpbroadcastqGpr(a, pr, .rax);
        }
    }

    // Pin array DATA_PTR (and boxed9 AUX_PTR) in free caller-saved GPRs when `vp.div_count == 0`.
    var arr_data_gpr: [plan.max_vec_arrs]?Reg = @splat(null);
    var arr_aux_gpr: [plan.max_vec_arrs]?Reg = @splat(null);
    if (vp.div_count == 0) {
        var has_nil_default = false;
        for (vp.reads[0..vp.read_count]) |rd| {
            if (rd.nil_default_i64 != null) has_nil_default = true;
        }
        const gpr_pool_all = [_]Reg{ .r8, .r9, .r10, .r11, .rsi, .rdi, .rdx, .rcx };
        const gpr_pool = if (has_nil_default) gpr_pool_all[0..7] else gpr_pool_all[0..8];
        var next_gpr: usize = 0;
        for (0..vp.arr_count) |ai| {
            if (next_gpr >= gpr_pool.len) break;
            const g = gpr_pool[next_gpr];
            next_gpr += 1;
            arr_data_gpr[ai] = g;
            try a.movRegMem(g, .rsp, off_arr_data + @as(i32, @intCast(ai)) * 8);
        }
        for (0..vp.arr_count) |ai| {
            if (next_gpr >= gpr_pool.len) break;
            if (vp.arrs[ai].kind != .boxed9) continue;
            const g = gpr_pool[next_gpr];
            next_gpr += 1;
            arr_aux_gpr[ai] = g;
            try a.movRegMem(g, .rsp, off_arr_aux + @as(i32, @intCast(ai)) * 8);
        }
    }

    // === 4-Wide AVX2 Main Loop ===
    const loop_top = try a.label();
    const loop_done = try a.label();
    try a.bindRawLabel(loop_top);

    // 1. Check ALL `.boxed9` read tags BEFORE any side effects (mid-loop bailout on hole/type mismatch).
    for (vp.reads[0..vp.read_count]) |rd| {
        if (vp.arrs[rd.arr_idx].kind != .boxed9) continue;
        const aux_base: Reg = if (arr_aux_gpr[rd.arr_idx]) |g| g else blk_aux: {
            try a.movRegMem(.rax, .rsp, off_arr_aux + @as(i32, rd.arr_idx) * 8);
            break :blk_aux .rax;
        };
        const want_dword: u32 = if (rd.kind == .float64) 0x0202_0202 else 0x0101_0101;
        try avx2.cmpDwordSib1Imm32(a, aux_base, .r13, @as(i32, rd.off), want_dword);
        try a.jcc(.ne, loop_done);
    }

    // 2. Evaluate DAG nodes with 6-slot `ymm0..ymm5` cache & paired `int_fdiv`/`int_fmod`.
    var reg_alloc = VecRegAlloc{ .last_use = computeLastUses(vp) };
    const DivPair = struct { a: u8, div_idx: u8 };
    var last_div_pair: ?DivPair = null;
    var pow_guard_done: [plan.max_vec_nodes]u8 = @splat(0);

    for (vp.nodes[0..vp.node_count], 0..) |nd, ni_u| {
        const ni: u8 = @intCast(ni_u);
        const step: u16 = @intCast(ni_u);
        switch (nd.op) {
            .ind_var => {
                if (keep_iv_reg) {
                    reg_alloc.pinned_reg[ni] = cache.xmm12;
                } else {
                    const dst = try reg_alloc.allocDst(a, ni, step, 0);
                    try avx2.vpbroadcastqGpr(a, dst, .rbx);
                    try a.leaRip(.rax, rtl.ro_iota0123);
                    try avx2.vmovdquLoad(a, cache.xmm6, .rax, 0);
                    try avx2.vpaddq(a, dst, dst, cache.xmm6);
                }
            },
            .inv => |ii| {
                if (inv_pinned[ii]) |pr| {
                    reg_alloc.pinned_reg[ni] = pr;
                } else {
                    const dst = try reg_alloc.allocDst(a, ni, step, 0);
                    try a.movRegMem(.rax, .rsp, off_inv_vals + @as(i32, ii) * 8);
                    try avx2.vpbroadcastqGpr(a, dst, .rax);
                }
            },
            .arr_load => |ri| {
                const rd = vp.reads[ri];
                const dst = try reg_alloc.allocDst(a, ni, step, 0);
                const data_base: Reg = if (arr_data_gpr[rd.arr_idx]) |g| g else blk_ld: {
                    try a.movRegMem(.rax, .rsp, off_arr_data + @as(i32, rd.arr_idx) * 8);
                    break :blk_ld .rax;
                };
                if (rd.nil_default_i64) |def_v| {
                    const norm_lbl = try a.label();
                    const done_lbl = try a.label();
                    try a.cmpRegImm32(.rbx, 1);
                    try a.jcc(.ne, norm_lbl);
                    // First chunk `i = 1..4`: `[def_v, a[1], a[2], a[3]]` (ZERO out-of-bounds read!)
                    try a.movRegImm64(.rcx, def_v);
                    try a.movMemReg(.rsp, off_tmp_ymm, .rcx);
                    try a.movRegMem(.rcx, data_base, 0);
                    try a.movMemReg(.rsp, off_tmp_ymm + 8, .rcx);
                    try a.movRegMem(.rcx, data_base, 8);
                    try a.movMemReg(.rsp, off_tmp_ymm + 16, .rcx);
                    try a.movRegMem(.rcx, data_base, 16);
                    try a.movMemReg(.rsp, off_tmp_ymm + 24, .rcx);
                    try avx2.vmovdquLoad(a, dst, .rsp, off_tmp_ymm);
                    try a.jmp(done_lbl);
                    try a.bindRawLabel(norm_lbl);
                    try avx2.vmovdquLoadSib8(a, dst, data_base, .r13, @as(i32, rd.off) * 8);
                    try a.bindRawLabel(done_lbl);
                } else {
                    try avx2.vmovdquLoadSib8(a, dst, data_base, .r13, @as(i32, rd.off) * 8);
                }
            },
            .int_add => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vpaddq(a, dst, ra, rb);
            },
            .int_sub => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vpsubq(a, dst, ra, rb);
            },
            .int_mul => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                if (o.narrow_i32) {
                    try avx2.vpmuldq(a, dst, ra, rb);
                } else {
                    try avx2.emitMul64Wrap(a, dst, ra, rb, cache.xmm6, cache.xmm7);
                }
            },
            .int_neg => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                try avx2.vpxor256(a, cache.xmm6, cache.xmm6, cache.xmm6);
                try avx2.vpsubq(a, dst, cache.xmm6, ra);
            },
            .int_abs => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                try avx2.vpxor256(a, cache.xmm6, cache.xmm6, cache.xmm6);
                try avx2.vpcmpgtq(a, cache.xmm7, cache.xmm6, ra); // all-1s iff ra < 0
                try avx2.vpsubq(a, cache.xmm6, cache.xmm6, ra); // wrapping -ra (INT64_MIN -> INT64_MIN)
                try avx2.vblendvpd(a, dst, ra, cache.xmm6, cache.xmm7);
            },
            .int_min => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vpcmpgtq(a, cache.xmm6, ra, rb); // all-1s iff ra > rb -> pick rb
                try avx2.vblendvpd(a, dst, ra, rb, cache.xmm6);
            },
            .int_max => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vpcmpgtq(a, cache.xmm6, rb, ra); // all-1s iff rb > ra -> pick rb
                try avx2.vblendvpd(a, dst, ra, rb, cache.xmm6);
            },
            .int_select => |o| {
                const r_cl = try reg_alloc.getNode(a, o.cl, step, 0);
                const r_cr = try reg_alloc.getNode(a, o.cr, step, slotBit(r_cl));
                var invert = false;
                switch (o.cmp) {
                    .gt => try avx2.vpcmpgtq(a, cache.xmm6, r_cl, r_cr),
                    .lt => try avx2.vpcmpgtq(a, cache.xmm6, r_cr, r_cl),
                    .le => {
                        try avx2.vpcmpgtq(a, cache.xmm6, r_cl, r_cr);
                        invert = true;
                    },
                    .ge => {
                        try avx2.vpcmpgtq(a, cache.xmm6, r_cr, r_cl);
                        invert = true;
                    },
                    .eq => try avx2.vpcmpeqq(a, cache.xmm6, r_cl, r_cr),
                    .ne => {
                        try avx2.vpcmpeqq(a, cache.xmm6, r_cl, r_cr);
                        invert = true;
                    },
                }
                const r_vf = try reg_alloc.getNode(a, o.vf, step, 0);
                const r_vt = try reg_alloc.getNode(a, o.vt, step, slotBit(r_vf));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(r_vf) | slotBit(r_vt));
                if (invert) {
                    try avx2.vblendvpd(a, dst, r_vt, r_vf, cache.xmm6);
                } else {
                    try avx2.vblendvpd(a, dst, r_vf, r_vt, cache.xmm6);
                }
            },
            .int_band => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vpand(a, dst, ra, rb);
            },
            .int_bor => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vpor(a, dst, ra, rb);
            },
            .int_bxor => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vpxor256(a, dst, ra, rb);
            },
            .int_shl_k => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                try avx2.vpsllqImm(a, dst, ra, o.shift);
            },
            .int_shr_k => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                try avx2.vpsrlqImm(a, dst, ra, o.shift);
            },
            .int_fdiv => |o| {
                try reg_alloc.spillAll(a, step);
                try avx2.vmovdquLoad(a, cache.xmm0, .rsp, off_node_spills + @as(i32, o.a) * 32);
                try a.leaRegMem(.rdi, .rsp, off_div_recips + @as(i32, o.div_idx) * 32);
                try a.callLabel(rtl.vec_fdiv_mod_rt);
                try avx2.vmovdquStore(a, .rsp, off_saved_mod_ymm, cache.xmm1);
                last_div_pair = .{ .a = o.a, .div_idx = o.div_idx };
                reg_alloc.slots[0] = ni;
            },
            .int_fmod => |o| {
                if (last_div_pair != null and last_div_pair.?.a == o.a and last_div_pair.?.div_idx == o.div_idx) {
                    const dst = try reg_alloc.allocDst(a, ni, step, 0);
                    try avx2.vmovdquLoad(a, dst, .rsp, off_saved_mod_ymm);
                } else {
                    try reg_alloc.spillAll(a, step);
                    try avx2.vmovdquLoad(a, cache.xmm0, .rsp, off_node_spills + @as(i32, o.a) * 32);
                    try a.leaRegMem(.rdi, .rsp, off_div_recips + @as(i32, o.div_idx) * 32);
                    try a.callLabel(rtl.vec_fdiv_mod_rt);
                    last_div_pair = null;
                    reg_alloc.slots[1] = ni;
                }
            },
            .fp_add => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vaddpd(a, dst, ra, rb);
            },
            .fp_sub => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vsubpd(a, dst, ra, rb);
            },
            .fp_mul => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vmulpd(a, dst, ra, rb);
            },
            .fp_div => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vdivpd(a, dst, ra, rb);
            },
            .fp_floordiv => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                try avx2.vdivpd(a, dst, ra, rb);
                try avx2.vroundpd(a, dst, dst, 9);
            },
            .fp_neg => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                const k_neg = try loadVecConst(a, const_pinned, .neg_mask, cache.xmm6);
                try avx2.vxorpd(a, dst, ra, k_neg);
            },
            .fp_abs => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                const k_abs = try loadVecConst(a, const_pinned, .abs_mask, cache.xmm6);
                try avx2.vandpd(a, dst, ra, k_abs);
            },
            .fp_min => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                // x86 `vminpd dst, rb, ra` = `(rb < ra) ? rb : ra` — 100% bit-identical to Lua `math.min(a, b)` incl. NaN & +/-0.0!
                try avx2.vminpd(a, dst, rb, ra);
            },
            .fp_max => |o| {
                const ra = try reg_alloc.getNode(a, o.a, step, 0);
                const rb = try reg_alloc.getNode(a, o.b, step, slotBit(ra));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra) | slotBit(rb));
                // x86 `vmaxpd dst, rb, ra` = `(rb > ra) ? rb : ra` — 100% bit-identical to Lua `math.max(a, b)` incl. NaN & +/-0.0!
                try avx2.vmaxpd(a, dst, rb, ra);
            },
            .fp_floor, .fp_ceil => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                // Exact IEEE-754 4-wide floor/ceil via already-trialed `vroundpd` + `+0.0` normalization
                // (`math.floor(-0.0) == int(0)` -> `+0.0` when used as float; every other f64 is bit-identical).
                try avx2.vroundpd(a, dst, ra, if (nd.op == .fp_floor) 9 else 10);
                try avx2.vpxor256(a, cache.xmm6, cache.xmm6, cache.xmm6);
                try avx2.vaddpd(a, dst, dst, cache.xmm6);
            },
            .fp_sqrt => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                try avx2.vsqrtpd(a, dst, ra);
            },
            .fp_pow_half, .fp_pow_neghalf => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                // Exact 0-ULP guard: sign_bit == 0 and `x >= 0.0` (accepts +0.0, all positive subnormals/normals, +inf; rejects -0.0, <0, NaN).
                if ((pow_guard_done[a_ni] & POW_G_POS_HALF) == 0) {
                    pow_guard_done[a_ni] |= POW_G_POS_HALF;
                    try avx2.vpxor256(a, cache.xmm7, cache.xmm7, cache.xmm7);
                    try avx2.vcmppd(a, cache.xmm6, ra, cache.xmm7, .ge_oq);
                    try avx2.vpandn(a, cache.xmm6, ra, cache.xmm6);
                    try avx2.vmovmskpd(a, .rax, cache.xmm6);
                    try a.cmpRegImm32(.rax, 0xf);
                    try a.jcc(.ne, loop_done);
                }
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                if (nd.op == .fp_pow_half) {
                    try avx2.vsqrtpd(a, dst, ra);
                } else {
                    try avx2.vsqrtpd(a, cache.xmm6, ra);
                    const k_one = try loadVecConst(a, const_pinned, .one, cache.xmm7);
                    try avx2.vdivpd(a, dst, k_one, cache.xmm6);
                }
            },
            .fp_pow_neg1 => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                // Exact 0-ULP guard: `|x| < 2^1022` (accepts +/-0.0, all subnormals, all e <= 2044; excludes e=2045..2046 subnormal recip & NaN).
                if ((pow_guard_done[a_ni] & POW_G_NEG1) == 0) {
                    pow_guard_done[a_ni] |= POW_G_NEG1;
                    const k_abs = try loadVecConst(a, const_pinned, .abs_mask, cache.xmm7);
                    try avx2.vandpd(a, cache.xmm6, ra, k_abs);
                    const k_hi = try loadVecConst(a, const_pinned, .hi_neg1, cache.xmm7);
                    try avx2.vcmppd(a, cache.xmm6, cache.xmm6, k_hi, .lt_oq);
                    try avx2.vmovmskpd(a, .rax, cache.xmm6);
                    try a.cmpRegImm32(.rax, 0xf);
                    try a.jcc(.ne, loop_done);
                }
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                const k_one = try loadVecConst(a, const_pinned, .one, cache.xmm7);
                try avx2.vdivpd(a, dst, k_one, ra);
            },
            .fp_pow2 => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                try avx2.vmulpd(a, dst, ra, ra);
                // Exact 0-ULP guard: `(x*x >= 2^-1022) || (x == +/-0.0)` (accepts +/-0.0, +/-inf, all normal/overflow squares; rejects subnormal squares & NaN).
                if ((pow_guard_done[a_ni] & POW_G_P2) == 0) {
                    pow_guard_done[a_ni] |= POW_G_P2;
                    const k_mn = try loadVecConst(a, const_pinned, .min_norm, cache.xmm7);
                    try avx2.vcmppd(a, cache.xmm6, dst, k_mn, .ge_oq);
                    try avx2.vpxor256(a, cache.xmm7, cache.xmm7, cache.xmm7);
                    try avx2.vcmppd(a, cache.xmm7, ra, cache.xmm7, .eq_oq);
                    try avx2.vpor(a, cache.xmm6, cache.xmm6, cache.xmm7);
                    try avx2.vmovmskpd(a, .rax, cache.xmm6);
                    try a.cmpRegImm32(.rax, 0xf);
                    try a.jcc(.ne, loop_done);
                }
            },
            .fp_pow3, .fp_pow4, .fp_pow5, .fp_pow6 => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                // Exact 0-ULP guard: `(|x| >= 2^-120) || (x == +/-0.0)` (accepts +/-0.0, +/-inf, all e >= 903; zero subnormal underflow up to x^6!).
                if ((pow_guard_done[a_ni] & POW_G_P36) == 0) {
                    pow_guard_done[a_ni] |= POW_G_P36 | POW_G_P2;
                    const k_abs = try loadVecConst(a, const_pinned, .abs_mask, cache.xmm7);
                    try avx2.vandpd(a, cache.xmm6, ra, k_abs);
                    const k_mp = try loadVecConst(a, const_pinned, .min_pow36, cache.xmm7);
                    try avx2.vcmppd(a, cache.xmm7, cache.xmm6, k_mp, .ge_oq);
                    try avx2.vpxor256(a, cache.xmm6, cache.xmm6, cache.xmm6);
                    try avx2.vcmppd(a, cache.xmm6, ra, cache.xmm6, .eq_oq);
                    try avx2.vpor(a, cache.xmm6, cache.xmm6, cache.xmm7);
                    try avx2.vmovmskpd(a, .rax, cache.xmm6);
                    try a.cmpRegImm32(.rax, 0xf);
                    try a.jcc(.ne, loop_done);
                }
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                switch (nd.op) {
                    .fp_pow3 => {
                        try avx2.vmulpd(a, cache.xmm6, ra, ra);
                        try avx2.vmulpd(a, dst, cache.xmm6, ra);
                    },
                    .fp_pow4 => {
                        try avx2.vmulpd(a, cache.xmm6, ra, ra);
                        try avx2.vmulpd(a, dst, cache.xmm6, cache.xmm6);
                    },
                    .fp_pow5 => {
                        // Exact sq_loop(5=101b): x * (x^2 * x^2)
                        try avx2.vmulpd(a, cache.xmm6, ra, ra);
                        try avx2.vmulpd(a, cache.xmm6, cache.xmm6, cache.xmm6);
                        try avx2.vmulpd(a, dst, ra, cache.xmm6);
                    },
                    .fp_pow6 => {
                        // Exact sq_loop(6=110b): x^2 * (x^2 * x^2)
                        try avx2.vmulpd(a, cache.xmm6, ra, ra);
                        try avx2.vmulpd(a, cache.xmm7, cache.xmm6, cache.xmm6);
                        try avx2.vmulpd(a, dst, cache.xmm6, cache.xmm7);
                    },
                    else => return error.PlanInvariantViolation,
                }
            },
            .fp_pow_neg2, .fp_pow_neg3, .fp_pow_neg4 => |a_ni| {
                const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                // Exact 0-ULP guard: `|x| in [2^-60, 2^60]` (biased exp e in [963, 1083]) -> strictly normal for 1/x^2..1/x^4!
                if ((pow_guard_done[a_ni] & POW_G_NEG24) == 0) {
                    pow_guard_done[a_ni] |= POW_G_NEG24 | POW_G_NEG1 | POW_G_P36 | POW_G_P2;
                    const k_abs = try loadVecConst(a, const_pinned, .abs_mask, cache.xmm7);
                    try avx2.vandpd(a, cache.xmm6, ra, k_abs);
                    const k_lo = try loadVecConst(a, const_pinned, .lo_neg24, cache.xmm7);
                    try avx2.vcmppd(a, cache.xmm7, cache.xmm6, k_lo, .ge_oq);
                    if (const_pinned[@backingInt(VecConstKind.hi_neg24)]) |k_hi| {
                        try avx2.vcmppd(a, cache.xmm6, cache.xmm6, k_hi, .le_oq);
                        try avx2.vpand(a, cache.xmm6, cache.xmm6, cache.xmm7);
                        try avx2.vmovmskpd(a, .rax, cache.xmm6);
                        try a.cmpRegImm32(.rax, 0xf);
                        try a.jcc(.ne, loop_done);
                    } else {
                        try avx2.vmovmskpd(a, .rax, cache.xmm7);
                        try a.cmpRegImm32(.rax, 0xf);
                        try a.jcc(.ne, loop_done);
                        const k_hi = try loadVecConst(a, const_pinned, .hi_neg24, cache.xmm7);
                        try avx2.vcmppd(a, cache.xmm6, cache.xmm6, k_hi, .le_oq);
                        try avx2.vmovmskpd(a, .rax, cache.xmm6);
                        try a.cmpRegImm32(.rax, 0xf);
                        try a.jcc(.ne, loop_done);
                    }
                }
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                const k_one = try loadVecConst(a, const_pinned, .one, cache.xmm7);
                switch (nd.op) {
                    .fp_pow_neg2 => {
                        try avx2.vmulpd(a, cache.xmm6, ra, ra);
                        try avx2.vdivpd(a, dst, k_one, cache.xmm6);
                    },
                    .fp_pow_neg3 => {
                        try avx2.vmulpd(a, cache.xmm6, ra, ra);
                        try avx2.vmulpd(a, cache.xmm6, cache.xmm6, ra);
                        try avx2.vdivpd(a, dst, k_one, cache.xmm6);
                    },
                    .fp_pow_neg4 => {
                        try avx2.vmulpd(a, cache.xmm6, ra, ra);
                        try avx2.vmulpd(a, cache.xmm6, cache.xmm6, cache.xmm6);
                        try avx2.vdivpd(a, dst, k_one, cache.xmm6);
                    },
                    else => return error.PlanInvariantViolation,
                }
            },
            .fp_select => |o| {
                const r_cl = try reg_alloc.getNode(a, o.cl, step, 0);
                const r_cr = try reg_alloc.getNode(a, o.cr, step, slotBit(r_cl));
                var invert = false;
                switch (o.cmp) {
                    .lt => try avx2.vcmppd(a, cache.xmm6, r_cl, r_cr, .lt_oq),
                    .le => try avx2.vcmppd(a, cache.xmm6, r_cl, r_cr, .le_oq),
                    .gt => try avx2.vcmppd(a, cache.xmm6, r_cr, r_cl, .lt_oq),
                    .ge => try avx2.vcmppd(a, cache.xmm6, r_cr, r_cl, .le_oq),
                    .eq => try avx2.vcmppd(a, cache.xmm6, r_cl, r_cr, .eq_oq),
                    .ne => {
                        try avx2.vcmppd(a, cache.xmm6, r_cl, r_cr, .eq_oq);
                        invert = true;
                    },
                }
                const r_vf = try reg_alloc.getNode(a, o.vf, step, 0);
                const r_vt = try reg_alloc.getNode(a, o.vt, step, slotBit(r_vf));
                const dst = try reg_alloc.allocDst(a, ni, step, slotBit(r_vf) | slotBit(r_vt));
                if (invert) {
                    try avx2.vblendvpd(a, dst, r_vt, r_vf, cache.xmm6);
                } else {
                    try avx2.vblendvpd(a, dst, r_vf, r_vt, cache.xmm6);
                }
            },
            .int_to_f64 => |a_ni| {
                const is_kept_iv = keep_iv_f64 and (blk_kiv: {
                    const cop = vp.nodes[a_ni].op;
                    if (iv_f64_inv == null) break :blk_kiv (cop == .ind_var);
                    if (cop != .int_add) break :blk_kiv false;
                    const pa = vp.nodes[cop.int_add.a].op;
                    const pb = vp.nodes[cop.int_add.b].op;
                    break :blk_kiv (pa == .ind_var and pb == .inv and pb.inv == iv_f64_inv.?) or
                        (pb == .ind_var and pa == .inv and pa.inv == iv_f64_inv.?);
                });
                if (is_kept_iv) {
                    reg_alloc.pinned_reg[ni] = cache.xmm15;
                } else {
                    const ra = try reg_alloc.getNode(a, a_ni, step, 0);
                    const dst = try reg_alloc.allocDst(a, ni, step, slotBit(ra));
                    try avx2.emitCvtI64ToF64Avx2(a, dst, ra, cache.xmm6, cache.xmm7, cache.xmm13);
                }
            },
        }
    }

    // 3. Emit all stores in program order.
    const base_store: u16 = vp.node_count;
    for (vp.stores[0..vp.store_count], 0..) |st, si| {
        const step: u16 = base_store + @as(u16, @intCast(si));
        const val_reg = try reg_alloc.getNode(a, st.val, step, 0);
        const data_base: Reg = if (arr_data_gpr[st.arr_idx]) |g| g else blk_st: {
            try a.movRegMem(.rax, .rsp, off_arr_data + @as(i32, st.arr_idx) * 8);
            break :blk_st .rax;
        };
        try avx2.vmovdquStoreSib8(a, data_base, .r13, @as(i32, st.off) * 8, val_reg);
        if (vp.arrs[st.arr_idx].kind == .boxed9) {
            const aux_base: Reg = if (arr_aux_gpr[st.arr_idx]) |g| g else blk_saux: {
                try a.movRegMem(.rax, .rsp, off_arr_aux + @as(i32, st.arr_idx) * 8);
                break :blk_saux .rax;
            };
            const tag_dword: u32 = if (st.kind == .float64) 0x0202_0202 else 0x0101_0101;
            try avx2.movDwordSib1Imm32(a, aux_base, .r13, @as(i32, st.off), tag_dword);
        }
    }

    // 4. Update all reductions (`ymm8..ymm11` for 0..3; stack `off_extra_accs` for 4..7).
    const base_red: u16 = base_store + vp.store_count;
    for (vp.reduces[0..vp.reduce_count], 0..) |red, ri| {
        const step: u16 = base_red + @as(u16, @intCast(ri));
        if (ri < 4) {
            const acc = acc_xmms[ri];
            if (red.kind == .f64_ordered_add and red.val_count > 1) {
                for (0..red.val_count) |vi| {
                    const val_reg = try reg_alloc.getNode(a, red.vals[vi], step, 0);
                    try avx2.vmovdquStore(a, .rsp, off_tmp_ymm + @as(i32, @intCast(vi)) * 32, val_reg);
                }
                for (0..4) |lane| {
                    for (0..red.val_count) |vi| {
                        try avx2.vmovsdLoad(a, cache.xmm6, .rsp, off_tmp_ymm + @as(i32, @intCast(vi)) * 32 + @as(i32, @intCast(lane)) * 8);
                        if ((red.sub_mask & (@as(u8, 1) << @intCast(vi))) != 0) {
                            try avx2.vsubsd(a, acc, acc, cache.xmm6);
                        } else {
                            try avx2.vaddsd(a, acc, acc, cache.xmm6);
                        }
                    }
                }
            } else {
                const val_reg = try reg_alloc.getNode(a, red.vals[0], step, 0);
                switch (red.kind) {
                    .i64_add => try avx2.vpaddq(a, acc, acc, val_reg),
                    .i64_sub => try avx2.vpsubq(a, acc, acc, val_reg),
                    .i64_xor => try avx2.vpxor256(a, acc, acc, val_reg),
                    .f64_ordered_add => {
                        if ((red.sub_mask & 1) != 0) {
                            try avx2.emitOrderedSubFoldF64(a, acc, val_reg, cache.xmm6, cache.xmm7);
                        } else {
                            try avx2.emitOrderedSumFoldF64(a, acc, val_reg, cache.xmm6, cache.xmm7);
                        }
                    },
                }
            }
        } else {
            const aoff = off_extra_accs + @as(i32, @intCast(ri - 4)) * 32;
            if (red.kind == .f64_ordered_add) {
                for (0..red.val_count) |vi| {
                    const val_reg = try reg_alloc.getNode(a, red.vals[vi], step, 0);
                    try avx2.vmovdquStore(a, .rsp, off_tmp_ymm + @as(i32, @intCast(vi)) * 32, val_reg);
                }
                try avx2.vmovsdLoad(a, cache.xmm7, .rsp, aoff);
                for (0..4) |lane| {
                    for (0..red.val_count) |vi| {
                        try avx2.vmovsdLoad(a, cache.xmm6, .rsp, off_tmp_ymm + @as(i32, @intCast(vi)) * 32 + @as(i32, @intCast(lane)) * 8);
                        if ((red.sub_mask & (@as(u8, 1) << @intCast(vi))) != 0) {
                            try avx2.vsubsd(a, cache.xmm7, cache.xmm7, cache.xmm6);
                        } else {
                            try avx2.vaddsd(a, cache.xmm7, cache.xmm7, cache.xmm6);
                        }
                    }
                }
                try avx2.vmovdquStore(a, .rsp, aoff, cache.xmm7);
            } else {
                const val_reg = try reg_alloc.getNode(a, red.vals[0], step, 0);
                try avx2.vmovdquLoad(a, cache.xmm7, .rsp, aoff);
                switch (red.kind) {
                    .i64_add => try avx2.vpaddq(a, cache.xmm7, cache.xmm7, val_reg),
                    .i64_sub => try avx2.vpsubq(a, cache.xmm7, cache.xmm7, val_reg),
                    .i64_xor => try avx2.vpxor256(a, cache.xmm7, cache.xmm7, val_reg),
                    .f64_ordered_add => {},
                }
                try avx2.vmovdquStore(a, .rsp, aoff, cache.xmm7);
            }
        }
    }

    // 5. Advance 4 lanes and loop.
    try a.addRegImm32(.rbx, 4);
    try a.addRegImm32(.r13, 4);
    if (keep_iv_reg) {
        try avx2.vpaddq(a, cache.xmm12, cache.xmm12, cache.xmm14);
        if (keep_iv_f64) {
            if (keep_iv_f64_step) {
                try avx2.vaddpd(a, cache.xmm15, cache.xmm15, cache.xmm13);
            } else {
                try a.movRegImm64(.rax, @bitCast(@as(f64, 4.0)));
                try avx2.vpbroadcastqGpr(a, cache.xmm6, .rax);
                try avx2.vaddpd(a, cache.xmm15, cache.xmm15, cache.xmm6);
            }
        }
    }
    try a.cmpRegReg(.rbx, .r14);
    try a.jcc(.le, loop_top);

    // === Epilogue (normal loop completion OR mid-loop `.boxed9` / `fp_pow` bailout) ===
    try a.bindRawLabel(loop_done);

    // Fold reductions & update `LEN_OR_MASK` ONLY if >= 1 vector chunk actually ran (`rbx > init`),
    // preserving `allow_int_entry` accumulators (e.g. `int(0)`) untouched on chunk-0 bailout!
    const skip_len_upd = try a.label();
    try a.cmpRegMem(.rbx, .rsp, off_init);
    try a.jcc(.le, skip_len_upd);

    // Fold `ymm8..ymm11` (and extra stack accumulators 4..7 via `ymm15`) back into `R[acc_reg]`.
    for (vp.reduces[0..vp.reduce_count], 0..) |red, ri| {
        const acc: Reg = if (ri < 4) acc_xmms[ri] else blk_ea: {
            const aoff = off_extra_accs + @as(i32, @intCast(ri - 4)) * 32;
            try avx2.vmovdquLoad(a, cache.xmm15, .rsp, aoff);
            break :blk_ea cache.xmm15;
        };
        switch (red.kind) {
            .i64_add, .i64_sub => {
                try avx2.emitHsumI64(a, .rax, acc, cache.xmm6, cache.xmm7);
                try cache.loadRegVal(a, f, fl, red.acc_reg, .rcx);
                try a.addRegReg(.rcx, .rax);
                try cache.storeRegTagged(a, f, fl, red.acc_reg, .rcx, .int, .r11);
            },
            .i64_xor => {
                try avx2.emitHxorI64(a, .rax, acc, cache.xmm6, cache.xmm7);
                try cache.loadRegVal(a, f, fl, red.acc_reg, .rcx);
                try a.xorRegReg(.rcx, .rax);
                try cache.storeRegTagged(a, f, fl, red.acc_reg, .rcx, .int, .r11);
            },
            .f64_ordered_add => {
                try avx2.vmovqToGpr(a, .rax, acc);
                try cache.storeRegTagged(a, f, fl, red.acc_reg, .rax, .float, .r11);
            },
        }
    }

    // Monotonically update `Tbl.LEN_OR_MASK` (`rbx > init` already checked above).
    for (vp.arrs[0..vp.arr_count], 0..) |arr, ai| {
        if (!arr.is_written) continue;
        try a.movRegMem(.rdi, .rsp, off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
        try a.movRegReg(.rax, .r13);
        if (arr.max_write_off != 0) try a.addRegImm32(.rax, arr.max_write_off);
        const len_ok = try a.label();
        try a.cmpRegMem(.rax, .rdi, Tbl.LEN_OR_MASK);
        try a.jcc(.le, len_ok);
        try a.movMemReg(.rdi, Tbl.LEN_OR_MASK, .rax);
        try a.bindRawLabel(len_ok);
    }
    try a.bindRawLabel(skip_len_upd);

    try a.vzeroupper();
    try a.movRegMem(.r9, .rsp, off_limit);
    try a.addRegImm32(.rsp, scratch_bytes);

    // Store updated `i` (`rbx`) to `R[for_base]` and `R[for_base + 3]`.
    try cache.storeRegTagged(a, f, fl, for_base_reg, .rbx, .int, .r11);
    try cache.storeRegTagged(a, f, fl, for_base_reg + 3, .rbx, .int, .r11);

    // If `i > limit`, all iterations completed -> skip scalar loop!
    try a.cmpRegReg(.rbx, .r9);
    try a.jcc(.g, after_loop_lbl);
    try a.jmp(fallback_no_frame);

    try a.bindRawLabel(bail_frame);
    try a.vzeroupper();
    try a.addRegImm32(.rsp, scratch_bytes);

    try a.bindRawLabel(fallback_no_frame);
}
