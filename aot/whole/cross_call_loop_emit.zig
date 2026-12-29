//! Whole-program x86-64-v3 code emitter for Phase 3 (`cross-call-loop-v1`).
//!
//! Implements ONLY the 6 admitted general rules from Gate 4 (`decision.md`):
//! - G1: Alias-guarded 4-wide AVX2 integer loops (`vpmuldq` narrow / `3x vpmuludq` wide,
//!       wrapping reductions, exact scalar tails, forward-overlap fallback).
//! - G2a/G2b: Exact Lua signed 64-bit floor-div/mod (`//`, `%`, incl. `INT64_MIN // -1`):
//!       4-wide AVX2 reciprocal (`G2a`), hoisted scalar `mulq` reciprocal + 1-entry
//!       divisor cache across stateful mutations + fast `i32`/`i64` `fdiv_var_scalar` (`G2b`).
//! - G3: Strict non-FMA AVX2 `f64` vectorization (`vmulpd`/`vaddpd`/`vsubpd`/`vdivpd`,
//!       ordered quiet `vcmppd` + `vblendvpd` preserving `-0.0` & NaN payloads) +
//!       strictly ordered left-to-right `vaddsd` fold (zero FMA, zero FP reassociation).
//! - G4: Interprocedural effect/alias closure: selective call inlining with exact
//!       `InlineFrame` tracebacks + cross-call read-only field/array hoisting +
//!       callee-saved register pinning (`rbx`, `r13`, `r14`, `r15`) across out-of-line calls.
//! - G5: Guarded branch dispatch for small closed-set (`<= 8`) callees/tags (never eager
//!       all-arm `cmov`), reserving `cmov` strictly for cheap side-effect-free leaf min/max.
//! - G6: Strict effect barriers, live reload across mutations, `vzeroupper`, 16B stack
//!       alignment, deterministic lifetimes (zero GC), guaranteed `arena_destroy` on all exits.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_live = @import("../../src/bc_liveness.zig");
const bc_names = @import("../../src/bc_names.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const alloc = @import("table_fallback_alloc.zig");
const trt = @import("table_fallback_rt.zig");
const avx2 = @import("cross_call_loop_avx2.zig");
const cfg = @import("cross_call_loop_cfg.zig");
const ef = @import("cross_call_loop_effects.zig");
const pl = @import("cross_call_loop_plan.zig");
const vec = @import("cross_call_loop_vec.zig");
const fault = @import("cross_call_loop_fault.zig");
const xrt = @import("cross_call_loop_rt.zig");
const Options = @import("passes.zig").Options;

const A = x.Assembler;
const L = x.Label;

// Fixed global frame layout off `r12` (`main_rbp`)
const arena_off: i32 = -alloc.arena_size; // -160
const stack_buf_off: i32 = arena_off - @as(i32, alloc.stack_arena_bytes); // -24736
const spill_slots: usize = 32;
const spill_off: i32 = stack_buf_off - @as(i32, spill_slots * 16); // -25248
const ret_cnt_off: i32 = spill_off - 8; // -25256
const print_save_off: i32 = ret_cnt_off - 32; // -25288: +0=active, +8=r13, +16=r14, +24=r15
const div_cache_off: i32 = print_save_off - @as(i32, pl.max_hoisted_divs * 32);
const inline_div_cache_slots: usize = 64;
const inline_div_cache_off: i32 = div_cache_off - @as(i32, inline_div_cache_slots * 32);
const hoisted_fields_off: i32 = inline_div_cache_off - @as(i32, pl.max_hoisted_fields * 24);
const hoisted_arrs_off: i32 = hoisted_fields_off - @as(i32, pl.max_hoisted_arrs * 32); // +0=buf, +8=len_or_cap, +16=hdr, +24=mode(0/1/2/3)
const thp_list_off: i32 = hoisted_arrs_off - 8;
const vec_scratch_off: i32 = thp_list_off - vec.scratch_bytes;
const main_regs_top: i32 = vec_scratch_off - 8;

const max_inline_depth: usize = 4;
const max_inline_regs: usize = 64;

fn align16(n: i32) i32 {
    return (n + 15) & ~@as(i32, 15);
}

const FuncPin = struct {
    vm_reg: u16,
    gp: x.Reg,
    tag: u8,
};

const PinSlot = struct {
    vm_reg: u16,
    gp: x.Reg,
    tag: u8 = ef.tag_i64,
    live_in: bool = true,
    live_out: bool = true,
};

const FpPinSlot = struct {
    vm_reg: u16,
    xmm: x.Reg,
    live_in: bool = true,
    live_out: bool = true,
};

const ActiveLoop = struct {
    sp: *const pl.ScalarLoopPlan,
    for_base: u16,
    share_for_var: bool,
    exit_pc: usize,
    pins: [4]PinSlot = undefined,
    pin_count: usize = 0,
    fp_pins: [pl.max_fp_pinned_regs]FpPinSlot = undefined,
    fp_pin_count: usize = 0,
    uses_print_regs: bool = false,
    hoisted_arrs_active: bool = false,
    hoisted_fields_active: bool = false,
    hoisted_divs_active: bool = false,
    buf_gp: [pl.max_hoisted_arrs]?x.Reg = @splat(null),
    has_ver_loop: bool = false,
    slow_loop_lbl: L = undefined,

    fn findPinSlot(self: *const ActiveLoop, vm_reg: u16) ?PinSlot {
        if (self.share_for_var and vm_reg == self.for_base + 3) {
            return self.findPinSlot(self.for_base);
        }
        for (self.pins[0..self.pin_count]) |p| {
            if (p.vm_reg == vm_reg) return p;
        }
        return null;
    }

    fn findPin(self: *const ActiveLoop, vm_reg: u16) ?x.Reg {
        if (self.findPinSlot(vm_reg)) |ps| return ps.gp;
        return null;
    }

    fn findFpPin(self: *const ActiveLoop, vm_reg: u16) ?x.Reg {
        for (self.fp_pins[0..self.fp_pin_count]) |fp| {
            if (fp.vm_reg == vm_reg) return fp.xmm;
        }
        return null;
    }

    fn findDiv(self: *const ActiveLoop, pc: usize) ?*const pl.HoistedDiv {
        if (!self.hoisted_divs_active) return null;
        for (self.sp.hoisted_divs[0..self.sp.hoisted_div_count]) |*hd| {
            if (hd.pc == pc) return hd;
        }
        return null;
    }

    fn findField(self: *const ActiveLoop, tbl_reg: u16, str_id: u32) ?u8 {
        if (!self.hoisted_fields_active) return null;
        for (self.sp.hoisted_fields[0..self.sp.hoisted_field_count]) |hf| {
            if (hf.tbl_reg == tbl_reg and hf.str_id == str_id) return hf.slot_idx;
        }
        return null;
    }

    fn findArr(self: *const ActiveLoop, tbl_reg: u16) ?u8 {
        if (!self.hoisted_arrs_active) return null;
        for (self.sp.hoisted_arrs[0..self.sp.hoisted_arr_count]) |ha| {
            if (ha.field_str_id == 0 and ha.tbl_reg == tbl_reg) return ha.slot_idx;
        }
        return null;
    }

    fn findFieldArr(self: *const ActiveLoop, tbl_reg: u16, str_id: u32) ?u8 {
        if (!self.hoisted_arrs_active) return null;
        for (self.sp.hoisted_arrs[0..self.sp.hoisted_arr_count]) |ha| {
            if (ha.field_str_id == str_id and ha.tbl_reg == tbl_reg) return ha.slot_idx;
        }
        return null;
    }
};

const InlineContext = struct {
    dst_base: u16,
    n_want: u16,
    caller_reg_base: i32,
    root_reg_base: i32,
    caller_pi: *const ef.ProtoInfo,
    root_pi: *const ef.ProtoInfo,
    closure_off: i32, // offset from rbp where inlined callee's closure ptr is saved (0 if none)
    ret_lbl: L,
    param_caller_base: ?i32 = null,
    param_count: u16 = 0,
    param_caller_regs: [8]?u16 = @splat(null),
    param_alias_reg: [8]?u16 = @splat(null),
    callee_name: ?[]const u8 = null,
    eff_len: usize = 0,
    single_ret_target: ?u16 = null,
    caller_skip_spill: bool = false,
};

const Emitter = struct {
    a: *A,
    mem: std.mem.Allocator,
    prog: *ef.Program,
    plans: *const pl.PlanSet,
    path: []const u8,
    print: rt.Labels,
    l: cli.Labels,
    al: alloc.Labels,
    t: trt.Labels,
    vrt: vec.VecRuntime,
    xrt_lbls: xrt.Labels,
    faults: fault.FaultTable,

    finish: L,
    oom_lbl: L,
    str_data_labels: []L,
    proto_labels: []L,
    proto_needed: []bool,

    main_frame_sub: i32 = 0,
    main_reg_base: i32 = 0,

    // Active function (or inlined callee) emission state
    cur_pi: *const ef.ProtoInfo = undefined,
    cur_reg_base: i32 = 0,
    cur_closure_off: i32 = -8, // offset from rbp to closure ptr
    cur_pc_labels: []L = &.{},
    cur_is_target: []const bool = &.{},
    cur_ret_lbl: L = undefined,
    cur_active_loop: ?ActiveLoop = null,
    func_pins: [4]FuncPin = undefined,
    func_pin_count: usize = 0,
    prev_rax_reg: ?u16 = null,
    prev_rax_tag: u8 = 0,
    prev_rdx_tag: bool = false,
    next_rax_reg: ?u16 = null,
    next_rax_tag: u8 = 0,
    next_rdx_tag: bool = false,
    cur_emit_pc: usize = 0,
    in_fast_version: bool = false,
    skip_next_pc: bool = false,
    bb_fwd_active: bool = false,
    bb_copy: [256]?u16 = @splat(null),
    bb_hoist_off: [256]?i32 = @splat(null),
    bb_tbl_alias: [256]?u16 = @splat(null),
    bb_field_arr: [256]?u8 = @splat(null),
    bb_const_i64: [256]?i64 = @splat(null),
    bb_known_tag: [256]?u8 = @splat(null),
    bb_idx_range: [256]pl.IdxRange = @splat(.none),
    dom_active: bool = false,
    dom_first_ctrl: usize = 0,
    dom_post_ctrl: [256]bool = @splat(true),
    dom_known_tag: [256]?u8 = @splat(null),
    dom_idx_range: [256]pl.IdxRange = @splat(.none),
    dom_const_i64: [256]?i64 = @splat(null),
    inline_depth: usize = 0,
    inline_ctx: ?InlineContext = null,
    inline_stack: [max_inline_depth]fault.InlineFrame = undefined,
    loop_inline_ops: usize = 0,
    next_div_cache_slot: usize = 0,
    deferred_type_faults: std.ArrayList(DeferredTypeFault) = .empty,
    deferred_float_ariths: std.ArrayList(DeferredFloatArith) = .empty,
    deferred_table_gets: std.ArrayList(DeferredTableGet) = .empty,
    deferred_table_sets: std.ArrayList(DeferredTableSet) = .empty,
    deferred_div_caches: std.ArrayList(DeferredDivCache) = .empty,

    const RegLoc = union(enum) {
        const_i64: i64,
        hoist_r12: i32,
        gp_pin: struct { gp: x.Reg, tag: u8 },
        xmm_pin: x.Reg,
        frame: struct { off: i32, captured: bool, static_tag: ?u8 },
    };

    const DeferredTableGet = struct {
        lbl: L,
        done_lbl: L,
        tbl_loc: RegLoc,
        tbl_already_in_rdi: bool,
        tbl_fault_lbl: ?L,
        key_loc: RegLoc,
        dst_loc: RegLoc,
        skip_spill: bool,
    };

    const DeferredTableSet = struct {
        lbl: L,
        done_lbl: L,
        tbl_loc: RegLoc,
        tbl_already_in_rdi: bool,
        tbl_fault_lbl: ?L,
        key_loc: RegLoc,
        val_loc: RegLoc,
        fault_nil: L,
        fault_nan: L,
        hoisted_slot_mask: u8,
        append_lbl: ?L = null,
        append_aoff: i32 = 0,
    };

    const DeferredDivCache = struct {
        miss_lbl: L,
        hit_lbl: L,
        slow_lbl: L,
        done_lbl: L,
        coff: i32,
        is_mod: bool,
    };

    const DeferredTypeFault = struct {
        lbl: L,
        pc: usize,
        pi: *const ef.ProtoInfo,
        reg: ?u16,
        tag_reg: x.Reg,
        prefix: []const u8,
        fn_name: ?[]const u8,
        chain: []const fault.InlineFrame,
        f64_lbl: ?L = null,
    };

    const DeferredFloatArith = struct {
        lbl: L,
        done_lbl: L,
        op: ArithOp,
        dst_off: i32,
        dst_captured: bool,
        skip_spill: bool = false,
        lhs_known_i64: bool,
        rhs_known_i64: bool,
        fault_lhs: ?L,
        fault_rhs: ?L,
    };

    fn computeTargets(mem: std.mem.Allocator, p: *const bc.Proto) ![]bool {
        const targets = try mem.alloc(bool, p.code.len + 1);
        @memset(targets, false);
        for (p.code, 0..) |ins, pc| {
            switch (ins.op) {
                .jmp,
                .jmp_if_false,
                .jmp_if_true,
                .jmp_if_not_nil,
                .jlt,
                .jle,
                .jgt,
                .jge,
                .jeq,
                .jlt_k,
                .jle_k,
                .jgt_k,
                .jge_k,
                .jeq_n,
                .jeq_s,
                .jeq_p,
                => {
                    const t = cfg.jumpTarget(ins, pc);
                    if (t < targets.len) targets[t] = true;
                },
                .for_prep, .for_loop => {
                    const t = cfg.jumpTarget(ins, pc);
                    if (t < targets.len) targets[t] = true;
                    if (pc + 1 < targets.len) targets[pc + 1] = true;
                },
                else => {},
            }
        }
        return targets;
    }

    fn clearBbForward(e: *Emitter) void {
        if (!e.bb_fwd_active and !e.dom_active) return;
        e.bb_copy = @splat(null);
        e.bb_hoist_off = @splat(null);
        e.bb_tbl_alias = @splat(null);
        e.bb_field_arr = @splat(null);
        if (e.dom_active) {
            e.bb_const_i64 = e.dom_const_i64;
            e.bb_known_tag = e.dom_known_tag;
            e.bb_idx_range = e.dom_idx_range;
            e.bb_fwd_active = true;
        } else {
            e.bb_const_i64 = @splat(null);
            e.bb_known_tag = @splat(null);
            e.bb_idx_range = @splat(.none);
            e.bb_fwd_active = false;
        }
    }

    fn resetDomEntry(e: *Emitter) void {
        e.dom_active = false;
        e.dom_first_ctrl = 0;
        e.dom_post_ctrl = @splat(true);
        e.dom_known_tag = @splat(null);
        e.dom_idx_range = @splat(.none);
        e.dom_const_i64 = @splat(null);
    }

    fn invalidateBbReg(e: *Emitter, r: u16) void {
        if (!e.bb_fwd_active) return;
        if (r < e.bb_copy.len) {
            e.bb_copy[r] = null;
            e.bb_hoist_off[r] = null;
            e.bb_tbl_alias[r] = null;
            e.bb_field_arr[r] = null;
            e.bb_const_i64[r] = null;
            e.bb_known_tag[r] = null;
            e.bb_idx_range[r] = .none;
        }
        for (0..e.bb_copy.len) |i| {
            if (e.bb_copy[i] == r) e.bb_copy[i] = null;
            if (e.bb_tbl_alias[i] == r) e.bb_tbl_alias[i] = null;
        }
    }

    fn resolveBbTbl(e: *const Emitter, r: u16) u16 {
        if (!e.bb_fwd_active or r >= e.bb_tbl_alias.len) return r;
        var cur = e.resolveBbCopy(r);
        var steps: usize = 0;
        while (steps < 8 and cur < e.bb_tbl_alias.len) : (steps += 1) {
            if (e.bb_tbl_alias[cur]) |next_r| {
                cur = next_r;
            } else break;
        }
        return cur;
    }

    fn resolveBbCopy(e: *const Emitter, r: u16) u16 {
        if (!e.bb_fwd_active or r >= e.bb_copy.len) return r;
        var cur = r;
        var steps: usize = 0;
        while (steps < 8 and cur < e.bb_copy.len) : (steps += 1) {
            if (e.bb_copy[cur]) |next_r| {
                cur = next_r;
            } else break;
        }
        return cur;
    }

    /// True when `dst` written at `pc` is strictly consumed and dead within the same straight-line
    /// basic block (no jump targets enter, no branches/calls/table-base reads, and `src_opt` is not
    /// modified while `dst` is live). Guarantees deferring the stack store is 100% semantically exact.
    fn findFuncPin(e: *const Emitter, vm_reg: u16) ?FuncPin {
        if (e.func_pin_count == 0) return null;
        for (e.func_pins[0..e.func_pin_count]) |fp| {
            if (fp.vm_reg == vm_reg) return fp;
        }
        return null;
    }

    fn singleStaticTag(pi: *const ef.ProtoInfo, r: u16) ?u8 {
        return pi.singleStaticTag(r);
    }

    fn isDeadInBasicBlock(e: *const Emitter, pc: usize, dst: u16, src_opt: ?u16, allow_hoisted_arr_tbl: bool) bool {
        const p = e.cur_pi.proto;
        if (!p.reg_live.available()) return false;
        if (dst >= 256) return false;
        if (dst < e.cur_pi.is_captured.len and e.cur_pi.is_captured[dst]) return false;
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPin(dst) != null or al_lp.findFpPin(dst) != null) return false;
            }
            if (e.findFuncPin(dst) != null) return false;
        }
        if (src_opt) |src| {
            if (src >= 256 or src == dst) return false;
            if (src < e.cur_pi.is_captured.len and e.cur_pi.is_captured[src]) return false;
        }
        const lim: usize = @min(p.code.len, pc + 20);
        var k: usize = pc + 1;
        while (k < lim) : (k += 1) {
            if (k < e.cur_is_target.len and e.cur_is_target[k]) {
                return !p.reg_live.liveIn(@intCast(k), dst);
            }
            if (!p.reg_live.liveIn(@intCast(k), dst)) return true;
            const kins = p.code[k];
            const is_pure_dest = switch (kins.op) {
                .load_nil, .load_bool, .load_int, .load_const, .move => true,
                .neg, .bnot, .not => true,
                .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar => true,
                .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => true,
                .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => true,
                else => false,
            };
            if (src_opt) |src| {
                if (bc_live.mayWrite(kins, @intCast(k), p.code.len, src)) {
                    // Pure single-dest op reads all operands (including `dst` -> `src`) BEFORE writing `kins.a == src`!
                    if (is_pure_dest and kins.a == src and k + 1 < p.code.len and !p.reg_live.liveIn(@intCast(k + 1), dst)) {
                        return true;
                    }
                    return false;
                }
            }
            if (!is_pure_dest) {
                switch (kins.op) {
                    .get_field => {
                        if (kins.b == dst) return false;
                    },
                    .get_index => {
                        if (kins.b == dst and !allow_hoisted_arr_tbl) return false;
                    },
                    .set_field => {
                        if (kins.a == dst) return false;
                    },
                    .set_index => {
                        if (kins.a == dst and !allow_hoisted_arr_tbl) return false;
                    },
                    .ret => {
                        return kins.b != bc.all_results;
                    },
                    else => return false,
                }
            }
            if (kins.a == dst and kins.op != .set_field and kins.op != .set_index) return true;
        }
        return false;
    }

    /// True iff the `[rbp + off + 8]` stack tag slot of `dst` written at `pc` is never read before `dst`
    /// dies or is overwritten inside the same straight-line basic block (every in-BB consumer reads
    /// `e.bb_known_tag[dst]` via `loadReg`/`loadRegTag`/`captureRegLoc`/`regTagsAt`).
    fn isDefTagDeadInBB(e: *const Emitter, pc: usize, dst: u16) bool {
        const p = e.cur_pi.proto;
        if (!p.reg_live.available()) return false;
        if (dst >= 256) return false;
        if (dst < e.cur_pi.is_captured.len and e.cur_pi.is_captured[dst]) return false;
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPin(dst) != null or al_lp.findFpPin(dst) != null) return false;
            }
            if (e.findFuncPin(dst) != null) return false;
        }
        const lim: usize = @min(p.code.len, pc + 24);
        var k: usize = pc + 1;
        while (k < lim) : (k += 1) {
            if (k < e.cur_is_target.len and e.cur_is_target[k]) {
                return !p.reg_live.liveIn(@intCast(k), dst);
            }
            if (!p.reg_live.liveIn(@intCast(k), dst)) return true;
            const kins = p.code[k];
            switch (kins.op) {
                .load_nil,
                .load_bool,
                .load_int,
                .load_const,
                .move,
                .neg,
                .bnot,
                .not,
                .len,
                .concat,
                .add,
                .sub,
                .mul,
                .div,
                .idiv,
                .mod,
                .pow,
                .band,
                .bor,
                .bxor,
                .shl,
                .shr,
                .sar,
                .add_rk,
                .sub_rk,
                .mul_rk,
                .div_rk,
                .idiv_rk,
                .mod_rk,
                .pow_rk,
                .band_rk,
                .bor_rk,
                .bxor_rk,
                .shl_rk,
                .shr_rk,
                .add_kr,
                .sub_kr,
                .mul_kr,
                .div_kr,
                .idiv_kr,
                .mod_kr,
                .pow_kr,
                .eq,
                .lt,
                .le,
                .get_field,
                .get_index,
                .get_upval,
                .new_table,
                .get_global,
                => {
                    if (kins.a == dst) return true;
                },
                .set_field, .set_index, .set_upval => {},
                .ret => return kins.b != bc.all_results,
                else => return false,
            }
        }
        return false;
    }

    fn resolveIdxRange(e: *const Emitter, r_in: u16) pl.IdxRange {
        const r = e.resolveBbCopy(r_in);
        if (e.bb_fwd_active and r < e.bb_idx_range.len and e.bb_idx_range[r] != .none) {
            return e.bb_idx_range[r];
        }
        if (e.bb_fwd_active and r < e.bb_const_i64.len) {
            if (e.bb_const_i64[r]) |cv| {
                if (cv >= 1) return .{ .const_idx = cv };
            }
        }
        if (e.cur_active_loop) |al_lp| {
            const root_r: ?u16 = if (e.inline_depth == 0)
                r
            else if (e.inline_ctx) |ictx|
                (if (r < ictx.param_caller_regs.len) ictx.param_caller_regs[r] else null)
            else
                null;
            if (root_r) |rr| {
                if (rr == al_lp.for_base or (al_lp.share_for_var and rr == al_lp.for_base + 3)) {
                    return .{ .iv_offset = 0 };
                }
            }
        }
        return .none;
    }

    fn resolveBoundSource(e: *const Emitter, r_in: u16) ?pl.BoundSource {
        const r = e.resolveBbCopy(r_in);
        if (e.bb_fwd_active and r < e.bb_const_i64.len) {
            if (e.bb_const_i64[r]) |cv| {
                if (cv >= 1) return .{ .const_val = cv };
            }
        }
        if (e.bb_fwd_active and r < e.bb_hoist_off.len) {
            if (e.bb_hoist_off[r]) |hoff| {
                if (hoff >= hoisted_fields_off) {
                    const slot: usize = @intCast(@divExact(hoff - hoisted_fields_off, 24));
                    if (slot < pl.max_hoisted_fields) return .{ .hoisted_field = @intCast(slot) };
                }
            }
        }
        if (e.cur_active_loop) |al_lp| {
            const root_r: ?u16 = if (e.inline_depth == 0)
                r
            else if (e.inline_ctx) |ictx|
                (if (r < ictx.param_caller_regs.len) ictx.param_caller_regs[r] else null)
            else
                null;
            if (root_r) |rr| {
                if (rr != al_lp.for_base and rr != al_lp.for_base + 3) {
                    // Check if any ver_check actually references `.inv_reg = rr` (which plan.zig proved invariant!)
                    for (al_lp.sp.ver_checks[0..al_lp.sp.ver_check_count]) |vc| {
                        if (vc.range == .one_to_bound and vc.range.one_to_bound == .inv_reg and vc.range.one_to_bound.inv_reg == rr) {
                            return .{ .inv_reg = rr };
                        }
                    }
                }
            }
        }
        return null;
    }

    fn computeArithIdxRange(e: *const Emitter, pc: usize, ins: bc.Instr) pl.IdxRange {
        if (!e.in_fast_version) return .none;
        const p = e.cur_pi.proto;
        return switch (ins.op) {
            .add_rk => blk: {
                if (!e.isKnownI64At(pc, ins.b)) break :blk .none;
                if (ins.c >= p.constants.len or !p.constants[ins.c].isInt()) break :blk .none;
                const k = p.constants[ins.c].asInt();
                const br = e.resolveIdxRange(ins.b);
                break :blk switch (br) {
                    .iv_offset => |d| if (k >= -1_000_000 and k <= 1_000_000) .{ .iv_offset = d + @as(i32, @intCast(k)) } else .none,
                    .mod_zero_based => |bs| if (k == 1) .{ .one_to_bound = bs } else .none,
                    else => .none,
                };
            },
            .sub_rk => blk: {
                if (!e.isKnownI64At(pc, ins.b)) break :blk .none;
                if (ins.c >= p.constants.len or !p.constants[ins.c].isInt()) break :blk .none;
                const k = p.constants[ins.c].asInt();
                const br = e.resolveIdxRange(ins.b);
                break :blk switch (br) {
                    .iv_offset => |d| if (k >= -1_000_000 and k <= 1_000_000) .{ .iv_offset = d - @as(i32, @intCast(k)) } else .none,
                    else => .none,
                };
            },
            .add => blk: {
                if (!e.isKnownI64At(pc, ins.b) or !e.isKnownI64At(pc, ins.c)) break :blk .none;
                const rb = e.resolveIdxRange(ins.b);
                const rc = e.resolveIdxRange(ins.c);
                const bc_k: ?i64 = if (e.bb_fwd_active and e.resolveBbCopy(ins.c) < e.bb_const_i64.len) e.bb_const_i64[e.resolveBbCopy(ins.c)] else null;
                const bb_k: ?i64 = if (e.bb_fwd_active and e.resolveBbCopy(ins.b) < e.bb_const_i64.len) e.bb_const_i64[e.resolveBbCopy(ins.b)] else null;
                if (bc_k) |kv| {
                    if (rb == .mod_zero_based and kv == 1) break :blk .{ .one_to_bound = rb.mod_zero_based };
                    if (rb == .iv_offset and kv >= -1_000_000 and kv <= 1_000_000) break :blk .{ .iv_offset = rb.iv_offset + @as(i32, @intCast(kv)) };
                }
                if (bb_k) |kv| {
                    if (rc == .mod_zero_based and kv == 1) break :blk .{ .one_to_bound = rc.mod_zero_based };
                    if (rc == .iv_offset and kv >= -1_000_000 and kv <= 1_000_000) break :blk .{ .iv_offset = rc.iv_offset + @as(i32, @intCast(kv)) };
                }
                break :blk .none;
            },
            .mod_rk => blk: {
                if (!e.isKnownI64At(pc, ins.b)) break :blk .none;
                if (ins.c >= p.constants.len or !p.constants[ins.c].isInt()) break :blk .none;
                const k = p.constants[ins.c].asInt();
                break :blk if (k >= 1) .{ .mod_zero_based = .{ .const_val = k } } else .none;
            },
            .mod => blk: {
                if (!e.isKnownI64At(pc, ins.b)) break :blk .none;
                const bs = e.resolveBoundSource(ins.c) orelse break :blk .none;
                break :blk .{ .mod_zero_based = bs };
            },
            .band_rk => blk: {
                if (!e.isKnownI64At(pc, ins.b)) break :blk .none;
                if (ins.c >= p.constants.len or !p.constants[ins.c].isInt()) break :blk .none;
                const k = p.constants[ins.c].asInt();
                break :blk if (k >= 0 and k < std.math.maxInt(i64)) .{ .mod_zero_based = .{ .const_val = k + 1 } } else .none;
            },
            else => .none,
        };
    }

    fn isZeroInsnElidedOp(e: *const Emitter, op_pc: usize, skip_dst: u16) bool {
        const p = e.cur_pi.proto;
        if (op_pc >= p.code.len) return false;
        if (op_pc < e.cur_is_target.len and e.cur_is_target[op_pc]) return false;
        const ins = p.code[op_pc];
        switch (ins.op) {
            .get_field => {
                if (ins.a == skip_dst or ins.b == skip_dst) return false;
                if (!e.isKnownTableAt(op_pc, ins.b)) return false;
                if (ins.c >= p.constants.len) return false;
                const k = p.constants[ins.c];
                if (!(k.isHeap() and k.heapType() == .string)) return false;
                const sid = e.prog.internString(String.fromHeader(k.asHeap()).bytes()) orelse return false;
                const pc_m0 = if (op_pc < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[op_pc] else 0;
                const sites_m0 = if (pc_m0 != 0) pc_m0 else if (ins.b < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[ins.b] else 0;
                if (e.prog.flatFieldConstI64(sites_m0, sid) != null and e.isDeadInBasicBlock(op_pc, ins.a, null, false)) return true;
                if (e.effectiveTblReg(ins.b)) |etbl| {
                    if (e.cur_active_loop) |al_lp| {
                        if (al_lp.findField(etbl, sid) != null) {
                            const opt_farr = al_lp.findFieldArr(etbl, sid);
                            if (e.isDeadInBasicBlock(op_pc, ins.a, null, opt_farr != null)) return true;
                        }
                    }
                }
                return false;
            },
            .get_upval => {
                if (ins.a == skip_dst) return false;
                if (ins.b < e.cur_pi.upval_const_i64.len and e.cur_pi.upval_const_i64[ins.b] != null) {
                    return e.isDeadInBasicBlock(op_pc, ins.a, null, false);
                }
                return false;
            },
            else => return false,
        }
    }

    fn canCacheRax(e: *const Emitter, r: u16) bool {
        if (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]) return false;
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPin(r) != null or al_lp.findFpPin(r) != null) return false;
            }
            if (e.findFuncPin(r) != null) return false;
        }
        return true;
    }

    /// True iff `dst` is a single-use unpinned non-captured temporary whose ONLY use is the immediately
    /// following instruction `pc + 1`, and `pc + 1` is guaranteed to consume `dst` directly from `prev_rax_reg`
    /// without clobbering `.rax` first (eliminates dead `[rbp]` temp spills on `s.sum = s.sum + v`, etc.).
    fn isConsumedImmediatelyFromRax(e: *const Emitter, pc: usize, dst: u16, tag: u8) bool {
        if (tag == 0 or !e.canCacheRax(dst)) return false;
        const p = e.cur_pi.proto;
        if (!p.reg_live.available()) return false;
        var cons_pc = pc + 1;
        var skipped: usize = 0;
        while (skipped < 2 and cons_pc < p.code.len and e.isZeroInsnElidedOp(cons_pc, dst)) : (skipped += 1) {
            cons_pc += 1;
        }
        if (cons_pc >= p.code.len) return false;
        if (cons_pc < e.cur_is_target.len and e.cur_is_target[cons_pc]) return false;
        if (cons_pc + 1 < p.code.len and p.reg_live.liveIn(@intCast(cons_pc + 1), dst)) return false;
        const next = p.code[cons_pc];
        switch (next.op) {
            .set_field => {
                if (next.c != dst or next.a == dst) return false;
                if (!e.isKnownTableAt(cons_pc, next.a)) return false;
                if (next.b >= p.constants.len) return false;
                const nk = p.constants[next.b];
                if (!(nk.isHeap() and nk.heapType() == .string)) return false;
                const sid = e.prog.internString(String.fromHeader(nk.asHeap()).bytes()) orelse return false;
                const pc_m = if (cons_pc < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[cons_pc] else 0;
                const sites_m = if (pc_m != 0) pc_m else if (next.a < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[next.a] else 0;
                return switch (e.prog.flatFieldLookup(sites_m, sid)) {
                    .slot => true,
                    else => false,
                };
            },
            .set_index => {
                if (!e.in_fast_version) return false;
                if (tag != ef.tag_i64 and tag != ef.tag_f64) return false;
                if (next.c != dst or next.a == dst or next.b == dst) return false;
                const al_lp = e.cur_active_loop orelse return false;
                // Resolve hoisted array slot (checking any skipped `get_field` that just defined `next.a`!)
                const opt_aslot: ?u8 = blk_s: {
                    if (skipped > 0) {
                        var k = cons_pc;
                        while (k > pc + 1) {
                            k -= 1;
                            const si = p.code[k];
                            if (si.op == .get_field and si.a == next.a and si.c < p.constants.len) {
                                const nk = p.constants[si.c];
                                if (nk.isHeap() and nk.heapType() == .string) {
                                    if (e.prog.internString(String.fromHeader(nk.asHeap()).bytes())) |sid| {
                                        if (e.effectiveTblReg(si.b)) |etbl| {
                                            break :blk_s al_lp.findFieldArr(etbl, sid);
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (e.bb_fwd_active and next.a < e.bb_field_arr.len) {
                        if (e.bb_field_arr[next.a]) |fs| break :blk_s fs;
                    }
                    if (e.effectiveTblReg(next.a)) |etbl| break :blk_s al_lp.findArr(etbl);
                    break :blk_s null;
                };
                const aslot = opt_aslot orelse return false;
                const ha = al_lp.sp.hoisted_arrs[aslot];
                if (ha.ver_mode != tag) return false;
                if (!e.isKnownI64At(cons_pc, next.b)) return false;
                const idx_r = e.resolveIdxRange(next.b);
                return al_lp.sp.hasVerCheck(aslot, idx_r);
            },
            .add, .sub, .mul, .idiv, .mod => {
                if (tag != ef.tag_i64) return false;
                if (next.b == next.c) return false;
                if (next.b != dst and next.c != dst) return false;
                const other = if (next.b == dst) next.c else next.b;
                const ot = e.regTagsAt(cons_pc, other);
                return ot != 0 and (ot & ef.m_f64) == 0;
            },
            .add_rk, .sub_rk, .mul_rk, .idiv_rk, .mod_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                if (tag != ef.tag_i64) return false;
                if (next.b != dst) return false;
                if (next.c >= p.constants.len or !p.constants[next.c].isInt()) return false;
                return true;
            },
            .band, .bor, .bxor, .shl, .shr, .sar => {
                if (tag != ef.tag_i64) return false;
                if (next.b != dst or next.c == dst) return false;
                return e.isKnownI64At(cons_pc, next.b) and e.isKnownI64At(cons_pc, next.c);
            },
            .ret => {
                if (e.inline_ctx) |ictx| {
                    return ictx.n_want == 1 and next.b == 1 and next.a == dst;
                }
                return false;
            },
            else => return false,
        }
    }

    /// True iff `dst` (carrying runtime bits in `.rax` and runtime tag in `.rdx`) is a single-use unpinned
    /// non-captured temp whose ONLY use is `pc + 1`, and `pc + 1` consumes `dst` directly from `prev_rax_reg` +
    /// `prev_rdx_tag` without clobbering `.rax`/`.rdx` first.
    fn isConsumedImmediatelyFromRaxPoly(e: *const Emitter, pc: usize, dst: u16) bool {
        if (!e.canCacheRax(dst)) return false;
        const p = e.cur_pi.proto;
        if (!p.reg_live.available()) return false;
        if (pc + 1 >= p.code.len) return false;
        if (pc + 1 < e.cur_is_target.len and e.cur_is_target[pc + 1]) return false;
        if (pc + 2 < p.code.len and p.reg_live.liveIn(@intCast(pc + 2), dst)) return false;
        const next = p.code[pc + 1];
        switch (next.op) {
            .add, .sub, .mul, .idiv, .mod => {
                if (next.b == next.c) return false;
                if (next.b != dst and next.c != dst) return false;
                // Ensure next won't take the f64 fast path when dst is RHS (f64 fast path loads LHS first)
                const other_r = if (next.b == dst) next.c else next.b;
                if (next.c == dst and e.regTagsAt(pc + 1, other_r) == ef.m_f64) return false;
                return true;
            },
            .div, .pow => return next.b == dst and next.c != dst,
            .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk => return next.b == dst,
            .set_field => {
                if (next.c != dst or next.a == dst) return false;
                if (!e.isKnownTableAt(pc + 1, next.a)) return false;
                if (next.b >= p.constants.len) return false;
                const nk = p.constants[next.b];
                if (!(nk.isHeap() and nk.heapType() == .string)) return false;
                const sid = e.prog.internString(String.fromHeader(nk.asHeap()).bytes()) orelse return false;
                const pc_m = if (pc + 1 < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[pc + 1] else 0;
                const sites_m = if (pc_m != 0) pc_m else if (next.a < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[next.a] else 0;
                return switch (e.prog.flatFieldLookup(sites_m, sid)) {
                    .slot => true,
                    else => false,
                };
            },
            .ret => {
                if (e.inline_ctx) |ictx| {
                    return ictx.n_want == 1 and next.b == 1 and next.a == dst;
                }
                return false;
            },
            else => return false,
        }
    }

    fn regOff(e: *const Emitter, r: u16) i32 {
        if (e.inline_ctx) |ictx| {
            if (ictx.param_caller_base) |pbase| {
                if (r < ictx.param_count) return pbase - @as(i32, r) * 16;
            }
        }
        return e.cur_reg_base - @as(i32, r) * 16;
    }

    fn lineAt(e: *const Emitter, pc: usize) u32 {
        return if (pc < e.cur_pi.proto.spans.len) e.cur_pi.proto.spans[pc].line else 1;
    }

    fn isAnonName(name: ?[]const u8) bool {
        const n = name orelse return false;
        return std.mem.eql(u8, n, bc.anonymous_name);
    }

    fn fnName(e: *const Emitter) ?[]const u8 {
        if (e.cur_pi.name) |n| {
            if (!std.mem.eql(u8, n, bc.anonymous_name)) return n;
            if (e.inline_ctx) |ictx| {
                if (ictx.callee_name) |cn| return cn;
            }
            return n;
        }
        return null;
    }

    fn inlineChain(e: *const Emitter) []const fault.InlineFrame {
        // Store innermost -> outermost; `inline_stack[0..inline_depth]` is outermost -> innermost,
        // so reverse into a small slice when needed.
        return e.inline_stack[0..e.inline_depth];
    }

    fn emitArenaPtr(e: *Emitter, dst: x.Reg) !void {
        try alloc.leaRegMem(e.a, dst, .r12, arena_off);
    }

    fn scratchPtrReg(r1: x.Reg, r2: x.Reg) x.Reg {
        if (r1 != .r11 and r2 != .r11) return .r11;
        if (r1 != .r10 and r2 != .r10) return .r10;
        return .r9;
    }

    fn loadReg(e: *Emitter, r_in: u16, val_reg: x.Reg, tag_reg: x.Reg) !void {
        const r = e.resolveBbCopy(r_in);
        if (e.bb_fwd_active and r < e.bb_const_i64.len) {
            if (e.bb_const_i64[r]) |cv| {
                if (val_reg == .rax or tag_reg == .rax) {
                    e.prev_rax_reg = null;
                    e.prev_rax_tag = 0;
                }
                if (cv == 0) {
                    try e.a.xorRegReg(val_reg, val_reg);
                } else if (cv >= 0 and cv <= std.math.maxInt(u32)) {
                    try e.a.movRegImm32(val_reg, @intCast(cv));
                } else if (cv >= std.math.minInt(i32) and cv <= std.math.maxInt(i32)) {
                    try e.a.movRegImm32Sx(val_reg, @intCast(cv));
                } else {
                    try e.a.movRegImm64(val_reg, @bitCast(cv));
                }
                try e.a.movRegImm32(tag_reg, ef.tag_i64);
                return;
            }
            if (e.bb_hoist_off[r]) |hoff| {
                if (val_reg == .rax or tag_reg == .rax) {
                    e.prev_rax_reg = null;
                    e.prev_rax_tag = 0;
                }
                try e.a.movRegMem(val_reg, .r12, hoff);
                try e.a.movRegMem(tag_reg, .r12, hoff + 8);
                return;
            }
        }
        if (e.inline_depth >= 1) {
            if (e.inline_ctx) |ictx| {
                if (r < ictx.param_alias_reg.len) {
                    if (ictx.param_alias_reg[r]) |cr| {
                        if (val_reg == .rax or tag_reg == .rax) {
                            e.prev_rax_reg = null;
                            e.prev_rax_tag = 0;
                        }
                        if (e.cur_active_loop) |al_lp| {
                            if (al_lp.findPinSlot(cr)) |ps| {
                                if (val_reg != ps.gp) try e.a.movRegReg(val_reg, ps.gp);
                                try e.a.movRegImm32(tag_reg, ps.tag);
                                return;
                            }
                            if (al_lp.findFpPin(cr)) |pxmm| {
                                try e.a.movqRegXmm(val_reg, pxmm);
                                try e.a.movRegImm32(tag_reg, ef.tag_f64);
                                return;
                            }
                        }
                        if (e.findFuncPin(cr)) |fpin| {
                            if (val_reg != fpin.gp) try e.a.movRegReg(val_reg, fpin.gp);
                            try e.a.movRegImm32(tag_reg, fpin.tag);
                            return;
                        }
                        const coff = ictx.root_reg_base - @as(i32, cr) * 16;
                        try e.a.movRegMem(val_reg, .rbp, coff);
                        if (singleStaticTag(ictx.root_pi, cr)) |st| {
                            try e.a.movRegImm32(tag_reg, st);
                        } else {
                            try e.a.movRegMem(tag_reg, .rbp, coff + 8);
                        }
                        return;
                    }
                }
            }
        }
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPinSlot(r)) |ps| {
                    if (val_reg == .rax or tag_reg == .rax) {
                        e.prev_rax_reg = null;
                        e.prev_rax_tag = 0;
                    }
                    if (val_reg != ps.gp) try e.a.movRegReg(val_reg, ps.gp);
                    try e.a.movRegImm32(tag_reg, ps.tag);
                    return;
                }
                if (al_lp.findFpPin(r)) |pxmm| {
                    if (val_reg == .rax or tag_reg == .rax) {
                        e.prev_rax_reg = null;
                        e.prev_rax_tag = 0;
                    }
                    try e.a.movqRegXmm(val_reg, pxmm);
                    try e.a.movRegImm32(tag_reg, ef.tag_f64);
                    return;
                }
            }
            if (e.findFuncPin(r)) |fpin| {
                if (val_reg == .rax or tag_reg == .rax) {
                    e.prev_rax_reg = null;
                    e.prev_rax_tag = 0;
                }
                if (val_reg != fpin.gp) try e.a.movRegReg(val_reg, fpin.gp);
                try e.a.movRegImm32(tag_reg, fpin.tag);
                return;
            }
        }
        const is_cap = (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]);
        if (!is_cap and tag_reg != .rax and e.prev_rax_reg == r) {
            if (e.prev_rax_tag != 0) {
                if (val_reg != .rax) try e.a.movRegReg(val_reg, .rax);
                try e.a.movRegImm32(tag_reg, e.prev_rax_tag);
                return;
            }
            if (e.prev_rdx_tag and val_reg != .rdx) {
                if (val_reg != .rax) try e.a.movRegReg(val_reg, .rax);
                if (tag_reg != .rdx) try e.a.movRegReg(tag_reg, .rdx);
                if (val_reg == .rax or tag_reg == .rax or val_reg == .rdx or tag_reg == .rdx) {
                    e.prev_rdx_tag = false;
                }
                return;
            }
        }
        if (val_reg == .rax or tag_reg == .rax) {
            e.prev_rax_reg = null;
            e.prev_rax_tag = 0;
            e.prev_rdx_tag = false;
        } else if (val_reg == .rdx or tag_reg == .rdx) {
            e.prev_rdx_tag = false;
        }
        const off = e.regOff(r);
        if (is_cap) {
            const p = scratchPtrReg(val_reg, tag_reg);
            try e.a.movRegMem(p, .rbp, off);
            try e.a.movRegMem(val_reg, p, 0);
            try e.a.movRegMem(tag_reg, p, 8);
        } else {
            try e.a.movRegMem(val_reg, .rbp, off);
            const ktag = singleStaticTag(e.cur_pi, r) orelse (if (e.bb_fwd_active and r < e.bb_known_tag.len) e.bb_known_tag[r] else null);
            if (ktag) |st| {
                try e.a.movRegImm32(tag_reg, st);
            } else {
                try e.a.movRegMem(tag_reg, .rbp, off + 8);
            }
        }
    }

    fn loadRegBits(e: *Emitter, r_in: u16, val_reg: x.Reg) !void {
        const r = e.resolveBbCopy(r_in);
        if (e.bb_fwd_active and r < e.bb_const_i64.len) {
            if (e.bb_const_i64[r]) |cv| {
                if (val_reg == .rax) {
                    e.prev_rax_reg = null;
                    e.prev_rax_tag = 0;
                }
                if (cv == 0) {
                    try e.a.xorRegReg(val_reg, val_reg);
                } else if (cv >= 0 and cv <= std.math.maxInt(u32)) {
                    try e.a.movRegImm32(val_reg, @intCast(cv));
                } else if (cv >= std.math.minInt(i32) and cv <= std.math.maxInt(i32)) {
                    try e.a.movRegImm32Sx(val_reg, @intCast(cv));
                } else {
                    try e.a.movRegImm64(val_reg, @bitCast(cv));
                }
                return;
            }
            if (e.bb_hoist_off[r]) |hoff| {
                if (val_reg == .rax) {
                    e.prev_rax_reg = null;
                    e.prev_rax_tag = 0;
                }
                try e.a.movRegMem(val_reg, .r12, hoff);
                return;
            }
        }
        if (e.inline_depth >= 1) {
            if (e.inline_ctx) |ictx| {
                if (r < ictx.param_alias_reg.len) {
                    if (ictx.param_alias_reg[r]) |cr| {
                        if (val_reg == .rax) {
                            e.prev_rax_reg = null;
                            e.prev_rax_tag = 0;
                        }
                        if (e.cur_active_loop) |al_lp| {
                            if (al_lp.findPin(cr)) |gp| {
                                if (val_reg != gp) try e.a.movRegReg(val_reg, gp);
                                return;
                            }
                            if (al_lp.findFpPin(cr)) |pxmm| {
                                try e.a.movqRegXmm(val_reg, pxmm);
                                return;
                            }
                        }
                        if (e.findFuncPin(cr)) |fpin| {
                            if (val_reg != fpin.gp) try e.a.movRegReg(val_reg, fpin.gp);
                            return;
                        }
                        const coff = ictx.root_reg_base - @as(i32, cr) * 16;
                        try e.a.movRegMem(val_reg, .rbp, coff);
                        return;
                    }
                }
            }
        }
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPin(r)) |gp| {
                    if (val_reg == .rax) {
                        e.prev_rax_reg = null;
                        e.prev_rax_tag = 0;
                    }
                    if (val_reg != gp) try e.a.movRegReg(val_reg, gp);
                    return;
                }
                if (al_lp.findFpPin(r)) |pxmm| {
                    if (val_reg == .rax) {
                        e.prev_rax_reg = null;
                        e.prev_rax_tag = 0;
                    }
                    try e.a.movqRegXmm(val_reg, pxmm);
                    return;
                }
            }
            if (e.findFuncPin(r)) |fpin| {
                if (val_reg == .rax) {
                    e.prev_rax_reg = null;
                    e.prev_rax_tag = 0;
                }
                if (val_reg != fpin.gp) try e.a.movRegReg(val_reg, fpin.gp);
                return;
            }
        }
        const is_cap = (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]);
        if (!is_cap and e.prev_rax_reg == r) {
            if (val_reg != .rax) try e.a.movRegReg(val_reg, .rax);
            return;
        }
        if (val_reg == .rax) {
            e.prev_rax_reg = null;
            e.prev_rax_tag = 0;
            e.prev_rdx_tag = false;
        } else if (val_reg == .rdx) {
            e.prev_rdx_tag = false;
        }
        const off = e.regOff(r);
        if (is_cap) {
            const p = scratchPtrReg(val_reg, val_reg);
            try e.a.movRegMem(p, .rbp, off);
            try e.a.movRegMem(val_reg, p, 0);
        } else {
            try e.a.movRegMem(val_reg, .rbp, off);
        }
    }

    fn loadRegTag(e: *Emitter, r_in: u16, tag_reg: x.Reg) !void {
        const r = e.resolveBbCopy(r_in);
        if (tag_reg == .rax) {
            e.prev_rax_reg = null;
            e.prev_rax_tag = 0;
        }
        if (e.bb_fwd_active and r < e.bb_const_i64.len) {
            if (e.bb_const_i64[r] != null) {
                try e.a.movRegImm32(tag_reg, ef.tag_i64);
                return;
            }
            if (e.bb_hoist_off[r]) |hoff| {
                try e.a.movRegMem(tag_reg, .r12, hoff + 8);
                return;
            }
        }
        if (e.inline_depth >= 1) {
            if (e.inline_ctx) |ictx| {
                if (r < ictx.param_alias_reg.len) {
                    if (ictx.param_alias_reg[r]) |cr| {
                        if (e.cur_active_loop) |al_lp| {
                            if (al_lp.findPinSlot(cr)) |ps| {
                                try e.a.movRegImm32(tag_reg, ps.tag);
                                return;
                            }
                            if (al_lp.findFpPin(cr) != null) {
                                try e.a.movRegImm32(tag_reg, ef.tag_f64);
                                return;
                            }
                        }
                        if (e.findFuncPin(cr)) |fpin| {
                            try e.a.movRegImm32(tag_reg, fpin.tag);
                            return;
                        }
                        if (singleStaticTag(ictx.root_pi, cr)) |st| {
                            try e.a.movRegImm32(tag_reg, st);
                        } else {
                            const coff = ictx.root_reg_base - @as(i32, cr) * 16;
                            try e.a.movRegMem(tag_reg, .rbp, coff + 8);
                        }
                        return;
                    }
                }
            }
        }
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPinSlot(r)) |ps| {
                    try e.a.movRegImm32(tag_reg, ps.tag);
                    return;
                }
                if (al_lp.findFpPin(r) != null) {
                    try e.a.movRegImm32(tag_reg, ef.tag_f64);
                    return;
                }
            }
            if (e.findFuncPin(r)) |fpin| {
                try e.a.movRegImm32(tag_reg, fpin.tag);
                return;
            }
        }
        const off = e.regOff(r);
        if (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]) {
            const p = scratchPtrReg(tag_reg, tag_reg);
            try e.a.movRegMem(p, .rbp, off);
            try e.a.movRegMem(tag_reg, p, 8);
        } else if (singleStaticTag(e.cur_pi, r) orelse (if (e.bb_fwd_active and r < e.bb_known_tag.len) e.bb_known_tag[r] else null)) |st| {
            try e.a.movRegImm32(tag_reg, st);
        } else {
            try e.a.movRegMem(tag_reg, .rbp, off + 8);
        }
    }

    fn loadRegXmm(e: *Emitter, r_in: u16, dst_xmm: x.Reg) !void {
        const r = e.resolveBbCopy(r_in);
        if (e.bb_fwd_active and r < e.bb_hoist_off.len) {
            if (e.bb_hoist_off[r]) |hoff| {
                e.prev_rax_reg = null;
                e.prev_rax_tag = 0;
                try e.a.movRegMem(.rax, .r12, hoff);
                try e.a.movqXmmReg(dst_xmm, .rax);
                return;
            }
        }
        if (e.inline_depth >= 1) {
            if (e.inline_ctx) |ictx| {
                if (r < ictx.param_alias_reg.len) {
                    if (ictx.param_alias_reg[r]) |cr| {
                        if (e.cur_active_loop) |al_lp| {
                            if (al_lp.findFpPin(cr)) |pxmm| {
                                if (dst_xmm != pxmm) try e.a.movapsRegReg(dst_xmm, pxmm);
                                return;
                            }
                        }
                    }
                }
            }
        }
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findFpPin(r)) |pxmm| {
                    if (dst_xmm != pxmm) try e.a.movapsRegReg(dst_xmm, pxmm);
                    return;
                }
            }
        }
        try e.loadRegBits(r, .rax);
        try e.a.movqXmmReg(dst_xmm, .rax);
    }

    fn storeRegXmm(e: *Emitter, r: u16, src_xmm: x.Reg) !void {
        e.invalidateBbReg(r);
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findFpPin(r)) |pxmm| {
                    if (pxmm != src_xmm) try e.a.movapsRegReg(pxmm, src_xmm);
                    return;
                }
            }
        }
        e.prev_rax_reg = null;
        e.prev_rax_tag = 0;
        try e.a.movqRegXmm(.rax, src_xmm);
        try e.storeRegTagImm(r, .rax, ef.tag_f64);
    }

    fn storeReg(e: *Emitter, r: u16, val_reg: x.Reg, tag_reg: x.Reg) !void {
        e.invalidateBbReg(r);
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPin(r)) |gp| {
                    if (gp != val_reg) try e.a.movRegReg(gp, val_reg);
                    return;
                }
                if (al_lp.findFpPin(r)) |pxmm| {
                    try e.a.movqXmmReg(pxmm, val_reg);
                    return;
                }
            }
            if (e.findFuncPin(r)) |fpin| {
                if (fpin.gp != val_reg) try e.a.movRegReg(fpin.gp, val_reg);
                return;
            }
        }
        const off = e.regOff(r);
        if (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]) {
            const p = scratchPtrReg(val_reg, tag_reg);
            try e.a.movRegMem(p, .rbp, off);
            try e.a.movMemReg(p, 0, val_reg);
            try e.a.movMemReg(p, 8, tag_reg);
        } else {
            try e.a.movMemReg(.rbp, off, val_reg);
            if (singleStaticTag(e.cur_pi, r) == null) {
                try e.a.movMemReg(.rbp, off + 8, tag_reg);
            }
        }
    }

    fn storeRegTagImm(e: *Emitter, r: u16, val_reg: x.Reg, tag: u8) !void {
        try e.storeRegTagImmEx(r, val_reg, tag, false);
    }

    fn storeRegTagImmCertain(e: *Emitter, r: u16, val_reg: x.Reg, tag: u8) !void {
        try e.storeRegTagImmEx(r, val_reg, tag, true);
    }

    fn storeRegTagImmEx(e: *Emitter, r: u16, val_reg: x.Reg, tag: u8, certain: bool) !void {
        e.invalidateBbReg(r);
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPin(r)) |gp| {
                    if (gp != val_reg) try e.a.movRegReg(gp, val_reg);
                    return;
                }
                if (al_lp.findFpPin(r)) |pxmm| {
                    try e.a.movqXmmReg(pxmm, val_reg);
                    return;
                }
            }
            if (e.findFuncPin(r)) |fpin| {
                if (fpin.gp != val_reg) try e.a.movRegReg(fpin.gp, val_reg);
                return;
            }
        }
        const off = e.regOff(r);
        if (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]) {
            const p = scratchPtrReg(val_reg, val_reg);
            try e.a.movRegMem(p, .rbp, off);
            try e.a.movMemReg(p, 0, val_reg);
            try e.a.movMemImm32(p, 8, tag);
        } else {
            try e.a.movMemReg(.rbp, off, val_reg);
            const skip_tag = (singleStaticTag(e.cur_pi, r) != null) or (certain and e.isDefTagDeadInBB(e.cur_emit_pc, r));
            if (!skip_tag) {
                try e.a.movMemImm32(.rbp, off + 8, tag);
            }
            if (certain and r < e.bb_known_tag.len) {
                e.bb_known_tag[r] = tag;
                e.bb_fwd_active = true;
            }
        }
    }

    fn storeRegImm(e: *Emitter, r: u16, bits: i64, tag: u8) !void {
        try e.storeRegImmEx(r, bits, tag, false);
    }

    fn storeRegImmCertain(e: *Emitter, r: u16, bits: i64, tag: u8) !void {
        try e.storeRegImmEx(r, bits, tag, true);
    }

    fn storeRegImmEx(e: *Emitter, r: u16, bits: i64, tag: u8, certain: bool) !void {
        e.invalidateBbReg(r);
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPin(r)) |gp| {
                    if (bits == 0) {
                        try e.a.xorRegReg(gp, gp);
                    } else if (bits >= 0 and bits <= std.math.maxInt(u32)) {
                        try e.a.movRegImm32(gp, @intCast(bits));
                    } else if (bits >= std.math.minInt(i32) and bits <= std.math.maxInt(i32)) {
                        try e.a.movRegImm32Sx(gp, @intCast(bits));
                    } else {
                        try e.a.movRegImm64(gp, @bitCast(bits));
                    }
                    return;
                }
                if (al_lp.findFpPin(r)) |pxmm| {
                    e.prev_rax_reg = null;
                    e.prev_rax_tag = 0;
                    try e.a.movRegImm64(.rax, @bitCast(bits));
                    try e.a.movqXmmReg(pxmm, .rax);
                    return;
                }
            }
            if (e.findFuncPin(r)) |fpin| {
                if (bits == 0) {
                    try e.a.xorRegReg(fpin.gp, fpin.gp);
                } else if (bits >= 0 and bits <= std.math.maxInt(u32)) {
                    try e.a.movRegImm32(fpin.gp, @intCast(bits));
                } else if (bits >= std.math.minInt(i32) and bits <= std.math.maxInt(i32)) {
                    try e.a.movRegImm32Sx(fpin.gp, @intCast(bits));
                } else {
                    try e.a.movRegImm64(fpin.gp, @bitCast(bits));
                }
                return;
            }
        }
        const off = e.regOff(r);
        if (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]) {
            try e.a.movRegMem(.r11, .rbp, off);
            if (bits >= std.math.minInt(i32) and bits <= std.math.maxInt(i32)) {
                try e.a.movMemImm32(.r11, 0, @intCast(bits));
            } else {
                try e.a.movRegImm64(.rax, @bitCast(bits));
                try e.a.movMemReg(.r11, 0, .rax);
            }
            try e.a.movMemImm32(.r11, 8, tag);
        } else {
            if (bits >= std.math.minInt(i32) and bits <= std.math.maxInt(i32)) {
                try e.a.movMemImm32(.rbp, off, @intCast(bits));
            } else {
                try e.a.movRegImm64(.rax, @bitCast(bits));
                try e.a.movMemReg(.rbp, off, .rax);
            }
            const skip_tag = (singleStaticTag(e.cur_pi, r) != null) or (certain and e.isDefTagDeadInBB(e.cur_emit_pc, r));
            if (!skip_tag) {
                try e.a.movMemImm32(.rbp, off + 8, tag);
            }
            if (certain and r < e.bb_known_tag.len) {
                e.bb_known_tag[r] = tag;
                e.bb_fwd_active = true;
            }
        }
    }

    /// Build reversed inline chain (innermost -> outermost) for `FaultTable`.
    fn reversedInlineChain(e: *Emitter) ![]const fault.InlineFrame {
        if (e.inline_depth == 0) return &.{};
        var out = try e.mem.alloc(fault.InlineFrame, e.inline_depth);
        for (0..e.inline_depth) |i| {
            out[i] = e.inline_stack[e.inline_depth - 1 - i];
        }
        return out;
    }

    fn emitSimpleFault(e: *Emitter, pc: usize, msg: []const u8) !L {
        const full = try std.fmt.allocPrint(e.mem, "{s} at ", .{msg});
        const chain = try e.reversedInlineChain();
        return e.faults.add(e.a, full, e.lineAt(pc), e.fnName(), chain);
    }

    fn deferTypeFault(e: *Emitter, pc: usize, reg: ?u16, tag_reg: x.Reg, prefix: []const u8) !L {
        const lbl = try e.a.label();
        try e.deferred_type_faults.append(e.mem, .{
            .lbl = lbl,
            .pc = pc,
            .pi = e.cur_pi,
            .reg = reg,
            .tag_reg = tag_reg,
            .prefix = prefix,
            .fn_name = e.fnName(),
            .chain = try e.reversedInlineChain(),
        });
        return lbl;
    }

    fn deferBitTypeFault(e: *Emitter, pc: usize, tag_reg: x.Reg, f64_lbl: L) !L {
        const lbl = try e.a.label();
        const chain = try e.reversedInlineChain();
        try e.deferred_type_faults.append(e.mem, .{
            .lbl = lbl,
            .pc = pc,
            .pi = e.cur_pi,
            .reg = null,
            .tag_reg = tag_reg,
            .prefix = "attempt to perform bitwise operation on",
            .fn_name = e.fnName(),
            .chain = chain,
            .f64_lbl = f64_lbl,
        });
        return lbl;
    }

    fn captureRegLoc(e: *const Emitter, r_in: u16) RegLoc {
        const r = e.resolveBbCopy(r_in);
        if (e.bb_fwd_active and r < e.bb_const_i64.len) {
            if (e.bb_const_i64[r]) |cv| return .{ .const_i64 = cv };
            if (e.bb_hoist_off[r]) |hoff| return .{ .hoist_r12 = hoff };
        }
        if (e.inline_depth >= 1) {
            if (e.inline_ctx) |ictx| {
                if (r < ictx.param_alias_reg.len) {
                    if (ictx.param_alias_reg[r]) |cr| {
                        if (e.cur_active_loop) |al_lp| {
                            if (al_lp.findPinSlot(cr)) |ps| return .{ .gp_pin = .{ .gp = ps.gp, .tag = ps.tag } };
                            if (al_lp.findFpPin(cr)) |pxmm| return .{ .xmm_pin = pxmm };
                        }
                        if (e.findFuncPin(cr)) |fpin| return .{ .gp_pin = .{ .gp = fpin.gp, .tag = fpin.tag } };
                        return .{ .frame = .{
                            .off = ictx.root_reg_base - @as(i32, cr) * 16,
                            .captured = false,
                            .static_tag = singleStaticTag(ictx.root_pi, cr),
                        } };
                    }
                }
            }
        }
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPinSlot(r)) |ps| return .{ .gp_pin = .{ .gp = ps.gp, .tag = ps.tag } };
                if (al_lp.findFpPin(r)) |pxmm| return .{ .xmm_pin = pxmm };
            }
            if (e.findFuncPin(r)) |fpin| return .{ .gp_pin = .{ .gp = fpin.gp, .tag = fpin.tag } };
        }
        const is_cap = (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]);
        const ktag = singleStaticTag(e.cur_pi, r) orelse (if (!is_cap and e.bb_fwd_active and r < e.bb_known_tag.len) e.bb_known_tag[r] else null);
        return .{ .frame = .{
            .off = e.regOff(r),
            .captured = is_cap,
            .static_tag = ktag,
        } };
    }

    fn captureDstRegLoc(e: *const Emitter, r: u16) RegLoc {
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.findPinSlot(r)) |ps| return .{ .gp_pin = .{ .gp = ps.gp, .tag = ps.tag } };
                if (al_lp.findFpPin(r)) |pxmm| return .{ .xmm_pin = pxmm };
            }
            if (e.findFuncPin(r)) |fpin| return .{ .gp_pin = .{ .gp = fpin.gp, .tag = fpin.tag } };
        }
        return .{ .frame = .{
            .off = e.regOff(r),
            .captured = (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]),
            .static_tag = singleStaticTag(e.cur_pi, r),
        } };
    }

    fn emitLoadRegLoc(e: *Emitter, loc: RegLoc, val_reg: x.Reg, tag_reg: x.Reg) !void {
        switch (loc) {
            .const_i64 => |cv| {
                if (cv == 0) {
                    try e.a.xorRegReg(val_reg, val_reg);
                } else if (cv >= 0 and cv <= std.math.maxInt(u32)) {
                    try e.a.movRegImm32(val_reg, @intCast(cv));
                } else if (cv >= std.math.minInt(i32) and cv <= std.math.maxInt(i32)) {
                    try e.a.movRegImm32Sx(val_reg, @intCast(cv));
                } else {
                    try e.a.movRegImm64(val_reg, @bitCast(cv));
                }
                try e.a.movRegImm32(tag_reg, ef.tag_i64);
            },
            .hoist_r12 => |hoff| {
                try e.a.movRegMem(val_reg, .r12, hoff);
                try e.a.movRegMem(tag_reg, .r12, hoff + 8);
            },
            .gp_pin => |gp| {
                if (val_reg != gp.gp) try e.a.movRegReg(val_reg, gp.gp);
                try e.a.movRegImm32(tag_reg, gp.tag);
            },
            .xmm_pin => |pxmm| {
                try e.a.movqRegXmm(val_reg, pxmm);
                try e.a.movRegImm32(tag_reg, ef.tag_f64);
            },
            .frame => |fr| {
                if (fr.captured) {
                    const p = scratchPtrReg(val_reg, tag_reg);
                    try e.a.movRegMem(p, .rbp, fr.off);
                    try e.a.movRegMem(val_reg, p, 0);
                    try e.a.movRegMem(tag_reg, p, 8);
                } else {
                    try e.a.movRegMem(val_reg, .rbp, fr.off);
                    if (fr.static_tag) |st| {
                        try e.a.movRegImm32(tag_reg, st);
                    } else {
                        try e.a.movRegMem(tag_reg, .rbp, fr.off + 8);
                    }
                }
            },
        }
    }

    fn emitLoadRegLocBits(e: *Emitter, loc: RegLoc, val_reg: x.Reg) !void {
        switch (loc) {
            .const_i64 => |cv| {
                if (cv == 0) {
                    try e.a.xorRegReg(val_reg, val_reg);
                } else if (cv >= 0 and cv <= std.math.maxInt(u32)) {
                    try e.a.movRegImm32(val_reg, @intCast(cv));
                } else if (cv >= std.math.minInt(i32) and cv <= std.math.maxInt(i32)) {
                    try e.a.movRegImm32Sx(val_reg, @intCast(cv));
                } else {
                    try e.a.movRegImm64(val_reg, @bitCast(cv));
                }
            },
            .hoist_r12 => |hoff| try e.a.movRegMem(val_reg, .r12, hoff),
            .gp_pin => |gp| if (val_reg != gp.gp) try e.a.movRegReg(val_reg, gp.gp),
            .xmm_pin => |pxmm| try e.a.movqRegXmm(val_reg, pxmm),
            .frame => |fr| {
                if (fr.captured) {
                    const p = scratchPtrReg(val_reg, val_reg);
                    try e.a.movRegMem(p, .rbp, fr.off);
                    try e.a.movRegMem(val_reg, p, 0);
                } else {
                    try e.a.movRegMem(val_reg, .rbp, fr.off);
                }
            },
        }
    }

    fn emitStoreRegLoc(e: *Emitter, loc: RegLoc, val_reg: x.Reg, tag_reg: x.Reg) !void {
        switch (loc) {
            .gp_pin => |gp| if (gp.gp != val_reg) try e.a.movRegReg(gp.gp, val_reg),
            .xmm_pin => |pxmm| try e.a.movqXmmReg(pxmm, val_reg),
            .frame => |fr| {
                if (fr.captured) {
                    const p = scratchPtrReg(val_reg, tag_reg);
                    try e.a.movRegMem(p, .rbp, fr.off);
                    try e.a.movMemReg(p, 0, val_reg);
                    try e.a.movMemReg(p, 8, tag_reg);
                } else {
                    try e.a.movMemReg(.rbp, fr.off, val_reg);
                    if (fr.static_tag == null) {
                        try e.a.movMemReg(.rbp, fr.off + 8, tag_reg);
                    }
                }
            },
            else => unreachable,
        }
    }

    fn activeHoistedSlotMask(e: *const Emitter) u8 {
        const al_lp = e.cur_active_loop orelse return 0;
        if (!al_lp.hoisted_arrs_active) return 0;
        var mask: u8 = 0;
        for (al_lp.sp.hoisted_arrs[0..al_lp.sp.hoisted_arr_count]) |ha| {
            if (ha.slot_idx < 8) mask |= @as(u8, 1) << @intCast(ha.slot_idx);
        }
        return mask;
    }

    fn flushDeferredTypeFaults(e: *Emitter) !void {
        for (e.deferred_div_caches.items) |dc| {
            e.a.bind(dc.miss_lbl);
            try e.a.push(.rax);
            try e.a.movRegReg(.rdi, .rcx);
            try alloc.leaRegMem(e.a, .rsi, .r12, dc.coff);
            try rt.call(e.a, e.vrt.recip_store);
            try e.a.pop(.rax);
            try e.a.jmp(dc.hit_lbl);

            e.a.bind(dc.slow_lbl);
            try e.a.movRegMem(.rsi, .r12, dc.coff + 8);
            try rt.call(e.a, e.vrt.fdiv_recip_scalar);
            if (dc.is_mod) {
                try e.a.movRegMem(.rcx, .r12, dc.coff);
                try e.a.imulRegReg(.rax, .rcx);
                try e.a.subRegReg(.rdi, .rax);
                try e.a.movRegReg(.rax, .rdi);
            }
            try e.a.jmp(dc.done_lbl);
        }
        e.deferred_div_caches.clearRetainingCapacity();

        for (e.deferred_table_gets.items) |dg| {
            e.a.bind(dg.lbl);
            if (!dg.tbl_already_in_rdi) {
                if (dg.tbl_fault_lbl) |tfl| {
                    try e.emitLoadRegLoc(dg.tbl_loc, .rdi, .r8);
                    try e.a.cmpRegImm32(.r8, ef.tag_table);
                    try e.a.jcc(.ne, tfl);
                } else {
                    try e.emitLoadRegLocBits(dg.tbl_loc, .rdi);
                }
            }
            try e.emitLoadRegLoc(dg.key_loc, .rsi, .rdx);
            try rt.call(e.a, e.xrt_lbls.rt_uarr_get);
            if (!dg.skip_spill) {
                try e.emitStoreRegLoc(dg.dst_loc, .rax, .rdx);
            }
            try e.a.jmp(dg.done_lbl);
        }
        e.deferred_table_gets.clearRetainingCapacity();

        for (e.deferred_table_sets.items) |ds| {
            if (ds.append_lbl) |albl| {
                e.a.bind(albl);
                try e.a.cmpRegReg(.r11, .r9);
                try e.a.jcc(.ne, ds.lbl);
                try e.a.movRegMem(.rdi, .r12, ds.append_aoff + 16); // hdr
                try e.a.movRegMem32(.rcx, .rdi, trt.hdr_arr_cap);
                try e.a.cmpRegReg(.rdx, .rcx);
                try e.a.jcc(.ae, ds.lbl);
                try e.a.movRegMem(.r10, .r12, ds.append_aoff + 0); // buf
                try e.a.storeMemSibReg(.r10, .rdx, 8, 0, .r8);
                try e.a.movMemReg32(.rdi, trt.hdr_arr_live, .rdx);
                try e.a.movMemReg(.r12, ds.append_aoff + 8, .rdx); // updated len = k
                try e.a.addRegImm32(.rdx, 1);
                try e.a.movMemReg32(.rdi, trt.hdr_ext_size, .rdx);
                try e.a.jmp(ds.done_lbl);
            }
            e.a.bind(ds.lbl);
            if (ds.tbl_already_in_rdi) {
                try e.a.movRegReg(.rsi, .rdi);
            } else if (ds.tbl_fault_lbl) |tfl| {
                try e.emitLoadRegLoc(ds.tbl_loc, .rsi, .r8);
                try e.a.cmpRegImm32(.r8, ef.tag_table);
                try e.a.jcc(.ne, tfl);
            } else {
                try e.emitLoadRegLocBits(ds.tbl_loc, .rsi);
            }
            try e.emitArenaPtr(.rdi);
            try e.emitLoadRegLoc(ds.key_loc, .rdx, .rcx);
            try e.emitLoadRegLoc(ds.val_loc, .r8, .r9);
            try rt.call(e.a, e.xrt_lbls.rt_uarr_set);
            const ok = try e.a.label();
            try alloc.testRegReg(e.a, .rax, .rax);
            try e.a.jcc(.e, ok);
            try e.a.cmpRegImm32(.rax, trt.status_oom);
            try e.a.jcc(.e, e.oom_lbl);
            try e.a.cmpRegImm32(.rax, trt.key_nil);
            try e.a.jcc(.e, ds.fault_nil);
            try e.a.jmp(ds.fault_nan);
            e.a.bind(ok);
            if (ds.hoisted_slot_mask != 0) {
                try e.emitLoadRegLocBits(ds.tbl_loc, .rcx);
                var sm = ds.hoisted_slot_mask;
                while (sm != 0) {
                    const slot: u8 = @intCast(@ctz(sm));
                    sm &= sm - 1;
                    const aoff = hoisted_arrs_off + @as(i32, slot) * 32;
                    const skip_s = try e.a.label();
                    try e.a.movRegMem(.rdi, .r12, aoff + 16);
                    try e.a.cmpRegReg(.rdi, .rcx);
                    try e.a.jcc(.ne, skip_s);
                    try a_lea_r12(e.a, .rsi, aoff);
                    try e.a.push(.rcx);
                    try e.a.subRegImm32(.rsp, 8);
                    try rt.call(e.a, e.xrt_lbls.rt_sync_hoisted_arr);
                    try e.a.addRegImm32(.rsp, 8);
                    try e.a.pop(.rcx);
                    e.a.bind(skip_s);
                }
            }
            try e.a.jmp(ds.done_lbl);
        }
        e.deferred_table_sets.clearRetainingCapacity();
        for (e.deferred_float_ariths.items) |da| {
            e.a.bind(da.lbl);
            if (da.lhs_known_i64) {
                try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
            } else {
                const lhs_is_f = try e.a.label();
                const lhs_ok = try e.a.label();
                try e.a.cmpRegImm32(.r8, ef.tag_f64);
                try e.a.jcc(.e, lhs_is_f);
                if (da.fault_lhs) |fl| {
                    try e.a.cmpRegImm32(.r8, ef.tag_i64);
                    try e.a.jcc(.ne, fl);
                }
                try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
                try e.a.jmp(lhs_ok);
                e.a.bind(lhs_is_f);
                try e.a.movqXmmReg(x.xmm0, .rax);
                e.a.bind(lhs_ok);
            }
            if (da.rhs_known_i64) {
                try e.a.cvtsi2sdRegReg(x.xmm1, .rcx);
            } else {
                const rhs_is_f = try e.a.label();
                const rhs_ok = try e.a.label();
                try e.a.cmpRegImm32(.r9, ef.tag_f64);
                try e.a.jcc(.e, rhs_is_f);
                if (da.fault_rhs) |fr| {
                    try e.a.cmpRegImm32(.r9, ef.tag_i64);
                    try e.a.jcc(.ne, fr);
                }
                try e.a.cvtsi2sdRegReg(x.xmm1, .rcx);
                try e.a.jmp(rhs_ok);
                e.a.bind(rhs_is_f);
                try e.a.movqXmmReg(x.xmm1, .rcx);
                e.a.bind(rhs_ok);
            }
            switch (da.op) {
                .add => try e.a.addsdRegReg(x.xmm0, x.xmm1),
                .sub => try e.a.subsdRegReg(x.xmm0, x.xmm1),
                .mul => try e.a.mulsdRegReg(x.xmm0, x.xmm1),
                .idiv => {
                    try e.a.divsdRegReg(x.xmm0, x.xmm1);
                    try xrt.roundDownXmm0(e.a);
                },
                .mod => {
                    try rt.call(e.a, e.t.float_mod);
                    if (!da.skip_spill) {
                        if (da.dst_captured) {
                            try e.a.movRegMem(.r11, .rbp, da.dst_off);
                            try e.a.movMemReg(.r11, 0, .rax);
                            try e.a.movMemReg(.r11, 8, .rdx);
                        } else {
                            try e.a.movMemReg(.rbp, da.dst_off, .rax);
                            try e.a.movMemReg(.rbp, da.dst_off + 8, .rdx);
                        }
                    }
                    try e.a.jmp(da.done_lbl);
                    continue;
                },
                else => unreachable,
            }
            try e.a.movqRegXmm(.rax, x.xmm0);
            try e.a.movRegImm32(.rdx, ef.tag_f64);
            if (!da.skip_spill) {
                if (da.dst_captured) {
                    try e.a.movRegMem(.r11, .rbp, da.dst_off);
                    try e.a.movMemReg(.r11, 0, .rax);
                    try e.a.movMemImm32(.r11, 8, ef.tag_f64);
                } else {
                    try e.a.movMemReg(.rbp, da.dst_off, .rax);
                    try e.a.movMemImm32(.rbp, da.dst_off + 8, ef.tag_f64);
                }
            }
            try e.a.jmp(da.done_lbl);
        }
        e.deferred_float_ariths.clearRetainingCapacity();

        const names = [7][]const u8{ "nil", "number", "number", "boolean", "string", "table", "function" };
        for (e.deferred_type_faults.items) |df| {
            e.a.bind(df.lbl);
            if (df.f64_lbl) |fl| {
                try e.a.cmpRegImm32(df.tag_reg, ef.tag_f64);
                try e.a.jcc(.e, fl);
            }
            const line: u32 = if (df.pc < df.pi.proto.spans.len) df.pi.proto.spans[df.pc].line else 1;
            var lbls: [7]L = undefined;
            for (names, 0..) |tname, ti| {
                const base = try std.fmt.allocPrint(e.mem, "{s} a {s} value", .{ df.prefix, tname });
                const msg = try fault.FaultTable.formatOriginMsg(e.mem, df.pi.proto, @intCast(df.pc), df.reg, base);
                lbls[ti] = try e.faults.add(e.a, msg, line, df.fn_name, df.chain);
            }
            for (0..7) |ti| {
                if (ti == 6) {
                    try e.a.jmp(lbls[ti]);
                } else {
                    try e.a.cmpRegImm32(df.tag_reg, @intCast(ti));
                    try e.a.jcc(.e, lbls[ti]);
                }
            }
        }
        e.deferred_type_faults.clearRetainingCapacity();
    }

    fn emitTypeFault(e: *Emitter, pc: usize, reg: ?u16, tag_reg: x.Reg, prefix: []const u8) !void {
        const names = [7][]const u8{ "nil", "number", "number", "boolean", "string", "table", "function" };
        const chain = try e.reversedInlineChain();
        var lbls: [7]L = undefined;
        for (names, 0..) |tname, ti| {
            const base = try std.fmt.allocPrint(e.mem, "{s} a {s} value", .{ prefix, tname });
            const msg = try fault.FaultTable.formatOriginMsg(e.mem, e.cur_pi.proto, @intCast(pc), reg, base);
            lbls[ti] = try e.faults.add(e.a, msg, e.lineAt(pc), e.fnName(), chain);
        }
        for (0..7) |ti| {
            if (ti == 6) {
                try e.a.jmp(lbls[ti]);
            } else {
                try e.a.cmpRegImm32(tag_reg, @intCast(ti));
                try e.a.jcc(.e, lbls[ti]);
            }
        }
    }

    fn emitCmpFault(e: *Emitter, pc: usize, t1_reg: x.Reg, t2_reg: x.Reg) !void {
        const names = [7][]const u8{ "nil", "number", "number", "boolean", "string", "table", "function" };
        const chain = try e.reversedInlineChain();
        var lbls: [7][7]L = undefined;
        for (names, 0..) |n1, ti1| {
            for (names, 0..) |n2, ti2| {
                const msg = if (std.mem.eql(u8, n1, n2))
                    try std.fmt.allocPrint(e.mem, "attempt to compare two {s} values at ", .{n1})
                else
                    try std.fmt.allocPrint(e.mem, "attempt to compare {s} with {s} at ", .{ n1, n2 });
                lbls[ti1][ti2] = try e.faults.add(e.a, msg, e.lineAt(pc), e.fnName(), chain);
            }
        }
        for (0..7) |ti1| {
            const next1 = try e.a.label();
            if (ti1 < 6) {
                try e.a.cmpRegImm32(t1_reg, @intCast(ti1));
                try e.a.jcc(.ne, next1);
            }
            for (0..7) |ti2| {
                if (ti2 == 6) {
                    try e.a.jmp(lbls[ti1][ti2]);
                } else {
                    try e.a.cmpRegImm32(t2_reg, @intCast(ti2));
                    try e.a.jcc(.e, lbls[ti1][ti2]);
                }
            }
            if (ti1 < 6) e.a.bind(next1);
        }
    }

    fn emitTableSetStatusCheck(e: *Emitter, pc: usize) !void {
        const ok = try e.a.label();
        try alloc.testRegReg(e.a, .rax, .rax);
        try e.a.jcc(.e, ok);
        try e.a.cmpRegImm32(.rax, trt.status_oom);
        try e.a.jcc(.e, e.oom_lbl);
        const f_nil = try e.emitSimpleFault(pc, "table index is nil");
        const f_nan = try e.emitSimpleFault(pc, "table index is NaN");
        try e.a.cmpRegImm32(.rax, trt.key_nil);
        try e.a.jcc(.e, f_nil);
        try e.a.jmp(f_nan);
        e.a.bind(ok);
    }

    // -----------------------------------------------------------------------
    // G4 Active Scalar Loop Lifecycle (enter / flush / exit)
    // -----------------------------------------------------------------------
    fn tryBuildActiveLoop(e: *Emitter, lp_idx: usize) ?ActiveLoop {
        if (e.inline_depth != 0) return null;
        const pi = e.cur_pi;
        const lp = pi.loops[lp_idx];
        if (lp.kind != .for_num) return null;
        const sp = e.plans.findScalar(pi.id, lp.header_pc) orelse return null;

        // Only innermost loops may pin registers / use shared global hoist slots!
        for (pi.loops, 0..) |other, oi| {
            if (oi != lp_idx and other.header_pc >= lp.body_start and other.end_pc <= lp.end_pc) return null;
        }
        // Only activate pinning/hoisting if there are NO nested non-loop jumps escaping past exit_pc except break/ret
        const p = pi.proto;
        const exit_pc: usize = lp.end_pc + 1;
        if (lp.body_start > lp.end_pc or lp.end_pc >= p.code.len) return null;
        // Verify no external jump enters inside the loop body
        for (p.code, 0..) |ins, pc| {
            if (pc >= lp.header_pc and pc <= lp.end_pc) continue;
            for (bc_live.successors(ins, @intCast(pc), p.code.len)) |opt_t| {
                if (opt_t) |tpc| {
                    if (tpc >= lp.body_start and tpc <= lp.end_pc) return null;
                }
            }
        }
        // Check if loop body ever writes to `for_base + 3` (user loop var)
        var writes_for_var = false;
        var has_break_or_ret = false;
        for (lp.body_start..lp.end_pc) |pc| {
            const ins = p.code[pc];
            if (ins.op == .ret or ins.op == .halt) has_break_or_ret = true;
            if (bc_live.mayWrite(ins, @intCast(pc), p.code.len, lp.for_base + 3)) {
                writes_for_var = true;
            }
            for (bc_live.successors(ins, @intCast(pc), p.code.len)) |opt_t| {
                if (opt_t) |tpc| {
                    if (tpc < lp.body_start or tpc > exit_pc) has_break_or_ret = true;
                }
            }
        }

        // Check if all pins are safe: flow-sensitive `lp.init_step_i64` guarantees `for_prep`
        // normalizes fb..fb+3 to exact `tag_i64` even when `limit` came from `tonumber(arg[k]) or N`!
        const fb = lp.for_base;
        const can_pin_for = !has_break_or_ret and
            fb + 3 < pi.reg_tags.len and
            !pi.is_captured[fb] and !pi.is_captured[fb + 1] and !pi.is_captured[fb + 2] and !pi.is_captured[fb + 3] and
            lp.init_step_i64;

        var al_lp = ActiveLoop{
            .sp = sp,
            .for_base = fb,
            .share_for_var = !writes_for_var,
            .exit_pc = exit_pc,
            .hoisted_arrs_active = (sp.hoisted_arr_count > 0),
            .hoisted_fields_active = (sp.hoisted_field_count > 0),
            .hoisted_divs_active = (sp.hoisted_div_count > 0),
        };

        // Pin hot non-captured i64 registers in callee-saved GPRs (`rbx`, `r13`, `r14`, `r15`) in ALL protos (`id >= 0`)!
        if (can_pin_for) {
            al_lp.pins[al_lp.pin_count] = .{ .vm_reg = fb, .gp = .rbx, .live_in = true, .live_out = true };
            al_lp.pin_count += 1;
            if (!sp.has_io) {
                const extra_gps = [3]x.Reg{ .r13, .r14, .r15 };
                var gi: usize = 0;
                for (sp.pinned_regs[0..sp.pinned_count], 0..) |pr_reg, idx| {
                    if (gi >= 3) break;
                    if (pr_reg == fb or pr_reg == fb + 3) continue;
                    al_lp.pins[al_lp.pin_count] = .{
                        .vm_reg = pr_reg,
                        .gp = extra_gps[gi],
                        .tag = sp.pinned_tags[idx],
                        .live_in = sp.pinned_live_in[idx],
                        .live_out = sp.pinned_live_out[idx],
                    };
                    al_lp.pin_count += 1;
                    al_lp.uses_print_regs = true;
                    gi += 1;
                }
                if (!sp.has_out_of_line_call and sp.ver_arr_mask != 0) {
                    al_lp.has_ver_loop = true;
                    while (gi < 3) {
                        var best_slot: ?u8 = null;
                        var best_hits: u16 = 0;
                        for (sp.hoisted_arrs[0..sp.hoisted_arr_count]) |ha| {
                            const can_pin_buf = (ha.ver_mode == 1 or ha.ver_mode == 2 or (ha.ver_mode == 3 and !ha.is_written));
                            if (!can_pin_buf or al_lp.buf_gp[ha.slot_idx] != null) continue;
                            if (ha.hits > best_hits) {
                                best_hits = ha.hits;
                                best_slot = ha.slot_idx;
                            }
                        }
                        const slot = best_slot orelse break;
                        al_lp.buf_gp[slot] = extra_gps[gi];
                        al_lp.uses_print_regs = true;
                        gi += 1;
                    }
                }
            }
            if (!sp.has_io and !sp.has_out_of_line_call) {
                const extra_xmms = [pl.max_fp_pinned_regs]x.Reg{ x.xmm6, x.xmm7, x.xmm8, x.xmm9, x.xmm10, x.xmm11 };
                for (sp.fp_pinned_regs[0..sp.fp_pinned_count], 0..) |fp_reg, fi| {
                    if (fp_reg == fb or fp_reg == fb + 3) continue;
                    al_lp.fp_pins[al_lp.fp_pin_count] = .{
                        .vm_reg = fp_reg,
                        .xmm = extra_xmms[al_lp.fp_pin_count],
                        .live_in = sp.fp_pinned_live_in[fi],
                        .live_out = sp.fp_pinned_live_out[fi],
                    };
                    al_lp.fp_pin_count += 1;
                }
            }
        }

        if (al_lp.pin_count == 0 and al_lp.fp_pin_count == 0 and !al_lp.hoisted_arrs_active and !al_lp.hoisted_fields_active and !al_lp.hoisted_divs_active) {
            return null;
        }
        return al_lp;
    }

    fn emitActiveLoopEnter(e: *Emitter, al_lp: ActiveLoop) !void {
        // 1. Preload hoisted read-only record fields (G4)
        if (al_lp.hoisted_fields_active) {
            for (al_lp.sp.hoisted_fields[0..al_lp.sp.hoisted_field_count]) |hf| {
                const off = hoisted_fields_off + @as(i32, hf.slot_idx) * 24;
                const bad = try e.a.label();
                const done = try e.a.label();
                try e.loadReg(hf.tbl_reg, .rax, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_table);
                try e.a.jcc(.ne, bad);
                const hf_sites = if (hf.tbl_sites != 0) hf.tbl_sites else if (hf.tbl_reg < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[hf.tbl_reg] else 0;
                switch (e.prog.flatFieldLookup(hf_sites, hf.str_id)) {
                    .slot => |slot| {
                        const foff: i32 = @as(i32, slot) * 16;
                        if (e.prog.flatFieldSingleTag(hf_sites, hf.str_id)) |ftag| {
                            try e.a.movRegImm32(.rdx, ftag);
                        } else {
                            try e.a.movRegMem(.rdx, .rax, foff + 8);
                        }
                        try e.a.movRegMem(.rax, .rax, foff);
                    },
                    .missing => {
                        try e.a.xorRegReg(.rax, .rax);
                        try e.a.xorRegReg(.rdx, .rdx);
                    },
                    .dynamic => {
                        try e.a.movRegReg(.rdi, .rax);
                        try e.a.movRegImm32(.rsi, @intCast(hf.str_id));
                        try e.a.movRegImm32(.rdx, ef.tag_str);
                        try rt.call(e.a, e.xrt_lbls.rt_uarr_get);
                    },
                }
                try e.a.movMemReg(.r12, off, .rax);
                try e.a.movMemReg(.r12, off + 8, .rdx);
                try e.a.movMemImm32(.r12, off + 16, 1);
                try e.a.jmp(done);
                e.a.bind(bad);
                try e.a.movMemImm32(.r12, off + 16, 0);
                e.a.bind(done);
            }
        }

        // 2. Preload up to 6 hoisted dense arrays (BOTH read & written, unboxed 8B or read-only boxed9;
        //    slow_set refreshes matching hdr slots via rt_sync_hoisted_arr -> 100% sound even under f(a, a)!)
        if (al_lp.hoisted_arrs_active) {
            for (al_lp.sp.hoisted_arrs[0..al_lp.sp.hoisted_arr_count]) |ha| {
                const aoff = hoisted_arrs_off + @as(i32, ha.slot_idx) * 32;
                const bad = try e.a.label();
                const is_boxed = try e.a.label();
                const done = try e.a.label();
                if (ha.field_str_id != 0 and ha.field_slot_idx < pl.max_hoisted_fields) {
                    const foff = hoisted_fields_off + @as(i32, ha.field_slot_idx) * 24;
                    try e.a.cmpDwordMemImm(.r12, foff + 16, 0);
                    try e.a.jcc(.e, bad);
                    try e.a.movRegMem(.rax, .r12, foff);
                    try e.a.movRegMem(.rdx, .r12, foff + 8);
                } else {
                    try e.loadReg(ha.tbl_reg, .rax, .rdx);
                }
                try e.a.cmpRegImm32(.rdx, ef.tag_table);
                try e.a.jcc(.ne, bad);
                try e.a.movMemReg(.r12, aoff + 16, .rax); // hdr (always saved when table, for rt_sync_hoisted_arr)
                try e.a.movzxRegMem16(.r8, .rax, trt.hdr_flags);
                try e.a.testRegImm32(.r8, xrt.flag_unboxed_mask);
                try e.a.jcc(.e, is_boxed);
                // Unboxed 8B: store buf at +0, len = ext_size - 1 at +8, mode = (flags >> 4) & 3 (1 or 2) at +24
                try e.a.movRegMem(.rcx, .rax, trt.hdr_arr_buf);
                try e.a.movMemReg(.r12, aoff + 0, .rcx);
                try e.a.movRegMem32(.rdx, .rax, trt.hdr_ext_size);
                try e.a.subRegImm32(.rdx, 1);
                try e.a.movMemReg(.r12, aoff + 8, .rdx);
                try e.a.shrRegImm8(.r8, 4);
                try e.a.andRegImm32(.r8, 3);
                try e.a.movMemReg(.r12, aoff + 24, .r8);
                try e.a.jmp(done);
                e.a.bind(is_boxed);
                if (ha.is_written) {
                    try e.a.testRegImm32(.r8, trt.flag_owns_children);
                    try e.a.jcc(.ne, bad);
                }
                try e.a.movRegMem(.rcx, .rax, trt.hdr_arr_buf);
                try e.a.movMemReg(.r12, aoff + 0, .rcx);
                try e.a.movRegMem32(.rdx, .rax, trt.hdr_arr_cap);
                try e.a.movMemReg(.r12, aoff + 8, .rdx);
                try e.a.movMemImm32(.r12, aoff + 24, 3);
                try e.a.jmp(done);
                e.a.bind(bad);
                try e.a.movMemImm32(.r12, aoff + 16, 0);
                try e.a.movMemImm32(.r12, aoff + 24, 0);
                e.a.bind(done);
            }
        }

        // 3. Precompute hoisted signed floor-div reciprocals & clear stateful 1-entry caches (G2b)
        // Inline/callee div cache slots are zeroed once at program entry so warm caches persist across calls!
        if (al_lp.hoisted_divs_active) {
            for (al_lp.sp.hoisted_divs[0..al_lp.sp.hoisted_div_count]) |hd| {
                const coff = div_cache_off + @as(i32, hd.cache_slot) * 32;
                if (hd.is_const) continue;
                try e.a.movMemImm32(.r12, coff, 0); // invalidate slot
                if (!hd.is_stateful_cache) {
                    const skip = try e.a.label();
                    try e.loadReg(hd.divisor_reg, .rdi, .rdx);
                    try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                    try e.a.jcc(.ne, skip);
                    try alloc.testRegReg(e.a, .rdi, .rdi);
                    try e.a.jcc(.e, skip);
                    try alloc.leaRegMem(e.a, .rsi, .r12, coff);
                    try rt.call(e.a, e.vrt.recip_store);
                    e.a.bind(skip);
                }
            }
        }

        // 4. Save stdout stream regs if pinning r13/r14/r15 (safe across nested callees!), then load GPR & XMM pins
        if (al_lp.uses_print_regs) {
            const already_saved = try e.a.label();
            try e.a.cmpQwordMemImm8(.r12, print_save_off, 0);
            try e.a.jcc(.ne, already_saved);
            try e.a.movMemReg(.r12, print_save_off + 8, .r13);
            try e.a.movMemReg(.r12, print_save_off + 16, .r14);
            try e.a.movMemReg(.r12, print_save_off + 24, .r15);
            try e.a.movMemReg(.r12, print_save_off, .rbp);
            e.a.bind(already_saved);
        }
        for (al_lp.pins[0..al_lp.pin_count]) |p| {
            if (!p.live_in) continue;
            const off = e.regOff(p.vm_reg);
            try e.a.movRegMem(p.gp, .rbp, off);
        }
        for (al_lp.fp_pins[0..al_lp.fp_pin_count]) |fp| {
            if (!fp.live_in) continue;
            const off = e.regOff(fp.vm_reg);
            try e.a.movRegMem(.rax, .rbp, off);
            try e.a.movqXmmReg(fp.xmm, .rax);
        }
    }

    fn emitActiveLoopExit(e: *Emitter, al_lp: ActiveLoop) !void {
        for (al_lp.pins[0..al_lp.pin_count]) |p| {
            if (!p.live_out and p.vm_reg != al_lp.for_base) continue;
            const off = e.regOff(p.vm_reg);
            try e.a.movMemReg(.rbp, off, p.gp);
            try e.a.movMemImm32(.rbp, off + 8, p.tag);
            if (al_lp.share_for_var and p.vm_reg == al_lp.for_base) {
                const voff = e.regOff(al_lp.for_base + 3);
                try e.a.movMemReg(.rbp, voff, p.gp);
                try e.a.movMemImm32(.rbp, voff + 8, ef.tag_i64);
            }
        }
        for (al_lp.fp_pins[0..al_lp.fp_pin_count]) |fp| {
            if (!fp.live_out) continue;
            const off = e.regOff(fp.vm_reg);
            try e.a.movqRegXmm(.rax, fp.xmm);
            try e.a.movMemReg(.rbp, off, .rax);
            try e.a.movMemImm32(.rbp, off + 8, ef.tag_f64);
        }
        if (al_lp.uses_print_regs) {
            if (e.cur_pi.id == 0 or e.cur_pi.effect.has_io) {
                try e.a.movRegMem(.r13, .r12, print_save_off + 8);
                try e.a.movRegMem(.r14, .r12, print_save_off + 16);
                try e.a.movRegMem(.r15, .r12, print_save_off + 24);
                try e.a.movMemImm32(.r12, print_save_off, 0);
            } else {
                // Restore caller's r13..r15 saved in callee prologue, and clear print_save_off iff we owned it
                try e.a.movRegMem(.r13, .rbp, -24);
                try e.a.movRegMem(.r14, .rbp, -32);
                try e.a.movRegMem(.r15, .rbp, -40);
                const keep_ps = try e.a.label();
                try e.a.cmpRegMem(.rbp, .r12, print_save_off);
                try e.a.jcc(.ne, keep_ps);
                try e.a.movMemImm32(.r12, print_save_off, 0);
                e.a.bind(keep_ps);
            }
        }
    }

    // -----------------------------------------------------------------------
    // G2b Exact Signed Floor-Div/Mod Emission (hoisted / 1-entry cache / var)
    // Input: `rax = lhs (i64)`, `rcx = rhs (i64)` (for reg/hoisted forms).
    // Output: `rax = quotient (if !is_mod) or remainder (if is_mod)`.
    // -----------------------------------------------------------------------
    fn emitIntDivModG2b(e: *Emitter, is_mod: bool, pc: usize) !void {
        if (e.cur_active_loop) |al_lp| {
            if (e.inline_depth == 0) {
                if (al_lp.findDiv(pc)) |hd| {
                    if (hd.is_const and hd.const_val != 0) {
                        try xrt.emitIntDivModConst(e.a, is_mod, hd.const_val);
                        return;
                    }
                }
            }
        }
        const f_div0 = try e.emitSimpleFault(pc, "attempt to perform integer division or modulo by zero");

        const cache_off_opt: ?i32 = blk: {
            if (e.cur_active_loop) |al_lp| {
                if (e.inline_depth == 0) {
                    if (al_lp.findDiv(pc)) |hd| {
                        if (!hd.is_const) break :blk div_cache_off + @as(i32, hd.cache_slot) * 32;
                    }
                }
            }
            if (e.cur_active_loop != null or e.inline_depth > 0 or e.cur_pi.id > 0) {
                const islt: usize = e.next_div_cache_slot % inline_div_cache_slots;
                e.next_div_cache_slot += 1;
                break :blk inline_div_cache_off + @as(i32, @intCast(islt)) * 32;
            }
            break :blk null;
        };
        if (cache_off_opt) |coff| {
            const cache_miss = try e.a.label();
            const cache_hit = try e.a.label();
            const other_kind = try e.a.label();
            const slow_kind = try e.a.label();
            const done_div = try e.a.label();
            // Inline kind==2 (fallthrough) + kind==0 (+2^k, 4 insns); defer cache_miss & slow_kind (0 calls in loop!)
            try alloc.testRegReg(e.a, .rcx, .rcx);
            try e.a.jcc(.e, f_div0);
            try e.a.cmpRegMem(.rcx, .r12, coff);
            try e.a.jcc(.ne, cache_miss);
            e.a.bind(cache_hit);
            try e.a.movRegMem(.r8, .r12, coff + 24);
            try e.a.movRegReg(.rdi, .rax);
            try e.a.movRegMem(.rcx, .r12, coff + 16);
            try e.a.cmpRegImm32(.r8, 2);
            try e.a.jcc(.ne, other_kind);
            try e.a.movRegMem(.rsi, .r12, coff + 8);
            try e.a.movRegReg(.r9, .rdi);
            try e.a.sarRegImm8(.r9, 63);
            try e.a.xorRegReg(.rax, .r9);
            try avx2.mul64(e.a, .rsi);
            try e.a.movRegReg(.rax, .rdx);
            try e.a.shrRegCl(.rax);
            try e.a.xorRegReg(.rax, .r9);
            if (is_mod) {
                try e.a.movRegMem(.rcx, .r12, coff);
                try e.a.imulRegReg(.rax, .rcx);
                try e.a.subRegReg(.rdi, .rax);
                try e.a.movRegReg(.rax, .rdi);
            }
            try e.a.jmp(done_div);

            e.a.bind(other_kind);
            try alloc.testRegReg(e.a, .r8, .r8);
            try e.a.jcc(.ne, slow_kind);
            if (is_mod) {
                try e.a.movRegMem(.rcx, .r12, coff);
                try e.a.subRegImm32(.rcx, 1);
                try e.a.andRegReg(.rax, .rcx);
            } else {
                try e.a.sarRegCl(.rax);
            }
            e.a.bind(done_div);
            try e.deferred_div_caches.append(e.mem, .{
                .miss_lbl = cache_miss,
                .hit_lbl = cache_hit,
                .slow_lbl = slow_kind,
                .done_lbl = done_div,
                .coff = coff,
                .is_mod = is_mod,
            });
            return;
        }

        // Uncached varying runtime divisor: fast i32 `idiv32` + 64-bit `cqo; idiv` fallback
        try alloc.testRegReg(e.a, .rcx, .rcx);
        try e.a.jcc(.e, f_div0);
        try e.a.movRegReg(.rdi, .rax);
        try e.a.movRegReg(.rsi, .rcx);
        try rt.call(e.a, e.vrt.fdiv_var_scalar);
        if (is_mod) {
            try e.a.movRegReg(.rax, .rdx);
        }
    }

    // -----------------------------------------------------------------------
    // Table Indexing & Field Access (with G4 hoisted read-only fast paths!)
    // -----------------------------------------------------------------------
    fn allSitesUnboxed(e: *const Emitter, pc: usize, tbl_r: u16) ef.ArrayKind {
        const pc_m = if (pc < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[pc] else 0;
        const sites_m = if (pc_m != 0) pc_m else if (tbl_r < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[tbl_r] else 0;
        if (sites_m == 0) return .boxed9;
        var m = sites_m;
        var kind: ?ef.ArrayKind = null;
        while (m != 0) {
            const bit: u7 = @intCast(@ctz(m));
            m &= m - 1;
            const k = e.prog.sites[bit].array_kind;
            if (k == .boxed9) return .boxed9;
            if (kind) |prev| {
                if (prev != k) return .boxed9;
            } else kind = k;
        }
        return kind orelse .boxed9;
    }

    fn allSitesBoxed(e: *const Emitter, pc: usize, tbl_r: u16) bool {
        const pc_m = if (pc < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[pc] else 0;
        const sites_m = if (pc_m != 0) pc_m else if (tbl_r < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[tbl_r] else 0;
        if (sites_m == 0) return false;
        var m = sites_m;
        while (m != 0) {
            const bit: u7 = @intCast(@ctz(m));
            m &= m - 1;
            const s = e.prog.sites[bit];
            if (s.is_flat_record or s.array_kind != .boxed9) return false;
        }
        return true;
    }

    fn effectiveTblReg(e: *const Emitter, tbl_r: u16) ?u16 {
        const base_r = e.resolveBbTbl(tbl_r);
        if (e.inline_depth == 0) return base_r;
        if (e.inline_ctx) |ictx| {
            if (base_r < ictx.param_caller_regs.len) return ictx.param_caller_regs[base_r];
        }
        return null;
    }

    fn a_lea_r12(a: *A, dst: x.Reg, off: i32) !void {
        try alloc.leaRegMem(a, dst, .r12, off);
    }

    fn emitGetTableOp(e: *Emitter, pc: usize, tbl_r: u16, key_is_str_const: ?u32, key_r: u16, dst_r: u16) !void {
        const eff_tbl_r: ?u16 = e.effectiveTblReg(tbl_r);

        // G4 Fast Path 0: Immutable compile-time-constant flat record field (0 loads, folds into `mulq`/imm32!)
        if (key_is_str_const) |str_id| {
            if (e.isKnownTableAt(pc, tbl_r)) {
                const pc_m0 = if (pc < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[pc] else 0;
                const sites_m0 = if (pc_m0 != 0) pc_m0 else if (tbl_r < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[tbl_r] else 0;
                if (e.prog.flatFieldConstI64(sites_m0, str_id)) |cval| {
                    if (e.isDeadInBasicBlock(pc, dst_r, null, false)) {
                        e.invalidateBbReg(dst_r);
                        e.bb_const_i64[dst_r] = cval;
                        e.bb_fwd_active = true;
                        e.next_rax_reg = e.prev_rax_reg;
                        e.next_rax_tag = e.prev_rax_tag;
                        e.next_rdx_tag = e.prev_rdx_tag;
                        return;
                    }
                    try e.storeRegImmCertain(dst_r, cval, ef.tag_i64);
                    if (dst_r < e.bb_const_i64.len and !(dst_r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[dst_r])) {
                        e.bb_const_i64[dst_r] = cval;
                        e.bb_fwd_active = true;
                    }
                    return;
                }
            }
        }

        // G4 Fast Path 1: Hoisted read-only record field (2 instructions, survives across calls & inlined helpers!)
        if (key_is_str_const) |str_id| {
            if (eff_tbl_r) |etbl| {
                if (e.cur_active_loop) |al_lp| {
                    if (al_lp.findField(etbl, str_id)) |slot_idx| {
                        const off = hoisted_fields_off + @as(i32, slot_idx) * 24;
                        const opt_farr = al_lp.findFieldArr(etbl, str_id);
                        if (e.isKnownTableAt(pc, tbl_r)) {
                            if (e.isDeadInBasicBlock(pc, dst_r, null, opt_farr != null)) {
                                e.invalidateBbReg(dst_r);
                                e.bb_hoist_off[dst_r] = off;
                                e.bb_field_arr[dst_r] = opt_farr;
                                e.bb_fwd_active = true;
                                e.next_rax_reg = e.prev_rax_reg;
                                e.next_rax_tag = e.prev_rax_tag;
                                e.next_rdx_tag = e.prev_rdx_tag;
                                return;
                            }
                            try e.a.movRegMem(.rax, .r12, off);
                            try e.a.movRegMem(.rdx, .r12, off + 8);
                            try e.storeReg(dst_r, .rax, .rdx);
                            if (opt_farr != null and dst_r < e.bb_field_arr.len) {
                                e.bb_field_arr[dst_r] = opt_farr;
                                e.bb_fwd_active = true;
                            }
                            if (e.canCacheRax(dst_r)) {
                                e.next_rax_reg = dst_r;
                                e.next_rax_tag = if (e.isKnownI64(dst_r)) ef.tag_i64 else if (dst_r < e.cur_pi.reg_tags.len and e.cur_pi.reg_tags[dst_r] == ef.m_f64) ef.tag_f64 else 0;
                            }
                            return;
                        }
                        const slow = try e.a.label();
                        const done = try e.a.label();
                        try e.a.cmpDwordMemImm(.r12, off + 16, 0);
                        try e.a.jcc(.e, slow);
                        try e.a.movRegMem(.rax, .r12, off);
                        try e.a.movRegMem(.rdx, .r12, off + 8);
                        try e.storeReg(dst_r, .rax, .rdx);
                        try e.a.jmp(done);
                        e.a.bind(slow);
                        try e.emitGetTableSlow(pc, tbl_r, str_id, key_r, dst_r);
                        e.a.bind(done);
                        return;
                    }
                }
            }
        }

        // G4 Fast Path 2: Hoisted dense array `t[k]` (direct, temp-aliased, OR hoisted record-field array `c.a[k]`!)
        if (key_is_str_const == null) {
            const opt_aslot: ?u8 = blk_as: {
                if (e.bb_fwd_active and tbl_r < e.bb_field_arr.len) {
                    if (e.bb_field_arr[tbl_r]) |fs| break :blk_as fs;
                }
                if (eff_tbl_r) |etbl| {
                    if (e.cur_active_loop) |al_lp| break :blk_as al_lp.findArr(etbl);
                }
                break :blk_as null;
            };
            if (opt_aslot) |aslot| {
                const aoff = hoisted_arrs_off + @as(i32, aslot) * 32;
                const ver_mode: u8 = if (e.in_fast_version and e.cur_active_loop != null) e.cur_active_loop.?.sp.hoisted_arrs[aslot].ver_mode else 0;
                const pinned_buf: ?x.Reg = if (ver_mode != 0) e.cur_active_loop.?.buf_gp[aslot] else null;
                if (ver_mode != 0 and e.isKnownI64At(pc, key_r)) {
                    const al_lp = e.cur_active_loop.?;
                    const idx_r = e.resolveIdxRange(key_r);
                    if (al_lp.sp.hasVerCheck(aslot, idx_r)) {
                        e.prev_rdx_tag = false;
                        if (ver_mode == 1 or ver_mode == 2) {
                            const skip_spill_v = e.isConsumedImmediatelyFromRax(pc, dst_r, ver_mode);
                            try e.loadRegBits(key_r, .rcx);
                            if (pinned_buf) |bgp| {
                                try e.a.loadRegMemSib(.rax, bgp, .rcx, 8, false, 0);
                            } else {
                                try e.a.movRegMem(.r10, .r12, aoff + 0);
                                try e.a.loadRegMemSib(.rax, .r10, .rcx, 8, false, 0);
                            }
                            if (skip_spill_v) {
                                e.invalidateBbReg(dst_r);
                                if (dst_r < e.bb_known_tag.len) {
                                    e.bb_known_tag[dst_r] = ver_mode;
                                    e.bb_fwd_active = true;
                                }
                            } else {
                                try e.storeRegTagImmCertain(dst_r, .rax, ver_mode);
                            }
                            if (e.canCacheRax(dst_r)) {
                                e.next_rax_reg = dst_r;
                                e.next_rax_tag = ver_mode;
                                e.next_rdx_tag = false;
                            }
                            return;
                        } else if (ver_mode == 3) {
                            const ftag_v: u8 = singleStaticTag(e.cur_pi, dst_r) orelse 0;
                            const skip_spill_v = (ftag_v != 0 and e.isConsumedImmediatelyFromRax(pc, dst_r, ftag_v)) or e.isConsumedImmediatelyFromRaxPoly(pc, dst_r);
                            try e.loadRegBits(key_r, .rcx);
                            try e.a.movRegMem(.r9, .r12, aoff + 8);
                            if (pinned_buf) |bgp| {
                                try e.a.loadRegMemSib(.rax, bgp, .rcx, 8, false, 0);
                                try e.a.shlRegImm8(.r9, 3);
                                try e.a.addRegReg(.r9, bgp);
                                try e.a.loadRegMemSib(.rdx, .r9, .rcx, 1, false, 0);
                            } else {
                                try e.a.movRegMem(.r10, .r12, aoff + 0);
                                try e.a.loadRegMemSib(.rax, .r10, .rcx, 8, false, 0);
                                try e.a.shlRegImm8(.r9, 3);
                                try e.a.addRegReg(.r10, .r9);
                                try e.a.loadRegMemSib(.rdx, .r10, .rcx, 1, false, 0);
                            }
                            if (skip_spill_v) {
                                e.invalidateBbReg(dst_r);
                            } else {
                                try e.storeReg(dst_r, .rax, .rdx);
                            }
                            if (e.canCacheRax(dst_r)) {
                                e.next_rax_reg = dst_r;
                                e.next_rax_tag = ftag_v;
                                e.next_rdx_tag = true;
                            }
                            return;
                        }
                    }
                }
                const ukind: ef.ArrayKind = if (ver_mode == 1) .unboxed_i64 else if (ver_mode == 2) .unboxed_f64 else e.allSitesUnboxed(pc, tbl_r);
                const all_boxed = (ver_mode == 3) or (ukind == .boxed9 and e.allSitesBoxed(pc, tbl_r));
                const ftag: u8 = if (ukind == .unboxed_i64) ef.tag_i64 else if (ukind == .unboxed_f64) ef.tag_f64 else (singleStaticTag(e.cur_pi, dst_r) orelse 0);
                const skip_spill = (ftag != 0 and e.isConsumedImmediatelyFromRax(pc, dst_r, ftag));
                const tbl_loc = e.captureRegLoc(tbl_r);
                const key_loc = e.captureRegLoc(key_r);
                const dst_loc = e.captureDstRegLoc(dst_r);
                const tbl_fault_lbl: ?L = if (e.isKnownTableAt(pc, tbl_r)) null else try e.deferTypeFault(pc, tbl_r, .r8, "attempt to index");
                const slow = try e.a.label();
                const done = try e.a.label();
                e.prev_rdx_tag = false;
                if (ver_mode == 0) {
                    try e.a.movRegMem(.rdx, .r12, aoff + 24); // mode: 0=invalid, 1=i64, 2=f64, 3=boxed9
                    if (ukind == .unboxed_i64) {
                        try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                        try e.a.jcc(.ne, slow);
                    } else if (ukind == .unboxed_f64) {
                        try e.a.cmpRegImm32(.rdx, ef.tag_f64);
                        try e.a.jcc(.ne, slow);
                    } else if (all_boxed) {
                        try e.a.cmpRegImm32(.rdx, 3);
                        try e.a.jcc(.ne, slow);
                    } else {
                        try alloc.testRegReg(e.a, .rdx, .rdx);
                        try e.a.jcc(.e, slow);
                    }
                } else if (ver_mode == 1 or ver_mode == 2) {
                    try e.a.movRegImm32(.rdx, ver_mode);
                }
                if (e.isKnownI64At(pc, key_r)) {
                    try e.loadRegBits(key_r, .rcx);
                } else {
                    try e.loadReg(key_r, .rcx, .r8);
                    try e.a.cmpRegImm32(.r8, ef.tag_i64);
                    try e.a.jcc(.ne, slow);
                }
                if (all_boxed) {
                    // Straight-line boxed9 read: 0 unboxed branches, 0 taken jumps, 0 calls!
                    try e.a.movRegMem(.r9, .r12, aoff + 8); // cap
                    try e.a.cmpRegReg(.rcx, .r9);
                    try e.a.jcc(.ae, slow);
                    try e.a.movRegMem(.r10, .r12, aoff + 0); // buf
                    try e.a.loadRegMemSib(.rax, .r10, .rcx, 8, false, 0); // bits
                    try e.a.shlRegImm8(.r9, 3);
                    try e.a.addRegReg(.r10, .r9); // tags
                    try e.a.loadRegMemSib(.rdx, .r10, .rcx, 1, false, 0); // tag byte
                    if (skip_spill) {
                        e.invalidateBbReg(dst_r);
                    } else {
                        try e.storeReg(dst_r, .rax, .rdx);
                    }
                } else {
                    const boxed_path = if (ukind == .boxed9) try e.a.label() else undefined;
                    if (ukind == .boxed9) {
                        try e.a.cmpRegImm32(.rdx, 3);
                        try e.a.jcc(.e, boxed_path);
                    }
                    // Unboxed 8B read: check unsigned (k - 1) < len, load buf[k], tag = rdx (1 or 2)
                    try e.a.movRegReg(.r8, .rcx);
                    try e.a.subRegImm32(.r8, 1);
                    try e.a.cmpRegMem(.r8, .r12, aoff + 8); // len = ext_size - 1
                    try e.a.jcc(.ae, slow);
                    try e.a.movRegMem(.r10, .r12, aoff + 0); // buf
                    try e.a.loadRegMemSib(.rax, .r10, .rcx, 8, false, 0);
                    if (skip_spill) {
                        e.invalidateBbReg(dst_r);
                    } else if (ukind == .unboxed_i64) {
                        try e.storeRegTagImm(dst_r, .rax, ef.tag_i64);
                    } else if (ukind == .unboxed_f64) {
                        try e.storeRegTagImm(dst_r, .rax, ef.tag_f64);
                    } else {
                        try e.storeReg(dst_r, .rax, .rdx);
                    }
                    if (ukind == .boxed9) {
                        try e.a.jmp(done);
                        e.a.bind(boxed_path);
                        try e.a.movRegMem(.r9, .r12, aoff + 8); // cap
                        try e.a.cmpRegReg(.rcx, .r9);
                        try e.a.jcc(.ae, slow);
                        try e.a.movRegMem(.r10, .r12, aoff + 0); // buf
                        try e.a.loadRegMemSib(.rax, .r10, .rcx, 8, false, 0); // bits
                        try e.a.shlRegImm8(.r9, 3);
                        try e.a.addRegReg(.r10, .r9); // tags
                        try e.a.loadRegMemSib(.rdx, .r10, .rcx, 1, false, 0); // tag byte
                        if (skip_spill) {
                            e.invalidateBbReg(dst_r);
                        } else {
                            try e.storeReg(dst_r, .rax, .rdx);
                        }
                    }
                }
                e.a.bind(done);
                try e.deferred_table_gets.append(e.mem, .{
                    .lbl = slow,
                    .done_lbl = done,
                    .tbl_loc = tbl_loc,
                    .tbl_already_in_rdi = false,
                    .tbl_fault_lbl = tbl_fault_lbl,
                    .key_loc = key_loc,
                    .dst_loc = dst_loc,
                    .skip_spill = skip_spill,
                });
                if (e.canCacheRax(dst_r)) {
                    e.next_rax_reg = dst_r;
                    e.next_rax_tag = 0;
                    e.next_rdx_tag = true;
                }
                return;
            }
        }

        try e.emitGetTableSlow(pc, tbl_r, key_is_str_const, key_r, dst_r);
    }

    fn emitGetTableSlow(e: *Emitter, pc: usize, tbl_r: u16, key_is_str_const: ?u32, key_r: u16, dst_r: u16) !void {
        const pbi = if (pc < e.cur_pi.pc_builtin.len) e.cur_pi.pc_builtin[pc] else .none;
        // Check `arg` builtin table (flow-sensitive pc_builtin + runtime sentinel guard!)
        if (pbi == .arg_tbl) {
            if (key_is_str_const != null) {
                try e.storeRegImm(dst_r, 0, ef.tag_nil);
            } else {
                try e.loadReg(key_r, .rdi, .rsi);
                try rt.call(e.a, e.xrt_lbls.rt_arg_get);
                try e.storeReg(dst_r, .rax, .rdx);
            }
            return;
        }
        // Check `math` / `io` builtin tables
        if (pbi == .math_tbl or pbi == .io_tbl) {
            if (key_is_str_const) |sid| {
                if (pbi == .math_tbl and sid >= 1 and sid <= e.prog.strings.len) {
                    const fname = e.prog.strings[sid - 1];
                    if (std.mem.eql(u8, fname, "huge")) {
                        try e.storeRegImm(dst_r, @bitCast(std.math.inf(f64)), ef.tag_f64);
                        return;
                    } else if (std.mem.eql(u8, fname, "pi")) {
                        try e.storeRegImm(dst_r, @bitCast(@as(f64, std.math.pi)), ef.tag_f64);
                        return;
                    } else if (std.mem.eql(u8, fname, "maxinteger")) {
                        try e.storeRegImm(dst_r, std.math.maxInt(i64), ef.tag_i64);
                        return;
                    } else if (std.mem.eql(u8, fname, "mininteger")) {
                        try e.storeRegImm(dst_r, std.math.minInt(i64), ef.tag_i64);
                        return;
                    }
                }
                try e.storeRegImm(dst_r, 0, ef.tag_fn);
                return;
            }
        }

        const done = try e.a.label();
        if (e.isKnownTableAt(pc, tbl_r)) {
            try e.loadRegBits(tbl_r, .rdi);
        } else {
            try e.loadReg(tbl_r, .rdi, .r8);
            const tbl_ok = try e.a.label();
            try e.a.cmpRegImm32(.r8, ef.tag_table);
            try e.a.jcc(.e, tbl_ok);
            try e.emitTypeFault(pc, tbl_r, .r8, "attempt to index");
            e.a.bind(tbl_ok);
        }

        if (key_is_str_const) |str_id| {
            const pc_m = if (pc < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[pc] else 0;
            const sites_m = if (pc_m != 0) pc_m else if (tbl_r < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[tbl_r] else 0;
            switch (e.prog.flatFieldLookup(sites_m, str_id)) {
                .slot => |slot| {
                    const foff: i32 = @as(i32, slot) * 16;
                    try e.a.movRegMem(.rax, .rdi, foff);
                    if (e.prog.flatFieldSingleTag(sites_m, str_id)) |ftag| {
                        if (e.isConsumedImmediatelyFromRax(pc, dst_r, ftag)) {
                            e.invalidateBbReg(dst_r);
                            e.next_rax_reg = dst_r;
                            e.next_rax_tag = ftag;
                        } else {
                            try e.storeRegTagImm(dst_r, .rax, ftag);
                            if (e.canCacheRax(dst_r)) {
                                e.next_rax_reg = dst_r;
                                e.next_rax_tag = ftag;
                            }
                        }
                    } else {
                        try e.a.movRegMem(.rdx, .rdi, foff + 8);
                        try e.storeReg(dst_r, .rax, .rdx);
                        if (e.canCacheRax(dst_r)) {
                            e.next_rax_reg = dst_r;
                            e.next_rax_tag = if (e.isKnownI64(dst_r)) ef.tag_i64 else 0;
                        }
                    }
                    return;
                },
                .missing => {
                    try e.storeRegImm(dst_r, 0, ef.tag_nil);
                    return;
                },
                .dynamic => {
                    try e.a.movRegImm32(.rsi, @intCast(str_id));
                    try e.a.movRegImm32(.rdx, ef.tag_str);
                    try rt.call(e.a, e.xrt_lbls.rt_uarr_get);
                    try e.storeReg(dst_r, .rax, .rdx);
                    return;
                },
            }
        }

        // Inline dense-array fast path for integer keys (slow_get deferred out-of-line!)
        const ukind = e.allSitesUnboxed(pc, tbl_r);
        const tbl_loc = e.captureRegLoc(tbl_r);
        const key_loc = e.captureRegLoc(key_r);
        const dst_loc = e.captureDstRegLoc(dst_r);
        const slow_get = try e.a.label();
        const boxed_get = if (ukind == .boxed9) try e.a.label() else slow_get;
        const key_i64 = e.isKnownI64At(pc, key_r);
        if (key_i64) {
            try e.loadRegBits(key_r, .rsi);
        } else {
            try e.loadReg(key_r, .rsi, .rdx);
            try e.a.cmpRegImm32(.rdx, ef.tag_i64);
            try e.a.jcc(.ne, slow_get);
        }
        try e.a.movzxRegMem16(.r8, .rdi, trt.hdr_flags);
        try e.a.testRegImm32(.r8, xrt.flag_unboxed_mask);
        try e.a.jcc(.e, boxed_get);
        // Unboxed 8B inline read: check unsigned (k - 1) < (ext_size - 1)
        try e.a.movRegReg(.rcx, .rsi);
        try e.a.subRegImm32(.rcx, 1);
        try e.a.movRegMem32(.r9, .rdi, trt.hdr_ext_size);
        try e.a.subRegImm32(.r9, 1);
        try e.a.cmpRegReg(.rcx, .r9);
        try e.a.jcc(.ae, slow_get);
        try e.a.movRegMem(.r9, .rdi, trt.hdr_arr_buf);
        try e.a.loadRegMemSib(.rax, .r9, .rsi, 8, false, 0);
        try e.a.movRegReg(.rdx, .r8);
        try e.a.shrRegImm8(.rdx, 4);
        try e.a.andRegImm32(.rdx, 3);
        try e.storeReg(dst_r, .rax, .rdx);

        if (ukind == .boxed9) {
            try e.a.jmp(done);
            e.a.bind(boxed_get);
            try e.a.movRegMem32(.rcx, .rdi, trt.hdr_arr_cap);
            try e.a.cmpRegReg(.rsi, .rcx);
            try e.a.jcc(.ae, slow_get);
            try e.a.movRegMem(.r9, .rdi, trt.hdr_arr_buf);
            try e.a.loadRegMemSib(.rax, .r9, .rsi, 8, false, 0);
            try e.a.shlRegImm8(.rcx, 3);
            try e.a.addRegReg(.r9, .rcx);
            try e.a.loadRegMemSib(.rdx, .r9, .rsi, 1, false, 0);
            try e.storeReg(dst_r, .rax, .rdx);
        }

        e.a.bind(done);
        try e.deferred_table_gets.append(e.mem, .{
            .lbl = slow_get,
            .done_lbl = done,
            .tbl_loc = tbl_loc,
            .tbl_already_in_rdi = true,
            .tbl_fault_lbl = null,
            .key_loc = key_loc,
            .dst_loc = dst_loc,
            .skip_spill = false,
        });
        if (e.canCacheRax(dst_r)) {
            e.next_rax_reg = dst_r;
            e.next_rax_tag = 0;
            e.next_rdx_tag = true;
        }
    }

    fn emitSetTableOp(e: *Emitter, pc: usize, tbl_r: u16, key_is_str_const: ?u32, key_r: u16, val_r: u16) !void {
        // G4 Fast Path: Hoisted dense array write — BOTH unboxed 8B AND non-owning boxed9 (`mode == 3`),
        // direct, temp-aliased, OR hoisted record-field array `c.a[k] = v`!
        // Cold slow_hset + rt_sync_hoisted_arr live out-of-line in function epilogue (0 calls in hot loop!).
        if (key_is_str_const == null) {
            const opt_aslot: ?u8 = blk_as: {
                if (e.bb_fwd_active and tbl_r < e.bb_field_arr.len) {
                    if (e.bb_field_arr[tbl_r]) |fs| break :blk_as fs;
                }
                if (e.effectiveTblReg(tbl_r)) |etbl| {
                    if (e.cur_active_loop) |al_lp| break :blk_as al_lp.findArr(etbl);
                }
                break :blk_as null;
            };
            if (opt_aslot) |aslot| {
                const aoff = hoisted_arrs_off + @as(i32, aslot) * 32;
                const ukind = e.allSitesUnboxed(pc, tbl_r);
                const all_boxed = (ukind == .boxed9 and e.allSitesBoxed(pc, tbl_r));
                const tbl_loc = e.captureRegLoc(tbl_r);
                const key_loc = e.captureRegLoc(key_r);
                const val_loc = e.captureRegLoc(val_r);
                const tbl_fault_lbl: ?L = if (e.isKnownTableAt(pc, tbl_r)) null else try e.deferTypeFault(pc, tbl_r, .r8, "attempt to index");
                const ver_mode: u8 = if (e.in_fast_version and e.cur_active_loop != null) e.cur_active_loop.?.sp.hoisted_arrs[aslot].ver_mode else 0;
                const pinned_buf: ?x.Reg = if (ver_mode != 0) e.cur_active_loop.?.buf_gp[aslot] else null;
                const vt = e.regTagsAt(pc, val_r);
                const val_non_nil = (vt != 0 and (vt & ef.m_nil) == 0);
                const eff_val_r = e.resolveBbCopy(val_r);
                const val_in_rax = (e.prev_rax_reg != null and e.prev_rax_reg.? == eff_val_r);
                const ver_bounds_proved = (ver_mode != 0 and e.isKnownI64At(pc, key_r) and e.cur_active_loop.?.sp.hasVerCheck(aslot, e.resolveIdxRange(key_r)));
                if (ver_bounds_proved and ((ver_mode == 1 and vt == ef.m_i64) or (ver_mode == 2 and vt == ef.m_f64))) {
                    // Preheader-versioned unboxed write: 0 mode checks, 0 bounds checks, 0 slow path!
                    try e.loadRegBits(key_r, .rdx);
                    const vsrc: x.Reg = if (val_in_rax) .rax else blk_vr: {
                        try e.loadRegBits(val_r, .r8);
                        break :blk_vr .r8;
                    };
                    if (pinned_buf) |bgp| {
                        try e.a.storeMemSibReg(bgp, .rdx, 8, 0, vsrc);
                    } else {
                        try e.a.movRegMem(.r10, .r12, aoff + 0);
                        try e.a.storeMemSibReg(.r10, .rdx, 8, 0, vsrc);
                    }
                    return;
                }
                const fault_nil = try e.emitSimpleFault(pc, "table index is nil");
                const fault_nan = try e.emitSimpleFault(pc, "table index is NaN");
                const slow_hset = try e.a.label();
                const hdone = try e.a.label();
                var append_lbl_opt: ?L = null;
                const eff_ukind: ef.ArrayKind = if (ver_mode == 1) .unboxed_i64 else if (ver_mode == 2) .unboxed_f64 else ukind;
                const eff_all_boxed = (ver_mode == 3) or all_boxed;
                var val_preloaded = false;
                if (val_in_rax) {
                    if ((eff_ukind == .unboxed_i64 and vt == ef.m_i64) or (eff_ukind == .unboxed_f64 and vt == ef.m_f64)) {
                        try e.loadRegBits(val_r, .r8);
                        val_preloaded = true;
                    } else if (eff_all_boxed) {
                        if (singleStaticTag(e.cur_pi, val_r)) |vst| {
                            if (vst != ef.tag_nil) {
                                try e.loadRegBits(val_r, .r8);
                                try e.a.movRegImm32(.r10, vst);
                                val_preloaded = true;
                            }
                        } else {
                            try e.loadReg(val_r, .r8, .r10);
                            val_preloaded = true;
                        }
                    } else {
                        try e.loadReg(val_r, .r8, .r10);
                        val_preloaded = true;
                    }
                }
                if (ver_mode == 0) {
                    try e.a.movRegMem(.rax, .r12, aoff + 24); // mode: 0=invalid, 1=i64, 2=f64, 3=boxed9(!owns_children)
                    if (eff_ukind == .unboxed_i64) {
                        try e.a.cmpRegImm32(.rax, ef.tag_i64);
                        try e.a.jcc(.ne, slow_hset);
                    } else if (eff_ukind == .unboxed_f64) {
                        try e.a.cmpRegImm32(.rax, ef.tag_f64);
                        try e.a.jcc(.ne, slow_hset);
                    } else if (eff_all_boxed) {
                        try e.a.cmpRegImm32(.rax, 3);
                        try e.a.jcc(.ne, slow_hset);
                    } else {
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, slow_hset);
                    }
                } else if (ver_mode == 1 or ver_mode == 2) {
                    try e.a.movRegImm32(.rax, ver_mode);
                }
                if (e.isKnownI64At(pc, key_r)) {
                    try e.loadRegBits(key_r, .rdx);
                } else {
                    try e.loadReg(key_r, .rdx, .rcx);
                    try e.a.cmpRegImm32(.rcx, ef.tag_i64);
                    try e.a.jcc(.ne, slow_hset);
                }
                if (eff_all_boxed) {
                    // Straight-line boxed9 overwrite (0 unboxed branches, 0 hdr loads, 0 calls!)
                    if (!val_preloaded) {
                        if (singleStaticTag(e.cur_pi, val_r)) |vst| {
                            if (vst == ef.tag_nil) {
                                try e.a.jmp(slow_hset);
                            } else {
                                try e.loadRegBits(val_r, .r8);
                                try e.a.movRegImm32(.r10, vst);
                            }
                        } else {
                            try e.loadReg(val_r, .r8, .r10);
                        }
                    }
                    if (!val_non_nil and singleStaticTag(e.cur_pi, val_r) == null) {
                        try alloc.testRegReg(e.a, .r10, .r10);
                        try e.a.jcc(.e, slow_hset);
                    }
                    try e.a.movRegMem(.r9, .r12, aoff + 8); // cap
                    if (!ver_bounds_proved) {
                        try e.a.cmpRegReg(.rdx, .r9);
                        try e.a.jcc(.ae, slow_hset);
                    }
                    try e.a.movRegMem(.r11, .r12, aoff + 0); // buf
                    try e.a.shlRegImm8(.r9, 3);
                    try e.a.addRegReg(.r9, .r11); // tags
                    try e.a.loadRegMemSib(.rax, .r9, .rdx, 1, false, 0);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, slow_hset);
                    try e.a.storeMemSibReg(.r11, .rdx, 8, 0, .r8);
                    try e.a.storeMemSibReg(.r9, .rdx, 1, 0, .r10);
                } else {
                    const boxed_hset = if (eff_ukind == .boxed9) try e.a.label() else undefined;
                    if ((eff_ukind == .unboxed_i64 and vt == ef.m_i64) or (eff_ukind == .unboxed_f64 and vt == ef.m_f64)) {
                        if (!val_preloaded) try e.loadRegBits(val_r, .r8);
                    } else {
                        if (!val_preloaded) try e.loadReg(val_r, .r8, .r10);
                        if (eff_ukind == .boxed9) {
                            try e.a.cmpRegImm32(.rax, 3);
                            try e.a.jcc(.e, boxed_hset);
                        }
                        try e.a.cmpRegReg(.r10, .rax);
                        try e.a.jcc(.ne, slow_hset);
                    }
                    const albl = try e.a.label();
                    append_lbl_opt = albl;
                    try e.a.movRegReg(.r11, .rdx);
                    try e.a.subRegImm32(.r11, 1); // k - 1
                    try e.a.movRegMem(.r9, .r12, aoff + 8); // len
                    try e.a.cmpRegReg(.r11, .r9);
                    try e.a.jcc(.ae, albl);
                    if (pinned_buf) |bgp| {
                        try e.a.storeMemSibReg(bgp, .rdx, 8, 0, .r8);
                    } else {
                        try e.a.movRegMem(.r10, .r12, aoff + 0); // buf
                        try e.a.storeMemSibReg(.r10, .rdx, 8, 0, .r8);
                    }

                    if (eff_ukind == .boxed9) {
                        try e.a.jmp(hdone);
                        e.a.bind(boxed_hset);
                        if (!val_non_nil) {
                            try alloc.testRegReg(e.a, .r10, .r10);
                            try e.a.jcc(.e, slow_hset);
                        }
                        try e.a.movRegMem(.r9, .r12, aoff + 8); // cap
                        try e.a.cmpRegReg(.rdx, .r9);
                        try e.a.jcc(.ae, slow_hset);
                        try e.a.movRegMem(.r11, .r12, aoff + 0); // buf
                        try e.a.shlRegImm8(.r9, 3);
                        try e.a.addRegReg(.r9, .r11); // tags
                        try e.a.loadRegMemSib(.rax, .r9, .rdx, 1, false, 0);
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, slow_hset);
                        try e.a.storeMemSibReg(.r11, .rdx, 8, 0, .r8);
                        try e.a.storeMemSibReg(.r9, .rdx, 1, 0, .r10);
                    }
                }
                e.a.bind(hdone);
                try e.deferred_table_sets.append(e.mem, .{
                    .lbl = slow_hset,
                    .done_lbl = hdone,
                    .tbl_loc = tbl_loc,
                    .tbl_already_in_rdi = false,
                    .tbl_fault_lbl = tbl_fault_lbl,
                    .key_loc = key_loc,
                    .val_loc = val_loc,
                    .fault_nil = fault_nil,
                    .fault_nan = fault_nan,
                    .hoisted_slot_mask = e.activeHoistedSlotMask(),
                    .append_lbl = append_lbl_opt,
                    .append_aoff = aoff,
                });
                return;
            }
        }

        const done = try e.a.label();
        if (e.isKnownTableAt(pc, tbl_r)) {
            try e.loadRegBits(tbl_r, .rdi);
        } else {
            try e.loadReg(tbl_r, .rdi, .r8);
            const tbl_ok = try e.a.label();
            try e.a.cmpRegImm32(.r8, ef.tag_table);
            try e.a.jcc(.e, tbl_ok);
            try e.emitTypeFault(pc, tbl_r, .r8, "attempt to index");
            e.a.bind(tbl_ok);
        }

        if (key_is_str_const) |str_id| {
            const pc_m = if (pc < e.cur_pi.pc_tbl_sites.len) e.cur_pi.pc_tbl_sites[pc] else 0;
            const sites_m = if (pc_m != 0) pc_m else if (tbl_r < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[tbl_r] else 0;
            switch (e.prog.flatFieldLookup(sites_m, str_id)) {
                .slot => |slot| {
                    const foff: i32 = @as(i32, slot) * 16;
                    if (e.prog.flatFieldSingleTag(sites_m, str_id) != null) {
                        try e.loadRegBits(val_r, .r8);
                        try e.a.movMemReg(.rdi, foff, .r8);
                    } else {
                        try e.loadReg(val_r, .r8, .r9);
                        try e.a.movMemReg(.rdi, foff, .r8);
                        try e.a.movMemReg(.rdi, foff + 8, .r9);
                    }
                    e.next_rax_reg = e.prev_rax_reg;
                    e.next_rax_tag = e.prev_rax_tag;
                    return;
                },
                .missing, .dynamic => {
                    // rt_uarr_set(rdi=arena, rsi=hdr, rdx=str_id, rcx=tag_str, r8=val_bits, r9=val_tag) -> rax=status
                    try e.a.movRegReg(.rsi, .rdi);
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rdx, @intCast(str_id));
                    try e.a.movRegImm32(.rcx, ef.tag_str);
                    try e.loadReg(val_r, .r8, .r9);
                    try rt.call(e.a, e.xrt_lbls.rt_uarr_set);
                    try e.emitTableSetStatusCheck(pc);
                    return;
                },
            }
        }

        // Inline dense-array fast path: omit boxed_set when statically unboxed, defer slow_set out-of-line!
        const ukind = e.allSitesUnboxed(pc, tbl_r);
        const tbl_loc = e.captureRegLoc(tbl_r);
        const key_loc = e.captureRegLoc(key_r);
        const val_loc = e.captureRegLoc(val_r);
        const fault_nil = try e.emitSimpleFault(pc, "table index is nil");
        const fault_nan = try e.emitSimpleFault(pc, "table index is NaN");
        const slow_set = try e.a.label();
        const boxed_set = if (ukind == .boxed9) try e.a.label() else slow_set;
        if (e.isKnownI64At(pc, key_r)) {
            try e.loadRegBits(key_r, .rdx);
        } else {
            try e.loadReg(key_r, .rdx, .rcx);
            try e.a.cmpRegImm32(.rcx, ef.tag_i64);
            try e.a.jcc(.ne, slow_set);
        }
        try e.loadReg(val_r, .r8, .r10);
        try e.a.movzxRegMem16(.rax, .rdi, trt.hdr_flags);
        try e.a.testRegImm32(.rax, xrt.flag_unboxed_mask);
        try e.a.jcc(.e, boxed_set);
        // Unboxed 8B inline write: check val tag matches expected tag
        try e.a.shrRegImm8(.rax, 4);
        try e.a.andRegImm32(.rax, 3);
        try e.a.cmpRegReg(.r10, .rax);
        try e.a.jcc(.ne, slow_set);
        try e.a.movRegMem32(.r9, .rdi, trt.hdr_ext_size); // ext_size >= 1
        try e.a.movRegReg(.r11, .rdx);
        try e.a.subRegImm32(.r11, 1); // k - 1
        try e.a.movRegReg(.rax, .r9);
        try e.a.subRegImm32(.rax, 1); // len = ext_size - 1
        const check_append = try e.a.label();
        try e.a.cmpRegReg(.r11, .rax);
        try e.a.jcc(.ae, check_append);
        // Overwrite existing unboxed element in 1 store!
        try e.a.movRegMem(.r11, .rdi, trt.hdr_arr_buf);
        try e.a.storeMemSibReg(.r11, .rdx, 8, 0, .r8);
        try e.a.jmp(done);

        // Sequential append: k == ext_size and k < arr_cap (0 calls for sequential fill!)
        e.a.bind(check_append);
        try e.a.cmpRegReg(.rdx, .r9);
        try e.a.jcc(.ne, slow_set);
        try e.a.movRegMem32(.rax, .rdi, trt.hdr_arr_cap);
        try e.a.cmpRegReg(.rdx, .rax);
        try e.a.jcc(.ae, slow_set);
        try e.a.movRegMem(.r11, .rdi, trt.hdr_arr_buf);
        try e.a.storeMemSibReg(.r11, .rdx, 8, 0, .r8);
        try e.a.movMemReg32(.rdi, trt.hdr_arr_live, .rdx);
        try e.a.addRegImm32(.rdx, 1);
        try e.a.movMemReg32(.rdi, trt.hdr_ext_size, .rdx);
        try e.a.jmp(done);

        if (ukind == .boxed9) {
            // Boxed9 inline overwrite when k < arr_cap, val != nil, !owns_children, existing tag != nil
            e.a.bind(boxed_set);
            try e.a.movRegMem32(.r9, .rdi, trt.hdr_arr_cap);
            try e.a.cmpRegReg(.rdx, .r9);
            try e.a.jcc(.ae, slow_set);
            try alloc.testRegReg(e.a, .r10, .r10); // val == nil?
            try e.a.jcc(.e, slow_set);
            try e.a.testRegImm32(.rax, trt.flag_owns_children);
            try e.a.jcc(.ne, slow_set);
            try e.a.movRegMem(.r11, .rdi, trt.hdr_arr_buf);
            try e.a.shlRegImm8(.r9, 3);
            try e.a.addRegReg(.r9, .r11); // r9 = tags
            try e.a.loadRegMemSib(.rax, .r9, .rdx, 1, false, 0);
            try alloc.testRegReg(e.a, .rax, .rax);
            try e.a.jcc(.e, slow_set);
            try e.a.storeMemSibReg(.r11, .rdx, 8, 0, .r8);
            try e.a.storeMemSibReg(.r9, .rdx, 1, 0, .r10);
            try e.a.jmp(done);
        }

        e.a.bind(done);
        try e.deferred_table_sets.append(e.mem, .{
            .lbl = slow_set,
            .done_lbl = done,
            .tbl_loc = tbl_loc,
            .tbl_already_in_rdi = true,
            .tbl_fault_lbl = null,
            .key_loc = key_loc,
            .val_loc = val_loc,
            .fault_nil = fault_nil,
            .fault_nan = fault_nan,
            .hoisted_slot_mask = e.activeHoistedSlotMask(),
        });
    }

    // -----------------------------------------------------------------------
    // Exact Binary Arithmetic (strict non-FMA IEEE-754 f64 + wrapping i64 + G2b)
    // -----------------------------------------------------------------------
    const ArithOp = enum { add, sub, mul, div, idiv, mod, pow };

    fn isKnownI64(e: *const Emitter, r: u16) bool {
        return r < e.cur_pi.reg_tags.len and e.cur_pi.reg_tags[r] == ef.m_i64;
    }

    fn isKnownTable(e: *const Emitter, r: u16) bool {
        return r < e.cur_pi.reg_tags.len and e.cur_pi.reg_tags[r] == ef.m_table;
    }

    fn regTagsAt(e: *const Emitter, pc: usize, r: u16) u8 {
        if (r >= e.cur_pi.reg_tags.len) return 0;
        if (r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[r]) return e.cur_pi.reg_tags[r];
        if (e.bb_fwd_active) {
            const rr = e.resolveBbCopy(r);
            if (rr < e.bb_known_tag.len) {
                if (e.bb_known_tag[rr]) |bt| {
                    if (bt <= 6) return @as(u8, 1) << @intCast(bt);
                }
            }
        }
        if (pc < e.cur_pi.proto.code.len) {
            const ins = e.cur_pi.proto.code[pc];
            if (r == ins.b and e.cur_pi.pc_b_tags[pc] != 0) return e.cur_pi.pc_b_tags[pc];
            if (r == ins.c and e.cur_pi.pc_c_tags[pc] != 0) return e.cur_pi.pc_c_tags[pc];
            if (r == ins.a and e.cur_pi.pc_a_tags[pc] != 0) return e.cur_pi.pc_a_tags[pc];
        }
        return e.cur_pi.reg_tags[r];
    }

    fn isKnownI64At(e: *const Emitter, pc: usize, r: u16) bool {
        return e.regTagsAt(pc, r) == ef.m_i64;
    }

    fn isKnownTableAt(e: *const Emitter, pc: usize, r: u16) bool {
        return e.regTagsAt(pc, r) == ef.m_table;
    }

    fn emitBinaryArith(
        e: *Emitter,
        pc: usize,
        op: ArithOp,
        dst_r: u16,
        lhs_r: ?u16,
        lhs_k: ?Value,
        rhs_r: ?u16,
        rhs_k: ?Value,
    ) !void {
        // Fold straight-line `bb_const_i64` operands (e.g. immutable constant record fields) into compile-time constants!
        var lhs_r_eff = lhs_r;
        var lhs_k_eff = lhs_k;
        var rhs_r_eff = rhs_r;
        var rhs_k_eff = rhs_k;
        if (e.bb_fwd_active) {
            if (lhs_r_eff) |lr| {
                const rr = e.resolveBbCopy(lr);
                if (rr < e.bb_const_i64.len) {
                    if (e.bb_const_i64[rr]) |cv| {
                        lhs_r_eff = null;
                        lhs_k_eff = Value.int(cv);
                    }
                }
            }
            if (rhs_r_eff) |rr_in| {
                const rr = e.resolveBbCopy(rr_in);
                if (rr < e.bb_const_i64.len) {
                    if (e.bb_const_i64[rr]) |cv| {
                        rhs_r_eff = null;
                        rhs_k_eff = Value.int(cv);
                    }
                }
            }
        }
        // Sound unboxed / no-float i64 fast paths when flow-sensitive whole-program tag inference rules out f64!
        const lhs_t = if (lhs_r_eff) |lr| e.regTagsAt(pc, lr) else 0;
        const rhs_t = if (rhs_r_eff) |rr| e.regTagsAt(pc, rr) else 0;
        const lhs_i64 = if (lhs_r_eff != null) (lhs_t == ef.m_i64) else (lhs_k_eff != null and lhs_k_eff.?.isInt());
        const rhs_i64 = if (rhs_r_eff != null) (rhs_t == ef.m_i64) else (rhs_k_eff != null and rhs_k_eff.?.isInt());
        const lhs_no_fp = lhs_i64 or (lhs_r_eff != null and lhs_t != 0 and (lhs_t & ef.m_f64) == 0);
        const rhs_no_fp = rhs_i64 or (rhs_r_eff != null and rhs_t != 0 and (rhs_t & ef.m_f64) == 0);
        if (op != .div and op != .pow and lhs_no_fp and rhs_no_fp) {
            const fl_no_fp = if (!lhs_i64) try e.deferTypeFault(pc, null, .r8, "attempt to perform arithmetic on") else undefined;
            const fr_no_fp = if (!rhs_i64) try e.deferTypeFault(pc, null, .r9, "attempt to perform arithmetic on") else undefined;
            const eff_lhs_r: ?u16 = if (lhs_r_eff) |lr| e.resolveBbCopy(lr) else null;
            const eff_rhs_r: ?u16 = if (rhs_r_eff) |rr| e.resolveBbCopy(rr) else null;
            const load_rhs_first = (eff_rhs_r != null and e.prev_rax_reg == eff_rhs_r.? and (eff_lhs_r == null or eff_lhs_r.? != eff_rhs_r.?));
            const rhs_is_const_div = (op == .idiv or op == .mod) and rhs_r_eff == null and rhs_k_eff != null and rhs_k_eff.?.isInt() and rhs_k_eff.?.asInt() != 0;
            const rhs_imm32: ?i32 = if (rhs_r_eff == null and rhs_k_eff != null and rhs_k_eff.?.isInt() and (op == .add or op == .sub)) blk_ri: {
                const kv = rhs_k_eff.?.asInt();
                if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) break :blk_ri @intCast(kv);
                break :blk_ri null;
            } else null;
            if (load_rhs_first) {
                if (rhs_i64) {
                    try e.loadRegBits(rhs_r_eff.?, .rcx);
                } else {
                    try e.loadReg(rhs_r_eff.?, .rcx, .r9);
                    try e.a.cmpRegImm32(.r9, ef.tag_i64);
                    try e.a.jcc(.ne, fr_no_fp);
                }
            }
            if (lhs_r_eff) |lr| {
                if (lhs_i64) {
                    try e.loadRegBits(lr, .rax);
                } else {
                    try e.loadReg(lr, .rax, .r8);
                    try e.a.cmpRegImm32(.r8, ef.tag_i64);
                    try e.a.jcc(.ne, fl_no_fp);
                }
            } else {
                e.prev_rax_reg = null;
                e.prev_rax_tag = 0;
                const lv = lhs_k_eff.?.asInt();
                if (lv == 0) {
                    try e.a.xorRegReg(.rax, .rax);
                } else if (lv >= 0 and lv <= std.math.maxInt(u32)) {
                    try e.a.movRegImm32(.rax, @intCast(lv));
                } else if (lv >= std.math.minInt(i32) and lv <= std.math.maxInt(i32)) {
                    try e.a.movRegImm32Sx(.rax, @intCast(lv));
                } else {
                    try e.a.movRegImm64(.rax, @bitCast(lv));
                }
            }
            if (!load_rhs_first and rhs_imm32 == null and !rhs_is_const_div) {
                if (rhs_r_eff) |rr| {
                    if (rhs_i64) {
                        try e.loadRegBits(rr, .rcx);
                    } else {
                        try e.loadReg(rr, .rcx, .r9);
                        try e.a.cmpRegImm32(.r9, ef.tag_i64);
                        try e.a.jcc(.ne, fr_no_fp);
                    }
                } else {
                    const rv = rhs_k_eff.?.asInt();
                    if (rv == 0) {
                        try e.a.xorRegReg(.rcx, .rcx);
                    } else if (rv >= 0 and rv <= std.math.maxInt(u32)) {
                        try e.a.movRegImm32(.rcx, @intCast(rv));
                    } else if (rv >= std.math.minInt(i32) and rv <= std.math.maxInt(i32)) {
                        try e.a.movRegImm32Sx(.rcx, @intCast(rv));
                    } else {
                        try e.a.movRegImm64(.rcx, @bitCast(rv));
                    }
                }
            }
            switch (op) {
                .add => if (rhs_imm32) |iv| try e.a.addRegImm32(.rax, iv) else try e.a.addRegReg(.rax, .rcx),
                .sub => if (rhs_imm32) |iv| try e.a.subRegImm32(.rax, iv) else try e.a.subRegReg(.rax, .rcx),
                .mul => try e.a.imulRegReg(.rax, .rcx),
                .idiv, .mod => {
                    if (rhs_is_const_div) {
                        try xrt.emitIntDivModConst(e.a, op == .mod, rhs_k_eff.?.asInt());
                    } else {
                        try e.emitIntDivModG2b(op == .mod, pc);
                    }
                },
                else => unreachable,
            }
            if (e.isConsumedImmediatelyFromRax(pc, dst_r, ef.tag_i64)) {
                e.invalidateBbReg(dst_r);
                if (dst_r < e.bb_known_tag.len) {
                    e.bb_known_tag[dst_r] = ef.tag_i64;
                    e.bb_fwd_active = true;
                }
                e.next_rax_reg = dst_r;
                e.next_rax_tag = ef.tag_i64;
            } else {
                try e.storeRegTagImmCertain(dst_r, .rax, ef.tag_i64);
                if (e.canCacheRax(dst_r)) {
                    e.next_rax_reg = dst_r;
                    e.next_rax_tag = ef.tag_i64;
                }
            }
            return;
        }

        // Sound unboxed f64 / mixed numeric fast path (strict IEEE-754, ZERO FMA, ZERO tag branches!)
        const lhs_f64 = if (lhs_r_eff != null) (lhs_t == ef.m_f64) else (lhs_k_eff != null and lhs_k_eff.?.isFloat());
        const rhs_f64 = if (rhs_r_eff != null) (rhs_t == ef.m_f64) else (rhs_k_eff != null and rhs_k_eff.?.isFloat());
        const lhs_num = lhs_i64 or lhs_f64;
        const rhs_num = rhs_i64 or rhs_f64;
        if (lhs_num and rhs_num and (lhs_f64 or rhs_f64 or op == .div or op == .pow)) {
            if (lhs_r_eff) |lr| {
                if (lhs_f64) {
                    try e.loadRegXmm(lr, x.xmm0);
                } else {
                    try e.loadRegBits(lr, .rax);
                    try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
                }
            } else {
                e.prev_rax_reg = null;
                e.prev_rax_tag = 0;
                const k = lhs_k_eff.?;
                const fv: f64 = if (k.isFloat()) k.asFloat() else @floatFromInt(k.asInt());
                try e.a.movRegImm64(.rax, @bitCast(fv));
                try e.a.movqXmmReg(x.xmm0, .rax);
            }
            if (rhs_r_eff) |rr| {
                if (rhs_f64) {
                    try e.loadRegXmm(rr, x.xmm1);
                } else {
                    try e.loadRegBits(rr, .rcx);
                    try e.a.cvtsi2sdRegReg(x.xmm1, .rcx);
                }
            } else {
                const k = rhs_k_eff.?;
                const fv: f64 = if (k.isFloat()) k.asFloat() else @floatFromInt(k.asInt());
                try e.a.movRegImm64(.rcx, @bitCast(fv));
                try e.a.movqXmmReg(x.xmm1, .rcx);
            }
            switch (op) {
                .add => try e.a.addsdRegReg(x.xmm0, x.xmm1),
                .sub => try e.a.subsdRegReg(x.xmm0, x.xmm1),
                .mul => try e.a.mulsdRegReg(x.xmm0, x.xmm1),
                .div => try e.a.divsdRegReg(x.xmm0, x.xmm1),
                .idiv => {
                    try e.a.divsdRegReg(x.xmm0, x.xmm1);
                    try xrt.roundDownXmm0(e.a);
                },
                .mod => {
                    try rt.call(e.a, e.t.float_mod);
                    try e.storeReg(dst_r, .rax, .rdx);
                    return;
                },
                .pow => {
                    try rt.call(e.a, e.xrt_lbls.rt_pow_f64);
                    try e.storeReg(dst_r, .rax, .rdx);
                    return;
                },
            }
            try e.storeRegXmm(dst_r, x.xmm0);
            return;
        }

        const done = try e.a.label();
        const float_path = try e.a.label();
        const lhs_num_only = lhs_i64 or lhs_f64 or (lhs_r_eff != null and lhs_t != 0 and (lhs_t & ~(ef.m_i64 | ef.m_f64)) == 0);
        const rhs_num_only = rhs_i64 or rhs_f64 or (rhs_r_eff != null and rhs_t != 0 and (rhs_t & ~(ef.m_i64 | ef.m_f64)) == 0);
        const fault_lhs: ?L = if (lhs_num_only) null else try e.deferTypeFault(pc, null, .r8, "attempt to perform arithmetic on");
        const fault_rhs: ?L = if (rhs_num_only) null else try e.deferTypeFault(pc, null, .r9, "attempt to perform arithmetic on");
        const dst_is_pinned = (e.inline_depth == 0) and
            ((e.cur_active_loop != null and (e.cur_active_loop.?.findPin(dst_r) != null or e.cur_active_loop.?.findFpPin(dst_r) != null)) or
                e.findFuncPin(dst_r) != null);
        const defer_float = (op != .div and op != .pow and !dst_is_pinned);

        // Load LHS into (rax, r8), RHS into (rcx, r9); load RHS first if it is live in prev_rax_reg!
        const poly_eff_lhs: ?u16 = if (lhs_r_eff) |lr| e.resolveBbCopy(lr) else null;
        const poly_eff_rhs: ?u16 = if (rhs_r_eff) |rr| e.resolveBbCopy(rr) else null;
        const poly_rhs_first = (poly_eff_rhs != null and e.prev_rax_reg == poly_eff_rhs.? and (poly_eff_lhs == null or poly_eff_lhs.? != poly_eff_rhs.?));
        if (poly_rhs_first) {
            if (defer_float and rhs_i64) {
                try e.loadRegBits(rhs_r_eff.?, .rcx);
            } else {
                try e.loadReg(rhs_r_eff.?, .rcx, .r9);
            }
        }
        if (lhs_r_eff) |lr| {
            if (defer_float and lhs_i64) {
                try e.loadRegBits(lr, .rax);
            } else {
                try e.loadReg(lr, .rax, .r8);
            }
        } else {
            e.prev_rax_reg = null;
            e.prev_rax_tag = 0;
            const k = lhs_k_eff.?;
            if (k.isInt()) {
                const lv = k.asInt();
                if (lv == 0) {
                    try e.a.xorRegReg(.rax, .rax);
                } else if (lv >= 0 and lv <= std.math.maxInt(u32)) {
                    try e.a.movRegImm32(.rax, @intCast(lv));
                } else if (lv >= std.math.minInt(i32) and lv <= std.math.maxInt(i32)) {
                    try e.a.movRegImm32Sx(.rax, @intCast(lv));
                } else {
                    try e.a.movRegImm64(.rax, @bitCast(lv));
                }
                if (!defer_float) try e.a.movRegImm32(.r8, ef.tag_i64);
            } else {
                try e.a.movRegImm64(.rax, @bitCast(k.asFloat()));
                try e.a.movRegImm32(.r8, ef.tag_f64);
            }
        }
        if (!poly_rhs_first) {
            if (rhs_r_eff) |rr| {
                if (defer_float and rhs_i64) {
                    try e.loadRegBits(rr, .rcx);
                } else {
                    try e.loadReg(rr, .rcx, .r9);
                }
            } else {
                const k = rhs_k_eff.?;
                if (k.isInt()) {
                    const rv = k.asInt();
                    if (rv == 0) {
                        try e.a.xorRegReg(.rcx, .rcx);
                    } else if (rv >= 0 and rv <= std.math.maxInt(u32)) {
                        try e.a.movRegImm32(.rcx, @intCast(rv));
                    } else if (rv >= std.math.minInt(i32) and rv <= std.math.maxInt(i32)) {
                        try e.a.movRegImm32Sx(.rcx, @intCast(rv));
                    } else {
                        try e.a.movRegImm64(.rcx, @bitCast(rv));
                    }
                    if (!defer_float) try e.a.movRegImm32(.r9, ef.tag_i64);
                } else {
                    try e.a.movRegImm64(.rcx, @bitCast(k.asFloat()));
                    try e.a.movRegImm32(.r9, ef.tag_f64);
                }
            }
        }

        // Fast path: both TAG_I64 (except `/` and `^` which always return f64)
        if (op != .div and op != .pow) {
            if (!defer_float or !lhs_i64) {
                try e.a.cmpRegImm32(.r8, ef.tag_i64);
                try e.a.jcc(.ne, float_path);
            }
            if (!defer_float or !rhs_i64) {
                try e.a.cmpRegImm32(.r9, ef.tag_i64);
                try e.a.jcc(.ne, float_path);
            }
            switch (op) {
                .add => try e.a.addRegReg(.rax, .rcx),
                .sub => try e.a.subRegReg(.rax, .rcx),
                .mul => try e.a.imulRegReg(.rax, .rcx),
                .idiv, .mod => {
                    if (rhs_k_eff != null and rhs_k_eff.?.isInt() and rhs_k_eff.?.asInt() != 0) {
                        try xrt.emitIntDivModConst(e.a, op == .mod, rhs_k_eff.?.asInt());
                    } else {
                        try e.emitIntDivModG2b(op == .mod, pc);
                    }
                },
                else => unreachable,
            }
            if (defer_float) {
                const can_skip_poly = e.isConsumedImmediatelyFromRaxPoly(pc, dst_r);
                const cache_res = can_skip_poly or e.canCacheRax(dst_r);
                if (can_skip_poly) {
                    e.invalidateBbReg(dst_r);
                } else {
                    try e.storeRegTagImm(dst_r, .rax, ef.tag_i64);
                }
                if (cache_res) {
                    try e.a.movRegImm32(.rdx, ef.tag_i64);
                }
                try e.deferred_float_ariths.append(e.mem, .{
                    .lbl = float_path,
                    .done_lbl = done,
                    .op = op,
                    .dst_off = e.regOff(dst_r),
                    .dst_captured = (dst_r < e.cur_pi.is_captured.len and e.cur_pi.is_captured[dst_r]),
                    .skip_spill = can_skip_poly,
                    .lhs_known_i64 = lhs_i64,
                    .rhs_known_i64 = rhs_i64,
                    .fault_lhs = fault_lhs,
                    .fault_rhs = fault_rhs,
                });
                e.a.bind(done);
                if (cache_res) {
                    e.next_rax_reg = dst_r;
                    e.next_rax_tag = 0;
                    e.next_rdx_tag = true;
                }
                return;
            }
            try e.storeRegTagImm(dst_r, .rax, ef.tag_i64);
            try e.a.jmp(done);
        }

        // Float / mixed numeric path (strict IEEE-754, ZERO FMA)
        e.a.bind(float_path);
        const lhs_is_f = try e.a.label();
        const lhs_ok = try e.a.label();
        try e.a.cmpRegImm32(.r8, ef.tag_f64);
        try e.a.jcc(.e, lhs_is_f);
        if (fault_lhs) |fl| {
            try e.a.cmpRegImm32(.r8, ef.tag_i64);
            try e.a.jcc(.ne, fl);
        }
        try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
        try e.a.jmp(lhs_ok);
        e.a.bind(lhs_is_f);
        try e.a.movqXmmReg(x.xmm0, .rax);
        e.a.bind(lhs_ok);

        const rhs_is_f = try e.a.label();
        const rhs_ok = try e.a.label();
        try e.a.cmpRegImm32(.r9, ef.tag_f64);
        try e.a.jcc(.e, rhs_is_f);
        if (fault_rhs) |fr| {
            try e.a.cmpRegImm32(.r9, ef.tag_i64);
            try e.a.jcc(.ne, fr);
        }
        try e.a.cvtsi2sdRegReg(x.xmm1, .rcx);
        try e.a.jmp(rhs_ok);
        e.a.bind(rhs_is_f);
        try e.a.movqXmmReg(x.xmm1, .rcx);
        e.a.bind(rhs_ok);

        switch (op) {
            .add => try e.a.addsdRegReg(x.xmm0, x.xmm1),
            .sub => try e.a.subsdRegReg(x.xmm0, x.xmm1),
            .mul => try e.a.mulsdRegReg(x.xmm0, x.xmm1),
            .div => try e.a.divsdRegReg(x.xmm0, x.xmm1),
            .idiv => {
                try e.a.divsdRegReg(x.xmm0, x.xmm1);
                try xrt.roundDownXmm0(e.a);
            },
            .mod => {
                try rt.call(e.a, e.t.float_mod);
                try e.storeReg(dst_r, .rax, .rdx);
                try e.a.jmp(done);
            },
            .pow => {
                try rt.call(e.a, e.xrt_lbls.rt_pow_f64);
                try e.storeReg(dst_r, .rax, .rdx);
                try e.a.jmp(done);
            },
        }
        try e.a.movqRegXmm(.rax, x.xmm0);
        try e.storeRegTagImmCertain(dst_r, .rax, ef.tag_f64);
        e.a.bind(done);
    }

    const BitOp = enum { band, bor, bxor, shl, shr, sar };

    fn emitBitwiseF64ToInt(e: *Emitter, val_reg: x.Reg, tag_reg: x.Reg, ok_lbl: L, no_int_lbl: L, type_fault_lbl: L) !void {
        _ = val_reg;
        _ = ok_lbl;
        // Mahina is strict integer-only for bitwise ops: any float operand (even integral
        // `2.0` or `-0.0`) faults with "number has no integer representation".
        try e.a.cmpRegImm32(tag_reg, ef.tag_f64);
        try e.a.jcc(.e, no_int_lbl);
        try e.a.jmp(type_fault_lbl);
    }

    fn emitBitwise(e: *Emitter, pc: usize, bop: BitOp, dst_r: u16, lhs_r: u16, rhs_r: ?u16, rhs_k: ?Value) !void {
        const both_i64 = e.isKnownI64At(pc, lhs_r) and (if (rhs_r) |rr| e.isKnownI64At(pc, rr) else (rhs_k != null and rhs_k.?.isInt()));
        const check_lhs = try e.a.label();
        const lhs_ok = try e.a.label();
        const check_rhs = try e.a.label();
        const rhs_ok = try e.a.label();
        if (both_i64) {
            try e.loadRegBits(lhs_r, .rax);
            if (rhs_r) |rr| {
                try e.loadRegBits(rr, .rcx);
            } else {
                try e.a.movRegImm64(.rcx, @bitCast(rhs_k.?.asInt()));
            }
        } else {
            try e.loadReg(lhs_r, .rax, .r8);
            try e.a.cmpRegImm32(.r8, ef.tag_i64);
            try e.a.jcc(.ne, check_lhs);
            e.a.bind(lhs_ok);
            if (rhs_r) |rr| {
                try e.loadReg(rr, .rcx, .r9);
                try e.a.cmpRegImm32(.r9, ef.tag_i64);
                try e.a.jcc(.ne, check_rhs);
                e.a.bind(rhs_ok);
            } else {
                const k = rhs_k.?;
                if (!k.isInt()) return error.Unsupported;
                try e.a.movRegImm64(.rcx, @bitCast(k.asInt()));
            }
        }

        switch (bop) {
            .band => try e.a.andRegReg(.rax, .rcx),
            .bor => try e.a.orRegReg(.rax, .rcx),
            .bxor => try e.a.xorRegReg(.rax, .rcx),
            .shl, .shr => {
                const neg_sh = try e.a.label();
                const zero_res = try e.a.label();
                const sh_done = try e.a.label();
                try alloc.testRegReg(e.a, .rcx, .rcx);
                try e.a.jcc(.s, neg_sh);
                try e.a.cmpRegImm32(.rcx, 64);
                try e.a.jcc(.ae, zero_res);
                if (bop == .shl) try e.a.shlRegCl(.rax) else try e.a.shrRegCl(.rax);
                try e.a.jmp(sh_done);
                e.a.bind(neg_sh);
                try e.a.negReg(.rcx);
                try e.a.cmpRegImm32(.rcx, 64);
                try e.a.jcc(.ae, zero_res);
                if (bop == .shl) try e.a.shrRegCl(.rax) else try e.a.shlRegCl(.rax);
                try e.a.jmp(sh_done);
                e.a.bind(zero_res);
                try e.a.xorRegReg(.rax, .rax);
                e.a.bind(sh_done);
            },
            .sar => {
                const clamp63 = try e.a.label();
                const sar_go = try e.a.label();
                try e.a.cmpRegImm32(.rcx, 63);
                try e.a.jcc(.a, clamp63);
                try e.a.jmp(sar_go);
                e.a.bind(clamp63);
                try e.a.movRegImm32(.rcx, 63);
                e.a.bind(sar_go);
                try e.a.sarRegCl(.rax);
            },
        }
        if (both_i64 and e.isConsumedImmediatelyFromRax(pc, dst_r, ef.tag_i64)) {
            e.invalidateBbReg(dst_r);
            if (dst_r < e.bb_known_tag.len) {
                e.bb_known_tag[dst_r] = ef.tag_i64;
                e.bb_fwd_active = true;
            }
            e.next_rax_reg = dst_r;
            e.next_rax_tag = ef.tag_i64;
        } else {
            try e.storeRegTagImmCertain(dst_r, .rax, ef.tag_i64);
            if (both_i64 and e.canCacheRax(dst_r)) {
                e.next_rax_reg = dst_r;
                e.next_rax_tag = ef.tag_i64;
            }
        }
        if (!both_i64) {
            const done = try e.a.label();
            try e.a.jmp(done);
            const no_int = try e.emitSimpleFault(pc, "number has no integer representation");
            const tf_lhs = try e.deferBitTypeFault(pc, .r8, no_int);
            e.a.bind(check_lhs);
            try e.a.jmp(tf_lhs);
            if (rhs_r != null) {
                const tf_rhs = try e.deferBitTypeFault(pc, .r9, no_int);
                e.a.bind(check_rhs);
                try e.a.jmp(tf_rhs);
            }
            e.a.bind(done);
        }
        if (e.canCacheRax(dst_r)) {
            e.next_rax_reg = dst_r;
            e.next_rax_tag = ef.tag_i64;
        }
    }

    const CmpOp = enum { eq, ne, lt, le, gt, ge };

    /// Compute Lua comparison `lhs <op> rhs` -> `rax = 0 or 1` (exact NaN, int/float, string).
    fn emitCompareResult(
        e: *Emitter,
        pc: usize,
        op: CmpOp,
        lhs_r: u16,
        rhs_r: ?u16,
        rhs_k: ?Value,
    ) !void {
        const both_i64 = e.isKnownI64At(pc, lhs_r) and (if (rhs_r) |rr| e.isKnownI64At(pc, rr) else (rhs_k != null and rhs_k.?.isInt()));
        if (both_i64) {
            try e.loadRegBits(lhs_r, .rsi);
            if (rhs_r) |rr| try e.loadRegBits(rr, .rcx) else try e.a.movRegImm64(.rcx, @bitCast(rhs_k.?.asInt()));
            try e.a.cmpRegReg(.rsi, .rcx);
            const cc: x.Cond = switch (op) {
                .eq => .e,
                .ne => .ne,
                .lt => .l,
                .le => .le,
                .gt => .g,
                .ge => .ge,
            };
            try e.a.setcc(cc, .rax);
            try e.a.movzxRegReg8(.rax, .rax);
            return;
        }
        // Sound unboxed f64 comparison (exact IEEE-754 NaN & -0.0 semantics, ZERO compare_num/rt_eq_val calls!)
        const lhs_is_f64 = (e.regTagsAt(pc, lhs_r) == ef.m_f64);
        const rhs_exact_f64 = if (rhs_r) |rr|
            (e.regTagsAt(pc, rr) == ef.m_f64)
        else
            (rhs_k != null and (rhs_k.?.isFloat() or (rhs_k.?.isInt() and @abs(rhs_k.?.asInt()) <= (1 << 53))));
        if (lhs_is_f64 and rhs_exact_f64) {
            try e.loadRegXmm(lhs_r, x.xmm0);
            if (rhs_r) |rr| {
                try e.loadRegXmm(rr, x.xmm1);
            } else {
                const k = rhs_k.?;
                const fv: f64 = if (k.isFloat()) k.asFloat() else @floatFromInt(k.asInt());
                try e.a.movRegImm64(.rcx, @bitCast(fv));
                try e.a.movqXmmReg(x.xmm1, .rcx);
            }
            switch (op) {
                .lt => {
                    try e.a.ucomisdRegReg(x.xmm1, x.xmm0);
                    try e.a.setcc(.a, .rax);
                    try e.a.movzxRegReg8(.rax, .rax);
                },
                .le => {
                    try e.a.ucomisdRegReg(x.xmm1, x.xmm0);
                    try e.a.setcc(.ae, .rax);
                    try e.a.movzxRegReg8(.rax, .rax);
                },
                .gt => {
                    try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                    try e.a.setcc(.a, .rax);
                    try e.a.movzxRegReg8(.rax, .rax);
                },
                .ge => {
                    try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                    try e.a.setcc(.ae, .rax);
                    try e.a.movzxRegReg8(.rax, .rax);
                },
                .eq => {
                    try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                    try e.a.setcc(.e, .rax);
                    try e.a.movzxRegReg8(.rax, .rax);
                    try e.a.setcc(.np, .rcx);
                    try e.a.movzxRegReg8(.rcx, .rcx);
                    try e.a.andRegReg(.rax, .rcx);
                },
                .ne => {
                    try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                    try e.a.setcc(.ne, .rax);
                    try e.a.movzxRegReg8(.rax, .rax);
                    try e.a.setcc(.p, .rcx);
                    try e.a.movzxRegReg8(.rcx, .rcx);
                    try e.a.orRegReg(.rax, .rcx);
                },
            }
            return;
        }
        try e.loadReg(lhs_r, .rsi, .rdx);
        if (rhs_r) |rr| {
            try e.loadReg(rr, .rcx, .r8);
        } else {
            const k = rhs_k.?;
            if (k.isInt()) {
                try e.a.movRegImm64(.rcx, @bitCast(k.asInt()));
                try e.a.movRegImm32(.r8, ef.tag_i64);
            } else if (k.isFloat()) {
                try e.a.movRegImm64(.rcx, @bitCast(k.asFloat()));
                try e.a.movRegImm32(.r8, ef.tag_f64);
            } else if (k.isHeap() and k.heapType() == .string) {
                const sid = e.prog.internString(String.fromHeader(k.asHeap()).bytes()) orelse 1;
                try e.a.movRegImm32(.rcx, @intCast(sid));
                try e.a.movRegImm32(.r8, ef.tag_str);
            } else if (k.isBool()) {
                try e.a.movRegImm32(.rcx, if (k.asBool()) 1 else 0);
                try e.a.movRegImm32(.r8, ef.tag_bool);
            } else {
                try e.a.xorRegReg(.rcx, .rcx);
                try e.a.movRegImm32(.r8, ef.tag_nil);
            }
        }

        if (op == .eq or op == .ne) {
            try rt.call(e.a, e.xrt_lbls.rt_eq_val);
            if (op == .ne) try e.a.xorRegImm32(.rax, 1);
            return;
        }

        const done = try e.a.label();
        const not_both_i64 = try e.a.label();
        const not_nums = try e.a.label();
        const fault_lbl = try e.a.label();

        // Fast path: both i64
        try e.a.cmpRegImm32(.rdx, ef.tag_i64);
        try e.a.jcc(.ne, not_both_i64);
        try e.a.cmpRegImm32(.r8, ef.tag_i64);
        try e.a.jcc(.ne, not_both_i64);
        try e.a.cmpRegReg(.rsi, .rcx);
        const cc: x.Cond = switch (op) {
            .lt => .l,
            .le => .le,
            .gt => .g,
            .ge => .ge,
            else => unreachable,
        };
        try e.a.setcc(cc, .rax);
        try e.a.movzxRegReg8(.rax, .rax);
        try e.a.jmp(done);

        // Mixed/float numeric path via `t.compare_num` (returns -1, 0, 1, or 2 for NaN!)
        e.a.bind(not_both_i64);
        const d_ok = try e.a.label();
        try e.a.cmpRegImm32(.rdx, ef.tag_i64);
        try e.a.jcc(.e, d_ok);
        try e.a.cmpRegImm32(.rdx, ef.tag_f64);
        try e.a.jcc(.ne, not_nums);
        e.a.bind(d_ok);
        const r8_ok = try e.a.label();
        try e.a.cmpRegImm32(.r8, ef.tag_i64);
        try e.a.jcc(.e, r8_ok);
        try e.a.cmpRegImm32(.r8, ef.tag_f64);
        try e.a.jcc(.ne, fault_lbl);
        e.a.bind(r8_ok);

        try rt.call(e.a, e.t.compare_num);
        const nan_false = try e.a.label();
        try e.a.cmpRegImm32(.rax, 2);
        try e.a.jcc(.e, nan_false);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.setcc(cc, .rax);
        try e.a.movzxRegReg8(.rax, .rax);
        try e.a.jmp(done);
        e.a.bind(nan_false);
        try e.a.xorRegReg(.rax, .rax);
        try e.a.jmp(done);

        // String lexicographical comparison
        e.a.bind(not_nums);
        try e.a.cmpRegImm32(.rdx, ef.tag_str);
        try e.a.jcc(.ne, fault_lbl);
        try e.a.cmpRegImm32(.r8, ef.tag_str);
        try e.a.jcc(.ne, fault_lbl);
        try e.a.push(.rcx);
        try e.a.movRegReg(.rdi, .rsi);
        try rt.call(e.a, e.xrt_lbls.rt_str_span);
        try e.a.pop(.rdi);
        try e.a.push(.rsi);
        try e.a.push(.rdx);
        try rt.call(e.a, e.xrt_lbls.rt_str_span);
        try e.a.pop(.r9); // len1
        try e.a.pop(.r8); // ptr1
        // rsi=ptr2, rdx=len2
        const sc_loop = try e.a.label();
        const sc_diff = try e.a.label();
        const sc_end = try e.a.label();
        try e.a.xorRegReg(.rcx, .rcx);
        e.a.bind(sc_loop);
        try e.a.cmpRegReg(.rcx, .r9);
        try e.a.jcc(.ae, sc_end);
        try e.a.cmpRegReg(.rcx, .rdx);
        try e.a.jcc(.ae, sc_end);
        try e.a.loadRegMemSib(.rax, .r8, .rcx, 1, false, 0);
        try e.a.loadRegMemSib(.r10, .rsi, .rcx, 1, false, 0);
        try e.a.cmpRegReg(.rax, .r10);
        try e.a.jcc(.ne, sc_diff);
        try e.a.incReg(.rcx);
        try e.a.jmp(sc_loop);
        e.a.bind(sc_end);
        try e.a.cmpRegReg(.r9, .rdx);
        e.a.bind(sc_diff);
        const ucc: x.Cond = switch (op) {
            .lt => .b,
            .le => .be,
            .gt => .a,
            .ge => .ae,
            else => unreachable,
        };
        try e.a.setcc(ucc, .rax);
        try e.a.movzxRegReg8(.rax, .rax);
        try e.a.jmp(done);

        e.a.bind(fault_lbl);
        try e.emitCmpFault(pc, .rdx, .r8);
        e.a.bind(done);
    }
    // -----------------------------------------------------------------------
    // G5 Branchless Leaf `cmov` for cheap 1-arm / 2-arm numeric selects
    // -----------------------------------------------------------------------
    fn countJumpTargets(p: *const bc.Proto, target_pc: usize) usize {
        var cnt: usize = 0;
        for (p.code, 0..) |ins, pc| {
            switch (ins.op) {
                .jmp,
                .jmp_if_false,
                .jmp_if_true,
                .jmp_if_not_nil,
                .jlt,
                .jle,
                .jgt,
                .jge,
                .jeq,
                .jlt_k,
                .jle_k,
                .jgt_k,
                .jge_k,
                .jeq_p,
                .jeq_s,
                .jeq_n,
                .for_prep,
                .for_loop,
                => {
                    if (cfg.jumpTarget(ins, pc) == target_pc) cnt += 1;
                },
                else => {},
            }
        }
        return cnt;
    }

    fn leafArmTag(e: *const Emitter, pc_arm: usize, ins: bc.Instr) ?u8 {
        const dst = ins.a;
        if (dst < e.cur_pi.is_captured.len and e.cur_pi.is_captured[dst]) return null;
        const p = e.cur_pi.proto;
        return switch (ins.op) {
            .move => blk: {
                const st = e.regTagsAt(pc_arm, ins.b);
                if (st == ef.m_i64) break :blk ef.tag_i64;
                if (st == ef.m_f64) break :blk ef.tag_f64;
                break :blk null;
            },
            .load_int => ef.tag_i64,
            .load_const => blk: {
                const k = p.constants[ins.b];
                if (k.isInt()) break :blk ef.tag_i64;
                if (k.isFloat()) break :blk ef.tag_f64;
                break :blk null;
            },
            .neg => blk: {
                const st = e.regTagsAt(pc_arm, ins.b);
                if (st == ef.m_i64) break :blk ef.tag_i64;
                if (st == ef.m_f64) break :blk ef.tag_f64;
                break :blk null;
            },
            .add, .sub => if (e.isKnownI64At(pc_arm, ins.b) and e.isKnownI64At(pc_arm, ins.c)) ef.tag_i64 else null,
            .add_rk, .sub_rk => if (e.isKnownI64At(pc_arm, ins.b) and p.constants[ins.c].isInt()) ef.tag_i64 else null,
            else => null,
        };
    }

    fn emitLeafArmVal(e: *Emitter, pc_arm: usize, ins: bc.Instr, out_reg: x.Reg) !void {
        const p = e.cur_pi.proto;
        switch (ins.op) {
            .move => try e.loadRegBits(ins.b, out_reg),
            .load_int => try e.a.movRegImm64(out_reg, @bitCast(@as(i64, ins.aux))),
            .load_const => {
                const k = p.constants[ins.b];
                const bits: i64 = if (k.isInt()) k.asInt() else @bitCast(k.asFloat());
                try e.a.movRegImm64(out_reg, bits);
            },
            .neg => {
                try e.loadRegBits(ins.b, out_reg);
                if (e.regTagsAt(pc_arm, ins.b) == ef.m_f64) {
                    try e.a.movRegImm64(.rax, @bitCast(@as(u64, 0x8000_0000_0000_0000)));
                    try e.a.xorRegReg(out_reg, .rax);
                } else {
                    try e.a.negReg(out_reg);
                }
            },
            .add => {
                try e.loadRegBits(ins.b, out_reg);
                try e.loadRegBits(ins.c, .rax);
                try e.a.addRegReg(out_reg, .rax);
            },
            .sub => {
                try e.loadRegBits(ins.b, out_reg);
                try e.loadRegBits(ins.c, .rax);
                try e.a.subRegReg(out_reg, .rax);
            },
            .add_rk => {
                try e.loadRegBits(ins.b, out_reg);
                try e.a.movRegImm64(.rax, @bitCast(p.constants[ins.c].asInt()));
                try e.a.addRegReg(out_reg, .rax);
            },
            .sub_rk => {
                try e.loadRegBits(ins.b, out_reg);
                try e.a.movRegImm64(.rax, @bitCast(p.constants[ins.c].asInt()));
                try e.a.subRegReg(out_reg, .rax);
            },
            else => unreachable,
        }
    }

    fn tryEmitLeafCmov(e: *Emitter, pc: usize) !?usize {
        const p = e.cur_pi.proto;
        if (pc + 1 >= p.code.len) return null;
        const ins = p.code[pc];
        const op: CmpOp = switch (ins.op) {
            .jlt, .jlt_k => .lt,
            .jle, .jle_k => .le,
            .jgt, .jgt_k => .gt,
            .jge, .jge_k => .ge,
            .jeq, .jeq_n => .eq,
            else => return null,
        };
        const lhs_r: u16 = ins.b;
        const rhs_r: ?u16 = switch (ins.op) {
            .jlt, .jle, .jgt, .jge, .jeq => ins.c,
            else => null,
        };
        const rhs_k: ?Value = if (rhs_r == null) p.constants[ins.c] else null;
        const on_true = (ins.a & 1) != 0;
        const tgt = cfg.jumpTarget(ins, pc);

        const both_i64 = e.isKnownI64At(pc, lhs_r) and (if (rhs_r) |rr| e.isKnownI64At(pc, rr) else (rhs_k != null and rhs_k.?.isInt()));
        const both_f64 = !both_i64 and op != .eq and (e.regTagsAt(pc, lhs_r) == ef.m_f64) and (if (rhs_r) |rr|
            (e.regTagsAt(pc, rr) == ef.m_f64)
        else
            (rhs_k != null and (rhs_k.?.isFloat() or (rhs_k.?.isInt() and @abs(rhs_k.?.asInt()) <= (1 << 53)))));
        if (!both_i64 and !both_f64) return null;

        var dst: u16 = 0;
        var res_tag: u8 = 0;
        var next_pc: usize = 0;
        var is_two_arm = false;

        if (tgt == pc + 2) {
            if (e.cur_is_target[pc + 1]) return null;
            const ins1 = p.code[pc + 1];
            const t1 = e.leafArmTag(pc + 1, ins1) orelse return null;
            const exp_m: u8 = if (t1 == ef.tag_i64) ef.m_i64 else ef.m_f64;
            if (e.regTagsAt(pc, ins1.a) != exp_m) return null;
            dst = ins1.a;
            res_tag = t1;
            next_pc = pc + 2;
        } else if (tgt == pc + 3 and pc + 3 < p.code.len and p.code[pc + 2].op == .jmp and cfg.jumpTarget(p.code[pc + 2], pc + 2) == pc + 4) {
            if (e.cur_is_target[pc + 1] or e.cur_is_target[pc + 2]) return null;
            if (countJumpTargets(p, pc + 3) != 1) return null;
            const ins1 = p.code[pc + 1];
            const ins3 = p.code[pc + 3];
            if (ins1.a != ins3.a) return null;
            const t1 = e.leafArmTag(pc + 1, ins1) orelse return null;
            const t3 = e.leafArmTag(pc + 3, ins3) orelse return null;
            if (t1 != t3) return null;
            dst = ins1.a;
            res_tag = t1;
            next_pc = pc + 4;
            is_two_arm = true;
        } else return null;

        e.prev_rax_reg = null;
        e.prev_rax_tag = 0;
        e.next_rax_reg = null;
        e.next_rax_tag = 0;
        e.clearBbForward();

        // Evaluate false/original arm into r9 and true/taken arm into r10 (neither clobbers the other!)
        if (is_two_arm) {
            try e.emitLeafArmVal(pc + 3, p.code[pc + 3], .r9);
        } else {
            try e.loadRegBits(dst, .r9);
        }
        try e.emitLeafArmVal(pc + 1, p.code[pc + 1], .r10);

        // Emit compare & exact cmovcc (IEEE-754 ordered NaN-safe for both_f64!)
        if (both_i64) {
            try e.loadRegBits(lhs_r, .rsi);
            if (rhs_r) |rr| try e.loadRegBits(rr, .rcx) else try e.a.movRegImm64(.rcx, @bitCast(rhs_k.?.asInt()));
            try e.a.cmpRegReg(.rsi, .rcx);
            const cc: x.Cond = if (!on_true) switch (op) {
                .eq => .e,
                .ne => .ne,
                .lt => .l,
                .le => .le,
                .gt => .g,
                .ge => .ge,
            } else switch (op) {
                .eq => .ne,
                .ne => .e,
                .lt => .ge,
                .le => .g,
                .gt => .le,
                .ge => .l,
            };
            try e.a.cmovccRegReg(cc, .r9, .r10);
        } else {
            try e.loadRegXmm(lhs_r, x.xmm0);
            if (rhs_r) |rr| {
                try e.loadRegXmm(rr, x.xmm1);
            } else {
                const k = rhs_k.?;
                const fv: f64 = if (k.isFloat()) k.asFloat() else @floatFromInt(k.asInt());
                try e.a.movRegImm64(.rcx, @bitCast(fv));
                try e.a.movqXmmReg(x.xmm1, .rcx);
            }
            if (op == .lt or op == .le) {
                try e.a.ucomisdRegReg(x.xmm1, x.xmm0);
            } else {
                try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
            }
            const cc: x.Cond = if (!on_true)
                (if (op == .lt or op == .gt) .a else .ae)
            else
                (if (op == .lt or op == .gt) .be else .b);
            try e.a.cmovccRegReg(cc, .r9, .r10);
        }
        try e.storeRegTagImm(dst, .r9, res_tag);
        return next_pc;
    }

    // -----------------------------------------------------------------------
    // Function, Instruction, Loop & Call Emission
    // -----------------------------------------------------------------------
    fn emitFunction(e: *Emitter, pi: *const ef.ProtoInfo) !void {
        const p = pi.proto;
        const nregs: usize = @max(@as(usize, p.num_registers), 1);

        e.cur_pi = pi;
        e.cur_closure_off = -8;
        e.cur_active_loop = null;
        e.inline_depth = 0;
        e.inline_ctx = null;

        const pc_labels = try e.mem.alloc(L, p.code.len + 1);
        for (0..pc_labels.len) |i| pc_labels[i] = try e.a.label();
        e.cur_pc_labels = pc_labels;
        e.cur_is_target = try computeTargets(e.mem, p);
        e.prev_rax_reg = null;
        e.prev_rax_tag = 0;
        e.next_rax_reg = null;
        e.next_rax_tag = 0;
        e.clearBbForward();
        e.cur_ret_lbl = try e.a.label();

        var callee_frame_sub: i32 = 0;
        if (pi.id == 0) {
            e.cur_reg_base = e.main_reg_base;
            // Clear all main register slots to nil
            for (0..nregs) |r| {
                const off = e.regOff(@intCast(r));
                try e.a.movMemImm32(.rbp, off, 0);
                try e.a.movMemImm32(.rbp, off + 8, ef.tag_nil);
            }
            // Clear r12-hosted scratch table pointers (main + all non-recursive callees)
            for (e.prog.sites) |s| {
                if ((s.proto_id == 0 or !e.prog.protos[s.proto_id].effect.is_recursive) and s.scratch_hdr_off != 0) {
                    try e.a.movMemImm32(.r12, s.scratch_hdr_off, 0);
                }
            }
            // Zero all 64 G2b callee/inline divisor cache slots once at startup
            {
                const zlbl = try e.a.label();
                try alloc.leaRegMem(e.a, .rax, .r12, inline_div_cache_off);
                try e.a.movRegImm32(.rcx, inline_div_cache_slots);
                try e.a.xorRegReg(.rdx, .rdx);
                e.a.bind(zlbl);
                try e.a.movMemReg(.rax, 0, .rdx);
                try e.a.addRegImm32(.rax, 32);
                try e.a.subRegImm32(.rcx, 1);
                try e.a.jcc(.ne, zlbl);
            }
        } else {
            e.a.bind(e.proto_labels[pi.id]);
            try e.a.push(.rbp);
            try e.a.movRegReg(.rbp, .rsp);
            // Layout: [-8]=closure_ptr(rdi), [-16]=rbx, [-24]=r13, [-32]=r14, [-40]=r15;
            // regOff(0) = -56 occupies [-56..-41], strictly below saved_r15 at [-40..-33]!
            var cursor: i32 = -56 - @as(i32, @intCast(nregs + max_inline_depth * max_inline_regs)) * 16;
            if (pi.effect.is_recursive) {
                for (e.prog.sites) |*s| {
                    if (s.proto_id == pi.id and (s.lifetime == .loop_scratch or s.lifetime == .fn_scratch)) {
                        cursor -= 8;
                        s.scratch_hdr_off = cursor;
                    }
                }
            }
            callee_frame_sub = align16(-cursor);
            try e.a.subRegImm32(.rsp, callee_frame_sub);
            try e.a.movMemReg(.rbp, -8, .rdi); // closure ptr
            try e.a.movMemReg(.rbp, -16, .rbx); // preserve callee-saved rbx (and r13..r15 when !has_io; has_io uses r13..r15 as live stdout stream!)
            if (!pi.effect.has_io) {
                try e.a.movMemReg(.rbp, -24, .r13);
                try e.a.movMemReg(.rbp, -32, .r14);
                try e.a.movMemReg(.rbp, -40, .r15);
            }
            e.cur_reg_base = -56;

            // Zero per-frame scratch table header slots (recursive callees only; non-recursive live in r12)
            if (pi.effect.is_recursive) {
                for (e.prog.sites) |s| {
                    if (s.proto_id == pi.id and s.scratch_hdr_off != 0) {
                        try e.a.movMemImm32(.rbp, s.scratch_hdr_off, 0);
                    }
                }
            }
            // Function-level callee-saved GPR pinning (`rbx`, `r13`, `r14`, `r15`, already saved/restored above!)
            // for loop-free out-of-line callees: eliminates `[rbp]` spills on hot exact-typed params & locals.
            e.func_pin_count = 0;
            if (pi.loops.len == 0 and nregs <= 256) {
                var ruse: [256]u16 = @splat(0);
                for (p.code) |cins| {
                    if (cins.a < nregs) ruse[cins.a] +|= 1;
                    if (cins.b < nregs) ruse[cins.b] +|= 1;
                    if (cins.c < nregs) ruse[cins.c] +|= 1;
                }
                const max_fpins: usize = if (pi.effect.has_io) 1 else 4;
                const pin_gps = [4]x.Reg{ .rbx, .r13, .r14, .r15 };
                while (e.func_pin_count < max_fpins) {
                    var best_r: ?usize = null;
                    var best_score: u16 = 1; // require >= 2 uses
                    var best_tag: u8 = 0;
                    for (0..nregs) |r| {
                        if (ruse[r] <= best_score) continue;
                        if (r < pi.is_captured.len and pi.is_captured[r]) continue;
                        if (e.findFuncPin(@intCast(r)) != null) continue;
                        const rt_m = pi.reg_tags[r];
                        const tag: u8 = if (rt_m == ef.m_i64) ef.tag_i64 else if (rt_m == ef.m_table) ef.tag_table else if (rt_m == ef.m_f64) ef.tag_f64 else continue;
                        if (r < p.num_params) {
                            if (pi.has_unknown_caller or pi.min_call_args <= r) continue;
                        } else {
                            if (!p.reg_live.available() or p.reg_live.liveIn(0, @intCast(r))) continue;
                        }
                        best_score = ruse[r];
                        best_r = r;
                        best_tag = tag;
                    }
                    const br = best_r orelse break;
                    e.func_pins[e.func_pin_count] = .{
                        .vm_reg = @intCast(br),
                        .gp = pin_gps[e.func_pin_count],
                        .tag = best_tag,
                    };
                    e.func_pin_count += 1;
                }
            }
            // Copy passed args from [r12 + spill_off] (`rsi = n_args`) into param slots (or directly into pinned GPRs!)
            for (0..nregs) |r| {
                if (e.findFuncPin(@intCast(r))) |fpin| {
                    if (r < p.num_params) {
                        try e.a.movRegMem(fpin.gp, .r12, spill_off + @as(i32, @intCast(r)) * 16);
                    }
                    continue;
                }
                const off = e.regOff(@intCast(r));
                if (r < p.num_params) {
                    if (!pi.has_unknown_caller and pi.min_call_args > r) {
                        try e.a.movRegMem(.rax, .r12, spill_off + @as(i32, @intCast(r)) * 16);
                        try e.a.movRegMem(.rdx, .r12, spill_off + @as(i32, @intCast(r)) * 16 + 8);
                        try e.a.movMemReg(.rbp, off, .rax);
                        try e.a.movMemReg(.rbp, off + 8, .rdx);
                    } else {
                        const nil_arg = try e.a.label();
                        const arg_done = try e.a.label();
                        try e.a.cmpRegImm32(.rsi, @intCast(r));
                        try e.a.jcc(.be, nil_arg);
                        try e.a.movRegMem(.rax, .r12, spill_off + @as(i32, @intCast(r)) * 16);
                        try e.a.movRegMem(.rdx, .r12, spill_off + @as(i32, @intCast(r)) * 16 + 8);
                        try e.a.movMemReg(.rbp, off, .rax);
                        try e.a.movMemReg(.rbp, off + 8, .rdx);
                        try e.a.jmp(arg_done);
                        e.a.bind(nil_arg);
                        try e.a.movMemImm32(.rbp, off, 0);
                        try e.a.movMemImm32(.rbp, off + 8, ef.tag_nil);
                        e.a.bind(arg_done);
                    }
                } else if (!p.reg_live.available() or (r < pi.is_captured.len and pi.is_captured[r]) or p.reg_live.liveIn(0, @intCast(r))) {
                    try e.a.movMemImm32(.rbp, off, 0);
                    try e.a.movMemImm32(.rbp, off + 8, ef.tag_nil);
                }
            }
        }

        // Allocate 16-byte arena cells for any captured local registers in this proto
        for (0..nregs) |r| {
            if (r < pi.is_captured.len and pi.is_captured[r]) {
                const off = e.regOff(@intCast(r));
                try e.a.movRegMem(.r8, .rbp, off);
                try e.a.movRegMem(.r9, .rbp, off + 8);
                try e.a.push(.r8);
                try e.a.push(.r9);
                try e.emitArenaPtr(.rdi);
                try e.a.movRegImm32(.rsi, 16);
                try e.a.xorRegReg(.rdx, .rdx);
                try rt.call(e.a, e.al.alloc_zero);
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(.e, e.oom_lbl);
                try e.a.pop(.r9);
                try e.a.pop(.r8);
                try e.a.movMemReg(.rax, 0, .r8);
                try e.a.movMemReg(.rax, 8, .r9);
                try e.a.movMemReg(.rbp, off, .rax);
            }
        }

        var pc: usize = 0;
        while (pc < p.code.len) {
            e.a.bind(pc_labels[pc]);
            if (try e.tryEmitLeafCmov(pc)) |next_pc| {
                pc = next_pc;
                continue;
            }
            try e.emitInstr(p.code[pc], pc);
            if (e.skip_next_pc) {
                e.skip_next_pc = false;
                pc += 2;
            } else {
                pc += 1;
            }
        }
        e.a.bind(pc_labels[p.code.len]);

        if (pi.id == 0) {
            e.a.bind(e.cur_ret_lbl);
            try e.a.jmp(e.finish);
        } else {
            // Fallthrough return (0 values)
            try e.a.movMemImm32(.r12, ret_cnt_off, 0);
            e.a.bind(e.cur_ret_lbl);
            // Deterministic drop of per-frame `fn_scratch` / `loop_scratch` tables (recursive callees only;
            // non-recursive callees reuse r12-hosted scratch in O(1) across calls and clean up at exit).
            if (pi.effect.is_recursive) {
                for (e.prog.sites) |s| {
                    if (s.proto_id == pi.id and s.scratch_hdr_off != 0 and !s.is_flat_record) {
                        const skip_d = try e.a.label();
                        try e.a.movRegMem(.rsi, .rbp, s.scratch_hdr_off);
                        try alloc.testRegReg(e.a, .rsi, .rsi);
                        try e.a.jcc(.e, skip_d);
                        try e.emitArenaPtr(.rdi);
                        try rt.call(e.a, e.xrt_lbls.rt_uarr_drop);
                        e.a.bind(skip_d);
                    }
                }
            }
            try e.a.movRegMem(.rbx, .rbp, -16);
            if (!pi.effect.has_io) {
                try e.a.movRegMem(.r13, .rbp, -24);
                try e.a.movRegMem(.r14, .rbp, -32);
                try e.a.movRegMem(.r15, .rbp, -40);
            }
            try e.a.addRegImm32(.rsp, callee_frame_sub);
            try e.a.pop(.rbp);
            try e.a.ret();
        }
        e.func_pin_count = 0;
        try e.flushDeferredTypeFaults();
    }

    fn emitInstr(e: *Emitter, ins: bc.Instr, pc: usize) error{ OutOfMemory, Unsupported }!void {
        const allow_rax_cache = switch (ins.op) {
            .move,
            .get_upval,
            .get_field,
            .get_index,
            .set_field,
            .set_index,
            .add,
            .sub,
            .mul,
            .div,
            .idiv,
            .mod,
            .pow,
            .add_rk,
            .sub_rk,
            .mul_rk,
            .div_rk,
            .idiv_rk,
            .mod_rk,
            .pow_rk,
            .add_kr,
            .sub_kr,
            .mul_kr,
            .div_kr,
            .idiv_kr,
            .mod_kr,
            .pow_kr,
            .band,
            .bor,
            .bxor,
            .shl,
            .shr,
            .sar,
            .band_rk,
            .bor_rk,
            .bxor_rk,
            .shl_rk,
            .shr_rk,
            .ret,
            => true,
            else => false,
        };
        if (pc < e.cur_is_target.len and e.cur_is_target[pc]) {
            e.clearBbForward();
        }
        if (!allow_rax_cache or (pc < e.cur_is_target.len and e.cur_is_target[pc])) {
            e.prev_rax_reg = null;
            e.prev_rax_tag = 0;
            e.prev_rdx_tag = false;
        } else {
            e.prev_rax_reg = e.next_rax_reg;
            e.prev_rax_tag = e.next_rax_tag;
            e.prev_rdx_tag = e.next_rdx_tag;
        }
        e.cur_emit_pc = pc;
        e.next_rax_reg = null;
        e.next_rax_tag = 0;
        e.next_rdx_tag = false;
        const out_idx_range = e.computeArithIdxRange(pc, ins);
        const p = e.cur_pi.proto;
        switch (ins.op) {
            .load_nil => try e.storeRegImmCertain(ins.a, 0, ef.tag_nil),
            .load_bool => try e.storeRegImmCertain(ins.a, if (ins.b != 0) 1 else 0, ef.tag_bool),
            .load_int => {
                try e.storeRegImmCertain(ins.a, ins.aux, ef.tag_i64);
                if (ins.a < e.bb_const_i64.len and !(ins.a < e.cur_pi.is_captured.len and e.cur_pi.is_captured[ins.a])) {
                    e.bb_const_i64[ins.a] = ins.aux;
                    e.bb_fwd_active = true;
                }
            },
            .load_const => {
                const k = p.constants[ins.b];
                if (k.isInt()) {
                    try e.storeRegImmCertain(ins.a, k.asInt(), ef.tag_i64);
                    if (ins.a < e.bb_const_i64.len and !(ins.a < e.cur_pi.is_captured.len and e.cur_pi.is_captured[ins.a])) {
                        e.bb_const_i64[ins.a] = k.asInt();
                        e.bb_fwd_active = true;
                    }
                } else if (k.isFloat()) {
                    try e.storeRegImmCertain(ins.a, @bitCast(k.asFloat()), ef.tag_f64);
                } else if (k.isHeap() and k.heapType() == .string) {
                    const sid = e.prog.internString(String.fromHeader(k.asHeap()).bytes()) orelse 1;
                    try e.storeRegImmCertain(ins.a, @intCast(sid), ef.tag_str);
                } else if (k.isBool()) {
                    try e.storeRegImmCertain(ins.a, if (k.asBool()) 1 else 0, ef.tag_bool);
                } else {
                    try e.storeRegImmCertain(ins.a, 0, ef.tag_nil);
                }
            },
            .move => {
                const dst_sites = if (ins.a < e.cur_pi.reg_sites.len) e.cur_pi.reg_sites[ins.a] else 0;
                if (e.cur_pi.pc_move_action[pc] == .transfer_drop_dst and !e.prog.isAllFlat(dst_sites)) {
                    // Deterministic lifetime ownership transfer: drop old table in dst if different from src!
                    try e.loadReg(ins.a, .rsi, .r8);
                    try e.loadReg(ins.b, .rax, .rdx);
                    const no_drop = try e.a.label();
                    try e.a.cmpRegImm32(.r8, ef.tag_table);
                    try e.a.jcc(.ne, no_drop);
                    try e.a.cmpRegReg(.rsi, .rax);
                    try e.a.jcc(.e, no_drop);
                    try e.a.push(.rax);
                    try e.a.push(.rdx);
                    try e.emitArenaPtr(.rdi);
                    try rt.call(e.a, e.xrt_lbls.rt_uarr_drop);
                    try e.a.pop(.rdx);
                    try e.a.pop(.rax);
                    e.a.bind(no_drop);
                    try e.storeReg(ins.a, .rax, .rdx);
                } else if (e.isDeadPreInlineMove(pc, ins.a, ins.b)) {
                    e.next_rax_reg = e.prev_rax_reg;
                    e.next_rax_tag = e.prev_rax_tag;
                    e.next_rdx_tag = e.prev_rdx_tag;
                } else if (e.isDeadInBasicBlock(pc, ins.a, e.resolveBbCopy(ins.b), false)) {
                    const eff_src = e.resolveBbCopy(ins.b);
                    const src_farr = if (e.bb_fwd_active and ins.b < e.bb_field_arr.len) e.bb_field_arr[ins.b] else null;
                    e.invalidateBbReg(ins.a);
                    if (eff_src < e.bb_hoist_off.len and e.bb_hoist_off[eff_src] != null) {
                        e.bb_hoist_off[ins.a] = e.bb_hoist_off[eff_src];
                    } else if (eff_src != ins.a) {
                        e.bb_copy[ins.a] = eff_src;
                    }
                    if (src_farr) |fa| e.bb_field_arr[ins.a] = fa;
                    e.bb_fwd_active = true;
                    e.next_rax_reg = e.prev_rax_reg;
                    e.next_rax_tag = e.prev_rax_tag;
                    e.next_rdx_tag = e.prev_rdx_tag;
                } else {
                    const src_tbl_orig = if (ins.a != ins.b and ins.a < e.bb_tbl_alias.len and ins.b < e.bb_tbl_alias.len and (e.regTagsAt(pc, ins.b) & ef.m_table) != 0) e.resolveBbTbl(ins.b) else null;
                    const src_farr = if (e.bb_fwd_active and ins.a != ins.b and ins.a < e.bb_field_arr.len and ins.b < e.bb_field_arr.len) e.bb_field_arr[ins.b] else null;
                    const src_ir = if (e.in_fast_version and ins.a != ins.b) e.resolveIdxRange(ins.b) else .none;
                    try e.loadReg(ins.b, .rax, .rdx);
                    try e.storeReg(ins.a, .rax, .rdx);
                    if (src_tbl_orig) |sto| {
                        e.bb_tbl_alias[ins.a] = sto;
                        e.bb_fwd_active = true;
                    }
                    if (src_farr) |fa| {
                        e.bb_field_arr[ins.a] = fa;
                        e.bb_fwd_active = true;
                    }
                    if (src_ir != .none and ins.a < e.bb_idx_range.len and !(ins.a < e.cur_pi.is_captured.len and e.cur_pi.is_captured[ins.a])) {
                        e.bb_idx_range[ins.a] = src_ir;
                        e.bb_fwd_active = true;
                    }
                    if (e.canCacheRax(ins.a)) {
                        e.next_rax_reg = ins.a;
                        e.next_rax_tag = if (e.isKnownI64At(pc, ins.b)) ef.tag_i64 else if (e.regTagsAt(pc, ins.b) == ef.m_f64) ef.tag_f64 else 0;
                    }
                }
            },
            .get_global => {
                const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                if (std.mem.eql(u8, name, "arg") or std.mem.eql(u8, name, "math") or std.mem.eql(u8, name, "io")) {
                    try e.storeRegImm(ins.a, 0, ef.tag_table);
                } else {
                    try e.storeRegImm(ins.a, 0, ef.tag_fn);
                }
            },
            .get_upval => {
                if (e.isDeadPreInlineCallee(pc, ins.a)) {
                    e.next_rax_reg = e.prev_rax_reg;
                    e.next_rax_tag = e.prev_rax_tag;
                    e.next_rdx_tag = e.prev_rdx_tag;
                } else if (ins.b < e.cur_pi.upval_const_i64.len and e.cur_pi.upval_const_i64[ins.b] != null) {
                    const cv = e.cur_pi.upval_const_i64[ins.b].?;
                    if (e.isDeadInBasicBlock(pc, ins.a, null, false)) {
                        e.invalidateBbReg(ins.a);
                        e.bb_const_i64[ins.a] = cv;
                        e.bb_fwd_active = true;
                        e.next_rax_reg = e.prev_rax_reg;
                        e.next_rax_tag = e.prev_rax_tag;
                        e.next_rdx_tag = e.prev_rdx_tag;
                    } else {
                        try e.storeRegImmCertain(ins.a, cv, ef.tag_i64);
                        if (ins.a < e.bb_const_i64.len) {
                            e.bb_const_i64[ins.a] = cv;
                            e.bb_fwd_active = true;
                        }
                    }
                } else {
                    try e.a.movRegMem(.rcx, .rbp, e.cur_closure_off);
                    try e.a.movRegMem(.rcx, .rcx, 16 + @as(i32, ins.b) * 8);
                    try e.a.movRegMem(.rax, .rcx, 0);
                    try e.a.movRegMem(.rdx, .rcx, 8);
                    try e.storeReg(ins.a, .rax, .rdx);
                }
            },
            .set_upval => {
                try e.loadReg(ins.a, .rax, .rdx);
                try e.a.movRegMem(.rcx, .rbp, e.cur_closure_off);
                try e.a.movRegMem(.rcx, .rcx, 16 + @as(i32, ins.b) * 8);
                try e.a.movMemReg(.rcx, 0, .rax);
                try e.a.movMemReg(.rcx, 8, .rdx);
            },
            .close_upvalues => {
                // Re-allocate fresh 16-byte cells for captured registers >= ins.a so loop-detached
                // closures keep their own private cell!
                const nregs = e.cur_pi.is_captured.len;
                var r: usize = ins.a;
                while (r < nregs) : (r += 1) {
                    if (e.cur_pi.is_captured[r]) {
                        const off = e.regOff(@intCast(r));
                        try e.emitArenaPtr(.rdi);
                        try e.a.movRegImm32(.rsi, 16);
                        try e.a.xorRegReg(.rdx, .rdx);
                        try rt.call(e.a, e.al.alloc_zero);
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, e.oom_lbl);
                        try e.a.movRegMem(.rcx, .rbp, off);
                        try e.a.movRegMem(.r8, .rcx, 0);
                        try e.a.movRegMem(.r9, .rcx, 8);
                        try e.a.movMemReg(.rax, 0, .r8);
                        try e.a.movMemReg(.rax, 8, .r9);
                        try e.a.movMemReg(.rbp, off, .rax);
                    }
                }
            },
            .new_table => {
                const sid_i = e.cur_pi.pc_site[pc];
                const site: ?*const ef.TableSite = if (sid_i >= 0) &e.prog.sites[@intCast(sid_i)] else null;
                if (site != null and site.?.is_flat_record) {
                    const fcnt: usize = site.?.field_count;
                    const fbytes: u32 = @intCast(fcnt * 16);
                    const use_r12_scratch = (site.?.proto_id == 0) or !e.prog.protos[site.?.proto_id].effect.is_recursive;
                    if (site.?.scratch_hdr_off != 0 and (use_r12_scratch or e.inline_depth == 0)) {
                        // Deterministic flat-record scratch reuse: zero F tag qwords inline (0 calls!)
                        const base_reg: x.Reg = if (use_r12_scratch) .r12 else .rbp;
                        const soff = site.?.scratch_hdr_off;
                        const do_alloc = try e.a.label();
                        const done = try e.a.label();
                        try e.a.movRegMem(.rax, base_reg, soff);
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, do_alloc);
                        for (0..fcnt) |fi| {
                            try e.a.movMemImm32(.rax, @as(i32, @intCast(fi)) * 16 + 8, ef.tag_nil);
                        }
                        try e.a.jmp(done);

                        e.a.bind(do_alloc);
                        try e.emitArenaPtr(.rdi);
                        try e.a.movRegImm32(.rsi, fbytes);
                        try e.a.xorRegReg(.rdx, .rdx);
                        try rt.call(e.a, e.al.alloc_zero);
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, e.oom_lbl);
                        try e.a.movMemReg(base_reg, soff, .rax);
                        e.a.bind(done);
                        try e.storeRegTagImm(ins.a, .rax, ef.tag_table);
                    } else {
                        try e.emitArenaPtr(.rdi);
                        try e.a.movRegImm32(.rsi, fbytes);
                        try e.a.xorRegReg(.rdx, .rdx);
                        try rt.call(e.a, e.al.alloc_zero);
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, e.oom_lbl);
                        try e.storeRegTagImm(ins.a, .rax, ef.tag_table);
                    }
                } else if (site != null and site.?.scratch_hdr_off != 0 and ((site.?.proto_id == 0 or !e.prog.protos[site.?.proto_id].effect.is_recursive) or e.inline_depth == 0)) {
                    // Deterministic `loop_scratch` / `fn_scratch` reuse (O(1) clear, zero RSS growth!)
                    const uflag: u32 = switch (site.?.array_kind) {
                        .unboxed_i64 => xrt.flag_unboxed_i64,
                        .unboxed_f64 => xrt.flag_unboxed_f64,
                        .boxed9 => 0,
                    };
                    const use_r12_scratch = (site.?.proto_id == 0) or !e.prog.protos[site.?.proto_id].effect.is_recursive;
                    const base_reg: x.Reg = if (use_r12_scratch) .r12 else .rbp;
                    const soff = site.?.scratch_hdr_off;
                    const do_alloc = try e.a.label();
                    const done = try e.a.label();
                    try e.a.movRegMem(.rsi, base_reg, soff);
                    try alloc.testRegReg(e.a, .rsi, .rsi);
                    try e.a.jcc(.e, do_alloc);
                    try e.emitArenaPtr(.rdi);
                    try rt.call(e.a, e.xrt_lbls.rt_uarr_clear_reuse);
                    try e.a.movRegMem(.rax, base_reg, soff);
                    try e.a.jmp(done);

                    e.a.bind(do_alloc);
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rsi, (if (site.?.owns_children) trt.flag_owns_children else 0) | uflag);
                    try rt.call(e.a, e.t.table_new);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    if (uflag != 0) {
                        try e.a.movRegImm32(.rcx, 1);
                        try e.a.movMemReg32(.rax, trt.hdr_ext_size, .rcx);
                    }
                    try e.a.movMemReg(base_reg, soff, .rax);
                    e.a.bind(done);
                    try e.storeRegTagImm(ins.a, .rax, ef.tag_table);
                } else {
                    const uflag: u32 = if (site) |s| switch (s.array_kind) {
                        .unboxed_i64 => xrt.flag_unboxed_i64,
                        .unboxed_f64 => xrt.flag_unboxed_f64,
                        .boxed9 => 0,
                    } else 0;
                    try e.emitArenaPtr(.rdi);
                    const flags: u32 = (if (site != null and site.?.owns_children) trt.flag_owns_children else 0) | uflag;
                    try e.a.movRegImm32(.rsi, flags);
                    try rt.call(e.a, e.t.table_new);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    if (uflag != 0) {
                        try e.a.movRegImm32(.rcx, 1);
                        try e.a.movMemReg32(.rax, trt.hdr_ext_size, .rcx);
                    }
                    try e.storeRegTagImm(ins.a, .rax, ef.tag_table);
                }
            },
            .get_field => {
                const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                const sid = e.prog.internString(fname) orelse 1;
                try e.emitGetTableOp(pc, ins.b, sid, 0, ins.a);
            },
            .set_field => {
                const fname = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                const sid = e.prog.internString(fname) orelse 1;
                try e.emitSetTableOp(pc, ins.a, sid, 0, ins.c);
            },
            .get_index => try e.emitGetTableOp(pc, ins.b, null, ins.c, ins.a),
            .set_index => try e.emitSetTableOp(pc, ins.a, null, ins.b, ins.c),
            .get_index2 => {
                // R[a] = R[b][R[c]][R[aux]]
                const key2_r: u16 = @intCast(ins.aux);
                // First lookup R[b][R[c]] into (rax, rdx), then index by R[key2_r]
                try e.loadReg(ins.b, .rdi, .r8);
                const t1_ok = try e.a.label();
                try e.a.cmpRegImm32(.r8, ef.tag_table);
                try e.a.jcc(.e, t1_ok);
                try e.emitTypeFault(pc, ins.b, .r8, "attempt to index");
                e.a.bind(t1_ok);
                try e.loadReg(ins.c, .rsi, .rdx);
                try rt.call(e.a, e.xrt_lbls.rt_uarr_get);
                const t2_ok = try e.a.label();
                try e.a.cmpRegImm32(.rdx, ef.tag_table);
                try e.a.jcc(.e, t2_ok);
                try e.emitTypeFault(pc, null, .rdx, "attempt to index");
                e.a.bind(t2_ok);
                try e.a.movRegReg(.rdi, .rax);
                try e.loadReg(key2_r, .rsi, .rdx);
                try rt.call(e.a, e.xrt_lbls.rt_uarr_get);
                try e.storeReg(ins.a, .rax, .rdx);
            },
            .set_list => {
                if (ins.b == bc.all_results) return error.Unsupported;
                var si: u16 = 0;
                while (si < ins.b) : (si += 1) {
                    try e.emitArenaPtr(.rdi);
                    try e.loadRegBits(ins.c, .rsi);
                    try e.a.movRegImm64(.rdx, @as(i64, ins.aux) + @as(i64, si));
                    try e.a.movRegImm32(.rcx, ef.tag_i64);
                    try e.loadReg(ins.a + si, .r8, .r9);
                    try rt.call(e.a, e.xrt_lbls.rt_uarr_set);
                    try e.emitTableSetStatusCheck(pc);
                }
            },
            .set_index2 => {
                // R[a][R[b]][R[c]] = R[aux]
                const val_r: u16 = @intCast(ins.aux);
                try e.loadReg(ins.a, .rdi, .r8);
                const t1_ok = try e.a.label();
                try e.a.cmpRegImm32(.r8, ef.tag_table);
                try e.a.jcc(.e, t1_ok);
                try e.emitTypeFault(pc, ins.a, .r8, "attempt to index");
                e.a.bind(t1_ok);
                try e.loadReg(ins.b, .rsi, .rdx);
                try rt.call(e.a, e.xrt_lbls.rt_uarr_get);
                const t2_ok = try e.a.label();
                try e.a.cmpRegImm32(.rdx, ef.tag_table);
                try e.a.jcc(.e, t2_ok);
                try e.emitTypeFault(pc, null, .rdx, "attempt to index");
                e.a.bind(t2_ok);
                try e.a.movRegReg(.rsi, .rax);
                try e.emitArenaPtr(.rdi);
                try e.loadReg(ins.c, .rdx, .rcx);
                try e.loadReg(val_r, .r8, .r9);
                try rt.call(e.a, e.xrt_lbls.rt_uarr_set);
                try e.emitTableSetStatusCheck(pc);
            },
            .closure => {
                // Closure object in arena: [+0]=proto_id (u64), [+8]=entry_addr (u64), [+16 + 8*i]=upval_cell_ptr
                const child = p.protos[ins.b];
                var cid: u16 = 0;
                for (e.prog.protos) |pr| {
                    if (pr.proto == child) {
                        cid = pr.id;
                        break;
                    }
                }
                e.proto_needed[cid] = true;
                const nup: usize = child.upvalues.len;
                const obj_bytes: u32 = @intCast(16 + nup * 8);
                try e.emitArenaPtr(.rdi);
                try e.a.movRegImm32(.rsi, obj_bytes);
                try e.a.xorRegReg(.rdx, .rdx);
                try rt.call(e.a, e.al.alloc_zero);
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(.e, e.oom_lbl);
                try e.a.movMemImm32(.rax, 0, cid);
                try rt.address(e.a, .rcx, e.proto_labels[cid]);
                try e.a.movMemReg(.rax, 8, .rcx);
                for (child.upvalues, 0..) |uv, ui| {
                    if (uv.in_stack) {
                        const off = e.regOff(uv.index);
                        try e.a.movRegMem(.rcx, .rbp, off);
                    } else {
                        try e.a.movRegMem(.rcx, .rbp, e.cur_closure_off);
                        try e.a.movRegMem(.rcx, .rcx, 16 + @as(i32, uv.index) * 8);
                    }
                    try e.a.movMemReg(.rax, 16 + @as(i32, @intCast(ui)) * 8, .rcx);
                }
                try e.storeRegTagImm(ins.a, .rax, ef.tag_fn);
            },
            .add => try e.emitBinaryArith(pc, .add, ins.a, ins.b, null, ins.c, null),
            .sub => try e.emitBinaryArith(pc, .sub, ins.a, ins.b, null, ins.c, null),
            .mul => try e.emitBinaryArith(pc, .mul, ins.a, ins.b, null, ins.c, null),
            .div => try e.emitBinaryArith(pc, .div, ins.a, ins.b, null, ins.c, null),
            .idiv => try e.emitBinaryArith(pc, .idiv, ins.a, ins.b, null, ins.c, null),
            .mod => try e.emitBinaryArith(pc, .mod, ins.a, ins.b, null, ins.c, null),
            .pow => try e.emitBinaryArith(pc, .pow, ins.a, ins.b, null, ins.c, null),
            .add_rk => try e.emitBinaryArith(pc, .add, ins.a, ins.b, null, null, p.constants[ins.c]),
            .sub_rk => try e.emitBinaryArith(pc, .sub, ins.a, ins.b, null, null, p.constants[ins.c]),
            .mul_rk => try e.emitBinaryArith(pc, .mul, ins.a, ins.b, null, null, p.constants[ins.c]),
            .div_rk => try e.emitBinaryArith(pc, .div, ins.a, ins.b, null, null, p.constants[ins.c]),
            .idiv_rk => try e.emitBinaryArith(pc, .idiv, ins.a, ins.b, null, null, p.constants[ins.c]),
            .mod_rk => try e.emitBinaryArith(pc, .mod, ins.a, ins.b, null, null, p.constants[ins.c]),
            .pow_rk => try e.emitBinaryArith(pc, .pow, ins.a, ins.b, null, null, p.constants[ins.c]),
            .add_kr => try e.emitBinaryArith(pc, .add, ins.a, null, p.constants[ins.c], ins.b, null),
            .sub_kr => try e.emitBinaryArith(pc, .sub, ins.a, null, p.constants[ins.c], ins.b, null),
            .mul_kr => try e.emitBinaryArith(pc, .mul, ins.a, null, p.constants[ins.c], ins.b, null),
            .div_kr => try e.emitBinaryArith(pc, .div, ins.a, null, p.constants[ins.c], ins.b, null),
            .idiv_kr => try e.emitBinaryArith(pc, .idiv, ins.a, null, p.constants[ins.c], ins.b, null),
            .mod_kr => try e.emitBinaryArith(pc, .mod, ins.a, null, p.constants[ins.c], ins.b, null),
            .pow_kr => try e.emitBinaryArith(pc, .pow, ins.a, null, p.constants[ins.c], ins.b, null),
            .band => try e.emitBitwise(pc, .band, ins.a, ins.b, ins.c, null),
            .bor => try e.emitBitwise(pc, .bor, ins.a, ins.b, ins.c, null),
            .bxor => try e.emitBitwise(pc, .bxor, ins.a, ins.b, ins.c, null),
            .shl => try e.emitBitwise(pc, .shl, ins.a, ins.b, ins.c, null),
            .shr => try e.emitBitwise(pc, .shr, ins.a, ins.b, ins.c, null),
            .sar => try e.emitBitwise(pc, .sar, ins.a, ins.b, ins.c, null),
            .band_rk => try e.emitBitwise(pc, .band, ins.a, ins.b, null, p.constants[ins.c]),
            .bor_rk => try e.emitBitwise(pc, .bor, ins.a, ins.b, null, p.constants[ins.c]),
            .bxor_rk => try e.emitBitwise(pc, .bxor, ins.a, ins.b, null, p.constants[ins.c]),
            .shl_rk => try e.emitBitwise(pc, .shl, ins.a, ins.b, null, p.constants[ins.c]),
            .shr_rk => try e.emitBitwise(pc, .shr, ins.a, ins.b, null, p.constants[ins.c]),
            .neg => {
                const bt = e.regTagsAt(pc, ins.b);
                if (bt == ef.m_i64) {
                    try e.loadRegBits(ins.b, .rax);
                    try e.a.negReg(.rax);
                    try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                } else if (bt == ef.m_f64) {
                    try e.loadRegBits(ins.b, .rax);
                    try e.a.movRegImm64(.rcx, @bitCast(@as(u64, 0x8000_0000_0000_0000)));
                    try e.a.xorRegReg(.rax, .rcx);
                    try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
                } else {
                    const is_f = try e.a.label();
                    const is_bad = try e.a.label();
                    const done = try e.a.label();
                    try e.loadReg(ins.b, .rax, .rdx);
                    try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                    try e.a.jcc(.ne, is_f);
                    try e.a.negReg(.rax);
                    try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                    try e.a.jmp(done);
                    e.a.bind(is_f);
                    try e.a.cmpRegImm32(.rdx, ef.tag_f64);
                    try e.a.jcc(.ne, is_bad);
                    try e.a.movRegImm64(.rcx, @bitCast(@as(u64, 0x8000_0000_0000_0000)));
                    try e.a.xorRegReg(.rax, .rcx);
                    try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
                    try e.a.jmp(done);
                    e.a.bind(is_bad);
                    try e.emitTypeFault(pc, null, .rdx, "attempt to perform arithmetic on");
                    e.a.bind(done);
                }
            },
            .bnot => {
                const check_f = try e.a.label();
                const val_ok = try e.a.label();
                const is_bad = try e.a.label();
                const done = try e.a.label();
                try e.loadReg(ins.b, .rax, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                try e.a.jcc(.ne, check_f);
                e.a.bind(val_ok);
                try e.a.movRegImm64(.rcx, @bitCast(@as(i64, -1)));
                try e.a.xorRegReg(.rax, .rcx);
                try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                try e.a.jmp(done);
                e.a.bind(check_f);
                const no_int = try e.emitSimpleFault(pc, "number has no integer representation");
                try e.emitBitwiseF64ToInt(.rax, .rdx, val_ok, no_int, is_bad);
                e.a.bind(is_bad);
                try e.emitTypeFault(pc, null, .rdx, "attempt to perform bitwise operation on");
                e.a.bind(done);
            },
            .not => {
                // falsy iff tag == nil or (tag == bool and bits == 0)
                const is_true = try e.a.label();
                const done = try e.a.label();
                try e.loadReg(ins.b, .rax, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_nil);
                try e.a.jcc(.e, is_true);
                try e.a.cmpRegImm32(.rdx, ef.tag_bool);
                const is_false = try e.a.label();
                try e.a.jcc(.ne, is_false);
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(.e, is_true);
                e.a.bind(is_false);
                try e.storeRegImm(ins.a, 0, ef.tag_bool);
                try e.a.jmp(done);
                e.a.bind(is_true);
                try e.storeRegImm(ins.a, 1, ef.tag_bool);
                e.a.bind(done);
            },
            .len => {
                const is_str = try e.a.label();
                const is_bad = try e.a.label();
                const done = try e.a.label();
                try e.loadReg(ins.b, .rdi, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_table);
                try e.a.jcc(.ne, is_str);
                try rt.call(e.a, e.xrt_lbls.rt_uarr_len);
                try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                try e.a.jmp(done);
                e.a.bind(is_str);
                try e.a.cmpRegImm32(.rdx, ef.tag_str);
                try e.a.jcc(.ne, is_bad);
                try rt.call(e.a, e.xrt_lbls.rt_str_span);
                // Mahina `#s` counts UTF-8 codepoints: non-continuation bytes `(b & 0xC0) != 0x80`.
                const uloop = try e.a.label();
                const ucont = try e.a.label();
                const udone = try e.a.label();
                try e.a.xorRegReg(.rax, .rax);
                try e.a.xorRegReg(.rcx, .rcx);
                e.a.bind(uloop);
                try e.a.cmpRegReg(.rcx, .rdx);
                try e.a.jcc(.ae, udone);
                try e.a.loadRegMemSib(.r8, .rsi, .rcx, 1, false, 0);
                try e.a.andRegImm32(.r8, 0xc0);
                try e.a.cmpRegImm32(.r8, 0x80);
                try e.a.jcc(.e, ucont);
                try e.a.incReg(.rax);
                e.a.bind(ucont);
                try e.a.incReg(.rcx);
                try e.a.jmp(uloop);
                e.a.bind(udone);
                try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                try e.a.jmp(done);
                e.a.bind(is_bad);
                try e.emitTypeFault(pc, null, .rdx, "attempt to get length of");
                e.a.bind(done);
            },
            .eq, .ne, .lt, .le, .gt, .ge => {
                const op: CmpOp = switch (ins.op) {
                    .eq => .eq,
                    .ne => .ne,
                    .lt => .lt,
                    .le => .le,
                    .gt => .gt,
                    .ge => .ge,
                    else => unreachable,
                };
                try e.emitCompareResult(pc, op, ins.b, ins.c, null);
                try e.storeRegTagImm(ins.a, .rax, ef.tag_bool);
            },
            .eq_p, .ne_p => {
                const prim: Value = switch (ins.c) {
                    0 => Value.nil(),
                    1 => Value.boolean(false),
                    2 => Value.boolean(true),
                    else => Value.nil(),
                };
                try e.emitCompareResult(pc, if (ins.op == .eq_p) .eq else .ne, ins.b, null, prim);
                try e.storeRegTagImm(ins.a, .rax, ef.tag_bool);
            },
            .eq_s, .ne_s, .eq_n, .ne_n => {
                const op: CmpOp = if (ins.op == .eq_s or ins.op == .eq_n) .eq else .ne;
                try e.emitCompareResult(pc, op, ins.b, null, p.constants[ins.c]);
                try e.storeRegTagImm(ins.a, .rax, ef.tag_bool);
            },
            .jmp => {
                const target = cfg.jumpTarget(ins, pc);
                try e.a.jmp(e.cur_pc_labels[target]);
            },
            .jmp_if_false, .jmp_if_true => {
                const target = cfg.jumpTarget(ins, pc);
                const on_true = (ins.op == .jmp_if_true);
                try e.loadReg(ins.a, .rax, .rdx);
                if (on_true) {
                    const not_t = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, ef.tag_nil);
                    try e.a.jcc(.e, not_t);
                    try e.a.cmpRegImm32(.rdx, ef.tag_bool);
                    try e.a.jcc(.ne, e.cur_pc_labels[target]);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.ne, e.cur_pc_labels[target]);
                    e.a.bind(not_t);
                } else {
                    const is_t = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, ef.tag_nil);
                    try e.a.jcc(.e, e.cur_pc_labels[target]);
                    try e.a.cmpRegImm32(.rdx, ef.tag_bool);
                    try e.a.jcc(.ne, is_t);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.cur_pc_labels[target]);
                    e.a.bind(is_t);
                }
            },
            .jmp_if_not_nil => {
                const target = cfg.jumpTarget(ins, pc);
                try e.loadRegTag(ins.a, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_nil);
                try e.a.jcc(.ne, e.cur_pc_labels[target]);
            },
            .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                const target = cfg.jumpTarget(ins, pc);
                const on_true = (ins.a & 1) != 0;
                const op: CmpOp = switch (ins.op) {
                    .jlt, .jlt_k => .lt,
                    .jle, .jle_k => .le,
                    .jgt, .jgt_k => .gt,
                    .jge, .jge_k => .ge,
                    else => .eq,
                };
                switch (ins.op) {
                    .jlt, .jle, .jgt, .jge, .jeq => try e.emitCompareResult(pc, op, ins.b, ins.c, null),
                    .jeq_p => {
                        const prim: Value = switch (ins.c) {
                            0 => Value.nil(),
                            1 => Value.boolean(false),
                            2 => Value.boolean(true),
                            else => Value.nil(),
                        };
                        try e.emitCompareResult(pc, .eq, ins.b, null, prim);
                    },
                    else => try e.emitCompareResult(pc, op, ins.b, null, p.constants[ins.c]),
                }
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(if (on_true) .ne else .e, e.cur_pc_labels[target]);
            },
            .for_prep => try e.emitForPrep(ins, pc),
            .for_loop => try e.emitForLoop(ins, pc),
            .loop => {},
            .call => try e.emitCall(ins, pc),
            .ret => {
                var static_n_ret: ?u16 = null;
                var dyn_prefix: u16 = 0;
                if (ins.b != bc.all_results) {
                    static_n_ret = ins.b;
                } else {
                    if (pc == 0) return error.Unsupported;
                    const prev = e.cur_pi.proto.code[pc - 1];
                    if (prev.op != .call or prev.c != bc.all_results or prev.a < ins.a) return error.Unsupported;
                    dyn_prefix = prev.a - ins.a;
                    const pb = e.cur_pi.pc_builtin[pc - 1];
                    if (pb != .none) {
                        const br: u16 = switch (pb) {
                            .print_fn, .io_write, .error_fn => 0,
                            else => 1,
                        };
                        static_n_ret = dyn_prefix + br;
                    } else {
                        const pm = e.cur_pi.pc_call_fns[pc - 1];
                        if (pm != 0) {
                            var cnt: ?u16 = null;
                            var all_same = true;
                            var m = pm;
                            while (m != 0) {
                                const pid: usize = @ctz(m);
                                if (e.prog.protos[pid].exactRetCount()) |mr| {
                                    if (cnt) |c| {
                                        if (c != mr) all_same = false;
                                    } else cnt = mr;
                                } else {
                                    all_same = false;
                                }
                                m &= m - 1;
                            }
                            if (all_same and cnt != null) {
                                static_n_ret = dyn_prefix + cnt.?;
                            }
                        }
                    }
                }
                if (e.inline_ctx) |ictx| {
                    // Return from an inlined callee directly into caller's destination slots!
                    var ri: u16 = 0;
                    while (ri < ictx.n_want) : (ri += 1) {
                        const cr: u16 = if (ri == 0 and ictx.single_ret_target != null) ictx.single_ret_target.? else (ictx.dst_base + ri);
                        const dst_off = ictx.caller_reg_base - @as(i32, cr) * 16;
                        if (static_n_ret) |n_ret| {
                            if (ri < n_ret) {
                                try e.loadReg(ins.a + ri, .rax, .rdx);
                            } else {
                                try e.a.xorRegReg(.rax, .rax);
                                try e.a.movRegImm32(.rdx, ef.tag_nil);
                            }
                        } else if (ri < dyn_prefix) {
                            try e.loadReg(ins.a + ri, .rax, .rdx);
                        } else {
                            // Dynamic variable-arity `ret all_results`: slot `(ri - dyn_prefix)` lives in `[r12 + spill_off]`!
                            const nil_dr = try e.a.label();
                            const done_dr = try e.a.label();
                            try e.a.movRegMem32(.rcx, .r12, ret_cnt_off);
                            try e.a.cmpRegImm32(.rcx, ri - dyn_prefix);
                            try e.a.jcc(.be, nil_dr);
                            try e.a.movRegMem(.rax, .r12, spill_off + @as(i32, ri - dyn_prefix) * 16);
                            try e.a.movRegMem(.rdx, .r12, spill_off + @as(i32, ri - dyn_prefix) * 16 + 8);
                            try e.a.jmp(done_dr);
                            e.a.bind(nil_dr);
                            try e.a.xorRegReg(.rax, .rax);
                            try e.a.movRegImm32(.rdx, ef.tag_nil);
                            e.a.bind(done_dr);
                        }
                        e.prev_rax_reg = null;
                        e.prev_rax_tag = 0;
                        if (ri == 0 and ictx.caller_skip_spill) continue;
                        if (e.inline_depth == 1) {
                            if (e.cur_active_loop) |al_lp| {
                                if (al_lp.findPin(cr)) |gp| {
                                    try e.a.movRegReg(gp, .rax);
                                    continue;
                                }
                                if (al_lp.findFpPin(cr)) |pxmm| {
                                    try e.a.movqXmmReg(pxmm, .rax);
                                    continue;
                                }
                            }
                            if (e.findFuncPin(cr)) |fpin| {
                                try e.a.movRegReg(fpin.gp, .rax);
                                continue;
                            }
                        }
                        if (cr < ictx.caller_pi.is_captured.len and ictx.caller_pi.is_captured[cr]) {
                            try e.a.movRegMem(.rcx, .rbp, dst_off);
                            try e.a.movMemReg(.rcx, 0, .rax);
                            try e.a.movMemReg(.rcx, 8, .rdx);
                        } else {
                            try e.a.movMemReg(.rbp, dst_off, .rax);
                            if (singleStaticTag(ictx.caller_pi, cr) == null) {
                                try e.a.movMemReg(.rbp, dst_off + 8, .rdx);
                            }
                        }
                    }
                    if (pc + 1 != ictx.eff_len) try e.a.jmp(ictx.ret_lbl);
                } else if (static_n_ret) |n_ret| {
                    const actual_ret: u16 = @min(n_ret, @as(u16, spill_slots));
                    try e.a.movMemImm32(.r12, ret_cnt_off, actual_ret);
                    var ri: u16 = 0;
                    while (ri < actual_ret) : (ri += 1) {
                        try e.loadReg(ins.a + ri, .rax, .rdx);
                        e.prev_rax_reg = null;
                        e.prev_rax_tag = 0;
                        try e.a.movMemReg(.r12, spill_off + @as(i32, ri) * 16, .rax);
                        try e.a.movMemReg(.r12, spill_off + @as(i32, ri) * 16 + 8, .rdx);
                    }
                    try e.a.jmp(e.cur_ret_lbl);
                } else {
                    // Dynamic variable-arity `return a1, ..., f(...)`!
                    // Preceding `call(..., all_results)` ALREADY left its `r_prev = [r12 + ret_cnt_off]`
                    // results in `[r12 + spill_off ..]`! Shift up by `dyn_prefix` if `dyn_prefix > 0`.
                    if (dyn_prefix > 0) {
                        try e.a.movRegMem32(.rcx, .r12, ret_cnt_off);
                        // Clamp rcx to spill_slots - dyn_prefix
                        const max_tail: i32 = @as(i32, spill_slots) - @as(i32, dyn_prefix);
                        const no_clamp = try e.a.label();
                        try e.a.cmpRegImm32(.rcx, max_tail);
                        try e.a.jcc(.le, no_clamp);
                        try e.a.movRegImm32(.rcx, @intCast(max_tail));
                        e.a.bind(no_clamp);
                        // Shift tail down-to-0 so overlap is safe
                        try e.a.movRegReg(.r8, .rcx);
                        const sh_loop = try e.a.label();
                        const sh_done = try e.a.label();
                        e.a.bind(sh_loop);
                        try alloc.testRegReg(e.a, .r8, .r8);
                        try e.a.jcc(.le, sh_done);
                        try e.a.subRegImm32(.r8, 1);
                        try e.a.movRegReg(.r9, .r8);
                        try e.a.shlRegImm8(.r9, 4);
                        try e.a.addRegReg(.r9, .r12);
                        try e.a.movRegMem(.rax, .r9, spill_off);
                        try e.a.movRegMem(.rdx, .r9, spill_off + 8);
                        try e.a.movMemReg(.r9, spill_off + @as(i32, dyn_prefix) * 16, .rax);
                        try e.a.movMemReg(.r9, spill_off + @as(i32, dyn_prefix) * 16 + 8, .rdx);
                        try e.a.jmp(sh_loop);
                        e.a.bind(sh_done);
                        try e.a.addRegImm32(.rcx, dyn_prefix);
                        try e.a.movMemReg32(.r12, ret_cnt_off, .rcx);
                        var ri: u16 = 0;
                        while (ri < dyn_prefix) : (ri += 1) {
                            try e.loadReg(ins.a + ri, .rax, .rdx);
                            e.prev_rax_reg = null;
                            e.prev_rax_tag = 0;
                            try e.a.movMemReg(.r12, spill_off + @as(i32, ri) * 16, .rax);
                            try e.a.movMemReg(.r12, spill_off + @as(i32, ri) * 16 + 8, .rdx);
                        }
                    }
                    try e.a.jmp(e.cur_ret_lbl);
                }
            },
            .halt => try e.a.jmp(e.finish),
            else => return error.Unsupported,
        }
        if (out_idx_range != .none and ins.a < e.bb_idx_range.len and !(ins.a < e.cur_pi.is_captured.len and e.cur_pi.is_captured[ins.a])) {
            e.bb_idx_range[ins.a] = out_idx_range;
            e.bb_fwd_active = true;
        }
        if (e.dom_active and pc < e.dom_first_ctrl and ins.a < 256 and !e.dom_post_ctrl[ins.a] and !(ins.a < e.cur_pi.is_captured.len and e.cur_pi.is_captured[ins.a])) {
            e.dom_idx_range[ins.a] = e.bb_idx_range[ins.a];
            e.dom_known_tag[ins.a] = e.bb_known_tag[ins.a];
            e.dom_const_i64[ins.a] = e.bb_const_i64[ins.a];
        }
    }

    // -----------------------------------------------------------------------
    // Numeric `for_prep` / `for_loop` (hooks G1/G2a/G3 AVX2 + G4 ScalarLoop!)
    // -----------------------------------------------------------------------
    fn emitForPrep(e: *Emitter, ins: bc.Instr, pc: usize) !void {
        const target = cfg.jumpTarget(ins, pc);
        const exit_pc = target + 1;
        const f_init = try e.emitSimpleFault(pc, "'for' initial value must be a number");
        const f_lim = try e.emitSimpleFault(pc, "'for' limit must be a number");
        const f_step = try e.emitSimpleFault(pc, "'for' step must be a number");
        const f_zero = try e.emitSimpleFault(pc, "'for' step is zero");

        const float_prep = try e.a.label();
        const check_i64 = try e.a.label();
        const enter_body = try e.a.label();

        try e.loadReg(ins.a, .rax, .r8);
        const i_ok = try e.a.label();
        try e.a.cmpRegImm32(.r8, ef.tag_i64);
        try e.a.jcc(.e, i_ok);
        try e.a.cmpRegImm32(.r8, ef.tag_f64);
        try e.a.jcc(.ne, f_init);
        e.a.bind(i_ok);

        try e.loadReg(ins.a + 1, .rcx, .r9);
        const l_ok = try e.a.label();
        try e.a.cmpRegImm32(.r9, ef.tag_i64);
        try e.a.jcc(.e, l_ok);
        try e.a.cmpRegImm32(.r9, ef.tag_f64);
        try e.a.jcc(.ne, f_lim);
        e.a.bind(l_ok);

        try e.loadReg(ins.a + 2, .rdx, .r10);
        const s_ok = try e.a.label();
        try e.a.cmpRegImm32(.r10, ef.tag_i64);
        try e.a.jcc(.e, s_ok);
        try e.a.cmpRegImm32(.r10, ef.tag_f64);
        try e.a.jcc(.ne, f_step);
        e.a.bind(s_ok);

        try e.a.cmpRegImm32(.r8, ef.tag_i64);
        try e.a.jcc(.ne, float_prep);
        try e.a.cmpRegImm32(.r10, ef.tag_i64);
        try e.a.jcc(.ne, float_prep);
        try e.a.cmpRegImm32(.r9, ef.tag_i64);
        try e.a.jcc(.e, check_i64);

        // init=i64, step=i64, limit=f64 (exact Lua 5.4 / Mahina float-limit normalization)
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.e, f_zero);
        try e.a.movqXmmReg(x.xmm1, .rcx);
        try e.a.ucomisdRegReg(x.xmm1, x.xmm1);
        try e.a.jcc(.p, e.cur_pc_labels[exit_pc]);
        try e.a.movRegImm64(.r11, 0x43e0_0000_0000_0000);
        try e.a.movqXmmReg(x.xmm2, .r11);
        try e.a.movRegImm64(.r11, @bitCast(@as(u64, 0xc3e0_0000_0000_0000)));
        try e.a.movqXmmReg(x.xmm3, .r11);
        const flim_neg = try e.a.label();
        const flim_store = try e.a.label();
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.s, flim_neg);
        const flim_asc_in = try e.a.label();
        try e.a.ucomisdRegReg(x.xmm1, x.xmm2);
        try e.a.jcc(.b, flim_asc_in);
        try e.a.movRegImm64(.rcx, 0x7fff_ffff_ffff_ffff);
        try e.a.jmp(flim_store);
        e.a.bind(flim_asc_in);
        try e.a.ucomisdRegReg(x.xmm1, x.xmm3);
        try e.a.jcc(.b, e.cur_pc_labels[exit_pc]);
        try e.a.cvttsd2siRegReg(.rcx, x.xmm1);
        try e.a.cvtsi2sdRegReg(x.xmm3, .rcx);
        try e.a.ucomisdRegReg(x.xmm3, x.xmm1);
        try e.a.jcc(.be, flim_store);
        try e.a.subRegImm32(.rcx, 1);
        try e.a.jmp(flim_store);

        e.a.bind(flim_neg);
        const flim_desc_in = try e.a.label();
        try e.a.ucomisdRegReg(x.xmm1, x.xmm3);
        try e.a.jcc(.ae, flim_desc_in);
        try e.a.movRegImm64(.rcx, @bitCast(@as(i64, std.math.minInt(i64))));
        try e.a.jmp(flim_store);
        e.a.bind(flim_desc_in);
        try e.a.ucomisdRegReg(x.xmm1, x.xmm2);
        try e.a.jcc(.ae, e.cur_pc_labels[exit_pc]);
        try e.a.cvttsd2siRegReg(.rcx, x.xmm1);
        try e.a.cvtsi2sdRegReg(x.xmm3, .rcx);
        try e.a.ucomisdRegReg(x.xmm3, x.xmm1);
        try e.a.jcc(.ae, flim_store);
        try e.a.addRegImm32(.rcx, 1);

        e.a.bind(flim_store);
        try e.storeRegTagImm(ins.a + 1, .rcx, ef.tag_i64);

        e.a.bind(check_i64);
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.e, f_zero);
        const neg_step = try e.a.label();
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.s, neg_step);
        try e.a.cmpRegReg(.rax, .rcx);
        try e.a.jcc(.g, e.cur_pc_labels[exit_pc]);
        try e.storeRegTagImm(ins.a + 3, .rax, ef.tag_i64);
        try e.a.jmp(enter_body);

        e.a.bind(neg_step);
        try e.a.cmpRegReg(.rax, .rcx);
        try e.a.jcc(.l, e.cur_pc_labels[exit_pc]);
        try e.storeRegTagImm(ins.a + 3, .rax, ef.tag_i64);
        try e.a.jmp(enter_body);

        // Float numeric-for normalization
        e.a.bind(float_prep);
        const fi_f = try e.a.label();
        const fi_done = try e.a.label();
        try e.a.cmpRegImm32(.r8, ef.tag_f64);
        try e.a.jcc(.e, fi_f);
        try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
        try e.a.jmp(fi_done);
        e.a.bind(fi_f);
        try e.a.movqXmmReg(x.xmm0, .rax);
        e.a.bind(fi_done);

        const fl_f = try e.a.label();
        const fl_done = try e.a.label();
        try e.a.cmpRegImm32(.r9, ef.tag_f64);
        try e.a.jcc(.e, fl_f);
        try e.a.cvtsi2sdRegReg(x.xmm1, .rcx);
        try e.a.jmp(fl_done);
        e.a.bind(fl_f);
        try e.a.movqXmmReg(x.xmm1, .rcx);
        e.a.bind(fl_done);

        const fs_f = try e.a.label();
        const fs_done = try e.a.label();
        try e.a.cmpRegImm32(.r10, ef.tag_f64);
        try e.a.jcc(.e, fs_f);
        try e.a.cvtsi2sdRegReg(x.xmm2, .rdx);
        try e.a.jmp(fs_done);
        e.a.bind(fs_f);
        try e.a.movqXmmReg(x.xmm2, .rdx);
        e.a.bind(fs_done);

        try e.a.xorpdRegReg(x.xmm3, x.xmm3);
        try e.a.ucomisdRegReg(x.xmm2, x.xmm3);
        try e.a.jcc(.p, e.cur_pc_labels[exit_pc]);
        try e.a.jcc(.e, f_zero);

        const f_neg = try e.a.label();
        const f_enter = try e.a.label();
        try e.a.jcc(.b, f_neg);
        try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
        try e.a.jcc(.p, e.cur_pc_labels[exit_pc]);
        try e.a.jcc(.a, e.cur_pc_labels[exit_pc]);
        try e.a.jmp(f_enter);
        e.a.bind(f_neg);
        try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
        try e.a.jcc(.p, e.cur_pc_labels[exit_pc]);
        try e.a.jcc(.b, e.cur_pc_labels[exit_pc]);

        e.a.bind(f_enter);
        try e.a.movqRegXmm(.rax, x.xmm0);
        try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
        try e.storeRegTagImm(ins.a + 3, .rax, ef.tag_f64);
        try e.a.movqRegXmm(.rcx, x.xmm1);
        try e.storeRegTagImm(ins.a + 1, .rcx, ef.tag_f64);
        try e.a.movqRegXmm(.rdx, x.xmm2);
        try e.storeRegTagImm(ins.a + 2, .rdx, ef.tag_f64);

        e.a.bind(enter_body);
        // Hook 1: Phase 3 AVX2 `VecLoopPlan` (G1, G2a, G3)!
        if (e.inline_depth == 0) {
            if (e.plans.findVec(e.cur_pi.id, @intCast(pc))) |vp| {
                const scalar_body_lbl = try e.a.label();
                const fa = vec.FrameAccess{
                    .prog = e.prog,
                    .pi = e.cur_pi,
                    .reg_base = e.cur_reg_base,
                    .arena_off = arena_off,
                    .vec_base = vec_scratch_off,
                    .al = e.al,
                    .t = e.t,
                    .vrt = e.vrt,
                    .xrt_lbls = e.xrt_lbls,
                    .oom_lbl = e.oom_lbl,
                };
                try vec.emitVecLoop(e.a, fa, vp, scalar_body_lbl, e.cur_pc_labels[exit_pc]);
                e.a.bind(scalar_body_lbl);
            }
            // Hook 2: Phase 3 `ScalarLoopPlan` (G2b hoisted/cached div + G4 cross-call hoisting + callee-saved pinning)!
            for (e.cur_pi.loops, 0..) |lp, li| {
                if (lp.header_pc == pc) {
                    if (e.tryBuildActiveLoop(li)) |al_lp_init| {
                        var al_lp = al_lp_init;
                        if (al_lp.has_ver_loop) al_lp.slow_loop_lbl = try e.a.label();
                        try e.emitActiveLoopEnter(al_lp);
                        e.cur_active_loop = al_lp;
                        e.loop_inline_ops = 0;
                        if (al_lp.has_ver_loop) {
                            // Preheader guards: verify every versioned array's runtime mode and proved bounds once!
                            for (al_lp.sp.hoisted_arrs[0..al_lp.sp.hoisted_arr_count]) |ha| {
                                if (ha.ver_mode == 0) continue;
                                const aoff = hoisted_arrs_off + @as(i32, ha.slot_idx) * 32;
                                try e.a.cmpQwordMemImm8(.r12, aoff + 24, @intCast(ha.ver_mode));
                                try e.a.jcc(.ne, al_lp.slow_loop_lbl);
                            }
                            for (al_lp.sp.ver_checks[0..al_lp.sp.ver_check_count]) |vc| {
                                const ha = al_lp.sp.hoisted_arrs[vc.arr_slot];
                                if (ha.ver_mode == 0) continue;
                                const aoff = hoisted_arrs_off + @as(i32, vc.arr_slot) * 32;
                                switch (vc.range) {
                                    .iv_offset => |d| {
                                        const gp = al_lp.findPin(al_lp.for_base).?;
                                        if (lp.const_step) |cs| {
                                            if (cs > 0) {
                                                try e.a.movRegReg(.rax, gp);
                                                try e.a.movRegMem(.rcx, .rbp, e.regOff(al_lp.for_base + 1));
                                            } else {
                                                try e.a.movRegMem(.rax, .rbp, e.regOff(al_lp.for_base + 1));
                                                try e.a.movRegReg(.rcx, gp);
                                            }
                                        } else {
                                            const step_pos = try e.a.label();
                                            try e.a.movRegReg(.rax, gp);
                                            try e.a.movRegMem(.rcx, .rbp, e.regOff(al_lp.for_base + 1));
                                            try e.a.movRegMem(.rdx, .rbp, e.regOff(al_lp.for_base + 2));
                                            try alloc.testRegReg(e.a, .rdx, .rdx);
                                            try e.a.jcc(.ns, step_pos);
                                            try e.a.movRegReg(.r8, .rax);
                                            try e.a.movRegReg(.rax, .rcx);
                                            try e.a.movRegReg(.rcx, .r8);
                                            e.a.bind(step_pos);
                                        }
                                        // Lower bound: lo >= 1 - d
                                        const min_lo: i64 = 1 - @as(i64, d);
                                        try e.a.movRegImm32Sx(.r8, @intCast(min_lo));
                                        try e.a.cmpRegReg(.rax, .r8);
                                        try e.a.jcc(.l, al_lp.slow_loop_lbl);
                                        // Upper bound: hi <= bound - d (bound = len for mode 1/2, cap - 1 for mode 3)
                                        try e.a.movRegMem(.rdx, .r12, aoff + 8);
                                        if (ha.ver_mode == 3) try e.a.subRegImm32(.rdx, 1);
                                        if (d > 0) {
                                            try e.a.subRegImm32(.rdx, d);
                                        } else if (d < 0) {
                                            try e.a.addRegImm32(.rdx, -d);
                                        }
                                        try e.a.cmpRegReg(.rcx, .rdx);
                                        try e.a.jcc(.g, al_lp.slow_loop_lbl);
                                    },
                                    .one_to_bound => |bs| {
                                        switch (bs) {
                                            .const_val => |cv| {
                                                if (cv < 1) {
                                                    try e.a.jmp(al_lp.slow_loop_lbl);
                                                    continue;
                                                }
                                                if (cv <= std.math.maxInt(u32)) {
                                                    try e.a.movRegImm32(.rdx, @intCast(cv));
                                                } else {
                                                    try e.a.movRegImm64(.rdx, @bitCast(cv));
                                                }
                                            },
                                            .hoisted_field => |fslot| {
                                                const foff = hoisted_fields_off + @as(i32, fslot) * 24;
                                                try e.a.cmpDwordMemImm(.r12, foff + 16, 0);
                                                try e.a.jcc(.e, al_lp.slow_loop_lbl);
                                                try e.a.cmpQwordMemImm8(.r12, foff + 8, ef.tag_i64);
                                                try e.a.jcc(.ne, al_lp.slow_loop_lbl);
                                                try e.a.movRegMem(.rdx, .r12, foff);
                                            },
                                            .inv_reg => |ir| {
                                                try e.loadReg(ir, .rdx, .r8);
                                                try e.a.cmpRegImm32(.r8, ef.tag_i64);
                                                try e.a.jcc(.ne, al_lp.slow_loop_lbl);
                                            },
                                        }
                                        try e.a.cmpRegImm32(.rdx, 1);
                                        try e.a.jcc(.l, al_lp.slow_loop_lbl);
                                        try e.a.cmpRegMem(.rdx, .r12, aoff + 8);
                                        try e.a.jcc(if (ha.ver_mode == 3) .ge else .g, al_lp.slow_loop_lbl);
                                    },
                                    .const_idx => |cv| {
                                        if (cv < 1) {
                                            try e.a.jmp(al_lp.slow_loop_lbl);
                                            continue;
                                        }
                                        if (cv <= std.math.maxInt(u32)) {
                                            try e.a.movRegImm32(.rdx, @intCast(cv));
                                        } else {
                                            try e.a.movRegImm64(.rdx, @bitCast(cv));
                                        }
                                        try e.a.cmpRegMem(.rdx, .r12, aoff + 8);
                                        try e.a.jcc(if (ha.ver_mode == 3) .ge else .g, al_lp.slow_loop_lbl);
                                    },
                                    .none, .mod_zero_based => {},
                                }
                            }
                            for (al_lp.buf_gp, 0..) |opt_bgp, si| {
                                if (opt_bgp) |bgp| {
                                    const aoff = hoisted_arrs_off + @as(i32, @intCast(si)) * 32;
                                    try e.a.movRegMem(bgp, .r12, aoff + 0);
                                }
                            }
                            e.in_fast_version = true;
                        }
                    }
                    break;
                }
            }
        }
    }

    fn emitPinnedForBackedge(e: *Emitter, al_lp: ActiveLoop, ins: bc.Instr, target_lbl: L, done_lp: L) !void {
        const gp = al_lp.findPin(ins.a).?;
        const lp = e.cur_pi.loops[al_lp.sp.loop_idx];
        if (lp.const_step) |cs| {
            if (cs == 1) {
                try e.a.cmpRegMem(gp, .rbp, e.regOff(ins.a + 1));
                try e.a.jcc(.e, done_lp);
                try e.a.incReg(gp);
                if (!al_lp.share_for_var) try e.storeRegTagImm(ins.a + 3, gp, ef.tag_i64);
                try e.a.jmp(target_lbl);
            } else if (cs == -1) {
                try e.a.cmpRegMem(gp, .rbp, e.regOff(ins.a + 1));
                try e.a.jcc(.e, done_lp);
                try e.a.subRegImm32(gp, 1);
                if (!al_lp.share_for_var) try e.storeRegTagImm(ins.a + 3, gp, ef.tag_i64);
                try e.a.jmp(target_lbl);
            } else {
                try e.loadRegBits(ins.a + 1, .rcx);
                try e.a.movRegImm64(.rdx, cs);
                try e.a.subRegReg(.rcx, .rdx);
                try e.a.cmpRegReg(gp, .rcx);
                try e.a.jcc(if (cs > 0) .g else .l, done_lp);
                try e.a.addRegReg(gp, .rdx);
                if (!al_lp.share_for_var) try e.storeRegTagImm(ins.a + 3, gp, ef.tag_i64);
                try e.a.jmp(target_lbl);
            }
        } else {
            const neg_s = try e.a.label();
            try e.loadRegBits(ins.a + 1, .rcx);
            try e.loadRegBits(ins.a + 2, .rdx);
            try alloc.testRegReg(e.a, .rdx, .rdx);
            try e.a.jcc(.s, neg_s);
            try e.a.subRegReg(.rcx, .rdx);
            try e.a.cmpRegReg(gp, .rcx);
            try e.a.jcc(.g, done_lp);
            try e.a.addRegReg(gp, .rdx);
            if (!al_lp.share_for_var) try e.storeRegTagImm(ins.a + 3, gp, ef.tag_i64);
            try e.a.jmp(target_lbl);

            e.a.bind(neg_s);
            try e.a.subRegReg(.rcx, .rdx);
            try e.a.cmpRegReg(gp, .rcx);
            try e.a.jcc(.l, done_lp);
            try e.a.addRegReg(gp, .rdx);
            if (!al_lp.share_for_var) try e.storeRegTagImm(ins.a + 3, gp, ef.tag_i64);
            try e.a.jmp(target_lbl);
        }
    }

    fn emitForLoop(e: *Emitter, ins: bc.Instr, pc: usize) !void {
        const target = cfg.jumpTarget(ins, pc);

        // Fast unboxed pinned-loop back-edge when active!
        if (e.inline_depth == 0) {
            if (e.cur_active_loop) |al_lp| {
                if (al_lp.sp.end_pc == pc) {
                    const has_pinned_for = (al_lp.findPin(ins.a) != null);
                    if (has_pinned_for) {
                        const done_lp = try e.a.label();
                        try e.emitPinnedForBackedge(al_lp, ins, e.cur_pc_labels[target], done_lp);

                        if (e.in_fast_version) {
                            // Emit the full general fallback loop (exact parity when preheader check fails!)
                            e.a.bind(al_lp.slow_loop_lbl);
                            e.in_fast_version = false;
                            e.prev_rax_reg = null;
                            e.prev_rax_tag = 0;
                            e.prev_rdx_tag = false;
                            e.next_rax_reg = null;
                            e.next_rax_tag = 0;
                            e.next_rdx_tag = false;
                            e.clearBbForward();
                            e.loop_inline_ops = 0;

                            const lp = e.cur_pi.loops[al_lp.sp.loop_idx];
                            const p = e.cur_pi.proto;
                            const body_len = lp.end_pc - lp.body_start + 1;
                            const saved_lbls = try e.mem.alloc(L, body_len);
                            defer e.mem.free(saved_lbls);
                            for (0..body_len) |bi| {
                                saved_lbls[bi] = e.cur_pc_labels[lp.body_start + bi];
                                e.cur_pc_labels[lp.body_start + bi] = try e.a.label();
                            }
                            const saved_exit = e.cur_pc_labels[lp.end_pc + 1];
                            e.cur_pc_labels[lp.end_pc + 1] = done_lp;

                            var spc: usize = lp.body_start;
                            while (spc < lp.end_pc) {
                                e.a.bind(e.cur_pc_labels[spc]);
                                if (try e.tryEmitLeafCmov(spc)) |npc| {
                                    spc = npc;
                                    continue;
                                }
                                try e.emitInstr(p.code[spc], spc);
                                if (e.skip_next_pc) {
                                    e.skip_next_pc = false;
                                    spc += 2;
                                } else {
                                    spc += 1;
                                }
                            }
                            e.a.bind(e.cur_pc_labels[lp.end_pc]);
                            try e.emitPinnedForBackedge(al_lp, ins, e.cur_pc_labels[target], done_lp);

                            for (0..body_len) |bi| {
                                e.cur_pc_labels[lp.body_start + bi] = saved_lbls[bi];
                            }
                            e.cur_pc_labels[lp.end_pc + 1] = saved_exit;
                        }

                        e.a.bind(done_lp);
                        try e.emitActiveLoopExit(al_lp);
                        e.cur_active_loop = null;
                        e.in_fast_version = false;
                        e.loop_inline_ops = 0;
                        e.clearBbForward();
                        return;
                    } else {
                        // Active loop with hoisted fields/divs/arr only (no pinned regs)
                        e.cur_active_loop = null;
                        e.in_fast_version = false;
                        e.loop_inline_ops = 0;
                    }
                }
            }
        }

        const is_f = try e.a.label();
        const done = try e.a.label();
        try e.loadReg(ins.a, .rax, .r8);
        try e.a.cmpRegImm32(.r8, ef.tag_i64);
        try e.a.jcc(.ne, is_f);

        try e.loadRegBits(ins.a + 1, .rcx);
        try e.loadRegBits(ins.a + 2, .rdx);
        const neg_s = try e.a.label();
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.s, neg_s);
        // Ascending integer step (overflow-safe: rax <= limit - step)
        try e.a.movRegReg(.r9, .rcx);
        try e.a.subRegReg(.r9, .rdx);
        try e.a.cmpRegReg(.rax, .r9);
        try e.a.jcc(.g, done);
        try e.a.addRegReg(.rax, .rdx);
        try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
        try e.storeRegTagImm(ins.a + 3, .rax, ef.tag_i64);
        try e.a.jmp(e.cur_pc_labels[target]);

        e.a.bind(neg_s);
        try e.a.movRegReg(.r9, .rcx);
        try e.a.subRegReg(.r9, .rdx);
        try e.a.cmpRegReg(.rax, .r9);
        try e.a.jcc(.l, done);
        try e.a.addRegReg(.rax, .rdx);
        try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
        try e.storeRegTagImm(ins.a + 3, .rax, ef.tag_i64);
        try e.a.jmp(e.cur_pc_labels[target]);

        // Float numeric-for step
        e.a.bind(is_f);
        try e.a.movqXmmReg(x.xmm0, .rax);
        try e.loadRegBits(ins.a + 1, .rcx);
        try e.a.movqXmmReg(x.xmm1, .rcx);
        try e.loadRegBits(ins.a + 2, .rdx);
        try e.a.movqXmmReg(x.xmm2, .rdx);
        try e.a.addsdRegReg(x.xmm0, x.xmm2);
        try e.a.xorpdRegReg(x.xmm3, x.xmm3);
        const fneg = try e.a.label();
        const fcont = try e.a.label();
        try e.a.ucomisdRegReg(x.xmm2, x.xmm3);
        try e.a.jcc(.b, fneg);
        try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
        try e.a.jcc(.p, done);
        try e.a.jcc(.a, done);
        try e.a.jmp(fcont);
        e.a.bind(fneg);
        try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
        try e.a.jcc(.p, done);
        try e.a.jcc(.b, done);
        e.a.bind(fcont);
        try e.a.movqRegXmm(.rax, x.xmm0);
        try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
        try e.storeRegTagImm(ins.a + 3, .rax, ef.tag_f64);
        try e.a.jmp(e.cur_pc_labels[target]);

        e.a.bind(done);
    }

    // -----------------------------------------------------------------------
    // G4 Selective Call Inlining Helper (with exact `InlineFrame` tracebacks!)
    // -----------------------------------------------------------------------
    fn canInlineHere(e: *const Emitter, pid: u16, n_args: u16, ins: bc.Instr, call_pc: usize) bool {
        return e.canInlineBudget(pid, n_args, ins, call_pc, 1);
    }

    fn canInlineBudget(e: *const Emitter, pid: u16, n_args: u16, ins: bc.Instr, call_pc: usize, ntargets: usize) bool {
        if (e.inline_depth >= max_inline_depth) return false;
        if (ins.b == bc.all_results or ins.c == bc.all_results) return false;
        const callee = &e.prog.protos[pid];
        if (!callee.effect.can_inline_call) return false;
        if (callee.proto.num_registers > max_inline_regs) return false;
        // Skip inlining if callee captures any local into a closure or allocates non-flat-scratch tables/closures
        for (callee.is_captured) |c| if (c) return false;
        if (callee.effect.has_non_flat_scratch_alloc) return false;
        const clen = callee.proto.code.len;
        const in_hot_loop = (e.cur_active_loop != null) or (call_pc < e.cur_pi.pc_loop.len and e.cur_pi.pc_loop[call_pc] >= 0);
        if (ntargets > 1) {
            if (e.inline_depth > 0) return false;
            if (ntargets <= 4) {
                const lim: usize = if (in_hot_loop) 48 else 24;
                if (clen > lim) return false;
            } else if (ntargets <= 8) {
                if (!in_hot_loop or clen > 24) return false;
            } else {
                return false;
            }
        } else {
            const limit: usize = if (in_hot_loop) 160 else 48;
            if (clen > limit) return false;
        }
        if (e.cur_active_loop != null and e.loop_inline_ops + clen > 512) return false;
        _ = n_args;
        return true;
    }

    fn emitInlinedCall(
        e: *Emitter,
        callee_pid: u16,
        closure_reg: u16,
        call_pc: usize,
        dst_base: u16,
        n_args: u16,
        n_want: u16,
        allow_ret_fuse: bool,
    ) error{ OutOfMemory, Unsupported }!void {
        const callee = &e.prog.protos[callee_pid];
        const cp = callee.proto;
        const cnregs: usize = @max(@as(usize, cp.num_registers), 1);

        // Save caller state
        const saved_pi = e.cur_pi;
        const saved_reg_base = e.cur_reg_base;
        const saved_closure_off = e.cur_closure_off;
        const saved_pc_labels = e.cur_pc_labels;
        const saved_is_target = e.cur_is_target;
        const saved_ret_lbl = e.cur_ret_lbl;
        const saved_inline_ctx = e.inline_ctx;
        const saved_dom_active = e.dom_active;
        const saved_dom_first_ctrl = e.dom_first_ctrl;
        const saved_dom_post_ctrl = e.dom_post_ctrl;
        const saved_dom_known_tag = e.dom_known_tag;
        const saved_dom_idx_range = e.dom_idx_range;
        const saved_dom_const_i64 = e.dom_const_i64;

        // Compute inline slice reg_base below caller's registers (always inside pre-allocated frame!)
        const caller_nregs: i32 = @intCast(@max(@as(usize, saved_pi.proto.num_registers), 1));
        const slice_top = saved_reg_base - caller_nregs * 16 - 16; // -16 leaves 8B for inline closure ptr
        const inline_cl_off = slice_top + 8;
        const inline_reg_base = slice_top - 16;

        // Save callee closure ptr if callee has upvalues
        if (cp.upvalues.len > 0) {
            try e.loadRegBits(closure_reg, .rax);
            try e.a.movMemReg(.rbp, inline_cl_off, .rax);
        }

        _ = cnregs;
        // Zero-copy parameter aliasing when callee never writes or captures its parameters
        // and caller passed >= num_params contiguous uncaptured, unpinned stack slots!
        var param_caller_base: ?i32 = null;
        if (cp.num_params > 0 and n_args >= cp.num_params) {
            const cand_base = e.regOff(dst_base + 1);
            var ok_zc = true;
            for (0..cp.num_params) |r| {
                const cr: u16 = dst_base + 1 + @as(u16, @intCast(r));
                if (r < callee.is_captured.len and callee.is_captured[r]) {
                    ok_zc = false;
                    break;
                }
                if (cr < saved_pi.is_captured.len and saved_pi.is_captured[cr]) {
                    ok_zc = false;
                    break;
                }
                if (e.inline_depth == 0) {
                    if (e.cur_active_loop) |al_lp| {
                        if (al_lp.findPin(cr) != null or al_lp.findFpPin(cr) != null) {
                            ok_zc = false;
                            break;
                        }
                    }
                    if (e.findFuncPin(cr) != null) {
                        ok_zc = false;
                        break;
                    }
                }
                const caller_has_ktag = (singleStaticTag(saved_pi, cr) != null) or (e.bb_fwd_active and cr < e.bb_known_tag.len and e.bb_known_tag[cr] != null);
                if (caller_has_ktag and singleStaticTag(callee, @intCast(r)) == null) {
                    ok_zc = false;
                    break;
                }
                if (e.regOff(cr) != cand_base - @as(i32, @intCast(r)) * 16) {
                    ok_zc = false;
                    break;
                }
                for (cp.code, 0..) |cins, cpc| {
                    if (bc_live.mayWrite(cins, @intCast(cpc), cp.code.len, @intCast(r))) {
                        ok_zc = false;
                        break;
                    }
                }
                if (!ok_zc) break;
            }
            if (ok_zc) param_caller_base = cand_base;
        }

        if (e.cur_active_loop != null) e.loop_inline_ops += cp.code.len;
        // Transitive per-parameter caller-register tracking + zero-copy aliasing across ALL inline depths!
        var p_caller_regs: [8]?u16 = @splat(null);
        var p_alias_regs: [8]?u16 = @splat(null);
        const root_reg_base: i32 = if (saved_inline_ctx) |sictx| sictx.root_reg_base else saved_reg_base;
        const root_pi: *const ef.ProtoInfo = if (saved_inline_ctx) |sictx| sictx.root_pi else saved_pi;
        {
            const p_cap: usize = @min(@as(usize, @min(cp.num_params, n_args)), p_caller_regs.len);
            for (0..p_cap) |r| {
                if (r < callee.is_captured.len and callee.is_captured[r]) continue;
                var callee_writes = false;
                for (cp.code, 0..) |cins, cpc| {
                    if (bc_live.mayWrite(cins, @intCast(cpc), cp.code.len, @intCast(r))) {
                        callee_writes = true;
                        break;
                    }
                }
                if (callee_writes) continue;
                const arg_slot: u16 = dst_base + 1 + @as(u16, @intCast(r));
                var orig_r: u16 = arg_slot;
                var scan_pc: usize = call_pc;
                var steps: usize = 0;
                while (scan_pc > 0 and steps < 20) : (steps += 1) {
                    if (saved_is_target[scan_pc]) break;
                    scan_pc -= 1;
                    const sins = saved_pi.proto.code[scan_pc];
                    if (sins.op == .move and sins.a == arg_slot) {
                        var cand_mod = false;
                        for (scan_pc + 1..call_pc) |k| {
                            if (bc_live.mayWrite(saved_pi.proto.code[k], @intCast(k), saved_pi.proto.code.len, sins.b)) {
                                cand_mod = true;
                                break;
                            }
                        }
                        if (!cand_mod) orig_r = sins.b;
                        break;
                    }
                    if (bc_live.mayWrite(sins, @intCast(scan_pc), saved_pi.proto.code.len, arg_slot)) break;
                }
                if (e.inline_depth == 0) {
                    p_caller_regs[r] = orig_r;
                    if (orig_r < saved_pi.is_captured.len and !saved_pi.is_captured[orig_r]) {
                        p_alias_regs[r] = orig_r;
                    }
                } else if (saved_inline_ctx) |sictx| {
                    if (orig_r < sictx.param_caller_regs.len) {
                        p_caller_regs[r] = sictx.param_caller_regs[orig_r];
                        p_alias_regs[r] = sictx.param_alias_reg[orig_r];
                    }
                }
            }
        }

        if (param_caller_base == null) {
            // Copy only non-aliased arguments from caller into inline slice 0..cp.num_params-1
            for (0..cp.num_params) |r| {
                if (r < p_alias_regs.len and p_alias_regs[r] != null) continue;
                const dst_off = inline_reg_base - @as(i32, @intCast(r)) * 16;
                if (r < n_args) {
                    try e.loadReg(dst_base + 1 + @as(u16, @intCast(r)), .rax, .rdx);
                    try e.a.movMemReg(.rbp, dst_off, .rax);
                    try e.a.movMemReg(.rbp, dst_off + 8, .rdx);
                } else {
                    try e.a.movMemImm32(.rbp, dst_off, 0);
                    try e.a.movMemImm32(.rbp, dst_off + 8, ef.tag_nil);
                }
            }
        }

        // Capture caller argument IdxRanges for preheader-versioned inlined callees before clearing BB state!
        var arg_idx_ranges: [8]pl.IdxRange = @splat(.none);
        if (e.in_fast_version) {
            const p_cap: usize = @min(@as(usize, @min(cp.num_params, n_args)), arg_idx_ranges.len);
            for (0..p_cap) |r| {
                const src_r: u16 = p_caller_regs[r] orelse (dst_base + 1 + @as(u16, @intCast(r)));
                arg_idx_ranges[r] = e.resolveIdxRange(src_r);
            }
        }

        // Fuse single-return directly into `call_pc + 1: move tgt, dst_base` OR elide spill when consumed from rax!
        // ONLY sound for unconditional single-target calls (`allow_ret_fuse == true`), never inside guarded multi-arm dispatch!
        var single_ret_target: ?u16 = null;
        var caller_skip_spill: bool = false;
        if (allow_ret_fuse and e.inline_depth == 0 and n_want == 1 and saved_pi.proto.reg_live.available()) {
            const next_pc = call_pc + 1;
            if (next_pc < saved_pi.proto.code.len and !(next_pc < saved_is_target.len and saved_is_target[next_pc])) {
                const nins = saved_pi.proto.code[next_pc];
                if (nins.op == .move and nins.b == dst_base and nins.a != dst_base and
                    saved_pi.pc_move_action[next_pc] == .none and
                    (next_pc + 1 >= saved_pi.proto.code.len or !saved_pi.proto.reg_live.liveIn(@intCast(next_pc + 1), dst_base)))
                {
                    single_ret_target = nins.a;
                }
            }
            if (single_ret_target == null and callee.ret_count_min >= 1) {
                if ((callee.ret_tags == ef.m_i64 and e.isConsumedImmediatelyFromRax(call_pc, dst_base, ef.tag_i64)) or
                    (callee.ret_tags == ef.m_f64 and e.isConsumedImmediatelyFromRax(call_pc, dst_base, ef.tag_f64)) or
                    e.isConsumedImmediatelyFromRaxPoly(call_pc, dst_base))
                {
                    caller_skip_spill = true;
                }
            }
        }

        const callee_orig: ?[]const u8 = if (bc_names.originOf(saved_pi.proto, @intCast(call_pc), dst_base)) |o| o.name else null;
        // Push InlineFrame onto traceback stack
        e.inline_stack[e.inline_depth] = .{
            .line = e.lineAt(call_pc),
            .fn_name = e.fnName(),
        };
        e.inline_depth += 1;

        const ret_lbl = try e.a.label();
        const child_pc_labels = try e.mem.alloc(L, cp.code.len + 1);
        for (0..child_pc_labels.len) |i| child_pc_labels[i] = try e.a.label();

        e.cur_pi = callee;
        e.cur_reg_base = inline_reg_base;
        e.cur_closure_off = inline_cl_off;
        e.cur_pc_labels = child_pc_labels;
        e.cur_is_target = try computeTargets(e.mem, cp);
        e.skip_next_pc = false;
        e.prev_rax_reg = null;
        e.prev_rax_tag = 0;
        e.next_rax_reg = null;
        e.next_rax_tag = 0;
        e.resetDomEntry();
        e.clearBbForward();
        {
            var fc: usize = cp.code.len;
            var has_be: bool = false;
            const cn = @min(@as(usize, cp.num_registers), 256);
            for (cp.code, 0..) |ci, cpc| {
                switch (ci.op) {
                    .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                        if (cpc < fc) fc = cpc;
                        if (cfg.jumpTarget(ci, cpc) <= cpc) has_be = true;
                    },
                    .for_prep, .for_loop, .tfor_loop => {
                        if (cpc < fc) fc = cpc;
                        has_be = true;
                    },
                    else => {},
                }
            }
            if (!has_be and fc < cp.code.len) {
                var post_w: [256]bool = @splat(false);
                for (fc..cp.code.len) |cpc| {
                    const ci = cp.code[cpc];
                    for (0..cn) |rr| {
                        if ((ci.op == .call and rr >= ci.a) or bc_live.mayWrite(ci, @intCast(cpc), cp.code.len, @intCast(rr))) {
                            post_w[rr] = true;
                        }
                    }
                }
                e.dom_active = true;
                e.dom_first_ctrl = fc;
                e.dom_post_ctrl = post_w;
            }
        }
        if (e.in_fast_version) {
            for (arg_idx_ranges, 0..) |ir, r| {
                if (ir != .none) {
                    e.bb_idx_range[r] = ir;
                    if (e.dom_active and !e.dom_post_ctrl[r]) e.dom_idx_range[r] = ir;
                    e.bb_fwd_active = true;
                }
            }
        }
        e.cur_ret_lbl = ret_lbl;

        var eff_len: usize = cp.code.len;
        if (eff_len >= 2 and cp.code[eff_len - 1].op == .ret and cp.code[eff_len - 2].op == .ret and !e.cur_is_target[eff_len - 1]) {
            eff_len -= 1;
        }
        e.inline_ctx = .{
            .dst_base = dst_base,
            .n_want = n_want,
            .caller_reg_base = saved_reg_base,
            .root_reg_base = root_reg_base,
            .caller_pi = saved_pi,
            .root_pi = root_pi,
            .closure_off = inline_cl_off,
            .ret_lbl = ret_lbl,
            .param_caller_base = param_caller_base,
            .param_count = if (param_caller_base != null) cp.num_params else 0,
            .param_caller_regs = p_caller_regs,
            .param_alias_reg = p_alias_regs,
            .callee_name = if (callee.name != null and !isAnonName(callee.name)) callee.name else callee_orig,
            .eff_len = eff_len,
            .single_ret_target = single_ret_target,
            .caller_skip_spill = caller_skip_spill,
        };
        var cpc: usize = 0;
        while (cpc < eff_len) {
            e.a.bind(child_pc_labels[cpc]);
            if (try e.tryEmitLeafCmov(cpc)) |next_cpc| {
                cpc = next_cpc;
                continue;
            }
            try e.emitInstr(cp.code[cpc], cpc);
            if (e.skip_next_pc) {
                e.skip_next_pc = false;
                cpc += 2;
            } else {
                cpc += 1;
            }
        }
        for (eff_len..cp.code.len + 1) |bi| e.a.bind(child_pc_labels[bi]);

        // Implicit fallthrough return (skip if last emitted op was an unconditional ret and fallthrough is not targeted!)
        const fallthrough_dead = (eff_len > 0 and cp.code[eff_len - 1].op == .ret and !e.cur_is_target[eff_len]);
        if (!fallthrough_dead) {
            var ri: u16 = 0;
            while (ri < n_want) : (ri += 1) {
                if (ri == 0 and caller_skip_spill) continue;
                const cr: u16 = if (ri == 0 and single_ret_target != null) single_ret_target.? else (dst_base + ri);
                const dst_off = saved_reg_base - @as(i32, cr) * 16;
                try e.a.movMemImm32(.rbp, dst_off, 0);
                try e.a.movMemImm32(.rbp, dst_off + 8, ef.tag_nil);
            }
            if (n_want == 1) {
                try e.a.xorRegReg(.rax, .rax);
                try e.a.xorRegReg(.rdx, .rdx);
            }
        }
        e.a.bind(ret_lbl);

        // Restore caller state
        e.inline_depth -= 1;
        e.cur_pi = saved_pi;
        e.cur_reg_base = saved_reg_base;
        e.cur_closure_off = saved_closure_off;
        e.cur_pc_labels = saved_pc_labels;
        e.cur_is_target = saved_is_target;
        e.prev_rax_reg = null;
        e.prev_rax_tag = 0;
        e.next_rax_reg = null;
        e.next_rax_tag = 0;
        e.dom_active = saved_dom_active;
        e.dom_first_ctrl = saved_dom_first_ctrl;
        e.dom_post_ctrl = saved_dom_post_ctrl;
        e.dom_known_tag = saved_dom_known_tag;
        e.dom_idx_range = saved_dom_idx_range;
        e.dom_const_i64 = saved_dom_const_i64;
        e.clearBbForward();
        e.cur_ret_lbl = saved_ret_lbl;
        e.inline_ctx = saved_inline_ctx;
        if (allow_ret_fuse) {
            if (single_ret_target) |srt| {
                e.skip_next_pc = true;
                if (callee.ret_count_min >= 1 and e.canCacheRax(srt)) {
                    e.next_rax_reg = srt;
                    e.next_rax_tag = if (callee.ret_tags == ef.m_i64) ef.tag_i64 else if (callee.ret_tags == ef.m_f64) ef.tag_f64 else 0;
                    e.next_rdx_tag = true;
                }
            } else if (n_want == 1 and callee.ret_count_min >= 1 and e.canCacheRax(dst_base)) {
                e.next_rax_reg = dst_base;
                e.next_rax_tag = if (callee.ret_tags == ef.m_i64) ef.tag_i64 else if (callee.ret_tags == ef.m_f64) ef.tag_f64 else 0;
                e.next_rdx_tag = true;
            }
        }
    }

    /// True when `pc` is a straight-line pre-call `move dst, src` whose `dst` is ONLY consumed
    /// by an upcoming single-target inlined `.call` that aliases `dst` directly to `src`
    /// (or skips the closure slot when `callee.upvalues.len == 0`) and `dst` is dead after the call.
    fn isDeadPreInlineCallee(e: *const Emitter, pc: usize, dst: u16) bool {
        if (e.inline_depth >= max_inline_depth) return false;
        const p = e.cur_pi.proto;
        if (!p.reg_live.available()) return false;
        if (dst < e.cur_pi.is_captured.len and e.cur_pi.is_captured[dst]) return false;
        var scan: usize = pc + 1;
        const lim: usize = @min(p.code.len, pc + 16);
        while (scan < lim) : (scan += 1) {
            if (scan < e.cur_is_target.len and e.cur_is_target[scan]) return false;
            const sins = p.code[scan];
            if (sins.op == .call) {
                if (dst != sins.a) return false;
                if (e.cur_pi.pc_builtin[scan] != .none) return false;
                if (sins.b == bc.all_results or sins.c == bc.all_results) return false;
                const fm = e.cur_pi.pc_call_fns[scan];
                if (@popCount(fm) != 1) return false;
                const pid: u16 = @intCast(@ctz(fm));
                if (!e.canInlineHere(pid, sins.b, sins, scan)) return false;
                const callee = &e.prog.protos[pid];
                if (callee.proto.upvalues.len != 0) return false;
                if (e.regTagsAt(scan, sins.a) != ef.m_fn) return false;
                if (sins.c == 0 and scan + 1 < p.code.len and p.reg_live.liveIn(@intCast(scan + 1), dst)) return false;
                return true;
            }
            if (!isPureNonTouchingArgOp(sins, dst)) return false;
        }
        return false;
    }

    fn isPureNonTouchingArgOp(sins: bc.Instr, dst: u16) bool {
        if (sins.a == dst) return false;
        return switch (sins.op) {
            .load_int, .load_const, .load_nil, .load_bool, .get_upval => true,
            .move,
            .neg,
            .bnot,
            .not,
            .len,
            .get_field,
            .add_rk,
            .sub_rk,
            .mul_rk,
            .div_rk,
            .idiv_rk,
            .mod_rk,
            .pow_rk,
            .band_rk,
            .bor_rk,
            .bxor_rk,
            .shl_rk,
            .shr_rk,
            => sins.b != dst,
            .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => sins.c != dst,
            .add,
            .sub,
            .mul,
            .div,
            .idiv,
            .mod,
            .pow,
            .band,
            .bor,
            .bxor,
            .shl,
            .shr,
            .sar,
            .get_index,
            => sins.b != dst and sins.c != dst,
            else => false,
        };
    }

    fn isDeadPreInlineMove(e: *const Emitter, pc: usize, dst: u16, src: u16) bool {
        if (e.inline_depth != 0) return false;
        const p = e.cur_pi.proto;
        if (!p.reg_live.available()) return false;
        if (dst < e.cur_pi.is_captured.len and e.cur_pi.is_captured[dst]) return false;
        if (e.cur_active_loop) |al_lp| {
            if (al_lp.findPin(dst) != null or al_lp.findFpPin(dst) != null) return false;
        }
        if (e.findFuncPin(dst) != null) return false;
        var scan: usize = pc + 1;
        const lim: usize = @min(p.code.len, pc + 16);
        while (scan < lim) : (scan += 1) {
            if (scan < e.cur_is_target.len and e.cur_is_target[scan]) return false;
            const sins = p.code[scan];
            if (sins.op == .call) {
                if (e.cur_pi.pc_builtin[scan] != .none) return false;
                if (sins.b == bc.all_results or sins.c == bc.all_results) return false;
                const fm = e.cur_pi.pc_call_fns[scan];
                if (@popCount(fm) != 1) return false;
                const pid: u16 = @intCast(@ctz(fm));
                if (!e.canInlineHere(pid, sins.b, sins, scan)) return false;
                const callee = &e.prog.protos[pid];
                const cp = callee.proto;
                if (scan + 1 < p.code.len and dst != sins.a and p.reg_live.liveIn(@intCast(scan + 1), dst)) return false;
                if (dst == sins.a) {
                    if (cp.upvalues.len != 0) return false;
                    if (e.regTagsAt(scan, sins.a) != ef.m_fn) return false;
                    if (sins.c == 0 and scan + 1 < p.code.len and p.reg_live.liveIn(@intCast(scan + 1), dst)) return false;
                    return true;
                }
                if (dst > sins.a and dst <= sins.a + sins.b) {
                    const arg_i: usize = dst - (sins.a + 1);
                    if (arg_i >= 8 or arg_i >= cp.num_params) return false;
                    if (arg_i < callee.is_captured.len and callee.is_captured[arg_i]) return false;
                    if (src >= e.cur_pi.is_captured.len or e.cur_pi.is_captured[src]) return false;
                    for (cp.code, 0..) |cins, cpc| {
                        if (bc_live.mayWrite(cins, @intCast(cpc), cp.code.len, @intCast(arg_i))) return false;
                    }
                    // Verify `src` is not modified in `(pc + 1)..scan`
                    for (pc + 1..scan) |k| {
                        if (bc_live.mayWrite(p.code[k], @intCast(k), p.code.len, src)) return false;
                    }
                    return true;
                }
                return false;
            }
            // Allow pure straight-line non-branching arg-setup ops before the call
            if (!isPureNonTouchingArgOp(sins, dst)) return false;
        }
        return false;
    }

    // -----------------------------------------------------------------------
    // Out-of-line direct or indirect user call (records exact CallSite!)
    // -----------------------------------------------------------------------
    fn emitOutOfLineCall(
        e: *Emitter,
        pc: usize,
        fn_reg: u16,
        direct_pid: ?u16,
        n_args: u16,
        n_want: u16,
        dyn_prefix: ?u16,
    ) !void {
        if (dyn_prefix) |dp| {
            // Dynamic variable-arity `f(a1, ..., g(...))`: g's results already live in `[r12 + spill_off]`
            // with count in `[r12 + ret_cnt_off]`. Shift them by `dp` and fill prefix args `0..dp`.
            try e.a.movRegMem32(.rsi, .r12, ret_cnt_off);
            if (dp > 0) {
                const max_tail: i32 = @as(i32, spill_slots) - @as(i32, dp);
                const no_clamp = try e.a.label();
                try e.a.cmpRegImm32(.rsi, max_tail);
                try e.a.jcc(.le, no_clamp);
                try e.a.movRegImm32(.rsi, @intCast(max_tail));
                e.a.bind(no_clamp);
                try e.a.movRegReg(.r8, .rsi);
                const sh_loop = try e.a.label();
                const sh_done = try e.a.label();
                e.a.bind(sh_loop);
                try alloc.testRegReg(e.a, .r8, .r8);
                try e.a.jcc(.le, sh_done);
                try e.a.subRegImm32(.r8, 1);
                try e.a.movRegReg(.r9, .r8);
                try e.a.shlRegImm8(.r9, 4);
                try e.a.addRegReg(.r9, .r12);
                try e.a.movRegMem(.rax, .r9, spill_off);
                try e.a.movRegMem(.rdx, .r9, spill_off + 8);
                try e.a.movMemReg(.r9, spill_off + @as(i32, dp) * 16, .rax);
                try e.a.movMemReg(.r9, spill_off + @as(i32, dp) * 16 + 8, .rdx);
                try e.a.jmp(sh_loop);
                e.a.bind(sh_done);
                var ai: u16 = 0;
                while (ai < dp) : (ai += 1) {
                    try e.loadReg(fn_reg + 1 + ai, .rax, .rdx);
                    try e.a.movMemReg(.r12, spill_off + @as(i32, ai) * 16, .rax);
                    try e.a.movMemReg(.r12, spill_off + @as(i32, ai) * 16 + 8, .rdx);
                }
                try e.a.addRegImm32(.rsi, dp);
            }
            try e.loadRegBits(fn_reg, .rdi); // closure ptr
        } else {
            const actual_args = @min(n_args, @as(u16, spill_slots));
            var ai: u16 = 0;
            while (ai < actual_args) : (ai += 1) {
                try e.loadReg(fn_reg + 1 + ai, .rax, .rdx);
                try e.a.movMemReg(.r12, spill_off + @as(i32, ai) * 16, .rax);
                try e.a.movMemReg(.r12, spill_off + @as(i32, ai) * 16 + 8, .rdx);
            }
            try e.loadRegBits(fn_reg, .rdi); // closure ptr
            try e.a.movRegImm32(.rsi, actual_args);
        }

        const callee_orig: ?[]const u8 = if (bc_names.originOf(e.cur_pi.proto, @intCast(pc), fn_reg)) |o| o.name else null;
        const ret_lbl = try e.a.label();
        if (direct_pid) |pid| {
            e.proto_needed[pid] = true;
            try rt.call(e.a, e.proto_labels[pid]);
            e.a.bind(ret_lbl);
            const chain = try e.reversedInlineChain();
            const pnm = e.prog.protos[pid].name;
            const resolved = if (pnm != null and !isAnonName(pnm)) pnm else callee_orig;
            try e.faults.recordCallSite(ret_lbl, e.lineAt(pc), e.fnName(), resolved, chain);
        } else {
            // Indirect call through closure entry `[rdi + 8]`
            try e.a.movRegMem(.rax, .rdi, 8);
            try e.a.callReg(.rax);
            e.a.bind(ret_lbl);
            const chain = try e.reversedInlineChain();
            try e.faults.recordCallSite(ret_lbl, e.lineAt(pc), e.fnName(), callee_orig, chain);
        }

        // Copy `n_want` return values from [r12 + spill_off] (`ret_cnt_off` holds actual returned count)
        if (n_want > 0) {
            const guaranteed_rets: u16 = if (direct_pid) |pid|
                (if (e.prog.protos[pid].ret_count_min != 255) @as(u16, e.prog.protos[pid].ret_count_min) else 0)
            else
                0;
            if (guaranteed_rets < n_want) {
                try e.a.movRegMem32(.rcx, .r12, ret_cnt_off);
            }
            var ri: u16 = 0;
            while (ri < n_want) : (ri += 1) {
                if (ri < guaranteed_rets) {
                    try e.a.movRegMem(.rax, .r12, spill_off + @as(i32, ri) * 16);
                    try e.a.movRegMem(.rdx, .r12, spill_off + @as(i32, ri) * 16 + 8);
                    try e.storeReg(fn_reg + ri, .rax, .rdx);
                } else {
                    const nil_r = try e.a.label();
                    const done_r = try e.a.label();
                    try e.a.cmpRegImm32(.rcx, ri);
                    try e.a.jcc(.be, nil_r);
                    try e.a.movRegMem(.rax, .r12, spill_off + @as(i32, ri) * 16);
                    try e.a.movRegMem(.rdx, .r12, spill_off + @as(i32, ri) * 16 + 8);
                    try e.storeReg(fn_reg + ri, .rax, .rdx);
                    try e.a.jmp(done_r);
                    e.a.bind(nil_r);
                    try e.storeRegImm(fn_reg + ri, 0, ef.tag_nil);
                    e.a.bind(done_r);
                }
            }
        }
    }

    // -----------------------------------------------------------------------
    // Call Dispatch: Builtins + G4 Selective Inlining + G5 Small-Set Dispatch
    // -----------------------------------------------------------------------
    fn emitCall(e: *Emitter, ins: bc.Instr, pc: usize) error{ OutOfMemory, Unsupported }!void {
        const nregs: u16 = @intCast(e.cur_pi.is_captured.len);
        const builtin = e.cur_pi.pc_builtin[pc];
        var dyn_prefix: ?u16 = null;
        const n_args: u16 = blk: {
            if (ins.b != bc.all_results) break :blk ins.b;
            if (pc == 0) return error.Unsupported;
            const prev = e.cur_pi.proto.code[pc - 1];
            if (prev.op != .call or prev.c != bc.all_results or prev.a <= ins.a) return error.Unsupported;
            const prefix: u16 = prev.a - (ins.a + 1);
            const pb = e.cur_pi.pc_builtin[pc - 1];
            if (pb != .none) {
                const pr_r: u16 = switch (pb) {
                    .print_fn, .io_write, .error_fn => 0,
                    else => 1,
                };
                break :blk prefix + pr_r;
            }
            const pm = e.cur_pi.pc_call_fns[pc - 1];
            if (pm != 0) {
                var cnt: ?u16 = null;
                var all_same = true;
                var m = pm;
                while (m != 0) {
                    const pid: usize = @ctz(m);
                    if (e.prog.protos[pid].exactRetCount()) |mr| {
                        if (cnt) |c| {
                            if (c != mr) all_same = false;
                        } else cnt = mr;
                    } else {
                        all_same = false;
                    }
                    m &= m - 1;
                }
                if (all_same and cnt != null) {
                    break :blk prefix + cnt.?;
                }
            }
            dyn_prefix = prefix;
            break :blk prefix;
        };
        const max_avail: u16 = if (nregs > ins.a) nregs - ins.a else 0;
        const n_want: u16 = if (ins.c == bc.all_results)
            (if (builtin != .none)
                (switch (builtin) {
                    .print_fn, .io_write, .error_fn => @as(u16, 0),
                    else => @min(@as(u16, 1), max_avail),
                })
            else
                @min(@as(u16, 8), max_avail))
        else
            @min(ins.c, max_avail);

        switch (builtin) {
            .print_fn => {
                const need_rbp = (e.cur_pi.id != 0);
                var i: u16 = 0;
                while (i < n_args) : (i += 1) {
                    if (i > 0) {
                        if (need_rbp) {
                            try e.a.push(.rbp);
                            try e.a.movRegReg(.rbp, .r12);
                            try rt.call(e.a, e.print.tab);
                            try e.a.pop(.rbp);
                        } else {
                            try rt.call(e.a, e.print.tab);
                        }
                    }
                    try e.loadReg(ins.a + 1 + i, .rdi, .rdx);
                    if (need_rbp) {
                        try e.a.push(.rbp);
                        try e.a.movRegReg(.rbp, .r12);
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                        try e.a.pop(.rbp);
                    } else {
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                    }
                }
                if (dyn_prefix) |dp| {
                    // Variable-arity trailing call results live in `[r12 + spill_off ..]` with count in `[r12 + ret_cnt_off]`!
                    const lp_lbl = try e.a.label();
                    const dn_lbl = try e.a.label();
                    try e.a.xorRegReg(.rax, .rax);
                    try e.a.push(.rax); // loop idx on stack (aligned? push 2 slots -> 16B aligned!)
                    try e.a.push(.rax);
                    e.a.bind(lp_lbl);
                    try e.a.movRegMem(.rax, .rsp, 0);
                    try e.a.movRegMem32(.rcx, .r12, ret_cnt_off);
                    try e.a.cmpRegReg(.rax, .rcx);
                    try e.a.jcc(.ae, dn_lbl);
                    if (dp > 0) {
                        if (need_rbp) {
                            try e.a.push(.rbp);
                            try e.a.movRegReg(.rbp, .r12);
                            try rt.call(e.a, e.print.tab);
                            try e.a.pop(.rbp);
                        } else {
                            try rt.call(e.a, e.print.tab);
                        }
                    } else {
                        const skip_t = try e.a.label();
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, skip_t);
                        if (need_rbp) {
                            try e.a.push(.rbp);
                            try e.a.movRegReg(.rbp, .r12);
                            try rt.call(e.a, e.print.tab);
                            try e.a.pop(.rbp);
                        } else {
                            try rt.call(e.a, e.print.tab);
                        }
                        e.a.bind(skip_t);
                    }
                    try e.a.movRegMem(.rax, .rsp, 0);
                    try e.a.shlRegImm8(.rax, 4);
                    try e.a.addRegReg(.rax, .r12);
                    try e.a.movRegMem(.rdi, .rax, spill_off);
                    try e.a.movRegMem(.rdx, .rax, spill_off + 8);
                    if (need_rbp) {
                        try e.a.push(.rbp);
                        try e.a.movRegReg(.rbp, .r12);
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                        try e.a.pop(.rbp);
                    } else {
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                    }
                    try e.a.movRegMem(.rax, .rsp, 0);
                    try e.a.addRegImm32(.rax, 1);
                    try e.a.movMemReg(.rsp, 0, .rax);
                    try e.a.jmp(lp_lbl);
                    e.a.bind(dn_lbl);
                    try e.a.addRegImm32(.rsp, 16);
                }
                if (need_rbp) {
                    try e.a.push(.rbp);
                    try e.a.movRegReg(.rbp, .r12);
                    try rt.call(e.a, e.print.line);
                    try e.a.pop(.rbp);
                } else {
                    try rt.call(e.a, e.print.line);
                }
                return;
            },
            .io_write => {
                const need_rbp = (e.cur_pi.id != 0);
                var i: u16 = 0;
                while (i < n_args) : (i += 1) {
                    try e.loadReg(ins.a + 1 + i, .rdi, .rdx);
                    if (need_rbp) {
                        try e.a.push(.rbp);
                        try e.a.movRegReg(.rbp, .r12);
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                        try e.a.pop(.rbp);
                    } else {
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                    }
                }
                if (dyn_prefix != null) {
                    const lp_lbl = try e.a.label();
                    const dn_lbl = try e.a.label();
                    try e.a.xorRegReg(.rax, .rax);
                    try e.a.push(.rax);
                    try e.a.push(.rax);
                    e.a.bind(lp_lbl);
                    try e.a.movRegMem(.rax, .rsp, 0);
                    try e.a.movRegMem32(.rcx, .r12, ret_cnt_off);
                    try e.a.cmpRegReg(.rax, .rcx);
                    try e.a.jcc(.ae, dn_lbl);
                    try e.a.shlRegImm8(.rax, 4);
                    try e.a.addRegReg(.rax, .r12);
                    try e.a.movRegMem(.rdi, .rax, spill_off);
                    try e.a.movRegMem(.rdx, .rax, spill_off + 8);
                    if (need_rbp) {
                        try e.a.push(.rbp);
                        try e.a.movRegReg(.rbp, .r12);
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                        try e.a.pop(.rbp);
                    } else {
                        try rt.call(e.a, e.xrt_lbls.rt_show);
                    }
                    try e.a.movRegMem(.rax, .rsp, 0);
                    try e.a.addRegImm32(.rax, 1);
                    try e.a.movMemReg(.rsp, 0, .rax);
                    try e.a.jmp(lp_lbl);
                    e.a.bind(dn_lbl);
                    try e.a.addRegImm32(.rsp, 16);
                }
                return;
            },
            .tonumber_fn => {
                if (n_args == 0) {
                    const f_bad = try e.emitSimpleFault(pc, "bad argument #1 to 'tonumber' (value expected)");
                    try e.a.jmp(f_bad);
                    return;
                }
                try e.loadReg(ins.a + 1, .rdi, .rsi);
                try rt.call(e.a, e.xrt_lbls.rt_tonumber);
                if (n_want >= 1) try e.storeReg(ins.a, .rax, .rdx);
                return;
            },
            .type_fn => {
                if (n_args == 0) {
                    const f_bad = try e.emitSimpleFault(pc, "bad argument #1 to 'type' (value expected)");
                    try e.a.jmp(f_bad);
                    return;
                }
                if (n_want >= 1) {
                    try e.loadRegTag(ins.a + 1, .rdx);
                    const done = try e.a.label();
                    for (0..7) |ti| {
                        const next = try e.a.label();
                        if (ti < 6) {
                            try e.a.cmpRegImm32(.rdx, @intCast(ti));
                            try e.a.jcc(.ne, next);
                        }
                        try e.storeRegImm(ins.a, @intCast(e.prog.type_str_ids[ti]), ef.tag_str);
                        if (ti < 6) {
                            try e.a.jmp(done);
                            e.a.bind(next);
                        }
                    }
                    e.a.bind(done);
                }
                return;
            },
            .error_fn => return error.Unsupported,
            .math_floor, .math_ceil => {
                if (n_args == 0) return error.Unsupported;
                const is_f = try e.a.label();
                const is_bad = try e.a.label();
                const done = try e.a.label();
                try e.loadReg(ins.a + 1, .rax, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                try e.a.jcc(.ne, is_f);
                if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                try e.a.jmp(done);
                e.a.bind(is_f);
                try e.a.cmpRegImm32(.rdx, ef.tag_f64);
                try e.a.jcc(.ne, is_bad);
                try e.a.movqXmmReg(x.xmm0, .rax);
                if (builtin == .math_floor) try xrt.roundDownXmm0(e.a) else try xrt.roundUpXmm0(e.a);
                // Convert back to i64 if it fits in [-2^63, 2^63), else keep f64!
                try e.a.movRegImm64(.rcx, 0x43e0_0000_0000_0000);
                try e.a.movqXmmReg(x.xmm1, .rcx);
                try e.a.movRegImm64(.rcx, @bitCast(@as(u64, 0xc3e0_0000_0000_0000)));
                try e.a.movqXmmReg(x.xmm2, .rcx);
                const keep_f = try e.a.label();
                try e.a.ucomisdRegReg(x.xmm0, x.xmm0);
                try e.a.jcc(.p, keep_f);
                try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                try e.a.jcc(.ae, keep_f);
                try e.a.ucomisdRegReg(x.xmm0, x.xmm2);
                try e.a.jcc(.b, keep_f);
                try e.a.cvttsd2siRegReg(.rax, x.xmm0);
                if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                try e.a.jmp(done);
                e.a.bind(keep_f);
                try e.a.movqRegXmm(.rax, x.xmm0);
                if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
                try e.a.jmp(done);
                e.a.bind(is_bad);
                const msg = if (builtin == .math_floor) "bad argument #1 to 'floor' (number expected)" else "bad argument #1 to 'ceil' (number expected)";
                const fl = try e.emitSimpleFault(pc, msg);
                try e.a.jmp(fl);
                e.a.bind(done);
                return;
            },
            .math_abs => {
                if (n_args == 0) return error.Unsupported;
                const at = e.regTagsAt(pc, ins.a + 1);
                if (at == ef.m_i64) {
                    try e.loadRegBits(ins.a + 1, .rax);
                    try e.a.movRegReg(.rcx, .rax);
                    try e.a.negReg(.rcx);
                    try e.a.cmpRegImm32(.rax, 0);
                    try avx2.cmov(e.a, .l, .rax, .rcx);
                    if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                    return;
                }
                if (at == ef.m_f64) {
                    try e.loadRegBits(ins.a + 1, .rax);
                    try e.a.movRegImm64(.rcx, 0x7fff_ffff_ffff_ffff);
                    try e.a.andRegReg(.rax, .rcx);
                    if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
                    return;
                }
                const is_f = try e.a.label();
                const is_bad = try e.a.label();
                const done = try e.a.label();
                try e.loadReg(ins.a + 1, .rax, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                try e.a.jcc(.ne, is_f);
                // Leaf-only branchless `cmov` for i64 abs (G5)!
                try e.a.movRegReg(.rcx, .rax);
                try e.a.negReg(.rcx);
                try e.a.cmpRegImm32(.rax, 0);
                try avx2.cmov(e.a, .l, .rax, .rcx);
                if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                try e.a.jmp(done);
                e.a.bind(is_f);
                try e.a.cmpRegImm32(.rdx, ef.tag_f64);
                try e.a.jcc(.ne, is_bad);
                try e.a.movRegImm64(.rcx, 0x7fff_ffff_ffff_ffff);
                try e.a.andRegReg(.rax, .rcx);
                if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
                try e.a.jmp(done);
                e.a.bind(is_bad);
                const fl = try e.emitSimpleFault(pc, "bad argument #1 to 'abs' (number expected)");
                try e.a.jmp(fl);
                e.a.bind(done);
                return;
            },
            .math_sqrt => {
                if (n_args == 0) return error.Unsupported;
                const at = e.regTagsAt(pc, ins.a + 1);
                if (at == ef.m_f64) {
                    try e.loadRegXmm(ins.a + 1, x.xmm0);
                    try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
                    if (n_want >= 1) try e.storeRegXmm(ins.a, x.xmm0);
                    return;
                }
                if (at == ef.m_i64) {
                    try e.loadRegBits(ins.a + 1, .rax);
                    try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
                    try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
                    if (n_want >= 1) try e.storeRegXmm(ins.a, x.xmm0);
                    return;
                }
                const is_f = try e.a.label();
                const is_bad = try e.a.label();
                const go = try e.a.label();
                try e.loadReg(ins.a + 1, .rax, .rdx);
                try e.a.cmpRegImm32(.rdx, ef.tag_f64);
                try e.a.jcc(.e, is_f);
                try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                try e.a.jcc(.ne, is_bad);
                try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
                try e.a.jmp(go);
                e.a.bind(is_f);
                try e.a.movqXmmReg(x.xmm0, .rax);
                e.a.bind(go);
                try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
                if (n_want >= 1) try e.storeRegXmm(ins.a, x.xmm0);
                const done = try e.a.label();
                try e.a.jmp(done);
                e.a.bind(is_bad);
                const fl = try e.emitSimpleFault(pc, "bad argument #1 to 'sqrt' (number expected)");
                try e.a.jmp(fl);
                e.a.bind(done);
                return;
            },
            .math_min, .math_max => {
                if (n_args < 2) return error.Unsupported;
                const is_min = (builtin == .math_min);
                var all_i64 = true;
                var all_f64 = true;
                for (0..n_args) |ai_c| {
                    const t = e.regTagsAt(pc, ins.a + 1 + @as(u16, @intCast(ai_c)));
                    if (t != ef.m_i64) all_i64 = false;
                    if (t != ef.m_f64) all_f64 = false;
                }
                if (all_i64) {
                    try e.loadRegBits(ins.a + 1, .rax);
                    var ai: u16 = 1;
                    while (ai < n_args) : (ai += 1) {
                        try e.loadRegBits(ins.a + 1 + ai, .rcx);
                        try e.a.cmpRegReg(.rcx, .rax);
                        try avx2.cmov(e.a, if (is_min) .l else .g, .rax, .rcx);
                    }
                    if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_i64);
                    return;
                }
                if (all_f64) {
                    // Exact IEEE-754 Lua math.min/max: preserves first NaN and -0.0 via ordered `ucomisd + cmova`!
                    try e.loadRegBits(ins.a + 1, .rax);
                    try e.a.movqXmmReg(x.xmm0, .rax);
                    var ai: u16 = 1;
                    while (ai < n_args) : (ai += 1) {
                        try e.loadRegBits(ins.a + 1 + ai, .rcx);
                        try e.a.movqXmmReg(x.xmm1, .rcx);
                        if (is_min) {
                            try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                        } else {
                            try e.a.ucomisdRegReg(x.xmm1, x.xmm0);
                        }
                        try avx2.cmov(e.a, .a, .rax, .rcx);
                        if (ai + 1 < n_args) try e.a.movqXmmReg(x.xmm0, .rax);
                    }
                    if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, ef.tag_f64);
                    return;
                }
                // Leaf-only `cmov` fast path for 2-arg `i64` min/max (G5), general loop fallback for mixed/f64!
                try e.loadReg(ins.a + 1, .rax, .rdx);
                var ai: u16 = 1;
                while (ai < n_args) : (ai += 1) {
                    const slow_mm = try e.a.label();
                    const next_mm = try e.a.label();
                    try e.loadReg(ins.a + 1 + ai, .rcx, .r8);
                    try e.a.cmpRegImm32(.rdx, ef.tag_i64);
                    try e.a.jcc(.ne, slow_mm);
                    try e.a.cmpRegImm32(.r8, ef.tag_i64);
                    try e.a.jcc(.ne, slow_mm);
                    try e.a.cmpRegReg(.rcx, .rax);
                    try avx2.cmov(e.a, if (is_min) .l else .g, .rax, .rcx);
                    try e.a.jmp(next_mm);

                    e.a.bind(slow_mm);
                    // Preserve (rax, rdx) in (rsi, rdx), (rcx, r8) for compare_num
                    try e.a.movRegReg(.rsi, .rax);
                    try e.a.push(.rax);
                    try e.a.push(.rdx);
                    try e.a.push(.rcx);
                    try e.a.push(.r8);
                    try rt.call(e.a, e.t.compare_num);
                    try e.a.pop(.r8);
                    try e.a.pop(.rcx);
                    try e.a.pop(.rdx);
                    try e.a.pop(.r9); // old best bits
                    // compare_num returns -1 if old < cand, 1 if old > cand, 0 if eq, 2 if NaN
                    try e.a.cmpRegImm32(.rax, if (is_min) 1 else -1);
                    try e.a.movRegReg(.rax, .r9);
                    try e.a.jcc(.ne, next_mm);
                    try e.a.movRegReg(.rax, .rcx);
                    try e.a.movRegReg(.rdx, .r8);
                    e.a.bind(next_mm);
                }
                if (n_want >= 1) try e.storeReg(ins.a, .rax, .rdx);
                return;
            },
            .math_fmod => return error.Unsupported,
            .none => {},
            else => return error.Unsupported,
        }

        // User function / closure call!
        const fm = e.cur_pi.pc_call_fns[pc];
        const ntargets = @popCount(fm);
        const known_fn = !(ins.a < e.cur_pi.is_captured.len and e.cur_pi.is_captured[ins.a]) and
            e.regTagsAt(pc, ins.a) == ef.m_fn;

        // Flow-sensitive static single-target user function inline (0 guard branches, 0 dead fallback!)
        if (ntargets == 1 and known_fn) {
            const pid: u16 = @intCast(@ctz(fm));
            if (e.canInlineHere(pid, n_args, ins, pc)) {
                try e.emitInlinedCall(pid, ins.a, pc, ins.a, n_args, n_want, true);
                return;
            }
            try e.emitOutOfLineCall(pc, ins.a, pid, n_args, n_want, dyn_prefix);
            return;
        }

        if (!known_fn) {
            // Verify target is TAG_FN before calling
            try e.loadReg(ins.a, .rax, .rdx);
            const fn_ok = try e.a.label();
            try e.a.cmpRegImm32(.rdx, ef.tag_fn);
            try e.a.jcc(.e, fn_ok);
            try e.emitTypeFault(pc, ins.a, .rdx, "attempt to call");
            e.a.bind(fn_ok);
        }

        if (ntargets == 1) {
            const pid: u16 = @intCast(@ctz(fm));
            if (e.canInlineHere(pid, n_args, ins, pc)) {
                // Guard proto_id == pid (100% sound even if dynamic closure flowed in!)
                const inline_slow = try e.a.label();
                const inline_done = try e.a.label();
                try e.a.cmpQwordMemImm8(.rax, 0, @intCast(pid));
                try e.a.jcc(.ne, inline_slow);
                try e.emitInlinedCall(pid, ins.a, pc, ins.a, n_args, n_want, false);
                try e.a.jmp(inline_done);
                e.a.bind(inline_slow);
                try e.emitOutOfLineCall(pc, ins.a, null, n_args, n_want, dyn_prefix);
                e.a.bind(inline_done);
            } else {
                try e.emitOutOfLineCall(pc, ins.a, pid, n_args, n_want, dyn_prefix);
            }
            return;
        }

        if (ntargets >= 2 and ntargets <= cfg.max_small_set) {
            // G5: Guarded small-set (`<= 8`) branch dispatch (NEVER eager all-arm cmov!)
            const disp_done = try e.a.label();
            var m = fm;
            while (m != 0) {
                const pid: u16 = @intCast(@ctz(m));
                m &= m - 1;
                const next_arm = try e.a.label();
                try e.loadRegBits(ins.a, .rax);
                try e.a.cmpQwordMemImm8(.rax, 0, @intCast(pid));
                try e.a.jcc(.ne, next_arm);
                if (e.canInlineBudget(pid, n_args, ins, pc, ntargets)) {
                    try e.emitInlinedCall(pid, ins.a, pc, ins.a, n_args, n_want, false);
                } else {
                    try e.emitOutOfLineCall(pc, ins.a, pid, n_args, n_want, dyn_prefix);
                }
                try e.a.jmp(disp_done);
                e.a.bind(next_arm);
            }
            // Sound fallback for any dynamic closure outside static set
            try e.emitOutOfLineCall(pc, ins.a, null, n_args, n_want, dyn_prefix);
            e.a.bind(disp_done);
            return;
        }

        // General indirect closure call
        try e.emitOutOfLineCall(pc, ins.a, null, n_args, n_want, dyn_prefix);
    }
};

pub fn program(
    a: *A,
    mem: std.mem.Allocator,
    prog: *ef.Program,
    plans: *const pl.PlanSet,
    path: []const u8,
    options: *Options,
) !void {
    try a.code.ensureTotalCapacityPrecise(a.gpa, 32768 + 160 * prog.ops);
    try a.labels.ensureTotalCapacityPrecise(a.gpa, 1024 + 8 * prog.ops);
    try a.fixups.ensureTotalCapacityPrecise(a.gpa, 1024 + 6 * prog.ops);

    const proto_labels = try mem.alloc(L, prog.protos.len);
    const proto_needed = try mem.alloc(bool, prog.protos.len);
    for (0..prog.protos.len) |i| {
        proto_labels[i] = try a.label();
        proto_needed[i] = (i == 0);
    }
    const str_data_labels = try mem.alloc(L, prog.strings.len);
    for (0..prog.strings.len) |i| str_data_labels[i] = try a.label();

    const main_nregs: i32 = @intCast(@max(@as(usize, prog.protos[0].proto.num_registers), 1));
    var cursor: i32 = main_regs_top - (main_nregs + @as(i32, @intCast(max_inline_depth * max_inline_regs)) + 8) * 16;
    for (prog.sites) |*s| {
        if ((s.proto_id == 0 or !prog.protos[s.proto_id].effect.is_recursive) and (s.lifetime == .loop_scratch or s.lifetime == .fn_scratch)) {
            cursor -= 8;
            s.scratch_hdr_off = cursor;
        }
    }
    const main_frame_sub = align16(-cursor) + 16;

    var e = Emitter{
        .a = a,
        .mem = mem,
        .prog = prog,
        .plans = plans,
        .path = path,
        .print = try rt.Labels.init(a),
        .l = try cli.Labels.init(a),
        .al = try alloc.Labels.init(a),
        .t = try trt.Labels.init(a),
        .vrt = try vec.VecRuntime.init(a),
        .xrt_lbls = try xrt.Labels.init(a),
        .faults = fault.FaultTable.init(mem),
        .finish = try a.label(),
        .oom_lbl = try a.label(),
        .str_data_labels = str_data_labels,
        .proto_labels = proto_labels,
        .proto_needed = proto_needed,
        .main_frame_sub = main_frame_sub,
        .main_reg_base = main_regs_top - 16,
    };

    try rt.start(a);
    try options.map.end(.startup, a.code.items.len);

    try a.movRegReg(.r12, .rbp);
    try a.subRegImm32(.rsp, main_frame_sub);

    try alloc.leaRegMem(a, .rdi, .r12, arena_off);
    try alloc.leaRegMem(a, .rsi, .r12, stack_buf_off);
    try a.movRegImm32(.rdx, alloc.stack_arena_bytes);
    try rt.call(a, e.al.init_fn);
    try a.xorRegReg(.rax, .rax);
    try a.movMemReg(.r12, print_save_off, .rax);
    try a.movMemReg(.r12, thp_list_off, .rax);

    try e.emitFunction(&prog.protos[0]);

    a.bind(e.finish);
    try avx2.vzeroupper(a);
    try rt.call(a, e.print.flush);
    try a.xorRegReg(.rdi, .rdi);
    try a.jmp(e.print.exit);

    var emitted = try mem.alloc(bool, prog.protos.len);
    @memset(emitted, false);
    emitted[0] = true;
    while (true) {
        var did_any = false;
        for (1..prog.protos.len) |pid| {
            if (e.proto_needed[pid] and !emitted[pid]) {
                emitted[pid] = true;
                did_any = true;
                try e.emitFunction(&prog.protos[pid]);
            }
        }
        if (!did_any) break;
    }
    try options.map.end(.body, a.code.items.len);

    try e.al.emit(a);
    try e.t.emit(a, e.al);
    try e.vrt.emit(a);
    try e.xrt_lbls.emit(a, prog, e.l, e.print, e.al, e.t, thp_list_off);

    const oom_msg = try a.label();
    a.bind(e.oom_lbl);
    try avx2.vzeroupper(a);
    const oom_regs_ok = try a.label();
    try a.cmpQwordMemImm8(.r12, print_save_off, 0);
    try a.jcc(.e, oom_regs_ok);
    try a.movRegMem(.r13, .r12, print_save_off + 8);
    try a.movRegMem(.r14, .r12, print_save_off + 16);
    try a.movRegMem(.r15, .r12, print_save_off + 24);
    try a.movMemImm32(.r12, print_save_off, 0);
    a.bind(oom_regs_ok);
    try a.movRegReg(.rbp, .r12);
    try cli.span(a, oom_msg, "OutOfMemory\n".len);
    try rt.call(a, e.l.write);
    try a.movRegImm32(.rdi, 1);
    try a.jmp(e.print.exit);
    a.bind(oom_msg);
    try rt.raw(a, "OutOfMemory\n");

    try e.faults.emit(a, e.l, e.print, print_save_off, path.len);
    try cli.stderr(a, e.l.write);

    a.bind(e.l.parse);
    try @import("cli_number_parse.zig").emit(a, true);

    try cli.show(a, e.l, e.print, true);
    try rt.renderers(a, e.print, .{ .integer = true, .span = true, .direct_span = true, .floats = 1 });

    // ALWAYS release THP mappings then destroy arena on EVERY exit (normal, print error, OOM, fault)!
    a.bind(e.print.exit);
    try a.push(.rdi);
    try rt.call(a, e.xrt_lbls.rt_thp_destroy);
    try alloc.leaRegMem(a, .rdi, .r12, arena_off);
    try rt.call(a, e.al.destroy);
    try a.pop(.rdi);
    var os = e.print;
    os.exit = try a.label();
    try a.jmp(os.exit);
    try rt.linux(a, os);
    try options.map.end(.shared, a.code.items.len);

    a.bind(e.l.nil);
    try rt.raw(a, "nil");
    a.bind(e.l.yes);
    try rt.raw(a, "true");
    a.bind(e.l.no);
    try rt.raw(a, "false");
    a.bind(e.l.error_path);
    try rt.raw(a, cli.prefix);
    a.bind(e.l.path);
    try rt.raw(a, path);
    try rt.raw(a, ":");

    const table_bytes: usize = prog.strings.len * 8;
    a.bind(e.xrt_lbls.str_table_lbl);
    var str_rel: usize = table_bytes;
    for (prog.strings) |s| {
        const rel_i32: i32 = @intCast(str_rel);
        const len_u32: u32 = @intCast(s.len);
        var entry: [8]u8 = undefined;
        std.mem.writeInt(i32, entry[0..4], rel_i32, .little);
        std.mem.writeInt(u32, entry[4..8], len_u32, .little);
        try rt.raw(a, &entry);
        str_rel += s.len;
    }
    for (prog.strings, 0..) |s, si| {
        a.bind(str_data_labels[si]);
        try rt.raw(a, s);
    }

    try options.map.end(.data, a.code.items.len);
}
