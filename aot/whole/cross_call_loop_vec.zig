//! Phase 3 (`cross-call-loop-v1`) 4-wide AVX2 loop emitter (`G1`, `G2a`, `G3`).
//!
//! Emits preheader guards + 4-wide AVX2 main loop + horizontal reduction +
//! seamless mid-loop bailout / `0..3` scalar tail handoff over `TableHeader.arr_buf`
//! (`[bits: 8 * arr_cap][tags: arr_cap]`).
//!
//! Hard semantic invariants:
//! - Runs ONLY after `for_prep` has confirmed `trip_count > 0`, `step == 1`, `init/limit` are `i64`.
//!   Zero-trip loops never enter the preheader (0 false div-by-zero, 0 false allocs).
//! - Exact runtime alias guard for every `(store, read)` pair:
//!   `diff = (dst_bits + w_off*8) -% (src_bits + r_off*8); if (diff != 0 and diff < 32) goto scalar;`
//! - Strict non-FMA IEEE-754 `f64` (`vmulpd`/`vaddpd`/`vsubpd`/`vdivpd`), quiet ordered
//!   `vcmppd` + `vblendvpd` preserving `-0.0` & NaN payloads, strictly ordered left-to-right
//!   `vaddsd` scalar fold (ZERO FMA, ZERO FP reassociation).
//! - Exact 64-bit signed Lua floor-div/mod (`G2a`) via `recip_store_rt` + `vec_fdiv_mod_rt`.
//! - Fresh empty arrays filled `1..limit` are pre-allocated once via `al.arena_alloc`
//!   only AFTER all other preheader guards pass, and `arr_live`/`ext_size` are updated
//!   to the exact completed count on normal exit OR mid-loop tag-mismatch bailout.
const std = @import("std");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const alloc = @import("table_fallback_alloc.zig");
const trt = @import("table_fallback_rt.zig");
const avx2 = @import("cross_call_loop_avx2.zig");
const ef = @import("cross_call_loop_effects.zig");
const pl = @import("cross_call_loop_plan.zig");
const xrt = @import("cross_call_loop_rt.zig");

const A = x.Assembler;
const L = x.Label;
const Ymm = avx2.Ymm;

pub const off_inv_vals: i32 = 0; // 16 * 8 = 128
pub const off_arr_bits: i32 = 128; // 8 * 8 = 64
pub const off_arr_tags: i32 = 192; // 8 * 8 = 64
pub const off_arr_hdrs: i32 = 256; // 8 * 8 = 64
pub const off_arr_fresh: i32 = 320; // 8 * 8 = 64
pub const off_div_recips: i32 = 384; // 4 * 32 = 128
pub const off_saved_rbx: i32 = 512; // 8
pub const off_limit: i32 = 520; // 8
pub const off_vec_limit: i32 = 528; // 8
pub const off_saved_mod_ymm: i32 = 544; // 32 (cached rem from paired fdiv/fmod)
pub const off_node_spills: i32 = 576; // 96 * 32 = 3072
pub const scratch_bytes: i32 = 3648; // 16-byte aligned

pub const VecRuntime = struct {
    recip_init: L,
    recip_store: L,
    fdiv_recip_scalar: L,
    fdiv_var_scalar: L,
    vec_fdiv_mod: L,
    ro_iota0123: L,
    ro_f64_signbit: L,

    pub fn init(a: *A) !VecRuntime {
        return .{
            .recip_init = try a.label(),
            .recip_store = try a.label(),
            .fdiv_recip_scalar = try a.label(),
            .fdiv_var_scalar = try a.label(),
            .vec_fdiv_mod = try a.label(),
            .ro_iota0123 = try a.label(),
            .ro_f64_signbit = try a.label(),
        };
    }

    pub fn emit(self: VecRuntime, a: *A) !void {
        try avx2.emitRecipInitRt(a, self.recip_init);
        try avx2.emitRecipStoreRt(a, self.recip_store, self.recip_init);
        try avx2.emitFloorDivRecipScalarRt(a, self.fdiv_recip_scalar);
        try avx2.emitFloorDivVarScalarRt(a, self.fdiv_var_scalar);
        try avx2.emitVecFloorDivModRt(a, self.vec_fdiv_mod);

        a.bind(self.ro_iota0123);
        const iota = [_]i64{ 0, 1, 2, 3 };
        try rt.raw(a, std.mem.asBytes(&iota));

        a.bind(self.ro_f64_signbit);
        const sign = [_]u64{ 0x8000_0000_0000_0000, 0x8000_0000_0000_0000, 0x8000_0000_0000_0000, 0x8000_0000_0000_0000 };
        try rt.raw(a, std.mem.asBytes(&sign));
    }
};

pub const FrameAccess = struct {
    prog: *const ef.Program,
    pi: *const ef.ProtoInfo,
    reg_base: i32,
    arena_off: i32,
    vec_base: i32, // offset from r12 to scratch_bytes block
    al: alloc.Labels,
    t: trt.Labels,
    vrt: VecRuntime,
    xrt_lbls: xrt.Labels,
    oom_lbl: L,

    fn slotOff(self: FrameAccess, reg: u16) i32 {
        return self.reg_base - @as(i32, reg) * 16;
    }

    /// Load VM register `reg` -> `rax = bits`, `rdx = tag`. Clobbers `rcx`.
    fn loadReg(self: FrameAccess, a: *A, reg: u16) !void {
        const off = self.slotOff(reg);
        if (reg < self.pi.is_captured.len and self.pi.is_captured[reg]) {
            try a.movRegMem(.rcx, .rbp, off);
            try a.movRegMem(.rax, .rcx, 0);
            try a.movRegMem(.rdx, .rcx, 8);
        } else {
            try a.movRegMem(.rax, .rbp, off);
            if (self.pi.singleStaticTag(reg)) |st| {
                try a.movRegImm32(.rdx, st);
            } else {
                try a.movRegMem(.rdx, .rbp, off + 8);
            }
        }
    }

    /// Store `(rax = bits, rdx = tag)` into VM register `reg`. Clobbers `rcx`.
    fn storeReg(self: FrameAccess, a: *A, reg: u16) !void {
        const off = self.slotOff(reg);
        if (reg < self.pi.is_captured.len and self.pi.is_captured[reg]) {
            try a.movRegMem(.rcx, .rbp, off);
            try a.movMemReg(.rcx, 0, .rax);
            try a.movMemReg(.rcx, 8, .rdx);
        } else {
            try a.movMemReg(.rbp, off, .rax);
            try a.movMemReg(.rbp, off + 8, .rdx);
        }
    }

    /// Load upvalue `up_idx` -> `rax = bits`, `rdx = tag`. Clobbers `rcx`.
    fn loadUpval(self: FrameAccess, a: *A, up_idx: u16) !void {
        _ = self;
        // Active closure pointer sits at [rbp - 8] in callees; upval cells start at +16.
        try a.movRegMem(.rcx, .rbp, -8);
        try a.movRegMem(.rcx, .rcx, 16 + @as(i32, up_idx) * 8);
        try a.movRegMem(.rax, .rcx, 0);
        try a.movRegMem(.rdx, .rcx, 8);
    }
};

fn nodeYmm(idx: pl.NodeIdx) ?Ymm {
    if (idx < 8) return @fromBackingInt(@intCast(idx));
    return null;
}

fn accYmm(ri: usize) Ymm {
    return @fromBackingInt(@intCast(@as(u4, @intCast(8 + ri))));
}

fn spillOff(vec_base: i32, idx: pl.NodeIdx) i32 {
    return vec_base + off_node_spills + @as(i32, idx) * 32;
}

