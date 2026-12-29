//! General symbolic Loop Plan analyzer for Phase 3 cross-call-loop-v1.
//!
//! Operates on ANY loop in ANY proto (ZERO benchmark-specific pattern matching):
//! 1. Builds a bounded symbolic expression DAG (`VecLoopPlan`) for counted
//!    `for_num` loops, transparently inlining `can_inline_pure` helpers (depth <= 4)
//!    and converting pure diamond `if` branches into exact ordered `fp_select` /
//!    `int_select` nodes.
//! 2. Builds a `ScalarLoopPlan` for every non-vectorized loop:
//!    - G2b: loop-invariant hoisted `Recip(d)` + 1-entry stateful divisor cache.
//!    - G4: hoisted read-only record fields & callee-saved register pinning (`rbx`,
//!      `r13`, `r14`, `r15`) across inlined and out-of-line non-IO helpers.
//!    - G5/G6: guarded small-set dispatch and strict effect-barrier invalidation.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_live = @import("../../src/bc_liveness.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const cfg = @import("cross_call_loop_cfg.zig");
const ef = @import("cross_call_loop_effects.zig");
const avx2 = @import("cross_call_loop_avx2.zig");

pub const max_vec_nodes: usize = 96;
pub const max_vec_stores: usize = 4;
pub const max_vec_reduces: usize = 4;
pub const max_vec_reads: usize = 8;
pub const max_vec_invs: usize = 16;
pub const max_vec_divs: usize = 4;
pub const max_hoisted_divs: usize = 8;
pub const max_hoisted_fields: usize = 12;
pub const max_hoisted_arrs: usize = 8;
pub const max_ver_checks: usize = 16;
pub const max_pinned_regs: usize = 3;
pub const max_fp_pinned_regs: usize = 6;

pub const BoundSource = union(enum) {
    const_val: i64,
    hoisted_field: u8,
    inv_reg: u16,
};

pub const IdxRange = union(enum) {
    none,
    iv_offset: i32,
    mod_zero_based: BoundSource,
    one_to_bound: BoundSource,
    const_idx: i64,
};

pub const VerBoundCheck = struct {
    arr_slot: u8,
    range: IdxRange,
};

pub const NodeIdx = u8;
pub const no_node: NodeIdx = 0xff;

pub const ValKind = enum(u8) { int64, float64 };

pub const InvSource = union(enum) {
    reg: u16,
    const_i64: i64,
    const_f64: f64,
    upval: u16,
    /// Read-only field `tbl_reg.str_id` hoisted from an invariant record/table!
    field: struct { tbl_reg: u16, str_id: u32 },
};

pub const InvSlot = struct {
    src: InvSource,
    kind: ValKind,
    narrow_i32: bool = false,
};

pub const ArrRead = struct {
    arr_inv: u8, // index into plan.arr_regs
    off: i8,
    kind: ValKind,
    narrow_i32: bool = false,
};

pub const VecDivisor = struct {
    inv_idx: u8, // index into plan.invs
    fault_line: u32,
};

pub const CmpKind = enum(u8) { lt, le, gt, ge, eq, ne };

pub const NodeOp = union(enum) {
    ind_var, // loop counter i (i64)
    inv: u8, // index into plan.invs
    arr_load: u8, // index into plan.reads
    int_add: struct { a: NodeIdx, b: NodeIdx },
    int_sub: struct { a: NodeIdx, b: NodeIdx },
    int_mul: struct { a: NodeIdx, b: NodeIdx, narrow_i32: bool },
    int_neg: NodeIdx,
    int_abs: NodeIdx,
    int_band: struct { a: NodeIdx, b: NodeIdx },
    int_bor: struct { a: NodeIdx, b: NodeIdx },
    int_bxor: struct { a: NodeIdx, b: NodeIdx },
    int_shl_k: struct { a: NodeIdx, shift: u6 },
    int_shr_k: struct { a: NodeIdx, shift: u6 },
    int_fdiv: struct { a: NodeIdx, div_idx: u8 },
    int_fmod: struct { a: NodeIdx, div_idx: u8 },
    int_select: struct { cmp: CmpKind, cl: NodeIdx, cr: NodeIdx, vt: NodeIdx, vf: NodeIdx },
    fp_add: struct { a: NodeIdx, b: NodeIdx },
    fp_sub: struct { a: NodeIdx, b: NodeIdx },
    fp_mul: struct { a: NodeIdx, b: NodeIdx },
    fp_div: struct { a: NodeIdx, b: NodeIdx },
    fp_neg: NodeIdx,
    fp_abs: NodeIdx,
    fp_sqrt: NodeIdx,
    fp_select: struct { cmp: CmpKind, cl: NodeIdx, cr: NodeIdx, vt: NodeIdx, vf: NodeIdx },
    int_to_f64: NodeIdx,
};

pub const VecNode = struct {
    op: NodeOp,
    kind: ValKind,
    narrow_i32: bool = false,
};

pub const VecStore = struct {
    arr_inv: u8, // index into plan.arr_regs
    off: i8,
    val: NodeIdx,
    kind: ValKind,
};

pub const ReduceKind = enum(u8) {
    i64_add,
    i64_sub,
    i64_xor,
    f64_ordered_add,
};

pub const VecReduce = struct {
    acc_reg: u16,
    kind: ReduceKind,
    val: NodeIdx,
    rhs_is_fp: bool = false,
};

pub const VecLoopPlan = struct {
    proto_id: u16,
    loop_idx: u16,
    for_base: u16,
    header_pc: u32,
    end_pc: u32,
    arr_regs: [8]u16 = @splat(0),
    arr_count: u8 = 0,
    invs: [max_vec_invs]InvSlot = undefined,
    inv_count: u8 = 0,
    reads: [max_vec_reads]ArrRead = undefined,
    read_count: u8 = 0,
    divs: [max_vec_divs]VecDivisor = undefined,
    div_count: u8 = 0,
    nodes: [max_vec_nodes]VecNode = undefined,
    node_count: u8 = 0,
    stores: [max_vec_stores]VecStore = undefined,
    store_count: u8 = 0,
    reduces: [max_vec_reduces]VecReduce = undefined,
    reduce_count: u8 = 0,
    has_fp: bool = false,
    has_int_div: bool = false,
    has_var_div: bool = false,
    has_narrow_mul: bool = false,
    inlined_calls: u8 = 0,

    fn addArr(self: *VecLoopPlan, reg: u16) ?u8 {
        for (self.arr_regs[0..self.arr_count], 0..) |r, i| {
            if (r == reg) return @intCast(i);
        }
        if (self.arr_count >= self.arr_regs.len) return null;
        const idx = self.arr_count;
        self.arr_regs[idx] = reg;
        self.arr_count += 1;
        return idx;
    }

    fn addInv(self: *VecLoopPlan, slot: InvSlot) ?u8 {
        for (self.invs[0..self.inv_count], 0..) |cur, i| {
            if (std.meta.eql(cur.src, slot.src) and cur.kind == slot.kind) return @intCast(i);
        }
        if (self.inv_count >= max_vec_invs) return null;
        const idx = self.inv_count;
        self.invs[idx] = slot;
        self.inv_count += 1;
        return idx;
    }

    fn addRead(self: *VecLoopPlan, r: ArrRead) ?u8 {
        for (self.reads[0..self.read_count], 0..) |cur, i| {
            if (cur.arr_inv == r.arr_inv and cur.off == r.off and cur.kind == r.kind) return @intCast(i);
        }
        if (self.read_count >= max_vec_reads) return null;
        const idx = self.read_count;
        self.reads[idx] = r;
        self.read_count += 1;
        return idx;
    }

    fn addDiv(self: *VecLoopPlan, inv_idx: u8, fault_line: u32) ?u8 {
        for (self.divs[0..self.div_count], 0..) |cur, i| {
            if (cur.inv_idx == inv_idx) return @intCast(i);
        }
        if (self.div_count >= max_vec_divs) return null;
        const idx = self.div_count;
        self.divs[idx] = .{ .inv_idx = inv_idx, .fault_line = fault_line };
        self.div_count += 1;
        self.has_int_div = true;
        return idx;
    }

    fn addNode(self: *VecLoopPlan, node: VecNode) ?NodeIdx {
        if (self.node_count >= max_vec_nodes) return null;
        const idx = self.node_count;
        self.nodes[idx] = node;
        self.node_count += 1;
        if (node.kind == .float64) self.has_fp = true;
        return idx;
    }
};

pub const HoistedDiv = struct {
    pc: u32,
    divisor_reg: u16,
    is_const: bool = false,
    const_val: i64 = 0,
    is_stateful_cache: bool = false,
    fault_line: u32 = 1,
    cache_slot: u8 = 0,
};

pub const HoistedField = struct {
    tbl_reg: u16,
    str_id: u32,
    tbl_sites: u128 = 0,
    slot_idx: u8,
};

pub const HoistedArr = struct {
    tbl_reg: u16,
    alias_reg: ?u16 = null,
    /// When `field_str_id != 0`, this array lives in hoisted field `(tbl_reg, field_str_id)` (`field_slot_idx`).
    field_str_id: u32 = 0,
    field_slot_idx: u8 = 0xff,
    is_written: bool = false,
    slot_idx: u8,
    /// Access count inside the loop (used to prioritize GPR pinning of versioned `buf` pointers).
    hits: u16 = 0,
    /// Union of table site masks accessing this hoisted array inside the loop.
    sites_mask: u128 = 0,
    /// Preheader-versioned array mode (0 = not versioned, 1 = unboxed_i64, 2 = unboxed_f64, 3 = boxed9).
    ver_mode: u8 = 0,
};

pub const ScalarLoopPlan = struct {
    proto_id: u16,
    loop_idx: u16,
    header_pc: u32,
    end_pc: u32,
    has_call: bool = false,
    has_out_of_line_call: bool = false,
    has_small_set_dispatch: bool = false,
    has_stateful_effect: bool = false,
    has_io: bool = false,
    has_branch: bool = false,
    has_leaf_cmov: bool = false,
    has_fp_loop: bool = false,
    has_neg_const_div: bool = false,
    const_div_count: u8 = 0,
    written_sites: u128 = 0,
    hoisted_divs: [max_hoisted_divs]HoistedDiv = undefined,
    hoisted_div_count: u8 = 0,
    hoisted_fields: [max_hoisted_fields]HoistedField = undefined,
    hoisted_field_count: u8 = 0,
    /// Up to 3 read-only (or runtime-alias-guarded) dense array registers hoisted across loop/calls.
    hoisted_arrs: [max_hoisted_arrs]HoistedArr = undefined,
    hoisted_arr_count: u8 = 0,
    /// Up to 3 hot scalar loop-carried i64 or invariant table registers pinned in callee-saved GPRs (`r13`, `r14`, `r15`).
    pinned_regs: [max_pinned_regs]u16 = @splat(0),
    pinned_tags: [max_pinned_regs]u8 = @splat(ef.tag_i64),
    pinned_live_in: [max_pinned_regs]bool = @splat(true),
    pinned_live_out: [max_pinned_regs]bool = @splat(true),
    pinned_count: u8 = 0,
    /// Up to 6 hot scalar f64 registers pinned in XMM6..XMM11 (zero stack traffic in pure/inlined loops).
    fp_pinned_regs: [max_fp_pinned_regs]u16 = @splat(0),
    fp_pinned_live_in: [max_fp_pinned_regs]bool = @splat(true),
    fp_pinned_live_out: [max_fp_pinned_regs]bool = @splat(true),
    fp_pinned_count: u8 = 0,
    /// Preheader-versioned hoisted arrays & proved bounds checks (for zero-check fast loops + general fallback).
    ver_checks: [max_ver_checks]VerBoundCheck = undefined,
    ver_check_count: u8 = 0,
    ver_arr_mask: u8 = 0,

    pub fn hasVerCheck(self: *const ScalarLoopPlan, arr_slot: u8, range: IdxRange) bool {
        if (range == .none or range == .mod_zero_based) return false;
        for (self.ver_checks[0..self.ver_check_count]) |vc| {
            if (vc.arr_slot == arr_slot and std.meta.eql(vc.range, range)) return true;
        }
        return false;
    }
};

