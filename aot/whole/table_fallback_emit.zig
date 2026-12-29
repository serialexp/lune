//! Whole-program x86-64-v3 code emitter for Phase 2C table-fallback-v1
//! (100% deterministic lifetimes, ZERO tracing GC).
//!
//! ABI invariants:
//! - `r12` = `main_rbp` (pinned globally: stdout buffer + argv + 160 B Arena + 24 KiB stack arena + call/ret spill).
//! - `r13, r14, r15` = live `cli_print_rt` stdout stream state (preserved across all calls and runtime helpers).
//! - `rbp` = active function's frame pointer (`r12` in main, standard `push rbp; mov rbp, rsp` in callees).
//! - Every VM register is stored as a 16-byte tagged slot `(bits: u64, tag: u64)` in its frame (or in a 16-byte
//!   arena cell if `is_captured[r] == true`, so closures/siblings/loop-detach never dangle).
//! - Inline fast paths:
//!   - Dense array `get_index` / `set_index` (6-instruction inline `k < arr_cap` check, 0 function calls on hits).
//!   - Inline `TAG_I64` arithmetic/comparison fast paths + unsigned magic-multiply for constant `% k` / `// k`.
//!   - Unboxed `i64` `for_num` loops (zero tag checks on back-edge when init/limit/step are integers).
//!   - Hoisted `loop_scratch` tables (`table_clear_reuse` in O(1)), `HDR_OWNS_CHILDREN` automatic recursive drop,
//!     and `MoveAction.transfer_drop_dst` immediate old-table reclamation (`current = next_table`).
//!   - Guaranteed `arena_destroy` on EVERY exit (normal, print error, runtime fault, OOM -> 0 leaked VMAs).
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const alloc = @import("table_fallback_alloc.zig");
const trt = @import("table_fallback_rt.zig");
const q = @import("table_fallback_proof.zig");
const fault = @import("table_fallback_fault.zig");
const Options = @import("passes.zig").Options;

const A = x.Assembler;
const L = x.Label;

const arena_off: i32 = -alloc.arena_size; // -160
const stack_buf_off: i32 = arena_off - @as(i32, alloc.stack_arena_bytes); // -24736
const spill_slots: usize = 32;
const spill_off: i32 = stack_buf_off - @as(i32, spill_slots * 16); // -25248
const ret_cnt_off: i32 = spill_off - 8; // -25256
const print_save_off: i32 = ret_cnt_off - 32; // -25288: [+0]=active(0/1), +8=r13, +16=r14, +24=r15
const div_cache_slots: usize = 2;
const div_cache_off: i32 = print_save_off - @as(i32, div_cache_slots * 32); // -25352: 2 x {divisor, magic, shift, d_minus_1}
const main_regs_top: i32 = div_cache_off - 8; // -25360

const argv_argc_off: i32 = rt.block + 64;
const argv_ptr_off: i32 = rt.block + 72;

fn align16(n: i32) i32 {
    return (n + 15) & ~@as(i32, 15);
}

fn mulR10(a: *A) !void {
    try rt.raw(a, &.{ 0x49, 0xf7, 0xe2 }); // mul r10 (rdx:rax = rax * r10)
}

fn divRcx(a: *A) !void {
    try rt.raw(a, &.{ 0x48, 0xf7, 0xf1 }); // div rcx (unsigned rdx:rax / rcx -> rax=quot, rdx=rem)
}

fn roundDownXmm0(a: *A) !void {
    try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 }); // vroundsd xmm0, xmm0, xmm0, 9
}

fn roundUpXmm0(a: *A) !void {
    try rt.raw(a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 10 }); // vroundsd xmm0, xmm0, xmm0, 10
}

fn computeMagicU64(d: u64) struct { magic: u64, shift: u6 } {
    const s: u6 = @intCast(63 - @clz(d));
    const num: u128 = (@as(u128, 1) << (@as(u7, 64) + @as(u7, s))) + @as(u128, d) - 1;
    const m: u64 = @intCast(num / @as(u128, d));
    return .{ .magic = m, .shift = s };
}