/// Read node `ni` into a YMM register (either its resident `ymm0..ymm7` or loaded into `fallback_reg`).
fn getNodeYmm(a: *A, vec_base: i32, ni: pl.NodeIdx, resident: *const [pl.max_vec_nodes]i8, fallback: Ymm) !Ymm {
    const r = resident[ni];
    if (r >= 0) return @fromBackingInt(@intCast(@as(u4, @intCast(r))));
    try avx2.vmovdquLoad(a, fallback, .r12, spillOff(vec_base, ni));
    return fallback;
}

/// Emit the full 4-wide AVX2 fast path for `vp` right after `for_prep` has confirmed:
/// - `R[for_base]`, `R[for_base+1]`, `R[for_base+2]` are normalized (`init`, `limit`, `step`).
/// - At least 1 iteration will execute (0-trip loops already jumped to `loop_exit_lbl`).
///
/// Control flow contract:
/// - If any preheader guard fails (non-int init/limit/step, `step != 1`, `< 4` trips,
///   tag mismatch, divisor == 0, alias overlap `0 < diff < 32`, non-dense table):
///   falls through / jumps directly to `scalar_body_lbl` with zero visible side effects!
/// - Otherwise runs 4-wide AVX2 chunks `[i, i+1, i+2, i+3]` while `i + 3 <= limit`,
///   commits reductions + fresh array counts + `R[for_base]`/`R[for_base+3]` + `vzeroupper`,
///   then jumps to `scalar_body_lbl` if `i <= limit` (exact 0..3 tail or mid-loop bailout)
///   or to `loop_exit_lbl` if `i > limit`!
pub fn emitVecLoop(
    a: *A,
    fa: FrameAccess,
    vp: *const pl.VecLoopPlan,
    scalar_body_lbl: L,
    loop_exit_lbl: L,
) !void {
    const vb = fa.vec_base;
    const bail_pre = try a.label();
    const vec_loop = try a.label();
    const vec_done = try a.label();

    // -----------------------------------------------------------------------
    // 1. Check for_num control regs: init, limit, step all TAG_I64, step == 1,
    //    limit - init >= 3 (at least 4 elements).
    // -----------------------------------------------------------------------
    try fa.loadReg(a, vp.for_base + 2); // step
    try a.cmpRegImm32(.rdx, ef.tag_i64);
    try a.jcc(.ne, scalar_body_lbl);
    try a.cmpRegImm32(.rax, 1);
    try a.jcc(.ne, scalar_body_lbl);

    try fa.loadReg(a, vp.for_base + 1); // limit
    try a.cmpRegImm32(.rdx, ef.tag_i64);
    try a.jcc(.ne, scalar_body_lbl);
    try a.movMemReg(.r12, vb + off_limit, .rax); // save limit
    try a.movRegReg(.r8, .rax); // r8 = limit

    try fa.loadReg(a, vp.for_base); // init
    try a.cmpRegImm32(.rdx, ef.tag_i64);
    try a.jcc(.ne, scalar_body_lbl);
    try a.movRegReg(.r9, .rax); // r9 = init

    // Require limit >= init + 3 and init >= 1 (with min_off/max_off bounds)
    var global_min_off: i32 = 0;
    var global_max_off: i32 = 0;
    for (vp.reads[0..vp.read_count]) |rd| {
        if (rd.off < global_min_off) global_min_off = rd.off;
        if (rd.off > global_max_off) global_max_off = rd.off;
    }
    for (vp.stores[0..vp.store_count]) |st| {
        if (st.off < global_min_off) global_min_off = st.off;
        if (st.off > global_max_off) global_max_off = st.off;
    }

    // Check init + global_min_off >= 1
    try a.movRegReg(.rax, .r9);
    if (global_min_off != 0) try a.addRegImm32(.rax, global_min_off);
    try a.cmpRegImm32(.rax, 1);
    try a.jcc(.l, scalar_body_lbl);

    // Check limit + global_max_off <= 0x3fffffff (safe u32 array index)
    try a.movRegReg(.rax, .r8);
    if (global_max_off != 0) try a.addRegImm32(.rax, global_max_off);
    try a.cmpRegImm32(.rax, 0x3fff_ffff);
    try a.jcc(.g, scalar_body_lbl);

    // Check limit - 3 >= init (vec_limit = limit - 3)
    try a.movRegReg(.rax, .r8);
    try a.subRegImm32(.rax, 3);
    try a.cmpRegReg(.rax, .r9);
    try a.jcc(.l, scalar_body_lbl);
    try a.movMemReg(.r12, vb + off_vec_limit, .rax);

    // Save rbx (we use rbx = i inside preheader/loop)
    try a.movMemReg(.r12, vb + off_saved_rbx, .rbx);
    try a.movRegReg(.rbx, .r9); // rbx = init

    // -----------------------------------------------------------------------
    // 2. Evaluate & type-check all LIVE loop-invariant scalars (regs, upvals, fields)
    // -----------------------------------------------------------------------
    var live_node: [pl.max_vec_nodes]bool = @splat(false);
    var live_inv: [pl.max_vec_invs]bool = @splat(false);
    for (vp.stores[0..vp.store_count]) |st| live_node[st.val] = true;
    for (vp.reduces[0..vp.reduce_count]) |red| live_node[red.val] = true;
    for (vp.divs[0..vp.div_count]) |dv| live_inv[dv.inv_idx] = true;
    {
        var ni: usize = vp.node_count;
        while (ni > 0) {
            ni -= 1;
            if (!live_node[ni]) continue;
            switch (vp.nodes[ni].op) {
                .ind_var, .arr_load => {},
                .inv => |ii| live_inv[ii] = true,
                inline .int_add, .int_sub, .int_mul, .int_band, .int_bor, .int_bxor, .fp_add, .fp_sub, .fp_mul, .fp_div => |b| {
                    live_node[b.a] = true;
                    live_node[b.b] = true;
                },
                .int_neg, .int_abs, .fp_neg, .fp_abs, .fp_sqrt, .int_to_f64 => |u| live_node[u] = true,
                inline .int_shl_k, .int_shr_k => |s| live_node[s.a] = true,
                inline .int_fdiv, .int_fmod => |d| {
                    live_node[d.a] = true;
                    live_inv[vp.divs[d.div_idx].inv_idx] = true;
                },
                inline .int_select, .fp_select => |sel| {
                    live_node[sel.cl] = true;
                    live_node[sel.cr] = true;
                    live_node[sel.vt] = true;
                    live_node[sel.vf] = true;
                },
            }
        }
    }
    for (vp.invs[0..vp.inv_count], 0..) |inv, ii| {
        if (!live_inv[ii]) continue;
        switch (inv.src) {
            .const_i64 => |v| {
                try a.movRegImm64(.rax, @bitCast(v));
                if (inv.kind == .float64) {
                    try avx2.vcvtsi2sdGpr(a, .ymm0, .ymm0, .rax);
                    try avx2.vmovqToGpr(a, .rax, .ymm0);
                }
            },
            .const_f64 => |fv| {
                try a.movRegImm64(.rax, @bitCast(fv));
            },
            .reg => |r| {
                try fa.loadReg(a, r);
                try emitCoerceInv(a, inv.kind, bail_pre);
            },
            .upval => |u| {
                try fa.loadUpval(a, u);
                try emitCoerceInv(a, inv.kind, bail_pre);
            },
            .field => |fld| {
                try fa.loadReg(a, fld.tbl_reg);
                try a.cmpRegImm32(.rdx, ef.tag_table);
                try a.jcc(.ne, bail_pre);
                const sites_m = if (fld.tbl_reg < fa.pi.reg_sites.len) fa.pi.reg_sites[fld.tbl_reg] else 0;
                switch (fa.prog.flatFieldLookup(sites_m, fld.str_id)) {
                    .slot => |slot| {
                        const foff: i32 = @as(i32, slot) * 16;
                        if (fa.prog.flatFieldSingleTag(sites_m, fld.str_id)) |ftag| {
                            try a.movRegImm32(.rdx, ftag);
                        } else {
                            try a.movRegMem(.rdx, .rax, foff + 8);
                        }
                        try a.movRegMem(.rax, .rax, foff);
                    },
                    .missing => {
                        try a.jmp(bail_pre);
                    },
                    .dynamic => {
                        try a.movRegReg(.rdi, .rax);
                        try a.movRegImm32(.rsi, @intCast(fld.str_id));
                        try a.movRegImm32(.rdx, ef.tag_str);
                        try rt.call(a, fa.t.table_get);
                    },
                }
                try emitCoerceInv(a, inv.kind, bail_pre);
            },
        }
        try a.movMemReg(.r12, vb + off_inv_vals + @as(i32, @intCast(ii)) * 8, .rax);
    }

    // -----------------------------------------------------------------------
    // 3. Validate divisors (d == 0 -> bail to scalar for exact VM fault) & init reciprocals
    // -----------------------------------------------------------------------
    for (vp.divs[0..vp.div_count], 0..) |dv, di| {
        try a.movRegMem(.rdi, .r12, vb + off_inv_vals + @as(i32, dv.inv_idx) * 8);
        try alloc.testRegReg(a, .rdi, .rdi);
        try a.jcc(.e, bail_pre);
        try alloc.leaRegMem(a, .rsi, .r12, vb + off_div_recips + @as(i32, @intCast(di)) * 32);
        try rt.call(a, fa.vrt.recip_store);
    }

    // -----------------------------------------------------------------------
    // 4. Validate all reduction accumulator initial tags before touching any array
    // -----------------------------------------------------------------------
    for (vp.reduces[0..vp.reduce_count], 0..) |red, ri| {
        try fa.loadReg(a, red.acc_reg);
        if (red.kind == .f64_ordered_add) {
            if (red.rhs_is_fp) {
                try emitCoerceInv(a, .float64, bail_pre);
            } else {
                try a.cmpRegImm32(.rdx, ef.tag_f64);
                try a.jcc(.ne, bail_pre);
            }
            try avx2.vmovqFromGpr(a, accYmm(ri), .rax);
        } else {
            try a.cmpRegImm32(.rdx, ef.tag_i64);
            try a.jcc(.ne, bail_pre);
            try avx2.vpxor(a, accYmm(ri), accYmm(ri), accYmm(ri));
        }
    }

    // -----------------------------------------------------------------------
    // 5. Validate all arrays (pass 1: checks ONLY, zero allocations yet!)
    //    `arr_fresh[ai]` = 0 (existing dense) or 1 (needs fresh pre-alloc)
    // -----------------------------------------------------------------------
    var arr_is_read: [8]bool = @splat(false);
    var arr_read_i64: [8]bool = @splat(false);
    var arr_read_f64: [8]bool = @splat(false);
    var arr_write_i64: [8]bool = @splat(false);
    var arr_write_f64: [8]bool = @splat(false);
    var arr_min_off: [8]i32 = @splat(0);
    var arr_max_off: [8]i32 = @splat(0);
    var arr_static_unboxed: [8]ef.ArrayKind = @splat(.boxed9);
    for (vp.reads[0..vp.read_count]) |rd| {
        arr_is_read[rd.arr_inv] = true;
        if (rd.kind == .float64) arr_read_f64[rd.arr_inv] = true else arr_read_i64[rd.arr_inv] = true;
        if (rd.off < arr_min_off[rd.arr_inv]) arr_min_off[rd.arr_inv] = rd.off;
        if (rd.off > arr_max_off[rd.arr_inv]) arr_max_off[rd.arr_inv] = rd.off;
    }
    for (vp.stores[0..vp.store_count]) |st| {
        if (st.kind == .float64) arr_write_f64[st.arr_inv] = true else arr_write_i64[st.arr_inv] = true;
        if (st.off < arr_min_off[st.arr_inv]) arr_min_off[st.arr_inv] = st.off;
        if (st.off > arr_max_off[st.arr_inv]) arr_max_off[st.arr_inv] = st.off;
    }

    for (0..vp.arr_count) |ai| {
        const tbl_reg = vp.arr_regs[ai];
        const sites_m = if (tbl_reg < fa.pi.reg_sites.len) fa.pi.reg_sites[tbl_reg] else 0;
        const static_uk = fa.prog.unboxedKindMask(sites_m);
        // Only treat statically unboxed if every read/write on this array matches!
        if (static_uk == .unboxed_i64 and !arr_write_f64[ai]) {
            arr_static_unboxed[ai] = .unboxed_i64;
        } else if (static_uk == .unboxed_f64 and !arr_write_i64[ai] and !arr_read_i64[ai]) {
            arr_static_unboxed[ai] = .unboxed_f64;
        }

        try fa.loadReg(a, tbl_reg);
        try a.cmpRegImm32(.rdx, ef.tag_table);
        try a.jcc(.ne, bail_pre);
        try a.movMemReg(.r12, vb + off_arr_hdrs + @as(i32, @intCast(ai)) * 8, .rax);
        try a.movMemImm32(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 0);

        // Require ext_hashed == 0
        try a.movRegMem32(.rcx, .rax, trt.hdr_ext_hashed);
        try alloc.testRegReg(a, .rcx, .rcx);
        try a.jcc(.ne, bail_pre);

        // Validate unboxed flags vs required read/write kinds!
        // `r11` = runtime tag mode: 0 = unboxed exact match, 1 = unboxed_i64 read as f64, 2 = boxed9
        const flags_ok = try a.label();
        try a.movzxRegMem16(.r8, .rax, trt.hdr_flags);
        try a.andRegImm32(.r8, xrt.flag_unboxed_mask);
        if (arr_static_unboxed[ai] == .unboxed_i64) {
            try a.cmpRegImm32(.r8, xrt.flag_unboxed_i64);
            try a.jcc(.ne, bail_pre);
            try a.movRegImm32(.r11, if (arr_read_f64[ai] and !arr_read_i64[ai]) 1 else 0);
        } else if (arr_static_unboxed[ai] == .unboxed_f64) {
            try a.cmpRegImm32(.r8, xrt.flag_unboxed_f64);
            try a.jcc(.ne, bail_pre);
            try a.xorRegReg(.r11, .r11);
        } else {
            const not_unboxed = try a.label();
            try alloc.testRegReg(a, .r8, .r8);
            try a.jcc(.e, not_unboxed);
            // Runtime unboxed array on mixed/generic param: check compatibility!
            if (arr_write_i64[ai] or arr_read_i64[ai]) {
                if (arr_write_f64[ai]) try a.jmp(bail_pre);
                try a.cmpRegImm32(.r8, xrt.flag_unboxed_i64);
                try a.jcc(.ne, bail_pre);
                try a.xorRegReg(.r11, .r11);
                try a.jmp(flags_ok);
            } else if (arr_write_f64[ai]) {
                try a.cmpRegImm32(.r8, xrt.flag_unboxed_f64);
                try a.jcc(.ne, bail_pre);
                try a.xorRegReg(.r11, .r11);
                try a.jmp(flags_ok);
            } else {
                // Read-only float64 array: accept unboxed_f64 (mode 0) OR unboxed_i64 (mode 1)!
                const is_u_f64 = try a.label();
                try a.cmpRegImm32(.r8, xrt.flag_unboxed_f64);
                try a.jcc(.e, is_u_f64);
                try a.movRegImm32(.r11, 1);
                try a.jmp(flags_ok);
                a.bind(is_u_f64);
                try a.xorRegReg(.r11, .r11);
                try a.jmp(flags_ok);
            }
            a.bind(not_unboxed);
            try a.movRegImm32(.r11, 2);
            a.bind(flags_ok);
        }

        // max_idx = limit + arr_max_off[ai]
        try a.movRegMem(.rdx, .r12, vb + off_limit);
        if (arr_max_off[ai] != 0) try a.addRegImm32(.rdx, arr_max_off[ai]);

        const arr_ok = try a.label();
        const try_fresh = try a.label();
        // Existing dense check: ext_size > max_idx && max_idx < arr_cap
        try a.movRegMem32(.rcx, .rax, trt.hdr_ext_size);
        try a.cmpRegReg(.rcx, .rdx);
        try a.jcc(.be, try_fresh);
        try a.movRegMem32(.rcx, .rax, trt.hdr_arr_cap);
        try a.cmpRegReg(.rcx, .rdx);
        try a.jcc(.be, try_fresh);
        // Existing dense OK: save bits & tags (0/1 for unboxed, ptr for boxed9)
        try a.movRegMem(.rsi, .rax, trt.hdr_arr_buf);
        try a.movMemReg(.r12, vb + off_arr_bits + @as(i32, @intCast(ai)) * 8, .rsi);
        const save_unboxed_tag = try a.label();
        try a.cmpRegImm32(.r11, 2);
        try a.jcc(.ne, save_unboxed_tag);
        try a.shlRegImm8(.rcx, 3); // 8 * arr_cap
        try a.addRegReg(.rsi, .rcx);
        try a.movMemReg(.r12, vb + off_arr_tags + @as(i32, @intCast(ai)) * 8, .rsi);
        try a.jmp(arr_ok);
        a.bind(save_unboxed_tag);
        try a.movMemReg(.r12, vb + off_arr_tags + @as(i32, @intCast(ai)) * 8, .r11);
        try a.jmp(arr_ok);

        a.bind(try_fresh);
        if (!arr_is_read[ai] and arr_min_off[ai] == 0 and arr_max_off[ai] == 0) {
            // Require hash_live == 0 and distinct header from earlier arrays
            try a.movRegMem32(.rcx, .rax, trt.hdr_hash_live);
            try alloc.testRegReg(a, .rcx, .rcx);
            try a.jcc(.ne, bail_pre);
            for (0..ai) |prev| {
                try a.movRegMem(.rcx, .r12, vb + off_arr_hdrs + @as(i32, @intCast(prev)) * 8);
                try a.cmpRegReg(.rax, .rcx);
                try a.jcc(.e, bail_pre);
            }
            // Case A: Existing buffer already big enough (`arr_cap > max_idx`) and contiguous prefix (`ext_size >= init` OR empty `init == 1 && arr_live == 0`)!
            const try_alloc_fresh = try a.label();
            const reuse_buf = try a.label();
            try a.movRegMem32(.rcx, .rax, trt.hdr_arr_cap);
            try a.cmpRegReg(.rcx, .rdx);
            try a.jcc(.be, try_alloc_fresh);
            try a.movRegMem32(.rsi, .rax, trt.hdr_ext_size);
            try a.cmpRegReg(.rsi, .rbx);
            try a.jcc(.ae, reuse_buf);
            try a.cmpRegImm32(.rbx, 1);
            try a.jcc(.ne, bail_pre);
            try a.movRegMem32(.rsi, .rax, trt.hdr_arr_live);
            try alloc.testRegReg(a, .rsi, .rsi);
            try a.jcc(.ne, bail_pre);
            a.bind(reuse_buf);
            try a.movRegMem(.rsi, .rax, trt.hdr_arr_buf);
            try a.movMemReg(.r12, vb + off_arr_bits + @as(i32, @intCast(ai)) * 8, .rsi);
            try a.movMemImm32(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 2);
            const reuse_u_tag = try a.label();
            try a.cmpRegImm32(.r11, 2);
            try a.jcc(.ne, reuse_u_tag);
            try a.shlRegImm8(.rcx, 3);
            try a.addRegReg(.rsi, .rcx);
            try a.movMemReg(.r12, vb + off_arr_tags + @as(i32, @intCast(ai)) * 8, .rsi);
            try a.jmp(arr_ok);
            a.bind(reuse_u_tag);
            try a.movMemReg(.r12, vb + off_arr_tags + @as(i32, @intCast(ai)) * 8, .r11);
            try a.jmp(arr_ok);

            // Case B/C/D:
            //   mode 1: fresh empty (`init == 1 && arr_live == 0 && arr_cap == 0`)
            //   mode 3: fresh empty undersized (`init == 1 && arr_live == 0 && arr_cap > 0`)
            //   mode 4: contiguous prefix-filled undersized (`ext_size >= init && arr_live > 0`, e.g. `out[1]=...; for i=2,n-1`)
            a.bind(try_alloc_fresh);
            const check_prefix_grow = try a.label();
            const fresh_has_old = try a.label();
            try a.cmpRegImm32(.rbx, 1);
            try a.jcc(.ne, check_prefix_grow);
            try a.movRegMem32(.rcx, .rax, trt.hdr_arr_live);
            try alloc.testRegReg(a, .rcx, .rcx);
            try a.jcc(.ne, check_prefix_grow);
            try a.movRegMem32(.rcx, .rax, trt.hdr_arr_cap);
            try alloc.testRegReg(a, .rcx, .rcx);
            try a.jcc(.ne, fresh_has_old);
            try a.movMemImm32(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 1);
            try a.jmp(arr_ok);
            a.bind(fresh_has_old);
            try a.movMemImm32(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 3);
            try a.jmp(arr_ok);
            a.bind(check_prefix_grow);
            try a.movRegMem32(.rsi, .rax, trt.hdr_ext_size);
            try a.cmpRegReg(.rsi, .rbx);
            try a.jcc(.b, bail_pre);
            try a.movMemImm32(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 4);
        } else {
            try a.jmp(bail_pre);
        }
        a.bind(arr_ok);
    }

    // -----------------------------------------------------------------------
    // 6. Runtime Alias Guard BEFORE any fresh allocation (zero wasted allocs!)
    //    For every (store s, read r): if same hdr (or overlapping bits), check `0 < diff < 32`.
    //    For every (store s1, store s2) with s1 != s2: if same hdr and |off1 - off2| < 4 -> bail!
    // -----------------------------------------------------------------------
    for (vp.stores[0..vp.store_count], 0..) |st, si| {
        for (vp.reads[0..vp.read_count]) |rd| {
            // If st.arr_inv is fresh, its header is guaranteed distinct from every read array above;
            // still safe to check hdr equality first: if hdr_w == hdr_r, diff = (st.off - rd.off) * 8!
            // Checking raw byte offset on hdr_w == hdr_r is EVEN faster and handles fresh arrays cleanly!
            const diff_elems: i32 = @as(i32, st.off) - @as(i32, rd.off);
            if (diff_elems > 0 and diff_elems < 4) {
                // Forward loop-carried overlap if same table! Bail if hdrs equal.
                try a.movRegMem(.rax, .r12, vb + off_arr_hdrs + @as(i32, st.arr_inv) * 8);
                try a.movRegMem(.rcx, .r12, vb + off_arr_hdrs + @as(i32, rd.arr_inv) * 8);
                try a.cmpRegReg(.rax, .rcx);
                try a.jcc(.e, bail_pre);
            }
        }
        for (vp.stores[0..vp.store_count], 0..) |st2, sj| {
            if (sj <= si) continue;
            const d: i32 = @as(i32, st.off) - @as(i32, st2.off);
            if (d > -4 and d < 4) {
                try a.movRegMem(.rax, .r12, vb + off_arr_hdrs + @as(i32, st.arr_inv) * 8);
                try a.movRegMem(.rcx, .r12, vb + off_arr_hdrs + @as(i32, st2.arr_inv) * 8);
                try a.cmpRegReg(.rax, .rcx);
                try a.jcc(.e, bail_pre);
            }
        }
    }

    // -----------------------------------------------------------------------
    // 7. Pass 2: Pre-allocate fresh write-only arrays (all guards already passed!)
    //    Allocates `cap * 8` bytes for unboxed arrays (ZERO tag overhead!) and `cap * 9` for boxed9.
    // -----------------------------------------------------------------------
    for (0..vp.arr_count) |ai| {
        if (!arr_is_read[ai] and arr_min_off[ai] == 0 and arr_max_off[ai] == 0) {
            const skip_alloc = try a.label();
            const no_free_old = try a.label();
            const alloc_boxed = try a.label();
            const do_alloc_call = try a.label();
            const set_boxed_tags = try a.label();
            const mode_val_is_4_thp = try a.label();
            const done_prefix_thp = try a.label();
            const mode_val_is_4_arena = try a.label();
            const skip_boxed_tag_copy = try a.label();
            const done_prefix_arena = try a.label();
            try a.movRegMem(.rax, .r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8);
            try a.cmpRegImm32(.rax, 1);
            try a.jcc(.e, no_free_old);
            try a.cmpRegImm32(.rax, 4);
            try a.jcc(.e, no_free_old); // mode 4 frees old buffer AFTER copying [1..arr_live]!
            try a.cmpRegImm32(.rax, 3);
            try a.jcc(.ne, skip_alloc);

            // Free undersized old empty buffer before replacing it (mode 3; handles mmap + arena + boxed9)
            try a.movRegMem(.rsi, .r12, vb + off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
            try alloc.leaRegMem(a, .rdi, .r12, fa.arena_off);
            try rt.call(a, fa.xrt_lbls.rt_uarr_free_buf);

            a.bind(no_free_old);
            try a.movRegMem(.r8, .r12, vb + off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
            try a.movzxRegMem16(.r9, .r8, trt.hdr_flags);
            try a.movRegMem(.r10, .r12, vb + off_limit);
            // Direct anonymous mmap for >= 32 KiB (`limit >= 4096`) unboxed arrays (MADV_HUGEPAGE only at >= 2 MiB):
            // avoids monotonic arena bump-chunk bloat AND gives exact 2 MiB alignment at >= 2 MiB!
            const alloc_arena_path = try a.label();
            try a.testRegImm32(.r9, xrt.flag_unboxed_mask);
            try a.jcc(.e, alloc_arena_path);
            try a.cmpRegImm32(.r10, 4096);
            try a.jcc(.b, alloc_arena_path);
            try a.push(.r10); // limit
            try a.push(.r9); // flags (2 pushes keep 16B stack alignment)
            try alloc.leaRegMem(a, .rdi, .r12, fa.arena_off);
            try a.movRegReg(.rsi, .r10);
            try rt.call(a, fa.xrt_lbls.rt_uarr_alloc_thp);
            try a.pop(.r9);
            try a.pop(.rcx); // limit
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.e, fa.oom_lbl);
            try a.addRegImm32(.rcx, 1); // arr_cap = limit + 1
            try a.movRegMem(.rdx, .r12, vb + off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
            // If mode 4: preserve [1..arr_live] into new buffer and immediately free old buffer!
            try a.cmpQwordMemImm8(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 4);
            try a.jcc(.e, mode_val_is_4_thp);
            try a.jmp(done_prefix_thp);
            a.bind(mode_val_is_4_thp);
            try a.push(.rax); // new_buf
            try a.push(.rcx); // new_cap
            try a.push(.r9); // flags
            try a.push(.rdx); // hdr (4 pushes -> 16B aligned)
            try alloc.leaRegMem(a, .rdi, .rax, 8);
            try a.movRegMem(.rsi, .rdx, trt.hdr_arr_buf);
            try a.addRegImm32(.rsi, 8);
            try a.movRegMem32(.rcx, .rdx, trt.hdr_arr_live);
            try a.code.appendSlice(a.gpa, &.{ 0xf3, 0x48, 0xa5 }); // rep movsq
            try a.movRegMem(.rsi, .rsp, 0); // hdr
            try alloc.leaRegMem(a, .rdi, .r12, fa.arena_off);
            try rt.call(a, fa.xrt_lbls.rt_uarr_free_buf);
            try a.pop(.rdx);
            try a.pop(.r9);
            try a.pop(.rcx);
            try a.pop(.rax);
            a.bind(done_prefix_thp);
            try a.movMemReg(.rdx, trt.hdr_arr_buf, .rax);
            try a.movMemReg32(.rdx, trt.hdr_arr_cap, .rcx);
            try a.movMemImm32(.rdx, trt.hdr_ext_thresh, 4);
            try a.orRegImm32(.r9, xrt.flag_uarr_thp);
            try a.storeMemReg(.rdx, 2, trt.hdr_flags, .r9);
            try a.movMemReg(.r12, vb + off_arr_bits + @as(i32, @intCast(ai)) * 8, .rax);
            try a.movMemImm32(.r12, vb + off_arr_tags + @as(i32, @intCast(ai)) * 8, 0);
            try a.jmp(skip_alloc);

            a.bind(alloc_arena_path);
            // cap = align16(limit + 1), min 16
            try a.movRegReg(.rax, .r10);
            try a.addRegImm32(.rax, 16);
            try a.andRegImm32(.rax, -16);
            const cap_ok = try a.label();
            try a.cmpRegImm32(.rax, 16);
            try a.jcc(.ae, cap_ok);
            try a.movRegImm32(.rax, 16);
            a.bind(cap_ok);
            try a.push(.rax); // cap
            try a.push(.r9); // flags (2 pushes keep 16B stack alignment!)
            try a.testRegImm32(.r9, xrt.flag_unboxed_mask);
            try a.jcc(.e, alloc_boxed);
            // Unboxed: bytes = cap * 8
            try a.movRegReg(.rsi, .rax);
            try a.shlRegImm8(.rsi, 3);
            try a.jmp(do_alloc_call);
            a.bind(alloc_boxed);
            // Boxed9: bytes = cap * 9
            try a.movRegReg(.rsi, .rax);
            try a.shlRegImm8(.rsi, 3);
            try a.addRegReg(.rsi, .rax);
            a.bind(do_alloc_call);
            try alloc.leaRegMem(a, .rdi, .r12, fa.arena_off);
            try a.xorRegReg(.rdx, .rdx);
            try rt.call(a, fa.al.alloc_zero);
            try a.pop(.r9); // flags
            try a.pop(.rcx); // cap
            try alloc.testRegReg(a, .rax, .rax);
            try a.jcc(.e, fa.oom_lbl);

            // Initialize TableHeader fields (if mode 4, preserve [1..arr_live] and free old buffer first!)
            try a.movRegMem(.rdx, .r12, vb + off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
            try a.cmpQwordMemImm8(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 4);
            try a.jcc(.e, mode_val_is_4_arena);
            try a.jmp(done_prefix_arena);
            a.bind(mode_val_is_4_arena);
            try a.push(.rax); // new_buf
            try a.push(.rcx); // new_cap
            try a.push(.r9); // flags
            try a.push(.rdx); // hdr (4 pushes -> 16B aligned)
            // Copy [1..arr_live] qwords
            try alloc.leaRegMem(a, .rdi, .rax, 8);
            try a.movRegMem(.rsi, .rdx, trt.hdr_arr_buf);
            try a.addRegImm32(.rsi, 8);
            try a.movRegMem32(.rcx, .rdx, trt.hdr_arr_live);
            try a.code.appendSlice(a.gpa, &.{ 0xf3, 0x48, 0xa5 }); // rep movsq
            // If boxed9, also copy [1..arr_live] tag bytes
            try a.movRegMem(.r9, .rsp, 8);
            try a.testRegImm32(.r9, xrt.flag_unboxed_mask);
            try a.jcc(.ne, skip_boxed_tag_copy);
            try a.movRegMem(.rax, .rsp, 24); // new_buf
            try a.movRegMem(.rcx, .rsp, 16); // new_cap
            try a.leaRegMemSib(.rdi, .rax, .rcx, 8, 1);
            try a.movRegMem(.rdx, .rsp, 0); // hdr
            try a.movRegMem(.r8, .rdx, trt.hdr_arr_buf);
            try a.movRegMem32(.rcx, .rdx, trt.hdr_arr_cap);
            try a.leaRegMemSib(.rsi, .r8, .rcx, 8, 1);
            try a.movRegMem32(.rcx, .rdx, trt.hdr_arr_live);
            try a.code.appendSlice(a.gpa, &.{ 0xf3, 0xa4 }); // rep movsb
            a.bind(skip_boxed_tag_copy);
            try a.movRegMem(.rsi, .rsp, 0); // hdr
            try alloc.leaRegMem(a, .rdi, .r12, fa.arena_off);
            try rt.call(a, fa.xrt_lbls.rt_uarr_free_buf);
            try a.pop(.rdx);
            try a.pop(.r9);
            try a.pop(.rcx);
            try a.pop(.rax);
            a.bind(done_prefix_arena);

            try a.movMemReg(.rdx, trt.hdr_arr_buf, .rax);
            try a.movMemReg32(.rdx, trt.hdr_arr_cap, .rcx);
            try a.movMemImm32(.rdx, trt.hdr_ext_thresh, 4);

            try a.movMemReg(.r12, vb + off_arr_bits + @as(i32, @intCast(ai)) * 8, .rax);
            try a.testRegImm32(.r9, xrt.flag_unboxed_mask);
            try a.jcc(.e, set_boxed_tags);
            try a.movMemImm32(.r12, vb + off_arr_tags + @as(i32, @intCast(ai)) * 8, 0);
            try a.jmp(skip_alloc);
            a.bind(set_boxed_tags);
            try a.shlRegImm8(.rcx, 3);
            try a.addRegReg(.rax, .rcx);
            try a.movMemReg(.r12, vb + off_arr_tags + @as(i32, @intCast(ai)) * 8, .rax);
            a.bind(skip_alloc);
        }
    }

    // -----------------------------------------------------------------------
    // 8. Static register assignment for VecNodes (`ymm0..ymm7`, spill to `off_node_spills`)
    //    Compute last-use of each node so we recycle `ymm0..ymm7` cleanly!
    // -----------------------------------------------------------------------
    var last_use: [pl.max_vec_nodes]u8 = @splat(0);
    for (vp.nodes[0..vp.node_count], 0..) |nd, ni| {
        const u: u8 = @intCast(ni);
        switch (nd.op) {
            .ind_var, .inv, .arr_load => {},
            .int_neg, .int_abs, .fp_neg, .fp_abs, .fp_sqrt, .int_to_f64 => |s| last_use[s] = u,
            inline .int_shl_k, .int_shr_k, .int_fdiv, .int_fmod => |s| last_use[s.a] = u,
            inline .int_add, .int_sub, .int_mul, .int_band, .int_bor, .int_bxor, .fp_add, .fp_sub, .fp_mul, .fp_div => |s| {
                last_use[s.a] = u;
                last_use[s.b] = u;
            },
            inline .int_select, .fp_select => |s| {
                last_use[s.cl] = u;
                last_use[s.cr] = u;
                last_use[s.vt] = u;
                last_use[s.vf] = u;
            },
        }
    }
    for (vp.stores[0..vp.store_count]) |st| last_use[st.val] = vp.node_count;
    for (vp.reduces[0..vp.reduce_count]) |red| last_use[red.val] = vp.node_count;

    // Assign each node a resident YMM (`0..7`) or `-1` (spilled).
    // Note: if `vp.has_int_div`, `vec_fdiv_mod` clobbers `ymm0..ymm7`, so we spill across div calls.
    var resident: [pl.max_vec_nodes]i8 = @splat(-1);
    var reg_owner: [8]i16 = @splat(-1);

    // -----------------------------------------------------------------------
    // 9. 4-Wide AVX2 Main Loop (`rbx = i`, `r10 = limit - 3`)
    // -----------------------------------------------------------------------
    try a.movRegMem(.r10, .r12, vb + off_vec_limit);
    a.bind(vec_loop);
    try a.cmpRegReg(.rbx, .r10);
    try a.jcc(.g, vec_done);

    // Check read array 4-byte tag words ONLY for boxed9 arrays (ZERO per-iter tag checks for unboxed arrays!)
    for (vp.reads[0..vp.read_count]) |rd| {
        if (arr_static_unboxed[rd.arr_inv] != .boxed9) continue;
        const skip_chk = try a.label();
        try a.movRegMem(.rax, .r12, vb + off_arr_tags + @as(i32, rd.arr_inv) * 8);
        try a.cmpRegImm32(.rax, 1);
        try a.jcc(.be, skip_chk);
        const expected_tag4: u32 = if (rd.kind == .float64) 0x02020202 else 0x01010101;
        try avx2.cmpDwordIdxImm32(a, .rax, .rbx, rd.off, expected_tag4);
        try a.jcc(.ne, vec_done);
        a.bind(skip_chk);
    }

    // Track cached paired fdiv/fmod result in this iteration
    var last_div_src: pl.NodeIdx = pl.no_node;
    var last_div_idx: u8 = 0xff;
    @memset(&resident, -1);
    @memset(&reg_owner, -1);

    for (vp.nodes[0..vp.node_count], 0..) |nd, ni_usize| {
        const ni: pl.NodeIdx = @intCast(ni_usize);
        // Free registers whose owner's last_use < ni
        for (0..8) |rk| {
            const own = reg_owner[rk];
            if (own >= 0 and last_use[@intCast(own)] < ni) {
                resident[@intCast(own)] = -1;
                reg_owner[rk] = -1;
            }
        }

        // If this node calls `vec_fdiv_mod`, spill any live `ymm0..ymm7` first!
        const is_div_call = (nd.op == .int_fdiv or nd.op == .int_fmod);
        const reuse_cached_mod = (nd.op == .int_fmod and nd.op.int_fmod.a == last_div_src and nd.op.int_fmod.div_idx == last_div_idx);
        if (is_div_call and !reuse_cached_mod) {
            for (0..8) |rk| {
                const own = reg_owner[rk];
                if (own >= 0) {
                    const oidx: pl.NodeIdx = @intCast(own);
                    try avx2.vmovdquStore(a, .r12, spillOff(vb, oidx), @fromBackingInt(@intCast(@as(u4, @intCast(rk)))));
                    resident[oidx] = -1;
                    reg_owner[rk] = -1;
                }
            }
        }

        // Pick destination YMM from `0..7` (evict farthest-use or slot 0 if all occupied)
        var dst_rk: usize = 0;
        var found_free = false;
        for (0..8) |rk| {
            if (reg_owner[rk] < 0) {
                dst_rk = rk;
                found_free = true;
                break;
            }
        }
        if (!found_free) {
            // Spill slot 0 (or any slot not used as direct operand of this node)
            for (0..8) |rk| {
                const own: pl.NodeIdx = @intCast(reg_owner[rk]);
                if (!nodeUses(nd.op, own)) {
                    dst_rk = rk;
                    break;
                }
            }
            const ev: pl.NodeIdx = @intCast(reg_owner[dst_rk]);
            try avx2.vmovdquStore(a, .r12, spillOff(vb, ev), @fromBackingInt(@intCast(@as(u4, @intCast(dst_rk)))));
            resident[ev] = -1;
            reg_owner[dst_rk] = -1;
        }
        const dst: Ymm = @fromBackingInt(@intCast(@as(u4, @intCast(dst_rk))));

        switch (nd.op) {
            .ind_var => {
                try avx2.vpbroadcastqGpr(a, dst, .rbx);
                try rt.address(a, .rax, fa.vrt.ro_iota0123);
                try avx2.vmovdquLoad(a, .ymm12, .rax, 0);
                try avx2.vpaddq(a, dst, dst, .ymm12);
            },
            .inv => |ii| {
                try a.movRegMem(.rax, .r12, vb + off_inv_vals + @as(i32, ii) * 8);
                try avx2.vpbroadcastqGpr(a, dst, .rax);
            },
            .arr_load => |ri| {
                const rd = vp.reads[ri];
                try a.movRegMem(.rax, .r12, vb + off_arr_bits + @as(i32, rd.arr_inv) * 8);
                if (rd.kind == .float64) {
                    try avx2.vmovupdLoadIdx(a, dst, .rax, .rbx, .x8, @as(i32, rd.off) * 8);
                    if (arr_static_unboxed[rd.arr_inv] == .unboxed_i64) {
                        try avx2.emitCvtI64ToF64Avx2(a, dst, dst, .ymm13, .ymm14, .ymm15);
                    } else if (arr_static_unboxed[rd.arr_inv] == .boxed9) {
                        const no_cvt = try a.label();
                        try a.cmpQwordMemImm8(.r12, vb + off_arr_tags + @as(i32, rd.arr_inv) * 8, 1);
                        try a.jcc(.ne, no_cvt);
                        try avx2.emitCvtI64ToF64Avx2(a, dst, dst, .ymm13, .ymm14, .ymm15);
                        a.bind(no_cvt);
                    }
                } else {
                    try avx2.vmovdquLoadIdx(a, dst, .rax, .rbx, .x8, @as(i32, rd.off) * 8);
                }
            },
            .int_add => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vpaddq(a, dst, ya, yb);
            },
            .int_sub => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vpsubq(a, dst, ya, yb);
            },
            .int_mul => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                if (op.narrow_i32) {
                    try avx2.vpmuldq(a, dst, ya, yb);
                } else {
                    try avx2.emitMul64Wrap(a, dst, ya, yb, .ymm14, .ymm15);
                }
            },
            .int_neg => |s| {
                const ys = try getNodeYmm(a, vb, s, &resident, .ymm12);
                try avx2.vpxor(a, .ymm13, .ymm13, .ymm13);
                try avx2.vpsubq(a, dst, .ymm13, ys);
            },
            .int_abs => |s| {
                const ys = try getNodeYmm(a, vb, s, &resident, .ymm12);
                try avx2.vpxor(a, .ymm13, .ymm13, .ymm13);
                try avx2.vpcmpgtq(a, .ymm14, .ymm13, ys);
                try avx2.vpxor(a, dst, ys, .ymm14);
                try avx2.vpsubq(a, dst, dst, .ymm14);
            },
            .int_band => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vpand(a, dst, ya, yb);
            },
            .int_bor => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vpor(a, dst, ya, yb);
            },
            .int_bxor => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vpxor(a, dst, ya, yb);
            },
            .int_shl_k => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                try avx2.vpsllqImm(a, dst, ya, op.shift);
            },
            .int_shr_k => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                try avx2.vpsrlqImm(a, dst, ya, op.shift);
            },
            .int_fdiv => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm0);
                if (ya != .ymm0) try avx2.vmovdqa(a, .ymm0, ya);
                try alloc.leaRegMem(a, .rdi, .r12, vb + off_div_recips + @as(i32, op.div_idx) * 32);
                try rt.call(a, fa.vrt.vec_fdiv_mod);
                // Cache rem in scratch so an immediately following `int_fmod` with same (a, div_idx) is FREE!
                try avx2.vmovdquStore(a, .r12, vb + off_saved_mod_ymm, .ymm1);
                last_div_src = op.a;
                last_div_idx = op.div_idx;
                if (dst != .ymm0) try avx2.vmovdqa(a, dst, .ymm0);
            },
            .int_fmod => |op| {
                if (reuse_cached_mod) {
                    try avx2.vmovdquLoad(a, dst, .r12, vb + off_saved_mod_ymm);
                } else {
                    const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm0);
                    if (ya != .ymm0) try avx2.vmovdqa(a, .ymm0, ya);
                    try alloc.leaRegMem(a, .rdi, .r12, vb + off_div_recips + @as(i32, op.div_idx) * 32);
                    try rt.call(a, fa.vrt.vec_fdiv_mod);
                    if (dst != .ymm1) try avx2.vmovdqa(a, dst, .ymm1);
                }
            },
            .int_select => |op| {
                // Build 64-bit lane mask in ymm14 (all-1s where cmp(cl, cr) is true)
                const ycl = try getNodeYmm(a, vb, op.cl, &resident, .ymm12);
                const ycr = try getNodeYmm(a, vb, op.cr, &resident, .ymm13);
                switch (op.cmp) {
                    .gt => try avx2.vpcmpgtq(a, .ymm14, ycl, ycr),
                    .lt => try avx2.vpcmpgtq(a, .ymm14, ycr, ycl),
                    .eq => try avx2.vpcmpeqq(a, .ymm14, ycl, ycr),
                    .le => {
                        try avx2.vpcmpgtq(a, .ymm14, ycl, ycr);
                        try avx2.vpcmpeqq(a, .ymm15, .ymm15, .ymm15);
                        try avx2.vpxor(a, .ymm14, .ymm14, .ymm15);
                    },
                    .ge => {
                        try avx2.vpcmpgtq(a, .ymm14, ycr, ycl);
                        try avx2.vpcmpeqq(a, .ymm15, .ymm15, .ymm15);
                        try avx2.vpxor(a, .ymm14, .ymm14, .ymm15);
                    },
                    .ne => {
                        try avx2.vpcmpeqq(a, .ymm14, ycl, ycr);
                        try avx2.vpcmpeqq(a, .ymm15, .ymm15, .ymm15);
                        try avx2.vpxor(a, .ymm14, .ymm14, .ymm15);
                    },
                }
                const yvt = try getNodeYmm(a, vb, op.vt, &resident, .ymm12);
                const yvf = try getNodeYmm(a, vb, op.vf, &resident, .ymm13);
                // dst = (mask & yvt) | (~mask & yvf)
                try avx2.vpand(a, .ymm15, .ymm14, yvt);
                try avx2.vpandn(a, .ymm14, .ymm14, yvf);
                try avx2.vpor(a, dst, .ymm15, .ymm14);
            },
            .fp_add => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vaddpd(a, dst, ya, yb);
            },
            .fp_sub => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vsubpd(a, dst, ya, yb);
            },
            .fp_mul => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vmulpd(a, dst, ya, yb);
            },
            .fp_div => |op| {
                const ya = try getNodeYmm(a, vb, op.a, &resident, .ymm12);
                const yb = try getNodeYmm(a, vb, op.b, &resident, .ymm13);
                try avx2.vdivpd(a, dst, ya, yb);
            },
            .fp_neg => |s| {
                const ys = try getNodeYmm(a, vb, s, &resident, .ymm12);
                try rt.address(a, .rax, fa.vrt.ro_f64_signbit);
                try avx2.vmovdquLoad(a, .ymm13, .rax, 0);
                try avx2.vxorpd(a, dst, ys, .ymm13);
            },
            .fp_abs => |s| {
                const ys = try getNodeYmm(a, vb, s, &resident, .ymm12);
                try rt.address(a, .rax, fa.vrt.ro_f64_signbit);
                try avx2.vmovdquLoad(a, .ymm13, .rax, 0);
                try avx2.vandnpd(a, dst, .ymm13, ys);
            },
            .fp_sqrt => |s| {
                const ys = try getNodeYmm(a, vb, s, &resident, .ymm12);
                try avx2.vsqrtpd(a, dst, ys);
            },
            .fp_select => |op| {
                // Exact IEEE-754 ordered quiet compare (NaN -> false for lt/le/gt/ge/eq, true for ne!)
                const ycl = try getNodeYmm(a, vb, op.cl, &resident, .ymm12);
                const ycr = try getNodeYmm(a, vb, op.cr, &resident, .ymm13);
                const pred: avx2.FpCmp = switch (op.cmp) {
                    .lt => .lt_oq,
                    .le => .le_oq,
                    .gt => .gt_oq,
                    .ge => .ge_oq,
                    .eq => .eq_oq,
                    .ne => .neq_uq,
                };
                try avx2.vcmppd(a, .ymm14, ycl, ycr, pred);
                const yvt = try getNodeYmm(a, vb, op.vt, &resident, .ymm12);
                const yvf = try getNodeYmm(a, vb, op.vf, &resident, .ymm13);
                // vblendvpd(dst, src_false, src_true, mask): preserves -0.0 and NaN payloads!
                try avx2.vblendvpd(a, dst, yvf, yvt, .ymm14);
            },
            .int_to_f64 => |s| {
                const ys = try getNodeYmm(a, vb, s, &resident, .ymm12);
                try avx2.emitCvtI64ToF64Avx2(a, dst, ys, .ymm13, .ymm14, .ymm15);
            },
        }

        resident[ni] = @intCast(dst_rk);
        reg_owner[dst_rk] = @intCast(ni);
    }

    // Emit stores (4 elements + 4 tag bytes each)
    for (vp.stores[0..vp.store_count]) |st| {
        const yv = try getNodeYmm(a, vb, st.val, &resident, .ymm12);
        try a.movRegMem(.rax, .r12, vb + off_arr_bits + @as(i32, st.arr_inv) * 8);
        if (st.kind == .float64) {
            try avx2.vmovupdStoreIdx(a, .rax, .rbx, .x8, @as(i32, st.off) * 8, yv);
        } else {
            try avx2.vmovdquStoreIdx(a, .rax, .rbx, .x8, @as(i32, st.off) * 8, yv);
        }
        if (arr_static_unboxed[st.arr_inv] == .boxed9) {
            const skip_tw = try a.label();
            try a.movRegMem(.rax, .r12, vb + off_arr_tags + @as(i32, st.arr_inv) * 8);
            try a.cmpRegImm32(.rax, 1);
            try a.jcc(.be, skip_tw);
            const tag4: u32 = if (st.kind == .float64) 0x02020202 else 0x01010101;
            try avx2.movDwordIdxImm32(a, .rax, .rbx, st.off, tag4);
            a.bind(skip_tw);
        }
    }

    // Emit reductions (4-lane wrapping i64 or strictly ordered left-to-right vaddsd f64!)
    for (vp.reduces[0..vp.reduce_count], 0..) |red, ri| {
        const yv = try getNodeYmm(a, vb, red.val, &resident, .ymm12);
        const acc = accYmm(ri);
        switch (red.kind) {
            .i64_add => try avx2.vpaddq(a, acc, acc, yv),
            .i64_sub => try avx2.vpsubq(a, acc, acc, yv),
            .i64_xor => try avx2.vpxor(a, acc, acc, yv),
            .f64_ordered_add => try avx2.emitOrderedSumFoldF64(a, acc, yv, .ymm13, .ymm14),
        }
    }

    try a.addRegImm32(.rbx, 4);
    try a.jmp(vec_loop);

    // -----------------------------------------------------------------------
    // 10. Exit / Bailout Commit: fold reductions, update fresh array counts,
    //     `vzeroupper`, update `for_base` & `for_base+3`, jump to tail or exit!
    // -----------------------------------------------------------------------
    a.bind(vec_done);
    for (vp.reduces[0..vp.reduce_count], 0..) |red, ri| {
        const acc = accYmm(ri);
        switch (red.kind) {
            .i64_add, .i64_sub => {
                try avx2.emitHsumI64(a, .r8, acc, .ymm12, .ymm13);
                try fa.loadReg(a, red.acc_reg);
                try a.addRegReg(.rax, .r8);
                try a.movRegImm32(.rdx, ef.tag_i64);
                try fa.storeReg(a, red.acc_reg);
            },
            .i64_xor => {
                try avx2.emitHxorI64(a, .r8, acc, .ymm12, .ymm13);
                try fa.loadReg(a, red.acc_reg);
                try a.xorRegReg(.rax, .r8);
                try a.movRegImm32(.rdx, ef.tag_i64);
                try fa.storeReg(a, red.acc_reg);
            },
            .f64_ordered_add => {
                try avx2.vmovqToGpr(a, .rax, acc);
                try a.movRegImm32(.rdx, ef.tag_f64);
                try fa.storeReg(a, red.acc_reg);
            },
        }
    }

    // Commit fresh-empty array live counts (`arr_live = rbx - 1`, `ext_size = rbx`)
    for (0..vp.arr_count) |ai| {
        if (!arr_is_read[ai] and arr_min_off[ai] == 0 and arr_max_off[ai] == 0) {
            const skip_upd = try a.label();
            try a.cmpQwordMemImm8(.r12, vb + off_arr_fresh + @as(i32, @intCast(ai)) * 8, 0);
            try a.jcc(.e, skip_upd);
            try a.cmpRegImm32(.rbx, 1);
            try a.jcc(.be, skip_upd);
            try a.movRegMem(.rax, .r12, vb + off_arr_hdrs + @as(i32, @intCast(ai)) * 8);
            try a.movRegMem32(.rcx, .rax, trt.hdr_ext_size);
            try a.cmpRegReg(.rbx, .rcx);
            try a.jcc(.be, skip_upd);
            try a.movRegReg(.rcx, .rbx);
            try a.subRegImm32(.rcx, 1);
            try a.movMemReg32(.rax, trt.hdr_arr_live, .rcx);
            try a.movMemReg32(.rax, trt.hdr_ext_size, .rbx);
            a.bind(skip_upd);
        }
    }

    try avx2.vzeroupper(a);

    // Update R[for_base] = rbx, R[for_base + 3] = rbx
    try a.movRegReg(.rax, .rbx);
    try a.movRegImm32(.rdx, ef.tag_i64);
    try fa.storeReg(a, vp.for_base);
    try fa.storeReg(a, vp.for_base + 3);

    // Check if any scalar tail / bailout iterations remain (`rbx <= limit`)
    try a.movRegMem(.rcx, .r12, vb + off_limit);
    try a.cmpRegReg(.rbx, .rcx);
    try a.movRegMem(.rbx, .r12, vb + off_saved_rbx);
    try a.jcc(.le, scalar_body_lbl);
    try a.jmp(loop_exit_lbl);

    // Preheader bailout path (zero state mutated, restore rbx and enter scalar loop at init)
    a.bind(bail_pre);
    try avx2.vzeroupper(a);
    try a.movRegMem(.rbx, .r12, vb + off_saved_rbx);
    try a.jmp(scalar_body_lbl);
}