pub const PlanSet = struct {
    vec_plans: []VecLoopPlan,
    scalar_plans: []ScalarLoopPlan,

    pub fn findVec(self: *const PlanSet, proto_id: u16, header_pc: u32) ?*const VecLoopPlan {
        for (self.vec_plans) |*vp| {
            if (vp.proto_id == proto_id and vp.header_pc == header_pc) return vp;
        }
        return null;
    }

    pub fn findScalar(self: *const PlanSet, proto_id: u16, header_pc: u32) ?*const ScalarLoopPlan {
        for (self.scalar_plans) |*sp| {
            if (sp.proto_id == proto_id and sp.header_pc == header_pc) return sp;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Symbolic value lattice for general VecLoopPlan extraction
// ---------------------------------------------------------------------------
const SymVal = union(enum) {
    unknown,
    node: NodeIdx,
    /// `i + off` (constant offset from loop induction variable)
    idx_off: i8,
    /// Loop-invariant table register (for `arr[i+off]` or `p.field`)
    inv_tbl: u16,
    /// Constant integer (for shifts, index offsets, divisors)
    const_int: i64,
    /// Constant float
    const_flt: f64,
    /// Exact single proto id (for pure helper inlining)
    fn_proto: u16,
    /// Known pure math builtin (`math.abs`, `math.sqrt`, `math.min`, `math.max`)
    builtin: ef.Builtin,
    /// Pending reduction update `acc_reg op= rhs`
    red_expr: struct { acc_reg: u16, kind: ReduceKind, rhs: NodeIdx },
};

const SymEnv = struct {
    prog: *const ef.Program,
    pr: *const ef.ProtoInfo,
    plan: *VecLoopPlan,
    mod_regs: *const [256]bool,
    for_var: u16,
    vals: [256]SymVal,
    written_regs: [256]bool,

    fn asNode(self: *SymEnv, v: SymVal, prefer_fp: bool) ?NodeIdx {
        switch (v) {
            .node => |ni| return ni,
            .idx_off => |off| {
                const iv = self.plan.addNode(.{ .op = .ind_var, .kind = .int64 }) orelse return null;
                if (off == 0) {
                    if (prefer_fp) return self.plan.addNode(.{ .op = .{ .int_to_f64 = iv }, .kind = .float64 });
                    return iv;
                }
                const ci = self.plan.addInv(.{ .src = .{ .const_i64 = off }, .kind = .int64, .narrow_i32 = true }) orelse return null;
                const cn = self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = .int64, .narrow_i32 = true }) orelse return null;
                const sum = self.plan.addNode(.{ .op = .{ .int_add = .{ .a = iv, .b = cn } }, .kind = .int64 }) orelse return null;
                if (prefer_fp) return self.plan.addNode(.{ .op = .{ .int_to_f64 = sum }, .kind = .float64 });
                return sum;
            },
            .const_int => |iv| {
                if (prefer_fp) {
                    const ci = self.plan.addInv(.{ .src = .{ .const_f64 = @floatFromInt(iv) }, .kind = .float64 }) orelse return null;
                    return self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = .float64 });
                }
                const narrow = iv >= std.math.minInt(i32) and iv <= std.math.maxInt(i32);
                const ci = self.plan.addInv(.{ .src = .{ .const_i64 = iv }, .kind = .int64, .narrow_i32 = narrow }) orelse return null;
                return self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = .int64, .narrow_i32 = narrow });
            },
            .const_flt => |fv| {
                const ci = self.plan.addInv(.{ .src = .{ .const_f64 = fv }, .kind = .float64 }) orelse return null;
                return self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = .float64 });
            },
            else => return null,
        }
    }

    fn promoteF64(self: *SymEnv, ni: NodeIdx) ?NodeIdx {
        if (self.plan.nodes[ni].kind == .float64) return ni;
        if (self.plan.nodes[ni].op == .inv) {
            const iv = self.plan.invs[self.plan.nodes[ni].op.inv];
            switch (iv.src) {
                .reg, .upval, .field => {
                    const ci = self.plan.addInv(.{ .src = iv.src, .kind = .float64, .narrow_i32 = false }) orelse return null;
                    return self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = .float64 });
                },
                .const_i64 => |c| {
                    const ci = self.plan.addInv(.{ .src = .{ .const_f64 = @floatFromInt(c) }, .kind = .float64 }) orelse return null;
                    return self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = .float64 });
                },
                .const_f64 => {},
            }
        }
        return self.plan.addNode(.{ .op = .{ .int_to_f64 = ni }, .kind = .float64 });
    }

    fn loadTblReg(self: *SymEnv, r: u16) ?u16 {
        if (r >= 256) return null;
        if (self.vals[r] == .inv_tbl) return self.vals[r].inv_tbl;
        if (self.vals[r] != .unknown or self.mod_regs[r]) return null;
        // Sound: emitVecLoop preheader runtime-guards every arr_inv for `tag == tag_table`!
        if ((self.pr.reg_tags[r] & ef.m_table) != 0) return r;
        return null;
    }

    fn loadFnReg(self: *SymEnv, r: u16) ?u16 {
        if (r >= 256) return null;
        if (self.vals[r] == .fn_proto) return self.vals[r].fn_proto;
        if (self.vals[r] != .unknown or self.mod_regs[r]) return null;
        if ((self.pr.reg_tags[r] & ef.m_fn) != 0 and @popCount(self.pr.reg_fns[r]) == 1) {
            return @intCast(@ctz(self.pr.reg_fns[r]));
        }
        return null;
    }

    fn loadReg(self: *SymEnv, r: u16, want_fp: bool) ?SymVal {
        if (r >= 256) return null;
        if (self.vals[r] != .unknown) return self.vals[r];
        if (r == self.for_var) return .{ .idx_off = 0 };
        if (self.mod_regs[r]) return null; // modified inside loop -> cannot treat as invariant
        const tags = self.pr.reg_tags[r];
        if ((tags & ef.m_table) != 0 and (tags & ~ef.m_table) == 0) {
            return .{ .inv_tbl = r };
        }
        if ((tags & ef.m_fn) != 0 and @popCount(self.pr.reg_fns[r]) == 1) {
            return .{ .fn_proto = @intCast(@ctz(self.pr.reg_fns[r])) };
        }
        // Loop-invariant numeric register (including polymorphic tonumber(arg[k]) -> versioned in preheader!)
        if ((tags & ef.m_num) != 0) {
            var init_is_fp = false;
            var init_found = false;
            var scan_pc: usize = self.plan.header_pc;
            while (scan_pc > 0) {
                scan_pc -= 1;
                const si = self.pr.proto.code[scan_pc];
                if (si.a == r) {
                    if (si.op == .load_const) {
                        init_is_fp = self.pr.proto.constants[si.b].isFloat();
                        init_found = true;
                    } else if (si.op == .load_int) {
                        init_is_fp = false;
                        init_found = true;
                    }
                    break;
                }
            }
            const is_fp = want_fp or (if (init_found) init_is_fp else ((tags & ef.m_f64) != 0 and (tags & ef.m_i64) == 0));
            const k: ValKind = if (is_fp) .float64 else .int64;
            const narrow = (!is_fp) and self.pr.reg_narrow_i32[r];
            const ci = self.plan.addInv(.{ .src = .{ .reg = r }, .kind = k, .narrow_i32 = narrow }) orelse return null;
            const ni = self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = k, .narrow_i32 = narrow }) orelse return null;
            return .{ .node = ni };
        }
        return null;
    }

    fn evalBin(self: *SymEnv, op: bc.OpCode, va: SymVal, vb: SymVal, fault_line: u32) ?SymVal {
        // Check index offset arithmetic: (i + off) + const
        if (op == .add or op == .add_rk or op == .add_kr) {
            if (va == .idx_off and vb == .const_int) {
                const s = @as(i64, va.idx_off) + vb.const_int;
                if (s >= -8 and s <= 8) return .{ .idx_off = @intCast(s) };
            }
            if (vb == .idx_off and va == .const_int) {
                const s = @as(i64, vb.idx_off) + va.const_int;
                if (s >= -8 and s <= 8) return .{ .idx_off = @intCast(s) };
            }
        } else if (op == .sub or op == .sub_rk) {
            if (va == .idx_off and vb == .const_int) {
                const s = @as(i64, va.idx_off) - vb.const_int;
                if (s >= -8 and s <= 8) return .{ .idx_off = @intCast(s) };
            }
        }

        const is_div = (op == .div or op == .div_rk or op == .div_kr);
        const a_is_fp = (va == .const_flt) or (va == .node and self.plan.nodes[va.node].kind == .float64);
        const b_is_fp = (vb == .const_flt) or (vb == .node and self.plan.nodes[vb.node].kind == .float64);
        const use_fp = is_div or a_is_fp or b_is_fp;

        if (op == .idiv or op == .idiv_rk or op == .idiv_kr or op == .mod or op == .mod_rk or op == .mod_kr) {
            if (use_fp) return null; // keep float idiv/mod on scalar path
            const na = self.asNode(va, false) orelse return null;
            const nb = self.asNode(vb, false) orelse return null;
            // Divisor must be an invariant node!
            if (self.plan.nodes[nb].op != .inv) return null;
            const d_inv_idx = self.plan.nodes[nb].op.inv;
            if (self.plan.invs[d_inv_idx].src != .const_i64) self.plan.has_var_div = true;
            const d_idx = self.plan.addDiv(d_inv_idx, fault_line) orelse return null;
            const is_mod = (op == .mod or op == .mod_rk or op == .mod_kr);
            const res = self.plan.addNode(.{
                .op = if (is_mod) .{ .int_fmod = .{ .a = na, .div_idx = d_idx } } else .{ .int_fdiv = .{ .a = na, .div_idx = d_idx } },
                .kind = .int64,
            }) orelse return null;
            return .{ .node = res };
        }

        if (op == .shl or op == .shl_rk or op == .shr or op == .shr_rk) {
            if (vb != .const_int or vb.const_int < 0 or vb.const_int > 63) return null;
            const na = self.asNode(va, false) orelse return null;
            const sh: u6 = @intCast(vb.const_int);
            const is_shl = (op == .shl or op == .shl_rk);
            const res = self.plan.addNode(.{
                .op = if (is_shl) .{ .int_shl_k = .{ .a = na, .shift = sh } } else .{ .int_shr_k = .{ .a = na, .shift = sh } },
                .kind = .int64,
            }) orelse return null;
            return .{ .node = res };
        }

        if (use_fp) {
            const na0 = self.asNode(va, true) orelse return null;
            const nb0 = self.asNode(vb, true) orelse return null;
            const na = self.promoteF64(na0) orelse return null;
            const nb = self.promoteF64(nb0) orelse return null;
            const nop: NodeOp = switch (op) {
                .add, .add_rk, .add_kr => .{ .fp_add = .{ .a = na, .b = nb } },
                .sub, .sub_rk, .sub_kr => .{ .fp_sub = .{ .a = na, .b = nb } },
                .mul, .mul_rk, .mul_kr => .{ .fp_mul = .{ .a = na, .b = nb } },
                .div, .div_rk, .div_kr => .{ .fp_div = .{ .a = na, .b = nb } },
                else => return null,
            };
            return .{ .node = self.plan.addNode(.{ .op = nop, .kind = .float64 }) orelse return null };
        } else {
            const na = self.asNode(va, false) orelse return null;
            const nb = self.asNode(vb, false) orelse return null;
            const narrow_pair = self.plan.nodes[na].narrow_i32 and self.plan.nodes[nb].narrow_i32;
            const nop: NodeOp = switch (op) {
                .add, .add_rk, .add_kr => .{ .int_add = .{ .a = na, .b = nb } },
                .sub, .sub_rk, .sub_kr => .{ .int_sub = .{ .a = na, .b = nb } },
                .mul, .mul_rk, .mul_kr => blk: {
                    if (narrow_pair) self.plan.has_narrow_mul = true;
                    break :blk .{ .int_mul = .{ .a = na, .b = nb, .narrow_i32 = narrow_pair } };
                },
                .band, .band_rk => .{ .int_band = .{ .a = na, .b = nb } },
                .bor, .bor_rk => .{ .int_bor = .{ .a = na, .b = nb } },
                .bxor, .bxor_rk => .{ .int_bxor = .{ .a = na, .b = nb } },
                else => return null,
            };
            return .{ .node = self.plan.addNode(.{ .op = nop, .kind = .int64 }) orelse return null };
        }
    }

    fn evalMathBuiltin(self: *SymEnv, bi: ef.Builtin, args: []const SymVal) ?SymVal {
        switch (bi) {
            .math_abs => {
                if (args.len != 1) return null;
                const a0 = args[0];
                const is_fp = (a0 == .const_flt) or (a0 == .node and self.plan.nodes[a0.node].kind == .float64);
                const na = self.asNode(a0, is_fp) orelse return null;
                if (is_fp or self.plan.nodes[na].kind == .float64) {
                    const nf = self.promoteF64(na) orelse return null;
                    return .{ .node = self.plan.addNode(.{ .op = .{ .fp_abs = nf }, .kind = .float64 }) orelse return null };
                } else {
                    return .{ .node = self.plan.addNode(.{ .op = .{ .int_abs = na }, .kind = .int64 }) orelse return null };
                }
            },
            .math_sqrt => {
                if (args.len != 1) return null;
                const na = self.promoteF64(self.asNode(args[0], true) orelse return null) orelse return null;
                return .{ .node = self.plan.addNode(.{ .op = .{ .fp_sqrt = na }, .kind = .float64 }) orelse return null };
            },
            .math_min, .math_max => {
                if (args.len < 2) return null;
                const cmp: CmpKind = if (bi == .math_min) .lt else .gt;
                var best = args[0];
                for (args[1..]) |cand| {
                    // Exact Lua semantics: if cand < best then best = cand end (NaN keeps best!)
                    const sel = self.buildSelect(cmp, cand, best, cand, best) orelse return null;
                    best = .{ .node = sel };
                }
                return best;
            },
            else => return null,
        }
    }

    fn evalPureRange(
        self: *SymEnv,
        p: *const bc.Proto,
        cp: *const ef.ProtoInfo,
        vals: []SymVal,
        modified: []bool,
        start_pc: usize,
        end_pc: usize,
        depth: u8,
        allow_loop_load: bool,
    ) ?void {
        if (depth >= 4 or end_pc < start_pc or end_pc - start_pc > 24) return null;
        const max_r = vals.len;
        var pc = start_pc;
        while (pc < end_pc) {
            const ins = p.code[pc];
            const line = if (pc < p.spans.len) p.spans[pc].line else 1;
            const loadVal = struct {
                fn f(env: *SymEnv, vs: []SymVal, r: u16, allow_ll: bool) ?SymVal {
                    if (r >= vs.len) return null;
                    if (vs[r] != .unknown) return vs[r];
                    if (allow_ll) return env.loadReg(r, false);
                    return null;
                }
            }.f;
            switch (ins.op) {
                .move => {
                    if (ins.a >= max_r or ins.b >= max_r) return null;
                    vals[ins.a] = loadVal(self, vals, ins.b, allow_loop_load) orelse return null;
                    modified[ins.a] = true;
                    pc += 1;
                },
                .load_int => {
                    if (ins.a >= max_r) return null;
                    vals[ins.a] = .{ .const_int = ins.aux };
                    modified[ins.a] = true;
                    pc += 1;
                },
                .load_const => {
                    if (ins.a >= max_r) return null;
                    const k = p.constants[ins.b];
                    if (k.isInt()) vals[ins.a] = .{ .const_int = k.asInt() } else if (k.isFloat()) vals[ins.a] = .{ .const_flt = k.asFloat() } else return null;
                    modified[ins.a] = true;
                    pc += 1;
                },
                .get_global => {
                    if (ins.a >= max_r) return null;
                    const bi = cp.pc_builtin[pc];
                    if (bi == .math_tbl) {
                        vals[ins.a] = .{ .builtin = .math_tbl };
                        modified[ins.a] = true;
                        pc += 1;
                    } else return null;
                },
                .get_field => {
                    if (ins.a >= max_r or ins.b >= max_r) return null;
                    const pbi = cp.pc_builtin[pc];
                    if (pbi == .math_tbl) {
                        const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                        const bi: ef.Builtin = if (std.mem.eql(u8, fname, "abs"))
                            .math_abs
                        else if (std.mem.eql(u8, fname, "sqrt"))
                            .math_sqrt
                        else if (std.mem.eql(u8, fname, "min"))
                            .math_min
                        else if (std.mem.eql(u8, fname, "max"))
                            .math_max
                        else
                            return null;
                        vals[ins.a] = .{ .builtin = bi };
                        modified[ins.a] = true;
                        pc += 1;
                    } else if (allow_loop_load and ins.b < self.mod_regs.len and !self.mod_regs[ins.b]) {
                        const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                        const sid_str = self.prog.internString(fname) orelse return null;
                        const ft = cp.reg_tags[ins.a];
                        if ((ft & ef.m_num) == 0) return null;
                        const is_fp = (ft & ef.m_f64) != 0 and (ft & ef.m_i64) == 0;
                        const ci = self.plan.addInv(.{ .src = .{ .field = .{ .tbl_reg = ins.b, .str_id = sid_str } }, .kind = if (is_fp) .float64 else .int64 }) orelse return null;
                        const ni = self.plan.addNode(.{ .op = .{ .inv = ci }, .kind = if (is_fp) .float64 else .int64 }) orelse return null;
                        vals[ins.a] = .{ .node = ni };
                        modified[ins.a] = true;
                        pc += 1;
                    } else return null;
                },
                .neg => {
                    if (ins.a >= max_r or ins.b >= max_r) return null;
                    const v = loadVal(self, vals, ins.b, allow_loop_load) orelse return null;
                    const vn = self.asNode(v, false) orelse return null;
                    const k = self.plan.nodes[vn].kind;
                    const rn = self.plan.addNode(.{
                        .op = if (k == .float64) .{ .fp_neg = vn } else .{ .int_neg = vn },
                        .kind = k,
                    }) orelse return null;
                    vals[ins.a] = .{ .node = rn };
                    modified[ins.a] = true;
                    pc += 1;
                },
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr => {
                    if (ins.a >= max_r or ins.b >= max_r or ins.c >= max_r) return null;
                    const vb = loadVal(self, vals, ins.b, allow_loop_load) orelse return null;
                    const vc = loadVal(self, vals, ins.c, allow_loop_load) orelse return null;
                    vals[ins.a] = self.evalBin(ins.op, vb, vc, line) orelse return null;
                    modified[ins.a] = true;
                    pc += 1;
                },
                .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    if (ins.a >= max_r or ins.b >= max_r) return null;
                    const vb = loadVal(self, vals, ins.b, allow_loop_load) orelse return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    vals[ins.a] = self.evalBin(ins.op, vb, kv, line) orelse return null;
                    modified[ins.a] = true;
                    pc += 1;
                },
                .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr => {
                    if (ins.a >= max_r or ins.b >= max_r) return null;
                    const vb = loadVal(self, vals, ins.b, allow_loop_load) orelse return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    vals[ins.a] = self.evalBin(ins.op, kv, vb, line) orelse return null;
                    modified[ins.a] = true;
                    pc += 1;
                },
                .call => {
                    if (ins.c != 1 or ins.b > 8 or ins.a >= max_r) return null;
                    var sub_args: [8]SymVal = undefined;
                    for (0..ins.b) |ai| {
                        sub_args[ai] = loadVal(self, vals, ins.a + 1 + @as(u16, @intCast(ai)), allow_loop_load) orelse return null;
                    }
                    const bi = cp.pc_builtin[pc];
                    if (bi != .none) {
                        vals[ins.a] = self.evalMathBuiltin(bi, sub_args[0..ins.b]) orelse return null;
                        modified[ins.a] = true;
                        pc += 1;
                    } else if (vals[ins.a] == .builtin) {
                        vals[ins.a] = self.evalMathBuiltin(vals[ins.a].builtin, sub_args[0..ins.b]) orelse return null;
                        modified[ins.a] = true;
                        pc += 1;
                    } else {
                        const fm = cp.pc_call_fns[pc];
                        if (@popCount(fm) != 1) return null;
                        const sub_id: u16 = @intCast(@ctz(fm));
                        vals[ins.a] = self.inlinePureHelper(sub_id, sub_args[0..ins.b], depth + 1) orelse return null;
                        self.plan.inlined_calls += 1;
                        modified[ins.a] = true;
                        pc += 1;
                    }
                },
                .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n => {
                    const next_pc = self.evalDiamond(p, cp, vals, modified, pc, end_pc, depth + 1, allow_loop_load) orelse return null;
                    pc = next_pc;
                },
                else => return null,
            }
        }
    }

    /// Evaluate a bounded multi-op pure diamond `if cond then <then_span> [else <else_span>] end`
    /// and merge all modified registers via exact `buildSelect`. Returns `join_pc` or `null`.
    fn evalDiamond(
        self: *SymEnv,
        p: *const bc.Proto,
        cp: *const ef.ProtoInfo,
        vals: []SymVal,
        modified: []bool,
        pc: usize,
        limit_pc: usize,
        depth: u8,
        allow_loop_load: bool,
    ) ?usize {
        if (depth >= 4) return null;
        const ins = p.code[pc];
        const on_true = (ins.a & 1) != 0;
        const target = cfg.jumpTarget(ins, pc);
        if (on_true or target <= pc + 1 or target > limit_pc) return null;
        const cmp_base: CmpKind = switch (ins.op) {
            .jlt, .jlt_k => .lt,
            .jle, .jle_k => .le,
            .jgt, .jgt_k => .gt,
            .jge, .jge_k => .ge,
            .jeq, .jeq_n => .eq,
            else => return null,
        };
        if (ins.b >= vals.len) return null;
        const vl = if (vals[ins.b] != .unknown) vals[ins.b] else (if (allow_loop_load) (self.loadReg(ins.b, false) orelse return null) else return null);
        const vl_fp = (vl == .const_flt) or (vl == .node and self.plan.nodes[vl.node].kind == .float64);
        const vr: SymVal = switch (ins.op) {
            .jlt, .jle, .jgt, .jge, .jeq => blk: {
                if (ins.c >= vals.len) return null;
                if (vals[ins.c] != .unknown) break :blk vals[ins.c];
                if (allow_loop_load) break :blk self.loadReg(ins.c, vl_fp) orelse return null;
                return null;
            },
            else => blk: {
                const k = p.constants[ins.c];
                break :blk if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
            },
        };

        var then_end = target;
        var else_start = target;
        var join_pc = target;
        if (target >= pc + 2 and p.code[target - 1].op == .jmp) {
            const j_tgt = cfg.jumpTarget(p.code[target - 1], target - 1);
            if (j_tgt < target or j_tgt > limit_pc) return null;
            then_end = target - 1;
            else_start = target;
            join_pc = j_tgt;
        }
        if (then_end - (pc + 1) > 16 or join_pc - else_start > 16) return null;

        var then_vals: [256]SymVal = @splat(.unknown);
        var else_vals: [256]SymVal = @splat(.unknown);
        var then_mod: [256]bool = @splat(false);
        var else_mod: [256]bool = @splat(false);
        const n = vals.len;
        @memcpy(then_vals[0..n], vals);
        @memcpy(else_vals[0..n], vals);

        self.evalPureRange(p, cp, then_vals[0..n], then_mod[0..n], pc + 1, then_end, depth, allow_loop_load) orelse return null;
        if (else_start < join_pc) {
            self.evalPureRange(p, cp, else_vals[0..n], else_mod[0..n], else_start, join_pc, depth, allow_loop_load) orelse return null;
        }

        // Merge every modified register with buildSelect!
        // Note: temporary registers written only in one arm and not live before the diamond
        // (i.e. vals[r] == .unknown and not a loop-live reg) can safely stay unknown if dead.
        for (0..n) |r| {
            if (!then_mod[r] and !else_mod[r]) continue;
            if (then_mod[r] and else_mod[r]) {
                const vt = then_vals[r];
                const vf = else_vals[r];
                if (vt == .unknown or vf == .unknown) return null;
                if (vt == .builtin or vf == .builtin or vt == .inv_tbl or vf == .inv_tbl) {
                    vals[r] = .unknown;
                    continue;
                }
                const sel = self.buildSelect(cmp_base, vl, vr, vt, vf) orelse return null;
                vals[r] = .{ .node = sel };
                modified[r] = true;
            } else if (then_mod[r]) {
                const old_v = if (vals[r] != .unknown) vals[r] else (if (allow_loop_load) self.loadReg(@intCast(r), false) else null);
                if (old_v) |vf| {
                    const vt = then_vals[r];
                    if (vt == .builtin or vf == .builtin or vt == .inv_tbl or vf == .inv_tbl) {
                        vals[r] = .unknown;
                        continue;
                    }
                    const sel = self.buildSelect(cmp_base, vl, vr, vt, vf) orelse return null;
                    vals[r] = .{ .node = sel };
                    modified[r] = true;
                } else {
                    vals[r] = .unknown;
                }
            } else {
                const old_v = if (vals[r] != .unknown) vals[r] else (if (allow_loop_load) self.loadReg(@intCast(r), false) else null);
                if (old_v) |vt| {
                    const vf = else_vals[r];
                    if (vt == .builtin or vf == .builtin or vt == .inv_tbl or vf == .inv_tbl) {
                        vals[r] = .unknown;
                        continue;
                    }
                    const sel = self.buildSelect(cmp_base, vl, vr, vt, vf) orelse return null;
                    vals[r] = .{ .node = sel };
                    modified[r] = true;
                } else {
                    vals[r] = .unknown;
                }
            }
        }
        return join_pc;
    }

    fn inlinePureHelper(self: *SymEnv, callee_id: u16, arg_vals: []const SymVal, depth: u8) ?SymVal {
        if (depth >= 4) return null;
        const cp = &self.prog.protos[callee_id];
        if (!cp.effect.can_inline_pure) return null;
        const p = cp.proto;
        if (p.num_params > 8 or p.code.len > 64) return null;

        var c_vals: [64]SymVal = @splat(.unknown);
        for (0..@min(arg_vals.len, @as(usize, p.num_params))) |i| {
            c_vals[i] = arg_vals[i];
        }

        var pc: usize = 0;
        while (pc < p.code.len) {
            const ins = p.code[pc];
            const line = if (pc < p.spans.len) p.spans[pc].line else 1;
            switch (ins.op) {
                .move => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    c_vals[ins.a] = c_vals[ins.b];
                    pc += 1;
                },
                .load_int => {
                    if (ins.a >= 64) return null;
                    c_vals[ins.a] = .{ .const_int = ins.aux };
                    pc += 1;
                },
                .load_const => {
                    if (ins.a >= 64) return null;
                    const k = p.constants[ins.b];
                    if (k.isInt()) c_vals[ins.a] = .{ .const_int = k.asInt() } else if (k.isFloat()) c_vals[ins.a] = .{ .const_flt = k.asFloat() } else return null;
                    pc += 1;
                },
                .neg => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    const vn = self.asNode(c_vals[ins.b], false) orelse return null;
                    const k = self.plan.nodes[vn].kind;
                    const rn = self.plan.addNode(.{
                        .op = if (k == .float64) .{ .fp_neg = vn } else .{ .int_neg = vn },
                        .kind = k,
                    }) orelse return null;
                    c_vals[ins.a] = .{ .node = rn };
                    pc += 1;
                },
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr => {
                    if (ins.a >= 64 or ins.b >= 64 or ins.c >= 64) return null;
                    c_vals[ins.a] = self.evalBin(ins.op, c_vals[ins.b], c_vals[ins.c], line) orelse return null;
                    pc += 1;
                },
                .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    c_vals[ins.a] = self.evalBin(ins.op, c_vals[ins.b], kv, line) orelse return null;
                    pc += 1;
                },
                .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    c_vals[ins.a] = self.evalBin(ins.op, kv, c_vals[ins.b], line) orelse return null;
                    pc += 1;
                },
                .get_global => {
                    if (ins.a >= 64) return null;
                    if (cp.pc_builtin[pc] == .math_tbl) {
                        c_vals[ins.a] = .{ .builtin = .math_tbl };
                        pc += 1;
                    } else return null;
                },
                .get_field => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    if (cp.pc_builtin[pc] == .math_tbl) {
                        const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                        const bi: ef.Builtin = if (std.mem.eql(u8, fname, "abs"))
                            .math_abs
                        else if (std.mem.eql(u8, fname, "sqrt"))
                            .math_sqrt
                        else if (std.mem.eql(u8, fname, "min"))
                            .math_min
                        else if (std.mem.eql(u8, fname, "max"))
                            .math_max
                        else
                            return null;
                        c_vals[ins.a] = .{ .builtin = bi };
                        pc += 1;
                    } else return null;
                },
                .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n => {
                    const on_true = (ins.a & 1) != 0;
                    const target = cfg.jumpTarget(ins, pc);
                    if (on_true or target <= pc + 1 or target > p.code.len) return null;
                    const cmp_base: CmpKind = switch (ins.op) {
                        .jlt, .jlt_k => .lt,
                        .jle, .jle_k => .le,
                        .jgt, .jgt_k => .gt,
                        .jge, .jge_k => .ge,
                        .jeq, .jeq_n => .eq,
                        else => return null,
                    };
                    if (ins.b >= 64) return null;
                    const vl = c_vals[ins.b];
                    const vr: SymVal = switch (ins.op) {
                        .jlt, .jle, .jgt, .jge, .jeq => if (ins.c < 64) c_vals[ins.c] else return null,
                        else => blk: {
                            const k = p.constants[ins.c];
                            break :blk if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                        },
                    };
                    if (p.code[target - 1].op == .ret and p.code[target - 1].b == 1) {
                        // Early-return arm: `if (cond) then <ops>; return vt end; <tail>`
                        var t_vals = c_vals;
                        var t_mod: [64]bool = @splat(false);
                        if (target - 1 > pc + 1) {
                            self.evalPureRange(p, cp, &t_vals, &t_mod, pc + 1, target - 1, depth + 1, false) orelse return null;
                        }
                        const rt_ins = p.code[target - 1];
                        if (rt_ins.a >= 64) return null;
                        const vt = t_vals[rt_ins.a];
                        const vf = self.evalStraightTail(cp, &c_vals, target, depth) orelse return null;
                        const sel = self.buildSelect(cmp_base, vl, vr, vt, vf) orelse return null;
                        return .{ .node = sel };
                    }
                    var d_mod: [64]bool = @splat(false);
                    pc = self.evalDiamond(p, cp, &c_vals, &d_mod, pc, p.code.len, depth + 1, false) orelse return null;
                },
                .call => {
                    const is_tail_ret = (ins.c == bc.all_results and pc + 1 < p.code.len and p.code[pc + 1].op == .ret and p.code[pc + 1].b == bc.all_results and p.code[pc + 1].a == ins.a);
                    if ((ins.c != 1 and !is_tail_ret) or ins.b > 8 or ins.a >= 64) return null;
                    var sub_args: [8]SymVal = undefined;
                    for (0..ins.b) |ai| {
                        if (ins.a + 1 + ai >= 64) return null;
                        sub_args[ai] = c_vals[ins.a + 1 + ai];
                    }
                    const bi = cp.pc_builtin[pc];
                    const res_v: SymVal = if (bi != .none)
                        (self.evalMathBuiltin(bi, sub_args[0..ins.b]) orelse return null)
                    else if (c_vals[ins.a] == .builtin)
                        (self.evalMathBuiltin(c_vals[ins.a].builtin, sub_args[0..ins.b]) orelse return null)
                    else blk: {
                        const fm = cp.pc_call_fns[pc];
                        if (@popCount(fm) != 1) return null;
                        const sub_id: u16 = @intCast(@ctz(fm));
                        const rv = self.inlinePureHelper(sub_id, sub_args[0..ins.b], depth + 1) orelse return null;
                        self.plan.inlined_calls += 1;
                        break :blk rv;
                    };
                    if (is_tail_ret) return res_v;
                    c_vals[ins.a] = res_v;
                    pc += 1;
                },
                .ret => {
                    if (ins.b != 1 or ins.a >= 64) return null;
                    return c_vals[ins.a];
                },
                else => return null,
            }
        }
        return null;
    }

    /// Symbolically inline a tiny straight-line void helper doing dense array `set_index`
    /// (e.g. `local function update_one(dst, i, v) dst[i] = v end`) into `plan.stores`.
    /// Sound because `emitVecLoop` runtime-guards every store array against every read array (`dst != src`)!
    fn inlineVoidStoreHelper(self: *SymEnv, pid: u16, args: []const SymVal) ?void {
        if (pid >= self.prog.protos.len) return null;
        const cp = &self.prog.protos[pid];
        if (!cp.effect.can_inline_call or cp.effect.has_alloc or cp.effect.has_io or cp.effect.writes_upvals != 0) return null;
        const p = cp.proto;
        if (p.code.len > 16 or p.num_registers > 64) return null;
        var c_vals: [64]SymVal = @splat(.unknown);
        const np = @min(args.len, @as(usize, p.num_params));
        for (0..np) |ai| c_vals[ai] = args[ai];
        var did_store = false;
        var pc: usize = 0;
        while (pc < p.code.len) {
            const ins = p.code[pc];
            const line = if (pc < p.spans.len) p.spans[pc].line else 1;
            switch (ins.op) {
                .move => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    c_vals[ins.a] = c_vals[ins.b];
                    pc += 1;
                },
                .load_int => {
                    if (ins.a >= 64) return null;
                    c_vals[ins.a] = .{ .const_int = ins.aux };
                    pc += 1;
                },
                .load_const => {
                    if (ins.a >= 64) return null;
                    const k = p.constants[ins.b];
                    if (k.isInt()) c_vals[ins.a] = .{ .const_int = k.asInt() } else if (k.isFloat()) c_vals[ins.a] = .{ .const_flt = k.asFloat() } else return null;
                    pc += 1;
                },
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr => {
                    if (ins.a >= 64 or ins.b >= 64 or ins.c >= 64) return null;
                    c_vals[ins.a] = self.evalBin(ins.op, c_vals[ins.b], c_vals[ins.c], line) orelse return null;
                    pc += 1;
                },
                .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    c_vals[ins.a] = self.evalBin(ins.op, c_vals[ins.b], kv, line) orelse return null;
                    pc += 1;
                },
                .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    c_vals[ins.a] = self.evalBin(ins.op, kv, c_vals[ins.b], line) orelse return null;
                    pc += 1;
                },
                .set_index => {
                    if (ins.a >= 64 or ins.b >= 64 or ins.c >= 64) return null;
                    if (c_vals[ins.a] != .inv_tbl) return null;
                    const kv = c_vals[ins.b];
                    if (kv != .idx_off) return null;
                    const vn = self.asNode(c_vals[ins.c], false) orelse return null;
                    const arr_i = self.plan.addArr(c_vals[ins.a].inv_tbl) orelse return null;
                    if (self.plan.store_count >= max_vec_stores) return null;
                    self.plan.stores[self.plan.store_count] = .{
                        .arr_inv = arr_i,
                        .off = kv.idx_off,
                        .val = vn,
                        .kind = self.plan.nodes[vn].kind,
                    };
                    self.plan.store_count += 1;
                    did_store = true;
                    pc += 1;
                },
                .ret => {
                    if (ins.b != 0 or !did_store) return null;
                    return;
                },
                else => return null,
            }
        }
        return if (did_store) {} else null;
    }

    fn evalStraightTail(self: *SymEnv, cp: *const ef.ProtoInfo, c_vals: *[64]SymVal, start_pc: usize, depth: u8) ?SymVal {
        const p = cp.proto;
        var pc = start_pc;
        while (pc < p.code.len) {
            const ins = p.code[pc];
            const line = if (pc < p.spans.len) p.spans[pc].line else 1;
            switch (ins.op) {
                .move => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    c_vals[ins.a] = c_vals[ins.b];
                    pc += 1;
                },
                .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n => {
                    const on_true = (ins.a & 1) != 0;
                    const target = cfg.jumpTarget(ins, pc);
                    if (on_true or target != pc + 2 or target > p.code.len) return null;
                    if (p.code[pc + 1].op != .ret or p.code[pc + 1].b != 1) return null;
                    const cmp_base: CmpKind = switch (ins.op) {
                        .jlt, .jlt_k => .lt,
                        .jle, .jle_k => .le,
                        .jgt, .jgt_k => .gt,
                        .jge, .jge_k => .ge,
                        .jeq, .jeq_n => .eq,
                        else => return null,
                    };
                    if (ins.b >= 64 or p.code[pc + 1].a >= 64) return null;
                    const vl = c_vals[ins.b];
                    const vr: SymVal = switch (ins.op) {
                        .jlt, .jle, .jgt, .jge, .jeq => if (ins.c < 64) c_vals[ins.c] else return null,
                        else => blk: {
                            const k = p.constants[ins.c];
                            break :blk if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                        },
                    };
                    const vt = c_vals[p.code[pc + 1].a];
                    const vf = self.evalStraightTail(cp, c_vals, target, depth) orelse return null;
                    const sel = self.buildSelect(cmp_base, vl, vr, vt, vf) orelse return null;
                    return .{ .node = sel };
                },
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr => {
                    if (ins.a >= 64 or ins.b >= 64 or ins.c >= 64) return null;
                    c_vals[ins.a] = self.evalBin(ins.op, c_vals[ins.b], c_vals[ins.c], line) orelse return null;
                    pc += 1;
                },
                .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    c_vals[ins.a] = self.evalBin(ins.op, c_vals[ins.b], kv, line) orelse return null;
                    pc += 1;
                },
                .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr => {
                    if (ins.a >= 64 or ins.b >= 64) return null;
                    const k = p.constants[ins.c];
                    const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                    c_vals[ins.a] = self.evalBin(ins.op, kv, c_vals[ins.b], line) orelse return null;
                    pc += 1;
                },
                .ret => {
                    if (ins.b != 1 or ins.a >= 64) return null;
                    return c_vals[ins.a];
                },
                else => return null,
            }
        }
        return null;
    }

    fn buildSelect(self: *SymEnv, cmp: CmpKind, vl: SymVal, vr: SymVal, vt: SymVal, vf: SymVal) ?NodeIdx {
        const is_fp = (vl == .const_flt or vr == .const_flt or vt == .const_flt or vf == .const_flt or
            (vl == .node and self.plan.nodes[vl.node].kind == .float64) or
            (vr == .node and self.plan.nodes[vr.node].kind == .float64) or
            (vt == .node and self.plan.nodes[vt.node].kind == .float64) or
            (vf == .node and self.plan.nodes[vf.node].kind == .float64));
        if (is_fp) {
            const nl = self.promoteF64(self.asNode(vl, true) orelse return null) orelse return null;
            const nr = self.promoteF64(self.asNode(vr, true) orelse return null) orelse return null;
            const nt = self.promoteF64(self.asNode(vt, true) orelse return null) orelse return null;
            const nf = self.promoteF64(self.asNode(vf, true) orelse return null) orelse return null;
            return self.plan.addNode(.{
                .op = .{ .fp_select = .{ .cmp = cmp, .cl = nl, .cr = nr, .vt = nt, .vf = nf } },
                .kind = .float64,
            });
        } else {
            const nl = self.asNode(vl, false) orelse return null;
            const nr = self.asNode(vr, false) orelse return null;
            const nt = self.asNode(vt, false) orelse return null;
            const nf = self.asNode(vf, false) orelse return null;
            return self.plan.addNode(.{
                .op = .{ .int_select = .{ .cmp = cmp, .cl = nl, .cr = nr, .vt = nt, .vf = nf } },
                .kind = .int64,
            });
        }
    }
};