const Emitter = struct {
    a: *A,
    mem: std.mem.Allocator,
    prog: *q.Program,
    path: []const u8,
    print: rt.Labels,
    l: cli.Labels,
    al: alloc.Labels,
    t: trt.Labels,
    faults: fault.FaultTable,

    finish: L,
    oom_lbl: L,
    rt_show: L,
    rt_str_span: L,
    rt_arg_get: L,
    rt_tonumber: L,
    rt_str_eq: L,
    rt_eq_val: L,
    rt_pow_f64: L,
    str_table_lbl: L,
    str_data_labels: []L,
    proto_labels: []L,
    proto_needed: []bool,

    main_frame_sub: i32 = 0,
    main_reg_base: i32 = 0,
    cur_pi: *const q.ProtoInfo = undefined,
    cur_reg_base: i32 = 0,
    cur_pc_labels: []L = &.{},
    cur_ret_lbl: L = undefined,
    cur_planned_caches: []const ?LoopCache = &.{},
    active_cache: ?LoopCache = null,
    cur_deopts: std.ArrayList(DeoptStub) = .empty,
    in_rax_reg: ?u16 = null,
    next_rax_reg: ?u16 = null,

    const DeoptStub = struct {
        pc: usize,
        lbl: L,
    };

    const CacheLoc = union(enum) {
        none,
        gp: x.Reg,
    };

    const CacheSlot = struct {
        vm_reg: u16,
        loc: CacheLoc,
        dirty: bool,
        load_on_enter: bool,
        flush_on_exit: bool,
    };

    const HoistedDiv = struct {
        vm_reg: u16,
        slot_off: i32,
    };

    const LoopCache = struct {
        loop_id: usize,
        header_pc: usize,
        body_start: usize,
        end_pc: usize,
        exit_pc: usize,
        exit_lbl: L,
        for_base: u16,
        share_for_var: bool, // true if for_base+3 is never written in body -> shares slot with for_base
        slots: [12]CacheSlot = undefined,
        slot_count: usize = 0,
        dense_tbl_reg: ?u16 = null,
        dense_site_id: u16 = 0,
        dense_buf_reg: x.Reg = .r14,
        dense_cap_reg: x.Reg = .r15,
        divs: [div_cache_slots]HoistedDiv = undefined,
        div_count: usize = 0,
        int_spec: bool = false,
        entry_guards: [16]u16 = undefined,
        guard_count: usize = 0,
        spec_i64: q.LiveSet = .{ 0, 0, 0, 0 },
        spec_written: q.LiveSet = .{ 0, 0, 0, 0 },
        spec_live_out: q.LiveSet = .{ 0, 0, 0, 0 },

        fn setBit(ls: *q.LiveSet, r: u16) void {
            if (r < 256) ls[r >> 6] |= @as(u64, 1) << @intCast(r & 63);
        }

        fn find(self: *const LoopCache, r: u16) CacheLoc {
            const eff = if (self.share_for_var and r == self.for_base + 3) self.for_base else r;
            for (self.slots[0..self.slot_count]) |s| {
                if (s.vm_reg == eff) return s.loc;
            }
            return .none;
        }

        fn findDiv(self: *const LoopCache, r: u16) ?i32 {
            for (self.divs[0..self.div_count]) |d| {
                if (d.vm_reg == r) return d.slot_off;
            }
            return null;
        }

        fn isSpecI64(self: *const LoopCache, r: u16) bool {
            return q.liveHas(self.spec_i64, r);
        }

        fn isCached(self: *const LoopCache, r: u16) bool {
            return self.find(r) != .none or self.isSpecI64(r);
        }

        fn addGuard(self: *LoopCache, r: u16) bool {
            for (self.entry_guards[0..self.guard_count]) |g| {
                if (g == r) return true;
            }
            if (self.guard_count >= self.entry_guards.len) return false;
            self.entry_guards[self.guard_count] = r;
            self.guard_count += 1;
            return true;
        }
    };

    fn addDeopt(e: *Emitter, pc: usize) !L {
        const lbl = try e.a.label();
        try e.cur_deopts.append(e.mem, .{ .pc = pc, .lbl = lbl });
        return lbl;
    }

    fn regOff(e: *const Emitter, r: u16) i32 {
        return e.cur_reg_base - @as(i32, r) * 16;
    }

    fn jumpLabelFor(e: *const Emitter, target: usize) L {
        if (e.active_cache) |lc| {
            if (target == lc.exit_pc) return lc.exit_lbl;
        }
        return e.cur_pc_labels[target];
    }

    fn emitArenaPtr(e: *Emitter, dst: x.Reg) !void {
        try alloc.leaRegMem(e.a, dst, .r12, arena_off);
    }

    /// Load tagged register `r` into `(val_reg, tag_reg)`. Handles `is_captured[r]` and `LoopCache` transparently!
    fn scratchPtrReg(a: x.Reg, b: x.Reg) x.Reg {
        if (a != .r11 and b != .r11) return .r11;
        if (a != .r10 and b != .r10) return .r10;
        return .rax;
    }

    fn loadReg(e: *Emitter, r: u16, val_reg: x.Reg, tag_reg: x.Reg) !void {
        if (e.active_cache) |lc| {
            switch (lc.find(r)) {
                .gp => |g| {
                    if (val_reg == .rax or tag_reg == .rax) e.in_rax_reg = null;
                    if (val_reg != g) try e.a.movRegReg(val_reg, g);
                    try e.a.movRegImm32(tag_reg, q.tag_i64);
                    return;
                },
                .none => {
                    if (lc.isSpecI64(r)) {
                        try e.loadRegBits(r, val_reg);
                        if (tag_reg == .rax) e.in_rax_reg = null;
                        try e.a.movRegImm32(tag_reg, q.tag_i64);
                        return;
                    }
                },
            }
        }
        if (val_reg == .rax or tag_reg == .rax) e.in_rax_reg = null;
        const off = e.regOff(r);
        if (e.cur_pi.is_captured[r]) {
            const ptr = scratchPtrReg(val_reg, tag_reg);
            if (ptr == .rax) e.in_rax_reg = null;
            try e.a.movRegMem(ptr, .rbp, off);
            try e.a.movRegMem(val_reg, ptr, 0);
            try e.a.movRegMem(tag_reg, ptr, 8);
        } else {
            try e.a.movRegMem(val_reg, .rbp, off);
            try e.a.movRegMem(tag_reg, .rbp, off + 8);
        }
    }

    fn loadRegBits(e: *Emitter, r: u16, val_reg: x.Reg) !void {
        if (e.active_cache) |lc| {
            switch (lc.find(r)) {
                .gp => |g| {
                    if (val_reg == .rax) e.in_rax_reg = null;
                    if (val_reg != g) try e.a.movRegReg(val_reg, g);
                    return;
                },
                .none => {},
            }
            if (e.in_rax_reg != null and e.in_rax_reg.? == r) {
                if (val_reg != .rax) try e.a.movRegReg(val_reg, .rax);
                return;
            }
        }
        if (val_reg == .rax) e.in_rax_reg = null;
        const off = e.regOff(r);
        if (e.cur_pi.is_captured[r]) {
            const ptr = scratchPtrReg(val_reg, val_reg);
            if (ptr == .rax) e.in_rax_reg = null;
            try e.a.movRegMem(ptr, .rbp, off);
            try e.a.movRegMem(val_reg, ptr, 0);
        } else {
            try e.a.movRegMem(val_reg, .rbp, off);
        }
    }

    fn loadRegTag(e: *Emitter, r: u16, tag_reg: x.Reg) !void {
        if (tag_reg == .rax) e.in_rax_reg = null;
        if (e.active_cache) |lc| {
            if (lc.isCached(r)) {
                try e.a.movRegImm32(tag_reg, q.tag_i64);
                return;
            }
        }
        const off = e.regOff(r);
        if (e.cur_pi.is_captured[r]) {
            const ptr = scratchPtrReg(tag_reg, tag_reg);
            try e.a.movRegMem(ptr, .rbp, off);
            try e.a.movRegMem(tag_reg, ptr, 8);
        } else {
            try e.a.movRegMem(tag_reg, .rbp, off + 8);
        }
    }

    fn storeReg(e: *Emitter, r: u16, val_reg: x.Reg, tag_reg: x.Reg) !void {
        if (e.in_rax_reg != null and e.in_rax_reg.? == r) e.in_rax_reg = null;
        if (e.active_cache) |lc| {
            switch (lc.find(r)) {
                .gp => |g| {
                    if (g != val_reg) try e.a.movRegReg(g, val_reg);
                    return;
                },
                .none => {
                    if (lc.isSpecI64(r)) {
                        try e.a.movMemReg(.rbp, e.regOff(r), val_reg);
                        return;
                    }
                },
            }
        }
        const off = e.regOff(r);
        if (e.cur_pi.is_captured[r]) {
            const ptr = scratchPtrReg(val_reg, tag_reg);
            try e.a.movRegMem(ptr, .rbp, off);
            try e.a.movMemReg(ptr, 0, val_reg);
            try e.a.movMemReg(ptr, 8, tag_reg);
        } else {
            try e.a.movMemReg(.rbp, off, val_reg);
            try e.a.movMemReg(.rbp, off + 8, tag_reg);
        }
    }

    fn storeRegTagImm(e: *Emitter, r: u16, val_reg: x.Reg, tag: u8) !void {
        if (e.in_rax_reg != null and e.in_rax_reg.? == r) e.in_rax_reg = null;
        if (e.active_cache) |lc| {
            switch (lc.find(r)) {
                .gp => |g| {
                    if (g != val_reg) try e.a.movRegReg(g, val_reg);
                    return;
                },
                .none => {
                    if (lc.isSpecI64(r)) {
                        try e.a.movMemReg(.rbp, e.regOff(r), val_reg);
                        return;
                    }
                },
            }
        }
        const off = e.regOff(r);
        if (e.cur_pi.is_captured[r]) {
            const ptr = scratchPtrReg(val_reg, val_reg);
            try e.a.movRegMem(ptr, .rbp, off);
            try e.a.movMemReg(ptr, 0, val_reg);
            try e.a.movMemImm32(ptr, 8, tag);
        } else {
            try e.a.movMemReg(.rbp, off, val_reg);
            try e.a.movMemImm32(.rbp, off + 8, tag);
        }
    }

    fn storeRegImm(e: *Emitter, r: u16, bits: i64, tag: u8) !void {
        if (e.in_rax_reg != null and e.in_rax_reg.? == r) e.in_rax_reg = null;
        if (e.active_cache) |lc| {
            switch (lc.find(r)) {
                .gp => |g| {
                    try e.a.movRegImm64(g, bits);
                    return;
                },
                .none => {
                    if (lc.isSpecI64(r)) {
                        const off = e.regOff(r);
                        if (bits >= std.math.minInt(i32) and bits <= std.math.maxInt(i32)) {
                            try e.a.movMemImm32(.rbp, off, @intCast(bits));
                        } else {
                            e.in_rax_reg = null;
                            try e.a.movRegImm64(.rax, bits);
                            try e.a.movMemReg(.rbp, off, .rax);
                        }
                        return;
                    }
                },
            }
        }
        const off = e.regOff(r);
        if (e.cur_pi.is_captured[r]) {
            try e.a.movRegMem(.r11, .rbp, off);
            if (bits >= std.math.minInt(i32) and bits <= std.math.maxInt(i32)) {
                try e.a.movMemImm32(.r11, 0, @intCast(bits));
            } else {
                e.in_rax_reg = null;
                try e.a.movRegImm64(.rax, bits);
                try e.a.movMemReg(.r11, 0, .rax);
            }
            try e.a.movMemImm32(.r11, 8, tag);
        } else {
            if (bits >= std.math.minInt(i32) and bits <= std.math.maxInt(i32)) {
                try e.a.movMemImm32(.rbp, off, @intCast(bits));
            } else {
                e.in_rax_reg = null;
                try e.a.movRegImm64(.rax, bits);
                try e.a.movMemReg(.rbp, off, .rax);
            }
            try e.a.movMemImm32(.rbp, off + 8, tag);
        }
    }

    fn planLoopCache(e: *Emitter, lp_idx: usize) !?LoopCache {
        const pi = e.cur_pi;
        const p = pi.proto;
        const lp = pi.loops[lp_idx];
        if (lp.kind != .for_num) return null;
        if (!pi.pc_facts[lp.header_pc].for_int_loop) return null;
        // Must be an innermost loop (no child loops)
        for (pi.loops) |other| {
            if (other.parent) |par| {
                if (par == lp_idx) return null;
            }
        }
        const fb = lp.for_base;
        if (fb + 3 >= pi.reg_facts.len) return null;
        if (pi.is_captured[fb] or pi.is_captured[fb + 1] or pi.is_captured[fb + 2] or pi.is_captured[fb + 3]) return null;

        const body_start: usize = lp.body_start;
        const end_pc: usize = lp.end_pc;
        const exit_pc: usize = end_pc + 1;
        if (body_start > end_pc or end_pc >= p.code.len) return null;

        // Verify no external jump lands inside body_start..end_pc
        for (p.code, 0..) |ins, pc| {
            if (pc >= lp.header_pc and pc <= end_pc) continue;
            const succ = @import("../../src/bc_liveness.zig").successors(ins, @intCast(pc), p.code.len);
            for (succ) |opt_t| {
                if (opt_t) |tpc| {
                    if (tpc >= body_start and tpc <= end_pc) return null;
                }
            }
        }

        const in_facts = pi.loop_in_facts[lp_idx];
        const live_in = pi.loop_live_in[lp_idx];
        const live_out = pi.loop_live_out[lp_idx];
        const nregs = @min(pi.reg_facts.len, 256);
        var read_cnt: [256]u16 = @splat(0);
        var write_cnt: [256]u16 = @splat(0);
        var non_i64_touch: [256]bool = @splat(false);
        var non_i64_def: [256]bool = @splat(false);
        var non_spec_use: [256]bool = @splat(false);
        var get_idx_def: [256]bool = @splat(false);
        var has_float_op = false;
        var saw_poly_arith = false;
        var tbl_access_cnt: [256]u16 = @splat(0);
        var tbl_sites: [256]u128 = @splat(0);
        var tbl_writes_sites: u128 = 0;
        var tbl_write_regs: [256]u128 = @splat(0);
        var has_unknown_set = false;
        var div_cands: [8]u16 = undefined;
        var div_cand_cnt: usize = 0;

        var pc: usize = body_start;
        while (pc < end_pc) : (pc += 1) {
            const ins = p.code[pc];
            const pf = pi.pc_facts[pc];
            // Disallow calls, closures, returns, upval writes inside cached inner loop
            switch (ins.op) {
                .call, .closure, .ret, .halt, .set_upval, .close_upvalues => return null,
                else => {},
            }
            // All jump targets inside body must stay in body_start..exit_pc
            const succ = @import("../../src/bc_liveness.zig").successors(ins, @intCast(pc), p.code.len);
            for (succ) |opt_t| {
                if (opt_t) |tpc| {
                    if (tpc < body_start or tpc > exit_pc) return null;
                }
            }

            switch (ins.op) {
                .load_nil, .load_bool => {
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true;
                        non_i64_def[ins.a] = true;
                    }
                },
                .load_int => {
                    if (ins.a < 256) write_cnt[ins.a] += 1;
                },
                .load_const => {
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        if (!p.constants[ins.b].isInt()) {
                            non_i64_touch[ins.a] = true;
                            non_i64_def[ins.a] = true;
                            if (p.constants[ins.b].isFloat()) has_float_op = true;
                        }
                    }
                },
                .move => {
                    if (ins.b < 256) read_cnt[ins.b] += 1;
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        if (pi.reg_facts[ins.b].tags != q.m_i64) {
                            non_i64_touch[ins.a] = true;
                            non_i64_touch[ins.b] = true;
                            non_i64_def[ins.a] = true;
                            non_spec_use[ins.b] = true;
                        }
                    }
                },
                .new_table, .get_global, .get_upval => {
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true;
                        non_i64_def[ins.a] = true;
                    }
                },
                .get_field => {
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        non_i64_touch[ins.b] = true;
                        non_spec_use[ins.b] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true;
                        non_i64_def[ins.a] = true;
                    }
                },
                .get_index => {
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        non_i64_touch[ins.b] = true;
                        non_spec_use[ins.b] = true;
                        if (pf.lhs_tags == q.m_table and pf.base_sites != 0 and @popCount(pf.base_sites) == 1) {
                            tbl_access_cnt[ins.b] += 1;
                            tbl_sites[ins.b] |= pf.base_sites;
                        }
                    }
                    if (ins.c < 256) {
                        read_cnt[ins.c] += 1;
                        if (pf.rhs_tags != q.m_i64) non_i64_touch[ins.c] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true; // get_index can return nil/f64
                        get_idx_def[ins.a] = true;
                        saw_poly_arith = true;
                    }
                },
                .get_index2 => {
                    if (ins.b < 256) {
                        non_i64_touch[ins.b] = true;
                        non_spec_use[ins.b] = true;
                    }
                    if (ins.c < 256) {
                        non_i64_touch[ins.c] = true;
                        non_spec_use[ins.c] = true;
                    }
                    if (ins.aux < 256) {
                        non_i64_touch[@intCast(ins.aux)] = true;
                        non_spec_use[@intCast(ins.aux)] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true;
                        non_i64_def[ins.a] = true;
                    }
                },
                .set_field => {
                    if (ins.a < 256) {
                        non_i64_touch[ins.a] = true;
                        non_spec_use[ins.a] = true;
                        tbl_writes_sites |= pf.base_sites;
                        tbl_write_regs[ins.a] |= pf.base_sites;
                    }
                    if (ins.c < 256) {
                        read_cnt[ins.c] += 1;
                        if (pf.val_tags != q.m_i64) non_i64_touch[ins.c] = true;
                    }
                },
                .set_index => {
                    if (pf.base_sites == 0) has_unknown_set = true;
                    if (ins.a < 256) {
                        read_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true;
                        non_spec_use[ins.a] = true;
                        tbl_writes_sites |= pf.base_sites;
                        tbl_write_regs[ins.a] |= pf.base_sites;
                        if (pf.lhs_tags == q.m_table and pf.base_sites != 0 and @popCount(pf.base_sites) == 1) {
                            tbl_access_cnt[ins.a] += 1;
                            tbl_sites[ins.a] |= pf.base_sites;
                        }
                    }
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.rhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                    }
                    if (ins.c < 256) {
                        read_cnt[ins.c] += 1;
                        if (pf.val_tags != q.m_i64) non_i64_touch[ins.c] = true;
                    }
                },
                .set_index2 => {
                    has_unknown_set = true;
                    if (ins.a < 256) {
                        non_i64_touch[ins.a] = true;
                        non_spec_use[ins.a] = true;
                    }
                    if (ins.b < 256) {
                        non_i64_touch[ins.b] = true;
                        non_spec_use[ins.b] = true;
                    }
                    if (ins.c < 256) {
                        non_i64_touch[ins.c] = true;
                        non_spec_use[ins.c] = true;
                    }
                    if (ins.aux < 256) {
                        non_i64_touch[@intCast(ins.aux)] = true;
                        non_spec_use[@intCast(ins.aux)] = true;
                    }
                },
                .set_list => {
                    has_unknown_set = true;
                    if (ins.c < 256) {
                        non_i64_touch[ins.c] = true;
                        non_spec_use[ins.c] = true;
                    }
                    var i: u16 = 0;
                    while (i < ins.b and ins.a + i < 256) : (i += 1) {
                        non_i64_touch[ins.a + i] = true;
                        non_spec_use[ins.a + i] = true;
                    }
                },
                .add, .sub, .mul, .idiv, .mod => {
                    if (((pf.lhs_tags | pf.rhs_tags) & q.m_f64) != 0) saw_poly_arith = true;
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                    }
                    if (ins.c < 256) {
                        read_cnt[ins.c] += 1;
                        if (pf.rhs_tags != q.m_i64) non_i64_touch[ins.c] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        if (((pf.lhs_tags | pf.rhs_tags) & q.m_f64) != 0) non_i64_touch[ins.a] = true;
                    }
                    if ((ins.op == .mod or ins.op == .idiv) and pf.rhs_const_i64 == null and (pf.rhs_tags & q.m_i64) != 0 and ins.c < 256) {
                        var dup = false;
                        for (div_cands[0..div_cand_cnt]) |dr| {
                            if (dr == ins.c) dup = true;
                        }
                        if (!dup and div_cand_cnt < div_cands.len) {
                            div_cands[div_cand_cnt] = ins.c;
                            div_cand_cnt += 1;
                        }
                    }
                },
                .add_rk, .sub_rk, .mul_rk, .idiv_rk, .mod_rk => {
                    if (((pf.lhs_tags | pf.rhs_tags) & q.m_f64) != 0) saw_poly_arith = true;
                    if (!p.constants[ins.c].isInt()) has_float_op = true;
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        if (((pf.lhs_tags | pf.rhs_tags) & q.m_f64) != 0) non_i64_touch[ins.a] = true;
                    }
                },
                .add_kr, .sub_kr, .mul_kr, .idiv_kr, .mod_kr => {
                    if (((pf.lhs_tags | pf.rhs_tags) & q.m_f64) != 0) saw_poly_arith = true;
                    if (!p.constants[ins.c].isInt()) has_float_op = true;
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.rhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        if (((pf.lhs_tags | pf.rhs_tags) & q.m_f64) != 0) non_i64_touch[ins.a] = true;
                    }
                },
                .div, .pow, .div_rk, .pow_rk, .div_kr, .pow_kr => {
                    has_float_op = true;
                    if (ins.b < 256) {
                        non_i64_touch[ins.b] = true;
                        non_spec_use[ins.b] = true;
                    }
                    if (ins.op == .div or ins.op == .pow) {
                        if (ins.c < 256) {
                            non_i64_touch[ins.c] = true;
                            non_spec_use[ins.c] = true;
                        }
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true;
                        non_i64_def[ins.a] = true;
                    }
                },
                .band, .bor, .bxor, .shl, .shr, .sar => {
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                    }
                    if (ins.c < 256) {
                        read_cnt[ins.c] += 1;
                        if (pf.rhs_tags != q.m_i64) non_i64_touch[ins.c] = true;
                    }
                    if (ins.a < 256) write_cnt[ins.a] += 1;
                },
                .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .bnot => {
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                    }
                    if (ins.a < 256) write_cnt[ins.a] += 1;
                },
                .neg => {
                    if ((pf.lhs_tags & q.m_f64) != 0) saw_poly_arith = true;
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        if ((pf.lhs_tags & q.m_f64) != 0) non_i64_touch[ins.a] = true;
                    }
                },
                .len => {
                    if (ins.b < 256) {
                        non_i64_touch[ins.b] = true;
                        non_spec_use[ins.b] = true;
                    }
                    if (ins.a < 256) write_cnt[ins.a] += 1;
                },
                .not, .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                    const is_eq = (ins.op != .lt and ins.op != .le and ins.op != .gt and ins.op != .ge);
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                        if (is_eq) non_spec_use[ins.b] = true;
                    }
                    if ((ins.op == .eq or ins.op == .ne or ins.op == .lt or ins.op == .le or ins.op == .gt or ins.op == .ge) and ins.c < 256) {
                        read_cnt[ins.c] += 1;
                        if (pf.rhs_tags != q.m_i64) non_i64_touch[ins.c] = true;
                        if (is_eq) non_spec_use[ins.c] = true;
                    }
                    if (ins.a < 256) {
                        write_cnt[ins.a] += 1;
                        non_i64_touch[ins.a] = true;
                        non_i64_def[ins.a] = true;
                    }
                },
                .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
                    if (ins.a < 256) {
                        non_i64_touch[ins.a] = true;
                        non_spec_use[ins.a] = true;
                    }
                },
                .jlt, .jle, .jgt, .jge, .jeq => {
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                        if (ins.op == .jeq) non_spec_use[ins.b] = true;
                    }
                    if (ins.c < 256) {
                        read_cnt[ins.c] += 1;
                        if (pf.rhs_tags != q.m_i64) non_i64_touch[ins.c] = true;
                        if (ins.op == .jeq) non_spec_use[ins.c] = true;
                    }
                },
                .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                    if (ins.b < 256) {
                        read_cnt[ins.b] += 1;
                        if (pf.lhs_tags != q.m_i64) non_i64_touch[ins.b] = true;
                        if (ins.op == .jeq_p or ins.op == .jeq_s or ins.op == .jeq_n) non_spec_use[ins.b] = true;
                    }
                },
                else => {},
            }
        }

        // Check if loop induction var for_base+3 is never written in body
        const share_for_var = (write_cnt[fb + 3] == 0 and write_cnt[fb] == 0);

        const want_spec = !has_float_op and saw_poly_arith and (end_pc - body_start <= 64);

        var lc = LoopCache{
            .loop_id = lp_idx,
            .header_pc = lp.header_pc,
            .body_start = body_start,
            .end_pc = end_pc,
            .exit_pc = exit_pc,
            .exit_lbl = try e.a.label(),
            .for_base = fb,
            .share_for_var = share_for_var,
            .int_spec = want_spec,
        };

        // Pick hottest alias-safe loop-invariant dense-array table to hoist (arr_buf=r14, arr_cap=r15).
        var best_tbl: ?u16 = null;
        var best_tbl_cnt: u16 = 0;
        var best_tbl_sid: u16 = 0;
        if (!has_unknown_set) {
            for (0..nregs) |r| {
                if (tbl_access_cnt[r] == 0 or write_cnt[r] > 0 or pi.is_captured[r]) continue;
                if (in_facts[r].tags != q.m_table) continue;
                if (@popCount(tbl_sites[r]) != 1) continue;
                const sid: usize = @ctz(tbl_sites[r]);
                const site = e.prog.sites[sid];
                if (site.owns_children or site.val_sites != 0) continue;
                // Ensure no OTHER register writes to the same site inside this loop (alias safety!)
                var aliased_write = false;
                if ((tbl_writes_sites & tbl_sites[r]) != 0) {
                    for (0..nregs) |r2| {
                        if (r2 != r and (tbl_write_regs[r2] & tbl_sites[r]) != 0) {
                            aliased_write = true;
                            break;
                        }
                    }
                }
                if (aliased_write) continue;
                if (tbl_access_cnt[r] > best_tbl_cnt) {
                    best_tbl_cnt = tbl_access_cnt[r];
                    best_tbl = @intCast(r);
                    best_tbl_sid = @intCast(sid);
                }
            }
        }
        if (best_tbl) |tr| {
            lc.dense_tbl_reg = tr;
            lc.dense_site_id = best_tbl_sid;
        }

        // Assign hoisted runtime divisor magic slots for loop-invariant non-captured divisors
        for (div_cands[0..div_cand_cnt]) |dr| {
            if (lc.div_count >= div_cache_slots) break;
            if (write_cnt[dr] == 0 and !pi.is_captured[dr]) {
                lc.divs[lc.div_count] = .{
                    .vm_reg = dr,
                    .slot_off = div_cache_off + @as(i32, @intCast(lc.div_count)) * 32,
                };
                lc.div_count += 1;
            }
        }

        // Assign GP cache slots: rbx = for_base (loop counter); remaining GP regs = r13 (and r14, r15 if no hoisted dense table)
        const gp_pool: []const x.Reg = if (lc.dense_tbl_reg != null)
            &.{.r13}
        else
            &.{ .r13, .r14, .r15 };

        // In int_spec mode, guard any hoisted divisor whose entry tag might be f64.
        if (lc.int_spec) {
            for (lc.divs[0..lc.div_count]) |d| {
                const itags = in_facts[d.vm_reg].tags;
                if (itags != q.m_i64) _ = lc.addGuard(d.vm_reg);
            }
        }

        // Slot 0: rbx = for_base (and for_base+3 if shared)
        lc.slots[lc.slot_count] = .{
            .vm_reg = fb,
            .loc = .{ .gp = .rbx },
            .dirty = true,
            .load_on_enter = true,
            .flush_on_exit = true,
        };
        lc.slot_count += 1;

        // Collect candidate i64 VM registers sorted by (read_cnt + write_cnt) descending
        const Cand = struct { reg: u16, score: u16, dirty: bool, load_on_enter: bool, flush_on_exit: bool, needs_guard: bool };
        var cands: [64]Cand = undefined;
        var cand_n: usize = 0;

        // Add for_base+1 (limit) as high priority read-only candidate
        if (write_cnt[fb + 1] == 0) {
            cands[cand_n] = .{ .reg = fb + 1, .score = 500, .dirty = false, .load_on_enter = true, .flush_on_exit = false, .needs_guard = false };
            cand_n += 1;
        }
        if (write_cnt[fb + 2] == 0 and !pi.pc_facts[lp.header_pc].for_step_one) {
            cands[cand_n] = .{ .reg = fb + 2, .score = 400, .dirty = false, .load_on_enter = true, .flush_on_exit = false, .needs_guard = false };
            cand_n += 1;
        }
        for (0..nregs) |r| {
            const r16: u16 = @intCast(r);
            if (r16 == fb or r16 == fb + 1 or r16 == fb + 2) continue;
            if (share_for_var and r16 == fb + 3) continue;
            if (pi.is_captured[r] or non_i64_def[r]) continue;
            const total = read_cnt[r] + write_cnt[r];
            if (total == 0) continue;

            const is_li = q.liveHas(live_in, r16);
            const is_lo = q.liveHas(live_out, r16);
            if (!is_li and is_lo) continue; // conditionally written & live-out: skip

            var needs_guard = false;
            if (lc.int_spec) {
                if (non_spec_use[r]) continue;
                if (is_li) {
                    const itags = in_facts[r].tags;
                    if (itags == q.m_i64) {
                        needs_guard = false;
                    } else if ((itags & q.m_i64) != 0 and (itags & ~(q.m_i64 | q.m_f64)) == 0) {
                        needs_guard = true;
                    } else {
                        continue;
                    }
                }
            } else {
                if (non_i64_touch[r] or get_idx_def[r]) continue;
                if (is_li and in_facts[r].tags != q.m_i64) continue;
            }

            if (cand_n < cands.len) {
                // Prioritize loop-carried accumulators (read + written every iter) over read-only limit
                const bonus: u16 = if (is_li and write_cnt[r] > 0) 600 else if (is_li) 50 else 0;
                cands[cand_n] = .{
                    .reg = r16,
                    .score = total + bonus,
                    .dirty = write_cnt[r] > 0,
                    .load_on_enter = is_li,
                    .flush_on_exit = is_lo and write_cnt[r] > 0,
                    .needs_guard = needs_guard,
                };
                cand_n += 1;
            }
        }
        // Simple insertion sort descending by score
        var i: usize = 1;
        while (i < cand_n) : (i += 1) {
            const key = cands[i];
            var j: usize = i;
            while (j > 0 and cands[j - 1].score < key.score) : (j -= 1) {
                cands[j] = cands[j - 1];
            }
            cands[j] = key;
        }

        var gp_i: usize = 0;
        for (cands[0..cand_n]) |c| {
            if (c.needs_guard and !lc.addGuard(c.reg)) continue;
            if (gp_i < gp_pool.len and lc.slot_count < lc.slots.len) {
                lc.slots[lc.slot_count] = .{
                    .vm_reg = c.reg,
                    .loc = .{ .gp = gp_pool[gp_i] },
                    .dirty = c.dirty,
                    .load_on_enter = c.load_on_enter,
                    .flush_on_exit = c.flush_on_exit,
                };
                lc.slot_count += 1;
                gp_i += 1;
            } else {
                // Stack-backed specialized i64 register: zero XMM cross-domain stalls, zero tag stores/checks in loop!
                LoopCache.setBit(&lc.spec_i64, c.reg);
                if (c.dirty) LoopCache.setBit(&lc.spec_written, c.reg);
                if (c.flush_on_exit) LoopCache.setBit(&lc.spec_live_out, c.reg);
            }
        }

        return lc;
    }

    fn emitLoopCacheEnter(e: *Emitter, lc: LoopCache) !void {
        // Save stdout stream regs r13, r14, r15 into fixed main-frame spill slot for fault safety
        try e.a.movMemReg(.r12, print_save_off + 8, .r13);
        try e.a.movMemReg(.r12, print_save_off + 16, .r14);
        try e.a.movMemReg(.r12, print_save_off + 24, .r15);
        try e.a.movMemImm32(.r12, print_save_off, 1);

        // Precompute hoisted runtime divisor magic (divisor, magic, shift) in preheader
        for (lc.divs[0..lc.div_count]) |d| {
            const d_bad = try e.a.label();
            const d_pow2 = try e.a.label();
            const d_done = try e.a.label();
            const off = e.regOff(d.vm_reg);
            try e.a.movRegMem(.rcx, .rbp, off); // divisor
            try e.a.movRegMem(.rdx, .rbp, off + 8); // tag
            try e.a.movMemReg(.r12, d.slot_off, .rcx);
            try e.a.cmpRegImm32(.rdx, q.tag_i64);
            try e.a.jcc(.ne, d_bad);
            try alloc.testRegReg(e.a, .rcx, .rcx);
            try e.a.jcc(.le, d_bad);
            // Check power of 2: (d & (d - 1)) == 0
            try alloc.leaRegMem(e.a, .rax, .rcx, -1);
            try alloc.testRegReg(e.a, .rax, .rcx);
            try e.a.jcc(.e, d_pow2);
            // General d >= 3 not power-of-2: s = bsr(d), magic = ((1 << (64 + s)) + d - 1) / d
            // Note (1 << s) < d strictly, so single `div rcx` with rdx=(1<<s), rax=(d-1) never overflows!
            try alloc.bsr64(e.a, .r8, .rcx); // r8 = s
            try e.a.movRegImm32(.rdx, 1);
            try e.a.movRegReg(.r9, .rcx); // save d in r9
            try e.a.movRegReg(.rcx, .r8); // cl = s
            try e.a.shlRegCl(.rdx); // rdx = 1 << s
            try e.a.movRegReg(.rcx, .r9); // rcx = d
            try alloc.leaRegMem(e.a, .rax, .rcx, -1); // rax = d - 1
            try divRcx(e.a); // rax = magic
            try e.a.movMemReg(.r12, d.slot_off + 8, .rax);
            try e.a.movMemReg(.r12, d.slot_off + 16, .r8);
            try e.a.jmp(d_done);

            e.a.bind(d_pow2);
            try alloc.bsr64(e.a, .r8, .rcx); // shift = log2(d)
            try e.a.movMemImm32(.r12, d.slot_off + 8, 0); // magic = 0 sentinel for pow2
            try e.a.movMemReg(.r12, d.slot_off + 16, .r8);
            try e.a.movMemReg(.r12, d.slot_off + 24, .rax); // precomputed d - 1 mask
            try e.a.jmp(d_done);

            e.a.bind(d_bad);
            try e.a.movMemImm32(.r12, d.slot_off + 8, -1); // magic = -1 fallback sentinel
            e.a.bind(d_done);
        }

        // Load hoisted dense array (arr_buf -> r14, arr_cap -> r15)
        if (lc.dense_tbl_reg) |tr| {
            try e.a.movRegMem(.rax, .rbp, e.regOff(tr));
            try e.a.movRegMem(lc.dense_buf_reg, .rax, trt.hdr_arr_buf);
            try e.a.movRegMem32(lc.dense_cap_reg, .rax, trt.hdr_arr_cap);
        }

        // Load cached VM registers into their GP homes
        for (lc.slots[0..lc.slot_count]) |s| {
            if (!s.load_on_enter) continue;
            const off = e.regOff(s.vm_reg);
            switch (s.loc) {
                .gp => |g| try e.a.movRegMem(g, .rbp, off),
                .none => {},
            }
        }
    }

    fn emitLoopCacheFlush(e: *Emitter, lc: LoopCache, for_deopt: bool) !void {
        for (lc.slots[0..lc.slot_count]) |s| {
            if (!s.dirty) continue;
            if (!for_deopt and !s.flush_on_exit) continue;
            const off = e.regOff(s.vm_reg);
            switch (s.loc) {
                .gp => |g| {
                    try e.a.movMemReg(.rbp, off, g);
                    try e.a.movMemImm32(.rbp, off + 8, q.tag_i64);
                },
                .none => {},
            }
        }
        const tag_set = if (for_deopt) lc.spec_written else lc.spec_live_out;
        var wi: usize = 0;
        while (wi < 4) : (wi += 1) {
            var bits = tag_set[wi];
            while (bits != 0) {
                const bit: usize = @ctz(bits);
                bits &= bits - 1;
                const r: u16 = @intCast((wi << 6) | bit);
                if (lc.find(r) == .none) {
                    try e.a.movMemImm32(.rbp, e.regOff(r) + 8, q.tag_i64);
                }
            }
        }
        if (lc.share_for_var) {
            const off3 = e.regOff(lc.for_base + 3);
            try e.a.movMemReg(.rbp, off3, .rbx);
            try e.a.movMemImm32(.rbp, off3 + 8, q.tag_i64);
        }
        try e.a.movRegMem(.r13, .r12, print_save_off + 8);
        try e.a.movRegMem(.r14, .r12, print_save_off + 16);
        try e.a.movRegMem(.r15, .r12, print_save_off + 24);
        try e.a.movMemImm32(.r12, print_save_off, 0);
    }

    fn emitLoopCacheExit(e: *Emitter, lc: LoopCache) !void {
        e.a.bind(lc.exit_lbl);
        try e.emitLoopCacheFlush(lc, false);
    }

    fn emitSpecLoop(e: *Emitter, lc: LoopCache) error{ OutOfMemory, Unsupported }!void {
        const p = e.cur_pi.proto;
        const orig_labels = e.cur_pc_labels;
        const poly_entry = try e.a.label();

        // Preheader integer-type guards: if any live-in numeric var is f64, fall back cleanly to general loop.
        for (lc.entry_guards[0..lc.guard_count]) |gr| {
            const off = e.regOff(gr);
            try e.a.cmpQwordMemImm8(.rbp, off + 8, q.tag_i64);
            try e.a.jcc(.ne, poly_entry);
        }

        try e.emitLoopCacheEnter(lc);

        // Allocate local pc labels & jump-target bitmap for straight-line rax value forwarding.
        const spec_labels = try e.mem.dupe(L, orig_labels);
        defer e.mem.free(spec_labels);
        const body_len = lc.end_pc - lc.body_start + 1;
        const is_target = try e.mem.alloc(bool, body_len);
        defer e.mem.free(is_target);
        @memset(is_target, false);
        is_target[0] = true;
        var spc: usize = lc.body_start;
        while (spc <= lc.end_pc) : (spc += 1) {
            spec_labels[spc] = try e.a.label();
            const ins = p.code[spc];
            switch (ins.op) {
                .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .for_prep, .for_loop, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                    const t_isize = @as(isize, @intCast(spc + 1)) + ins.aux;
                    if (t_isize >= @as(isize, @intCast(lc.body_start)) and t_isize <= @as(isize, @intCast(lc.end_pc))) {
                        is_target[@intCast(t_isize - @as(isize, @intCast(lc.body_start)))] = true;
                    }
                },
                else => {},
            }
        }
        e.cur_pc_labels = spec_labels;
        e.active_cache = lc;
        e.in_rax_reg = null;
        e.next_rax_reg = null;
        e.cur_deopts.clearRetainingCapacity();

        spc = lc.body_start;
        while (spc <= lc.end_pc) : (spc += 1) {
            e.a.bind(spec_labels[spc]);
            if (is_target[spc - lc.body_start]) e.in_rax_reg = null;
            e.next_rax_reg = null;
            try e.emitInstr(p.code[spc], spc);
            e.in_rax_reg = e.next_rax_reg;
            e.next_rax_reg = null;
        }
        // emitForLoop at lc.end_pc already emitted emitLoopCacheExit(lc) and cleared active_cache.
        e.in_rax_reg = null;
        try e.a.jmp(orig_labels[lc.exit_pc]);

        // Mid-loop deopt stubs: flush full architectural state and resume at exact PC in general loop.
        for (e.cur_deopts.items) |d| {
            e.a.bind(d.lbl);
            try e.emitLoopCacheFlush(lc, true);
            try e.a.jmp(orig_labels[d.pc]);
        }

        e.cur_pc_labels = orig_labels;
        e.active_cache = null;
        e.in_rax_reg = null;
        e.a.bind(poly_entry);
    }

    fn lineAt(e: *const Emitter, pc: usize) u32 {
        return if (pc < e.cur_pi.proto.spans.len) e.cur_pi.proto.spans[pc].line else 1;
    }

    fn fnName(e: *const Emitter) ?[]const u8 {
        if (e.cur_pi.id == 0) return null;
        return e.cur_pi.proto.name;
    }

    fn emitTypeFault(e: *Emitter, pc: usize, reg: ?u16, tag_reg: x.Reg, prefix: []const u8) !void {
        const line = e.lineAt(pc);
        const type_names = [_][]const u8{ "nil", "number", "number", "boolean", "string", "table", "function" };
        var lbls: [7]L = undefined;
        for (0..7) |ti| {
            const base = try std.fmt.allocPrint(e.mem, "{s} a {s} value", .{ prefix, type_names[ti] });
            const full = try fault.FaultTable.formatOriginMsg(e.mem, e.cur_pi.proto, @intCast(pc), reg, base);
            lbls[ti] = try e.faults.add(e.a, full, line, e.fnName());
        }
        try e.a.cmpRegImm32(tag_reg, q.tag_nil);
        try e.a.jcc(.e, lbls[0]);
        try e.a.cmpRegImm32(tag_reg, q.tag_i64);
        try e.a.jcc(.e, lbls[1]);
        try e.a.cmpRegImm32(tag_reg, q.tag_f64);
        try e.a.jcc(.e, lbls[2]);
        try e.a.cmpRegImm32(tag_reg, q.tag_bool);
        try e.a.jcc(.e, lbls[3]);
        try e.a.cmpRegImm32(tag_reg, q.tag_str);
        try e.a.jcc(.e, lbls[4]);
        try e.a.cmpRegImm32(tag_reg, q.tag_table);
        try e.a.jcc(.e, lbls[5]);
        try e.a.jmp(lbls[6]);
    }

    fn emitCmpFault(e: *Emitter, pc: usize, t1_reg: x.Reg, t2_reg: x.Reg) !void {
        const line = e.lineAt(pc);
        const type_names = [_][]const u8{ "nil", "number", "number", "boolean", "string", "table", "function" };
        try e.a.cmpRegImm32(t1_reg, q.tag_f64);
        const n1 = try e.a.label();
        try e.a.jcc(.ne, n1);
        try e.a.movRegImm32(t1_reg, q.tag_i64);
        e.a.bind(n1);
        try e.a.cmpRegImm32(t2_reg, q.tag_f64);
        const n2 = try e.a.label();
        try e.a.jcc(.ne, n2);
        try e.a.movRegImm32(t2_reg, q.tag_i64);
        e.a.bind(n2);

        const kinds = [_]u8{ 0, 1, 3, 4, 5, 6 };
        try e.a.shlRegImm8(t1_reg, 3);
        try e.a.orRegReg(t1_reg, t2_reg);
        for (kinds) |k1| {
            for (kinds) |k2| {
                const msg = if (k1 == k2)
                    try std.fmt.allocPrint(e.mem, "attempt to compare two {s} values at ", .{type_names[k1]})
                else
                    try std.fmt.allocPrint(e.mem, "attempt to compare {s} with {s} at ", .{ type_names[k1], type_names[k2] });
                const lbl = try e.faults.add(e.a, msg, line, e.fnName());
                try e.a.cmpRegImm32(t1_reg, @as(i32, k1) * 8 + @as(i32, k2));
                try e.a.jcc(.e, lbl);
            }
        }
        const fallback = try e.faults.add(e.a, "attempt to compare two nil values at ", line, e.fnName());
        try e.a.jmp(fallback);
    }

    fn emitSimpleFault(e: *Emitter, pc: usize, msg: []const u8) !L {
        const full = try std.fmt.allocPrint(e.mem, "{s} at ", .{msg});
        return try e.faults.add(e.a, full, e.lineAt(pc), e.fnName());
    }

    fn emitTableSetStatusCheck(e: *Emitter, pc: usize) !void {
        const ok = try e.a.label();
        try alloc.testRegReg(e.a, .rax, .rax);
        try e.a.jcc(.e, ok);
        const f_nil = try e.emitSimpleFault(pc, "table index is nil");
        const f_nan = try e.emitSimpleFault(pc, "table index is NaN");
        try e.a.cmpRegImm32(.rax, trt.key_nil);
        try e.a.jcc(.e, f_nil);
        try e.a.cmpRegImm32(.rax, trt.key_nan);
        try e.a.jcc(.e, f_nan);
        try e.a.jmp(e.oom_lbl);
        e.a.bind(ok);
    }

    fn emitGetTableOp(e: *Emitter, pc: usize, tbl_r: u16, key_is_int: bool, key_is_str_const: ?u32, key_r: u16, dst_r: u16) !void {
        const pf = e.cur_pi.pc_facts[pc];
        const base_f = e.cur_pi.reg_facts[tbl_r];
        const base_tags: u8 = if (pf.lhs_tags != 0) pf.lhs_tags else base_f.tags;
        const key_cached = if (e.active_cache) |lc| (key_is_str_const == null and lc.isCached(key_r)) else false;
        const dst_cached = if (e.active_cache) |lc| (lc.int_spec and lc.isCached(dst_r)) else false;
        const key_int = key_is_int or (pf.rhs_tags == q.m_i64) or key_cached;

        if (e.cur_pi.pc_base_builtin[pc] == .arg_tbl) {
            if (key_is_str_const) |sid| {
                try e.a.movRegImm32(.rdi, sid);
                try e.a.movRegImm32(.rsi, q.tag_str);
            } else {
                try e.loadReg(key_r, .rdi, .rsi);
            }
            try rt.call(e.a, e.rt_arg_get);
            try e.storeReg(dst_r, .rax, .rdx);
            return;
        }

        // Hoisted dense-array fast path inside LoopCache: ZERO header loads on hit!
        if (key_is_str_const == null) {
            if (e.active_cache) |lc| {
                if (lc.dense_tbl_reg != null and lc.dense_tbl_reg.? == tbl_r) {
                    if (key_int) {
                        try e.loadRegBits(key_r, .rsi);
                    } else {
                        try e.loadReg(key_r, .rsi, .rdx);
                    }
                    const slow_get = try e.a.label();
                    const store_res = try e.a.label();
                    const deopt_lbl: ?L = if (dst_cached) try e.addDeopt(pc) else null;
                    if (!key_int) {
                        try e.a.cmpRegImm32(.rdx, q.tag_i64);
                        try e.a.jcc(.ne, slow_get);
                    }
                    try e.a.cmpRegReg(.rsi, lc.dense_cap_reg);
                    try e.a.jcc(.ae, slow_get);
                    try e.a.leaRegMemSib(.r8, lc.dense_buf_reg, lc.dense_cap_reg, 8, 0);
                    try e.a.loadRegMemSib(.rdx, .r8, .rsi, 1, false, 0);
                    if (deopt_lbl) |dl| {
                        try e.a.cmpRegImm32(.rdx, q.tag_i64);
                        try e.a.jcc(.ne, dl);
                        try e.a.loadRegMemSib(.rax, lc.dense_buf_reg, .rsi, 8, false, 0);
                        try e.a.jmp(store_res);
                    } else {
                        const store_nil = try e.a.label();
                        try alloc.testRegReg(e.a, .rdx, .rdx);
                        try e.a.jcc(.e, store_nil);
                        try e.a.loadRegMemSib(.rax, lc.dense_buf_reg, .rsi, 8, false, 0);
                        try e.a.jmp(store_res);
                        e.a.bind(store_nil);
                        try e.a.xorRegReg(.rax, .rax);
                        try e.a.jmp(store_res);
                    }

                    e.a.bind(slow_get);
                    try e.loadRegBits(tbl_r, .rdi);
                    if (key_int) try e.a.movRegImm32(.rdx, q.tag_i64);
                    try rt.call(e.a, e.t.table_get);
                    if (deopt_lbl) |dl| {
                        try e.a.cmpRegImm32(.rdx, q.tag_i64);
                        try e.a.jcc(.ne, dl);
                    }

                    e.a.bind(store_res);
                    try e.storeReg(dst_r, .rax, .rdx);
                    if (dst_cached and !e.cur_pi.is_captured[dst_r] and lc.find(dst_r) == .none) {
                        e.next_rax_reg = dst_r;
                    }
                    return;
                }
            }
        }

        if (base_tags == q.m_table) {
            try e.loadRegBits(tbl_r, .rdi);
        } else {
            try e.loadReg(tbl_r, .rdi, .rsi);
            const is_tbl = try e.a.label();
            try e.a.cmpRegImm32(.rsi, q.tag_table);
            try e.a.jcc(.e, is_tbl);
            try e.emitTypeFault(pc, tbl_r, .rsi, "attempt to index");
            e.a.bind(is_tbl);
        }

        if (key_is_str_const) |sid| {
            try e.a.movRegImm32(.rsi, sid);
            try e.a.movRegImm32(.rdx, q.tag_str);
            try rt.call(e.a, e.t.table_get);
            try e.storeReg(dst_r, .rax, .rdx);
            return;
        }

        if (key_int) {
            try e.loadRegBits(key_r, .rsi);
        } else {
            try e.loadReg(key_r, .rsi, .rdx);
        }
        const slow_get = try e.a.label();
        const store_res = try e.a.label();
        const store_nil = try e.a.label();

        if (!key_int) {
            try e.a.cmpRegImm32(.rdx, q.tag_i64);
            try e.a.jcc(.ne, slow_get);
        }
        try e.a.movRegMem32(.rax, .rdi, trt.hdr_arr_cap);
        try e.a.cmpRegReg(.rsi, .rax);
        try e.a.jcc(.ae, slow_get);
        try e.a.movRegMem(.rcx, .rdi, trt.hdr_arr_buf);
        try e.a.leaRegMemSib(.r8, .rcx, .rax, 8, 0);
        try e.a.loadRegMemSib(.rdx, .r8, .rsi, 1, false, 0);
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.e, store_nil);
        try e.a.loadRegMemSib(.rax, .rcx, .rsi, 8, false, 0);
        try e.a.jmp(store_res);

        e.a.bind(store_nil);
        try e.a.xorRegReg(.rax, .rax);
        try e.a.jmp(store_res);

        e.a.bind(slow_get);
        if (key_int) try e.a.movRegImm32(.rdx, q.tag_i64);
        try rt.call(e.a, e.t.table_get);

        e.a.bind(store_res);
        if (dst_cached) {
            const dl = try e.addDeopt(pc);
            try e.a.cmpRegImm32(.rdx, q.tag_i64);
            try e.a.jcc(.ne, dl);
        }
        try e.storeReg(dst_r, .rax, .rdx);
    }

    fn emitSetTableOp(e: *Emitter, pc: usize, tbl_r: u16, key_is_str_const: ?u32, key_r: u16, val_r: u16) !void {
        const pf = e.cur_pi.pc_facts[pc];
        const base_f = e.cur_pi.reg_facts[tbl_r];
        const base_tags: u8 = if (pf.lhs_tags != 0) pf.lhs_tags else base_f.tags;
        const base_sites: u128 = if (pf.base_sites != 0) pf.base_sites else base_f.sites;

        var any_owns = false;
        var any_uses_len = false;
        var sm = base_sites;
        while (sm != 0) {
            const sid: usize = @ctz(sm);
            if (e.prog.sites[sid].owns_children) any_owns = true;
            if (e.prog.sites[sid].uses_len) any_uses_len = true;
            sm &= sm - 1;
        }
        if (base_sites == 0) {
            any_owns = true;
            any_uses_len = true;
        }

        // Hoisted dense-array fast path inside LoopCache: ZERO header loads on overwrite!
        if (!any_owns and key_is_str_const == null) {
            if (e.active_cache) |lc| {
                if (lc.dense_tbl_reg != null and lc.dense_tbl_reg.? == tbl_r) {
                    const key_tags: u8 = if (lc.isCached(key_r)) q.m_i64 else if (pf.rhs_tags != 0) pf.rhs_tags else e.cur_pi.reg_facts[key_r].tags;
                    const val_tags: u8 = if (lc.isCached(val_r)) q.m_i64 else if (pf.val_tags != 0) pf.val_tags else e.cur_pi.reg_facts[val_r].tags;
                    if (val_tags == q.m_i64) {
                        try e.loadRegBits(val_r, .r8);
                        try e.a.movRegImm32(.r9, q.tag_i64);
                    } else {
                        try e.loadReg(val_r, .r8, .r9);
                    }
                    if (key_tags == q.m_i64) {
                        try e.loadRegBits(key_r, .rdx);
                    } else {
                        try e.loadReg(key_r, .rdx, .rcx);
                    }
                    const slow_set = try e.a.label();
                    const done_set = try e.a.label();
                    const insert_live = try e.a.label();
                    if (key_tags != q.m_i64) {
                        try e.a.cmpRegImm32(.rcx, q.tag_i64);
                        try e.a.jcc(.ne, slow_set);
                    }
                    if ((val_tags & q.m_nil) != 0 or val_tags == 0) {
                        try e.a.cmpRegImm32(.r9, q.tag_nil);
                        try e.a.jcc(.e, slow_set);
                    }
                    try e.a.cmpRegReg(.rdx, lc.dense_cap_reg);
                    try e.a.jcc(.ae, slow_set);
                    try e.a.leaRegMemSib(.r11, lc.dense_buf_reg, lc.dense_cap_reg, 8, 0);
                    if (val_tags == q.m_i64 and !any_uses_len) {
                        try e.a.storeMemSibReg(lc.dense_buf_reg, .rdx, 8, 0, .r8);
                        try e.a.loadRegMemSib(.rax, .r11, .rdx, 1, false, 0);
                        try e.a.cmpRegImm32(.rax, q.tag_i64);
                        try e.a.jcc(.e, done_set);
                        try e.a.storeMemSibReg(.r11, .rdx, 1, 0, .r9);
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, insert_live);
                        try e.a.jmp(done_set);
                    } else {
                        try e.a.loadRegMemSib(.rax, .r11, .rdx, 1, false, 0);
                        try e.a.storeMemSibReg(lc.dense_buf_reg, .rdx, 8, 0, .r8);
                        try e.a.storeMemSibReg(.r11, .rdx, 1, 0, .r9);
                        try alloc.testRegReg(e.a, .rax, .rax);
                        try e.a.jcc(.e, insert_live);
                        if (any_uses_len) {
                            try e.loadRegBits(tbl_r, .rsi);
                            try e.a.movRegMem32(.rax, .rsi, trt.hdr_ext_size);
                            try e.a.cmpRegReg(.rdx, .rax);
                            try e.a.jcc(.b, done_set);
                            try e.a.movRegReg(.rdi, .rsi);
                            try e.a.movRegReg(.rsi, .rdx);
                            try e.a.movRegImm32(.rdx, q.tag_i64);
                            try rt.call(e.a, e.t.ext_on_overwrite);
                        }
                        try e.a.jmp(done_set);
                    }

                    e.a.bind(insert_live);
                    try e.loadRegBits(tbl_r, .rsi);
                    try e.a.movRegMem32(.rax, .rsi, trt.hdr_arr_live);
                    try e.a.incReg(.rax);
                    try e.a.movMemReg32(.rsi, trt.hdr_arr_live, .rax);
                    if (any_uses_len) {
                        try e.a.movRegMem32(.rax, .rsi, trt.hdr_ext_size);
                        try e.a.cmpRegReg(.rdx, .rax);
                        try e.a.jcc(.b, done_set);
                        const ext_slow = try e.a.label();
                        try e.a.jcc(.ne, ext_slow);
                        try e.a.cmpDwordMemImm(.rsi, trt.hdr_ext_hashed, 0);
                        try e.a.jcc(.ne, ext_slow);
                        try e.a.incReg(.rax);
                        try e.a.movMemReg32(.rsi, trt.hdr_ext_size, .rax);
                        try e.a.jmp(done_set);
                        e.a.bind(ext_slow);
                        try e.a.movRegReg(.rdi, .rsi);
                        try e.a.movRegReg(.rsi, .rdx);
                        try e.a.movRegImm32(.rdx, q.tag_i64);
                        try rt.call(e.a, e.t.ext_on_insert);
                    }
                    try e.a.jmp(done_set);

                    e.a.bind(slow_set);
                    try e.loadRegBits(tbl_r, .rsi);
                    if (key_tags == q.m_i64) try e.a.movRegImm32(.rcx, q.tag_i64);
                    try e.emitArenaPtr(.rdi);
                    try rt.call(e.a, e.t.table_set);
                    try e.emitTableSetStatusCheck(pc);
                    // Refresh hoisted (arr_buf, arr_cap) in case table_set grew array backing.
                    try e.loadRegBits(tbl_r, .rsi);
                    try e.a.movRegMem(lc.dense_buf_reg, .rsi, trt.hdr_arr_buf);
                    try e.a.movRegMem32(lc.dense_cap_reg, .rsi, trt.hdr_arr_cap);
                    e.a.bind(done_set);
                    return;
                }
            }
        }

        if (base_tags == q.m_table) {
            try e.loadRegBits(tbl_r, .rsi);
        } else {
            try e.loadReg(tbl_r, .rsi, .rax);
            const is_tbl = try e.a.label();
            try e.a.cmpRegImm32(.rax, q.tag_table);
            try e.a.jcc(.e, is_tbl);
            try e.emitTypeFault(pc, tbl_r, .rax, "attempt to index");
            e.a.bind(is_tbl);
        }

        try e.loadReg(val_r, .r8, .r9);
        if (key_is_str_const) |sid| {
            try e.emitArenaPtr(.rdi);
            try e.a.movRegImm32(.rdx, sid);
            try e.a.movRegImm32(.rcx, q.tag_str);
            try rt.call(e.a, e.t.table_set);
            try e.emitTableSetStatusCheck(pc);
            return;
        }

        const key_tags: u8 = if (e.active_cache != null and e.active_cache.?.isCached(key_r)) q.m_i64 else if (pf.rhs_tags != 0) pf.rhs_tags else e.cur_pi.reg_facts[key_r].tags;
        const val_tags: u8 = if (e.active_cache != null and e.active_cache.?.isCached(val_r)) q.m_i64 else if (pf.val_tags != 0) pf.val_tags else e.cur_pi.reg_facts[val_r].tags;
        if (key_tags == q.m_i64 and !any_owns) {
            try e.loadRegBits(key_r, .rdx);
        } else {
            try e.loadReg(key_r, .rdx, .rcx);
        }

        if (!any_owns) {
            const slow_set = try e.a.label();
            const done_set = try e.a.label();
            if (key_tags != q.m_i64) {
                try e.a.cmpRegImm32(.rcx, q.tag_i64);
                try e.a.jcc(.ne, slow_set);
            }
            if ((val_tags & q.m_nil) != 0 or val_tags == 0) {
                try e.a.cmpRegImm32(.r9, q.tag_nil);
                try e.a.jcc(.e, slow_set);
            }
            try e.a.movRegMem32(.rax, .rsi, trt.hdr_arr_cap);
            try e.a.cmpRegReg(.rdx, .rax);
            try e.a.jcc(.ae, slow_set);
            try e.a.movRegMem(.r10, .rsi, trt.hdr_arr_buf);
            try e.a.leaRegMemSib(.r11, .r10, .rax, 8, 0);
            try e.a.loadRegMemSib(.rax, .r11, .rdx, 1, false, 0);
            try e.a.storeMemSibReg(.r10, .rdx, 8, 0, .r8);
            try e.a.storeMemSibReg(.r11, .rdx, 1, 0, .r9);
            if (!any_uses_len) {
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(.ne, done_set);
                try e.a.movRegMem32(.rax, .rsi, trt.hdr_arr_live);
                try e.a.incReg(.rax);
                try e.a.movMemReg32(.rsi, trt.hdr_arr_live, .rax);
                try e.a.jmp(done_set);
            } else {
                const ov_ext_check = try e.a.label();
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(.ne, ov_ext_check);
                try e.a.movRegMem32(.rax, .rsi, trt.hdr_arr_live);
                try e.a.incReg(.rax);
                try e.a.movMemReg32(.rsi, trt.hdr_arr_live, .rax);
                // Update logical extent inline for in-extent or sequential append; else call ext_on_insert.
                try e.a.movRegMem32(.rax, .rsi, trt.hdr_ext_size);
                try e.a.cmpRegReg(.rdx, .rax);
                try e.a.jcc(.b, done_set);
                const ext_slow = try e.a.label();
                try e.a.jcc(.ne, ext_slow);
                try e.a.cmpDwordMemImm(.rsi, trt.hdr_ext_hashed, 0);
                try e.a.jcc(.ne, ext_slow);
                try e.a.incReg(.rax);
                try e.a.movMemReg32(.rsi, trt.hdr_ext_size, .rax);
                try e.a.jmp(done_set);
                e.a.bind(ext_slow);
                try e.a.movRegReg(.rdi, .rsi);
                try e.a.movRegReg(.rsi, .rdx);
                try e.a.movRegImm32(.rdx, q.tag_i64);
                try rt.call(e.a, e.t.ext_on_insert);
                try e.a.jmp(done_set);
                e.a.bind(ov_ext_check);
                try e.a.movRegMem32(.rax, .rsi, trt.hdr_ext_size);
                try e.a.cmpRegReg(.rdx, .rax);
                try e.a.jcc(.b, done_set);
                try e.a.movRegReg(.rdi, .rsi);
                try e.a.movRegReg(.rsi, .rdx);
                try e.a.movRegImm32(.rdx, q.tag_i64);
                try rt.call(e.a, e.t.ext_on_overwrite);
                try e.a.jmp(done_set);
            }

            e.a.bind(slow_set);
            if (key_tags == q.m_i64) try e.a.movRegImm32(.rcx, q.tag_i64);
            try e.emitArenaPtr(.rdi);
            try rt.call(e.a, e.t.table_set);
            try e.emitTableSetStatusCheck(pc);
            e.a.bind(done_set);
        } else {
            try e.emitArenaPtr(.rdi);
            try rt.call(e.a, e.t.table_set);
            try e.emitTableSetStatusCheck(pc);
        }
    }

    fn emitIntDivModConst(e: *Emitter, is_mod: bool, k: i64, pc: usize) !void {
        if (k == 0) {
            const f = try e.emitSimpleFault(pc, "attempt to perform integer division or modulo by zero");
            try e.a.jmp(f);
            return;
        }
        if (k == 1) {
            if (is_mod) try e.a.xorRegReg(.rax, .rax);
            return;
        }
        if (k == -1) {
            if (is_mod) try e.a.xorRegReg(.rax, .rax) else try e.a.negReg(.rax);
            return;
        }
        if (k > 0) {
            const ku: u64 = @intCast(k);
            if ((ku & (ku - 1)) == 0) {
                const shift: u6 = @intCast(@ctz(ku));
                if (is_mod) {
                    if (ku - 1 <= std.math.maxInt(i32)) {
                        try e.a.andRegImm32(.rax, @intCast(ku - 1));
                    } else {
                        try e.a.movRegImm64(.r10, @intCast(ku - 1));
                        try e.a.andRegReg(.rax, .r10);
                    }
                } else {
                    try e.a.sarRegImm8(.rax, shift);
                }
                return;
            }
            // 100% branchless exact Lua floor mod / idiv for ALL signed i64 (incl. minInt(i64)) and positive k >= 3!
            const mg = computeMagicU64(ku);
            try e.a.movRegReg(.r8, .rax);
            try e.a.sarRegImm8(.r8, 63); // r8 = 0 if a >= 0, -1 if a < 0
            try e.a.xorRegReg(.rax, .r8);
            try e.a.subRegReg(.rax, .r8); // rax = |a| as u64 in [0, 2^63]
            try e.a.movRegReg(.r9, .rax);
            try e.a.movRegImm64(.r10, @bitCast(mg.magic));
            try mulR10(e.a);
            if (mg.shift > 0) try e.a.shrRegImm8(.rdx, mg.shift); // rdx = q = floor(|a| / k)
            if (k <= std.math.maxInt(i32)) {
                try e.a.imulRegRegImm32(.r11, .rdx, @intCast(k));
            } else {
                try e.a.movRegImm64(.r11, k);
                try e.a.imulRegReg(.r11, .rdx);
            }
            try e.a.subRegReg(.r9, .r11); // r9 = r_abs = |a| mod k in [0, k-1]
            if (is_mod) {
                try e.a.movRegImm64(.rax, k);
                try e.a.subRegReg(.rax, .r9); // k - r_abs
                try alloc.testRegReg(e.a, .r9, .r9);
                try e.a.cmovccRegReg(.e, .rax, .r9); // (r_abs == 0) ? 0 : (k - r_abs)
                try alloc.testRegReg(e.a, .r8, .r8);
                try e.a.cmovccRegReg(.e, .rax, .r9); // (a >= 0) ? r_abs : neg_rem
            } else {
                try e.a.movRegReg(.rax, .rdx);
                try e.a.negReg(.rax); // -q
                try alloc.leaRegMem(e.a, .r11, .rax, -1); // -q - 1
                try alloc.testRegReg(e.a, .r9, .r9);
                try e.a.cmovccRegReg(.ne, .rax, .r11); // (r_abs != 0) ? (-q - 1) : -q
                try alloc.testRegReg(e.a, .r8, .r8);
                try e.a.cmovccRegReg(.e, .rax, .rdx); // (a >= 0) ? q : neg_q
            }
            return;
        }
        try e.a.movRegImm64(.rcx, k);
        try e.emitIntDivModReg(is_mod, pc);
    }

    fn emitIntDivModHoisted(e: *Emitter, is_mod: bool, slot_off: i32, pc: usize) !void {
        // Slot layout at [r12 + slot_off]: +0 = divisor (i64), +8 = magic (0=pow2, -1=fallback), +16 = shift, +24 = d-1
        const is_pow2 = try e.a.label();
        const is_fallback = try e.a.label();
        const done = try e.a.label();

        try e.a.movRegMem(.r10, .r12, slot_off + 8);
        try alloc.testRegReg(e.a, .r10, .r10);
        try e.a.jcc(.e, is_pow2);
        try e.a.cmpRegImm32(.r10, -1);
        try e.a.jcc(.e, is_fallback);

        // 100% branchless positive non-pow2 divisor via precomputed unsigned magic multiply (ZERO idiv, ZERO sign-branch!)
        try e.a.movRegReg(.r8, .rax);
        try e.a.sarRegImm8(.r8, 63);
        try e.a.xorRegReg(.rax, .r8);
        try e.a.subRegReg(.rax, .r8);
        try e.a.movRegReg(.r9, .rax);
        try mulR10(e.a);
        try e.a.movzxRegMem8(.rcx, .r12, slot_off + 16);
        try e.a.shrRegCl(.rdx);
        try e.a.movRegMem(.rcx, .r12, slot_off);
        try e.a.movRegReg(.r11, .rdx);
        try e.a.imulRegReg(.r11, .rcx);
        try e.a.subRegReg(.r9, .r11);
        if (is_mod) {
            try e.a.movRegReg(.rax, .rcx);
            try e.a.subRegReg(.rax, .r9);
            try alloc.testRegReg(e.a, .r9, .r9);
            try e.a.cmovccRegReg(.e, .rax, .r9);
            try alloc.testRegReg(e.a, .r8, .r8);
            try e.a.cmovccRegReg(.e, .rax, .r9);
        } else {
            try e.a.movRegReg(.rax, .rdx);
            try e.a.negReg(.rax);
            try alloc.leaRegMem(e.a, .r11, .rax, -1);
            try alloc.testRegReg(e.a, .r9, .r9);
            try e.a.cmovccRegReg(.ne, .rax, .r11);
            try alloc.testRegReg(e.a, .r8, .r8);
            try e.a.cmovccRegReg(.e, .rax, .rdx);
        }
        try e.a.jmp(done);

        e.a.bind(is_pow2);
        if (is_mod) {
            try e.a.movRegMem(.rcx, .r12, slot_off + 24);
            try e.a.andRegReg(.rax, .rcx);
        } else {
            try e.a.movzxRegMem8(.rcx, .r12, slot_off + 16);
            try e.a.sarRegCl(.rax);
        }
        try e.a.jmp(done);

        e.a.bind(is_fallback);
        try e.a.movRegMem(.rcx, .r12, slot_off);
        try e.emitIntDivModReg(is_mod, pc);
        e.a.bind(done);
    }

    fn emitIntDivModReg(e: *Emitter, is_mod: bool, pc: usize) !void {
        const special = try e.a.label();
        const done = try e.a.label();
        const f_zero = try e.emitSimpleFault(pc, "attempt to perform integer division or modulo by zero");
        try e.a.movRegReg(.r9, .rcx);
        try e.a.incReg(.r9);
        try e.a.cmpRegImm32(.r9, 1);
        try e.a.jcc(.be, special);
        try e.a.cqo();
        try e.a.idivReg(.rcx);
        if (is_mod) {
            try e.a.movRegReg(.rax, .rdx);
            try e.a.movRegReg(.r9, .rcx);
        }
        try e.a.xorRegReg(.rcx, .rdx);
        try e.a.sarRegImm8(.rcx, 63);
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.cmovccRegReg(.e, .rcx, .rdx);
        if (is_mod) try e.a.andRegReg(.rcx, .r9);
        try e.a.addRegReg(.rax, .rcx);
        try e.a.jmp(done);

        e.a.bind(special);
        try alloc.testRegReg(e.a, .rcx, .rcx);
        try e.a.jcc(.e, f_zero);
        if (is_mod) try e.a.xorRegReg(.rax, .rax) else try e.a.negReg(.rax);
        e.a.bind(done);
    }

    const ArithKind = enum { add, sub, mul, div, idiv, mod, pow };

    fn emitBinaryArith(
        e: *Emitter,
        pc: usize,
        kind: ArithKind,
        dst_r: u16,
        lhs_reg: ?u16,
        lhs_k: ?Value,
        rhs_reg: ?u16,
        rhs_k: ?Value,
    ) !void {
        const pf = e.cur_pi.pc_facts[pc];
        const lf: q.RegFact = if (lhs_reg) |r| e.cur_pi.reg_facts[r] else blk: {
            const v = lhs_k.?;
            break :blk if (v.isInt()) .{ .tags = q.m_i64, .const_i64 = v.asInt(), .has_const_i64 = true } else .{ .tags = q.m_f64 };
        };
        const rf: q.RegFact = if (rhs_reg) |r| e.cur_pi.reg_facts[r] else blk: {
            const v = rhs_k.?;
            break :blk if (v.isInt()) .{ .tags = q.m_i64, .const_i64 = v.asInt(), .has_const_i64 = true } else .{ .tags = q.m_f64 };
        };
        const in_spec = if (e.active_cache) |lc| lc.int_spec else false;
        const lhs_cached = if (e.active_cache) |lc| (lhs_reg != null and lc.isCached(lhs_reg.?)) else false;
        const rhs_cached = if (e.active_cache) |lc| (rhs_reg != null and lc.isCached(rhs_reg.?)) else false;
        const lf_tags: u8 = if (lhs_cached) q.m_i64 else if (lhs_reg != null and pf.lhs_tags != 0) pf.lhs_tags else lf.tags;
        const rf_tags: u8 = if (rhs_cached) q.m_i64 else if (rhs_reg != null and pf.rhs_tags != 0) pf.rhs_tags else rf.tags;
        const rhs_const: ?i64 = if (rhs_k) |v| (if (v.isInt()) v.asInt() else null) else if (pf.rhs_const_i64 != null) pf.rhs_const_i64 else if (rf.has_const_i64) rf.const_i64 else null;
        const hoisted_div: ?i32 = if ((kind == .idiv or kind == .mod) and rhs_const == null and rhs_reg != null) blk: {
            if (e.active_cache) |lc| break :blk lc.findDiv(rhs_reg.?);
            break :blk null;
        } else null;

        // Integer-only path (statically pure i64, i64 | non-float fault tags, or int_spec guarded i64!)
        if (kind != .div and kind != .pow and
            (lf_tags & q.m_i64) != 0 and (rf_tags & q.m_i64) != 0 and
            (in_spec or ((lf_tags & q.m_f64) == 0 and (rf_tags & q.m_f64) == 0)))
        {
            const swap_comm = (kind == .add or kind == .mul) and lhs_reg != null and rhs_reg != null and
                lf_tags == q.m_i64 and rf_tags == q.m_i64 and
                e.in_rax_reg != null and e.in_rax_reg.? == rhs_reg.? and e.in_rax_reg.? != lhs_reg.?;
            const eff_lhs_reg = if (swap_comm) rhs_reg else lhs_reg;
            const eff_rhs_reg = if (swap_comm) lhs_reg else rhs_reg;
            const spec_deopt: ?L = if (in_spec and (lf_tags != q.m_i64 or rf_tags != q.m_i64)) try e.addDeopt(pc) else null;
            if (eff_lhs_reg) |r| {
                if (lf_tags == q.m_i64) {
                    try e.loadRegBits(r, .rax);
                } else {
                    try e.loadReg(r, .rax, .rdx);
                    if (spec_deopt) |dl| {
                        try e.a.cmpRegImm32(.rdx, q.tag_i64);
                        try e.a.jcc(.ne, dl);
                    } else if (lf_tags == (q.m_i64 | q.m_nil)) {
                        const f_nil = try e.emitSimpleFault(pc, "attempt to perform arithmetic on a nil value");
                        try e.a.cmpRegImm32(.rdx, q.tag_i64);
                        try e.a.jcc(.ne, f_nil);
                    } else {
                        const lok = try e.a.label();
                        try e.a.cmpRegImm32(.rdx, q.tag_i64);
                        try e.a.jcc(.e, lok);
                        try e.emitTypeFault(pc, null, .rdx, "attempt to perform arithmetic on");
                        e.a.bind(lok);
                    }
                }
            } else {
                try e.a.movRegImm64(.rax, lhs_k.?.asInt());
            }

            if (eff_rhs_reg) |r| {
                if (rf_tags != q.m_i64) {
                    try e.loadReg(r, .rcx, .r8);
                    if (spec_deopt) |dl| {
                        try e.a.cmpRegImm32(.r8, q.tag_i64);
                        try e.a.jcc(.ne, dl);
                    } else if (rf_tags == (q.m_i64 | q.m_nil)) {
                        const f_nil = try e.emitSimpleFault(pc, "attempt to perform arithmetic on a nil value");
                        try e.a.cmpRegImm32(.r8, q.tag_i64);
                        try e.a.jcc(.ne, f_nil);
                    } else {
                        const rok = try e.a.label();
                        try e.a.cmpRegImm32(.r8, q.tag_i64);
                        try e.a.jcc(.e, rok);
                        try e.emitTypeFault(pc, null, .r8, "attempt to perform arithmetic on");
                        e.a.bind(rok);
                    }
                }
            }

            switch (kind) {
                .add => {
                    if (eff_rhs_reg) |r| {
                        if (rf_tags == q.m_i64) try e.loadRegBits(r, .rcx);
                        try e.a.addRegReg(.rax, .rcx);
                    } else {
                        const kv = rhs_k.?.asInt();
                        if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                            try e.a.addRegImm32(.rax, @intCast(kv));
                        } else {
                            try e.a.movRegImm64(.rcx, kv);
                            try e.a.addRegReg(.rax, .rcx);
                        }
                    }
                },
                .sub => {
                    if (eff_rhs_reg) |r| {
                        if (rf_tags == q.m_i64) try e.loadRegBits(r, .rcx);
                        try e.a.subRegReg(.rax, .rcx);
                    } else {
                        const kv = rhs_k.?.asInt();
                        if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                            try e.a.subRegImm32(.rax, @intCast(kv));
                        } else {
                            try e.a.movRegImm64(.rcx, kv);
                            try e.a.subRegReg(.rax, .rcx);
                        }
                    }
                },
                .mul => {
                    if (eff_rhs_reg) |r| {
                        if (rf_tags == q.m_i64) try e.loadRegBits(r, .rcx);
                        try e.a.imulRegReg(.rax, .rcx);
                    } else {
                        const kv = rhs_k.?.asInt();
                        if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                            try e.a.imulRegRegImm32(.rax, .rax, @intCast(kv));
                        } else {
                            try e.a.movRegImm64(.rcx, kv);
                            try e.a.imulRegReg(.rax, .rcx);
                        }
                    }
                },
                .idiv, .mod => {
                    if (rhs_const) |kv| {
                        try e.emitIntDivModConst(kind == .mod, kv, pc);
                    } else if (hoisted_div) |soff| {
                        try e.emitIntDivModHoisted(kind == .mod, soff, pc);
                    } else {
                        if (rf_tags == q.m_i64) try e.loadRegBits(eff_rhs_reg.?, .rcx);
                        try e.emitIntDivModReg(kind == .mod, pc);
                    }
                },
                else => unreachable,
            }
            try e.storeRegTagImm(dst_r, .rax, q.tag_i64);
            if (e.active_cache) |lc| {
                if (!e.cur_pi.is_captured[dst_r] and lc.find(dst_r) == .none) {
                    e.next_rax_reg = dst_r;
                }
            }
            return;
        }

        if (lhs_reg) |r| {
            try e.loadReg(r, .rsi, .rdx);
        } else {
            const v = lhs_k.?;
            if (v.isInt()) {
                try e.a.movRegImm64(.rsi, v.asInt());
                try e.a.movRegImm32(.rdx, q.tag_i64);
            } else {
                try e.a.movRegImm64(.rsi, @bitCast(v.asFloat()));
                try e.a.movRegImm32(.rdx, q.tag_f64);
            }
        }
        if (rhs_reg) |r| {
            try e.loadReg(r, .rcx, .r8);
        } else {
            const v = rhs_k.?;
            if (v.isInt()) {
                try e.a.movRegImm64(.rcx, v.asInt());
                try e.a.movRegImm32(.r8, q.tag_i64);
            } else {
                try e.a.movRegImm64(.rcx, @bitCast(v.asFloat()));
                try e.a.movRegImm32(.r8, q.tag_f64);
            }
        }

        const slow = try e.a.label();
        const done = try e.a.label();

        if (kind != .div and kind != .pow) {
            try e.a.cmpRegImm32(.rdx, q.tag_i64);
            try e.a.jcc(.ne, slow);
            try e.a.cmpRegImm32(.r8, q.tag_i64);
            try e.a.jcc(.ne, slow);
            try e.a.movRegReg(.rax, .rsi);
            switch (kind) {
                .add => try e.a.addRegReg(.rax, .rcx),
                .sub => try e.a.subRegReg(.rax, .rcx),
                .mul => try e.a.imulRegReg(.rax, .rcx),
                .idiv, .mod => {
                    if (rhs_const) |kv| {
                        try e.emitIntDivModConst(kind == .mod, kv, pc);
                    } else if (hoisted_div) |soff| {
                        try e.emitIntDivModHoisted(kind == .mod, soff, pc);
                    } else {
                        try e.emitIntDivModReg(kind == .mod, pc);
                    }
                },
                else => unreachable,
            }
            try e.a.movRegImm32(.rdx, q.tag_i64);
            try e.a.jmp(done);
        }

        e.a.bind(slow);
        const lhs_ok = try e.a.label();
        const rhs_ok = try e.a.label();
        try e.a.cmpRegImm32(.rdx, q.tag_i64);
        try e.a.jcc(.e, lhs_ok);
        try e.a.cmpRegImm32(.rdx, q.tag_f64);
        try e.a.jcc(.e, lhs_ok);
        try e.emitTypeFault(pc, null, .rdx, "attempt to perform arithmetic on");

        e.a.bind(lhs_ok);
        try e.a.cmpRegImm32(.r8, q.tag_i64);
        try e.a.jcc(.e, rhs_ok);
        try e.a.cmpRegImm32(.r8, q.tag_f64);
        try e.a.jcc(.e, rhs_ok);
        try e.emitTypeFault(pc, null, .r8, "attempt to perform arithmetic on");

        e.a.bind(rhs_ok);
        const l_is_f64 = try e.a.label();
        const l_done = try e.a.label();
        try e.a.cmpRegImm32(.rdx, q.tag_f64);
        try e.a.jcc(.e, l_is_f64);
        try e.a.cvtsi2sdRegReg(x.xmm0, .rsi);
        try e.a.jmp(l_done);
        e.a.bind(l_is_f64);
        try e.a.movqXmmReg(x.xmm0, .rsi);
        e.a.bind(l_done);

        const r_is_f64 = try e.a.label();
        const r_done = try e.a.label();
        try e.a.cmpRegImm32(.r8, q.tag_f64);
        try e.a.jcc(.e, r_is_f64);
        try e.a.cvtsi2sdRegReg(x.xmm1, .rcx);
        try e.a.jmp(r_done);
        e.a.bind(r_is_f64);
        try e.a.movqXmmReg(x.xmm1, .rcx);
        e.a.bind(r_done);

        switch (kind) {
            .add => {
                try e.a.addsdRegReg(x.xmm0, x.xmm1);
                try e.a.movqRegXmm(.rax, x.xmm0);
                try e.a.movRegImm32(.rdx, q.tag_f64);
            },
            .sub => {
                try e.a.subsdRegReg(x.xmm0, x.xmm1);
                try e.a.movqRegXmm(.rax, x.xmm0);
                try e.a.movRegImm32(.rdx, q.tag_f64);
            },
            .mul => {
                try e.a.mulsdRegReg(x.xmm0, x.xmm1);
                try e.a.movqRegXmm(.rax, x.xmm0);
                try e.a.movRegImm32(.rdx, q.tag_f64);
            },
            .div => {
                try e.a.divsdRegReg(x.xmm0, x.xmm1);
                try e.a.movqRegXmm(.rax, x.xmm0);
                try e.a.movRegImm32(.rdx, q.tag_f64);
            },
            .idiv => {
                try e.a.divsdRegReg(x.xmm0, x.xmm1);
                try roundDownXmm0(e.a);
                try e.a.movqRegXmm(.rax, x.xmm0);
                try e.a.movRegImm32(.rdx, q.tag_f64);
            },
            .mod => {
                try rt.call(e.a, e.t.float_mod);
            },
            .pow => {
                try rt.call(e.a, e.rt_pow_f64);
            },
        }

        e.a.bind(done);
        try e.storeReg(dst_r, .rax, .rdx);
    }

    const BitOp = enum { band, bor, bxor, shl, shr, sar };

    fn emitBitwise(e: *Emitter, pc: usize, bop: BitOp, dst_r: u16, lhs_r: u16, rhs_r: ?u16, rhs_k: ?Value) !void {
        const pf = e.cur_pi.pc_facts[pc];
        const ltags: u8 = if (e.active_cache != null and e.active_cache.?.isCached(lhs_r)) q.m_i64 else if (pf.lhs_tags != 0) pf.lhs_tags else e.cur_pi.reg_facts[lhs_r].tags;
        if (ltags == q.m_i64) {
            try e.loadRegBits(lhs_r, .rax);
        } else {
            try e.loadReg(lhs_r, .rax, .rdx);
            const ok = try e.a.label();
            try e.a.cmpRegImm32(.rdx, q.tag_i64);
            try e.a.jcc(.e, ok);
            const f_f = try e.emitSimpleFault(pc, "number has no integer representation");
            try e.a.cmpRegImm32(.rdx, q.tag_f64);
            try e.a.jcc(.e, f_f);
            try e.emitTypeFault(pc, null, .rdx, "attempt to perform bitwise operation on");
            e.a.bind(ok);
        }
        if (rhs_r) |rr| {
            const rtags: u8 = if (e.active_cache != null and e.active_cache.?.isCached(rr)) q.m_i64 else if (pf.rhs_tags != 0) pf.rhs_tags else e.cur_pi.reg_facts[rr].tags;
            if (rtags == q.m_i64) {
                try e.loadRegBits(rr, .rcx);
            } else {
                try e.loadReg(rr, .rcx, .r8);
                const ok = try e.a.label();
                try e.a.cmpRegImm32(.r8, q.tag_i64);
                try e.a.jcc(.e, ok);
                const f_f = try e.emitSimpleFault(pc, "number has no integer representation");
                try e.a.cmpRegImm32(.r8, q.tag_f64);
                try e.a.jcc(.e, f_f);
                try e.emitTypeFault(pc, null, .r8, "attempt to perform bitwise operation on");
                e.a.bind(ok);
            }
        } else {
            const v = rhs_k.?;
            if (!v.isInt()) {
                const f_f = try e.emitSimpleFault(pc, "number has no integer representation");
                try e.a.jmp(f_f);
                return;
            }
            try e.a.movRegImm64(.rcx, v.asInt());
        }

        switch (bop) {
            .band => try e.a.andRegReg(.rax, .rcx),
            .bor => try e.a.orRegReg(.rax, .rcx),
            .bxor => try e.a.xorRegReg(.rax, .rcx),
            .shl, .shr => {
                const done = try e.a.label();
                const neg = try e.a.label();
                const zero = try e.a.label();
                try alloc.testRegReg(e.a, .rcx, .rcx);
                try e.a.jcc(.s, neg);
                try e.a.cmpRegImm32(.rcx, 64);
                try e.a.jcc(.ae, zero);
                if (bop == .shl) try e.a.shlRegCl(.rax) else try e.a.shrRegCl(.rax);
                try e.a.jmp(done);
                e.a.bind(neg);
                try e.a.negReg(.rcx);
                try e.a.cmpRegImm32(.rcx, 64);
                try e.a.jcc(.ae, zero);
                if (bop == .shl) try e.a.shrRegCl(.rax) else try e.a.shlRegCl(.rax);
                try e.a.jmp(done);
                e.a.bind(zero);
                try e.a.xorRegReg(.rax, .rax);
                e.a.bind(done);
            },
            .sar => {
                const done = try e.a.label();
                const big = try e.a.label();
                const neg = try e.a.label();
                try alloc.testRegReg(e.a, .rcx, .rcx);
                try e.a.jcc(.s, neg);
                try e.a.cmpRegImm32(.rcx, 64);
                try e.a.jcc(.ae, big);
                try e.a.sarRegCl(.rax);
                try e.a.jmp(done);
                e.a.bind(big);
                try e.a.sarRegImm8(.rax, 63);
                try e.a.jmp(done);
                e.a.bind(neg);
                try e.a.negReg(.rcx);
                try e.a.cmpRegImm32(.rcx, 64);
                const zero = try e.a.label();
                try e.a.jcc(.ae, zero);
                try e.a.shlRegCl(.rax);
                try e.a.jmp(done);
                e.a.bind(zero);
                try e.a.xorRegReg(.rax, .rax);
                e.a.bind(done);
            },
        }
        try e.storeRegTagImm(dst_r, .rax, q.tag_i64);
    }

    fn emitCompareResult(
        e: *Emitter,
        pc: usize,
        rel: bc.CmpRel,
        negate_eq: bool,
        lhs_r: u16,
        rhs_r: ?u16,
        rhs_val: ?Value,
        rhs_str_id: ?u32,
    ) !void {
        const pf = e.cur_pi.pc_facts[pc];
        const ltags: u8 = if (e.active_cache != null and e.active_cache.?.isCached(lhs_r)) q.m_i64 else if (pf.lhs_tags != 0) pf.lhs_tags else e.cur_pi.reg_facts[lhs_r].tags;
        const rf_is_i64 = if (rhs_r) |rr|
            ((if (e.active_cache != null and e.active_cache.?.isCached(rr)) q.m_i64 else if (pf.rhs_tags != 0) pf.rhs_tags else e.cur_pi.reg_facts[rr].tags) == q.m_i64)
        else
            (rhs_val != null and rhs_val.?.isInt());

        if (ltags == q.m_i64 and rf_is_i64) {
            try e.loadRegBits(lhs_r, .rsi);
            if (rhs_r) |rr| {
                try e.loadRegBits(rr, .rcx);
                try e.a.cmpRegReg(.rsi, .rcx);
            } else {
                const kv = rhs_val.?.asInt();
                if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                    try e.a.cmpRegImm32(.rsi, @intCast(kv));
                } else {
                    try e.a.movRegImm64(.rcx, kv);
                    try e.a.cmpRegReg(.rsi, .rcx);
                }
            }
            const cc: x.Cond = switch (rel) {
                .lt => .l,
                .le => .le,
                .gt => .g,
                .ge => .ge,
                .eq => if (negate_eq) .ne else .e,
            };
            try e.a.setcc(cc, .rax);
            try e.a.movzxRegReg8(.rax, .rax);
            return;
        }

        try e.loadReg(lhs_r, .rsi, .rdx);
        if (rhs_r) |rr| {
            try e.loadReg(rr, .rcx, .r8);
        } else if (rhs_str_id) |sid| {
            try e.a.movRegImm32(.rcx, sid);
            try e.a.movRegImm32(.r8, q.tag_str);
        } else {
            const v = rhs_val.?;
            switch (v.tag) {
                .nil => {
                    try e.a.xorRegReg(.rcx, .rcx);
                    try e.a.movRegImm32(.r8, q.tag_nil);
                },
                .boolean => {
                    try e.a.movRegImm32(.rcx, @intFromBool(v.asBool()));
                    try e.a.movRegImm32(.r8, q.tag_bool);
                },
                .int => {
                    try e.a.movRegImm64(.rcx, v.asInt());
                    try e.a.movRegImm32(.r8, q.tag_i64);
                },
                .float => {
                    try e.a.movRegImm64(.rcx, @bitCast(v.asFloat()));
                    try e.a.movRegImm32(.r8, q.tag_f64);
                },
                else => unreachable,
            }
        }

        if (rel == .eq) {
            try rt.call(e.a, e.rt_eq_val);
            if (negate_eq) try e.a.xorRegImm32(.rax, 1);
            return;
        }

        const slow = try e.a.label();
        const done = try e.a.label();
        try e.a.cmpRegImm32(.rdx, q.tag_i64);
        try e.a.jcc(.ne, slow);
        try e.a.cmpRegImm32(.r8, q.tag_i64);
        try e.a.jcc(.ne, slow);
        try e.a.cmpRegReg(.rsi, .rcx);
        const cc: x.Cond = switch (rel) {
            .lt => .l,
            .le => .le,
            .gt => .g,
            .ge => .ge,
            else => unreachable,
        };
        try e.a.setcc(cc, .rax);
        try e.a.movzxRegReg8(.rax, .rax);
        try e.a.jmp(done);

        e.a.bind(slow);
        const check_str = try e.a.label();
        try e.a.cmpRegImm32(.rdx, q.tag_i64);
        const lnum = try e.a.label();
        try e.a.jcc(.e, lnum);
        try e.a.cmpRegImm32(.rdx, q.tag_f64);
        try e.a.jcc(.ne, check_str);
        e.a.bind(lnum);
        try e.a.cmpRegImm32(.r8, q.tag_i64);
        const both_num = try e.a.label();
        try e.a.jcc(.e, both_num);
        try e.a.cmpRegImm32(.r8, q.tag_f64);
        try e.a.jcc(.ne, check_str);

        e.a.bind(both_num);
        try rt.call(e.a, e.t.compare_num);
        try e.a.movRegImm32Sx(.rcx, if (rel == .ge or rel == .gt) -1 else 1);
        try e.a.cmpRegImm32(.rax, 2);
        try e.a.cmovccRegReg(.e, .rax, .rcx);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.setcc(cc, .rax);
        try e.a.movzxRegReg8(.rax, .rax);
        try e.a.jmp(done);

        e.a.bind(check_str);
        const cmp_fault = try e.a.label();
        try e.a.cmpRegImm32(.rdx, q.tag_str);
        try e.a.jcc(.ne, cmp_fault);
        try e.a.cmpRegImm32(.r8, q.tag_str);
        try e.a.jcc(.ne, cmp_fault);
        try e.a.push(.rcx);
        try e.a.movRegReg(.rdi, .rsi);
        try rt.call(e.a, e.rt_str_span);
        try e.a.pop(.rdi);
        try e.a.push(.rsi);
        try e.a.push(.rdx);
        try rt.call(e.a, e.rt_str_span);
        try e.a.movRegReg(.r8, .rsi);
        try e.a.movRegReg(.r9, .rdx);
        try e.a.pop(.rdx);
        try e.a.pop(.rsi);
        try e.a.movRegReg(.rcx, .rdx);
        try e.a.cmpRegReg(.r9, .rcx);
        try e.a.cmovccRegReg(.b, .rcx, .r9);
        try e.a.xorRegReg(.r10, .r10);
        const s_loop = try e.a.label();
        const s_len_cmp = try e.a.label();
        e.a.bind(s_loop);
        try e.a.cmpRegReg(.r10, .rcx);
        try e.a.jcc(.ae, s_len_cmp);
        try e.a.loadRegMemSib(.rax, .rsi, .r10, 1, false, 0);
        try e.a.loadRegMemSib(.r11, .r8, .r10, 1, false, 0);
        try e.a.cmpRegReg(.rax, .r11);
        const s_diff = try e.a.label();
        try e.a.jcc(.ne, s_diff);
        try e.a.incReg(.r10);
        try e.a.jmp(s_loop);
        e.a.bind(s_len_cmp);
        try e.a.cmpRegReg(.rdx, .r9);
        e.a.bind(s_diff);
        const ucc: x.Cond = switch (rel) {
            .lt => .b,
            .le => .be,
            .gt => .a,
            .ge => .ae,
            else => unreachable,
        };
        try e.a.setcc(ucc, .rax);
        try e.a.movzxRegReg8(.rax, .rax);
        try e.a.jmp(done);

        e.a.bind(cmp_fault);
        try e.emitCmpFault(pc, .rdx, .r8);

        e.a.bind(done);
    }

    fn emitFunction(e: *Emitter, pi: *const q.ProtoInfo) !void {
        const p = pi.proto;
        e.cur_pi = pi;

        const nregs: usize = @max(@as(usize, p.num_registers), 1);
        e.cur_pc_labels = try e.mem.alloc(L, p.code.len + 1);
        for (0..p.code.len + 1) |i| e.cur_pc_labels[i] = try e.a.label();
        e.cur_ret_lbl = try e.a.label();

        const planned = try e.mem.alloc(?LoopCache, p.code.len);
        @memset(planned, null);
        for (pi.loops, 0..) |lp, li| {
            if (lp.header_pc < p.code.len) {
                planned[lp.header_pc] = try e.planLoopCache(li);
            }
        }
        e.cur_planned_caches = planned;
        e.active_cache = null;

        if (pi.id == 0) {
            e.cur_reg_base = e.main_reg_base;
            for (0..nregs) |r| {
                const off = e.regOff(@intCast(r));
                if (pi.is_captured[r]) {
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rsi, 16);
                    try rt.call(e.a, e.al.alloc_zero);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    try e.a.movMemReg(.rbp, off, .rax);
                } else {
                    try e.a.movMemImm32(.rbp, off, 0);
                    try e.a.movMemImm32(.rbp, off + 8, 0);
                }
            }
            for (e.prog.sites) |s| {
                if (s.proto_id == 0 and (s.lifetime == .loop_scratch or s.lifetime == .fn_scratch)) {
                    try e.a.movMemImm32(.rbp, s.scratch_hdr_off, 0);
                }
            }
        } else {
            e.a.bind(e.proto_labels[pi.id]);
            var cursor: i32 = -16 - @as(i32, @intCast(nregs)) * 16;
            for (e.prog.sites) |*s| {
                if (s.proto_id == pi.id and (s.lifetime == .loop_scratch or s.lifetime == .fn_scratch)) {
                    cursor -= 8;
                    s.scratch_hdr_off = cursor;
                }
            }
            const frame_bytes = align16(-cursor);
            try e.a.push(.rbp);
            try e.a.movRegReg(.rbp, .rsp);
            try e.a.subRegImm32(.rsp, frame_bytes);
            try e.a.movMemReg(.rbp, -8, .rdi);
            try e.a.movMemReg(.rbp, -16, .rsi);
            e.cur_reg_base = -32;

            for (0..nregs) |r| {
                const off = e.regOff(@intCast(r));
                if (pi.is_captured[r]) {
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rsi, 16);
                    try rt.call(e.a, e.al.alloc_zero);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    try e.a.movMemReg(.rbp, off, .rax);
                } else {
                    try e.a.movMemImm32(.rbp, off, 0);
                    try e.a.movMemImm32(.rbp, off + 8, 0);
                }
            }
            for (e.prog.sites) |s| {
                if (s.proto_id == pi.id and (s.lifetime == .loop_scratch or s.lifetime == .fn_scratch)) {
                    try e.a.movMemImm32(.rbp, s.scratch_hdr_off, 0);
                }
            }
            for (0..p.num_params) |pi_arg| {
                if (pi_arg >= spill_slots) break;
                const skip_param = try e.a.label();
                try e.a.cmpQwordMemImm8(.rbp, -16, @intCast(pi_arg));
                try e.a.jcc(.be, skip_param);
                const so = spill_off + @as(i32, @intCast(pi_arg)) * 16;
                try e.a.movRegMem(.rcx, .r12, so);
                try e.a.movRegMem(.rdx, .r12, so + 8);
                try e.storeReg(@intCast(pi_arg), .rcx, .rdx);
                e.a.bind(skip_param);
            }
        }

        for (p.code, 0..) |ins, pc| {
            e.a.bind(e.cur_pc_labels[pc]);
            try e.emitInstr(ins, pc);
        }
        e.a.bind(e.cur_pc_labels[p.code.len]);
        e.a.bind(e.cur_ret_lbl);
        if (pi.id == 0) {
            try e.a.jmp(e.finish);
        } else {
            // Deterministically drop any loop_scratch / fn_scratch headers owned by this frame before returning.
            for (e.prog.sites) |s| {
                if (s.proto_id == pi.id and (s.lifetime == .loop_scratch or s.lifetime == .fn_scratch)) {
                    const skip_drop = try e.a.label();
                    try e.a.movRegMem(.rsi, .rbp, s.scratch_hdr_off);
                    try alloc.testRegReg(e.a, .rsi, .rsi);
                    try e.a.jcc(.e, skip_drop);
                    try e.emitArenaPtr(.rdi);
                    try rt.call(e.a, e.t.table_drop);
                    e.a.bind(skip_drop);
                }
            }
            try e.a.movRegReg(.rsp, .rbp);
            try e.a.pop(.rbp);
            try e.a.ret();
        }
    }

    fn emitInstr(e: *Emitter, ins: bc.Instr, pc: usize) !void {
        const p = e.cur_pi.proto;
        switch (ins.op) {
            .loop => {},
            .load_nil => {
                try e.storeRegImm(ins.a, 0, q.tag_nil);
            },
            .load_bool => {
                try e.storeRegImm(ins.a, ins.b, q.tag_bool);
            },
            .load_int => {
                try e.storeRegImm(ins.a, ins.aux, q.tag_i64);
            },
            .load_const => {
                const k = p.constants[ins.b];
                switch (k.tag) {
                    .nil => try e.storeRegImm(ins.a, 0, q.tag_nil),
                    .boolean => try e.storeRegImm(ins.a, @intFromBool(k.asBool()), q.tag_bool),
                    .int => try e.storeRegImm(ins.a, k.asInt(), q.tag_i64),
                    .float => try e.storeRegImm(ins.a, @bitCast(k.asFloat()), q.tag_f64),
                    else => {
                        const sid = e.cur_pi.const_str_id[ins.b];
                        if (sid == 0) return error.Unsupported;
                        try e.storeRegImm(ins.a, sid, q.tag_str);
                    },
                }
            },
            .move => {
                if (ins.a == ins.b) return;
                if (e.cur_pi.move_action[pc] == .transfer_drop_dst) {
                    try e.loadReg(ins.a, .rsi, .rdx);
                    try e.loadReg(ins.b, .r8, .r9);
                    try e.storeReg(ins.a, .r8, .r9);
                    const no_drop = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, q.tag_table);
                    try e.a.jcc(.ne, no_drop);
                    try e.a.cmpRegImm32(.r9, q.tag_table);
                    const do_drop = try e.a.label();
                    try e.a.jcc(.ne, do_drop);
                    try e.a.cmpRegReg(.rsi, .r8);
                    try e.a.jcc(.e, no_drop);
                    e.a.bind(do_drop);
                    try e.emitArenaPtr(.rdi);
                    try rt.call(e.a, e.t.table_drop);
                    e.a.bind(no_drop);
                } else {
                    try e.loadReg(ins.b, .rcx, .rdx);
                    try e.storeReg(ins.a, .rcx, .rdx);
                }
            },
            .new_table => {
                const sid_i = e.cur_pi.pc_site[pc];
                if (sid_i < 0) return error.Unsupported;
                const site = e.prog.sites[@intCast(sid_i)];
                const flags: u32 = if (site.owns_children) trt.flag_owns_children else 0;
                if (site.lifetime == .loop_scratch or site.lifetime == .fn_scratch) {
                    const do_alloc = try e.a.label();
                    const done = try e.a.label();
                    try e.a.movRegMem(.rsi, .rbp, site.scratch_hdr_off);
                    try alloc.testRegReg(e.a, .rsi, .rsi);
                    try e.a.jcc(.e, do_alloc);
                    try e.emitArenaPtr(.rdi);
                    try e.a.push(.rsi);
                    try rt.call(e.a, e.t.table_clear_reuse);
                    try e.a.pop(.rax);
                    try e.a.jmp(done);

                    e.a.bind(do_alloc);
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rsi, flags);
                    try rt.call(e.a, e.t.table_new);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    try e.a.movMemReg(.rbp, site.scratch_hdr_off, .rax);

                    e.a.bind(done);
                    try e.storeRegTagImm(ins.a, .rax, q.tag_table);
                } else {
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rsi, flags);
                    try rt.call(e.a, e.t.table_new);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    try e.storeRegTagImm(ins.a, .rax, q.tag_table);
                }
            },
            .get_global => {
                const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                if (std.mem.eql(u8, name, "arg") or std.mem.eql(u8, name, "math") or std.mem.eql(u8, name, "io")) {
                    try e.storeRegImm(ins.a, 0, q.tag_table);
                } else if (std.mem.eql(u8, name, "print") or std.mem.eql(u8, name, "tonumber") or std.mem.eql(u8, name, "type") or std.mem.eql(u8, name, "error")) {
                    try e.storeRegImm(ins.a, 0, q.tag_fn);
                } else {
                    try e.storeRegImm(ins.a, 0, q.tag_nil);
                }
            },
            .get_field => {
                const base_b = e.cur_pi.pc_base_builtin[pc];
                const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                if (base_b == .math_tbl) {
                    if (std.mem.eql(u8, fname, "pi")) {
                        try e.storeRegImm(ins.a, @bitCast(@as(f64, std.math.pi)), q.tag_f64);
                        return;
                    } else if (std.mem.eql(u8, fname, "huge")) {
                        try e.storeRegImm(ins.a, @bitCast(std.math.inf(f64)), q.tag_f64);
                        return;
                    } else if (std.mem.eql(u8, fname, "maxinteger")) {
                        try e.storeRegImm(ins.a, std.math.maxInt(i64), q.tag_i64);
                        return;
                    } else if (std.mem.eql(u8, fname, "mininteger")) {
                        try e.storeRegImm(ins.a, std.math.minInt(i64), q.tag_i64);
                        return;
                    } else {
                        try e.storeRegImm(ins.a, 0, q.tag_fn);
                        return;
                    }
                }
                if (base_b == .io_tbl) {
                    try e.storeRegImm(ins.a, 0, q.tag_fn);
                    return;
                }
                const sid = e.cur_pi.const_str_id[ins.c];
                try e.emitGetTableOp(pc, ins.b, false, sid, 0, ins.a);
            },
            .get_index => {
                const kf = e.cur_pi.reg_facts[ins.c];
                try e.emitGetTableOp(pc, ins.b, kf.tags == q.m_i64, null, ins.c, ins.a);
            },
            .get_index2 => {
                try e.loadReg(ins.b, .rdi, .rsi);
                if (e.cur_pi.reg_facts[ins.b].tags != q.m_table) {
                    const ok = try e.a.label();
                    try e.a.cmpRegImm32(.rsi, q.tag_table);
                    try e.a.jcc(.e, ok);
                    try e.emitTypeFault(pc, ins.b, .rsi, "attempt to index");
                    e.a.bind(ok);
                }
                try e.loadReg(ins.c, .rsi, .rdx);
                try rt.call(e.a, e.t.table_get);
                const ok2 = try e.a.label();
                try e.a.cmpRegImm32(.rdx, q.tag_table);
                try e.a.jcc(.e, ok2);
                try e.emitTypeFault(pc, null, .rdx, "attempt to index");
                e.a.bind(ok2);
                try e.a.movRegReg(.rdi, .rax);
                try e.loadReg(@intCast(ins.aux), .rsi, .rdx);
                try rt.call(e.a, e.t.table_get);
                try e.storeReg(ins.a, .rax, .rdx);
            },
            .set_field => {
                const sid = e.cur_pi.const_str_id[ins.b];
                try e.emitSetTableOp(pc, ins.a, sid, 0, ins.c);
            },
            .set_index => {
                try e.emitSetTableOp(pc, ins.a, null, ins.b, ins.c);
            },
            .set_index2 => {
                try e.loadReg(ins.a, .rdi, .rsi);
                if (e.cur_pi.reg_facts[ins.a].tags != q.m_table) {
                    const ok = try e.a.label();
                    try e.a.cmpRegImm32(.rsi, q.tag_table);
                    try e.a.jcc(.e, ok);
                    try e.emitTypeFault(pc, ins.a, .rsi, "attempt to index");
                    e.a.bind(ok);
                }
                try e.loadReg(ins.b, .rsi, .rdx);
                try rt.call(e.a, e.t.table_get);
                const ok2 = try e.a.label();
                try e.a.cmpRegImm32(.rdx, q.tag_table);
                try e.a.jcc(.e, ok2);
                try e.emitTypeFault(pc, null, .rdx, "attempt to index");
                e.a.bind(ok2);
                try e.a.movRegReg(.rsi, .rax);
                try e.emitArenaPtr(.rdi);
                try e.loadReg(ins.c, .rdx, .rcx);
                try e.loadReg(@intCast(ins.aux), .r8, .r9);
                try rt.call(e.a, e.t.table_set);
                try e.emitTableSetStatusCheck(pc);
            },
            .set_list => {
                if (ins.b == bc.all_results) return error.Unsupported;
                var i: u16 = 0;
                while (i < ins.b) : (i += 1) {
                    try e.emitArenaPtr(.rdi);
                    try e.loadRegBits(ins.c, .rsi);
                    try e.a.movRegImm64(.rdx, @as(i64, ins.aux) + @as(i64, i));
                    try e.a.movRegImm32(.rcx, q.tag_i64);
                    try e.loadReg(ins.a + i, .r8, .r9);
                    try rt.call(e.a, e.t.table_set);
                    try e.emitTableSetStatusCheck(pc);
                }
            },
            .len => {
                try e.loadReg(ins.b, .rdi, .rsi);
                const bf = e.cur_pi.reg_facts[ins.b];
                if (bf.tags == q.m_table) {
                    try rt.call(e.a, e.t.table_len);
                    try e.storeRegTagImm(ins.a, .rax, q.tag_i64);
                } else {
                    const is_str = try e.a.label();
                    const done = try e.a.label();
                    try e.a.cmpRegImm32(.rsi, q.tag_table);
                    try e.a.jcc(.ne, is_str);
                    try rt.call(e.a, e.t.table_len);
                    try e.a.jmp(done);
                    e.a.bind(is_str);
                    const bad_len = try e.a.label();
                    const cp_loop = try e.a.label();
                    try e.a.cmpRegImm32(.rsi, q.tag_str);
                    try e.a.jcc(.ne, bad_len);
                    try rt.call(e.a, e.rt_str_span);
                    // Mahina `#s` counts UTF-8 codepoints (non-continuation bytes: (b & 0xC0) != 0x80).
                    try e.a.xorRegReg(.rax, .rax);
                    try alloc.testRegReg(e.a, .rdx, .rdx);
                    try e.a.jcc(.e, done);
                    e.a.bind(cp_loop);
                    try e.a.xorRegReg(.r8, .r8);
                    try e.a.movzxRegMem8(.rcx, .rsi, 0);
                    try e.a.andRegImm32(.rcx, 0xc0);
                    try e.a.cmpRegImm32(.rcx, 0x80);
                    try e.a.setcc(.ne, .r8);
                    try e.a.addRegReg(.rax, .r8);
                    try e.a.incReg(.rsi);
                    try e.a.subRegImm32(.rdx, 1);
                    try e.a.jcc(.ne, cp_loop);
                    try e.a.jmp(done);
                    e.a.bind(bad_len);
                    try e.emitTypeFault(pc, null, .rsi, "attempt to get length of");
                    e.a.bind(done);
                    try e.storeRegTagImm(ins.a, .rax, q.tag_i64);
                }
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
            .neg => {
                const pf = e.cur_pi.pc_facts[pc];
                const btags: u8 = if (e.active_cache != null and e.active_cache.?.isCached(ins.b)) q.m_i64 else if (pf.lhs_tags != 0) pf.lhs_tags else e.cur_pi.reg_facts[ins.b].tags;
                if (btags == q.m_i64) {
                    try e.loadRegBits(ins.b, .rax);
                    try e.a.negReg(.rax);
                    try e.storeRegTagImm(ins.a, .rax, q.tag_i64);
                } else {
                    try e.loadReg(ins.b, .rax, .rdx);
                    const is_f64 = try e.a.label();
                    const done = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, q.tag_i64);
                    try e.a.jcc(.ne, is_f64);
                    try e.a.negReg(.rax);
                    try e.a.jmp(done);
                    e.a.bind(is_f64);
                    const bad = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, q.tag_f64);
                    try e.a.jcc(.ne, bad);
                    try rt.raw(e.a, &.{ 0x48, 0x0f, 0xba, 0xf8, 63 });
                    try e.a.jmp(done);
                    e.a.bind(bad);
                    try e.emitTypeFault(pc, null, .rdx, "attempt to perform arithmetic on");
                    e.a.bind(done);
                    try e.storeReg(ins.a, .rax, .rdx);
                }
            },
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
            .bnot => {
                try e.loadReg(ins.b, .rax, .rdx);
                if (e.cur_pi.reg_facts[ins.b].tags != q.m_i64) {
                    const ok = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, q.tag_i64);
                    try e.a.jcc(.e, ok);
                    const f_f = try e.emitSimpleFault(pc, "number has no integer representation");
                    try e.a.cmpRegImm32(.rdx, q.tag_f64);
                    try e.a.jcc(.e, f_f);
                    try e.emitTypeFault(pc, null, .rdx, "attempt to perform bitwise operation on");
                    e.a.bind(ok);
                }
                try e.a.notReg(.rax);
                try e.storeRegTagImm(ins.a, .rax, q.tag_i64);
            },
            .not => {
                try e.loadReg(ins.b, .rcx, .rdx);
                const is_falsy = try e.a.label();
                const done = try e.a.label();
                try e.a.cmpRegImm32(.rdx, q.tag_nil);
                try e.a.jcc(.e, is_falsy);
                try e.a.cmpRegImm32(.rdx, q.tag_bool);
                const is_truthy = try e.a.label();
                try e.a.jcc(.ne, is_truthy);
                try alloc.testRegReg(e.a, .rcx, .rcx);
                try e.a.jcc(.e, is_falsy);
                e.a.bind(is_truthy);
                try e.a.xorRegReg(.rax, .rax);
                try e.a.jmp(done);
                e.a.bind(is_falsy);
                try e.a.movRegImm32(.rax, 1);
                e.a.bind(done);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .eq => {
                try e.emitCompareResult(pc, .eq, false, ins.b, ins.c, null, null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .ne => {
                try e.emitCompareResult(pc, .eq, true, ins.b, ins.c, null, null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .lt => {
                try e.emitCompareResult(pc, .lt, false, ins.b, ins.c, null, null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .le => {
                try e.emitCompareResult(pc, .le, false, ins.b, ins.c, null, null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .gt => {
                try e.emitCompareResult(pc, .gt, false, ins.b, ins.c, null, null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .ge => {
                try e.emitCompareResult(pc, .ge, false, ins.b, ins.c, null, null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .eq_p, .ne_p => {
                const prim: bc.Prim = @fromBackingInt(@intCast(ins.c));
                try e.emitCompareResult(pc, .eq, ins.op == .ne_p, ins.b, null, prim.value(), null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .eq_s, .ne_s => {
                try e.emitCompareResult(pc, .eq, ins.op == .ne_s, ins.b, null, null, e.cur_pi.const_str_id[ins.c]);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .eq_n, .ne_n => {
                try e.emitCompareResult(pc, .eq, ins.op == .ne_n, ins.b, null, p.constants[ins.c], null);
                try e.storeRegTagImm(ins.a, .rax, q.tag_bool);
            },
            .jmp => {
                const target: usize = @intCast(@as(isize, @intCast(pc + 1)) + ins.aux);
                try e.a.jmp(e.jumpLabelFor(target));
            },
            .jmp_if_false, .jmp_if_true => {
                const target: usize = @intCast(@as(isize, @intCast(pc + 1)) + ins.aux);
                const tlbl = e.jumpLabelFor(target);
                try e.loadReg(ins.a, .rcx, .rdx);
                if (ins.op == .jmp_if_false) {
                    try e.a.cmpRegImm32(.rdx, q.tag_nil);
                    try e.a.jcc(.e, tlbl);
                    const cont = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, q.tag_bool);
                    try e.a.jcc(.ne, cont);
                    try alloc.testRegReg(e.a, .rcx, .rcx);
                    try e.a.jcc(.e, tlbl);
                    e.a.bind(cont);
                } else {
                    const cont = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, q.tag_nil);
                    try e.a.jcc(.e, cont);
                    try e.a.cmpRegImm32(.rdx, q.tag_bool);
                    try e.a.jcc(.ne, tlbl);
                    try alloc.testRegReg(e.a, .rcx, .rcx);
                    try e.a.jcc(.ne, tlbl);
                    e.a.bind(cont);
                }
            },
            .jmp_if_not_nil => {
                const target: usize = @intCast(@as(isize, @intCast(pc + 1)) + ins.aux);
                try e.loadRegTag(ins.a, .rdx);
                try e.a.cmpRegImm32(.rdx, q.tag_nil);
                try e.a.jcc(.ne, e.jumpLabelFor(target));
            },
            .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                const cb = bc.cmpBranchOf(ins.op).?;
                const on_true = (ins.a & bc.cmp_on_true) != 0;
                const target: usize = @intCast(@as(isize, @intCast(pc + 1)) + ins.aux);
                switch (cb.rhs) {
                    .reg => try e.emitCompareResult(pc, cb.rel, false, ins.b, ins.c, null, null),
                    .prim => {
                        const prim: bc.Prim = @fromBackingInt(@intCast(ins.c));
                        try e.emitCompareResult(pc, .eq, false, ins.b, null, prim.value(), null);
                    },
                    .str => try e.emitCompareResult(pc, .eq, false, ins.b, null, null, e.cur_pi.const_str_id[ins.c]),
                    .num => try e.emitCompareResult(pc, cb.rel, false, ins.b, null, p.constants[ins.c], null),
                }
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(if (on_true) .ne else .e, e.jumpLabelFor(target));
            },
            .for_prep => {
                try e.emitForPrep(ins, pc);
            },
            .for_loop => {
                try e.emitForLoop(ins, pc);
            },
            .closure => {
                const child_proto = p.protos[ins.b];
                var child_id: u16 = 0;
                for (e.prog.protos) |*cp| {
                    if (cp.proto == child_proto) {
                        child_id = cp.id;
                        break;
                    }
                }
                if (child_id == 0) return error.Unsupported;
                e.proto_needed[child_id] = true;
                if (child_proto.upvalues.len == 0) {
                    try e.storeRegImm(ins.a, child_id, q.tag_fn);
                } else {
                    const bytes: u32 = @intCast((1 + child_proto.upvalues.len) * 8);
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rsi, bytes);
                    try rt.call(e.a, e.al.alloc_zero);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    try e.a.movMemImm32(.rax, 0, child_id);
                    for (child_proto.upvalues, 0..) |uv, ui| {
                        const off: i32 = 8 + @as(i32, @intCast(ui)) * 8;
                        if (uv.in_stack) {
                            try e.a.movRegMem(.rcx, .rbp, e.regOff(uv.index));
                            try e.a.movMemReg(.rax, off, .rcx);
                        } else {
                            try e.a.movRegMem(.rcx, .rbp, -8);
                            try e.a.movRegMem(.rcx, .rcx, 8 + @as(i32, uv.index) * 8);
                            try e.a.movMemReg(.rax, off, .rcx);
                        }
                    }
                    try e.storeRegTagImm(ins.a, .rax, q.tag_fn);
                }
            },
            .get_upval => {
                try e.a.movRegMem(.rax, .rbp, -8);
                try e.a.movRegMem(.rax, .rax, 8 + @as(i32, ins.b) * 8);
                try e.a.movRegMem(.rcx, .rax, 0);
                try e.a.movRegMem(.rdx, .rax, 8);
                try e.storeReg(ins.a, .rcx, .rdx);
            },
            .set_upval => {
                try e.loadReg(ins.a, .rcx, .rdx);
                try e.a.movRegMem(.rax, .rbp, -8);
                try e.a.movRegMem(.rax, .rax, 8 + @as(i32, ins.b) * 8);
                try e.a.movMemReg(.rax, 0, .rcx);
                try e.a.movMemReg(.rax, 8, .rdx);
            },
            .close_upvalues => {
                var r: u16 = ins.a;
                while (r < e.cur_pi.is_captured.len) : (r += 1) {
                    if (!e.cur_pi.is_captured[r]) continue;
                    try e.emitArenaPtr(.rdi);
                    try e.a.movRegImm32(.rsi, 16);
                    try rt.call(e.a, e.al.alloc_zero);
                    try alloc.testRegReg(e.a, .rax, .rax);
                    try e.a.jcc(.e, e.oom_lbl);
                    try e.a.movMemReg(.rbp, e.regOff(r), .rax);
                }
            },
            .call => {
                try e.emitCall(ins, pc);
            },
            .ret => {
                if (e.cur_pi.id == 0) {
                    try e.a.jmp(e.cur_ret_lbl);
                } else {
                    if (ins.b == bc.all_results) return error.Unsupported;
                    var i: u16 = 0;
                    while (i < ins.b and i < spill_slots) : (i += 1) {
                        try e.loadReg(ins.a + i, .rcx, .rdx);
                        const so = spill_off + @as(i32, i) * 16;
                        try e.a.movMemReg(.r12, so, .rcx);
                        try e.a.movMemReg(.r12, so + 8, .rdx);
                    }
                    try e.a.movRegImm32(.rax, ins.b);
                    try e.a.movMemReg(.r12, ret_cnt_off, .rax);
                    try e.a.jmp(e.cur_ret_lbl);
                }
            },
            else => return error.Unsupported,
        }
    }

    fn emitForPrep(e: *Emitter, ins: bc.Instr, pc: usize) !void {
        const target: usize = @intCast(@as(isize, @intCast(pc + 1)) + ins.aux);
        const exit_pc = target + 1;
        const f_init = try e.emitSimpleFault(pc, "'for' initial value must be a number");
        const f_lim = try e.emitSimpleFault(pc, "'for' limit must be a number");
        const f_step = try e.emitSimpleFault(pc, "'for' step must be a number");
        const f_zero = try e.emitSimpleFault(pc, "'for' step is zero");

        const pf = e.cur_pi.pc_facts[pc];
        const planned = if (pc < e.cur_planned_caches.len) e.cur_planned_caches[pc] else null;
        const fi_tags: u8 = if (pf.lhs_tags != 0) pf.lhs_tags else e.cur_pi.reg_facts[ins.a].tags;
        const fl_tags: u8 = if (pf.rhs_tags != 0) pf.rhs_tags else e.cur_pi.reg_facts[ins.a + 1].tags;
        const fs_tags: u8 = if (pf.val_tags != 0) pf.val_tags else e.cur_pi.reg_facts[ins.a + 2].tags;

        if (fi_tags == q.m_i64 and fl_tags == q.m_i64 and fs_tags == q.m_i64) {
            try e.loadRegBits(ins.a + 2, .rdx);
            try alloc.testRegReg(e.a, .rdx, .rdx);
            try e.a.jcc(.e, f_zero);
            try e.loadRegBits(ins.a, .rax);
            try e.loadRegBits(ins.a + 1, .rcx);
            const neg_step = try e.a.label();
            const enter_body = try e.a.label();
            try alloc.testRegReg(e.a, .rdx, .rdx);
            try e.a.jcc(.s, neg_step);
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.g, e.cur_pc_labels[exit_pc]);
            try e.a.jmp(enter_body);
            e.a.bind(neg_step);
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.l, e.cur_pc_labels[exit_pc]);
            e.a.bind(enter_body);
            try e.storeRegTagImm(ins.a + 3, .rax, q.tag_i64);
            if (planned) |lc| {
                if (lc.int_spec) {
                    try e.emitSpecLoop(lc);
                } else {
                    try e.emitLoopCacheEnter(lc);
                    e.active_cache = lc;
                }
            }
            return;
        }

        const float_prep = try e.a.label();
        const check_i64 = try e.a.label();
        try e.loadReg(ins.a, .rax, .r8);
        try e.a.cmpRegImm32(.r8, q.tag_i64);
        const i_ok = try e.a.label();
        try e.a.jcc(.e, i_ok);
        try e.a.cmpRegImm32(.r8, q.tag_f64);
        try e.a.jcc(.ne, f_init);
        e.a.bind(i_ok);

        try e.loadReg(ins.a + 1, .rcx, .r9);
        try e.a.cmpRegImm32(.r9, q.tag_i64);
        const l_ok = try e.a.label();
        try e.a.jcc(.e, l_ok);
        try e.a.cmpRegImm32(.r9, q.tag_f64);
        try e.a.jcc(.ne, f_lim);
        e.a.bind(l_ok);

        try e.loadReg(ins.a + 2, .rdx, .r10);
        try e.a.cmpRegImm32(.r10, q.tag_i64);
        const s_ok = try e.a.label();
        try e.a.jcc(.e, s_ok);
        try e.a.cmpRegImm32(.r10, q.tag_f64);
        try e.a.jcc(.ne, f_step);
        e.a.bind(s_ok);

        try e.a.cmpRegImm32(.r8, q.tag_i64);
        try e.a.jcc(.ne, float_prep);
        try e.a.cmpRegImm32(.r10, q.tag_i64);
        try e.a.jcc(.ne, float_prep);
        try e.a.cmpRegImm32(.r9, q.tag_i64);
        try e.a.jcc(.e, check_i64);

        // init=i64, step=i64, limit=f64 (Lua 5.4 / Mahina integer loop with float limit).
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.e, f_zero);
        try e.a.movqXmmReg(x.xmm1, .rcx);
        try e.a.ucomisdRegReg(x.xmm1, x.xmm1);
        try e.a.jcc(.p, e.cur_pc_labels[exit_pc]);
        // xmm2 = +2^63, xmm3 = -2^63
        try e.a.movRegImm64(.r11, 0x43e0_0000_0000_0000);
        try e.a.movqXmmReg(x.xmm2, .r11);
        try e.a.movRegImm64(.r11, @bitCast(@as(u64, 0xc3e0_0000_0000_0000)));
        try e.a.movqXmmReg(x.xmm3, .r11);
        const flim_neg = try e.a.label();
        const flim_store = try e.a.label();
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.s, flim_neg);
        // Ascending: limit >= 2^63 -> maxInt; limit < -2^63 -> skip; else floor(limit).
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
        // Descending: limit < -2^63 -> minInt; limit >= 2^63 -> skip; else ceil(limit).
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
        try e.storeRegTagImm(ins.a + 1, .rcx, q.tag_i64);

        e.a.bind(check_i64);
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.e, f_zero);
        const neg_s = try e.a.label();
        const enter_i = try e.a.label();
        try alloc.testRegReg(e.a, .rdx, .rdx);
        try e.a.jcc(.s, neg_s);
        try e.a.cmpRegReg(.rax, .rcx);
        try e.a.jcc(.g, e.cur_pc_labels[exit_pc]);
        try e.a.jmp(enter_i);
        e.a.bind(neg_s);
        try e.a.cmpRegReg(.rax, .rcx);
        try e.a.jcc(.l, e.cur_pc_labels[exit_pc]);
        e.a.bind(enter_i);
        try e.storeRegTagImm(ins.a + 3, .rax, q.tag_i64);
        const prep_done = try e.a.label();
        if (planned) |lc| {
            if (lc.int_spec) {
                try e.emitSpecLoop(lc);
            } else {
                try e.emitLoopCacheEnter(lc);
                e.active_cache = lc;
            }
        }
        try e.a.jmp(prep_done);

        e.a.bind(float_prep);
        const p_i = try e.a.label();
        try e.a.movqXmmReg(x.xmm0, .rax);
        try e.a.cmpRegImm32(.r8, q.tag_f64);
        try e.a.jcc(.e, p_i);
        try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
        e.a.bind(p_i);

        const p_l = try e.a.label();
        try e.a.movqXmmReg(x.xmm1, .rcx);
        try e.a.cmpRegImm32(.r9, q.tag_f64);
        try e.a.jcc(.e, p_l);
        try e.a.cvtsi2sdRegReg(x.xmm1, .rcx);
        e.a.bind(p_l);

        const p_s = try e.a.label();
        try e.a.movqXmmReg(x.xmm2, .rdx);
        try e.a.cmpRegImm32(.r10, q.tag_f64);
        try e.a.jcc(.e, p_s);
        try e.a.cvtsi2sdRegReg(x.xmm2, .rdx);
        e.a.bind(p_s);

        try e.a.xorpdRegReg(x.xmm3, x.xmm3);
        try e.a.ucomisdRegReg(x.xmm2, x.xmm3);
        const step_nz = try e.a.label();
        try e.a.jcc(.p, step_nz);
        try e.a.jcc(.e, f_zero);
        e.a.bind(step_nz);

        try e.a.movqRegXmm(.rax, x.xmm0);
        try e.storeRegTagImm(ins.a, .rax, q.tag_f64);
        try e.a.movqRegXmm(.rcx, x.xmm1);
        try e.storeRegTagImm(ins.a + 1, .rcx, q.tag_f64);
        try e.a.movqRegXmm(.rdx, x.xmm2);
        try e.storeRegTagImm(ins.a + 2, .rdx, q.tag_f64);

        const f_neg = try e.a.label();
        const f_enter = try e.a.label();
        try e.a.ucomisdRegReg(x.xmm2, x.xmm3);
        try e.a.jcc(.p, e.cur_pc_labels[exit_pc]);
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
        try e.storeRegTagImm(ins.a + 3, .rax, q.tag_f64);

        e.a.bind(prep_done);
    }

    fn emitForLoop(e: *Emitter, ins: bc.Instr, pc: usize) !void {
        const target: usize = @intCast(@as(isize, @intCast(pc + 1)) + ins.aux);
        const pf = e.cur_pi.pc_facts[pc];

        // Ultra-tight LoopRegCache integer back-edge: rbx = for_base (and for_base+3 if shared).
        if (e.active_cache) |lc| {
            if (pc == lc.end_pc) {
                if (pf.for_step_one) {
                    try e.a.incReg(.rbx);
                    try e.a.jcc(.o, lc.exit_lbl);
                    switch (lc.find(ins.a + 1)) {
                        .gp => |lg| try e.a.cmpRegReg(.rbx, lg),
                        else => {
                            try e.loadRegBits(ins.a + 1, .rcx);
                            try e.a.cmpRegReg(.rbx, .rcx);
                        },
                    }
                    if (lc.share_for_var) {
                        try e.a.jcc(.le, e.cur_pc_labels[target]);
                    } else {
                        try e.a.jcc(.g, lc.exit_lbl);
                        try e.storeRegTagImm(ins.a + 3, .rbx, q.tag_i64);
                        try e.a.jmp(e.cur_pc_labels[target]);
                    }
                } else {
                    try e.loadRegBits(ins.a + 2, .rdx);
                    try e.loadRegBits(ins.a + 1, .rcx);
                    try e.a.addRegReg(.rbx, .rdx);
                    try e.a.jcc(.o, lc.exit_lbl);
                    if (pf.for_step_pos) {
                        try e.a.cmpRegReg(.rbx, .rcx);
                        if (lc.share_for_var) {
                            try e.a.jcc(.le, e.cur_pc_labels[target]);
                        } else {
                            try e.a.jcc(.g, lc.exit_lbl);
                            try e.storeRegTagImm(ins.a + 3, .rbx, q.tag_i64);
                            try e.a.jmp(e.cur_pc_labels[target]);
                        }
                    } else {
                        const neg_s = try e.a.label();
                        const cont_i = try e.a.label();
                        try alloc.testRegReg(e.a, .rdx, .rdx);
                        try e.a.jcc(.s, neg_s);
                        try e.a.cmpRegReg(.rbx, .rcx);
                        try e.a.jcc(.g, lc.exit_lbl);
                        try e.a.jmp(cont_i);
                        e.a.bind(neg_s);
                        try e.a.cmpRegReg(.rbx, .rcx);
                        try e.a.jcc(.l, lc.exit_lbl);
                        e.a.bind(cont_i);
                        if (!lc.share_for_var) try e.storeRegTagImm(ins.a + 3, .rbx, q.tag_i64);
                        try e.a.jmp(e.cur_pc_labels[target]);
                    }
                }
                try e.emitLoopCacheExit(lc);
                e.active_cache = null;
                return;
            }
        }

        const fi = e.cur_pi.reg_facts[ins.a];
        const fl = e.cur_pi.reg_facts[ins.a + 1];
        const fs = e.cur_pi.reg_facts[ins.a + 2];
        const is_int_loop = pf.for_int_loop or (fi.tags == q.m_i64 and fl.tags == q.m_i64 and fs.tags == q.m_i64);

        const float_loop = try e.a.label();
        const done = try e.a.label();

        if (!is_int_loop) {
            try e.loadRegTag(ins.a, .r8);
            try e.a.cmpRegImm32(.r8, q.tag_i64);
            try e.a.jcc(.ne, float_loop);
        }

        try e.loadRegBits(ins.a, .rax);
        try e.loadRegBits(ins.a + 1, .rcx);
        if (pf.for_step_one) {
            try e.a.incReg(.rax);
            try e.a.jcc(.o, done);
            try e.storeRegTagImm(ins.a, .rax, q.tag_i64);
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.g, done);
            try e.storeRegTagImm(ins.a + 3, .rax, q.tag_i64);
            try e.a.jmp(e.cur_pc_labels[target]);
        } else {
            try e.loadRegBits(ins.a + 2, .rdx);
            try e.a.addRegReg(.rax, .rdx);
            try e.a.jcc(.o, done);
            try e.storeRegTagImm(ins.a, .rax, q.tag_i64);
            const neg_s = try e.a.label();
            const cont_i = try e.a.label();
            try alloc.testRegReg(e.a, .rdx, .rdx);
            try e.a.jcc(.s, neg_s);
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.g, done);
            try e.a.jmp(cont_i);
            e.a.bind(neg_s);
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.l, done);
            e.a.bind(cont_i);
            try e.storeRegTagImm(ins.a + 3, .rax, q.tag_i64);
            try e.a.jmp(e.cur_pc_labels[target]);
        }

        if (!is_int_loop) {
            e.a.bind(float_loop);
            try e.loadRegBits(ins.a, .rax);
            try e.loadRegBits(ins.a + 1, .rcx);
            try e.loadRegBits(ins.a + 2, .rdx);
            try e.a.movqXmmReg(x.xmm0, .rax);
            try e.a.movqXmmReg(x.xmm1, .rcx);
            try e.a.movqXmmReg(x.xmm2, .rdx);
            try e.a.addsdRegReg(x.xmm0, x.xmm2);
            try e.a.movqRegXmm(.rax, x.xmm0);
            try e.storeRegTagImm(ins.a, .rax, q.tag_f64);
            try e.a.xorpdRegReg(x.xmm3, x.xmm3);
            const f_neg = try e.a.label();
            const f_cont = try e.a.label();
            try e.a.ucomisdRegReg(x.xmm2, x.xmm3);
            try e.a.jcc(.b, f_neg);
            try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
            try e.a.jcc(.p, done);
            try e.a.jcc(.a, done);
            try e.a.jmp(f_cont);
            e.a.bind(f_neg);
            try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
            try e.a.jcc(.p, done);
            try e.a.jcc(.b, done);
            e.a.bind(f_cont);
            try e.storeRegTagImm(ins.a + 3, .rax, q.tag_f64);
            try e.a.jmp(e.cur_pc_labels[target]);
        }

        e.a.bind(done);
    }

    fn emitCall(e: *Emitter, ins: bc.Instr, pc: usize) !void {
        const nregs: u16 = @intCast(e.cur_pi.is_captured.len);
        const n_args: u16 = blk: {
            if (ins.b != bc.all_results) break :blk ins.b;
            if (pc == 0) return error.Unsupported;
            const prev = e.cur_pi.proto.code[pc - 1];
            if (prev.op != .call or prev.c != bc.all_results or prev.a <= ins.a) return error.Unsupported;
            const pb = e.cur_pi.call_builtin[pc - 1];
            const prev_rets: u16 = if (pb != .none)
                (switch (pb) {
                    .print_fn, .io_write, .error_fn => @as(u16, 0),
                    else => @as(u16, 1),
                })
            else rblk: {
                const pm = e.cur_pi.call_fns[pc - 1];
                if (pm == 0) return error.Unsupported;
                var cnt: ?u16 = null;
                var m = pm;
                while (m != 0) {
                    const pid: usize = @ctz(m);
                    const mr: u16 = e.prog.protos[pid].max_rets;
                    if (cnt) |c| {
                        if (c != mr) return error.Unsupported;
                    } else cnt = mr;
                    m &= m - 1;
                }
                break :rblk cnt orelse return error.Unsupported;
            };
            break :blk (prev.a + prev_rets) - (ins.a + 1);
        };
        const builtin = e.cur_pi.call_builtin[pc];
        const max_avail: u16 = if (nregs > ins.a) nregs - ins.a else 0;
        const n_want: u16 = if (ins.c == bc.all_results)
            (if (builtin != .none)
                (switch (builtin) {
                    .print_fn, .io_write, .error_fn => @as(u16, 0),
                    else => @min(@as(u16, 1), max_avail),
                })
            else
                @min(@as(u16, 4), max_avail))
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
                        try rt.call(e.a, e.rt_show);
                        try e.a.pop(.rbp);
                    } else {
                        try rt.call(e.a, e.rt_show);
                    }
                }
                if (need_rbp) {
                    try e.a.push(.rbp);
                    try e.a.movRegReg(.rbp, .r12);
                    try rt.call(e.a, e.print.line);
                    try e.a.pop(.rbp);
                } else {
                    try rt.call(e.a, e.print.line);
                }
                var r: u16 = 0;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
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
                        try rt.call(e.a, e.rt_show);
                        try e.a.pop(.rbp);
                    } else {
                        try rt.call(e.a, e.rt_show);
                    }
                }
                var r: u16 = 0;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
                return;
            },
            .tonumber_fn => {
                if (n_args == 0) {
                    const f = try e.emitSimpleFault(pc, "bad argument #1 to 'tonumber' (value expected)");
                    try e.a.jmp(f);
                    return;
                }
                try e.loadReg(ins.a + 1, .rdi, .rsi);
                try rt.call(e.a, e.rt_tonumber);
                if (n_want >= 1) try e.storeReg(ins.a, .rax, .rdx);
                var r: u16 = 1;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
                return;
            },
            .type_fn => {
                if (n_args == 0) {
                    const f = try e.emitSimpleFault(pc, "bad argument #1 to 'type' (value expected)");
                    try e.a.jmp(f);
                    return;
                }
                try e.loadRegTag(ins.a + 1, .rcx);
                const tids = e.prog.type_str_ids;
                const done = try e.a.label();
                try e.a.movRegImm32(.rax, tids[0]);
                try e.a.cmpRegImm32(.rcx, q.tag_nil);
                try e.a.jcc(.e, done);
                try e.a.movRegImm32(.rax, tids[1]);
                try e.a.cmpRegImm32(.rcx, q.tag_i64);
                try e.a.jcc(.e, done);
                try e.a.cmpRegImm32(.rcx, q.tag_f64);
                try e.a.jcc(.e, done);
                try e.a.movRegImm32(.rax, tids[2]);
                try e.a.cmpRegImm32(.rcx, q.tag_bool);
                try e.a.jcc(.e, done);
                try e.a.movRegImm32(.rax, tids[3]);
                try e.a.cmpRegImm32(.rcx, q.tag_str);
                try e.a.jcc(.e, done);
                try e.a.movRegImm32(.rax, tids[4]);
                try e.a.cmpRegImm32(.rcx, q.tag_table);
                try e.a.jcc(.e, done);
                try e.a.movRegImm32(.rax, tids[5]);
                e.a.bind(done);
                if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, q.tag_str);
                var r: u16 = 1;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
                return;
            },
            .math_floor, .math_ceil => {
                if (n_args == 0) {
                    const f = try e.emitSimpleFault(pc, if (builtin == .math_floor) "bad argument #1 to 'floor' (number expected, got no value)" else "bad argument #1 to 'ceil' (number expected, got no value)");
                    try e.a.jmp(f);
                    return;
                }
                try e.loadReg(ins.a + 1, .rax, .rdx);
                const done = try e.a.label();
                try e.a.cmpRegImm32(.rdx, q.tag_i64);
                try e.a.jcc(.e, done);
                const f_bad = try e.emitSimpleFault(pc, if (builtin == .math_floor) "bad argument #1 to 'floor' (number expected)" else "bad argument #1 to 'ceil' (number expected)");
                try e.a.cmpRegImm32(.rdx, q.tag_f64);
                try e.a.jcc(.ne, f_bad);
                try e.a.movqXmmReg(x.xmm0, .rax);
                if (builtin == .math_floor) try roundDownXmm0(e.a) else try roundUpXmm0(e.a);
                try e.a.cvttsd2siRegReg(.rax, x.xmm0);
                const as_int = try e.a.label();
                try e.a.cmpRegImm32(.rax, 1);
                try e.a.jcc(.no, as_int);
                try e.a.movqRegXmm(.rcx, x.xmm0);
                try e.a.movRegImm64(.r9, @bitCast(@as(u64, 0xc3e0_0000_0000_0000)));
                try e.a.cmpRegReg(.rcx, .r9);
                try e.a.jcc(.e, as_int);
                try e.a.movRegReg(.rax, .rcx);
                try e.a.movRegImm32(.rdx, q.tag_f64);
                try e.a.jmp(done);
                e.a.bind(as_int);
                try e.a.movRegImm32(.rdx, q.tag_i64);
                e.a.bind(done);
                if (n_want >= 1) try e.storeReg(ins.a, .rax, .rdx);
                var r: u16 = 1;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
                return;
            },
            .math_abs => {
                if (n_args == 0) return error.Unsupported;
                try e.loadReg(ins.a + 1, .rax, .rdx);
                const is_f64 = try e.a.label();
                const done = try e.a.label();
                try e.a.cmpRegImm32(.rdx, q.tag_i64);
                try e.a.jcc(.ne, is_f64);
                try alloc.testRegReg(e.a, .rax, .rax);
                try e.a.jcc(.ns, done);
                try e.a.negReg(.rax);
                try e.a.jmp(done);
                e.a.bind(is_f64);
                const f_bad = try e.emitSimpleFault(pc, "bad argument #1 to 'abs' (number expected)");
                try e.a.cmpRegImm32(.rdx, q.tag_f64);
                try e.a.jcc(.ne, f_bad);
                try e.a.shlRegImm8(.rax, 1);
                try e.a.shrRegImm8(.rax, 1);
                e.a.bind(done);
                if (n_want >= 1) try e.storeReg(ins.a, .rax, .rdx);
                var r: u16 = 1;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
                return;
            },
            .math_sqrt => {
                if (n_args == 0) return error.Unsupported;
                try e.loadReg(ins.a + 1, .rax, .rdx);
                const is_f64 = try e.a.label();
                const do_sqrt = try e.a.label();
                try e.a.cmpRegImm32(.rdx, q.tag_f64);
                try e.a.jcc(.e, is_f64);
                const f_bad = try e.emitSimpleFault(pc, "bad argument #1 to 'sqrt' (number expected)");
                try e.a.cmpRegImm32(.rdx, q.tag_i64);
                try e.a.jcc(.ne, f_bad);
                try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
                try e.a.jmp(do_sqrt);
                e.a.bind(is_f64);
                try e.a.movqXmmReg(x.xmm0, .rax);
                e.a.bind(do_sqrt);
                try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
                try e.a.movqRegXmm(.rax, x.xmm0);
                if (n_want >= 1) try e.storeRegTagImm(ins.a, .rax, q.tag_f64);
                var r: u16 = 1;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
                return;
            },
            .math_min, .math_max => {
                if (n_args < 1) return error.Unsupported;
                try e.loadReg(ins.a + 1, .rsi, .rdx);
                try e.a.movMemReg(.r12, spill_off, .rsi);
                try e.a.movMemReg(.r12, spill_off + 8, .rdx);
                var i: u16 = 1;
                while (i < n_args) : (i += 1) {
                    try e.a.movRegMem(.rsi, .r12, spill_off);
                    try e.a.movRegMem(.rdx, .r12, spill_off + 8);
                    try e.loadReg(ins.a + 1 + i, .rcx, .r8);
                    try rt.call(e.a, e.t.compare_num);
                    const keep = try e.a.label();
                    if (builtin == .math_min) {
                        try e.a.cmpRegImm32(.rax, 1);
                        try e.a.jcc(.ne, keep);
                    } else {
                        try e.a.cmpRegImm32(.rax, -1);
                        try e.a.jcc(.ne, keep);
                    }
                    try e.loadReg(ins.a + 1 + i, .rcx, .r8);
                    try e.a.movMemReg(.r12, spill_off, .rcx);
                    try e.a.movMemReg(.r12, spill_off + 8, .r8);
                    e.a.bind(keep);
                }
                if (n_want >= 1) {
                    try e.a.movRegMem(.rax, .r12, spill_off);
                    try e.a.movRegMem(.rdx, .r12, spill_off + 8);
                    try e.storeReg(ins.a, .rax, .rdx);
                }
                var r: u16 = 1;
                while (r < n_want) : (r += 1) try e.storeRegImm(ins.a + r, 0, q.tag_nil);
                return;
            },
            .error_fn => {
                const f = try e.emitSimpleFault(pc, "error");
                try e.a.jmp(f);
                return;
            },
            .none => {},
            else => return error.Unsupported,
        }

        if (n_args > spill_slots) return error.Unsupported;
        try e.loadReg(ins.a, .rax, .rdx);
        const callee_ok = try e.a.label();
        try e.a.cmpRegImm32(.rdx, q.tag_fn);
        try e.a.jcc(.e, callee_ok);
        try e.emitTypeFault(pc, ins.a, .rdx, "attempt to call");
        e.a.bind(callee_ok);

        try e.a.push(.rax);
        var i: u16 = 0;
        while (i < n_args) : (i += 1) {
            try e.loadReg(ins.a + 1 + i, .rcx, .rdx);
            const so = spill_off + @as(i32, i) * 16;
            try e.a.movMemReg(.r12, so, .rcx);
            try e.a.movMemReg(.r12, so + 8, .rdx);
        }
        try e.a.pop(.rax);

        try e.a.xorRegReg(.rdi, .rdi);
        try e.a.movRegReg(.rcx, .rax);
        try e.a.cmpRegImm32(.rax, 4096);
        const is_plain = try e.a.label();
        try e.a.jcc(.b, is_plain);
        try e.a.movRegReg(.rdi, .rax);
        try e.a.movRegMem(.rcx, .rdi, 0);
        e.a.bind(is_plain);
        try e.a.movRegImm32(.rsi, n_args);

        const call_done = try e.a.label();
        const mask = e.cur_pi.call_fns[pc];
        var any_target = false;
        for (1..e.prog.protos.len) |pid| {
            if (mask != 0 and (mask & (@as(u64, 1) << @intCast(pid))) == 0) continue;
            e.proto_needed[pid] = true;
            any_target = true;
            const next_t = try e.a.label();
            try e.a.cmpRegImm32(.rcx, @intCast(pid));
            try e.a.jcc(.ne, next_t);
            try rt.call(e.a, e.proto_labels[pid]);
            const ret_lbl = try e.a.label();
            e.a.bind(ret_lbl);
            try e.faults.recordCallSite(ret_lbl, e.lineAt(pc), e.fnName(), e.prog.protos[pid].proto.name);
            try e.a.jmp(call_done);
            e.a.bind(next_t);
        }
        if (!any_target) {
            try e.emitTypeFault(pc, ins.a, .rdx, "attempt to call");
        }
        e.a.bind(call_done);

        var r: u16 = 0;
        while (r < n_want) : (r += 1) {
            const pad_nil = try e.a.label();
            const r_done = try e.a.label();
            try e.a.cmpQwordMemImm8(.r12, ret_cnt_off, @intCast(r));
            try e.a.jcc(.be, pad_nil);
            const so = spill_off + @as(i32, r) * 16;
            try e.a.movRegMem(.rcx, .r12, so);
            try e.a.movRegMem(.rdx, .r12, so + 8);
            try e.storeReg(ins.a + r, .rcx, .rdx);
            try e.a.jmp(r_done);
            e.a.bind(pad_nil);
            try e.storeRegImm(ins.a + r, 0, q.tag_nil);
            e.a.bind(r_done);
        }
    }

    fn emitRuntimeHelpers(e: *Emitter) !void {
        // 1. rt_str_span: rdi = str_bits -> rsi = ptr, rdx = len
        {
            const is_cstr = try e.a.label();
            const sloop = try e.a.label();
            const sdone = try e.a.label();
            e.a.bind(e.rt_str_span);
            try e.a.cmpRegImm32(.rdi, 65536);
            try e.a.jcc(.ae, is_cstr);
            try rt.address(e.a, .rax, e.str_table_lbl);
            try alloc.leaRegMem(e.a, .rcx, .rdi, -1);
            try e.a.loadRegMemSib(.rsi, .rax, .rcx, 8, false, 0);
            try e.a.movRegReg(.rdx, .rsi);
            try e.a.shrRegImm8(.rdx, 32);
            try e.a.movsxdRegReg(.rsi, .rsi);
            try e.a.addRegReg(.rsi, .rax);
            try e.a.ret();

            e.a.bind(is_cstr);
            try e.a.movRegReg(.rsi, .rdi);
            try e.a.xorRegReg(.rdx, .rdx);
            e.a.bind(sloop);
            try e.a.loadRegMemSib(.rax, .rsi, .rdx, 1, false, 0);
            try alloc.testRegReg(e.a, .rax, .rax);
            try e.a.jcc(.e, sdone);
            try e.a.incReg(.rdx);
            try e.a.jmp(sloop);
            e.a.bind(sdone);
            try e.a.ret();
        }

        // 2. rt_arg_get: rdi = kbits, rsi = ktag -> rax = str_bits, rdx = tag
        {
            const absent = try e.a.label();
            const try_intern = try e.a.label();
            const cmp_loop = try e.a.label();
            const next_str = try e.a.label();
            const ret_raw = try e.a.label();
            e.a.bind(e.rt_arg_get);
            try rt.call(e.a, e.t.canon_key);
            try alloc.testRegReg(e.a, .rax, .rax);
            try e.a.jcc(.ne, absent);
            try e.a.cmpRegImm32(.rsi, q.tag_i64);
            try e.a.jcc(.ne, absent);
            try e.a.cmpRegMem(.rdi, .r12, argv_argc_off);
            try e.a.jcc(.ae, absent);
            try e.a.push(.rbx);
            try e.a.push(.rdi); // [rsp+16] = k (argv index)
            try e.a.loadRegMemSib(.rdi, .r12, .rdi, 8, false, argv_ptr_off);
            try rt.call(e.a, e.rt_str_span);
            try e.a.push(.rsi); // [rsp+8] = raw ptr
            try e.a.push(.rdx); // [rsp+0] = raw len
            if (e.prog.strings.len > 0) {
                try e.a.movRegImm32(.rbx, 1);
                e.a.bind(try_intern);
                try e.a.cmpRegImm32(.rbx, @intCast(e.prog.strings.len));
                try e.a.jcc(.a, ret_raw);
                try e.a.movRegReg(.rdi, .rbx);
                try rt.call(e.a, e.rt_str_span);
                try e.a.cmpRegMem(.rdx, .rsp, 0);
                try e.a.jcc(.ne, next_str);
                try e.a.movRegMem(.r8, .rsp, 8);
                try e.a.xorRegReg(.rcx, .rcx);
                e.a.bind(cmp_loop);
                try e.a.cmpRegReg(.rcx, .rdx);
                const matched = try e.a.label();
                try e.a.jcc(.ae, matched);
                try e.a.loadRegMemSib(.r9, .rsi, .rcx, 1, false, 0);
                try e.a.loadRegMemSib(.r10, .r8, .rcx, 1, false, 0);
                try e.a.cmpRegReg(.r9, .r10);
                try e.a.jcc(.ne, next_str);
                try e.a.incReg(.rcx);
                try e.a.jmp(cmp_loop);
                e.a.bind(matched);
                try e.a.movRegReg(.rax, .rbx);
                try e.a.movRegImm32(.rdx, q.tag_str);
                try e.a.addRegImm32(.rsp, 24);
                try e.a.pop(.rbx);
                try e.a.ret();

                e.a.bind(next_str);
                try e.a.incReg(.rbx);
                try e.a.jmp(try_intern);
            }
            // Dedup against earlier argv[0..k-1] so equal non-literal CLI args share identical bits.
            e.a.bind(ret_raw);
            try e.a.xorRegReg(.rbx, .rbx);
            const argv_loop = try e.a.label();
            const argv_next = try e.a.label();
            const argv_done = try e.a.label();
            e.a.bind(argv_loop);
            try e.a.cmpRegMem(.rbx, .rsp, 16);
            try e.a.jcc(.ae, argv_done);
            try e.a.loadRegMemSib(.rdi, .r12, .rbx, 8, false, argv_ptr_off);
            try rt.call(e.a, e.rt_str_span);
            try e.a.cmpRegMem(.rdx, .rsp, 0);
            try e.a.jcc(.ne, argv_next);
            try e.a.movRegMem(.r8, .rsp, 8);
            try e.a.xorRegReg(.rcx, .rcx);
            const acmp = try e.a.label();
            const amatch = try e.a.label();
            e.a.bind(acmp);
            try e.a.cmpRegReg(.rcx, .rdx);
            try e.a.jcc(.ae, amatch);
            try e.a.loadRegMemSib(.r9, .rsi, .rcx, 1, false, 0);
            try e.a.loadRegMemSib(.r10, .r8, .rcx, 1, false, 0);
            try e.a.cmpRegReg(.r9, .r10);
            try e.a.jcc(.ne, argv_next);
            try e.a.incReg(.rcx);
            try e.a.jmp(acmp);
            e.a.bind(amatch);
            try e.a.movRegReg(.rax, .rsi);
            try e.a.movRegImm32(.rdx, q.tag_str);
            try e.a.addRegImm32(.rsp, 24);
            try e.a.pop(.rbx);
            try e.a.ret();
            e.a.bind(argv_next);
            try e.a.incReg(.rbx);
            try e.a.jmp(argv_loop);
            e.a.bind(argv_done);
            try e.a.movRegMem(.rax, .rsp, 8);
            try e.a.movRegImm32(.rdx, q.tag_str);
            try e.a.addRegImm32(.rsp, 24);
            try e.a.pop(.rbx);
            try e.a.ret();
            e.a.bind(absent);
            try e.a.xorRegReg(.rax, .rax);
            try e.a.xorRegReg(.rdx, .rdx);
            try e.a.ret();
        }

        // 3. rt_tonumber: rdi = bits, rsi = tag -> rax = bits, rdx = tag
        {
            const pass_num = try e.a.label();
            const is_str = try e.a.label();
            const ret_nil = try e.a.label();
            e.a.bind(e.rt_tonumber);
            try e.a.cmpRegImm32(.rsi, q.tag_i64);
            try e.a.jcc(.e, pass_num);
            try e.a.cmpRegImm32(.rsi, q.tag_f64);
            try e.a.jcc(.e, pass_num);
            try e.a.cmpRegImm32(.rsi, q.tag_str);
            try e.a.jcc(.e, is_str);
            e.a.bind(ret_nil);
            try e.a.xorRegReg(.rax, .rax);
            try e.a.xorRegReg(.rdx, .rdx);
            try e.a.ret();

            e.a.bind(pass_num);
            try e.a.movRegReg(.rax, .rdi);
            try e.a.movRegReg(.rdx, .rsi);
            try e.a.ret();

            e.a.bind(is_str);
            try rt.call(e.a, e.rt_str_span);
            try e.a.movRegReg(.rdi, .rsi);
            try e.a.movRegReg(.rsi, .rdx);
            try e.a.xorRegReg(.rdx, .rdx);
            try e.a.jmp(e.l.parse);
        }

        // 4. rt_str_eq: rdi = str1_bits, rsi = str2_bits -> rax = 0 or 1
        {
            const eq_yes = try e.a.label();
            const eq_no = try e.a.label();
            const byte_loop = try e.a.label();
            e.a.bind(e.rt_str_eq);
            try e.a.cmpRegReg(.rdi, .rsi);
            try e.a.jcc(.e, eq_yes);
            try e.a.cmpRegImm32(.rdi, 65536);
            const slow = try e.a.label();
            try e.a.jcc(.ae, slow);
            try e.a.cmpRegImm32(.rsi, 65536);
            try e.a.jcc(.b, eq_no);
            e.a.bind(slow);
            try e.a.push(.rsi);
            try rt.call(e.a, e.rt_str_span);
            try e.a.pop(.rdi);
            try e.a.push(.rsi);
            try e.a.push(.rdx);
            try rt.call(e.a, e.rt_str_span);
            try e.a.pop(.rcx);
            try e.a.pop(.r8);
            try e.a.cmpRegReg(.rcx, .rdx);
            try e.a.jcc(.ne, eq_no);
            try e.a.xorRegReg(.r9, .r9);
            e.a.bind(byte_loop);
            try e.a.cmpRegReg(.r9, .rcx);
            try e.a.jcc(.ae, eq_yes);
            try e.a.loadRegMemSib(.rax, .r8, .r9, 1, false, 0);
            try e.a.loadRegMemSib(.r10, .rsi, .r9, 1, false, 0);
            try e.a.cmpRegReg(.rax, .r10);
            try e.a.jcc(.ne, eq_no);
            try e.a.incReg(.r9);
            try e.a.jmp(byte_loop);
            e.a.bind(eq_yes);
            try e.a.movRegImm32(.rax, 1);
            try e.a.ret();
            e.a.bind(eq_no);
            try e.a.xorRegReg(.rax, .rax);
            try e.a.ret();
        }

        // 5. rt_eq_val: lhs=(rsi, rdx), rhs=(rcx, r8) -> rax = 0 or 1
        {
            const diff_tag = try e.a.label();
            const is_num = try e.a.label();
            const is_str = try e.a.label();
            const eq_yes = try e.a.label();
            const eq_no = try e.a.label();
            e.a.bind(e.rt_eq_val);
            try e.a.cmpRegReg(.rdx, .r8);
            try e.a.jcc(.ne, diff_tag);
            try e.a.cmpRegImm32(.rdx, q.tag_nil);
            try e.a.jcc(.e, eq_yes);
            try e.a.cmpRegImm32(.rdx, q.tag_f64);
            try e.a.jcc(.e, is_num);
            try e.a.cmpRegImm32(.rdx, q.tag_str);
            try e.a.jcc(.e, is_str);
            try e.a.cmpRegReg(.rsi, .rcx);
            try e.a.setcc(.e, .rax);
            try e.a.movzxRegReg8(.rax, .rax);
            try e.a.ret();

            e.a.bind(diff_tag);
            try e.a.movRegReg(.rax, .rdx);
            try e.a.orRegReg(.rax, .r8);
            try e.a.cmpRegImm32(.rax, q.tag_i64 | q.tag_f64);
            try e.a.jcc(.ne, eq_no);
            try alloc.testRegReg(e.a, .rdx, .rdx);
            try e.a.jcc(.e, eq_no);
            try alloc.testRegReg(e.a, .r8, .r8);
            try e.a.jcc(.e, eq_no);

            e.a.bind(is_num);
            try rt.call(e.a, e.t.compare_num);
            try e.a.cmpRegImm32(.rax, 0);
            try e.a.setcc(.e, .rax);
            try e.a.movzxRegReg8(.rax, .rax);
            try e.a.ret();

            e.a.bind(is_str);
            try e.a.movRegReg(.rdi, .rsi);
            try e.a.movRegReg(.rsi, .rcx);
            try e.a.jmp(e.rt_str_eq);

            e.a.bind(eq_yes);
            try e.a.movRegImm32(.rax, 1);
            try e.a.ret();
            e.a.bind(eq_no);
            try e.a.xorRegReg(.rax, .rax);
            try e.a.ret();
        }

        // 6. rt_show: rdi = bits, rdx = tag (expects rbp = r12!)
        // cli_print_float clobbers r12 and rbx without saving; preserve them.
        {
            const show_bool = try e.a.label();
            const show_str = try e.a.label();
            const show_no = try e.a.label();
            e.a.bind(e.rt_show);
            try e.a.cmpRegImm32(.rdx, q.tag_bool);
            try e.a.jcc(.e, show_bool);
            try e.a.cmpRegImm32(.rdx, q.tag_str);
            try e.a.jcc(.e, show_str);
            try e.a.push(.r12);
            try e.a.push(.rbx);
            try e.a.subRegImm32(.rsp, 8);
            try rt.call(e.a, e.l.show);
            try e.a.addRegImm32(.rsp, 8);
            try e.a.pop(.rbx);
            try e.a.pop(.r12);
            try e.a.ret();

            e.a.bind(show_bool);
            try alloc.testRegReg(e.a, .rdi, .rdi);
            try e.a.jcc(.e, show_no);
            try cli.span(e.a, e.l.yes, 4);
            try e.a.jmp(e.print.span);
            e.a.bind(show_no);
            try cli.span(e.a, e.l.no, 5);
            try e.a.jmp(e.print.span);

            e.a.bind(show_str);
            try rt.call(e.a, e.rt_str_span);
            try e.a.jmp(e.print.span);
        }

        // 7. rt_pow_f64: xmm0 ^ xmm1 (exact integer exponent fast path)
        {
            const pow_loop = try e.a.label();
            const pow_odd = try e.a.label();
            const pow_done = try e.a.label();
            const pow_neg = try e.a.label();
            e.a.bind(e.rt_pow_f64);
            try e.a.cvttsd2siRegReg(.rcx, x.xmm1);
            try e.a.movRegImm64(.rax, @bitCast(@as(f64, 1.0)));
            try e.a.movqXmmReg(x.xmm2, .rax);
            try alloc.testRegReg(e.a, .rcx, .rcx);
            try e.a.jcc(.s, pow_neg);
            try e.a.jmp(pow_loop);
            e.a.bind(pow_neg);
            try e.a.negReg(.rcx);
            try e.a.movapsRegReg(x.xmm3, x.xmm2);
            try e.a.divsdRegReg(x.xmm3, x.xmm0);
            try e.a.movapsRegReg(x.xmm0, x.xmm3);
            e.a.bind(pow_loop);
            try alloc.testRegReg(e.a, .rcx, .rcx);
            try e.a.jcc(.e, pow_done);
            try e.a.testRegImm32(.rcx, 1);
            try e.a.jcc(.e, pow_odd);
            try e.a.mulsdRegReg(x.xmm2, x.xmm0);
            e.a.bind(pow_odd);
            try e.a.mulsdRegReg(x.xmm0, x.xmm0);
            try e.a.shrRegImm8(.rcx, 1);
            try e.a.jmp(pow_loop);
            e.a.bind(pow_done);
            try e.a.movqRegXmm(.rax, x.xmm2);
            try e.a.movRegImm32(.rdx, q.tag_f64);
            try e.a.ret();
        }
    }
};