fn emitCoerceInv(a: *A, kind: pl.ValKind, bail: L) !void {
    if (kind == .int64) {
        try a.cmpRegImm32(.rdx, ef.tag_i64);
        try a.jcc(.ne, bail);
    } else {
        const ok = try a.label();
        try a.cmpRegImm32(.rdx, ef.tag_f64);
        try a.jcc(.e, ok);
        try a.cmpRegImm32(.rdx, ef.tag_i64);
        try a.jcc(.ne, bail);
        try avx2.vcvtsi2sdGpr(a, .ymm0, .ymm0, .rax);
        try avx2.vmovqToGpr(a, .rax, .ymm0);
        a.bind(ok);
    }
}

fn nodeUses(op: pl.NodeOp, idx: pl.NodeIdx) bool {
    return switch (op) {
        .ind_var, .inv, .arr_load => false,
        .int_neg, .int_abs, .fp_neg, .fp_abs, .fp_sqrt, .int_to_f64 => |s| s == idx,
        inline .int_shl_k, .int_shr_k, .int_fdiv, .int_fmod => |s| s.a == idx,
        inline .int_add, .int_sub, .int_mul, .int_band, .int_bor, .int_bxor, .fp_add, .fp_sub, .fp_mul, .fp_div => |s| s.a == idx or s.b == idx,
        inline .int_select, .fp_select => |s| s.cl == idx or s.cr == idx or s.vt == idx or s.vf == idx,
    };
}