fn tryBuildVecPlan(prog: *const ef.Program, pr: *const ef.ProtoInfo, loop_idx: u16) ?VecLoopPlan {
    const lp = pr.loops[loop_idx];
    if (lp.kind != .for_num) return null;
    const p = pr.proto;
    if (lp.end_pc <= lp.body_start or lp.end_pc >= p.code.len) return null;

    // Must be an innermost loop (no nested inner loops inside body)
    for (pr.loops, 0..) |other, oi| {
        if (oi != loop_idx and other.header_pc >= lp.body_start and other.end_pc <= lp.end_pc) return null;
    }

    // Step 1: Identify registers written inside the loop body
    var mod_regs: [256]bool = @splat(false);
    var live_out_regs: [256]bool = @splat(false);
    const for_var: u16 = lp.for_base + 3;
    for (lp.body_start..lp.end_pc) |pc| {
        const ins = p.code[pc];
        switch (ins.op) {
            .load_nil,
            .load_bool,
            .load_int,
            .load_const,
            .move,
            .get_global,
            .get_upval,
            .get_field,
            .get_index,
            .add,
            .sub,
            .mul,
            .div,
            .idiv,
            .mod,
            .band,
            .bor,
            .bxor,
            .shl,
            .shr,
            .add_rk,
            .sub_rk,
            .mul_rk,
            .div_rk,
            .idiv_rk,
            .mod_rk,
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
            .neg,
            .bnot,
            .call,
            => {
                if (ins.a < 256) mod_regs[ins.a] = true;
            },
            .set_index => {},
            .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n, .jmp => {
                // Only forward jumps staying inside the loop body are allowed (no early breaks)
                const tgt = cfg.jumpTarget(ins, pc);
                if (tgt <= pc or tgt > lp.end_pc) return null;
            },
            else => return null,
        }
    }

    // Exact register liveness at loop exit (`end_pc + 1`), precomputed by the compiler (`src/bc_liveness.zig`).
    if (!p.reg_live.available()) return null;
    if (lp.end_pc + 1 < p.code.len) {
        const exit_pc: u32 = lp.end_pc + 1;
        for (0..@min(@as(usize, p.num_registers), 256)) |r| {
            if (mod_regs[r] and p.reg_live.liveIn(exit_pc, @intCast(r))) {
                live_out_regs[r] = true;
            }
        }
    }

    var plan = VecLoopPlan{
        .proto_id = pr.id,
        .loop_idx = loop_idx,
        .for_base = lp.for_base,
        .header_pc = lp.header_pc,
        .end_pc = lp.end_pc,
    };

    var env = SymEnv{
        .prog = prog,
        .pr = pr,
        .plan = &plan,
        .mod_regs = &mod_regs,
        .for_var = for_var,
        .vals = @splat(.unknown),
        .written_regs = @splat(false),
    };
    env.vals[for_var] = .{ .idx_off = 0 };

    // Identify reduction candidates: modified registers that are also READ before being overwritten in the body
    var is_red_cand: [256]bool = @splat(false);
    {
        var def_before: [256]bool = @splat(false);
        for (lp.body_start..lp.end_pc) |pc| {
            const ins = p.code[pc];
            switch (ins.op) {
                .add, .sub, .bxor => {
                    if (ins.b < 256 and mod_regs[ins.b] and !def_before[ins.b]) is_red_cand[ins.b] = true;
                    if (ins.c < 256 and mod_regs[ins.c] and !def_before[ins.c]) is_red_cand[ins.c] = true;
                    if (ins.a < 256) def_before[ins.a] = true;
                },
                .move => {
                    if (ins.b < 256 and mod_regs[ins.b] and !def_before[ins.b]) is_red_cand[ins.b] = true;
                    if (ins.a < 256) def_before[ins.a] = true;
                },
                else => {
                    if (ins.a < 256) def_before[ins.a] = true;
                },
            }
        }
    }

    var pc: usize = lp.body_start;
    while (pc < lp.end_pc) {
        const ins = p.code[pc];
        const line = if (pc < p.spans.len) p.spans[pc].line else 1;
        switch (ins.op) {
            .load_int => {
                if (ins.a >= 256) return null;
                env.vals[ins.a] = .{ .const_int = ins.aux };
                env.written_regs[ins.a] = true;
                pc += 1;
            },
            .load_const => {
                if (ins.a >= 256) return null;
                const k = p.constants[ins.b];
                if (k.isInt()) env.vals[ins.a] = .{ .const_int = k.asInt() } else if (k.isFloat()) env.vals[ins.a] = .{ .const_flt = k.asFloat() } else return null;
                env.written_regs[ins.a] = true;
                pc += 1;
            },
            .move => {
                if (ins.a >= 256 or ins.b >= 256) return null;
                if (env.vals[ins.b] == .unknown and !mod_regs[ins.b] and pr.pc_b_tags[pc] == ef.m_table) {
                    env.vals[ins.a] = .{ .inv_tbl = ins.b };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else {
                    const v = env.loadReg(ins.b, false) orelse return null;
                    env.vals[ins.a] = v;
                    env.written_regs[ins.a] = true;
                    pc += 1;
                }
            },
            .get_upval => {
                if (ins.a >= 256 or ins.b >= pr.upval_tags.len) return null;
                if (pr.upval_written[ins.b]) return null;
                if (ins.b < pr.upval_fns.len and @popCount(pr.upval_fns[ins.b]) == 1 and (pr.upval_tags[ins.b] & ef.m_fn) != 0) {
                    env.vals[ins.a] = .{ .fn_proto = @intCast(@ctz(pr.upval_fns[ins.b])) };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else {
                    const ut = pr.upval_tags[ins.b];
                    if ((ut & ef.m_num) == 0) return null;
                    const is_fp = (ut & ef.m_f64) != 0 and (ut & ef.m_i64) == 0;
                    const ci = plan.addInv(.{ .src = .{ .upval = ins.b }, .kind = if (is_fp) .float64 else .int64 }) orelse return null;
                    const ni = plan.addNode(.{ .op = .{ .inv = ci }, .kind = if (is_fp) .float64 else .int64 }) orelse return null;
                    env.vals[ins.a] = .{ .node = ni };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                }
            },
            .get_global => {
                if (ins.a >= 256) return null;
                if (pr.pc_builtin[pc] == .math_tbl) {
                    env.vals[ins.a] = .{ .builtin = .math_tbl };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else return null;
            },
            .get_field => {
                if (ins.a >= 256 or ins.b >= 256) return null;
                if (pr.pc_builtin[pc] == .math_tbl) {
                    const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                    const bi: ef.Builtin = if (std.mem.eql(u8, fname, "abs"))
                        .math_abs
                    else if (std.mem.eql(u8, fname, "sqrt"))
                        .math_sqrt
                    else if (std.mem.eql(u8, fname, "min"))
                        .math_min
                    else if (std.mem.eql(u8, fname, "max"))
                        .math_max
                    else
                        return null;
                    env.vals[ins.a] = .{ .builtin = bi };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else {
                    // Hoist invariant read-only record field (e.g. `p.mul`, `p.lo`, `p.div`)!
                    if (mod_regs[ins.b]) return null;
                    const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                    const sid_str = prog.internString(fname) orelse return null;
                    const ft = pr.reg_tags[ins.a];
                    if ((ft & ef.m_num) == 0) return null;
                    const is_fp = (ft & ef.m_f64) != 0 and (ft & ef.m_i64) == 0;
                    const ci = plan.addInv(.{ .src = .{ .field = .{ .tbl_reg = ins.b, .str_id = sid_str } }, .kind = if (is_fp) .float64 else .int64 }) orelse return null;
                    const ni = plan.addNode(.{ .op = .{ .inv = ci }, .kind = if (is_fp) .float64 else .int64 }) orelse return null;
                    env.vals[ins.a] = .{ .node = ni };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                }
            },
            .get_index => {
                if (ins.a >= 256 or ins.b >= 256 or ins.c >= 256) return null;
                const tbl_reg = env.loadTblReg(ins.b) orelse return null;
                const kv = env.loadReg(ins.c, false) orelse return null;
                if (kv != .idx_off) return null;
                const arr_i = plan.addArr(tbl_reg) orelse return null;
                // Infer element kind from table sites first (immune to temp-reg tag reuse across loops!)
                var site_vt: u8 = 0;
                var narrow = true;
                var sm = pr.reg_sites[tbl_reg];
                if (sm == 0) narrow = false;
                while (sm != 0) {
                    const bit: u7 = @intCast(@ctz(sm));
                    sm &= sm - 1;
                    site_vt |= prog.sites[bit].idx_val_tags;
                    if (!prog.sites[bit].idx_narrow_i32) narrow = false;
                }
                const rt_tags = pr.reg_tags[ins.a];
                const is_fp = if (site_vt != 0)
                    ((site_vt & ef.m_f64) != 0 and (site_vt & ef.m_i64) == 0)
                else
                    ((rt_tags & ef.m_f64) != 0 and (rt_tags & ef.m_i64) == 0);
                const kind: ValKind = if (is_fp) .float64 else .int64;
                if (is_fp) narrow = false;
                const ri = plan.addRead(.{ .arr_inv = arr_i, .off = kv.idx_off, .kind = kind, .narrow_i32 = narrow }) orelse return null;
                const ni = plan.addNode(.{ .op = .{ .arr_load = ri }, .kind = kind, .narrow_i32 = narrow }) orelse return null;
                env.vals[ins.a] = .{ .node = ni };
                env.written_regs[ins.a] = true;
                pc += 1;
            },
            .set_index => {
                if (ins.a >= 256 or ins.b >= 256 or ins.c >= 256) return null;
                const tbl_reg = env.loadTblReg(ins.a) orelse return null;
                const kv = env.loadReg(ins.b, false) orelse return null;
                if (kv != .idx_off) return null;
                const vv = env.loadReg(ins.c, false) orelse return null;
                const vn = env.asNode(vv, false) orelse return null;
                const arr_i = plan.addArr(tbl_reg) orelse return null;
                if (plan.store_count >= max_vec_stores) return null;
                plan.stores[plan.store_count] = .{
                    .arr_inv = arr_i,
                    .off = kv.idx_off,
                    .val = vn,
                    .kind = plan.nodes[vn].kind,
                };
                plan.store_count += 1;
                pc += 1;
            },
            .neg => {
                if (ins.a >= 256 or ins.b >= 256) return null;
                const vb = env.loadReg(ins.b, false) orelse return null;
                const vn = env.asNode(vb, false) orelse return null;
                const k = plan.nodes[vn].kind;
                const rn = plan.addNode(.{
                    .op = if (k == .float64) .{ .fp_neg = vn } else .{ .int_neg = vn },
                    .kind = k,
                }) orelse return null;
                env.vals[ins.a] = .{ .node = rn };
                env.written_regs[ins.a] = true;
                pc += 1;
            },
            .add, .sub, .bxor => {
                if (ins.a >= 256 or ins.b >= 256 or ins.c >= 256) return null;
                // Check for loop-carried reduction: direct `acc = acc + expr` OR chained integer `t = acc + a; acc = t + b`
                if (is_red_cand[ins.b] and env.vals[ins.b] == .unknown) {
                    const vr = env.loadReg(ins.c, false) orelse return null;
                    const rn = env.asNode(vr, false) orelse return null;
                    const rhs_is_fp = (plan.nodes[rn].kind == .float64);
                    var init_is_fp = false;
                    var init_found = false;
                    var scan_pc: usize = lp.header_pc;
                    while (scan_pc > 0) {
                        scan_pc -= 1;
                        const si = p.code[scan_pc];
                        if (si.a == ins.b) {
                            if (si.op == .load_const) {
                                init_is_fp = p.constants[si.b].isFloat();
                                init_found = true;
                            } else if (si.op == .load_int) {
                                init_is_fp = false;
                                init_found = true;
                            }
                            break;
                        }
                    }
                    const acc_is_fp = rhs_is_fp or (if (init_found) init_is_fp else ((pr.reg_tags[ins.b] & ef.m_f64) != 0 and (pr.reg_tags[ins.b] & ef.m_i64) == 0));
                    // Never reassociate IEEE-754 f64 reductions across temporaries!
                    if (acc_is_fp and ins.a != ins.b) return null;
                    const rkind: ReduceKind = switch (ins.op) {
                        .add => if (acc_is_fp) .f64_ordered_add else .i64_add,
                        .sub => if (acc_is_fp) return null else .i64_sub,
                        .bxor => if (acc_is_fp) return null else .i64_xor,
                        else => unreachable,
                    };
                    const rval = if (rkind == .f64_ordered_add) (env.promoteF64(rn) orelse return null) else rn;
                    env.vals[ins.a] = .{ .red_expr = .{ .acc_reg = ins.b, .kind = rkind, .rhs = rval } };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else if (env.vals[ins.b] == .red_expr and
                    ((env.vals[ins.b].red_expr.kind == .i64_add and ins.op == .add) or
                        (env.vals[ins.b].red_expr.kind == .i64_xor and ins.op == .bxor)))
                {
                    // Exact wrapping integer associative chaining: `(acc + a) + b == acc + (a + b)`
                    const re = env.vals[ins.b].red_expr;
                    const vr = env.loadReg(ins.c, false) orelse return null;
                    const rn = env.asNode(vr, false) orelse return null;
                    if (plan.nodes[rn].kind != .int64) return null;
                    const comb = plan.addNode(.{
                        .op = if (ins.op == .add) .{ .int_add = .{ .a = re.rhs, .b = rn } } else .{ .int_bxor = .{ .a = re.rhs, .b = rn } },
                        .kind = .int64,
                    }) orelse return null;
                    env.vals[ins.a] = .{ .red_expr = .{ .acc_reg = re.acc_reg, .kind = re.kind, .rhs = comb } };
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else {
                    const vb = env.loadReg(ins.b, false) orelse return null;
                    const vc = env.loadReg(ins.c, false) orelse return null;
                    env.vals[ins.a] = env.evalBin(ins.op, vb, vc, line) orelse return null;
                    env.written_regs[ins.a] = true;
                    pc += 1;
                }
            },
            .mul, .div, .idiv, .mod, .band, .bor, .shl, .shr => {
                if (ins.a >= 256 or ins.b >= 256 or ins.c >= 256) return null;
                const vb = env.loadReg(ins.b, false) orelse return null;
                const vc = env.loadReg(ins.c, false) orelse return null;
                env.vals[ins.a] = env.evalBin(ins.op, vb, vc, line) orelse return null;
                env.written_regs[ins.a] = true;
                pc += 1;
            },
            .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                if (ins.a >= 256 or ins.b >= 256) return null;
                const vb = env.loadReg(ins.b, false) orelse return null;
                const k = p.constants[ins.c];
                const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                env.vals[ins.a] = env.evalBin(ins.op, vb, kv, line) orelse return null;
                env.written_regs[ins.a] = true;
                pc += 1;
            },
            .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr => {
                if (ins.a >= 256 or ins.b >= 256) return null;
                const vb = env.loadReg(ins.b, false) orelse return null;
                const k = p.constants[ins.c];
                const kv: SymVal = if (k.isInt()) .{ .const_int = k.asInt() } else if (k.isFloat()) .{ .const_flt = k.asFloat() } else return null;
                env.vals[ins.a] = env.evalBin(ins.op, kv, vb, line) orelse return null;
                env.written_regs[ins.a] = true;
                pc += 1;
            },
            .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n => {
                pc = env.evalDiamond(p, pr, &env.vals, &env.written_regs, pc, lp.end_pc, 0, true) orelse return null;
            },
            .call => {
                if ((ins.c != 0 and ins.c != 1) or ins.b > 8) return null;
                var args: [8]SymVal = undefined;
                for (0..ins.b) |ai| {
                    args[ai] = env.loadReg(ins.a + 1 + @as(u16, @intCast(ai)), false) orelse return null;
                }
                const bi = pr.pc_builtin[pc];
                if (ins.c == 0) {
                    if (bi != .none) return null;
                    const fn_proto = env.loadFnReg(ins.a) orelse return null;
                    env.inlineVoidStoreHelper(fn_proto, args[0..ins.b]) orelse return null;
                    plan.inlined_calls += 1;
                    pc += 1;
                } else if (bi != .none) {
                    env.vals[ins.a] = env.evalMathBuiltin(bi, args[0..ins.b]) orelse return null;
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else if (ins.a < 256 and env.vals[ins.a] == .builtin) {
                    env.vals[ins.a] = env.evalMathBuiltin(env.vals[ins.a].builtin, args[0..ins.b]) orelse return null;
                    env.written_regs[ins.a] = true;
                    pc += 1;
                } else {
                    const fn_proto = env.loadFnReg(ins.a) orelse return null;
                    const res = env.inlinePureHelper(fn_proto, args[0..ins.b], 0) orelse return null;
                    env.vals[ins.a] = res;
                    env.written_regs[ins.a] = true;
                    plan.inlined_calls += 1;
                    pc += 1;
                }
            },
            else => return null,
        }
    }

    // Finalize all proved loop-carried reductions from `env.vals[r] == .red_expr`!
    for (0..256) |r| {
        if (env.vals[r] == .red_expr and env.vals[r].red_expr.acc_reg == r) {
            const re = env.vals[r].red_expr;
            if (plan.reduce_count >= max_vec_reduces) return null;
            const rhs_is_fp = (re.kind == .f64_ordered_add and plan.nodes[re.rhs].kind == .float64);
            plan.reduces[plan.reduce_count] = .{
                .acc_reg = @intCast(r),
                .kind = re.kind,
                .val = re.rhs,
                .rhs_is_fp = rhs_is_fp,
            };
            plan.reduce_count += 1;
        }
    }

    // Must touch at least 1 array (read or write) and produce at least 1 store or reduction!
    if (plan.read_count == 0 and plan.store_count == 0) return null;
    if (plan.store_count == 0 and plan.reduce_count == 0) return null;

    // Verify every live-out modified register is accounted for as a proved reduction!
    for (0..256) |r| {
        if (live_out_regs[r] and r != for_var) {
            var found = false;
            for (plan.reduces[0..plan.reduce_count]) |red| {
                if (red.acc_reg == r) {
                    found = true;
                    break;
                }
            }
            if (!found) return null;
        }
    }

    return plan;
}

fn buildScalarLoopPlan(prog: *const ef.Program, pr: *const ef.ProtoInfo, loop_idx: u16) ScalarLoopPlan {
    const lp = pr.loops[loop_idx];
    const p = pr.proto;
    var sp = ScalarLoopPlan{
        .proto_id = pr.id,
        .loop_idx = loop_idx,
        .header_pc = lp.header_pc,
        .end_pc = lp.end_pc,
    };

    var mod_regs: [256]bool = @splat(false);
    var use_count: [256]u16 = @splat(0);
    var ool_written_sites: u128 = 0;
    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        const ins = p.code[pc];
        switch (ins.op) {
            .load_nil,
            .load_bool,
            .load_int,
            .load_const,
            .move,
            .get_global,
            .get_upval,
            .get_field,
            .get_index,
            .get_index2,
            .new_table,
            .closure,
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
            .neg,
            .not,
            .bnot,
            .len,
            .eq,
            .ne,
            .lt,
            .le,
            .gt,
            .ge,
            .eq_p,
            .ne_p,
            .eq_s,
            .ne_s,
            .eq_n,
            .ne_n,
            => {
                if (ins.a < 256) {
                    mod_regs[ins.a] = true;
                    use_count[ins.a] +|= 1;
                }
            },
            .set_index, .set_field, .set_index2 => {
                sp.written_sites |= pr.reg_sites[ins.a];
            },
            .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n, .jmp_if_false, .jmp_if_true => {
                sp.has_branch = true;
                if (ins.op != .jmp_if_false and ins.op != .jmp_if_true and (ins.a & 1) == 0) {
                    const tgt = cfg.jumpTarget(ins, pc);
                    if ((tgt == pc + 2 and pc + 1 < lp.end_pc) or
                        (tgt == pc + 3 and pc + 2 < lp.end_pc and p.code[pc + 2].op == .jmp))
                    {
                        const op1 = p.code[pc + 1].op;
                        if (op1 == .move or op1 == .load_int or op1 == .add or op1 == .sub or op1 == .add_rk or op1 == .sub_rk) {
                            sp.has_leaf_cmov = true;
                        }
                    }
                }
            },
            .call => {
                const bi = pr.pc_builtin[pc];
                if (bi == .print_fn or bi == .io_write) {
                    sp.has_io = true;
                } else if (bi == .none) {
                    sp.has_call = true;
                    const fm = pr.pc_call_fns[pc];
                    const ntargets = @popCount(fm);
                    if (ntargets > 1 and ntargets <= cfg.max_small_set) {
                        sp.has_small_set_dispatch = true;
                    }
                    var m = fm;
                    while (m != 0) {
                        const cid: u6 = @intCast(@ctz(m));
                        m &= m - 1;
                        const cef = prog.protos[cid].effect;
                        if (cef.has_io) sp.has_io = true;
                        if (cef.writes_sites != 0 or cef.writes_upvals != 0 or cef.writes_param_mask != 0) {
                            sp.has_stateful_effect = true;
                            sp.written_sites |= cef.writes_sites;
                        }
                        const cproto = prog.protos[cid].proto;
                        const will_inline = cef.can_inline_call and !cef.has_non_flat_scratch_alloc and cproto.num_registers <= 64 and
                            ((ntargets == 1 and cproto.code.len <= 160) or (ntargets <= 4 and cproto.code.len <= 48) or (ntargets <= 8 and cproto.code.len <= 24));
                        if (!will_inline) {
                            sp.has_out_of_line_call = true;
                            ool_written_sites |= cef.writes_sites;
                            if (cef.writes_param_mask != 0) ool_written_sites = ~@as(u128, 0);
                        }
                    }
                    if (fm == 0) {
                        sp.has_out_of_line_call = true;
                        sp.has_stateful_effect = true;
                        ool_written_sites = ~@as(u128, 0);
                    }
                }
                const nres: usize = if (ins.c == bc.all_results) @as(usize, p.num_registers) -| ins.a else ins.c;
                var ri_m: usize = 0;
                while (ri_m < @max(nres, 1) and ins.a + ri_m < 256) : (ri_m += 1) {
                    mod_regs[ins.a + ri_m] = true;
                }
            },
            else => {},
        }
    }

    // Collect G2b hoisted / stateful-cached integer divisors inside this loop!
    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        const ins = p.code[pc];
        if (sp.hoisted_div_count >= max_hoisted_divs) break;
        const line = if (pc < p.spans.len) p.spans[pc].line else 1;
        switch (ins.op) {
            .idiv, .mod => {
                if (ins.c < 256) {
                    const is_inv = !mod_regs[ins.c];
                    var is_field_or_upv = false;
                    if (!is_inv) {
                        var scan = pc;
                        while (scan > lp.body_start) {
                            scan -= 1;
                            const si = p.code[scan];
                            if (si.a == ins.c) {
                                is_field_or_upv = (si.op == .get_field or si.op == .get_upval);
                                break;
                            }
                        }
                    }
                    if (is_inv or is_field_or_upv) {
                        var shared_slot: u8 = sp.hoisted_div_count;
                        for (sp.hoisted_divs[0..sp.hoisted_div_count]) |prev_hd| {
                            if (!prev_hd.is_const and prev_hd.divisor_reg == ins.c) {
                                shared_slot = prev_hd.cache_slot;
                                break;
                            }
                        }
                        sp.hoisted_divs[sp.hoisted_div_count] = .{
                            .pc = @intCast(pc),
                            .divisor_reg = ins.c,
                            .is_stateful_cache = !is_inv or sp.has_stateful_effect,
                            .fault_line = line,
                            .cache_slot = shared_slot,
                        };
                        sp.hoisted_div_count += 1;
                    }
                }
            },
            .idiv_rk, .mod_rk => {
                const k = p.constants[ins.c];
                if (k.isInt() and @abs(k.asInt()) >= 2) {
                    sp.const_div_count +|= 1;
                    if (k.asInt() < 0) sp.has_neg_const_div = true;
                    sp.hoisted_divs[sp.hoisted_div_count] = .{
                        .pc = @intCast(pc),
                        .divisor_reg = 0,
                        .is_const = true,
                        .const_val = k.asInt(),
                        .fault_line = line,
                        .cache_slot = sp.hoisted_div_count,
                    };
                    sp.hoisted_div_count += 1;
                }
            },
            else => {},
        }
    }

    // Collect G4 hoisted read-only record fields (`(tbl_sites & written_sites) == 0`, safe across calls!)
    // AND up to 6 hot dense arrays (BOTH read AND written, including inside inlined helpers and runtime-aliased calls!).
    var arr_hits: [256]u16 = @splat(0);
    var arr_written: [256]bool = @splat(false);
    var arr_sites: [256]u128 = @splat(0);
    const FieldArrCand = struct { tbl_reg: u16, str_id: u32, field_slot: u8, written: bool, hits: u16, sites_mask: u128 };
    var field_arr_cands: [max_hoisted_arrs]FieldArrCand = undefined;
    var field_arr_cand_count: usize = 0;

    const resolveInvTbl = struct {
        fn f(code: []const bc.Instr, start_pc: usize, cur_pc: usize, reg: u16, mregs: *const [256]bool) ?u16 {
            if (reg >= 256) return null;
            if (!mregs[reg]) return reg;
            var scan: usize = cur_pc;
            var steps: usize = 0;
            while (scan > start_pc and steps < 8) : (steps += 1) {
                scan -= 1;
                const sins = code[scan];
                if (sins.op == .move and sins.a == reg) {
                    if (sins.b < 256 and !mregs[sins.b]) return sins.b;
                    return null;
                }
                if (bc_live.mayWrite(sins, @intCast(scan), code.len, reg)) return null;
                if (sins.op == .jmp or sins.op == .call or sins.op == .for_prep or sins.op == .for_loop) return null;
            }
            return null;
        }
    }.f;

    var top_field_slot: [256]?u8 = @splat(null);
    var top_field_tbl: [256]u16 = @splat(0);
    var top_field_sid: [256]u32 = @splat(0);
    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        const ins = p.code[pc];
        if (ins.op == .get_field and ins.b < 256 and !mod_regs[ins.b] and pr.pc_builtin[pc] == .none) {
            const sm = if (pr.pc_tbl_sites[pc] != 0) pr.pc_tbl_sites[pc] else pr.reg_sites[ins.b];
            if (sm != 0 and (sm & sp.written_sites) == 0 and sp.hoisted_field_count < max_hoisted_fields) {
                const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                if (prog.internString(fname)) |sid_str| {
                    var fslot: ?u8 = null;
                    for (sp.hoisted_fields[0..sp.hoisted_field_count]) |hf| {
                        if (hf.tbl_reg == ins.b and hf.str_id == sid_str) {
                            fslot = hf.slot_idx;
                            break;
                        }
                    }
                    if (fslot == null) {
                        fslot = sp.hoisted_field_count;
                        sp.hoisted_fields[sp.hoisted_field_count] = .{
                            .tbl_reg = ins.b,
                            .str_id = sid_str,
                            .tbl_sites = sm,
                            .slot_idx = sp.hoisted_field_count,
                        };
                        sp.hoisted_field_count += 1;
                    }
                    if (ins.a < 256) {
                        top_field_slot[ins.a] = fslot;
                        top_field_tbl[ins.a] = ins.b;
                        top_field_sid[ins.a] = sid_str;
                    }
                }
            }
        } else if (ins.op == .move and ins.a < 256 and ins.b < 256) {
            top_field_slot[ins.a] = top_field_slot[ins.b];
            top_field_tbl[ins.a] = top_field_tbl[ins.b];
            top_field_sid[ins.a] = top_field_sid[ins.b];
        } else if (ins.op == .get_index and pr.pc_builtin[pc] == .none) {
            if (resolveInvTbl(p.code, lp.body_start, pc, ins.b, &mod_regs)) |or_reg| {
                const sm = if (pr.pc_tbl_sites[pc] != 0) pr.pc_tbl_sites[pc] else pr.reg_sites[or_reg];
                if (sm != 0 and (sm & ool_written_sites) == 0) {
                    arr_hits[or_reg] +|= 1;
                    arr_sites[or_reg] |= sm;
                    if ((sm & sp.written_sites) != 0) arr_written[or_reg] = true;
                }
            } else if (ins.b < 256) {
                if (top_field_slot[ins.b]) |fsi| {
                    const asm_m = pr.pc_tbl_sites[pc];
                    if (asm_m != 0 and (asm_m & ool_written_sites) == 0) {
                        var found_fc = false;
                        for (field_arr_cands[0..field_arr_cand_count]) |*fc| {
                            if (fc.field_slot == fsi) {
                                fc.hits +|= 1;
                                fc.sites_mask |= asm_m;
                                if ((asm_m & sp.written_sites) != 0) fc.written = true;
                                found_fc = true;
                                break;
                            }
                        }
                        if (!found_fc and field_arr_cand_count < max_hoisted_arrs) {
                            field_arr_cands[field_arr_cand_count] = .{
                                .tbl_reg = top_field_tbl[ins.b],
                                .str_id = top_field_sid[ins.b],
                                .field_slot = fsi,
                                .written = (asm_m & sp.written_sites) != 0,
                                .hits = 1,
                                .sites_mask = asm_m,
                            };
                            field_arr_cand_count += 1;
                        }
                    }
                }
            }
        } else if (ins.op == .set_index) {
            if (resolveInvTbl(p.code, lp.body_start, pc, ins.a, &mod_regs)) |or_reg| {
                const sm = if (pr.pc_tbl_sites[pc] != 0) pr.pc_tbl_sites[pc] else pr.reg_sites[or_reg];
                if (sm != 0 and (sm & ool_written_sites) == 0) {
                    arr_hits[or_reg] +|= 1;
                    arr_sites[or_reg] |= sm;
                    arr_written[or_reg] = true;
                }
            } else if (ins.a < 256) {
                if (top_field_slot[ins.a]) |fsi| {
                    const asm_m = pr.pc_tbl_sites[pc];
                    if (asm_m != 0 and (asm_m & ool_written_sites) == 0) {
                        var found_fc = false;
                        for (field_arr_cands[0..field_arr_cand_count]) |*fc| {
                            if (fc.field_slot == fsi) {
                                fc.hits +|= 1;
                                fc.sites_mask |= asm_m;
                                fc.written = true;
                                found_fc = true;
                                break;
                            }
                        }
                        if (!found_fc and field_arr_cand_count < max_hoisted_arrs) {
                            field_arr_cands[field_arr_cand_count] = .{
                                .tbl_reg = top_field_tbl[ins.a],
                                .str_id = top_field_sid[ins.a],
                                .field_slot = fsi,
                                .written = true,
                                .hits = 1,
                                .sites_mask = asm_m,
                            };
                            field_arr_cand_count += 1;
                        }
                    }
                }
            }
        } else if (ins.op == .call and pr.pc_builtin[pc] == .none and ins.b != bc.all_results and ins.c != bc.all_results) {
            const fm = pr.pc_call_fns[pc];
            const ntargets: usize = @popCount(fm);
            if (ntargets >= 1 and ntargets <= 4) {
                var hfm = fm;
                while (hfm != 0) {
                    const cpid: usize = @ctz(hfm);
                    hfm &= hfm - 1;
                    const cpr = &prog.protos[cpid];
                    const cp = cpr.proto;
                    const max_hops: usize = if (ntargets == 1) 160 else 48;
                    if (cpr.effect.can_inline_call and !cpr.effect.has_non_flat_scratch_alloc and cp.num_params <= 8 and cp.code.len <= max_hops) {
                        var p_orig: [8]?u16 = @splat(null);
                        const pcap: usize = @min(@as(usize, @min(cp.num_params, ins.b)), 8);
                        for (0..pcap) |pi_arg| {
                            var orig_r: u16 = ins.a + 1 + @as(u16, @intCast(pi_arg));
                            var scan_pc: usize = pc;
                            var steps: usize = 0;
                            while (scan_pc > lp.body_start and steps < 12) : (steps += 1) {
                                scan_pc -= 1;
                                const sins = p.code[scan_pc];
                                if (sins.op == .move and sins.a == orig_r) {
                                    orig_r = sins.b;
                                    break;
                                }
                                if (bc_live.mayWrite(sins, @intCast(scan_pc), p.code.len, orig_r)) break;
                            }
                            if (orig_r < 256 and !mod_regs[orig_r]) p_orig[pi_arg] = orig_r;
                        }
                        // Track callee regs loaded from a hoisted field (`c.a` -> `ctmp`), to hoist `c.a[i]` & `c.a[i]=v` too!
                        var c_field_slot: [64]?u8 = @splat(null);
                        var c_field_tbl: [64]u16 = @splat(0);
                        var c_field_sid: [64]u32 = @splat(0);
                        for (cp.code, 0..) |cins, cpc| {
                            if (cins.b < pcap) {
                                if (p_orig[cins.b]) |or_reg| use_count[or_reg] +|= 1;
                            }
                            if (cins.c < pcap and (cins.op == .add or cins.op == .sub or cins.op == .mul or cins.op == .div or cins.op == .idiv or cins.op == .mod or cins.op == .band or cins.op == .bor or cins.op == .bxor or cins.op == .set_field or cins.op == .set_index or cins.op == .get_index)) {
                                if (p_orig[cins.c]) |or_reg| use_count[or_reg] +|= 1;
                            }
                            if (cins.a < pcap and (cins.op == .set_field or cins.op == .set_index)) {
                                if (p_orig[cins.a]) |or_reg| use_count[or_reg] +|= 1;
                            }
                            if (cins.op == .get_field and cins.b < pcap and cpr.pc_builtin[cpc] == .none) {
                                if (p_orig[cins.b]) |or_reg| {
                                    const sm = if (cpr.pc_tbl_sites[cpc] != 0) cpr.pc_tbl_sites[cpc] else pr.reg_sites[or_reg];
                                    if (sm != 0 and (sm & sp.written_sites) == 0 and sp.hoisted_field_count < max_hoisted_fields) {
                                        const fname = String.fromHeader(cp.constants[cins.c].asHeap()).bytes();
                                        if (prog.internString(fname)) |sid_str| {
                                            var fslot: ?u8 = null;
                                            for (sp.hoisted_fields[0..sp.hoisted_field_count]) |hf| {
                                                if (hf.tbl_reg == or_reg and hf.str_id == sid_str) {
                                                    fslot = hf.slot_idx;
                                                    break;
                                                }
                                            }
                                            if (fslot == null) {
                                                fslot = sp.hoisted_field_count;
                                                sp.hoisted_fields[sp.hoisted_field_count] = .{
                                                    .tbl_reg = or_reg,
                                                    .str_id = sid_str,
                                                    .tbl_sites = sm,
                                                    .slot_idx = sp.hoisted_field_count,
                                                };
                                                sp.hoisted_field_count += 1;
                                            }
                                            if (cins.a < 64) {
                                                c_field_slot[cins.a] = fslot;
                                                c_field_tbl[cins.a] = or_reg;
                                                c_field_sid[cins.a] = sid_str;
                                            }
                                        }
                                    }
                                }
                            } else if (cins.op == .move and cins.a < 64 and cins.b < 64) {
                                c_field_slot[cins.a] = c_field_slot[cins.b];
                                c_field_tbl[cins.a] = c_field_tbl[cins.b];
                                c_field_sid[cins.a] = c_field_sid[cins.b];
                            } else if (cins.op == .get_index) {
                                if (cins.b < pcap) {
                                    if (p_orig[cins.b]) |or_reg| {
                                        const sm = if (cpr.pc_tbl_sites[cpc] != 0) cpr.pc_tbl_sites[cpc] else pr.reg_sites[or_reg];
                                        if (sm != 0 and (sm & ool_written_sites) == 0) {
                                            arr_hits[or_reg] +|= 1;
                                            arr_sites[or_reg] |= sm;
                                            if ((sm & sp.written_sites) != 0) arr_written[or_reg] = true;
                                        }
                                    }
                                } else if (cins.b < 64) {
                                    if (c_field_slot[cins.b]) |fsi| {
                                        const asm_m = cpr.pc_tbl_sites[cpc];
                                        if (asm_m != 0 and (asm_m & ool_written_sites) == 0) {
                                            var dup = false;
                                            for (field_arr_cands[0..field_arr_cand_count]) |*fc| {
                                                if (fc.field_slot == fsi) {
                                                    fc.hits +|= 1;
                                                    fc.sites_mask |= asm_m;
                                                    if ((asm_m & sp.written_sites) != 0) fc.written = true;
                                                    dup = true;
                                                    break;
                                                }
                                            }
                                            if (!dup and field_arr_cand_count < max_hoisted_arrs) {
                                                field_arr_cands[field_arr_cand_count] = .{
                                                    .tbl_reg = c_field_tbl[cins.b],
                                                    .str_id = c_field_sid[cins.b],
                                                    .field_slot = fsi,
                                                    .written = (asm_m & sp.written_sites) != 0,
                                                    .hits = 1,
                                                    .sites_mask = asm_m,
                                                };
                                                field_arr_cand_count += 1;
                                            }
                                        }
                                    }
                                }
                            } else if (cins.op == .set_index) {
                                if (cins.a < pcap) {
                                    if (p_orig[cins.a]) |or_reg| {
                                        const sm = if (cpr.pc_tbl_sites[cpc] != 0) cpr.pc_tbl_sites[cpc] else pr.reg_sites[or_reg];
                                        if (sm != 0 and (sm & ool_written_sites) == 0) {
                                            arr_hits[or_reg] +|= 1;
                                            arr_sites[or_reg] |= sm;
                                            arr_written[or_reg] = true;
                                        }
                                    }
                                } else if (cins.a < 64) {
                                    if (c_field_slot[cins.a]) |fsi| {
                                        const asm_m = cpr.pc_tbl_sites[cpc];
                                        if (asm_m != 0 and (asm_m & ool_written_sites) == 0) {
                                            var dup = false;
                                            for (field_arr_cands[0..field_arr_cand_count]) |*fc| {
                                                if (fc.field_slot == fsi) {
                                                    fc.hits +|= 1;
                                                    fc.sites_mask |= asm_m;
                                                    fc.written = true;
                                                    dup = true;
                                                    break;
                                                }
                                            }
                                            if (!dup and field_arr_cand_count < max_hoisted_arrs) {
                                                field_arr_cands[field_arr_cand_count] = .{
                                                    .tbl_reg = c_field_tbl[cins.a],
                                                    .str_id = c_field_sid[cins.a],
                                                    .field_slot = fsi,
                                                    .written = true,
                                                    .hits = 1,
                                                    .sites_mask = asm_m,
                                                };
                                                field_arr_cand_count += 1;
                                            }
                                        }
                                    }
                                }
                            } else if (cins.a < 64 and bc_live.mayWrite(cins, @intCast(cpc), cp.code.len, cins.a)) {
                                c_field_slot[cins.a] = null;
                            }
                        }
                    }
                }
            }
        } else if (ins.a < 256 and bc_live.mayWrite(ins, @intCast(pc), p.code.len, ins.a)) {
            top_field_slot[ins.a] = null;
        }
        if ((ins.op == .add or ins.op == .sub or ins.op == .mul or ins.op == .div or
            ins.op == .add_rk or ins.op == .sub_rk or ins.op == .mul_rk or ins.op == .div_rk or
            ins.op == .add_kr or ins.op == .sub_kr or ins.op == .mul_kr or ins.op == .div_kr) and
            ins.a < pr.reg_tags.len and (pr.pc_def_tags[pc] & ef.m_f64) != 0)
        {
            sp.has_fp_loop = true;
        }
    }
    // Pick up to `max_hoisted_arrs` (6) hottest dense arrays (read-only OR written, synced via rt_sync_hoisted_arr on slow_set!)
    var picked_arr: [256]bool = @splat(false);
    while (sp.hoisted_arr_count < max_hoisted_arrs) {
        var best_r: ?u16 = null;
        var best_hits: u16 = 0;
        for (0..256) |r| {
            if (!picked_arr[r] and arr_hits[r] > best_hits) {
                best_hits = arr_hits[r];
                best_r = @intCast(r);
            }
        }
        const br = best_r orelse break;
        picked_arr[br] = true;
        sp.hoisted_arrs[sp.hoisted_arr_count] = .{
            .tbl_reg = br,
            .alias_reg = null,
            .is_written = arr_written[br],
            .slot_idx = sp.hoisted_arr_count,
            .hits = arr_hits[br],
            .sites_mask = arr_sites[br],
        };
        sp.hoisted_arr_count += 1;
    }
    for (field_arr_cands[0..field_arr_cand_count]) |fc| {
        if (sp.hoisted_arr_count >= max_hoisted_arrs) break;
        sp.hoisted_arrs[sp.hoisted_arr_count] = .{
            .tbl_reg = fc.tbl_reg,
            .alias_reg = null,
            .field_str_id = fc.str_id,
            .field_slot_idx = fc.field_slot,
            .is_written = fc.written,
            .slot_idx = sp.hoisted_arr_count,
            .hits = fc.hits,
            .sites_mask = fc.sites_mask,
        };
        sp.hoisted_arr_count += 1;
    }

    // Also count operand reads so hot loop-carried & read-mostly regs get pinned!
    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        const ins = p.code[pc];
        switch (ins.op) {
            .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .jlt, .jle, .jgt, .jge, .jeq => {
                if (ins.b < 256) use_count[ins.b] +|= 1;
                if (ins.c < 256) use_count[ins.c] +|= 1;
            },
            .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot, .move, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n, .get_field => {
                if (ins.b < 256) use_count[ins.b] +|= 1;
            },
            .get_index => {
                if (ins.b < 256) use_count[ins.b] +|= 1;
                if (ins.c < 256) use_count[ins.c] +|= 1;
            },
            .set_field => {
                if (ins.a < 256) use_count[ins.a] +|= 1;
                if (ins.c < 256) use_count[ins.c] +|= 1;
            },
            .set_index => {
                if (ins.a < 256) use_count[ins.a] +|= 1;
                if (ins.b < 256) use_count[ins.b] +|= 1;
                if (ins.c < 256) use_count[ins.c] +|= 1;
            },
            .call => {
                if (ins.b != bc.all_results) {
                    var ai: u16 = 0;
                    while (ai < ins.b) : (ai += 1) {
                        if (ins.a + 1 + ai < 256) use_count[ins.a + 1 + ai] +|= 1;
                    }
                }
                if (ins.c != bc.all_results and ins.c >= 1 and ins.a < 256) use_count[ins.a] +|= 1;
            },
            else => {},
        }
    }

    // Compute loop-local flow-sensitive tags so temp registers reused across different loops in the
    // same function still get pinned in GPR/XMM LoopRegCache inside this loop!
    var loop_tags: [256]u8 = @splat(0);
    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        const ins = p.code[pc];
        if (ins.a < 256) {
            if (bc_live.mayWrite(ins, @intCast(pc), p.code.len, ins.a)) {
                loop_tags[ins.a] |= pr.pc_def_tags[pc];
            } else {
                loop_tags[ins.a] |= pr.pc_a_tags[pc];
            }
        }
        if (ins.b < 256 and pr.pc_b_tags[pc] != 0) loop_tags[ins.b] |= pr.pc_b_tags[pc];
        if (ins.c < 256 and pr.pc_c_tags[pc] != 0) loop_tags[ins.c] |= pr.pc_c_tags[pc];
        if (ins.op == .call) {
            if (ins.b != bc.all_results) {
                var ai: u16 = 0;
                while (ai < ins.b and ins.a + 1 + ai < 256) : (ai += 1) {
                    loop_tags[ins.a + 1 + ai] |= pr.reg_tags[ins.a + 1 + ai];
                }
            }
            const nres: usize = if (ins.c == bc.all_results) @as(usize, p.num_registers) -| ins.a else ins.c;
            var ri_t: usize = 0;
            while (ri_t < nres and ins.a + ri_t < 256) : (ri_t += 1) {
                loop_tags[ins.a + ri_t] |= pr.reg_tags[ins.a + ri_t];
            }
        }
    }
    for (0..@min(pr.reg_tags.len, 256)) |r| {
        if (loop_tags[r] == 0) loop_tags[r] = pr.reg_tags[r];
    }

    const have_live = p.reg_live.available();
    const exit_pc: u32 = if (lp.end_pc + 1 < p.code.len) lp.end_pc + 1 else lp.end_pc;

    // Preheader loop versioning & general index range analysis for hoisted dense arrays
    analyzeLoopVersioning(prog, pr, loop_idx, &sp, &mod_regs);

    // Identify dead pre-inline-call arg-copy temp slots (written ONLY by `move dst, src` feeding an inlined call
    // and not live-in at loop header) so we NEVER waste callee-saved GPRs `r13..r15` on them!
    var dead_arg_temp: [256]bool = @splat(false);
    if (have_live) {
        var non_arg_write: [256]bool = @splat(false);
        var arg_move_write: [256]bool = @splat(false);
        for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
            const ins = p.code[pc];
            if (ins.op == .move and ins.a < 256 and !p.reg_live.liveIn(lp.header_pc, ins.a)) {
                // Check if `ins.a` is immediately consumed as an arg of a single-target inlined call and dead after
                var is_dead_arg = false;
                var sc = pc + 1;
                const sc_lim = @min(lp.end_pc + 1, pc + 12);
                while (sc < sc_lim) : (sc += 1) {
                    const si = p.code[sc];
                    if (si.op == .call) {
                        if (ins.a > si.a and ins.a <= si.a + si.b and pr.pc_builtin[sc] == .none and si.b != bc.all_results and si.c != bc.all_results) {
                            const fm = pr.pc_call_fns[sc];
                            if (@popCount(fm) == 1) {
                                const cpid: usize = @ctz(fm);
                                const cpr = &prog.protos[cpid];
                                if (cpr.effect.can_inline_call and !cpr.effect.has_non_flat_scratch_alloc and cpr.proto.code.len <= 160 and
                                    (sc + 1 >= p.code.len or !p.reg_live.liveIn(@intCast(sc + 1), ins.a)))
                                {
                                    is_dead_arg = true;
                                }
                            }
                        }
                        break;
                    }
                    if (si.op == .jmp or si.op == .ret or si.op == .for_prep or si.op == .for_loop) break;
                    if (bc_live.mayWrite(si, @intCast(sc), p.code.len, ins.a)) break;
                }
                if (is_dead_arg) {
                    arg_move_write[ins.a] = true;
                } else {
                    non_arg_write[ins.a] = true;
                }
            } else if (ins.a < 256 and bc_live.mayWrite(ins, @intCast(pc), p.code.len, ins.a)) {
                non_arg_write[ins.a] = true;
            }
        }
        for (0..256) |r| {
            if (arg_move_write[r] and !non_arg_write[r]) dead_arg_temp[r] = true;
        }
    }

    // Reserve free GPR slots when versioned hoisted arrays benefit strongly from pinning `buf` pointers in r13..r15!
    const ver_arr_cnt: u8 = @popCount(sp.ver_arr_mask);
    // Collect G4 pinned callee-saved GPRs (`r13..r15`) for hot non-captured `i64` & invariant `table` regs in non-IO loops
    // (prioritize modified loop-carried i64 accumulators first, then hot live-in i64 scalars; leave room for versioned `buf` pins over cold invariant tables!)
    if (!sp.has_io and have_live) {
        var picked: u8 = 0;
        var gpr_taken: [256]bool = @splat(false);
        while (picked < max_pinned_regs) {
            var best_r: ?usize = null;
            var best_tag: u8 = ef.tag_i64;
            var best_score: u32 = 0;
            for (0..@min(pr.reg_tags.len, 256)) |r| {
                if (gpr_taken[r] or dead_arg_temp[r]) continue;
                if (lp.kind == .for_num and r >= lp.for_base and r <= lp.for_base + 3) continue;
                if (pr.is_captured[r]) continue;
                const is_i64 = (loop_tags[r] == ef.m_i64);
                const is_inv_tbl = (!mod_regs[r] and loop_tags[r] == ef.m_table and pr.reg_tags[r] == ef.m_table);
                // If we have versioned arrays whose `buf` pointers want free GPRs, skip pinning pure invariant table headers
                // (hoisted arrays/fields already avoid reading the table header inside the fast loop!).
                if (is_inv_tbl and ver_arr_cnt > 0) continue;
                if (use_count[r] >= 2 and (is_i64 or is_inv_tbl)) {
                    const li = p.reg_live.liveIn(lp.header_pc, @intCast(r));
                    const lo = lp.end_pc + 1 < p.code.len and p.reg_live.liveIn(exit_pc, @intCast(r));
                    if (!li and lo) continue; // conditionally written & live-out: skip
                    if (!mod_regs[r] and !li) continue;
                    // Also skip non-live-in single-iter i64 temps if we need GPRs for versioned array `buf` pointers
                    if (!li and ver_arr_cnt > 0 and max_pinned_regs - picked <= ver_arr_cnt) continue;
                    const score: u32 = @as(u32, use_count[r]) + (if (is_i64 and mod_regs[r]) @as(u32, 1000) else if (is_i64) @as(u32, 100) else @as(u32, 0));
                    if (score > best_score) {
                        best_score = score;
                        best_r = r;
                        best_tag = if (is_i64) ef.tag_i64 else ef.tag_table;
                    }
                }
            }
            const br = best_r orelse break;
            gpr_taken[br] = true;
            sp.pinned_regs[picked] = @intCast(br);
            sp.pinned_tags[picked] = best_tag;
            sp.pinned_live_in[picked] = p.reg_live.liveIn(lp.header_pc, @intCast(br));
            sp.pinned_live_out[picked] = mod_regs[br] and lp.end_pc + 1 < p.code.len and p.reg_live.liveIn(exit_pc, @intCast(br));
            picked += 1;
        }
        sp.pinned_count = picked;
    }

    // Collect unboxed XMM LoopRegCache (`xmm6..xmm11`) for hot non-captured `f64` regs in pure/inlined loops!
    if (!sp.has_io and !sp.has_out_of_line_call and have_live) {
        var fp_picked: u8 = 0;
        var fp_taken: [256]bool = @splat(false);
        while (fp_picked < max_fp_pinned_regs) {
            var best_r: ?usize = null;
            var best_score: u32 = 0;
            for (0..@min(pr.reg_tags.len, 256)) |r| {
                if (fp_taken[r]) continue;
                if (lp.kind == .for_num and r >= lp.for_base and r <= lp.for_base + 3) continue;
                if (pr.is_captured[r]) continue;
                if (use_count[r] >= 2 and loop_tags[r] == ef.m_f64) {
                    const li = p.reg_live.liveIn(lp.header_pc, @intCast(r));
                    const lo = lp.end_pc + 1 < p.code.len and p.reg_live.liveIn(exit_pc, @intCast(r));
                    if (!li and lo) continue;
                    if (!mod_regs[r] and !li) continue;
                    const score: u32 = @as(u32, use_count[r]) + (if (mod_regs[r]) @as(u32, 1000) else 0);
                    if (score > best_score) {
                        best_score = score;
                        best_r = r;
                    }
                }
            }
            const br = best_r orelse break;
            fp_taken[br] = true;
            sp.fp_pinned_regs[fp_picked] = @intCast(br);
            sp.fp_pinned_live_in[fp_picked] = p.reg_live.liveIn(lp.header_pc, @intCast(br));
            sp.fp_pinned_live_out[fp_picked] = mod_regs[br] and lp.end_pc + 1 < p.code.len and p.reg_live.liveIn(exit_pc, @intCast(br));
            fp_picked += 1;
        }
        sp.fp_pinned_count = fp_picked;
        if (fp_picked > 0) sp.has_fp_loop = true;
    }

    return sp;
}