pub fn program(a: *A, mem: std.mem.Allocator, prog: *q.Program, path: []const u8, options: *Options) !void {
    try a.code.ensureTotalCapacityPrecise(a.gpa, 24576 + 128 * prog.ops);
    try a.labels.ensureTotalCapacityPrecise(a.gpa, 1024 + 6 * prog.ops);
    try a.fixups.ensureTotalCapacityPrecise(a.gpa, 1024 + 4 * prog.ops);

    const proto_labels = try mem.alloc(L, prog.protos.len);
    const proto_needed = try mem.alloc(bool, prog.protos.len);
    for (0..prog.protos.len) |i| {
        proto_labels[i] = try a.label();
        proto_needed[i] = (i == 0);
    }
    const str_data_labels = try mem.alloc(L, prog.strings.len);
    for (0..prog.strings.len) |i| str_data_labels[i] = try a.label();

    const main_nregs: i32 = @intCast(@max(@as(usize, prog.protos[0].proto.num_registers), 1));
    var cursor: i32 = main_regs_top - main_nregs * 16;
    for (prog.sites) |*s| {
        if (s.proto_id == 0 and (s.lifetime == .loop_scratch or s.lifetime == .fn_scratch)) {
            cursor -= 8;
            s.scratch_hdr_off = cursor;
        }
    }
    const main_frame_sub = align16(-cursor) + 16;

    var e = Emitter{
        .a = a,
        .mem = mem,
        .prog = prog,
        .path = path,
        .print = try rt.Labels.init(a),
        .l = try cli.Labels.init(a),
        .al = try alloc.Labels.init(a),
        .t = try trt.Labels.init(a),
        .faults = fault.FaultTable.init(mem),
        .finish = try a.label(),
        .oom_lbl = try a.label(),
        .rt_show = try a.label(),
        .rt_str_span = try a.label(),
        .rt_arg_get = try a.label(),
        .rt_tonumber = try a.label(),
        .rt_str_eq = try a.label(),
        .rt_eq_val = try a.label(),
        .rt_pow_f64 = try a.label(),
        .str_table_lbl = try a.label(),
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
    try a.movMemImm32(.r12, print_save_off, 0);

    try e.emitFunction(&prog.protos[0]);

    a.bind(e.finish);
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
    try e.emitRuntimeHelpers();

    const oom_msg = try a.label();
    a.bind(e.oom_lbl);
    const oom_regs_ok = try a.label();
    try a.cmpDwordMemImm(.r12, print_save_off, 0);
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

    try e.faults.emit(a, e.l, e.print, e.al, arena_off, print_save_off, path.len);
    try cli.stderr(a, e.l.write);

    a.bind(e.l.parse);
    try @import("cli_number_parse.zig").emit(a, true);

    try cli.show(a, e.l, e.print, true);
    try rt.renderers(a, e.print, .{ .integer = true, .span = true, .direct_span = true, .floats = 1 });

    a.bind(e.print.exit);
    try a.push(.rdi);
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
    a.bind(e.str_table_lbl);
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