fn findHoistedArrSlot(sp: *const ScalarLoopPlan, tbl_reg: u16, field_slot: ?u8) ?u8 {
    if (field_slot) |fsi| {
        for (sp.hoisted_arrs[0..sp.hoisted_arr_count]) |ha| {
            if (ha.field_str_id != 0 and ha.field_slot_idx == fsi) return ha.slot_idx;
        }
    }
    for (sp.hoisted_arrs[0..sp.hoisted_arr_count]) |ha| {
        if (ha.field_str_id == 0 and ha.tbl_reg == tbl_reg) return ha.slot_idx;
    }
    return null;
}

fn findHoistedFieldSlot(sp: *const ScalarLoopPlan, tbl_reg: u16, str_id: u32) ?u8 {
    for (sp.hoisted_fields[0..sp.hoisted_field_count]) |hf| {
        if (hf.tbl_reg == tbl_reg and hf.str_id == str_id) return hf.slot_idx;
    }
    return null;
}

fn addVerCheck(checks: *[max_ver_checks]VerBoundCheck, count: *u8, arr_slot: u8, range: IdxRange) bool {
    if (range == .none or range == .mod_zero_based) return false;
    for (checks[0..count.*]) |vc| {
        if (vc.arr_slot == arr_slot and std.meta.eql(vc.range, range)) return true;
    }
    if (count.* >= max_ver_checks) return false;
    checks[count.*] = .{ .arr_slot = arr_slot, .range = range };
    count.* += 1;
    return true;
}

/// General straight-line index-range + mode versioning analyzer for `for_num` loops.
/// Proves preheader-checkable `mode` and index bounds (`i + delta`, `(x % M) + 1`, `(x & K) + 1`,
/// const `C >= 1`) across both top-level loop instructions and single-target inlined callees,
/// plus alias closure against any unversioned writes in the loop.
fn analyzeLoopVersioning(
    prog: *const ef.Program,
    pr: *const ef.ProtoInfo,
    loop_idx: u16,
    sp: *ScalarLoopPlan,
    mod_regs: *const [256]bool,
) void {
    const lp = pr.loops[loop_idx];
    const p = pr.proto;
    if (lp.kind != .for_num or sp.has_io or sp.has_out_of_line_call or sp.hoisted_arr_count == 0) return;
    if (lp.end_pc <= lp.body_start or lp.end_pc - lp.body_start > 128) return;
    const exit_pc: usize = lp.end_pc + 1;
    // Skip if nested loop exists inside this loop or any break/ret exits the loop early
    for (pr.loops, 0..) |lp2, li2| {
        if (li2 != loop_idx and lp2.header_pc >= lp.body_start and lp2.header_pc <= lp.end_pc) return;
    }
    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        const ins = p.code[pc];
        if (ins.op == .ret or ins.op == .halt) return;
        switch (ins.op) {
            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                const tpc = cfg.jumpTarget(ins, pc);
                if (tpc < lp.body_start or tpc >= exit_pc) return;
            },
            else => {},
        }
    }
    const pos_step = (lp.const_step != null and lp.const_step.? > 0);
    // Initial candidate mode per hoisted array from static site analysis
    var cand_mode: [max_hoisted_arrs]u8 = @splat(0);
    for (sp.hoisted_arrs[0..sp.hoisted_arr_count], 0..) |ha, idx| {
        if (ha.sites_mask == 0) continue;
        var m = ha.sites_mask;
        var kind: ?ef.ArrayKind = null;
        var ok = true;
        while (m != 0) {
            const bit: u7 = @intCast(@ctz(m));
            m &= m - 1;
            const s = prog.sites[bit];
            if (s.is_flat_record) {
                ok = false;
                break;
            }
            if (kind) |prev| {
                if (prev != s.array_kind) {
                    ok = false;
                    break;
                }
            } else kind = s.array_kind;
        }
        if (ok) {
            if (kind) |k| {
                cand_mode[idx] = switch (k) {
                    .unboxed_i64 => ef.tag_i64,
                    .unboxed_f64 => ef.tag_f64,
                    .boxed9 => 3,
                };
            }
        }
    }

    var cand_checks: [max_ver_checks]VerBoundCheck = undefined;
    var cand_check_count: u8 = 0;
    var unver_written_sites: u128 = 0;

    // Collect jump targets in loop body
    var is_tgt: [256]bool = @splat(false);
    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        const ins = p.code[pc];
        switch (ins.op) {
            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                const tpc = cfg.jumpTarget(ins, pc);
                if (tpc >= lp.body_start and tpc - lp.body_start < 256) is_tgt[tpc - lp.body_start] = true;
            },
            else => {},
        }
    }

    const stepRange = struct {
        fn transfer(
            prog_in: *const ef.Program,
            cur_pr: *const ef.ProtoInfo,
            sp_in: *const ScalarLoopPlan,
            ins: bc.Instr,
            pc: usize,
            ranges: *[256]IdxRange,
            hf_slots: *[256]?u8,
            consts: *[256]?i64,
            inv_map: ?*const [8]?u16,
            top_mod: *const [256]bool,
        ) void {
            const cur_p = cur_pr.proto;
            const a = ins.a;
            if (a >= 256) return;
            switch (ins.op) {
                .move => {
                    if (ins.b < 256) {
                        ranges[a] = ranges[ins.b];
                        hf_slots[a] = hf_slots[ins.b];
                        consts[a] = consts[ins.b];
                    } else {
                        ranges[a] = .none;
                        hf_slots[a] = null;
                        consts[a] = null;
                    }
                },
                .load_int => {
                    const v: i64 = ins.aux;
                    consts[a] = v;
                    hf_slots[a] = null;
                    ranges[a] = if (v >= 1) .{ .const_idx = v } else .none;
                },
                .load_const => {
                    const k = cur_p.constants[ins.b];
                    hf_slots[a] = null;
                    if (k.isInt()) {
                        const v = k.asInt();
                        consts[a] = v;
                        ranges[a] = if (v >= 1) .{ .const_idx = v } else .none;
                    } else {
                        consts[a] = null;
                        ranges[a] = .none;
                    }
                },
                .get_upval => {
                    hf_slots[a] = null;
                    if (ins.b < cur_pr.upval_const_i64.len) {
                        if (cur_pr.upval_const_i64[ins.b]) |cv| {
                            consts[a] = cv;
                            ranges[a] = if (cv >= 1) .{ .const_idx = cv } else .none;
                            return;
                        }
                    }
                    consts[a] = null;
                    ranges[a] = .none;
                },
                .get_field => {
                    consts[a] = null;
                    hf_slots[a] = null;
                    ranges[a] = .none;
                    if (cur_pr.pc_builtin[pc] == .none and ins.c < cur_p.constants.len) {
                        const fk = cur_p.constants[ins.c];
                        if (fk.isHeap() and fk.heapType() == .string) {
                            if (prog_in.internString(String.fromHeader(fk.asHeap()).bytes())) |sid| {
                                const sm = if (cur_pr.pc_tbl_sites[pc] != 0) cur_pr.pc_tbl_sites[pc] else cur_pr.reg_sites[ins.b];
                                if (prog_in.flatFieldConstI64(sm, sid)) |cv| {
                                    consts[a] = cv;
                                    ranges[a] = if (cv >= 1) .{ .const_idx = cv } else .none;
                                    return;
                                }
                                const top_tbl: ?u16 = if (inv_map) |im| (if (ins.b < im.len) im[ins.b] else null) else ins.b;
                                if (top_tbl) |tt| {
                                    if (findHoistedFieldSlot(sp_in, tt, sid)) |fs| {
                                        hf_slots[a] = fs;
                                    }
                                }
                            }
                        }
                    }
                },
                .add_rk, .sub_rk => {
                    const rb = if (ins.b < 256) ranges[ins.b] else .none;
                    consts[a] = null;
                    hf_slots[a] = null;
                    ranges[a] = .none;
                    const k = cur_p.constants[ins.c];
                    if (k.isInt()) {
                        const kv = k.asInt();
                        if (rb == .iv_offset and @abs(kv) <= 512) {
                            const nd: i64 = @as(i64, rb.iv_offset) + (if (ins.op == .add_rk) kv else -kv);
                            if (@abs(nd) <= 1024) ranges[a] = .{ .iv_offset = @intCast(nd) };
                        } else if (ins.op == .add_rk and kv == 1 and rb == .mod_zero_based) {
                            ranges[a] = .{ .one_to_bound = rb.mod_zero_based };
                        }
                    }
                },
                .add => {
                    const rb = if (ins.b < 256) ranges[ins.b] else .none;
                    const rc = if (ins.c < 256) ranges[ins.c] else .none;
                    const cb = if (ins.b < 256) consts[ins.b] else null;
                    const cc = if (ins.c < 256) consts[ins.c] else null;
                    consts[a] = null;
                    hf_slots[a] = null;
                    ranges[a] = .none;
                    if (cc != null and cc.? == 1 and rb == .mod_zero_based) {
                        ranges[a] = .{ .one_to_bound = rb.mod_zero_based };
                    } else if (cb != null and cb.? == 1 and rc == .mod_zero_based) {
                        ranges[a] = .{ .one_to_bound = rc.mod_zero_based };
                    } else if (cc != null and @abs(cc.?) <= 512 and rb == .iv_offset) {
                        const nd: i64 = @as(i64, rb.iv_offset) + cc.?;
                        if (@abs(nd) <= 1024) ranges[a] = .{ .iv_offset = @intCast(nd) };
                    } else if (cb != null and @abs(cb.?) <= 512 and rc == .iv_offset) {
                        const nd: i64 = @as(i64, rc.iv_offset) + cb.?;
                        if (@abs(nd) <= 1024) ranges[a] = .{ .iv_offset = @intCast(nd) };
                    }
                },
                .mod_rk => {
                    consts[a] = null;
                    hf_slots[a] = null;
                    ranges[a] = .none;
                    const k = cur_p.constants[ins.c];
                    const bt = if (pc < cur_pr.pc_b_tags.len and cur_pr.pc_b_tags[pc] != 0) cur_pr.pc_b_tags[pc] else cur_pr.reg_tags[ins.b];
                    if (k.isInt() and k.asInt() >= 1 and (bt & ef.m_f64) == 0) {
                        ranges[a] = .{ .mod_zero_based = .{ .const_val = k.asInt() } };
                    }
                },
                .mod => {
                    const cc = if (ins.c < 256) consts[ins.c] else null;
                    const hfc = if (ins.c < 256) hf_slots[ins.c] else null;
                    consts[a] = null;
                    hf_slots[a] = null;
                    ranges[a] = .none;
                    const bt = if (pc < cur_pr.pc_b_tags.len and cur_pr.pc_b_tags[pc] != 0) cur_pr.pc_b_tags[pc] else cur_pr.reg_tags[ins.b];
                    const ct = if (pc < cur_pr.pc_c_tags.len and cur_pr.pc_c_tags[pc] != 0) cur_pr.pc_c_tags[pc] else cur_pr.reg_tags[ins.c];
                    if ((bt & ef.m_f64) == 0 and (ct & ef.m_f64) == 0) {
                        if (cc) |kv| {
                            if (kv >= 1) ranges[a] = .{ .mod_zero_based = .{ .const_val = kv } };
                        } else if (hfc) |fs| {
                            ranges[a] = .{ .mod_zero_based = .{ .hoisted_field = fs } };
                        } else if (inv_map) |im| {
                            if (ins.c < im.len) {
                                if (im[ins.c]) |tr| {
                                    if (tr < 256 and !top_mod[tr]) ranges[a] = .{ .mod_zero_based = .{ .inv_reg = tr } };
                                }
                            }
                        } else if (ins.c < 256 and !top_mod[ins.c]) {
                            ranges[a] = .{ .mod_zero_based = .{ .inv_reg = ins.c } };
                        }
                    }
                },
                .band_rk => {
                    consts[a] = null;
                    hf_slots[a] = null;
                    ranges[a] = .none;
                    const k = cur_p.constants[ins.c];
                    if (k.isInt() and k.asInt() >= 0 and k.asInt() < std.math.maxInt(i64)) {
                        ranges[a] = .{ .mod_zero_based = .{ .const_val = k.asInt() + 1 } };
                    }
                },
                else => {
                    if (bc_live.mayWrite(ins, @intCast(pc), cur_p.code.len, a)) {
                        ranges[a] = .none;
                        hf_slots[a] = null;
                        consts[a] = null;
                    }
                },
            }
        }
    };

    var ranges: [256]IdxRange = @splat(.none);
    var hf_slots: [256]?u8 = @splat(null);
    var consts: [256]?i64 = @splat(null);
    ranges[lp.for_base] = .{ .iv_offset = 0 };
    ranges[lp.for_base + 3] = .{ .iv_offset = 0 };

    for (lp.body_start..@min(lp.end_pc + 1, p.code.len)) |pc| {
        if (pc - lp.body_start < 256 and is_tgt[pc - lp.body_start]) {
            @memset(&ranges, .none);
            @memset(&hf_slots, null);
            @memset(&consts, null);
            ranges[lp.for_base] = .{ .iv_offset = 0 };
            ranges[lp.for_base + 3] = .{ .iv_offset = 0 };
        }
        const ins = p.code[pc];
        if (ins.op == .get_index and pr.pc_builtin[pc] == .none) {
            const fsi = if (ins.b < 256) hf_slots[ins.b] else null;
            if (findHoistedArrSlot(sp, ins.b, fsi)) |aslot| {
                if (cand_mode[aslot] != 0) {
                    const kr = if (ins.c < 256) ranges[ins.c] else .none;
                    const usable = switch (kr) {
                        .iv_offset => pos_step,
                        .one_to_bound, .const_idx => true,
                        else => false,
                    };
                    if (usable) _ = addVerCheck(&cand_checks, &cand_check_count, aslot, kr);
                }
            }
            if (ins.a < 256) {
                ranges[ins.a] = .none;
                hf_slots[ins.a] = null;
                consts[ins.a] = null;
            }
        } else if (ins.op == .set_index) {
            const fsi = if (ins.a < 256) hf_slots[ins.a] else null;
            const sm = if (pr.pc_tbl_sites[pc] != 0) pr.pc_tbl_sites[pc] else pr.reg_sites[ins.a];
            if (findHoistedArrSlot(sp, ins.a, fsi)) |aslot| {
                const cm = cand_mode[aslot];
                if (cm != 0) {
                    const vt = if (pr.pc_c_tags[pc] != 0) pr.pc_c_tags[pc] else pr.reg_tags[ins.c];
                    const tag_ok = switch (cm) {
                        ef.tag_i64 => (vt == ef.m_i64),
                        ef.tag_f64 => (vt == ef.m_f64),
                        3 => (vt != 0 and (vt & (ef.m_table | ef.m_nil)) == 0),
                        else => false,
                    };
                    const kr = if (ins.b < 256) ranges[ins.b] else .none;
                    const range_ok = switch (kr) {
                        .iv_offset => pos_step,
                        .one_to_bound, .const_idx => true,
                        else => false,
                    };
                    if (!tag_ok or !range_ok or !addVerCheck(&cand_checks, &cand_check_count, aslot, kr)) {
                        cand_mode[aslot] = 0;
                        unver_written_sites |= sm;
                    }
                } else {
                    unver_written_sites |= sm;
                }
            } else {
                unver_written_sites |= sm;
            }
        } else if (ins.op == .call and pr.pc_builtin[pc] == .none and ins.b != bc.all_results and ins.c != bc.all_results) {
            const fm = pr.pc_call_fns[pc];
            if (@popCount(fm) == 1) {
                const cpid: usize = @ctz(fm);
                const cpr = &prog.protos[cpid];
                const cp = cpr.proto;
                if (cpr.effect.can_inline_call and !cpr.effect.has_non_flat_scratch_alloc and cp.num_params <= 8 and cp.code.len <= 160) {
                    var p_orig: [8]?u16 = @splat(null);
                    var cranges: [256]IdxRange = @splat(.none);
                    var chf: [256]?u8 = @splat(null);
                    var cconsts: [256]?i64 = @splat(null);
                    const pcap: usize = @min(@as(usize, @min(cp.num_params, ins.b)), 8);
                    for (0..pcap) |pi_arg| {
                        var orig_r: u16 = ins.a + 1 + @as(u16, @intCast(pi_arg));
                        var sc: usize = pc;
                        var st: usize = 0;
                        while (sc > lp.body_start and st < 12) : (st += 1) {
                            sc -= 1;
                            const si = p.code[sc];
                            if (si.op == .move and si.a == orig_r) {
                                orig_r = si.b;
                                break;
                            }
                            if (bc_live.mayWrite(si, @intCast(sc), p.code.len, orig_r)) break;
                        }
                        if (orig_r < 256) {
                            if (!mod_regs[orig_r]) p_orig[pi_arg] = orig_r;
                            cranges[pi_arg] = ranges[orig_r];
                            chf[pi_arg] = hf_slots[orig_r];
                            cconsts[pi_arg] = consts[orig_r];
                        }
                    }
                    var cis_tgt: [256]bool = @splat(false);
                    var c_first_ctrl: usize = cp.code.len;
                    var c_has_backedge: bool = false;
                    for (cp.code, 0..) |ci, cpc| {
                        switch (ci.op) {
                            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                                if (cpc < c_first_ctrl) c_first_ctrl = cpc;
                                const ct = cfg.jumpTarget(ci, cpc);
                                if (ct <= cpc) c_has_backedge = true;
                                if (ct < 256) cis_tgt[ct] = true;
                            },
                            .for_prep, .for_loop, .tfor_loop => {
                                if (cpc < c_first_ctrl) c_first_ctrl = cpc;
                                c_has_backedge = true;
                            },
                            else => {},
                        }
                    }
                    var c_post_ctrl_written: [256]bool = @splat(false);
                    if (!c_has_backedge and c_first_ctrl < cp.code.len) {
                        const cnregs = @min(@as(usize, cp.num_registers), 256);
                        for (c_first_ctrl..cp.code.len) |cpc| {
                            const ci = cp.code[cpc];
                            for (0..cnregs) |rr| {
                                if ((ci.op == .call and rr >= ci.a) or bc_live.mayWrite(ci, @intCast(cpc), cp.code.len, @intCast(rr))) {
                                    c_post_ctrl_written[rr] = true;
                                }
                            }
                        }
                    }
                    var c_dom_entry: [256]bool = @splat(false);
                    if (!c_has_backedge and c_first_ctrl < cp.code.len) {
                        for (0..256) |rr| {
                            if (!c_post_ctrl_written[rr]) c_dom_entry[rr] = true;
                        }
                    }
                    for (cp.code, 0..) |ci, cpc| {
                        if (cpc < 256 and cis_tgt[cpc]) {
                            for (0..256) |rr| {
                                if (!c_dom_entry[rr]) {
                                    cranges[rr] = .none;
                                    chf[rr] = null;
                                    cconsts[rr] = null;
                                }
                            }
                        }
                        if (ci.op == .get_index and cpr.pc_builtin[cpc] == .none) {
                            const fsi = if (ci.b < 256) chf[ci.b] else null;
                            const top_t = if (ci.b < pcap) (p_orig[ci.b] orelse 0xffff) else 0xffff;
                            if (findHoistedArrSlot(sp, top_t, fsi)) |aslot| {
                                if (cand_mode[aslot] != 0) {
                                    const kr = if (ci.c < 256) cranges[ci.c] else .none;
                                    const usable = switch (kr) {
                                        .iv_offset => pos_step,
                                        .one_to_bound, .const_idx => true,
                                        else => false,
                                    };
                                    if (usable) _ = addVerCheck(&cand_checks, &cand_check_count, aslot, kr);
                                }
                            }
                            if (ci.a < 256) {
                                cranges[ci.a] = .none;
                                chf[ci.a] = null;
                                cconsts[ci.a] = null;
                            }
                        } else if (ci.op == .set_index) {
                            const fsi = if (ci.a < 256) chf[ci.a] else null;
                            const top_t = if (ci.a < pcap) (p_orig[ci.a] orelse 0xffff) else 0xffff;
                            const sm = if (cpr.pc_tbl_sites[cpc] != 0) cpr.pc_tbl_sites[cpc] else cpr.reg_sites[ci.a];
                            if (findHoistedArrSlot(sp, top_t, fsi)) |aslot| {
                                const cm = cand_mode[aslot];
                                if (cm != 0) {
                                    const vt = if (cpr.pc_c_tags[cpc] != 0) cpr.pc_c_tags[cpc] else cpr.reg_tags[ci.c];
                                    const tag_ok = switch (cm) {
                                        ef.tag_i64 => (vt == ef.m_i64),
                                        ef.tag_f64 => (vt == ef.m_f64),
                                        3 => (vt != 0 and (vt & (ef.m_table | ef.m_nil)) == 0),
                                        else => false,
                                    };
                                    const kr = if (ci.b < 256) cranges[ci.b] else .none;
                                    const range_ok = switch (kr) {
                                        .iv_offset => pos_step,
                                        .one_to_bound, .const_idx => true,
                                        else => false,
                                    };
                                    if (!tag_ok or !range_ok or !addVerCheck(&cand_checks, &cand_check_count, aslot, kr)) {
                                        cand_mode[aslot] = 0;
                                        unver_written_sites |= sm;
                                    }
                                } else {
                                    unver_written_sites |= sm;
                                }
                            } else {
                                unver_written_sites |= sm;
                            }
                        } else if (ci.op == .call) {
                            // Nested call inside inlined callee: conservatively mark any written sites unversioned
                            unver_written_sites |= cpr.effect.writes_sites;
                        } else {
                            stepRange.transfer(prog, cpr, sp, ci, cpc, &cranges, &chf, &cconsts, &p_orig, mod_regs);
                        }
                    }
                } else {
                    unver_written_sites |= cpr.effect.writes_sites;
                }
            } else {
                var m = fm;
                while (m != 0) {
                    const cpid: usize = @ctz(m);
                    m &= m - 1;
                    unver_written_sites |= prog.protos[cpid].effect.writes_sites;
                }
            }
            const nres: usize = @min(@as(usize, ins.c), 256 -| ins.a);
            for (0..nres) |ri| {
                ranges[ins.a + ri] = .none;
                hf_slots[ins.a + ri] = null;
                consts[ins.a + ri] = null;
            }
        } else {
            stepRange.transfer(prog, pr, sp, ins, pc, &ranges, &hf_slots, &consts, null, mod_regs);
        }
    }

    // Alias safety closure: if any unversioned write could alias a versioned array, disqualify it!
    var alias_changed = true;
    while (alias_changed) {
        alias_changed = false;
        for (sp.hoisted_arrs[0..sp.hoisted_arr_count], 0..) |ha, idx| {
            if (cand_mode[idx] != 0 and (ha.sites_mask & unver_written_sites) != 0) {
                cand_mode[idx] = 0;
                if (ha.is_written) unver_written_sites |= ha.sites_mask;
                alias_changed = true;
            }
        }
    }

    // Commit versioned arrays and their preheader bound checks
    var vmask: u8 = 0;
    for (sp.hoisted_arrs[0..sp.hoisted_arr_count], 0..) |*ha, idx| {
        if (cand_mode[idx] != 0) {
            ha.ver_mode = cand_mode[idx];
            if (ha.slot_idx < 8) vmask |= @as(u8, 1) << @intCast(ha.slot_idx);
        }
    }
    sp.ver_arr_mask = vmask;
    if (vmask != 0) {
        var out_n: u8 = 0;
        for (cand_checks[0..cand_check_count]) |vc| {
            if (vc.arr_slot < 8 and (vmask & (@as(u8, 1) << @intCast(vc.arr_slot))) != 0) {
                sp.ver_checks[out_n] = vc;
                out_n += 1;
            }
        }
        sp.ver_check_count = out_n;
    }
}

pub fn buildPlans(mem: std.mem.Allocator, prog: *ef.Program) !PlanSet {
    var vec_list: std.ArrayList(VecLoopPlan) = .empty;
    var scalar_list: std.ArrayList(ScalarLoopPlan) = .empty;

    for (prog.protos) |*pr| {
        for (pr.loops, 0..) |_, li| {
            if (tryBuildVecPlan(prog, pr, @intCast(li))) |vp| {
                try vec_list.append(mem, vp);
                pr.has_vec_loop = true;
                prog.vec_loops_found += 1;
                if (vp.has_int_div) {
                    pr.has_hoisted_div = true;
                    prog.hoisted_div_loops += 1;
                }
            }
            // Always build ScalarLoopPlan too so even if a VecLoopPlan bails out (alias/boxed/short),
            // the scalar loop still gets GPR/XMM LoopRegCache, hoisted arrays, fields, and divisors!
            const sp = buildScalarLoopPlan(prog, pr, @intCast(li));
            if (sp.hoisted_div_count > 0) {
                pr.has_hoisted_div = true;
                prog.hoisted_div_loops += 1;
            }
            if (sp.has_call and (sp.has_out_of_line_call or sp.has_small_set_dispatch or sp.pinned_count > 0 or sp.has_stateful_effect)) {
                pr.has_cross_call_hoist = true;
                prog.cross_call_hoist_loops += 1;
            }
            try scalar_list.append(mem, sp);
        }
    }

    return .{
        .vec_plans = try vec_list.toOwnedSlice(mem),
        .scalar_plans = try scalar_list.toOwnedSlice(mem),
    };
}
