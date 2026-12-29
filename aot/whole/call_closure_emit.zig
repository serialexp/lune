//! x86-64-v3 code emission for Phase 2B call-closure-v1.
//!
//! ABI invariants:
//! - `r12` = `main_rbp` (pinned globally across all functions; print buffer base & root frame)
//! - `r13, r14, r15` = live `cli_print_rt` stdout stream state (preserved across all functions)
//! - Function arguments: `rdi` = hidden `env_ptr` / `out_cell_ptr` (if needed), then typed args
//!   packed into GP (`rdi/rsi/rdx/rcx/r8/r9`) and XMM (`xmm0..xmm7`) registers, overflow in `[r12 + ret_spill_off]`.
//! - Register-packed multi-value returns: GP (`rax, rdx, rcx, r8, r9, r10`), XMM (`xmm0..xmm5`),
//!   dynamic return count in `r11` when `fixed_rets == null`, overflow in `[r12 + ret_spill_off]`.
//! - Tail-call SCCs share identical `frame_size` and emit `jmp target_body` (strictly O(1) stack).
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const Value = @import("../../src/value.zig").Value;
const bc_names = @import("../../src/bc_names.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const Bodies = @import("cli_arith_ops.zig").Bodies;
const arith_proof = @import("cli_arith.zig");
const cmp_mod = @import("dense_loop_compare.zig");
const alloc = @import("record_shape_alloc.zig");
const cfg = @import("call_closure_cfg.zig");
const q = @import("call_closure_proof.zig");
const ops = @import("call_closure_ops.zig");
const fault = @import("call_closure_fault.zig");
const Options = @import("passes.zig").Options;

const A = x.Assembler;
const L = x.Label;

const gp_arg_regs = [_]x.Reg{ .rdi, .rsi, .rdx, .rcx, .r8, .r9 };
const xmm_arg_regs = [_]x.Reg{ x.xmm0, x.xmm1, x.xmm2, x.xmm3, x.xmm4, x.xmm5, x.xmm6, x.xmm7 };
const gp_ret_regs = [_]x.Reg{ .rax, .rdx, .rcx, .r8, .r9, .r10 };
const xmm_ret_regs = [_]x.Reg{ x.xmm0, x.xmm1, x.xmm2, x.xmm3, x.xmm4, x.xmm5 };

const Literal = struct { label: L, bytes: []const u8 };

const AbiLoc = union(enum) {
    none,
    gp: x.Reg,
    xmm: x.Reg,
    spill: i32,
};

const AbiSlot = struct {
    rep: q.Rep,
    w0: AbiLoc = .none,
    w1: AbiLoc = .none,
};

fn assignArgAbi(has_hidden_rdi: bool, reps: []const q.Rep, out: []AbiSlot, spill_base: i32) void {
    var gi: usize = if (has_hidden_rdi) 1 else 0;
    var xi: usize = 0;
    var sp: i32 = 0;
    for (reps, 0..) |rep, i| {
        var s = AbiSlot{ .rep = rep };
        switch (rep) {
            .zero => {},
            .int, .boolean, .closure_tag, .ptr => {
                if (gi < gp_arg_regs.len) {
                    s.w0 = .{ .gp = gp_arg_regs[gi] };
                    gi += 1;
                } else {
                    s.w0 = .{ .spill = spill_base + sp };
                    sp += 8;
                }
            },
            .float => {
                if (xi < xmm_arg_regs.len) {
                    s.w0 = .{ .xmm = xmm_arg_regs[xi] };
                    xi += 1;
                } else {
                    s.w0 = .{ .spill = spill_base + sp };
                    sp += 8;
                }
            },
            .closure_dyn, .tagged => {
                if (gi + 1 < gp_arg_regs.len) {
                    s.w0 = .{ .gp = gp_arg_regs[gi] };
                    s.w1 = .{ .gp = gp_arg_regs[gi + 1] };
                    gi += 2;
                } else {
                    s.w0 = .{ .spill = spill_base + sp };
                    s.w1 = .{ .spill = spill_base + sp + 8 };
                    sp += 16;
                }
            },
        }
        out[i] = s;
    }
}

fn assignRetAbi(reps: []const q.Rep, out: []AbiSlot, spill_base: i32) void {
    var gi: usize = 0;
    var xi: usize = 0;
    var sp: i32 = 0;
    for (reps, 0..) |rep, i| {
        var s = AbiSlot{ .rep = rep };
        switch (rep) {
            .zero => {},
            .int, .boolean, .closure_tag, .ptr => {
                if (gi < gp_ret_regs.len) {
                    s.w0 = .{ .gp = gp_ret_regs[gi] };
                    gi += 1;
                } else {
                    s.w0 = .{ .spill = spill_base + sp };
                    sp += 8;
                }
            },
            .float => {
                if (xi < xmm_ret_regs.len) {
                    s.w0 = .{ .xmm = xmm_ret_regs[xi] };
                    xi += 1;
                } else {
                    s.w0 = .{ .spill = spill_base + sp };
                    sp += 8;
                }
            },
            .closure_dyn, .tagged => {
                if (gi + 1 < gp_ret_regs.len) {
                    s.w0 = .{ .gp = gp_ret_regs[gi] };
                    s.w1 = .{ .gp = gp_ret_regs[gi + 1] };
                    gi += 2;
                } else {
                    s.w0 = .{ .spill = spill_base + sp };
                    s.w1 = .{ .spill = spill_base + sp + 8 };
                    sp += 16;
                }
            },
        }
        out[i] = s;
    }
}

const loop_gp_pool = [_]x.Reg{ .r13, .r14, .r15, .rbx, .rdi, .rsi, .r8, .r9 };
const loop_xmm_pool = [_]x.Reg{
    x.xmm4,  x.xmm5,  x.xmm6,  x.xmm7,  x.xmm8,  x.xmm9,
    x.xmm10, x.xmm11, x.xmm12, x.xmm13, x.xmm14, x.xmm15,
};

const CacheSlot = struct {
    base: x.Reg,
    disp: i32,
    is_float: bool,
    reg: x.Reg,
    written: bool,
};

const LoopRegCache = struct {
    loop_proto: u16,
    slots: [loop_gp_pool.len + loop_xmm_pool.len]CacheSlot = undefined,
    len: usize = 0,
    saved_gp: [loop_gp_pool.len]x.Reg = undefined,
    saved_gp_len: usize = 0,

    fn canonBase(self: *const LoopRegCache, base: x.Reg) x.Reg {
        if (self.loop_proto == 0 and base == .r12) return .rbp;
        return base;
    }

    fn find(self: *const LoopRegCache, base: x.Reg, disp: i32) ?CacheSlot {
        const cb = self.canonBase(base);
        if (cb != .rbp and cb != .r12) return null;
        for (self.slots[0..self.len]) |s| {
            if (s.base == cb and s.disp == disp) return s;
        }
        return null;
    }
};

const VerKind = enum(u8) {
    exact_int,
    int_or_nil,
    none,
};

const IntVerSlot = struct {
    scope: u16,
    base: x.Reg,
    disp: i32,
    kind: VerKind,
    live_in: bool,
    live_out: bool,
};

const IntVersionSet = struct {
    loop_proto: u16,
    slots: [256]IntVerSlot = undefined,
    len: usize = 0,

    fn canonBase(self: *const IntVersionSet, base: x.Reg) x.Reg {
        if (self.loop_proto == 0 and base == .r12) return .rbp;
        return base;
    }

    fn scopeOf(self: *const IntVersionSet, proto_id: u16, base: x.Reg) u16 {
        if (base == .r12 or proto_id == self.loop_proto) return 0xffff;
        return proto_id;
    }

    fn kindOf(self: *const IntVersionSet, proto_id: u16, base: x.Reg, disp: i32) VerKind {
        const cb = self.canonBase(base);
        if (cb != .rbp and cb != .r12) return .none;
        const sc = self.scopeOf(proto_id, base);
        for (self.slots[0..self.len]) |s| {
            if (s.scope == sc and s.base == cb and s.disp == disp) return s.kind;
        }
        return .none;
    }
};

const MultState = struct {
    base: ?u16 = null,
    off: i32 = 0,
    reps: [q.max_rets]q.Rep = @splat(.zero),
    facts: [q.max_rets]q.Fact = @splat(.{}),
    count: u8 = 0,
    min_count: u8 = 0,
    is_dyn: bool = false,
};

const InlineCtx = struct {
    depth: u8,
    frame_base: i32,
    static_env_off: i32,
    has_mem_env: bool,
    caller: *const q.FnPlan,
    caller_call_ins: bc.Instr,
    caller_call_pc: u32,
    caller_frame_base: i32,
    caller_mult_off: i32,
    caller_mult_is_fixed: bool,
    caller_ret_count: u8,
    caller_ret_reps: [q.max_rets]q.Rep,
    done_lbl: L,
    out_mult: *MultState,
    const_i64: [64]?i64 = @splat(null),
};

const FwdSlot = struct { base: x.Reg, disp: i32 };

const Emitter = struct {
    a: *A,
    prog: *q.Program,
    path: []const u8,
    print: rt.Labels,
    l: cli.Labels,
    mem: alloc.Labels,
    compare: L,
    show: L,
    finish: L,
    oom_lbl: L,
    bodies: Bodies = .{},
    faults: fault.FaultTable,
    fn_entry: []L,
    fn_body: []L,
    parses: bool = false,
    missing: bool = false,
    compares: bool = false,
    literals: std.ArrayList(Literal) = .empty,
    literal_bytes: usize = 0,
    cur_pc: usize = 0,
    inline_ctx: ?InlineCtx = null,
    inline_frames: [q.max_inline_depth]fault.InlineFrame = undefined,
    inline_callee_names: [q.max_inline_depth]?[]const u8 = @splat(null),
    inline_frame_len: u8 = 0,
    fn_needed: [cfg.max_protos]bool = @splat(false),
    active_cache: ?LoopRegCache = null,
    active_cache_end_pc: usize = 0,
    active_int_ver: ?IntVersionSet = null,
    bb_rax: ?FwdSlot = null,
    bb_xmm0: ?FwdSlot = null,
    prev_rax: ?FwdSlot = null,
    prev_xmm0: ?FwdSlot = null,

    fn frameBase(e: *const Emitter) i32 {
        return if (e.inline_ctx) |ic| ic.frame_base else 0;
    }

    fn cacheFind(e: *const Emitter, base: x.Reg, disp: i32) ?CacheSlot {
        if (e.active_cache) |*c| return c.find(base, disp);
        return null;
    }

    fn verKindOf(e: *const Emitter, proto_id: u16, base: x.Reg, disp: i32) VerKind {
        if (e.active_int_ver) |*v| return v.kindOf(proto_id, base, disp);
        return .none;
    }

    fn regSlotAddrAt(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32, is_write: bool) ?FwdSlot {
        _ = e;
        const nw = @import("call_closure_webs.zig").no_web;
        const w = if (is_write) f.webs.writeOf(f.meta.proto, pc, reg) else f.webs.readOf(pc, reg);
        if (w != nw) {
            if (f.web_cell[w] != null) return null;
            if (f.proto_id == 0 and f.main_web_off[w] != 0) {
                return .{ .base = .rbp, .disp = f.main_web_off[w] };
            }
            if (f.web_offs[w] != 0) {
                return .{ .base = .rbp, .disp = frame_base + f.web_offs[w] };
            }
        }
        return .{ .base = .rbp, .disp = frame_base + f.reg_offs[reg] };
    }

    fn effSlotRep(e: *const Emitter, proto_id: u16, base: x.Reg, disp: i32, rep: q.Rep) q.Rep {
        if (rep == .tagged and e.verKindOf(proto_id, base, disp) == .exact_int) return .int;
        return rep;
    }

    fn effSlotFact(e: *const Emitter, proto_id: u16, base: x.Reg, disp: i32, rep: q.Rep, fact: q.Fact) q.Fact {
        if (rep == .tagged and e.verKindOf(proto_id, base, disp) == .exact_int) {
            var f2 = fact;
            f2.mask = q.int_mask;
            f2.non_neg = false;
            f2.exact_f64 = null;
            f2.exact_bool = null;
            f2.closures = 0;
            f2.obj_kind = .none;
            f2.obj_id = 0;
            f2.multi_obj = false;
            f2.pos = false;
            f2.special = .none;
            return f2;
        }
        return fact;
    }

    fn effReadRepAt(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32) q.Rep {
        const rep = f.readRep(pc, reg);
        if (rep == .tagged and e.active_int_ver != null) {
            if (e.regSlotAddrAt(f, pc, reg, frame_base, false)) |slot| {
                if (e.verKindOf(f.proto_id, slot.base, slot.disp) == .exact_int) return .int;
            }
        }
        return rep;
    }

    fn effWriteRepAt(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32) q.Rep {
        const rep = f.writeRep(pc, reg);
        if (rep == .tagged and e.active_int_ver != null) {
            if (e.regSlotAddrAt(f, pc, reg, frame_base, true)) |slot| {
                if (e.verKindOf(f.proto_id, slot.base, slot.disp) == .exact_int) return .int;
            }
        }
        return rep;
    }

    fn effReadFactAt(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32) q.Fact {
        const fact = f.readFact(pc, reg);
        if (f.readRep(pc, reg) == .tagged and e.active_int_ver != null) {
            if (e.regSlotAddrAt(f, pc, reg, frame_base, false)) |slot| {
                return e.effSlotFact(f.proto_id, slot.base, slot.disp, .tagged, fact);
            }
        }
        return fact;
    }

    fn effReadVerKindAt(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32) VerKind {
        if (f.readFact(pc, reg).isPureInt()) return .exact_int;
        if (f.readRep(pc, reg) == .tagged and e.active_int_ver != null) {
            if (e.regSlotAddrAt(f, pc, reg, frame_base, false)) |slot| {
                return e.verKindOf(f.proto_id, slot.base, slot.disp);
            }
        }
        return .none;
    }

    fn effReadRep(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16) q.Rep {
        return e.effReadRepAt(f, pc, reg, e.frameBase());
    }

    fn effWriteRep(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16) q.Rep {
        return e.effWriteRepAt(f, pc, reg, e.frameBase());
    }

    fn effReadFact(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16) q.Fact {
        return e.effReadFactAt(f, pc, reg, e.frameBase());
    }

    fn effReadVerKind(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16) VerKind {
        return e.effReadVerKindAt(f, pc, reg, e.frameBase());
    }

    fn literal(e: *Emitter, bytes: []const u8) !L {
        for (e.literals.items) |lit| {
            if (std.mem.eql(u8, lit.bytes, bytes)) return lit.label;
        }
        e.literal_bytes +|= bytes.len;
        if (e.literal_bytes > 2 * 1024 * 1024) return error.OutOfMemory;
        const lbl = try e.a.label();
        try e.literals.append(e.prog.mem, .{ .label = lbl, .bytes = bytes });
        return lbl;
    }

    fn callerEnvCell(f: *const q.FnPlan) u16 {
        if (f.factory_cell != q.no_cell) return f.factory_cell;
        if (f.takes_env) {
            for (f.upvals) |ub| {
                switch (ub) {
                    .cell_field => |cf| return cf.cell_id,
                    else => {},
                }
            }
        }
        return q.no_cell;
    }

    fn faultName(e: *const Emitter, f: *const q.FnPlan) ?[]const u8 {
        if (f.proto_id == 0) return null;
        if (e.inline_frame_len > 0 and std.mem.eql(u8, f.display_name, bc.anonymous_name)) {
            if (e.inline_callee_names[e.inline_frame_len - 1]) |cn| return cn;
        }
        return f.display_name;
    }

    fn activeIoRestoreMask(e: *const Emitter) u8 {
        const cache = e.active_cache orelse return 0;
        var m: u8 = 0;
        for (cache.saved_gp[0..cache.saved_gp_len]) |r| {
            if (r == .r13) m |= 1 else if (r == .r14) m |= 2 else if (r == .r15) m |= 4;
        }
        return m;
    }

    fn buildInlineChain(e: *const Emitter, buf: *[q.max_inline_depth]fault.InlineFrame) []const fault.InlineFrame {
        const n: usize = e.inline_frame_len;
        for (0..n) |i| {
            buf[i] = e.inline_frames[n - 1 - i];
        }
        return buf[0..n];
    }

    fn addFault(e: *Emitter, f: *const q.FnPlan, pc: u32, reg: ?u16, base_msg: []const u8) !L {
        const p = f.meta.proto;
        const line: u32 = if (pc < p.spans.len) p.spans[pc].line else 1;
        const msg = try fault.FaultTable.formatOriginMsg(e.prog.mem, p, pc, reg, base_msg);
        var chain_buf: [q.max_inline_depth]fault.InlineFrame = undefined;
        return try e.faults.add(e.a, msg, line, e.faultName(f), e.buildInlineChain(&chain_buf), e.activeIoRestoreMask());
    }

    fn addSimpleFault(e: *Emitter, f: *const q.FnPlan, pc: u32, raw_msg: []const u8) !L {
        const p = f.meta.proto;
        const line: u32 = if (pc < p.spans.len) p.spans[pc].line else 1;
        var chain_buf: [q.max_inline_depth]fault.InlineFrame = undefined;
        return try e.faults.add(e.a, raw_msg, line, e.faultName(f), e.buildInlineChain(&chain_buf), e.activeIoRestoreMask());
    }

    /// Compute address of register `reg` in function `f` into `dst_reg` (if cell-backed,
    /// loads the cell pointer; otherwise `dst_reg` is `.rbp` with returned offset).
    const RegAddr = struct { base: x.Reg, disp: i32 };

    fn regAddrForWeb(e: *Emitter, f: *const q.FnPlan, reg: u16, web: u32, scratch: x.Reg) !RegAddr {
        const fb = e.frameBase();
        if (web != @import("call_closure_webs.zig").no_web) {
            if (f.web_cell[web]) |rc| {
                const cell = &e.prog.cells[rc.cell_id];
                const fld = cell.fields[rc.field_idx];
                if (cell.loop_idx != cfg.none_loop) {
                    try e.a.movRegMem(scratch, .rbp, fb + f.loop_cell_ptr_off[cell.loop_idx]);
                } else {
                    // Factory cell pointer stored at [rbp + fb - 8]
                    try e.a.movRegMem(scratch, .rbp, fb - 8);
                }
                return .{ .base = scratch, .disp = @intCast(fld.offset) };
            }
            if (f.proto_id == 0 and f.main_web_off[web] != 0) {
                return .{ .base = .rbp, .disp = f.main_web_off[web] };
            }
            if (f.web_offs[web] != 0) {
                return .{ .base = .rbp, .disp = fb + f.web_offs[web] };
            }
        }
        return .{ .base = .rbp, .disp = fb + f.reg_offs[reg] };
    }

    fn callerWriteAddr(e: *Emitter, ic: InlineCtx, dst_reg: u16, scratch: x.Reg) !RegAddr {
        const web = ic.caller.webs.writeOf(ic.caller.meta.proto, ic.caller_call_pc, dst_reg);
        const fb = ic.caller_frame_base;
        if (web != @import("call_closure_webs.zig").no_web) {
            if (ic.caller.web_cell[web]) |rc| {
                const cell = &e.prog.cells[rc.cell_id];
                const fld = cell.fields[rc.field_idx];
                if (cell.loop_idx != cfg.none_loop) {
                    try e.a.movRegMem(scratch, .rbp, fb + ic.caller.loop_cell_ptr_off[cell.loop_idx]);
                } else {
                    try e.a.movRegMem(scratch, .rbp, fb - 8);
                }
                return .{ .base = scratch, .disp = @intCast(fld.offset) };
            }
            if (ic.caller.proto_id == 0 and ic.caller.main_web_off[web] != 0) {
                return .{ .base = .rbp, .disp = ic.caller.main_web_off[web] };
            }
            if (ic.caller.web_offs[web] != 0) {
                return .{ .base = .rbp, .disp = fb + ic.caller.web_offs[web] };
            }
        }
        return .{ .base = .rbp, .disp = fb + ic.caller.reg_offs[dst_reg] };
    }

    fn regAddr(e: *Emitter, f: *const q.FnPlan, reg: u16, scratch: x.Reg) !RegAddr {
        return e.regAddrForWeb(f, reg, f.webs.readOf(e.cur_pc, reg), scratch);
    }

    fn writeAddr(e: *Emitter, f: *const q.FnPlan, reg: u16, scratch: x.Reg) !RegAddr {
        return e.regAddrForWeb(f, reg, f.webs.writeOf(f.meta.proto, e.cur_pc, reg), scratch);
    }

    /// Load register `reg` into canonical tagged `(rax = payload, rdx = tag)`.
    /// Clobbers rax, rdx, r11.
    fn loadTagged(e: *Emitter, f: *const q.FnPlan, reg: u16) !void {
        const fact = e.effReadFact(f, e.cur_pc, reg);
        const rep = e.effReadRep(f, e.cur_pc, reg);
        switch (rep) {
            .zero => {
                if (fact.isPureNil() or fact.isBottom()) {
                    try e.a.xorRegReg(.rax, .rax);
                    try e.a.xorRegReg(.rdx, .rdx);
                } else if (fact.exact) |k| {
                    try e.a.movRegImm64(.rax, k);
                    try e.a.movRegImm32(.rdx, 1);
                } else if (fact.exact_f64) |bits| {
                    try e.a.movRegImm64(.rax, @bitCast(bits));
                    try e.a.movRegImm32(.rdx, 2);
                } else if (fact.exact_bool) |b| {
                    try e.a.movRegImm32(.rax, @intFromBool(b));
                    try e.a.movRegImm32(.rdx, 3);
                } else if (fact.singleClosure()) |cid| {
                    try e.a.movRegImm32(.rax, @as(u32, cid) + 1);
                    try e.a.movRegImm32(.rdx, 4);
                } else if (fact.mask == q.table_mask) {
                    try e.a.xorRegReg(.rax, .rax);
                    try e.a.movRegImm32(.rdx, 5);
                } else {
                    try e.a.xorRegReg(.rax, .rax);
                    try e.a.xorRegReg(.rdx, .rdx);
                }
            },
            .int => {
                const loc = try e.regAddr(f, reg, .r11);
                if (e.cacheFind(loc.base, loc.disp)) |cs| {
                    try e.a.movRegReg(.rax, cs.reg);
                } else {
                    try e.a.movRegMem(.rax, loc.base, loc.disp);
                }
                try e.a.movRegImm32(.rdx, 1);
            },
            .float => {
                const loc = try e.regAddr(f, reg, .r11);
                if (e.cacheFind(loc.base, loc.disp)) |cs| {
                    try e.a.movqRegXmm(.rax, cs.reg);
                } else {
                    try e.a.movRegMem(.rax, loc.base, loc.disp);
                }
                try e.a.movRegImm32(.rdx, 2);
            },
            .boolean => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.movRegImm32(.rdx, 3);
            },
            .closure_tag => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.xorRegReg(.rdx, .rdx);
                try e.a.movRegImm32(.r11, 4);
                try e.a.cmpRegImm32(.rax, 0);
                try e.a.cmovccRegReg(.ne, .rdx, .r11);
            },
            .closure_dyn => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.movRegMem(.r11, loc.base, loc.disp + 8);
                try e.a.shlRegImm8(.r11, 8);
                try e.a.orRegReg(.rax, .r11);
                try e.a.xorRegReg(.rdx, .rdx);
                try e.a.movRegImm32(.r11, 4);
                try e.a.cmpRegImm32(.rax, 0);
                try e.a.cmovccRegReg(.ne, .rdx, .r11);
            },
            .ptr => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.movRegImm32(.rdx, 5);
            },
            .tagged => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.movRegMem(.rdx, loc.base, loc.disp + 8);
            },
        }
    }

    /// Load register `reg` as raw 64-bit word0 (and word1 into `dst1` if 16-byte) into `dst0`.
    fn loadRaw(e: *Emitter, f: *const q.FnPlan, reg: u16, dst0: x.Reg, dst1: ?x.Reg) !void {
        const fact = e.effReadFact(f, e.cur_pc, reg);
        const rep = e.effReadRep(f, e.cur_pc, reg);
        switch (rep) {
            .zero => {
                if (fact.exact) |k| {
                    try e.a.movRegImm64(dst0, k);
                } else if (fact.exact_f64) |bits| {
                    try e.a.movRegImm64(dst0, @bitCast(bits));
                } else if (fact.exact_bool) |b| {
                    try e.a.movRegImm32(dst0, @intFromBool(b));
                } else if (fact.singleClosure()) |cid| {
                    try e.a.movRegImm32(dst0, @as(u32, cid) + 1);
                } else {
                    try e.a.xorRegReg(dst0, dst0);
                }
                if (dst1) |d1| try e.a.xorRegReg(d1, d1);
            },
            .int, .float, .boolean, .closure_tag, .ptr => {
                const loc = try e.regAddr(f, reg, .r11);
                if (e.cacheFind(loc.base, loc.disp)) |cs| {
                    if (cs.is_float) {
                        try e.a.movqRegXmm(dst0, cs.reg);
                    } else if (dst0 != cs.reg) {
                        try e.a.movRegReg(dst0, cs.reg);
                    }
                } else {
                    try e.a.movRegMem(dst0, loc.base, loc.disp);
                }
                if (dst1) |d1| try e.a.xorRegReg(d1, d1);
            },
            .closure_dyn, .tagged => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(dst0, loc.base, loc.disp);
                if (dst1) |d1| try e.a.movRegMem(d1, loc.base, loc.disp + 8);
            },
        }
    }

    /// Store `(src0, src1_or_tag)` of `src_rep` into register `reg` (using `f.writeRep(e.cur_pc, reg)`).
    /// Clobbers r11.
    fn storeVal(e: *Emitter, f: *const q.FnPlan, reg: u16, src_rep: q.Rep, src0: x.Reg, src1: ?x.Reg) !void {
        const dst_rep = e.effWriteRep(f, e.cur_pc, reg);
        if (dst_rep == .zero) return;
        const loc = try e.writeAddr(f, reg, .r11);
        switch (dst_rep) {
            .zero => {},
            .int, .float, .boolean, .closure_tag, .ptr => {
                if (e.cacheFind(loc.base, loc.disp)) |cs| {
                    if (cs.is_float) {
                        try e.a.movqXmmReg(cs.reg, src0);
                    } else if (cs.reg != src0) {
                        try e.a.movRegReg(cs.reg, src0);
                    }
                } else {
                    try e.a.movMemReg(loc.base, loc.disp, src0);
                }
                if (dst_rep == .int and src0 == .rax and (loc.base == .rbp or loc.base == .r12)) {
                    e.bb_rax = .{ .base = loc.base, .disp = loc.disp };
                }
            },
            .closure_dyn => {
                try e.a.movMemReg(loc.base, loc.disp, src0);
                if (src_rep == .closure_dyn) {
                    try e.a.movMemReg(loc.base, loc.disp + 8, src1.?);
                } else {
                    try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                }
            },
            .tagged => {
                try e.a.movMemReg(loc.base, loc.disp, src0);
                switch (src_rep) {
                    .tagged => try e.a.movMemReg(loc.base, loc.disp + 8, src1.?),
                    .int => try e.a.movMemImm32(loc.base, loc.disp + 8, 1),
                    .float => try e.a.movMemImm32(loc.base, loc.disp + 8, 2),
                    .boolean => try e.a.movMemImm32(loc.base, loc.disp + 8, 3),
                    .closure_tag => {
                        const is_zero = try e.a.label();
                        const done = try e.a.label();
                        try e.a.cmpRegImm32(src0, 0);
                        try e.a.jcc(.e, is_zero);
                        try e.a.movMemImm32(loc.base, loc.disp + 8, 4);
                        try e.a.jmp(done);
                        a_bind(e.a, is_zero);
                        try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                        a_bind(e.a, done);
                    },
                    .closure_dyn => {
                        const is_zero = try e.a.label();
                        const done = try e.a.label();
                        try e.a.cmpRegImm32(src0, 0);
                        try e.a.jcc(.e, is_zero);
                        try e.a.movRegReg(.r10, src1.?);
                        try e.a.shlRegImm8(.r10, 8);
                        try e.a.orRegReg(.r10, src0);
                        try e.a.movMemReg(loc.base, loc.disp, .r10);
                        try e.a.movMemImm32(loc.base, loc.disp + 8, 4);
                        try e.a.jmp(done);
                        a_bind(e.a, is_zero);
                        try e.a.movMemImm32(loc.base, loc.disp, 0);
                        try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                        a_bind(e.a, done);
                    },
                    .ptr => try e.a.movMemImm32(loc.base, loc.disp + 8, 5),
                    .zero => try e.a.movMemImm32(loc.base, loc.disp + 8, 0),
                }
            },
        }
    }

    fn storeZeroSlot(e: *Emitter, base: x.Reg, disp: i32, dst_rep: q.Rep) !void {
        if (dst_rep == .zero) return;
        if (e.cacheFind(base, disp)) |cs| {
            if (cs.is_float) {
                try e.a.xorpsRegReg(cs.reg, cs.reg);
            } else {
                try e.a.xorRegReg(cs.reg, cs.reg);
            }
            return;
        }
        try e.a.movMemImm32(base, disp, 0);
        if (dst_rep == .tagged or dst_rep == .closure_dyn) {
            try e.a.movMemImm32(base, disp + 8, 0);
        }
    }

    fn storeNil(e: *Emitter, f: *const q.FnPlan, reg: u16) !void {
        const dst_rep = e.effWriteRep(f, e.cur_pc, reg);
        if (dst_rep == .zero) return;
        const loc = try e.writeAddr(f, reg, .r11);
        try e.storeZeroSlot(loc.base, loc.disp, dst_rep);
    }

    /// Copy value from `(src_base + src_disp)` of `src_rep` into `(dst_base + dst_disp)` of `dst_rep`.
    /// Clobbers rax, rdx, rcx. Respects active LoopRegCache for both source and destination!
    fn copySlot(
        e: *Emitter,
        dst_base: x.Reg,
        dst_disp: i32,
        dst_rep_in: q.Rep,
        src_base: x.Reg,
        src_disp: i32,
        src_rep_in: q.Rep,
        src_fact_in: q.Fact,
    ) !void {
        const dst_rep = if (dst_base == .r12) e.effSlotRep(0, dst_base, dst_disp, dst_rep_in) else dst_rep_in;
        const src_rep = if (src_base == .r12) e.effSlotRep(0, src_base, src_disp, src_rep_in) else src_rep_in;
        const src_fact = if (src_base == .r12) e.effSlotFact(0, src_base, src_disp, src_rep_in, src_fact_in) else src_fact_in;
        if (dst_rep == .zero) return;
        if (dst_base == src_base and dst_disp == src_disp and dst_rep == src_rep) return;
        const d_cache = e.cacheFind(dst_base, dst_disp);
        if (src_rep == .zero) {
            if (d_cache) |dc| {
                if (dc.is_float) {
                    if (src_fact.exact_f64) |bits| {
                        try e.a.movRegImm64(.rax, @bitCast(bits));
                        try e.a.movqXmmReg(dc.reg, .rax);
                    } else {
                        try e.a.xorpsRegReg(dc.reg, dc.reg);
                    }
                } else {
                    if (src_fact.exact) |k| {
                        try e.a.movRegImm64(dc.reg, k);
                    } else {
                        try e.a.xorRegReg(dc.reg, dc.reg);
                    }
                }
                return;
            }
            if (src_fact.exact) |k| {
                try e.a.movRegImm64(.rax, k);
                try e.a.movMemReg(dst_base, dst_disp, .rax);
                if (dst_rep == .tagged) try e.a.movMemImm32(dst_base, dst_disp + 8, 1);
            } else if (src_fact.exact_f64) |bits| {
                try e.a.movRegImm64(.rax, @bitCast(bits));
                try e.a.movMemReg(dst_base, dst_disp, .rax);
                if (dst_rep == .tagged) try e.a.movMemImm32(dst_base, dst_disp + 8, 2);
            } else if (src_fact.exact_bool) |b| {
                try e.a.movMemImm32(dst_base, dst_disp, @intFromBool(b));
                if (dst_rep == .tagged) try e.a.movMemImm32(dst_base, dst_disp + 8, 3);
            } else if (src_fact.singleClosure()) |cid| {
                try e.a.movMemImm32(dst_base, dst_disp, @as(i32, cid) + 1);
                if (dst_rep == .tagged) try e.a.movMemImm32(dst_base, dst_disp + 8, 4);
                if (dst_rep == .closure_dyn) try e.a.movMemImm32(dst_base, dst_disp + 8, 0);
            } else {
                try e.a.movMemImm32(dst_base, dst_disp, 0);
                if (dst_rep == .tagged or dst_rep == .closure_dyn) try e.a.movMemImm32(dst_base, dst_disp + 8, 0);
            }
            return;
        }
        const s_cache = e.cacheFind(src_base, src_disp);
        if (s_cache != null or d_cache != null) {
            if (s_cache) |sc| {
                if (d_cache) |dc| {
                    if (sc.is_float and dc.is_float) {
                        if (dc.reg != sc.reg) try e.a.movapsRegReg(dc.reg, sc.reg);
                    } else if (!sc.is_float and !dc.is_float) {
                        if (dc.reg != sc.reg) try e.a.movRegReg(dc.reg, sc.reg);
                    } else if (sc.is_float) {
                        try e.a.movqRegXmm(dc.reg, sc.reg);
                    } else {
                        try e.a.movqXmmReg(dc.reg, sc.reg);
                    }
                    return;
                }
                // Cached src -> memory dst
                if (sc.is_float) {
                    try e.a.movsdMemReg(dst_base, dst_disp, sc.reg);
                    if (dst_rep == .tagged) try e.a.movMemImm32(dst_base, dst_disp + 8, 2);
                } else {
                    try e.a.movMemReg(dst_base, dst_disp, sc.reg);
                    if (dst_rep == .tagged) try e.a.movMemImm32(dst_base, dst_disp + 8, 1);
                }
                return;
            }
            // Memory src -> cached dst
            const dc = d_cache.?;
            if (dc.is_float) {
                try e.a.movsdRegMem(dc.reg, src_base, src_disp);
            } else {
                try e.a.movRegMem(dc.reg, src_base, src_disp);
            }
            return;
        }
        if (dst_rep == .float and src_rep == .float) {
            try e.a.movsdRegMem(x.xmm0, src_base, src_disp);
            try e.a.movsdMemReg(dst_base, dst_disp, x.xmm0);
            return;
        }
        try e.a.movRegMem(.rax, src_base, src_disp);
        try e.a.movMemReg(dst_base, dst_disp, .rax);
        switch (dst_rep) {
            .zero, .int, .float, .boolean, .closure_tag, .ptr => {},
            .closure_dyn => {
                if (src_rep == .closure_dyn) {
                    try e.a.movRegMem(.rdx, src_base, src_disp + 8);
                    try e.a.movMemReg(dst_base, dst_disp + 8, .rdx);
                } else if (src_rep == .tagged) {
                    // Unpack `(slab_idx << 8) | (cid + 1)` from tagged closure payload (0 if nil).
                    try e.a.movRegMem(.rdx, src_base, src_disp + 8);
                    const is_cl = try e.a.label();
                    const done = try e.a.label();
                    try e.a.cmpRegImm32(.rdx, 4);
                    try e.a.jcc(.e, is_cl);
                    try e.a.movMemImm32(dst_base, dst_disp, 0);
                    try e.a.movMemImm32(dst_base, dst_disp + 8, 0);
                    try e.a.jmp(done);
                    a_bind(e.a, is_cl);
                    try e.a.movRegReg(.rdx, .rax);
                    try e.a.shrRegImm8(.rdx, 8);
                    try e.a.andRegImm32(.rax, 0xff);
                    try e.a.movMemReg(dst_base, dst_disp, .rax);
                    try e.a.movMemReg(dst_base, dst_disp + 8, .rdx);
                    a_bind(e.a, done);
                } else {
                    try e.a.movMemImm32(dst_base, dst_disp + 8, 0);
                }
            },
            .tagged => {
                switch (src_rep) {
                    .tagged => {
                        try e.a.movRegMem(.rdx, src_base, src_disp + 8);
                        try e.a.movMemReg(dst_base, dst_disp + 8, .rdx);
                    },
                    .int => try e.a.movMemImm32(dst_base, dst_disp + 8, 1),
                    .float => try e.a.movMemImm32(dst_base, dst_disp + 8, 2),
                    .boolean => try e.a.movMemImm32(dst_base, dst_disp + 8, 3),
                    .closure_tag => {
                        try e.a.xorRegReg(.rdx, .rdx);
                        try e.a.movRegImm32(.rcx, 4);
                        try e.a.cmpRegImm32(.rax, 0);
                        try e.a.cmovccRegReg(.ne, .rdx, .rcx);
                        try e.a.movMemReg(dst_base, dst_disp + 8, .rdx);
                    },
                    .closure_dyn => {
                        try e.a.movRegMem(.rdx, src_base, src_disp + 8);
                        try e.a.shlRegImm8(.rdx, 8);
                        try e.a.orRegReg(.rax, .rdx);
                        try e.a.movMemReg(dst_base, dst_disp, .rax);
                        try e.a.xorRegReg(.rdx, .rdx);
                        try e.a.movRegImm32(.rcx, 4);
                        try e.a.cmpRegImm32(.rax, 0);
                        try e.a.cmovccRegReg(.ne, .rdx, .rcx);
                        try e.a.movMemReg(dst_base, dst_disp + 8, .rdx);
                    },
                    .ptr => try e.a.movMemImm32(dst_base, dst_disp + 8, 5),
                    .zero => unreachable,
                }
            },
        }
    }

    /// Emit truthiness test for `reg`: sets ZF=1 if FALSY (`nil` or `false`), ZF=0 if TRUTHY!
    /// Clobbers rax, rdx, r11.
    fn emitTruthTest(e: *Emitter, f: *const q.FnPlan, reg: u16) !void {
        const fact = e.effReadFact(f, e.cur_pc, reg);
        const rep = e.effReadRep(f, e.cur_pc, reg);
        switch (rep) {
            .zero => {
                if (fact.isPureNil() or fact.isBottom()) {
                    try e.a.xorRegReg(.rax, .rax);
                    try e.a.cmpRegImm32(.rax, 0);
                } else if (fact.exact_bool) |b| {
                    try e.a.movRegImm32(.rax, @intFromBool(b));
                    try e.a.cmpRegImm32(.rax, 0);
                } else {
                    try e.a.movRegImm32(.rax, 1);
                    try e.a.cmpRegImm32(.rax, 0);
                }
            },
            .int, .float, .ptr => {
                // Numbers (including 0 and NaN) and tables are ALWAYS truthy in Lua!
                try e.a.movRegImm32(.rax, 1);
                try e.a.cmpRegImm32(.rax, 0);
            },
            .boolean, .closure_tag, .closure_dyn => {
                // For boolean: 0=false, 1=true. For closure_tag/dyn: 0=nil, >0=closure (truthy).
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.cmpRegImm32(.rax, 0);
            },
            .tagged => {
                const loc = try e.regAddr(f, reg, .r11);
                const ready = try e.a.label();
                try e.a.movRegMem(.rax, loc.base, loc.disp + 8); // tag
                try e.a.cmpRegImm32(.rax, 3); // boolean?
                try e.a.jcc(.ne, ready);
                try e.a.movRegMem(.rax, loc.base, loc.disp); // bool payload (0/1)
                a_bind(e.a, ready);
                try e.a.cmpRegImm32(.rax, 0);
            },
        }
    }

    /// Emit `nil` test for `reg`: sets ZF=1 if NIL, ZF=0 if NOT NIL!
    fn emitNilTest(e: *Emitter, f: *const q.FnPlan, reg: u16) !void {
        const fact = e.effReadFact(f, e.cur_pc, reg);
        const rep = e.effReadRep(f, e.cur_pc, reg);
        switch (rep) {
            .zero => {
                try e.a.movRegImm32(.rax, if (fact.isPureNil() or fact.isBottom()) 0 else 1);
                try e.a.cmpRegImm32(.rax, 0);
            },
            .int, .float, .boolean, .ptr => {
                try e.a.movRegImm32(.rax, 1);
                try e.a.cmpRegImm32(.rax, 0);
            },
            .closure_tag, .closure_dyn => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.cmpRegImm32(.rax, 0);
            },
            .tagged => {
                const loc = try e.regAddr(f, reg, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp + 8);
                try e.a.cmpRegImm32(.rax, 0);
            },
        }
    }

    /// Emit one `FnPlan` body (either main chunk `proto_id == 0`, or a nested function).
    fn emitFunction(e: *Emitter, f: *const q.FnPlan) !void {
        const p = f.meta.proto;

        // Pre-compute ABI slots for this function's own params & returns.
        var param_abi: [q.max_params]AbiSlot = undefined;
        var ret_abi: [q.max_rets]AbiSlot = undefined;
        const is_main = (f.proto_id == 0);

        if (!is_main) {
            const has_hidden_rdi = f.takes_env or f.takes_out_cell;
            assignArgAbi(has_hidden_rdi, f.param_reps[0..p.num_params], param_abi[0..p.num_params], e.prog.ret_spill_off);
            assignRetAbi(f.ret_reps[0..f.max_rets_seen], ret_abi[0..f.max_rets_seen], e.prog.ret_spill_off);

            // Entry prologue (shared across SCC members via equalized `f.frame_size`!)
            e.a.bind(e.fn_entry[f.proto_id]);
            try e.a.push(.rbp);
            try e.a.movRegReg(.rbp, .rsp);
            if (f.frame_size > 0) {
                try e.a.subRegImm32(.rsp, f.frame_size);
            }

            // Body entry label (target of O(1)-stack SCC tail-call `jmp`s!)
            e.a.bind(e.fn_body[f.proto_id]);

            // Save incoming `env_ptr` / `out_cell_ptr`, or allocate slab cell if slab factory.
            if (f.takes_env or f.takes_out_cell) {
                try e.a.movMemReg(.rbp, -8, .rdi);
            } else if (f.factory_cell != q.no_cell and e.prog.cells[f.factory_cell].is_slab) {
                // Save argument registers across slab allocation!
                try e.emitAllocFactorySlabCell(f, f.factory_cell, param_abi[0..p.num_params]);
            }

            // Store incoming arguments into local parameter registers (or cell fields).
            for (0..p.num_params) |pi| {
                const s = param_abi[pi];
                const src_rep = f.param_reps[pi];
                const pw = f.webs.param_web[pi];
                const dst_rep: q.Rep = if (pw != @import("call_closure_webs.zig").no_web) f.web_reps[pw] else .zero;
                const cell_ref = if (pw != @import("call_closure_webs.zig").no_web) f.web_cell[pw] else null;
                const in_cell = (cell_ref != null);
                if (dst_rep == .zero and !in_cell) continue;
                const loc = try e.regAddrForWeb(f, @intCast(pi), pw, .r11);
                const actual_dst: q.Rep = if (cell_ref) |rc| e.prog.cells[rc.cell_id].fields[rc.field_idx].rep else dst_rep;
                if (actual_dst == .zero) continue;
                switch (s.w0) {
                    .none => try e.a.movMemImm32(loc.base, loc.disp, 0),
                    .gp => |r| try e.a.movMemReg(loc.base, loc.disp, r),
                    .xmm => |xr| try e.a.movsdMemReg(loc.base, loc.disp, xr),
                    .spill => |off| {
                        try e.a.movRegMem(.r10, .r12, off);
                        try e.a.movMemReg(loc.base, loc.disp, .r10);
                    },
                }
                if (actual_dst == .tagged or actual_dst == .closure_dyn) {
                    switch (s.w1) {
                        .none => {
                            const tag_imm: i32 = if (actual_dst == .closure_dyn) 0 else switch (src_rep) {
                                .int => 1,
                                .float => 2,
                                .boolean => 3,
                                .closure_tag, .closure_dyn => 4,
                                .ptr => 5,
                                else => 0,
                            };
                            if (actual_dst == .tagged and (src_rep == .closure_tag or src_rep == .closure_dyn)) {
                                const is_nil = try e.a.label();
                                const done = try e.a.label();
                                try e.a.cmpQwordMemImm32(loc.base, loc.disp, 0);
                                try e.a.jcc(.e, is_nil);
                                try e.a.movMemImm32(loc.base, loc.disp + 8, 4);
                                try e.a.jmp(done);
                                a_bind(e.a, is_nil);
                                try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                                a_bind(e.a, done);
                            } else {
                                try e.a.movMemImm32(loc.base, loc.disp + 8, tag_imm);
                            }
                        },
                        .gp => |r| try e.a.movMemReg(loc.base, loc.disp + 8, r),
                        .xmm => unreachable,
                        .spill => |off| {
                            try e.a.movRegMem(.r10, .r12, off);
                            try e.a.movMemReg(loc.base, loc.disp + 8, .r10);
                        },
                    }
                }
            }
        }

        try e.emitBody(f, ret_abi[0..f.max_rets_seen]);
    }

    fn regStackSlot(e: *const Emitter, f: *const q.FnPlan, pc: usize, reg: u16) ?FwdSlot {
        const nw = @import("call_closure_webs.zig").no_web;
        const w = f.webs.readOf(pc, reg);
        if (w != nw) {
            if (f.web_cell[w] != null) return null;
            if (f.proto_id == 0 and f.main_web_off[w] != 0) {
                return .{ .base = .r12, .disp = f.main_web_off[w] };
            }
            if (f.web_offs[w] != 0) {
                return .{ .base = .rbp, .disp = e.frameBase() + f.web_offs[w] };
            }
        }
        return .{ .base = .rbp, .disp = e.frameBase() + f.reg_offs[reg] };
    }

    fn slotEq(a_opt: ?FwdSlot, b_opt: ?FwdSlot) bool {
        const a = a_opt orelse return false;
        const b = b_opt orelse return false;
        return a.base == b.base and a.disp == b.disp;
    }

    fn findStaticFactoryConst(e: *const Emitter, static_env_off: i32, cell_id: u16, field_idx: u8) ?i64 {
        if (static_env_off == 0) return null;
        for (e.prog.factory_sites[0..e.prog.factory_site_count]) |fs| {
            if (fs.static_off == static_env_off and e.prog.fns[fs.factory_proto].factory_cell == cell_id) {
                return fs.const_i64[field_idx];
            }
        }
        return null;
    }

    fn emitBody(e: *Emitter, f: *const q.FnPlan, ret_abi: []const AbiSlot) anyerror!void {
        const p = f.meta.proto;
        const pc_labels = try e.prog.mem.alloc(L, p.code.len + 1);
        for (pc_labels) |*lbl| lbl.* = try e.a.label();
        const is_target = try e.prog.mem.alloc(bool, p.code.len + 1);
        @memset(is_target, false);
        for (p.code, 0..) |cins, cpc| {
            switch (cins.op) {
                .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .for_prep, .for_loop => {
                    const t = cfg.jumpTarget(cins, cpc);
                    if (t < is_target.len) is_target[t] = true;
                },
                else => {},
            }
        }
        e.bb_rax = null;
        e.bb_xmm0 = null;

        // Track last multret call for `ret a, all_results`, `call base, all_results, c`, and `set_list`.
        var last_mult = MultState{};

        if (p.code.len > 0) {
            try e.emitRange(f, 0, p.code.len - 1, pc_labels, is_target, &last_mult, ret_abi);
        }
        e.a.bind(pc_labels[p.code.len]);
    }

    fn emitRange(
        e: *Emitter,
        f: *const q.FnPlan,
        start_pc: usize,
        end_pc: usize,
        pc_labels: []const L,
        is_target: []const bool,
        last_mult: *MultState,
        ret_abi: []const AbiSlot,
    ) anyerror!void {
        const p = f.meta.proto;
        const is_main = (f.proto_id == 0 and e.inline_ctx == null);

        var pc: usize = start_pc;
        while (pc <= end_pc) : (pc += 1) {
            e.cur_pc = pc;
            e.a.bind(pc_labels[pc]);
            if (!p.dom.reachable(@intCast(pc))) {
                e.bb_rax = null;
                e.bb_xmm0 = null;
                continue;
            }
            if (is_target[pc]) {
                e.bb_rax = null;
                e.bb_xmm0 = null;
                if (e.inline_ctx) |*ic| @memset(&ic.const_i64, null);
            }

            // If this pc is `body_start` of a loop that owns a `CellSlab`, acquire the iteration's cell slot!
            for (f.meta.loops, 0..) |lp, li| {
                if (lp.body_start == pc and f.loop_cell[li] != q.no_cell) {
                    e.bb_rax = null;
                    e.bb_xmm0 = null;
                }
            }
            for (f.meta.loops, 0..) |lp, li| {
                if (lp.body_start == pc and f.loop_cell[li] != q.no_cell) {
                    const lcid = f.loop_cell[li];
                    try e.emitAcquireLoopCell(f, @intCast(li), lcid);
                    // If this numeric `for` loop's external loop var `R[base+3]` is captured into
                    // this loop's CellSlab, initialize the fresh cell's field from `R[base]` now
                    // (never in `for_prep`/`for_loop`, which would hit NULL or overwrite the prior cell!).
                    if (lp.kind == .for_num) {
                        const ext_reg = lp.for_base + 3;
                        const ext_w = f.webs.readOf(lp.body_start, ext_reg);
                        if (ext_w != @import("call_closure_webs.zig").no_web) {
                            if (f.web_cell[ext_w]) |rc| {
                                if (rc.cell_id == lcid) {
                                    const fld = e.prog.cells[lcid].fields[rc.field_idx];
                                    try e.a.movRegMem(.rax, .rbp, f.reg_offs[lp.for_base]);
                                    try e.a.movRegMem(.r11, .rbp, f.loop_cell_ptr_off[li]);
                                    try e.a.movMemReg(.r11, @intCast(fld.offset), .rax);
                                    if (fld.rep == .tagged) {
                                        try e.a.movMemImm32(.r11, @intCast(fld.offset + 8), 1);
                                    }
                                }
                            }
                        }
                    }
                }
            }
            // If this pc is `header_pc` of a `while`/`repeat` loop with hoisted recips, precompute them.
            for (f.meta.loops, 0..) |lp, li| {
                if (lp.kind != .for_num and lp.header_pc == pc) {
                    e.bb_rax = null;
                    e.bb_xmm0 = null;
                    try e.emitLoopRecipPreheader(f, @intCast(li));
                }
            }

            e.prev_rax = e.bb_rax;
            e.prev_xmm0 = e.bb_xmm0;
            e.bb_rax = null;
            e.bb_xmm0 = null;

            const ins = p.code[pc];
            if (e.inline_ctx) |*ic| {
                switch (ins.op) {
                    .move => {
                        const sv: ?i64 = if (ins.b < ic.const_i64.len) ic.const_i64[ins.b] else null;
                        if (ins.a < ic.const_i64.len) ic.const_i64[ins.a] = sv;
                    },
                    .load_int => {
                        if (ins.a < ic.const_i64.len) ic.const_i64[ins.a] = ins.aux;
                    },
                    .load_const => {
                        const v = p.constants[ins.b];
                        if (ins.a < ic.const_i64.len) ic.const_i64[ins.a] = if (v.isInt()) v.asInt() else null;
                    },
                    .get_upval => {
                        if (ins.a < ic.const_i64.len) ic.const_i64[ins.a] = null;
                    },
                    .call, .for_prep, .for_loop => {
                        @memset(&ic.const_i64, null);
                    },
                    .set_upval, .set_field, .set_index, .set_list, .close_upvalues, .loop, .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .ret => {},
                    else => {
                        if (ins.a < ic.const_i64.len) ic.const_i64[ins.a] = null;
                    },
                }
            }
            switch (ins.op) {
                .load_nil => try e.storeNil(f, ins.a),
                .load_bool => {
                    try e.a.movRegImm32(.rax, if (ins.b != 0) 1 else 0);
                    try e.storeVal(f, ins.a, .boolean, .rax, null);
                },
                .load_int => {
                    try e.a.movRegImm64(.rax, ins.aux);
                    try e.storeVal(f, ins.a, .int, .rax, null);
                },
                .load_const => {
                    const v = p.constants[ins.b];
                    if (v.isNil()) {
                        try e.storeNil(f, ins.a);
                    } else if (v.isBool()) {
                        try e.a.movRegImm32(.rax, @intFromBool(v.asBool()));
                        try e.storeVal(f, ins.a, .boolean, .rax, null);
                    } else if (v.isInt()) {
                        try e.a.movRegImm64(.rax, v.asInt());
                        try e.storeVal(f, ins.a, .int, .rax, null);
                    } else if (v.isFloat()) {
                        try e.a.movRegImm64(.rax, @bitCast(v.asFloat()));
                        try e.storeVal(f, ins.a, .float, .rax, null);
                    }
                    // String constants have rep == .zero (carried statically in Fact.text).
                },
                .move => {
                    if (q.isTruthyOrDefaultMove(p, pc)) {
                        const is_truthy = (p.code[pc + 1].op == .jmp_if_true);
                        const sf = e.effReadFact(f, pc, ins.b);
                        const always_take = if (is_truthy)
                            (!sf.isBottom() and (sf.mask & (q.nil_mask | q.bool_mask)) == 0)
                        else
                            (!sf.isBottom() and (sf.mask & q.nil_mask) == 0);
                        const never_take = (sf.mask == q.nil_mask);
                        if (always_take) {
                            const dst_rep = e.effWriteRep(f, pc, ins.a);
                            if (dst_rep != .zero) {
                                const s_loc = try e.regAddr(f, ins.b, .r10);
                                const d_loc = try e.writeAddr(f, ins.a, .r11);
                                try e.copySlot(d_loc.base, d_loc.disp, dst_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, ins.b), sf);
                            }
                            try e.a.jmp(pc_labels[pc + 3]);
                        } else if (never_take) {
                            try e.a.jmp(pc_labels[pc + 2]);
                        } else {
                            if (is_truthy) {
                                try e.emitTruthTest(f, ins.b);
                            } else {
                                try e.emitNilTest(f, ins.b);
                            }
                            try e.a.jcc(.e, pc_labels[pc + 2]);
                            const dst_rep = e.effWriteRep(f, pc, ins.a);
                            if (dst_rep != .zero) {
                                const s_loc = try e.regAddr(f, ins.b, .r10);
                                const d_loc = try e.writeAddr(f, ins.a, .r11);
                                try e.copySlot(d_loc.base, d_loc.disp, dst_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, ins.b), sf);
                            }
                            try e.a.jmp(pc_labels[pc + 3]);
                        }
                        pc += 1;
                    } else {
                        const dst_rep = e.effWriteRep(f, pc, ins.a);
                        if (dst_rep != .zero) {
                            const s_loc = try e.regAddr(f, ins.b, .r10);
                            const d_loc = try e.writeAddr(f, ins.a, .r11);
                            try e.copySlot(d_loc.base, d_loc.disp, dst_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, ins.b), e.effReadFact(f, pc, ins.b));
                        }
                    }
                },
                .get_global => {}, // Special builtins have rep == .zero
                .new_table => {
                    const tid = e.prog.findTable(f.proto_id, @intCast(pc)) orelse return error.Outside;
                    const ts = &e.prog.tables[tid];
                    if (ts.kind == .record) {
                        if (ts.escapes and ts.escape_is_slab) {
                            // Allocate 1 record slot from slab `ts.main_desc_off`
                            try e.emitAllocRecordSlab(ts);
                            try e.storeVal(f, ins.a, .ptr, .rax, null);
                        } else if (ts.rec_bytes > 0) {
                            // Stack-allocated record in owner's frame
                            try e.a.movRegReg(.rax, .rbp);
                            try e.a.addRegImm32(.rax, ts.slot_off);
                            // Zero-initialize all record fields cleanly (optional/nil fields start as 0!)
                            var zoff: i32 = 0;
                            while (zoff < ts.rec_bytes) : (zoff += 8) {
                                try e.a.movMemImm32(.rax, zoff, 0);
                            }
                            try e.storeVal(f, ins.a, .ptr, .rax, null);
                        }
                    } else if (ts.kind == .prim_array or ts.kind == .record_array or (ts.kind == .closure_array and ts.direct_slab == q.no_cell)) {
                        // Store pointer to ArrayDesc in main frame
                        try e.a.movRegReg(.rax, .r12);
                        try e.a.addRegImm32(.rax, ts.slot_off);
                        try e.storeVal(f, ins.a, .ptr, .rax, null);
                    } else if (ts.kind == .closure_array and ts.direct_slab != q.no_cell) {
                        // Direct-slab closure array: store pointer to the slab's ArrayDesc!
                        const cell = &e.prog.cells[ts.direct_slab];
                        try e.a.movRegReg(.rax, .r12);
                        try e.a.addRegImm32(.rax, cell.main_off);
                        try e.storeVal(f, ins.a, .ptr, .rax, null);
                    } else if (ts.kind == .slot_tuple and ts.escapes and ts.escape_is_slab) {
                        try e.emitAllocRecordSlab(ts);
                        try e.storeVal(f, ins.a, .ptr, .rax, null);
                    } else if (ts.kind == .slot_tuple) {
                        try e.a.movRegReg(.rax, .rbp);
                        try e.a.addRegImm32(.rax, ts.slot_off);
                        try e.storeVal(f, ins.a, .ptr, .rax, null);
                    }
                },
                .set_list => {
                    const tf = f.readFact(pc, ins.c);
                    const ts = &e.prog.tables[tf.obj_id];
                    var fixed_cnt: usize = ins.b;
                    var mult_cnt: usize = 0;
                    if (ins.b == bc.all_results) {
                        const mb = last_mult.base orelse return error.Outside;
                        fixed_cnt = mb - ins.a;
                        mult_cnt = last_mult.count;
                    }
                    const cnt: usize = fixed_cnt + mult_cnt;
                    if (ts.kind == .slot_tuple) {
                        if (ts.escapes and ts.escape_is_slab) {
                            try e.loadRaw(f, ins.c, .r9, null);
                            for (0..fixed_cnt) |j| {
                                const sr: u16 = ins.a + @as(u16, @intCast(j));
                                const s_loc = try e.regAddr(f, sr, .r10);
                                const dst_disp: i32 = @intCast(j * ts.elem_stride);
                                try e.copySlot(.r9, dst_disp, ts.elem_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, sr), e.effReadFact(f, pc, sr));
                            }
                            for (0..mult_cnt) |mk| {
                                const dst_disp: i32 = @intCast((fixed_cnt + mk) * ts.elem_stride);
                                try e.copySlot(.r9, dst_disp, ts.elem_rep, .rbp, e.frameBase() + last_mult.off + @as(i32, @intCast(mk)) * 16, last_mult.reps[mk], last_mult.facts[mk]);
                            }
                        } else {
                            for (0..fixed_cnt) |j| {
                                const sr: u16 = ins.a + @as(u16, @intCast(j));
                                const s_loc = try e.regAddr(f, sr, .r10);
                                const dst_disp = ts.slot_off + @as(i32, @intCast(j)) * @as(i32, ts.elem_stride);
                                try e.copySlot(.rbp, dst_disp, ts.elem_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, sr), e.effReadFact(f, pc, sr));
                            }
                            for (0..mult_cnt) |mk| {
                                const dst_disp = ts.slot_off + @as(i32, @intCast(fixed_cnt + mk)) * @as(i32, ts.elem_stride);
                                try e.copySlot(.rbp, dst_disp, ts.elem_rep, .rbp, e.frameBase() + last_mult.off + @as(i32, @intCast(mk)) * 16, last_mult.reps[mk], last_mult.facts[mk]);
                            }
                        }
                    } else if (ts.kind == .prim_array) {
                        // Reserve `cnt` rows and store elements `0..cnt-1`.
                        try e.emitEnsureArrayCap(ts, cnt);
                        try e.a.movRegMem(.r9, .r12, ts.slot_off + alloc.hot_ptr);
                        for (0..fixed_cnt) |j| {
                            const sr: u16 = ins.a + @as(u16, @intCast(j));
                            const off: i32 = @intCast(j * ts.elem_stride);
                            if (ts.elem_stride == 1) {
                                try e.loadRaw(f, sr, .rax, null);
                                try e.a.movByteMemReg(.r9, off, .rax);
                            } else {
                                const s_loc = try e.regAddr(f, sr, .r10);
                                try e.copySlot(.r9, off, ts.elem_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, sr), e.effReadFact(f, pc, sr));
                            }
                        }
                        for (0..mult_cnt) |mk| {
                            const off: i32 = @intCast((fixed_cnt + mk) * ts.elem_stride);
                            const src_disp = e.frameBase() + last_mult.off + @as(i32, @intCast(mk)) * 16;
                            if (ts.elem_stride == 1) {
                                try e.a.movRegMem(.rax, .rbp, src_disp);
                                try e.a.movByteMemReg(.r9, off, .rax);
                            } else {
                                try e.copySlot(.r9, off, ts.elem_rep, .rbp, src_disp, last_mult.reps[mk], last_mult.facts[mk]);
                            }
                        }
                        try e.a.movMemImm32(.r12, ts.slot_off + alloc.length, @intCast(cnt));
                    }
                    last_mult.base = null;
                },
                .set_field => {
                    const tf = f.readFact(pc, ins.a);
                    if (tf.isPureNil()) {
                        const fl = try e.addFault(f, @intCast(pc), ins.a, "attempt to index a nil value");
                        try e.a.jmp(fl);
                        continue;
                    }
                    const ts = &e.prog.tables[tf.obj_id];
                    const name = @import("cli_number.zig").bytes(p.constants[ins.b]).?;
                    const fi = ts.findField(name) orelse return error.Outside;
                    const fld = ts.fields[fi];
                    if ((tf.mask & q.nil_mask) != 0) {
                        try e.loadTagged(f, ins.a);
                        const fl = try e.addFault(f, @intCast(pc), ins.a, "attempt to index a nil value");
                        try e.a.cmpRegImm32(.rdx, 5);
                        try e.a.jcc(.ne, fl);
                        try e.a.movRegReg(.r11, .rax);
                    } else if (fld.rep != .zero) {
                        try e.loadRaw(f, ins.a, .r11, null); // rec_ptr (r11 avoids loop_gp_pool!)
                    }
                    if (fld.rep != .zero) {
                        const s_loc = try e.regAddr(f, ins.c, .r10);
                        try e.copySlot(.r11, @intCast(fld.offset), fld.rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, ins.c), e.effReadFact(f, pc, ins.c));
                    }
                },
                .get_field => {
                    const tf = f.readFact(pc, ins.b);
                    if (tf.special != .none) continue;
                    if (tf.isPureNil()) {
                        const fl = try e.addFault(f, @intCast(pc), ins.b, "attempt to index a nil value");
                        try e.a.jmp(fl);
                        continue;
                    }
                    if ((tf.mask & q.nil_mask) != 0) {
                        try e.loadTagged(f, ins.b);
                        const fl = try e.addFault(f, @intCast(pc), ins.b, "attempt to index a nil value");
                        try e.a.cmpRegImm32(.rdx, 5);
                        try e.a.jcc(.ne, fl);
                        try e.a.movRegReg(.r10, .rax);
                    }
                    const ts = &e.prog.tables[tf.obj_id];
                    const name = @import("cli_number.zig").bytes(p.constants[ins.c]).?;
                    if (ts.findField(name)) |fi| {
                        const fld = ts.fields[fi];
                        const dst_rep = e.effWriteRep(f, pc, ins.a);
                        if (dst_rep != .zero) {
                            if ((tf.mask & q.nil_mask) == 0) {
                                try e.loadRaw(f, ins.b, .r10, null); // rec_ptr (r10 avoids loop_gp_pool!)
                            }
                            const d_loc = try e.writeAddr(f, ins.a, .r11);
                            try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r10, @intCast(fld.offset), fld.rep, fld.fact);
                        }
                    } else {
                        try e.storeNil(f, ins.a);
                    }
                },
                .set_index => {
                    try e.emitSetIndex(f, @intCast(pc), ins);
                },
                .get_index => {
                    try e.emitGetIndex(f, @intCast(pc), ins);
                },
                .len => {
                    const tf = f.readFact(pc, ins.b);
                    const ts = &e.prog.tables[tf.obj_id];
                    if (ts.kind == .slot_tuple) {
                        try e.a.movRegImm32(.rax, ts.tuple_len);
                    } else if (ts.kind == .closure_array and ts.direct_slab != q.no_cell) {
                        const cell = &e.prog.cells[ts.direct_slab];
                        try e.a.movRegMem(.rax, .r12, cell.main_off + alloc.length);
                    } else {
                        try e.loadRaw(f, ins.b, .r10, null);
                        try e.a.movRegMem(.rax, .r10, alloc.length);
                    }
                    try e.storeVal(f, ins.a, .int, .rax, null);
                },
                .closure => {
                    const cid = e.prog.findClosure(f.proto_id, @intCast(pc), 0) orelse return error.Outside;
                    const cl = e.prog.closures[cid];
                    const dst_rep = f.writeRep(pc, ins.a);
                    if (dst_rep != .zero) {
                        try e.a.movRegImm32(.rax, @as(u32, cid) + 1);
                        if (cl.env_kind == .slab_cell) {
                            const cell = &e.prog.cells[cl.cell_id];
                            if (f.proto_id == cell.owner_proto) {
                                try e.a.movRegMem(.rdx, .r12, cell.main_off + alloc.length);
                                try e.a.subRegImm32(.rdx, 1);
                                try e.storeVal(f, ins.a, .closure_dyn, .rax, .rdx);
                            } else if (callerEnvCell(f) == cl.cell_id) {
                                // Transitive nested closure creation inside a closure holding `cell`:
                                // compute exact slab index `([rbp - 8] - hot_ptr) / stride`.
                                try e.a.movRegMem(.rax, .rbp, -8);
                                try e.a.subRegMem(.rax, .r12, cell.main_off + alloc.hot_ptr);
                                const stride: u32 = @max(@as(u32, 8), cell.stride);
                                try e.a.movRegImm32(.rcx, stride);
                                try e.a.cqo();
                                try e.a.idivReg(.rcx);
                                try e.a.movRegReg(.rdx, .rax);
                                try e.a.movRegImm32(.rax, @as(u32, cid) + 1);
                                try e.storeVal(f, ins.a, .closure_dyn, .rax, .rdx);
                            } else {
                                return error.Outside;
                            }
                        } else {
                            try e.storeVal(f, ins.a, .closure_tag, .rax, null);
                        }
                    }
                },
                .get_upval => {
                    const dst_rep = e.effWriteRep(f, pc, ins.a);
                    if (dst_rep != .zero) {
                        const ub = f.upvals[ins.b];
                        const d_loc = try e.writeAddr(f, ins.a, .r11);
                        switch (ub) {
                            .main_web => |w| {
                                const mf = &e.prog.fns[0];
                                try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r12, mf.main_web_off[w], mf.web_reps[w], mf.web_facts[w]);
                            },
                            .const_closure => |cid| {
                                try e.a.movRegImm32(.rax, @as(u32, cid) + 1);
                                try e.storeVal(f, ins.a, .closure_tag, .rax, null);
                            },
                            .cell_field => |cf| {
                                const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                if (e.inline_ctx) |*ic| {
                                    if (ic.static_env_off != 0) {
                                        const ckv: ?i64 = if (dst_rep == .int or dst_rep == .tagged) e.findStaticFactoryConst(ic.static_env_off, cf.cell_id, cf.field_idx) else null;
                                        if (ckv) |kv| {
                                            if (ins.a < ic.const_i64.len) ic.const_i64[ins.a] = kv;
                                            try e.a.movRegImm64(.rax, kv);
                                            try e.storeVal(f, ins.a, .int, .rax, null);
                                        } else {
                                            try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r12, ic.static_env_off + @as(i32, @intCast(fld.offset)), fld.rep, fld.fact);
                                        }
                                    } else {
                                        try e.a.movRegMem(.r10, .rbp, ic.frame_base - 8);
                                        try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r10, @intCast(fld.offset), fld.rep, fld.fact);
                                    }
                                } else {
                                    try e.a.movRegMem(.r10, .rbp, -8); // env_ptr
                                    try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r10, @intCast(fld.offset), fld.rep, fld.fact);
                                }
                            },
                            .parent_cell_field => |pcf| {
                                const fld = e.prog.cells[pcf.cell_id].fields[pcf.field_idx];
                                if (e.inline_ctx) |ic| {
                                    if (ic.static_env_off != 0) {
                                        try e.a.movRegMem(.r10, .r12, ic.static_env_off);
                                    } else {
                                        try e.a.movRegMem(.r10, .rbp, ic.frame_base - 8);
                                        try e.a.movRegMem(.r10, .r10, 0);
                                    }
                                } else {
                                    try e.a.movRegMem(.r10, .rbp, -8);
                                    try e.a.movRegMem(.r10, .r10, 0);
                                }
                                try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r10, @intCast(fld.offset), fld.rep, fld.fact);
                            },
                        }
                    }
                },
                .set_upval => {
                    const ub = f.upvals[ins.b];
                    const s_loc = try e.regAddr(f, ins.a, .r10);
                    const src_rep = e.effReadRep(f, pc, ins.a);
                    const src_fact = e.effReadFact(f, pc, ins.a);
                    switch (ub) {
                        .main_web => |w| {
                            const mf = &e.prog.fns[0];
                            try e.copySlot(.r12, mf.main_web_off[w], mf.web_reps[w], s_loc.base, s_loc.disp, src_rep, src_fact);
                        },
                        .const_closure => return error.Outside,
                        .cell_field => |cf| {
                            const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                            if (e.inline_ctx) |ic| {
                                if (ic.static_env_off != 0) {
                                    try e.copySlot(.r12, ic.static_env_off + @as(i32, @intCast(fld.offset)), fld.rep, s_loc.base, s_loc.disp, src_rep, src_fact);
                                } else {
                                    try e.a.movRegMem(.r11, .rbp, ic.frame_base - 8);
                                    try e.copySlot(.r11, @intCast(fld.offset), fld.rep, s_loc.base, s_loc.disp, src_rep, src_fact);
                                }
                            } else {
                                try e.a.movRegMem(.r11, .rbp, -8);
                                try e.copySlot(.r11, @intCast(fld.offset), fld.rep, s_loc.base, s_loc.disp, src_rep, src_fact);
                            }
                        },
                        .parent_cell_field => |pcf| {
                            const fld = e.prog.cells[pcf.cell_id].fields[pcf.field_idx];
                            if (e.inline_ctx) |ic| {
                                if (ic.static_env_off != 0) {
                                    try e.a.movRegMem(.r11, .r12, ic.static_env_off);
                                } else {
                                    try e.a.movRegMem(.r11, .rbp, ic.frame_base - 8);
                                    try e.a.movRegMem(.r11, .r11, 0);
                                }
                            } else {
                                try e.a.movRegMem(.r11, .rbp, -8);
                                try e.a.movRegMem(.r11, .r11, 0);
                            }
                            try e.copySlot(.r11, @intCast(fld.offset), fld.rep, s_loc.base, s_loc.disp, src_rep, src_fact);
                        },
                    }
                },
                .close_upvalues, .loop => {},
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    try e.emitArith(f, @intCast(pc), ins);
                },
                .neg => try e.emitNeg(f, @intCast(pc), ins),
                .bnot => try e.emitBnot(f, @intCast(pc), ins),
                .not => {
                    try e.emitTruthTest(f, ins.b);
                    try e.a.setcc(.e, .rax);
                    try e.a.andRegImm32(.rax, 1);
                    try e.storeVal(f, ins.a, .boolean, .rax, null);
                },
                .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                    try e.emitCompareValue(f, @intCast(pc), ins);
                },
                .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                    try e.emitCompareBranch(f, @intCast(pc), ins, pc_labels);
                },
                .jmp => {
                    try e.a.jmp(pc_labels[cfg.jumpTarget(ins, pc)]);
                },
                .jmp_if_false => {
                    try e.emitTruthTest(f, ins.a);
                    try e.a.jcc(.e, pc_labels[cfg.jumpTarget(ins, pc)]);
                },
                .jmp_if_true => {
                    try e.emitTruthTest(f, ins.a);
                    try e.a.jcc(.ne, pc_labels[cfg.jumpTarget(ins, pc)]);
                },
                .jmp_if_not_nil => {
                    try e.emitNilTest(f, ins.a);
                    try e.a.jcc(.ne, pc_labels[cfg.jumpTarget(ins, pc)]);
                },
                .for_prep => {
                    const loop_idx = try e.emitForPrep(f, @intCast(pc), ins, pc_labels);
                    if (loop_idx != cfg.none_loop and e.inline_ctx == null and e.active_cache == null) {
                        const lp = f.meta.loops[loop_idx];
                        if (e.active_int_ver == null) {
                            if (e.tryBuildIntVersion(f, loop_idx)) |ver| {
                                const slow_lbl = try e.a.label();
                                for (ver.slots[0..ver.len]) |s| {
                                    if (!s.live_in) continue;
                                    try e.a.cmpQwordMemImm8(s.base, s.disp + 8, 1);
                                    if (s.kind == .exact_int) {
                                        try e.a.jcc(.ne, slow_lbl);
                                    } else {
                                        try e.a.jcc(.a, slow_lbl);
                                    }
                                }
                                e.active_int_ver = ver;
                                if (e.tryBuildLoopCache(f, loop_idx)) |fc| {
                                    try e.emitBeginLoopCache(fc, lp.end_pc);
                                }
                                const fast_labels = try e.prog.mem.alloc(L, p.code.len + 1);
                                for (fast_labels) |*lbl| lbl.* = try e.a.label();
                                var fast_mult = MultState{};
                                e.bb_rax = null;
                                e.bb_xmm0 = null;
                                try e.emitRange(f, lp.body_start, lp.end_pc, fast_labels, is_target, &fast_mult, ret_abi);
                                e.cur_pc = pc;
                                for (ver.slots[0..ver.len]) |s| {
                                    if (s.kind == .exact_int and s.live_out and !s.live_in) {
                                        try e.a.movMemImm32(s.base, s.disp + 8, 1);
                                    }
                                }
                                e.active_int_ver = null;
                                e.bb_rax = null;
                                e.bb_xmm0 = null;
                                try e.a.jmp(pc_labels[lp.end_pc + 1]);
                                a_bind(e.a, slow_lbl);
                            }
                        }
                        if (e.tryBuildLoopCache(f, loop_idx)) |cache| {
                            try e.emitBeginLoopCache(cache, lp.end_pc);
                        }
                    }
                },
                .for_loop => {
                    try e.emitForLoop(f, @intCast(pc), ins, pc_labels);
                    if (e.inline_ctx == null and e.active_cache != null and pc == e.active_cache_end_pc) {
                        try e.emitEndLoopCache();
                    }
                },
                .call => {
                    const skipped_ret = try e.emitCall(f, @intCast(pc), ins, last_mult, ret_abi);
                    if (skipped_ret) pc += 1;
                },
                .ret => {
                    if (e.inline_ctx) |ic| {
                        try e.emitInlineRet(f, ic, ins, last_mult.*);
                        last_mult.base = null;
                    } else if (is_main) {
                        try e.a.jmp(e.finish);
                    } else {
                        try e.emitRet(f, ins, ret_abi, last_mult.*);
                        last_mult.base = null;
                    }
                },
                .halt => {
                    if (is_main) try e.a.jmp(e.finish);
                },
                else => return error.Outside,
            }
        }
    }

    fn emitAllocFactorySlabCell(e: *Emitter, f: *const q.FnPlan, cell_id: u16, param_abi: []const AbiSlot) !void {
        _ = f;
        // Save all incoming arg GP & XMM registers across slab allocation.
        for (gp_arg_regs) |r| try e.a.push(r);
        var xmm_cnt: usize = 0;
        for (param_abi) |s| if (s.w0 == .xmm) {
            xmm_cnt += 1;
        };
        if (xmm_cnt > 0) {
            const bytes: i32 = @intCast(((xmm_cnt * 8) + 15) & ~@as(usize, 15));
            try e.a.subRegImm32(.rsp, bytes);
            var k: i32 = 0;
            for (param_abi) |s| if (s.w0 == .xmm) {
                try e.a.movsdMemReg(.rsp, k, s.w0.xmm);
                k += 8;
            };
        }
        try e.emitGrowSlabOne(cell_id);
        // Result cell_ptr is in rax -> store at [rbp - 8]
        try e.a.movMemReg(.rbp, -8, .rax);
        if (xmm_cnt > 0) {
            var k: i32 = 0;
            for (param_abi) |s| if (s.w0 == .xmm) {
                try e.a.movsdRegMem(s.w0.xmm, .rsp, k);
                k += 8;
            };
            const bytes: i32 = @intCast(((xmm_cnt * 8) + 15) & ~@as(usize, 15));
            try e.a.addRegImm32(.rsp, bytes);
        }
        var ri: usize = gp_arg_regs.len;
        while (ri > 0) {
            ri -= 1;
            try e.a.pop(gp_arg_regs[ri]);
        }
    }

    /// Acquire one new cell slot from `cell_id` slab; returns `cell_ptr` in `rax`.
    fn emitGrowSlabOne(e: *Emitter, cell_id: u16) !void {
        const cell = &e.prog.cells[cell_id];
        const ok = try e.a.label();
        try e.a.movRegMem(.rsi, .r12, cell.main_off + alloc.length);
        try e.a.incReg(.rsi); // needed = length + 1
        try e.a.cmpRegMem(.rsi, .r12, cell.main_off + alloc.cap_rows);
        try e.a.jcc(.be, ok);
        try e.a.movRegReg(.rdi, .r12);
        try e.a.addRegImm32(.rdi, cell.main_off);
        try e.a.movRegImm32(.rdx, @max(@as(u32, 8), cell.stride));
        try rt.call(e.a, e.mem.grow);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.jcc(.ne, e.oom_lbl);
        try e.a.movRegMem(.rsi, .r12, cell.main_off + alloc.length);
        try e.a.incReg(.rsi);
        a_bind(e.a, ok);
        try e.a.movMemReg(.r12, cell.main_off + alloc.length, .rsi);
        try e.a.subRegImm32(.rsi, 1);
        try e.a.movRegMem(.r10, .r12, cell.main_off + alloc.hot_ptr);
        try ops.emitScaledAddr(e.a, .rax, .r10, .rsi, @max(@as(u16, 8), cell.stride));
    }

    fn emitAcquireLoopCell(e: *Emitter, f: *const q.FnPlan, li: u16, cell_id: u16) !void {
        const cell = &e.prog.cells[cell_id];
        if (cell.pre_reserve) {
            // Fast path: already reserved in `for_prep`!
            try e.a.movRegMem(.rsi, .r12, cell.main_off + alloc.length);
            try e.a.movRegReg(.rdx, .rsi);
            try e.a.incReg(.rdx);
            try e.a.movMemReg(.r12, cell.main_off + alloc.length, .rdx);
            try e.a.movRegMem(.r10, .r12, cell.main_off + alloc.hot_ptr);
            try ops.emitScaledAddr(e.a, .rax, .r10, .rsi, @max(@as(u16, 8), cell.stride));
            try e.a.movMemReg(.rbp, f.loop_cell_ptr_off[li], .rax);
        } else {
            try e.emitGrowSlabOne(cell_id);
            try e.a.movMemReg(.rbp, f.loop_cell_ptr_off[li], .rax);
        }
    }

    fn emitAllocRecordSlab(e: *Emitter, ts: *const q.TableSite) !void {
        const ok = try e.a.label();
        const stride: u16 = @max(@as(u16, 8), ts.rec_bytes);
        try e.a.movRegMem(.rsi, .r12, ts.main_desc_off + alloc.length);
        try e.a.incReg(.rsi);
        try e.a.cmpRegMem(.rsi, .r12, ts.main_desc_off + alloc.cap_rows);
        try e.a.jcc(.be, ok);
        try e.a.movRegReg(.rdi, .r12);
        try e.a.addRegImm32(.rdi, ts.main_desc_off);
        try e.a.movRegImm32(.rdx, stride);
        try rt.call(e.a, e.mem.grow);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.jcc(.ne, e.oom_lbl);
        try e.a.movRegMem(.rsi, .r12, ts.main_desc_off + alloc.length);
        try e.a.incReg(.rsi);
        a_bind(e.a, ok);
        try e.a.movMemReg(.r12, ts.main_desc_off + alloc.length, .rsi);
        try e.a.subRegImm32(.rsi, 1);
        try e.a.movRegMem(.r10, .r12, ts.main_desc_off + alloc.hot_ptr);
        try ops.emitScaledAddr(e.a, .rax, .r10, .rsi, stride);
        // Zero-init fields
        var zoff: i32 = 0;
        while (zoff < stride) : (zoff += 8) {
            try e.a.movMemImm32(.rax, zoff, 0);
        }
    }

    fn emitEnsureArrayCap(e: *Emitter, ts: *const q.TableSite, needed: usize) !void {
        if (needed == 0 or ts.elem_stride == 0) return;
        try e.a.movRegReg(.rdi, .r12);
        try e.a.addRegImm32(.rdi, ts.slot_off);
        try e.a.movRegImm64(.rsi, @intCast(needed));
        try e.a.xorRegReg(.rdx, .rdx);
        try e.a.xorRegReg(.rcx, .rcx);
        try e.a.movRegImm32(.r8, ts.elem_stride);
        if (ts.stack_off != 0) {
            try e.a.movRegReg(.r9, .r12);
            try e.a.addRegImm32(.r9, ts.stack_off);
        } else {
            try e.a.xorRegReg(.r9, .r9);
        }
        try rt.call(e.a, e.mem.reserve);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.jcc(.ne, e.oom_lbl);
    }

    fn emitReserveDescDynamic(e: *Emitter, desc_off: i32, stack_off: i32, stride: u16, count_reg: x.Reg) !void {
        if (stride == 0) return;
        const skip = try e.a.label();
        try e.a.cmpRegImm32(count_reg, 0);
        try e.a.jcc(.le, skip);
        try e.a.movRegReg(.rsi, count_reg);
        try e.a.movRegReg(.rdi, .r12);
        try e.a.addRegImm32(.rdi, desc_off);
        try e.a.xorRegReg(.rdx, .rdx);
        try e.a.xorRegReg(.rcx, .rcx);
        try e.a.movRegImm32(.r8, stride);
        if (stack_off != 0) {
            try e.a.movRegReg(.r9, .r12);
            try e.a.addRegImm32(.r9, stack_off);
        } else {
            try e.a.xorRegReg(.r9, .r9);
        }
        try rt.call(e.a, e.mem.reserve);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.jcc(.ne, e.oom_lbl);
        try e.a.movMemImm32(.r12, desc_off + alloc.length, 0);
        a_bind(e.a, skip);
    }

    fn emitLoopRecipPreheader(e: *Emitter, f: *const q.FnPlan, li: u16) !void {
        for (e.prog.recips[0..e.prog.recip_count]) |rc| {
            if (rc.proto_id != f.proto_id or rc.loop_idx != li) continue;
            const d_rep = f.readRep(e.cur_pc, rc.divisor_reg);
            if (d_rep == .int) {
                const invalid = try e.a.label();
                const done = try e.a.label();
                try e.loadRaw(f, rc.divisor_reg, .rdi, null);
                try e.a.cmpRegImm32(.rdi, 0);
                try e.a.jcc(.le, invalid);
                try ops.emitRecipPrecompute(e.a, .rbp, rc.frame_off);
                try e.a.jmp(done);
                a_bind(e.a, invalid);
                try e.a.movMemImm32(.rbp, rc.frame_off + 16, 2); // sentinel: fallback to dynamic
                a_bind(e.a, done);
            } else if (d_rep == .tagged) {
                const invalid = try e.a.label();
                const done = try e.a.label();
                try e.loadTagged(f, rc.divisor_reg);
                try e.a.cmpRegImm32(.rdx, 1); // int tag?
                try e.a.jcc(.ne, invalid);
                try e.a.cmpRegImm32(.rax, 0);
                try e.a.jcc(.le, invalid);
                try e.a.movRegReg(.rdi, .rax);
                try ops.emitRecipPrecompute(e.a, .rbp, rc.frame_off);
                try e.a.jmp(done);
                a_bind(e.a, invalid);
                try e.a.movMemImm32(.rbp, rc.frame_off + 16, 2); // sentinel: fallback
                a_bind(e.a, done);
            }
        }
    }

    /// Load index `idx_reg` as exact 1-based integer in `rsi`, jumping to `oob_lbl` if non-int or `<= 0`.
    fn emitLoadIndex1Based(e: *Emitter, f: *const q.FnPlan, idx_reg: u16, oob_lbl: L) !void {
        const rep = e.effReadRep(f, e.cur_pc, idx_reg);
        switch (rep) {
            .int => {
                try e.loadRaw(f, idx_reg, .rsi, null);
                try e.a.cmpRegImm32(.rsi, 1);
                try e.a.jcc(.l, oob_lbl);
            },
            .float => {
                try e.loadRaw(f, idx_reg, .rax, null);
                try e.a.movqXmmReg(x.xmm0, .rax);
                try e.a.cvttsd2siRegReg(.rsi, x.xmm0);
                try e.a.cvtsi2sdRegReg(x.xmm1, .rsi);
                try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                try e.a.jcc(.p, oob_lbl);
                try e.a.jcc(.ne, oob_lbl);
                try e.a.cmpRegImm32(.rsi, 1);
                try e.a.jcc(.l, oob_lbl);
            },
            .zero => {
                const k = f.readFact(e.cur_pc, idx_reg).exact orelse {
                    try e.a.jmp(oob_lbl);
                    return;
                };
                if (k < 1) {
                    try e.a.jmp(oob_lbl);
                    return;
                }
                try e.a.movRegImm64(.rsi, k);
            },
            .tagged => {
                const is_int = try e.a.label();
                try e.loadTagged(f, idx_reg);
                try e.a.cmpRegImm32(.rdx, 1);
                try e.a.jcc(.e, is_int);
                // Float index: convert only if exact integer (e.g. 1.0 -> 1), else OOB!
                try e.a.cmpRegImm32(.rdx, 2);
                try e.a.jcc(.ne, oob_lbl);
                try e.a.movqXmmReg(x.xmm0, .rax);
                try e.a.cvttsd2siRegReg(.rsi, x.xmm0);
                try e.a.cvtsi2sdRegReg(x.xmm1, .rsi);
                try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                try e.a.jcc(.p, oob_lbl);
                try e.a.jcc(.ne, oob_lbl);
                try e.a.cmpRegImm32(.rsi, 1);
                try e.a.jcc(.l, oob_lbl);
                const done = try e.a.label();
                try e.a.jmp(done);
                a_bind(e.a, is_int);
                try e.a.movRegReg(.rsi, .rax);
                try e.a.cmpRegImm32(.rsi, 1);
                try e.a.jcc(.l, oob_lbl);
                a_bind(e.a, done);
            },
            else => try e.a.jmp(oob_lbl),
        }
    }

    fn emitSetIndex(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr) !void {
        const tf = f.readFact(pc, ins.a);
        if (tf.isPureNil()) {
            const fl = try e.addFault(f, pc, ins.a, "attempt to index a nil value");
            try e.a.jmp(fl);
            return;
        }
        if ((tf.mask & q.nil_mask) != 0) {
            try e.loadTagged(f, ins.a);
            const fl = try e.addFault(f, pc, ins.a, "attempt to index a nil value");
            try e.a.cmpRegImm32(.rdx, 5);
            try e.a.jcc(.ne, fl);
        }
        const kf = f.readFact(pc, ins.b);
        const ts = &e.prog.tables[tf.obj_id];
        if (ts.kind == .record) {
            const fi = ts.findField(kf.text) orelse return error.Outside;
            const fld = ts.fields[fi];
            if (fld.rep != .zero) {
                try e.loadRaw(f, ins.a, .r9, null);
                const s_loc = try e.regAddr(f, ins.c, .r10);
                try e.copySlot(.r9, @intCast(fld.offset), fld.rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, ins.c), e.effReadFact(f, pc, ins.c));
            }
            return;
        }
        if (ts.kind == .closure_array and ts.direct_slab != q.no_cell) {
            // Direct-indexed slab closure array: the slab slot was ALREADY filled at `body_start`!
            return;
        }
        if (ts.kind == .slot_tuple) {
            const oob = try e.a.label();
            try e.emitLoadIndex1Based(f, ins.b, oob);
            try e.a.cmpRegImm32(.rsi, ts.tuple_len);
            try e.a.jcc(.g, oob);
            try e.a.subRegImm32(.rsi, 1);
            if (ts.escapes and ts.escape_is_slab) {
                try e.loadRaw(f, ins.a, .r10, null);
            } else {
                try e.a.movRegReg(.r10, if (ts.owner_proto == 0) .r12 else .rbp);
                try e.a.addRegImm32(.r10, ts.slot_off);
            }
            try ops.emitScaledAddr(e.a, .r9, .r10, .rsi, ts.elem_stride);
            const s_loc = try e.regAddr(f, ins.c, .r10);
            try e.copySlot(.r9, 0, ts.elem_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, ins.c), e.effReadFact(f, pc, ins.c));
            a_bind(e.a, oob);
            return;
        }
        // Explicit `.closure_array`, `.prim_array`, or `.record_array`
        if (ts.elem_stride == 0) return;
        const skip = try e.a.label();
        try e.emitLoadIndex1Based(f, ins.b, skip); // rsi = 1-based idx >= 1
        try e.loadRaw(f, ins.a, .rdi, null); // rdi = ArrayDesc*
        const cap_ok = try e.a.label();
        try e.a.cmpRegMem(.rsi, .rdi, alloc.cap_rows);
        try e.a.jcc(.be, cap_ok);
        try e.a.push(.rdi);
        try e.a.push(.rsi);
        try e.a.movRegImm32(.rdx, ts.elem_stride);
        try rt.call(e.a, e.mem.grow);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.jcc(.ne, e.oom_lbl);
        try e.a.pop(.rsi);
        try e.a.pop(.rdi);
        a_bind(e.a, cap_ok);
        // Update length = max(length, rsi)
        const len_ok = try e.a.label();
        try e.a.cmpRegMem(.rsi, .rdi, alloc.length);
        try e.a.jcc(.be, len_ok);
        try e.a.movMemReg(.rdi, alloc.length, .rsi);
        a_bind(e.a, len_ok);
        try e.a.subRegImm32(.rsi, 1);
        try e.a.movRegMem(.r10, .rdi, alloc.hot_ptr);
        try ops.emitScaledAddr(e.a, .r9, .r10, .rsi, ts.elem_stride);
        if (ts.kind == .record_array) {
            const vf = f.readFact(pc, ins.c);
            const src_rec = &e.prog.tables[vf.obj_id];
            const dst_rec = &e.prog.tables[ts.elem_rec_id];
            try e.loadRaw(f, ins.c, .r10, null); // src rec ptr
            if (src_rec.id == dst_rec.id) {
                var off: i32 = 0;
                while (off < ts.elem_stride) : (off += 8) {
                    try e.a.movRegMem(.rax, .r10, off);
                    try e.a.movMemReg(.r9, off, .rax);
                }
            } else {
                // Zero-init row so any fields missing in `src_rec` start cleanly as nil (0, 0).
                var zoff: i32 = 0;
                while (zoff < ts.elem_stride) : (zoff += 8) {
                    try e.a.movMemImm32(.r9, zoff, 0);
                }
                for (src_rec.fields[0..src_rec.field_count]) |sf| {
                    const dfi = dst_rec.findField(sf.name) orelse continue;
                    const df = dst_rec.fields[dfi];
                    try e.copySlot(.r9, @intCast(df.offset), df.rep, .r10, @intCast(sf.offset), sf.rep, sf.fact);
                }
            }
        } else if (ts.elem_stride == 1) {
            try e.loadRaw(f, ins.c, .rax, null);
            try e.a.movByteMemReg(.r9, 0, .rax);
        } else {
            const s_loc = try e.regAddr(f, ins.c, .r10);
            try e.copySlot(.r9, 0, ts.elem_rep, s_loc.base, s_loc.disp, e.effReadRep(f, pc, ins.c), e.effReadFact(f, pc, ins.c));
        }
        a_bind(e.a, skip);
    }

    fn emitGetIndex(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr) !void {
        const tf = f.readFact(pc, ins.b);
        if (tf.special == .arg) return; // handled at `tonumber(arg[k])`!
        if (tf.isPureNil()) {
            const fl = try e.addFault(f, pc, ins.b, "attempt to index a nil value");
            try e.a.jmp(fl);
            return;
        }
        if ((tf.mask & q.nil_mask) != 0) {
            try e.loadTagged(f, ins.b);
            const fl = try e.addFault(f, pc, ins.b, "attempt to index a nil value");
            try e.a.cmpRegImm32(.rdx, 5);
            try e.a.jcc(.ne, fl);
        }
        const dst_rep = e.effWriteRep(f, pc, ins.a);
        if (dst_rep == .zero) return;
        const ts = &e.prog.tables[tf.obj_id];
        const kf = f.readFact(pc, ins.c);

        if (ts.kind == .record) {
            if (ts.findField(kf.text)) |fi| {
                const fld = ts.fields[fi];
                try e.loadRaw(f, ins.b, .r9, null);
                const d_loc = try e.writeAddr(f, ins.a, .r11);
                try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r9, @intCast(fld.offset), fld.rep, fld.fact);
            } else {
                try e.storeNil(f, ins.a);
            }
            return;
        }

        const oob = try e.a.label();
        const done = try e.a.label();
        try e.emitLoadIndex1Based(f, ins.c, oob); // rsi = 1-based idx >= 1

        if (ts.kind == .slot_tuple) {
            try e.a.cmpRegImm32(.rsi, ts.tuple_len);
            try e.a.jcc(.g, oob);
            try e.a.subRegImm32(.rsi, 1);
            if (ts.escapes and ts.escape_is_slab) {
                try e.loadRaw(f, ins.b, .r10, null);
            } else {
                try e.a.movRegReg(.r10, if (ts.owner_proto == 0) .r12 else .rbp);
                try e.a.addRegImm32(.r10, ts.slot_off);
            }
            try ops.emitScaledAddr(e.a, .r9, .r10, .rsi, ts.elem_stride);
            const d_loc = try e.writeAddr(f, ins.a, .r11);
            try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r9, 0, ts.elem_rep, ts.elem_fact);
            try e.a.jmp(done);
        } else if (ts.kind == .closure_array and ts.direct_slab != q.no_cell) {
            // Direct-indexed zero-storage slab lookup (stores 0-based slab index in w1, immune to mremap)!
            const cell = &e.prog.cells[ts.direct_slab];
            try e.a.cmpRegMem(.rsi, .r12, cell.main_off + alloc.length);
            try e.a.jcc(.g, oob);
            try e.a.subRegImm32(.rsi, 1);
            try e.a.movRegImm32(.rax, @as(u32, ts.direct_closure) + 1);
            try e.storeVal(f, ins.a, .closure_dyn, .rax, .rsi);
            try e.a.jmp(done);
        } else if (ts.kind == .record_array) {
            // Contiguous AoS record array: return direct in-place row pointer `&hot_ptr[(idx-1)*stride]`!
            try e.loadRaw(f, ins.b, .rdi, null); // ArrayDesc*
            try e.a.cmpRegMem(.rsi, .rdi, alloc.length);
            try e.a.jcc(.g, oob);
            try e.a.subRegImm32(.rsi, 1);
            try e.a.movRegMem(.r10, .rdi, alloc.hot_ptr);
            try ops.emitScaledAddr(e.a, .rax, .r10, .rsi, ts.elem_stride);
            try e.storeVal(f, ins.a, .ptr, .rax, null);
            try e.a.jmp(done);
        } else {
            // Explicit closure_array or prim_array
            try e.loadRaw(f, ins.b, .rdi, null); // ArrayDesc*
            try e.a.cmpRegMem(.rsi, .rdi, alloc.length);
            try e.a.jcc(.g, oob);
            try e.a.subRegImm32(.rsi, 1);
            try e.a.movRegMem(.r10, .rdi, alloc.hot_ptr);
            try ops.emitScaledAddr(e.a, .r9, .r10, .rsi, ts.elem_stride);
            if (ts.elem_stride == 1) {
                try e.a.movzxRegMem8(.rax, .r9, 0);
                try e.storeVal(f, ins.a, .boolean, .rax, null);
            } else {
                const d_loc = try e.writeAddr(f, ins.a, .r11);
                try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .r9, 0, ts.elem_rep, ts.elem_fact);
            }
            try e.a.jmp(done);
        }

        a_bind(e.a, oob);
        try e.storeNil(f, ins.a);
        a_bind(e.a, done);
    }

    fn emitArith(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr) !void {
        const p = f.meta.proto;
        const form = bc.arithFormOf(ins.op).?;
        const l_fact = switch (form.shape) {
            .rr, .rk => e.effReadFact(f, pc, ins.b),
            .kr => try q.Fact.fromConst(p.constants[ins.c]),
        };
        const r_fact = switch (form.shape) {
            .rr => e.effReadFact(f, pc, ins.c),
            .rk => try q.Fact.fromConst(p.constants[ins.c]),
            .kr => e.effReadFact(f, pc, ins.b),
        };
        const l_rep = switch (form.shape) {
            .rr, .rk => e.effReadRep(f, pc, ins.b),
            .kr => e.prog.repOf(l_fact),
        };
        const r_rep = switch (form.shape) {
            .rr => e.effReadRep(f, pc, ins.c),
            .rk => e.prog.repOf(r_fact),
            .kr => e.effReadRep(f, pc, ins.b),
        };
        const l_ion = (!l_fact.isPureInt()) and (form.shape == .rr or form.shape == .rk) and (e.effReadVerKind(f, pc, ins.b) == .int_or_nil);
        const r_ion = (!r_fact.isPureInt()) and ((form.shape == .rr and e.effReadVerKind(f, pc, ins.c) == .int_or_nil) or
            (form.shape == .kr and e.effReadVerKind(f, pc, ins.b) == .int_or_nil));

        // Fast pure-int (and versioned `int | nil` with inline nil-fault guard) path (except `/` which always produces float!)
        if ((l_fact.isPureInt() or l_ion) and (r_fact.isPureInt() or r_ion) and form.base != .div) {
            if (l_ion or r_ion) {
                const is_bit = (form.base == .band or form.base == .bor or form.base == .bxor or form.base == .shl or form.base == .shr or form.base == .sar);
                const fl_nil = try e.addSimpleFault(f, pc, if (is_bit) "attempt to perform bitwise operation on a nil value at " else "attempt to perform arithmetic on a nil value at ");
                if (l_ion) {
                    const loc = try e.regAddr(f, ins.b, .r11);
                    try e.a.cmpQwordMemImm8(loc.base, loc.disp + 8, 1);
                    try e.a.jcc(.ne, fl_nil);
                }
                if (r_ion) {
                    const rreg = if (form.shape == .rr) ins.c else ins.b;
                    const loc = try e.regAddr(f, rreg, .r11);
                    try e.a.cmpQwordMemImm8(loc.base, loc.disp + 8, 1);
                    try e.a.jcc(.ne, fl_nil);
                }
            }
            const pr = e.prev_rax;
            e.prev_rax = null;
            const l_slot = if (!l_ion and (form.shape == .rr or form.shape == .rk)) e.regStackSlot(f, pc, ins.b) else null;
            const r_slot = if (!r_ion and form.shape == .rr) e.regStackSlot(f, pc, ins.c) else if (!r_ion and form.shape == .kr) e.regStackSlot(f, pc, ins.b) else null;
            const r_exact: ?i64 = r_fact.exact orelse
                if (form.shape == .rr and e.inline_ctx != null and ins.c < 64) e.inline_ctx.?.const_i64[ins.c] else null;
            const l_fwd = !l_ion and slotEq(l_slot, pr);
            const r_fwd = !r_ion and slotEq(r_slot, pr);
            var rhs_in_rcx = false;
            if (r_fwd and !l_fwd and r_exact == null) {
                try e.a.movRegReg(.rcx, .rax);
                rhs_in_rcx = true;
                try e.loadIntOperand(f, form.shape, ins, true, .rax);
            } else if (!l_fwd) {
                try e.loadIntOperand(f, form.shape, ins, true, .rax);
            } else if (r_fwd and r_exact == null) {
                try e.a.movRegReg(.rcx, .rax);
                rhs_in_rcx = true;
            }
            if (r_exact) |kv| {
                if (form.base == .add or form.base == .sub or form.base == .band or form.base == .bor or form.base == .bxor) {
                    if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                        const k32: i32 = @intCast(kv);
                        switch (form.base) {
                            .add => if (k32 != 0) try e.a.addRegImm32(.rax, k32),
                            .sub => if (k32 != 0) try e.a.subRegImm32(.rax, k32),
                            .band => try e.a.andRegImm32(.rax, k32),
                            .bor => if (k32 != 0) try e.a.orRegImm32(.rax, k32),
                            .bxor => if (k32 != 0) try e.a.xorRegImm32(.rax, k32),
                            else => unreachable,
                        }
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                } else if (form.base == .mul) {
                    if (kv == 0) {
                        try e.a.xorRegReg(.rax, .rax);
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    } else if (kv == 1) {
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    } else if (kv == 2) {
                        try e.a.addRegReg(.rax, .rax);
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    } else if (kv > 0 and (kv & (kv - 1)) == 0) {
                        const sh: u8 = @intCast(@ctz(@as(u64, @bitCast(kv))));
                        try e.a.shlRegImm8(.rax, sh);
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    } else if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                        try e.a.imulRegRegImm32(.rax, .rax, @intCast(kv));
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                } else if (form.base == .shl or form.base == .shr or form.base == .sar) {
                    if (kv >= 0 and kv < 64) {
                        const sh: u8 = @intCast(kv);
                        if (sh > 0) switch (form.base) {
                            .shl => try e.a.shlRegImm8(.rax, sh),
                            .shr => try e.a.shrRegImm8(.rax, sh),
                            .sar => try e.a.sarRegImm8(.rax, sh),
                            else => unreachable,
                        };
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                } else if (form.base == .idiv) {
                    if (kv > 0 and (kv & (kv - 1)) == 0) {
                        const sh: u6 = @intCast(@ctz(@as(u64, @bitCast(kv))));
                        if (sh > 0) try e.a.sarRegImm8(.rax, sh);
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                    if (kv >= 3 and kv <= std.math.maxInt(i32)) {
                        if (l_fact.non_neg) {
                            try ops.emitConstUidiv(e.a, @intCast(kv));
                        } else {
                            try ops.emitConstSidiv(e.a, @intCast(kv));
                        }
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                } else if (form.base == .mod) {
                    if (kv == 1) {
                        try e.a.xorRegReg(.rax, .rax);
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                    if (kv > 0 and (kv & (kv - 1)) == 0 and kv <= std.math.maxInt(i32)) {
                        try e.a.andRegImm32(.rax, @intCast(kv - 1));
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                    if (kv >= 3 and kv <= std.math.maxInt(i32)) {
                        if (l_fact.non_neg and !l_ion) {
                            try ops.emitConstUmod(e.a, @intCast(kv));
                        } else {
                            try ops.emitConstSmod(e.a, @intCast(kv));
                        }
                        try e.storeVal(f, ins.a, .int, .rax, null);
                        return;
                    }
                }
            }
            const direct_rhs_ok = !rhs_in_rcx and (form.base == .add or form.base == .sub or form.base == .mul or form.base == .band or form.base == .bor or form.base == .bxor);
            const rhs_cached_reg: ?x.Reg = if (direct_rhs_ok and r_slot != null) blk: {
                if (e.cacheFind(r_slot.?.base, r_slot.?.disp)) |rc| {
                    if (!rc.is_float) break :blk rc.reg;
                }
                break :blk null;
            } else null;
            const rhs_reg: x.Reg = if (rhs_cached_reg) |rr| rr else blk: {
                if (!rhs_in_rcx) try e.loadIntOperand(f, form.shape, ins, false, .rcx);
                break :blk .rcx;
            };
            switch (form.base) {
                .add => try e.a.addRegReg(.rax, rhs_reg),
                .sub => try e.a.subRegReg(.rax, rhs_reg),
                .mul => try e.a.imulRegReg(.rax, rhs_reg),
                .band => try e.a.andRegReg(.rax, rhs_reg),
                .bor => try e.a.orRegReg(.rax, rhs_reg),
                .bxor => try e.a.xorRegReg(.rax, rhs_reg),
                .shl => try ops.emitIntShift(e.a, .shl),
                .shr => try ops.emitIntShift(e.a, .shr),
                .sar => try ops.emitIntShift(e.a, .sar),
                .idiv => {
                    if (r_exact) |k| {
                        // Lua floor-div by positive power of two: exact `sar rax, s` for ALL signed i64!
                        if (k > 0 and (k & (k - 1)) == 0) {
                            const sh: u6 = @intCast(@ctz(@as(u64, @bitCast(k))));
                            if (sh > 0) try e.a.sarRegImm8(.rax, sh);
                            try e.storeVal(f, ins.a, .int, .rax, null);
                            return;
                        }
                        if (k >= 3 and k <= std.math.maxInt(i32)) {
                            if (l_fact.non_neg) {
                                try ops.emitConstUidiv(e.a, @intCast(k));
                            } else {
                                try ops.emitConstSidiv(e.a, @intCast(k));
                            }
                            try e.storeVal(f, ins.a, .int, .rax, null);
                            return;
                        }
                    }
                    const zl = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
                    try ops.emitIntIdiv(e.a, zl);
                },
                .mod => {
                    // Check hoisted reciprocal!
                    if (form.shape == .rr) {
                        if (e.findRecip(f.proto_id, pc)) |rc| {
                            const slow = try e.a.label();
                            const done = try e.a.label();
                            try e.a.cmpQwordMemImm8(.rbp, rc.frame_off + 16, 2);
                            try e.a.jcc(.e, slow);
                            try e.a.movRegReg(.r10, .rcx);
                            try ops.emitFastUmod(e.a, .rbp, rc.frame_off);
                            try e.a.jmp(done);
                            a_bind(e.a, slow);
                            const zl = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
                            try ops.emitIntMod(e.a, zl);
                            a_bind(e.a, done);
                            try e.storeVal(f, ins.a, .int, .rax, null);
                            return;
                        }
                    }
                    // Constant positive power-of-two modulo -> single AND; non-pow2 -> exact const reciprocal!
                    if (r_exact) |k| {
                        if (k > 0 and (k & (k - 1)) == 0 and k <= std.math.maxInt(i32)) {
                            try e.a.andRegImm32(.rax, @intCast(k - 1));
                            try e.storeVal(f, ins.a, .int, .rax, null);
                            return;
                        }
                        if (k >= 3 and k <= std.math.maxInt(i32)) {
                            if (l_fact.non_neg) {
                                try ops.emitConstUmod(e.a, @intCast(k));
                            } else {
                                try ops.emitConstSmod(e.a, @intCast(k));
                            }
                            try e.storeVal(f, ins.a, .int, .rax, null);
                            return;
                        }
                    }
                    const zl = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
                    try ops.emitIntMod(e.a, zl);
                },
                else => unreachable,
            }
            try e.storeVal(f, ins.a, .int, .rax, null);
            return;
        }

        // Fast pure-float / int-mixed-float path for `add, sub, mul, div`
        if (l_fact.isPureNumeric() and r_fact.isPureNumeric() and
            (l_fact.isPureFloat() or r_fact.isPureFloat() or form.base == .div) and
            (form.base == .add or form.base == .sub or form.base == .mul or form.base == .div))
        {
            if (l_rep == .int or l_rep == .float or l_rep == .zero) {
                if (r_rep == .int or r_rep == .float or r_rep == .zero) {
                    const px = e.prev_xmm0;
                    const pr = e.prev_rax;
                    e.prev_xmm0 = null;
                    e.prev_rax = null;
                    const l_slot = if (form.shape == .rr or form.shape == .rk) e.regStackSlot(f, pc, ins.b) else null;
                    const r_slot = if (form.shape == .rr) e.regStackSlot(f, pc, ins.c) else if (form.shape == .kr) e.regStackSlot(f, pc, ins.b) else null;
                    const l_xfwd = (l_rep == .float) and slotEq(l_slot, px);
                    const r_xfwd = (r_rep == .float) and slotEq(r_slot, px);
                    const l_ifwd = (l_rep == .int) and slotEq(l_slot, pr);
                    var rhs_xreg: x.Reg = x.xmm1;
                    if (r_xfwd and !l_xfwd) {
                        try e.a.movapsRegReg(x.xmm1, x.xmm0);
                        if (l_ifwd) {
                            try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
                        } else {
                            try e.loadFloatOperand(f, form.shape, ins, true, x.xmm0);
                        }
                    } else {
                        if (l_ifwd) {
                            try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
                        } else if (!l_xfwd) {
                            try e.loadFloatOperand(f, form.shape, ins, true, x.xmm0);
                        }
                        if (r_xfwd) {
                            try e.a.movapsRegReg(x.xmm1, x.xmm0);
                        } else if (r_rep == .float and r_slot != null) {
                            if (e.cacheFind(r_slot.?.base, r_slot.?.disp)) |rc| {
                                if (rc.is_float) {
                                    rhs_xreg = rc.reg;
                                } else {
                                    try e.loadFloatOperand(f, form.shape, ins, false, x.xmm1);
                                }
                            } else {
                                try e.loadFloatOperand(f, form.shape, ins, false, x.xmm1);
                            }
                        } else {
                            try e.loadFloatOperand(f, form.shape, ins, false, x.xmm1);
                        }
                    }
                    switch (form.base) {
                        .add => try e.a.addsdRegReg(x.xmm0, rhs_xreg),
                        .sub => try e.a.subsdRegReg(x.xmm0, rhs_xreg),
                        .mul => try e.a.mulsdRegReg(x.xmm0, rhs_xreg),
                        .div => try e.a.divsdRegReg(x.xmm0, rhs_xreg),
                        else => unreachable,
                    }
                    const dst_rep = e.effWriteRep(f, pc, ins.a);
                    if (dst_rep == .float) {
                        const d_loc = try e.writeAddr(f, ins.a, .r11);
                        if (e.cacheFind(d_loc.base, d_loc.disp)) |cs| {
                            try e.a.movapsRegReg(cs.reg, x.xmm0);
                        } else {
                            try e.a.movsdMemReg(d_loc.base, d_loc.disp, x.xmm0);
                        }
                        if (d_loc.base == .rbp or d_loc.base == .r12) {
                            e.bb_xmm0 = .{ .base = d_loc.base, .disp = d_loc.disp };
                        }
                        return;
                    }
                    try e.a.movqRegXmm(.rax, x.xmm0);
                    try e.storeVal(f, ins.a, .float, .rax, null);
                    return;
                }
            }
        }

        // General dynamic path (`.tagged` operands) WITH inline 2-instruction `int` fast path!
        // Note: `loadTaggedOperand` calls `loadTagged` which clobbers `rax, rdx, r11`, so stage LHS tag in `r9`!
        try e.loadTaggedOperand(f, form.shape, ins, true, .rsi, .r9);
        try e.loadTaggedOperand(f, form.shape, ins, false, .rcx, .r8);
        try e.a.movRegReg(.rdx, .r9);

        // Fast-path hoisted reciprocal for `u % m` where `u` is non-neg int and `m` is tagged!
        if (form.base == .mod and form.shape == .rr and l_fact.isPureInt() and l_fact.non_neg) {
            if (e.findRecip(f.proto_id, pc)) |rc| {
                const slow = try e.a.label();
                const done = try e.a.label();
                try e.a.cmpQwordMemImm8(.rbp, rc.frame_off + 16, 2);
                try e.a.jcc(.e, slow);
                try e.a.movRegReg(.rax, .rsi);
                try e.a.movRegReg(.r9, .rcx);
                try ops.emitFastUmod(e.a, .rbp, rc.frame_off);
                try e.a.movRegImm32(.rdx, 1);
                try e.a.jmp(done);
                a_bind(e.a, slow);
                try e.emitDynamicArithCall(f, pc, form.base);
                a_bind(e.a, done);
                try e.storeVal(f, ins.a, .tagged, .rax, .rdx);
                return;
            }
        }

        // Inline `tag == int` fast path for ALL int-preserving ops (incl. `idiv` & `mod` with
        // constant-divisor magic-multiply strength reduction, falling back to `Bodies` ONLY on
        // float/mixed/error operands — never unconditional out-of-line `idiv` on tagged ints!).
        if (form.base == .add or form.base == .sub or form.base == .mul or
            form.base == .idiv or form.base == .mod or
            form.base == .band or form.base == .bor or form.base == .bxor or
            form.base == .shl or form.base == .shr or form.base == .sar)
        {
            const r_exact: ?i64 = r_fact.exact orelse
                if (form.shape == .rr and e.inline_ctx != null and ins.c < 64) e.inline_ctx.?.const_i64[ins.c] else null;
            const slow = try e.a.label();
            const done = try e.a.label();
            if (!l_fact.isPureInt()) {
                try e.a.cmpRegImm32(.rdx, 1);
                try e.a.jcc(.ne, slow);
            }
            if (!r_fact.isPureInt()) {
                try e.a.cmpRegImm32(.r8, 1);
                try e.a.jcc(.ne, slow);
            }
            try e.a.movRegReg(.rax, .rsi);
            switch (form.base) {
                .add => try e.a.addRegReg(.rax, .rcx),
                .sub => try e.a.subRegReg(.rax, .rcx),
                .mul => try e.a.imulRegReg(.rax, .rcx),
                .band => try e.a.andRegReg(.rax, .rcx),
                .bor => try e.a.orRegReg(.rax, .rcx),
                .bxor => try e.a.xorRegReg(.rax, .rcx),
                .shl => try ops.emitIntShift(e.a, .shl),
                .shr => try ops.emitIntShift(e.a, .shr),
                .sar => try ops.emitIntShift(e.a, .sar),
                .idiv => {
                    if (r_exact) |kv| {
                        if (kv == 0) {
                            try e.a.jmp(slow);
                        } else if (kv == 1) {
                            // identity
                        } else if (kv > 0 and (kv & (kv - 1)) == 0) {
                            const sh: u6 = @intCast(@ctz(@as(u64, @bitCast(kv))));
                            if (sh > 0) try e.a.sarRegImm8(.rax, sh);
                        } else if (kv >= 3 and kv <= std.math.maxInt(i32)) {
                            if (l_fact.non_neg) {
                                try ops.emitConstUidiv(e.a, @intCast(kv));
                            } else {
                                try ops.emitConstSidiv(e.a, @intCast(kv));
                            }
                        } else {
                            const zl = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
                            try ops.emitIntIdiv(e.a, zl);
                        }
                    } else {
                        const zl = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
                        try ops.emitIntIdiv(e.a, zl);
                    }
                },
                .mod => {
                    if (r_exact) |kv| {
                        if (kv == 0) {
                            try e.a.jmp(slow);
                        } else if (kv == 1) {
                            try e.a.xorRegReg(.rax, .rax);
                        } else if (kv > 0 and (kv & (kv - 1)) == 0 and kv <= std.math.maxInt(i32)) {
                            try e.a.andRegImm32(.rax, @intCast(kv - 1));
                        } else if (kv >= 3 and kv <= std.math.maxInt(i32)) {
                            if (l_fact.non_neg) {
                                try ops.emitConstUmod(e.a, @intCast(kv));
                            } else {
                                try ops.emitConstSmod(e.a, @intCast(kv));
                            }
                        } else {
                            const zl = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
                            try ops.emitIntMod(e.a, zl);
                        }
                    } else {
                        const zl = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
                        try ops.emitIntMod(e.a, zl);
                    }
                },
                else => unreachable,
            }
            try e.a.movRegImm32(.rdx, 1);
            try e.a.jmp(done);
            a_bind(e.a, slow);
            try e.emitDynamicArithCall(f, pc, form.base);
            a_bind(e.a, done);
            try e.storeVal(f, ins.a, .tagged, .rax, .rdx);
            return;
        }

        try e.emitDynamicArithCall(f, pc, form.base);
        try e.storeVal(f, ins.a, .tagged, .rax, .rdx);
    }

    fn emitDynamicArithCall(e: *Emitter, f: *const q.FnPlan, pc: u32, base: bc.OpCode) !void {
        // Check for nil / non-numeric operands FIRST so nested-call tracebacks are 100% exact!
        const is_bit = (base == .band or base == .bor or base == .bxor or base == .shl or base == .shr or base == .sar);
        const l_ok = try e.a.label();
        const r_ok = try e.a.label();
        const nil_msg = if (is_bit) "attempt to perform bitwise operation on a nil value" else "attempt to perform arithmetic on a nil value";
        const fl_nil = try e.addSimpleFault(f, pc, try std.fmt.allocPrint(e.prog.mem, "{s} at ", .{nil_msg}));
        // Check tag in {1, 2}
        try e.a.movRegReg(.rax, .rdx);
        try e.a.subRegImm32(.rax, 1);
        try e.a.cmpRegImm32(.rax, 1);
        try e.a.jcc(.be, l_ok);
        try e.a.jmp(fl_nil);
        a_bind(e.a, l_ok);
        try e.a.movRegReg(.rax, .r8);
        try e.a.subRegImm32(.rax, 1);
        try e.a.cmpRegImm32(.rax, 1);
        try e.a.jcc(.be, r_ok);
        try e.a.jmp(fl_nil);
        a_bind(e.a, r_ok);

        if (is_bit) {
            // Mahina bitwise ops strictly require integer operands (floats, even integral ones,
            // fault with "number has no integer representation" per src/arith.zig).
            const fl_no_int = try e.addSimpleFault(f, pc, "number has no integer representation at ");
            try e.a.cmpRegImm32(.rdx, 1);
            try e.a.jcc(.ne, fl_no_int);
            try e.a.cmpRegImm32(.r8, 1);
            try e.a.jcc(.ne, fl_no_int);

            try e.a.movRegReg(.rax, .rsi);
            switch (base) {
                .band => try e.a.andRegReg(.rax, .rcx),
                .bor => try e.a.orRegReg(.rax, .rcx),
                .bxor => try e.a.xorRegReg(.rax, .rcx),
                .shl => try ops.emitIntShift(e.a, .shl),
                .shr => try ops.emitIntShift(e.a, .shr),
                .sar => try ops.emitIntShift(e.a, .sar),
                else => unreachable,
            }
            try e.a.movRegImm32(.rdx, 1);
            return;
        }

        if (base == .idiv or base == .mod) {
            const not_int_zero = try e.a.label();
            const fl_zero = try e.addSimpleFault(f, pc, "attempt to perform integer division or modulo by zero at ");
            try e.a.movRegReg(.rax, .rdx);
            try e.a.andRegReg(.rax, .r8);
            try e.a.cmpRegImm32(.rax, 1);
            try e.a.jcc(.ne, not_int_zero);
            try e.a.cmpRegImm32(.rcx, 0);
            try e.a.jcc(.e, fl_zero);
            a_bind(e.a, not_int_zero);
        }

        const code: arith_proof.Code = switch (base) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .idiv => .idiv,
            .mod => .mod,
            else => return error.Outside,
        };
        const p = f.meta.proto;
        const line: u32 = if (pc < p.spans.len) p.spans[pc].line else 1;
        try e.a.movRegImm32(.r11, line);
        // Bodies expects rbp = main_rbp if it faults; for nested functions our nil guard above already
        // caught nil/non-num, and for div-by-zero / no-int-rep Bodies writes directly via rbp.
        if (f.proto_id != 0) {
            try e.a.push(.rbp);
            try e.a.movRegReg(.rbp, .r12);
            try e.bodies.call(e.a, .{ .code = code, .left = .{ .kind = .dynamic }, .right = .{ .kind = .dynamic }, .line = line });
            try e.a.pop(.rbp);
        } else {
            try e.bodies.call(e.a, .{ .code = code, .left = .{ .kind = .dynamic }, .right = .{ .kind = .dynamic }, .line = line });
        }
    }

    fn emitNeg(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr) !void {
        const op = e.effReadFact(f, pc, ins.b);
        const ion = (!op.isPureInt()) and (e.effReadVerKind(f, pc, ins.b) == .int_or_nil);
        if (op.isPureInt() or ion) {
            if (ion) {
                const fl = try e.addFault(f, pc, ins.b, "attempt to perform arithmetic on a nil value");
                const loc = try e.regAddr(f, ins.b, .r11);
                try e.a.cmpQwordMemImm8(loc.base, loc.disp + 8, 1);
                try e.a.jcc(.ne, fl);
            }
            try e.loadRaw(f, ins.b, .rax, null);
            try e.a.negReg(.rax);
            try e.storeVal(f, ins.a, .int, .rax, null);
            return;
        }
        if (op.isPureFloat()) {
            try e.loadRaw(f, ins.b, .rax, null);
            try e.a.movqXmmReg(x.xmm0, .rax);
            try ops.emitFloatNeg(e.a, x.xmm0, .rcx, x.xmm1);
            try e.a.movqRegXmm(.rax, x.xmm0);
            try e.storeVal(f, ins.a, .float, .rax, null);
            return;
        }
        try e.loadTagged(f, ins.b);
        const is_float = try e.a.label();
        const done = try e.a.label();
        const fl = try e.addFault(f, pc, ins.b, "attempt to perform arithmetic on a nil value");
        try e.a.cmpRegImm32(.rdx, 1);
        try e.a.jcc(.ne, is_float);
        try e.a.negReg(.rax);
        try e.a.jmp(done);
        a_bind(e.a, is_float);
        try e.a.cmpRegImm32(.rdx, 2);
        try e.a.jcc(.ne, fl);
        try e.a.movqXmmReg(x.xmm0, .rax);
        try ops.emitFloatNeg(e.a, x.xmm0, .rcx, x.xmm1);
        try e.a.movqRegXmm(.rax, x.xmm0);
        a_bind(e.a, done);
        try e.storeVal(f, ins.a, .tagged, .rax, .rdx);
    }

    fn emitBnot(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr) !void {
        const op = e.effReadFact(f, pc, ins.b);
        const ion = (!op.isPureInt()) and (e.effReadVerKind(f, pc, ins.b) == .int_or_nil);
        if (op.isPureInt() or ion) {
            if (ion) {
                const fl = try e.addFault(f, pc, ins.b, "attempt to perform bitwise operation on a nil value");
                const loc = try e.regAddr(f, ins.b, .r11);
                try e.a.cmpQwordMemImm8(loc.base, loc.disp + 8, 1);
                try e.a.jcc(.ne, fl);
            }
            try e.loadRaw(f, ins.b, .rax, null);
            try e.a.notReg(.rax);
            try e.storeVal(f, ins.a, .int, .rax, null);
            return;
        }
        try e.loadTagged(f, ins.b);
        const fl_no_int = try e.addSimpleFault(f, pc, "number has no integer representation at ");
        const fl = try e.addFault(f, pc, ins.b, "attempt to perform bitwise operation on a nil value");
        try e.a.cmpRegImm32(.rdx, 2);
        try e.a.jcc(.e, fl_no_int);
        try e.a.cmpRegImm32(.rdx, 1);
        try e.a.jcc(.ne, fl);
        try e.a.notReg(.rax);
        try e.storeVal(f, ins.a, .int, .rax, null);
    }

    fn loadIntOperand(e: *Emitter, f: *const q.FnPlan, shape: bc.ArithShape, ins: bc.Instr, is_left: bool, dst: x.Reg) !void {
        const p = f.meta.proto;
        if (is_left) {
            if (shape == .kr) {
                try e.a.movRegImm64(dst, p.constants[ins.c].asInt());
            } else {
                try e.loadRaw(f, ins.b, dst, null);
            }
        } else {
            if (shape == .rk) {
                try e.a.movRegImm64(dst, p.constants[ins.c].asInt());
            } else if (shape == .kr) {
                try e.loadRaw(f, ins.b, dst, null);
            } else {
                try e.loadRaw(f, ins.c, dst, null);
            }
        }
    }

    fn loadFloatOperand(e: *Emitter, f: *const q.FnPlan, shape: bc.ArithShape, ins: bc.Instr, is_left: bool, dst: x.Reg) !void {
        const p = f.meta.proto;
        const is_const = (is_left and shape == .kr) or (!is_left and shape == .rk);
        if (is_const) {
            const v = p.constants[ins.c];
            const bits: u64 = if (v.isFloat()) @bitCast(v.asFloat()) else @bitCast(@as(f64, @floatFromInt(v.asInt())));
            try e.a.movRegImm64(.rax, @bitCast(bits));
            try e.a.movqXmmReg(dst, .rax);
            return;
        }
        const reg: u16 = if (is_left or shape == .kr) ins.b else ins.c;
        const rep = e.effReadRep(f, e.cur_pc, reg);
        if (rep == .float) {
            const loc = try e.regAddr(f, reg, .r11);
            if (e.cacheFind(loc.base, loc.disp)) |cs| {
                try e.a.movapsRegReg(dst, cs.reg);
            } else {
                try e.a.movsdRegMem(dst, loc.base, loc.disp);
            }
            return;
        }
        if (rep == .int) {
            const loc = try e.regAddr(f, reg, .r11);
            if (e.cacheFind(loc.base, loc.disp)) |cs| {
                try e.a.cvtsi2sdRegReg(dst, cs.reg);
            } else {
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.cvtsi2sdRegReg(dst, .rax);
            }
            return;
        }
        try e.loadRaw(f, reg, .rax, null);
        if (e.effReadFact(f, e.cur_pc, reg).isPureInt()) {
            try e.a.cvtsi2sdRegReg(dst, .rax);
        } else {
            try e.a.movqXmmReg(dst, .rax);
        }
    }

    fn loadTaggedOperand(e: *Emitter, f: *const q.FnPlan, shape: bc.ArithShape, ins: bc.Instr, is_left: bool, dst_val: x.Reg, dst_tag: x.Reg) !void {
        const p = f.meta.proto;
        const is_const = (is_left and shape == .kr) or (!is_left and shape == .rk);
        if (is_const) {
            const v = p.constants[ins.c];
            if (v.isInt()) {
                try e.a.movRegImm64(dst_val, v.asInt());
                try e.a.movRegImm32(dst_tag, 1);
            } else if (v.isFloat()) {
                try e.a.movRegImm64(dst_val, @bitCast(v.asFloat()));
                try e.a.movRegImm32(dst_tag, 2);
            } else if (v.isBool()) {
                try e.a.movRegImm32(dst_val, @intFromBool(v.asBool()));
                try e.a.movRegImm32(dst_tag, 3);
            } else {
                try e.a.xorRegReg(dst_val, dst_val);
                try e.a.xorRegReg(dst_tag, dst_tag);
            }
            return;
        }
        const reg: u16 = if (is_left or shape == .kr) ins.b else ins.c;
        try e.loadTagged(f, reg);
        if (dst_val != .rax) try e.a.movRegReg(dst_val, .rax);
        if (dst_tag != .rdx) try e.a.movRegReg(dst_tag, .rdx);
    }

    fn loadFloatToXmm(e: *Emitter, f: *const q.FnPlan, pc: u32, reg: u16, dst: x.Reg) !void {
        if (e.effReadRep(f, pc, reg) == .float) {
            const loc = try e.regAddr(f, reg, .r11);
            if (e.cacheFind(loc.base, loc.disp)) |cs| {
                if (cs.reg != dst) try e.a.movapsRegReg(dst, cs.reg);
                return;
            }
        }
        try e.loadRaw(f, reg, .rax, null);
        try e.a.movqXmmReg(dst, .rax);
    }

    fn emitCompareCore(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, rel: bc.CmpRel, konst: ?Value) !x.Cond {
        const lf = e.effReadFact(f, pc, ins.b);
        const rf: q.Fact = if (konst) |v| try q.Fact.fromConst(v) else e.effReadFact(f, pc, ins.c);

        // Fast pure-int compare
        if (lf.isPureInt() and rf.isPureInt()) {
            try e.loadRaw(f, ins.b, .rax, null);
            if (konst) |v| {
                const kv = v.asInt();
                if (kv >= std.math.minInt(i32) and kv <= std.math.maxInt(i32)) {
                    try e.a.cmpRegImm32(.rax, @intCast(kv));
                } else {
                    try e.a.movRegImm64(.rcx, kv);
                    try e.a.cmpRegReg(.rax, .rcx);
                }
            } else {
                try e.loadRaw(f, ins.c, .rcx, null);
                try e.a.cmpRegReg(.rax, .rcx);
            }
            return switch (rel) {
                .lt => .l,
                .le => .le,
                .gt => .g,
                .ge => .ge,
                .eq => .e,
            };
        }

        // Fast pure-float compare (strict IEEE: NaN is always false for eq/lt/le/gt/ge!)
        // Reads directly from cached XMM regs when available (zero XMM->GP->XMM stalls!).
        if (lf.isPureFloat() and rf.isPureFloat()) {
            try e.loadFloatToXmm(f, pc, ins.b, x.xmm0);
            var rhs_xmm: x.Reg = x.xmm1;
            if (konst) |v| {
                try e.a.movRegImm64(.rax, @bitCast(v.asFloat()));
                try e.a.movqXmmReg(x.xmm1, .rax);
            } else if (f.readRep(pc, ins.c) == .float) {
                const rc_loc = try e.regAddr(f, ins.c, .r11);
                if (e.cacheFind(rc_loc.base, rc_loc.disp)) |cs| {
                    rhs_xmm = cs.reg;
                } else {
                    try e.loadRaw(f, ins.c, .rax, null);
                    try e.a.movqXmmReg(x.xmm1, .rax);
                }
            } else {
                try e.loadRaw(f, ins.c, .rax, null);
                try e.a.movqXmmReg(x.xmm1, .rax);
            }
            if (rel == .eq) {
                try e.a.xorRegReg(.rax, .rax);
                try e.a.ucomisdRegReg(x.xmm0, rhs_xmm);
                const nan_lbl = try e.a.label();
                try e.a.jcc(.p, nan_lbl);
                try e.a.setcc(.e, .rax);
                a_bind(e.a, nan_lbl);
                try e.a.cmpRegImm32(.rax, 1);
                return .e;
            }
            if (rel == .lt or rel == .le) {
                try e.a.ucomisdRegReg(rhs_xmm, x.xmm0);
                return if (rel == .lt) .a else .ae;
            }
            try e.a.ucomisdRegReg(x.xmm0, rhs_xmm);
            return if (rel == .gt) .a else .ae;
        }

        // Fast inline mixed int/float compare (100% exact Lua 5.4 semantics, ZERO loop_gp_pool/xmm_pool clobbers!).
        if ((lf.isPureFloat() and rf.isPureInt()) or (lf.isPureInt() and rf.isPureFloat())) {
            // Exact constant int (|k| <= 2^53) vs float: exact IEEE conversion -> single ucomisd!
            if (lf.isPureFloat() and konst != null and konst.?.isInt()) {
                const kv = konst.?.asInt();
                const lim53: i64 = @as(i64, 1) << 53;
                if (kv >= -lim53 and kv <= lim53) {
                    try e.loadFloatToXmm(f, pc, ins.b, x.xmm0);
                    const fk: f64 = @floatFromInt(kv);
                    if (kv == 0) {
                        try e.a.xorpdRegReg(x.xmm1, x.xmm1);
                    } else {
                        try e.a.movRegImm64(.rax, @bitCast(fk));
                        try e.a.movqXmmReg(x.xmm1, .rax);
                    }
                    if (rel == .eq) {
                        try e.a.xorRegReg(.rax, .rax);
                        try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                        const nan_lbl = try e.a.label();
                        try e.a.jcc(.p, nan_lbl);
                        try e.a.setcc(.e, .rax);
                        a_bind(e.a, nan_lbl);
                        try e.a.cmpRegImm32(.rax, 1);
                        return .e;
                    }
                    if (rel == .lt or rel == .le) {
                        try e.a.ucomisdRegReg(x.xmm1, x.xmm0);
                        return if (rel == .lt) .a else .ae;
                    }
                    try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                    return if (rel == .gt) .a else .ae;
                }
            }
            // General exact i64 vs f64 compare using ONLY `rax, rcx, rdx, r10, xmm0, xmm1`!
            const lhs_is_int = lf.isPureInt();
            if (lhs_is_int) {
                try e.loadRaw(f, ins.b, .rcx, null);
                if (konst) |v| {
                    try e.a.movRegImm64(.rax, @bitCast(v.asFloat()));
                    try e.a.movqXmmReg(x.xmm0, .rax);
                } else {
                    try e.loadFloatToXmm(f, pc, ins.c, x.xmm0);
                }
            } else {
                try e.loadFloatToXmm(f, pc, ins.b, x.xmm0);
                if (konst) |v| {
                    try e.a.movRegImm64(.rcx, v.asInt());
                } else {
                    try e.loadRaw(f, ins.c, .rcx, null);
                }
            }
            // Compare `rcx` (i64) vs `xmm0` (f64) -> `rax` in {-1, 0, 1}.
            const below = try e.a.label();
            const above = try e.a.label();
            const same = try e.a.label();
            const unord = try e.a.label();
            const done_ord = try e.a.label();
            try e.a.movRegImm64(.rax, 0x43e0000000000000); // +2^63
            try e.a.movqXmmReg(x.xmm1, .rax);
            try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
            try e.a.jcc(.p, unord);
            try e.a.jcc(.ae, below); // f >= 2^63 => i < f
            try e.a.movRegImm64(.rax, @bitCast(@as(u64, 0xc3e0000000000000))); // -2^63
            try e.a.movqXmmReg(x.xmm1, .rax);
            try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
            try e.a.jcc(.b, above); // f < -2^63 => i > f
            try e.a.cvttsd2siRegReg(.rax, x.xmm0);
            try e.a.cmpRegReg(.rcx, .rax);
            try e.a.jcc(.l, below);
            try e.a.jcc(.g, above);
            try e.a.cvtsi2sdRegReg(x.xmm1, .rax);
            try e.a.ucomisdRegReg(x.xmm1, x.xmm0);
            try e.a.jcc(.e, same);
            try e.a.jcc(.a, above);
            a_bind(e.a, below);
            try e.a.movRegImm32Sx(.rax, if (lhs_is_int) -1 else 1);
            try e.a.jmp(done_ord);
            a_bind(e.a, above);
            try e.a.movRegImm32Sx(.rax, if (lhs_is_int) 1 else -1);
            try e.a.jmp(done_ord);
            a_bind(e.a, same);
            try e.a.xorRegReg(.rax, .rax);
            try e.a.jmp(done_ord);
            a_bind(e.a, unord);
            try e.a.movRegImm32Sx(.rax, if (rel == .ge or rel == .gt) -1 else 1);
            a_bind(e.a, done_ord);
            try e.a.cmpRegImm32(.rax, 0);
            return switch (rel) {
                .lt => .l,
                .le => .le,
                .gt => .g,
                .ge => .ge,
                .eq => .e,
            };
        }

        // Fast closure_tag == nil / ~= nil or bool == bool
        if (rel == .eq and konst != null and konst.?.isNil()) {
            try e.emitNilTest(f, ins.b);
            return .e;
        }

        // Fast closure == closure (exact tag + optional slab index identity!)
        if (rel == .eq and konst == null and lf.isClosureOnly() and rf.isClosureOnly()) {
            const l_rep = f.readRep(pc, ins.b);
            const r_rep = f.readRep(pc, ins.c);
            if (l_rep == .closure_dyn or r_rep == .closure_dyn) {
                try e.loadRaw(f, ins.b, .rsi, .r8);
                try e.loadRaw(f, ins.c, .rcx, .r9);
                const ne_lbl = try e.a.label();
                const dn_lbl = try e.a.label();
                try e.a.xorRegReg(.rax, .rax);
                try e.a.cmpRegReg(.rsi, .rcx);
                try e.a.jcc(.ne, ne_lbl);
                try e.a.cmpRegReg(.r8, .r9);
                try e.a.jcc(.ne, ne_lbl);
                try e.a.movRegImm32(.rax, 1);
                try e.a.jmp(dn_lbl);
                a_bind(e.a, ne_lbl);
                a_bind(e.a, dn_lbl);
                try e.a.cmpRegImm32(.rax, 1);
                return .e;
            }
            if (l_rep == .zero) {
                if (lf.singleClosure()) |cid| {
                    try e.a.movRegImm32(.rsi, @as(u32, cid) + 1);
                } else {
                    try e.a.xorRegReg(.rsi, .rsi);
                }
            } else {
                try e.loadRaw(f, ins.b, .rsi, null);
            }
            if (r_rep == .zero) {
                if (rf.singleClosure()) |cid| {
                    try e.a.movRegImm32(.rcx, @as(u32, cid) + 1);
                } else {
                    try e.a.xorRegReg(.rcx, .rcx);
                }
            } else {
                try e.loadRaw(f, ins.c, .rcx, null);
            }
            try e.a.cmpRegReg(.rsi, .rcx);
            return .e;
        }

        // General tagged compare via `dense_loop_compare.emit` (exact int/float mixed + bool + nil)!
        e.compares = true;
        try e.loadTagged(f, ins.b);
        try e.a.movRegReg(.rsi, .rax); // lhs val, rdx = lhs tag
        if (konst) |v| {
            if (v.isInt()) {
                try e.a.movRegImm64(.rcx, v.asInt());
                try e.a.movRegImm32(.r8, 1);
            } else if (v.isFloat()) {
                try e.a.movRegImm64(.rcx, @bitCast(v.asFloat()));
                try e.a.movRegImm32(.r8, 2);
            } else if (v.isBool()) {
                try e.a.movRegImm32(.rcx, @intFromBool(v.asBool()));
                try e.a.movRegImm32(.r8, 3);
            } else {
                try e.a.xorRegReg(.rcx, .rcx);
                try e.a.xorRegReg(.r8, .r8);
            }
        } else {
            try e.a.push(.rsi);
            try e.a.push(.rdx);
            try e.loadTagged(f, ins.c);
            try e.a.movRegReg(.rcx, .rax);
            try e.a.movRegReg(.r8, .rdx);
            try e.a.pop(.rdx);
            try e.a.pop(.rsi);
        }

        // Inline int fast path before calling compare helper!
        const slow = try e.a.label();
        const have_ord = try e.a.label();
        try e.a.movRegReg(.rax, .rdx);
        try e.a.andRegReg(.rax, .r8);
        try e.a.cmpRegImm32(.rax, 1);
        try e.a.jcc(.ne, slow);
        // Both int: compute -1, 0, 1 in rax? Even faster: set rax = -1/0/1!
        try e.a.xorRegReg(.rax, .rax);
        try e.a.cmpRegReg(.rsi, .rcx);
        try e.a.setcc(.g, .rax);
        try e.a.movRegImm32Sx(.r9, -1);
        try e.a.cmovccRegReg(.l, .rax, .r9);
        try e.a.jmp(have_ord);

        a_bind(e.a, slow);
        // Handle tagged closure (4) / table (5) identity equality before dense_loop_compare (which only knows tags 0..3)!
        if (rel == .eq) {
            const not_obj = try e.a.label();
            const obj_cmp = try e.a.label();
            try e.a.cmpRegImm32(.rdx, 4);
            try e.a.jcc(.ae, obj_cmp);
            try e.a.cmpRegImm32(.r8, 4);
            try e.a.jcc(.b, not_obj);
            a_bind(e.a, obj_cmp);
            try e.a.movRegImm32(.rax, 1); // non-zero = not equal
            try e.a.cmpRegReg(.rdx, .r8);
            try e.a.jcc(.ne, have_ord);
            try e.a.cmpRegReg(.rsi, .rcx);
            try e.a.jcc(.ne, have_ord);
            try e.a.xorRegReg(.rax, .rax); // 0 = equal
            try e.a.jmp(have_ord);
            a_bind(e.a, not_obj);
        }
        // For ordered comparisons (`lt/le/gt/ge`), check nil faults!
        if (rel != .eq) {
            const reverse = (rel == .gt or rel == .ge);
            const nonnil = try e.a.label();
            const valid = try e.a.label();
            const fl_nn = try e.addSimpleFault(f, pc, "attempt to compare two nil values at ");
            const fl_ln = try e.addSimpleFault(f, pc, if (reverse) "attempt to compare number with nil at " else "attempt to compare nil with number at ");
            const fl_rn = try e.addSimpleFault(f, pc, if (reverse) "attempt to compare nil with number at " else "attempt to compare number with nil at ");
            try e.a.cmpRegImm32(.rdx, 0);
            try e.a.jcc(.ne, nonnil);
            try e.a.cmpRegImm32(.r8, 0);
            try e.a.jcc(.e, fl_nn);
            try e.a.jmp(fl_ln);
            a_bind(e.a, nonnil);
            try e.a.cmpRegImm32(.r8, 0);
            try e.a.jcc(.ne, valid);
            try e.a.jmp(fl_rn);
            a_bind(e.a, valid);
        }
        try rt.call(e.a, e.compare);

        a_bind(e.a, have_ord);
        // Unordered (rax == 2) compares false under every relation.
        try e.a.movRegImm32Sx(.rcx, if (rel == .ge or rel == .gt) -1 else 1);
        try e.a.cmpRegImm32(.rax, 2);
        try e.a.cmovccRegReg(.e, .rax, .rcx);
        try e.a.cmpRegImm32(.rax, 0);
        return switch (rel) {
            .lt => .l,
            .le => .le,
            .gt => .g,
            .ge => .ge,
            .eq => .e,
        };
    }

    fn emitCompareValue(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr) !void {
        const p = f.meta.proto;
        const eqf = bc.eqFormOf(ins.op);
        const rel: bc.CmpRel = if (eqf != null) .eq else switch (ins.op) {
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            else => unreachable,
        };
        const konst: ?Value = if (eqf != null) bc.eqConstant(ins, p) else null;
        const cc = try e.emitCompareCore(f, pc, ins, rel, konst);
        const final_cc: x.Cond = if (eqf != null and eqf.?.negate) invertCond(cc) else cc;
        try e.a.setcc(final_cc, .rax);
        try e.a.andRegImm32(.rax, 1);
        try e.storeVal(f, ins.a, .boolean, .rax, null);
    }

    fn emitCompareBranch(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, pc_labels: []const L) !void {
        const p = f.meta.proto;
        const cf = bc.cmpBranchOf(ins.op).?;
        const konst = bc.cmpConstant(ins, p);
        const on_true = (ins.a & bc.cmp_on_true) != 0;
        const cc = try e.emitCompareCore(f, pc, ins, cf.rel, konst);
        const jump_cc: x.Cond = if (on_true) cc else invertCond(cc);
        try e.a.jcc(jump_cc, pc_labels[cfg.jumpTarget(ins, pc)]);
    }

    fn emitForPrep(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, pc_labels: []const L) !u16 {
        const end_pc = cfg.jumpTarget(ins, pc);
        const skip_lbl = pc_labels[end_pc + 1];
        const base = ins.a;

        // Find loop index `li` for pre-reserve & reciprocal preheader!
        var loop_idx: u16 = cfg.none_loop;
        for (f.meta.loops, 0..) |lp, li| {
            if (lp.header_pc == pc) {
                loop_idx = @intCast(li);
                break;
            }
        }

        // Precompute hoisted recips in loop preheader (before entering loop body).
        if (loop_idx != cfg.none_loop) {
            try e.emitLoopRecipPreheader(f, loop_idx);
        }

        const init_f = f.readFact(pc, base);
        const lim_f = f.readFact(pc, base + 1);
        const step_f = f.readFact(pc, base + 2);

        // Pure integer init & step (common fast case, even when limit is tagged from `tonumber`!)
        if ((init_f.mask & q.float_mask) == 0 and (step_f.mask & q.float_mask) == 0) {
            // Load init -> r8, limit -> r9, step -> r10 (checking nil/float limit cleanly!).
            if (f.readRep(pc, base) == .tagged) {
                const fl = try e.addSimpleFault(f, pc, "'for' initial value must be a number at ");
                try e.loadTagged(f, base);
                try e.a.cmpRegImm32(.rdx, 1);
                try e.a.jcc(.ne, fl);
                try e.a.movRegReg(.r8, .rax);
            } else {
                try e.loadRaw(f, base, .r8, null);
            }
            if (f.readRep(pc, base + 2) == .tagged) {
                const fl = try e.addSimpleFault(f, pc, "'for' step must be a number at ");
                try e.loadTagged(f, base + 2);
                try e.a.cmpRegImm32(.rdx, 1);
                try e.a.jcc(.ne, fl);
                try e.a.movRegReg(.r10, .rax);
            } else {
                try e.loadRaw(f, base + 2, .r10, null);
            }
            // Check step != 0
            if (step_f.exact == null or step_f.exact.? == 0) {
                const fl = try e.addSimpleFault(f, pc, "'for' step is zero at ");
                try e.a.cmpRegImm32(.r10, 0);
                try e.a.jcc(.e, fl);
            }
            // Load limit (handle tagged int or float limit with exact Lua 5.4 forIntLimit!)
            if (f.readRep(pc, base + 1) == .tagged) {
                const fl = try e.addSimpleFault(f, pc, "'for' limit must be a number at ");
                const is_int = try e.a.label();
                const lim_ready = try e.a.label();
                const asc_round = try e.a.label();
                const do_conv = try e.a.label();
                const lim_high = try e.a.label();
                const lim_low = try e.a.label();
                try e.loadTagged(f, base + 1);
                try e.a.cmpRegImm32(.rdx, 1);
                try e.a.jcc(.e, is_int);
                try e.a.cmpRegImm32(.rdx, 2);
                try e.a.jcc(.ne, fl);
                // Float limit -> exact integer limit per Lua 5.4
                try e.a.movqXmmReg(x.xmm0, .rax);
                try e.a.movRegImm64(.rax, 0x43e0000000000000); // 2^63
                try e.a.movqXmmReg(x.xmm1, .rax);
                try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                try e.a.jcc(.p, skip_lbl); // NaN limit -> empty loop
                try e.a.jcc(.ae, lim_high);
                try e.a.movRegImm64(.rax, @bitCast(@as(u64, 0xc3e0000000000000))); // -2^63
                try e.a.movqXmmReg(x.xmm1, .rax);
                try e.a.ucomisdRegReg(x.xmm0, x.xmm1);
                try e.a.jcc(.b, lim_low);
                try e.a.cmpRegImm32(.r10, 0);
                try e.a.jcc(.g, asc_round);
                try rt.raw(e.a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 10 }); // vroundsd ceil
                try e.a.jmp(do_conv);
                a_bind(e.a, asc_round);
                try rt.raw(e.a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 }); // vroundsd floor
                a_bind(e.a, do_conv);
                try e.a.cvttsd2siRegReg(.r9, x.xmm0);
                try e.a.jmp(lim_ready);
                a_bind(e.a, lim_high);
                try e.a.cmpRegImm32(.r10, 0);
                try e.a.jcc(.le, skip_lbl);
                try e.a.movRegImm64(.r9, 0x7fffffffffffffff);
                try e.a.jmp(lim_ready);
                a_bind(e.a, lim_low);
                try e.a.cmpRegImm32(.r10, 0);
                try e.a.jcc(.g, skip_lbl);
                try e.a.movRegImm64(.r9, @bitCast(@as(u64, 0x8000000000000000)));
                try e.a.jmp(lim_ready);
                a_bind(e.a, is_int);
                try e.a.movRegReg(.r9, .rax);
                a_bind(e.a, lim_ready);
            } else if (lim_f.isPureFloat()) {
                try e.loadRaw(f, base + 1, .rax, null);
                try e.a.movqXmmReg(x.xmm0, .rax);
                try rt.raw(e.a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 });
                try e.a.cvttsd2siRegReg(.r9, x.xmm0);
            } else {
                try e.loadRaw(f, base + 1, .r9, null);
            }

            // Store normalized `(init, limit, step, loop_var)` back into `base..base+3`.
            // Hidden control slots `base+1` and `base+2` always store raw normalized 8-byte ints.
            // If `base+3` lives in this loop's CellSlab, `body_start` initializes it after cell acquisition.
            try e.storeVal(f, base, .int, .r8, null);
            try e.a.movMemReg(.rbp, e.frameBase() + f.reg_offs[base + 1], .r9);
            try e.a.movMemReg(.rbp, e.frameBase() + f.reg_offs[base + 2], .r10);
            const ext_w = if (loop_idx != cfg.none_loop) f.webs.readOf(f.meta.loops[loop_idx].body_start, base + 3) else @import("call_closure_webs.zig").no_web;
            const ext_in_loop_cell = (loop_idx != cfg.none_loop and f.loop_cell[loop_idx] != q.no_cell and
                ext_w != @import("call_closure_webs.zig").no_web and
                f.web_cell[ext_w] != null and f.web_cell[ext_w].?.cell_id == f.loop_cell[loop_idx]);
            if (!ext_in_loop_cell) {
                try e.storeVal(f, base + 3, .int, .r8, null);
            }

            // Empty-loop check: ascending -> skip if r8 > r9; descending -> skip if r8 < r9.
            if (step_f.exact != null and step_f.exact.? > 0) {
                try e.a.cmpRegReg(.r8, .r9);
                try e.a.jcc(.g, skip_lbl);
            } else if (step_f.exact != null and step_f.exact.? < 0) {
                try e.a.cmpRegReg(.r8, .r9);
                try e.a.jcc(.l, skip_lbl);
            } else {
                const desc = try e.a.label();
                const enter = try e.a.label();
                try e.a.cmpRegImm32(.r10, 0);
                try e.a.jcc(.l, desc);
                try e.a.cmpRegReg(.r8, .r9);
                try e.a.jcc(.g, skip_lbl);
                try e.a.jmp(enter);
                a_bind(e.a, desc);
                try e.a.cmpRegReg(.r8, .r9);
                try e.a.jcc(.l, skip_lbl);
                a_bind(e.a, enter);
            }

            // Pre-reserve any CellSlab or Array bound to this `for i = 1, m` loop!
            if (loop_idx != cfg.none_loop and f.proto_id == 0) {
                // Reload limit `r9` safely across reserve calls (`push/pop` around each).
                if (f.loop_cell[loop_idx] != q.no_cell) {
                    const cell = &e.prog.cells[f.loop_cell[loop_idx]];
                    if (cell.pre_reserve) {
                        try e.a.push(.r9);
                        try e.emitReserveDescDynamic(cell.main_off, cell.stack_off, @max(@as(u16, 8), cell.stride), .r9);
                        try e.a.pop(.r9);
                    }
                }
                for (e.prog.tables[0..e.prog.table_count]) |ts| {
                    if (ts.pre_reserve_loop == loop_idx and ts.direct_slab == q.no_cell and ts.elem_stride > 0) {
                        try e.a.push(.r9);
                        try e.emitReserveDescDynamic(ts.slot_off, ts.stack_off, ts.elem_stride, .r9);
                        try e.a.pop(.r9);
                    }
                }
            }
            return loop_idx;
        }

        // Float numeric `for` loop fallback: refuse only if dynamic mixed int/float init+step.
        return error.Outside;
    }

    fn singleForCounterOff(f: *const q.FnPlan, loop_idx: u16) ?i32 {
        if (loop_idx == cfg.none_loop) return null;
        const lp = f.meta.loops[loop_idx];
        if (lp.kind != .for_num) return null;
        const p = f.meta.proto;
        const ext_reg = lp.for_base + 3;
        const nw = @import("call_closure_webs.zig").no_web;
        const ext_w = f.webs.readOf(lp.body_start, ext_reg);
        if (ext_w == nw) return null;
        if (f.web_reps[ext_w] != .int) return null;
        if (f.web_cell[ext_w] != null) return null;
        if (f.proto_id == 0 and f.main_web_off[ext_w] != 0) return null;
        if (lp.end_pc > lp.body_start and q.regWrittenInRange(p, ext_reg, lp.body_start, lp.end_pc - 1)) return null;
        return if (f.web_offs[ext_w] != 0) f.web_offs[ext_w] else f.reg_offs[ext_reg];
    }

    fn emitForLoop(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, pc_labels: []const L) !void {
        const body_lbl = pc_labels[cfg.jumpTarget(ins, pc)];
        const base = ins.a;
        const step_f = f.readFact(pc, base + 2);
        const loop_idx = f.meta.enclosing_loop[pc];
        const ext_w = if (loop_idx != cfg.none_loop) f.webs.readOf(f.meta.loops[loop_idx].body_start, base + 3) else @import("call_closure_webs.zig").no_web;
        const ext_in_loop_cell = (loop_idx != cfg.none_loop and f.loop_cell[loop_idx] != q.no_cell and
            ext_w != @import("call_closure_webs.zig").no_web and
            f.web_cell[ext_w] != null and f.web_cell[ext_w].?.cell_id == f.loop_cell[loop_idx]);
        const single_off = singleForCounterOff(f, loop_idx);

        if (single_off) |soff| {
            const disp = e.frameBase() + soff;
            if (e.cacheFind(.rbp, disp)) |sc| {
                try e.a.movRegReg(.rax, sc.reg);
            } else {
                try e.a.movRegMem(.rax, .rbp, disp);
            }
        } else {
            try e.loadRaw(f, base, .rax, null); // idx
        }
        try e.a.movRegMem(.rcx, .rbp, e.frameBase() + f.reg_offs[base + 1]); // limit (raw normalized int)
        if (step_f.exact != null and step_f.exact.? == 1) {
            // Common `step == 1` fast path: if idx < limit, idx += 1 and loop!
            try e.a.cmpRegReg(.rax, .rcx);
            const done = try e.a.label();
            try e.a.jcc(.ge, done);
            try e.a.incReg(.rax);
            if (single_off) |soff| {
                const disp = e.frameBase() + soff;
                if (e.cacheFind(.rbp, disp)) |dc| {
                    try e.a.movRegReg(dc.reg, .rax);
                } else {
                    try e.a.movMemReg(.rbp, disp, .rax);
                }
            } else {
                try e.storeVal(f, base, .int, .rax, null);
                if (!ext_in_loop_cell) {
                    try e.storeVal(f, base + 3, .int, .rax, null);
                }
            }
            try e.a.jmp(body_lbl);
            a_bind(e.a, done);
            return;
        }

        try e.a.movRegMem(.rdx, .rbp, e.frameBase() + f.reg_offs[base + 2]); // step (raw normalized int)
        const done = try e.a.label();
        try e.a.addRegReg(.rax, .rdx);
        try e.a.jcc(.o, done); // signed overflow ends loop cleanly per Lua 5.4!
        if (step_f.exact != null and step_f.exact.? > 0) {
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.g, done);
        } else if (step_f.exact != null and step_f.exact.? < 0) {
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.l, done);
        } else {
            const desc = try e.a.label();
            const cont = try e.a.label();
            try e.a.cmpRegImm32(.rdx, 0);
            try e.a.jcc(.l, desc);
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.g, done);
            try e.a.jmp(cont);
            a_bind(e.a, desc);
            try e.a.cmpRegReg(.rax, .rcx);
            try e.a.jcc(.l, done);
            a_bind(e.a, cont);
        }
        if (single_off) |soff| {
            const disp = e.frameBase() + soff;
            if (e.cacheFind(.rbp, disp)) |dc| {
                try e.a.movRegReg(dc.reg, .rax);
            } else {
                try e.a.movMemReg(.rbp, disp, .rax);
            }
        } else {
            try e.storeVal(f, base, .int, .rax, null);
            if (!ext_in_loop_cell) {
                try e.storeVal(f, base + 3, .int, .rax, null);
            }
        }
        try e.a.jmp(body_lbl);
        a_bind(e.a, done);
    }

    /// Emit `call` instruction. Returns `true` if it emitted an SCC tail-call `jmp` and consumed
    /// the immediately following `ret` instruction!
    fn remapFactoryFact(fs_opt: ?*const q.FactoryCallSite, fact: q.Fact) q.Fact {
        const fs = fs_opt orelse return fact;
        if ((fact.mask & q.closure_mask) == 0 or fs.map_len == 0) return fact;
        var out = fact;
        var new_cm: u64 = 0;
        var cm = fact.closures;
        while (cm != 0) {
            const base_cid: u8 = @intCast(@ctz(cm));
            cm &= cm - 1;
            var mapped: u8 = base_cid;
            for (0..fs.map_len) |mi| {
                if (fs.map_base_cid[mi] == base_cid) {
                    mapped = fs.map_cid[mi];
                    break;
                }
            }
            if (mapped < 64) new_cm |= (@as(u64, 1) << @intCast(mapped));
        }
        out.closures = new_cm;
        return out;
    }

    fn emitCall(
        e: *Emitter,
        f: *const q.FnPlan,
        pc: u32,
        ins: bc.Instr,
        last_mult: *MultState,
        caller_ret_abi: []const AbiSlot,
    ) !bool {
        _ = caller_ret_abi;
        const callee = f.readFact(pc, ins.a);

        // Compute argument register list (handling last-arg multret expansion!).
        var arg_regs: [q.max_params]u16 = undefined;
        var nargs: usize = 0;
        var mult_start: ?usize = null;
        const mult_in = last_mult.*;
        if (ins.b == bc.all_results) {
            const mb = mult_in.base orelse return error.Outside;
            const fixed_n: usize = mb - (ins.a + 1);
            for (0..fixed_n) |k| arg_regs[k] = ins.a + 1 + @as(u16, @intCast(k));
            for (0..mult_in.count) |k| arg_regs[fixed_n + k] = mb + @as(u16, @intCast(k));
            nargs = fixed_n + mult_in.count;
            mult_start = fixed_n;
        } else {
            nargs = ins.b;
            for (0..nargs) |k| arg_regs[k] = ins.a + 1 + @as(u16, @intCast(k));
        }

        // 1. Builtins (`print`, `io.write`, `tonumber`, `math.floor`, `math.abs`, `math.sqrt`)
        if (callee.special != .none) {
            switch (callee.special) {
                .print, .io_write => {
                    try e.emitPrint(f, arg_regs[0..nargs], callee.special == .print, mult_start, mult_in);
                    if (ins.c != bc.all_results) {
                        for (0..ins.c) |k| try e.storeNil(f, ins.a + @as(u16, @intCast(k)));
                        last_mult.base = null;
                    } else {
                        last_mult.* = .{ .base = ins.a, .off = f.multret_off, .count = 0, .min_count = 0, .is_dyn = false };
                        try e.a.movMemImm32(.rbp, e.frameBase() + f.multret_off + @as(i32, q.max_rets) * 16, 0);
                    }
                    return false;
                },
                .tonumber => {
                    try e.emitTonumber(f, pc, ins, arg_regs[0..nargs]);
                    if (ins.c == bc.all_results) {
                        last_mult.* = .{ .base = ins.a, .off = f.multret_off, .count = 1, .min_count = 1, .is_dyn = false };
                        last_mult.reps[0] = .tagged;
                    } else {
                        for (1..ins.c) |k| try e.storeNil(f, ins.a + @as(u16, @intCast(k)));
                        last_mult.base = null;
                    }
                    return false;
                },
                .floor => {
                    const out_rep = try e.emitMathFloor(f, pc, ins, arg_regs[0]);
                    if (ins.c == bc.all_results) {
                        last_mult.* = .{ .base = ins.a, .off = f.multret_off, .count = 1, .min_count = 1, .is_dyn = false };
                        last_mult.reps[0] = out_rep;
                    } else {
                        for (1..ins.c) |k| try e.storeNil(f, ins.a + @as(u16, @intCast(k)));
                        last_mult.base = null;
                    }
                    return false;
                },
                .abs => {
                    const out_rep = try e.emitMathAbs(f, pc, ins, arg_regs[0]);
                    if (ins.c == bc.all_results) {
                        last_mult.* = .{ .base = ins.a, .off = f.multret_off, .count = 1, .min_count = 1, .is_dyn = false };
                        last_mult.reps[0] = out_rep;
                    } else {
                        for (1..ins.c) |k| try e.storeNil(f, ins.a + @as(u16, @intCast(k)));
                        last_mult.base = null;
                    }
                    return false;
                },
                .sqrt => {
                    try e.emitMathSqrt(f, pc, ins, arg_regs[0]);
                    if (ins.c == bc.all_results) {
                        last_mult.* = .{ .base = ins.a, .off = f.multret_off, .count = 1, .min_count = 1, .is_dyn = false };
                        last_mult.reps[0] = .float;
                    } else {
                        for (1..ins.c) |k| try e.storeNil(f, ins.a + @as(u16, @intCast(k)));
                        last_mult.base = null;
                    }
                    return false;
                },
                else => return error.Outside,
            }
        }

        // 2. Always-nil / always-non-callable call -> emit exact VM call error!
        // When `c_rep == .tagged` (e.g. `t[idx]()` on a number array that can also be OOB nil),
        // fall through to step 5 so the runtime tag chooses the exact VM error (`nil` vs `number` vs `boolean` vs `table`).
        const init_c_rep = f.readRep(pc, ins.a);
        if (callee.closures == 0 and init_c_rep != .tagged) {
            const type_name = callErrorTypeName(callee.mask);
            const fl = try e.addFault(f, pc, ins.a, try std.fmt.allocPrint(e.prog.mem, "attempt to call a {s} value", .{type_name}));
            try e.a.jmp(fl);
            if (ins.c == bc.all_results) {
                last_mult.* = .{ .base = ins.a, .off = f.multret_off, .count = 0, .is_dyn = false };
            } else {
                last_mult.base = null;
            }
            return false;
        }

        // 3. Check if this is an SCC tail call (`f.is_tail_call[pc]` and ALL candidate targets are in `f.scc_id`)!
        var can_scc_tail = (f.is_tail_call[pc] and f.scc_id != q.no_scc);
        if (can_scc_tail) {
            var cm = callee.closures;
            while (cm != 0) {
                const cid: u8 = @intCast(@ctz(cm));
                cm &= cm - 1;
                const tfn = &e.prog.fns[e.prog.closures[cid].proto_id];
                if (tfn.scc_id != f.scc_id) {
                    can_scc_tail = false;
                    break;
                }
            }
        }

        // 4. Direct singleton non-nil call fast path!
        if (callee.singleClosure()) |cid| {
            const cl = e.prog.closures[cid];
            const target = &e.prog.fns[cl.proto_id];
            const skipped_tail_ret = try e.emitDirectCallToTarget(f, pc, ins, cid, target, arg_regs[0..nargs], can_scc_tail, mult_start, mult_in, last_mult);
            return can_scc_tail or skipped_tail_ret;
        }

        // 5. Guarded small-set closure dispatch (`cmp/je` tag-switch + nil/non-callable fault guard)!
        e.prev_rax = null;
        e.prev_xmm0 = null;
        const done_lbl = try e.a.label();
        const nil_fl = try e.addFault(f, pc, ins.a, "attempt to call a nil value");
        const c_rep = f.readRep(pc, ins.a);

        // Load closure tag into `rcx` (and `env_ptr` into `r10` if `.closure_dyn`).
        // Using `rcx` (not `rbx`) keeps guarded small-set dispatch 100% `loop_gp_pool`-clean!
        switch (c_rep) {
            .closure_tag => {
                try e.loadRaw(f, ins.a, .rcx, null);
                try e.a.cmpRegImm32(.rcx, 0);
                try e.a.jcc(.e, nil_fl);
            },
            .closure_dyn => {
                try e.loadRaw(f, ins.a, .rcx, .r10);
                try e.a.cmpRegImm32(.rcx, 0);
                try e.a.jcc(.e, nil_fl);
            },
            .tagged => {
                try e.loadTagged(f, ins.a); // rax=payload, rdx=tag
                try e.a.cmpRegImm32(.rdx, 0);
                try e.a.jcc(.e, nil_fl);
                const is_cl = try e.a.label();
                try e.a.cmpRegImm32(.rdx, 4);
                try e.a.jcc(.e, is_cl);
                // Non-callable type! Emit exact VM error for number/boolean/table.
                if ((callee.mask & q.num_mask) != 0) {
                    const num_fl = try e.addFault(f, pc, ins.a, "attempt to call a number value");
                    try e.a.cmpRegImm32(.rdx, 1);
                    try e.a.jcc(.e, num_fl);
                    try e.a.cmpRegImm32(.rdx, 2);
                    try e.a.jcc(.e, num_fl);
                }
                if ((callee.mask & q.bool_mask) != 0) {
                    const bool_fl = try e.addFault(f, pc, ins.a, "attempt to call a boolean value");
                    try e.a.cmpRegImm32(.rdx, 3);
                    try e.a.jcc(.e, bool_fl);
                }
                if ((callee.mask & q.table_mask) != 0) {
                    const tbl_fl = try e.addFault(f, pc, ins.a, "attempt to call a table value");
                    try e.a.cmpRegImm32(.rdx, 5);
                    try e.a.jcc(.e, tbl_fl);
                }
                try e.a.jmp(nil_fl);
                a_bind(e.a, is_cl);
                try e.a.movRegReg(.r10, .rax);
                try e.a.shrRegImm8(.r10, 8);
                try e.a.movRegReg(.rcx, .rax);
                try e.a.andRegImm32(.rcx, 0xff);
                try e.a.cmpRegImm32(.rcx, 0);
                try e.a.jcc(.e, nil_fl);
            },
            else => {
                try e.a.jmp(nil_fl);
            },
        }

        // Tag-switch over all candidate `ClosureId`s in `callee.closures`!
        var cm = callee.closures;
        var last_target_mult = MultState{};
        var merged_mult = MultState{};
        var first_arm = true;

        // If `c_rep == .closure_dyn` (or `.tagged` carrying packed slab closures), save `r10` (`slab_idx`) across arg loads!
        const has_dyn_env = (c_rep == .closure_dyn or (c_rep == .tagged and e.prog.closureHasDynEnv(callee.closures)));
        while (cm != 0) {
            const cid: u8 = @intCast(@ctz(cm));
            cm &= cm - 1;
            const target = &e.prog.fns[e.prog.closures[cid].proto_id];
            const next_arm = try e.a.label();
            try e.a.cmpRegImm32(.rcx, @as(i32, cid) + 1);
            try e.a.jcc(.ne, next_arm);

            if (has_dyn_env) try e.a.push(.r10);
            _ = try e.emitDirectCallArm(f, pc, ins, cid, target, arg_regs[0..nargs], can_scc_tail, has_dyn_env, mult_start, mult_in, &last_target_mult, false);
            if (!can_scc_tail and ins.c == bc.all_results) {
                if (first_arm) {
                    merged_mult = last_target_mult;
                    first_arm = false;
                } else {
                    if (last_target_mult.count > merged_mult.count) merged_mult.count = last_target_mult.count;
                    if (last_target_mult.min_count < merged_mult.min_count) merged_mult.min_count = last_target_mult.min_count;
                    if (last_target_mult.is_dyn or !f.call_mult_is_fixed[pc]) merged_mult.is_dyn = true;
                    for (0..last_target_mult.count) |ri| {
                        merged_mult.facts[ri] = merged_mult.facts[ri].join(last_target_mult.facts[ri]);
                        merged_mult.reps[ri] = e.prog.repOf(merged_mult.facts[ri]);
                    }
                }
            }
            if (!can_scc_tail) try e.a.jmp(done_lbl);
            a_bind(e.a, next_arm);
        }
        try e.a.jmp(nil_fl);
        a_bind(e.a, done_lbl);

        if (!can_scc_tail and ins.c == bc.all_results) {
            last_mult.* = merged_mult;
            last_mult.base = ins.a;
        } else if (!can_scc_tail) {
            last_mult.base = null;
        }
        return can_scc_tail;
    }

    fn emitDirectCallToTarget(
        e: *Emitter,
        f: *const q.FnPlan,
        pc: u32,
        ins: bc.Instr,
        cid: u8,
        target: *const q.FnPlan,
        arg_regs: []const u16,
        is_scc_tail: bool,
        mult_start: ?usize,
        mult_in: MultState,
        out_mult: *MultState,
    ) anyerror!bool {
        const cl = e.prog.closures[cid];
        const has_dyn_env = (cl.env_kind == .slab_cell);
        if (has_dyn_env) {
            try e.loadRaw(f, ins.a, .rax, .r10);
            try e.a.push(.r10);
        }
        const skipped_tail_ret = try e.emitDirectCallArm(f, pc, ins, cid, target, arg_regs, is_scc_tail, has_dyn_env, mult_start, mult_in, out_mult, true);
        if (!is_scc_tail and !skipped_tail_ret) {
            if (ins.c == bc.all_results) {
                out_mult.base = ins.a;
            } else {
                out_mult.base = null;
            }
        }
        return skipped_tail_ret;
    }

    fn emitDirectCallArm(
        e: *Emitter,
        f: *const q.FnPlan,
        pc: u32,
        ins: bc.Instr,
        cid: u8,
        target: *const q.FnPlan,
        arg_regs: []const u16,
        is_scc_tail: bool,
        env_on_stack: bool,
        mult_start: ?usize,
        mult_in: MultState,
        out_mult: *MultState,
        allow_inline_tail_fwd: bool,
    ) anyerror!bool {
        const cl = e.prog.closures[cid];
        const tp = target.meta.proto;

        // Bounded non-recursive call inlining fast path (zero call/ret/frame overhead)!
        const cur_depth: u8 = if (e.inline_ctx) |ic| ic.depth else 0;
        const can_inline = !is_scc_tail and
            !f.is_recursive and
            cur_depth < q.max_inline_depth and
            q.isInlineableTarget(e.prog, target, cl) and
            (e.inline_ctx != null or f.inline_scratch > 0);
        if (can_inline) {
            return try e.emitInlinedCall(f, pc, ins, cid, target, arg_regs, env_on_stack, mult_start, mult_in, out_mult, allow_inline_tail_fwd);
        }

        const has_hidden_rdi = target.takes_env or target.takes_out_cell;
        var param_abi: [q.max_params]AbiSlot = undefined;
        assignArgAbi(has_hidden_rdi, target.param_reps[0..tp.num_params], param_abi[0..tp.num_params], e.prog.ret_spill_off);

        for (0..tp.num_params) |pi| {
            const s = param_abi[pi];
            const dst_rep = target.param_reps[pi];
            if (dst_rep == .zero) continue;
            if (pi < arg_regs.len) {
                if (mult_start != null and pi >= mult_start.?) {
                    const mk = pi - mult_start.?;
                    try e.loadPairFromMem(.rbp, e.frameBase() + mult_in.off + @as(i32, @intCast(mk)) * 16, mult_in.reps[mk], mult_in.facts[mk], dst_rep, .rax, .r10, .r11);
                } else {
                    const ar = arg_regs[pi];
                    const src_rep = f.readRep(pc, ar);
                    const src_fact = f.readFact(pc, ar);
                    // Load into (rax, r10) — does NOT touch rsi, rdi, rdx, rcx, r8, r9, xmm0..7!
                    try e.loadArgPair(f, ar, src_rep, src_fact, dst_rep);
                }
                switch (s.w0) {
                    .none => {},
                    .gp => |r| try e.a.movRegReg(r, .rax),
                    .xmm => |xr| try e.a.movqXmmReg(xr, .rax),
                    .spill => |off| try e.a.movMemReg(.r12, off, .rax),
                }
                switch (s.w1) {
                    .none => {},
                    .gp => |r| try e.a.movRegReg(r, .r10),
                    .xmm => unreachable,
                    .spill => |off| try e.a.movMemReg(.r12, off, .r10),
                }
            } else {
                // Missing argument -> nil (0, 0)!
                switch (s.w0) {
                    .none => {},
                    .gp => |r| try e.a.xorRegReg(r, r),
                    .xmm => |xr| try e.a.xorpsRegReg(xr, xr),
                    .spill => |off| try e.a.movMemImm32(.r12, off, 0),
                }
                switch (s.w1) {
                    .none => {},
                    .gp => |r| try e.a.xorRegReg(r, r),
                    .xmm => unreachable,
                    .spill => |off| try e.a.movMemImm32(.r12, off, 0),
                }
            }
        }

        // Load hidden `rdi` (`env_ptr` or `out_cell_ptr`) AFTER args (so `rdi` is untouched!).
        if (env_on_stack) {
            try e.a.pop(.r11); // 0-based slab index
            if (cl.env_kind == .slab_cell) {
                const cell = &e.prog.cells[cl.cell_id];
                try e.a.movRegMem(.r10, .r12, cell.main_off + alloc.hot_ptr);
                try ops.emitScaledAddr(e.a, .rdi, .r10, .r11, @max(@as(u16, 8), cell.stride));
            } else if (cl.env_kind == .static_cell) {
                if (cl.static_off != 0) {
                    try e.a.movRegReg(.rdi, .r12);
                    try e.a.addRegImm32(.rdi, cl.static_off);
                } else if (callerEnvCell(f) == cl.cell_id) {
                    try e.a.movRegMem(.rdi, .rbp, -8);
                } else {
                    return error.Outside;
                }
            } else {
                try e.a.xorRegReg(.rdi, .rdi);
            }
        } else if (target.takes_env) {
            if (cl.env_kind == .static_cell) {
                if (cl.static_off != 0) {
                    try e.a.movRegReg(.rdi, .r12);
                    try e.a.addRegImm32(.rdi, cl.static_off);
                } else if (callerEnvCell(f) == cl.cell_id) {
                    try e.a.movRegMem(.rdi, .rbp, -8);
                } else {
                    return error.Outside;
                }
            } else if (cl.env_kind == .slab_cell and callerEnvCell(f) == cl.cell_id) {
                try e.a.movRegMem(.rdi, .rbp, -8);
            } else {
                try e.a.xorRegReg(.rdi, .rdi);
            }
        } else if (target.takes_out_cell) {
            const fs = e.prog.findFactorySite(f.proto_id, pc) orelse return error.Outside;
            try e.a.movRegReg(.rdi, .r12);
            try e.a.addRegImm32(.rdi, fs.static_off);
        }

        e.fn_needed[target.proto_id] = true;
        if (is_scc_tail) {
            // O(1)-stack tail-call jump directly into target's body (reusing our stack frame)!
            try e.a.jmp(e.fn_body[target.proto_id]);
            return false;
        }

        // Normal native `call` + record exact call-site return label for stack traceback!
        const ret_site_lbl = try e.a.label();
        try rt.call(e.a, e.fn_entry[target.proto_id]);
        e.a.bind(ret_site_lbl);
        const call_line: u32 = if (pc < f.meta.proto.spans.len) f.meta.proto.spans[pc].line else 1;
        const callee_orig = @import("../../src/bc_names.zig").originOf(f.meta.proto, pc, ins.a);
        var chain_buf: [q.max_inline_depth]fault.InlineFrame = undefined;
        try e.faults.recordCallSite(ret_site_lbl, call_line, e.faultName(f), if (callee_orig) |o| o.name else null, e.buildInlineChain(&chain_buf));

        // Unpack register-packed multi-value returns into caller's destination slots!
        var ret_abi: [q.max_rets]AbiSlot = undefined;
        assignRetAbi(target.ret_reps[0..target.max_rets_seen], ret_abi[0..target.max_rets_seen], e.prog.ret_spill_off);

        // Check if this call is a specialized factory call site (remapping returned closure tags!).
        const fs_opt = if (target.takes_out_cell) e.prog.findFactorySite(f.proto_id, pc) else null;

        const n_wanted: usize = if (ins.c == bc.all_results) target.max_rets_seen else ins.c;
        const is_dyn_ret = (target.fixed_rets == null);
        const dest_mult_off: i32 = if (f.call_mult_is_fixed[pc]) f.call_mult_off[pc] else f.multret_off;

        if (is_dyn_ret) try e.a.push(.r11);

        // Notice: `gp_ret_regs` = `{rax, rdx, rcx, r8, r9, r10}` — NONE of them is `.rbx`, `.rsi`, or `.rdi`!
        for (0..n_wanted) |ri| {
            const dst_reg: u16 = ins.a + @as(u16, @intCast(ri));
            const dst_rep = if (ins.c == bc.all_results) target.ret_reps[ri] else f.writeRep(pc, dst_reg);
            if (dst_rep == .zero) continue;
            if (ri >= target.max_rets_seen) {
                // Beyond callee's max returns -> nil!
                try e.storeNil(f, dst_reg);
                continue;
            }
            const s = ret_abi[ri];
            const src_rep = target.ret_reps[ri];
            const loc: RegAddr = if (ins.c == bc.all_results)
                .{ .base = .rbp, .disp = e.frameBase() + dest_mult_off + @as(i32, @intCast(ri)) * 16 }
            else
                try e.writeAddr(f, dst_reg, .rbx);

            // Handle dynamic return count: if `ri >= [rsp]` (saved r11), store nil!
            const write_nil = try e.a.label();
            const after_slot = try e.a.label();
            if (is_dyn_ret and ri >= target.min_rets) {
                try e.a.cmpQwordMemImm32(.rsp, 0, @intCast(ri));
                try e.a.jcc(.be, write_nil);
            }

            // Read w0 -> rsi, w1 -> rdi (neither is in gp_ret_regs!)
            if (src_rep == .zero) {
                const rf = target.ret_facts[ri];
                if (rf.exact) |k| {
                    try e.a.movRegImm64(.rsi, k);
                    try e.a.movRegImm32(.rdi, 1);
                } else if (rf.exact_f64) |bits| {
                    try e.a.movRegImm64(.rsi, @bitCast(bits));
                    try e.a.movRegImm32(.rdi, 2);
                } else if (rf.exact_bool) |b| {
                    try e.a.movRegImm32(.rsi, @intFromBool(b));
                    try e.a.movRegImm32(.rdi, 3);
                } else if (rf.singleClosure()) |base_cid| {
                    try e.a.movRegImm32(.rsi, @as(u32, base_cid) + 1);
                    try e.a.movRegImm32(.rdi, if (dst_rep == .closure_dyn) 0 else 4);
                } else {
                    try e.a.xorRegReg(.rsi, .rsi);
                    try e.a.xorRegReg(.rdi, .rdi);
                }
            } else {
                switch (s.w0) {
                    .none => try e.a.xorRegReg(.rsi, .rsi),
                    .gp => |r| try e.a.movRegReg(.rsi, r),
                    .xmm => |xr| try e.a.movqRegXmm(.rsi, xr),
                    .spill => |off| try e.a.movRegMem(.rsi, .r12, off),
                }
                switch (s.w1) {
                    .none => try e.a.xorRegReg(.rdi, .rdi),
                    .gp => |r| try e.a.movRegReg(.rdi, r),
                    .xmm => unreachable,
                    .spill => |off| try e.a.movRegMem(.rdi, .r12, off),
                }
            }

            // If specialized non-loop factory call, remap returned closure tag to this site's specialized cid!
            if (fs_opt) |fs| {
                if ((target.ret_facts[ri].mask & q.closure_mask) != 0 and fs.map_len > 0) {
                    if (target.ret_facts[ri].singleClosure()) |base_cid| {
                        for (0..fs.map_len) |mi| {
                            if (fs.map_base_cid[mi] == base_cid) {
                                try e.a.movRegImm32(.rsi, @as(u32, fs.map_cid[mi]) + 1);
                                break;
                            }
                        }
                    } else {
                        const remap_done = try e.a.label();
                        for (0..fs.map_len) |mi| {
                            const next_m = try e.a.label();
                            try e.a.cmpRegImm32(.rsi, @as(i32, fs.map_base_cid[mi]) + 1);
                            try e.a.jcc(.ne, next_m);
                            try e.a.movRegImm32(.rsi, @as(u32, fs.map_cid[mi]) + 1);
                            try e.a.jmp(remap_done);
                            a_bind(e.a, next_m);
                        }
                        a_bind(e.a, remap_done);
                    }
                }
            }

            // Write (rsi, rdi) to `loc` coerced to `dst_rep`!
            try e.a.movMemReg(loc.base, loc.disp, .rsi);
            switch (dst_rep) {
                .zero, .int, .float, .boolean, .closure_tag, .ptr => {},
                .closure_dyn => {
                    if (src_rep == .closure_dyn) {
                        try e.a.movMemReg(loc.base, loc.disp + 8, .rdi);
                    } else {
                        try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                    }
                },
                .tagged => {
                    switch (src_rep) {
                        .tagged, .zero => try e.a.movMemReg(loc.base, loc.disp + 8, .rdi),
                        .int => try e.a.movMemImm32(loc.base, loc.disp + 8, 1),
                        .float => try e.a.movMemImm32(loc.base, loc.disp + 8, 2),
                        .boolean => try e.a.movMemImm32(loc.base, loc.disp + 8, 3),
                        .closure_tag => {
                            const iz = try e.a.label();
                            const dn = try e.a.label();
                            try e.a.cmpRegImm32(.rsi, 0);
                            try e.a.jcc(.e, iz);
                            try e.a.movMemImm32(loc.base, loc.disp + 8, 4);
                            try e.a.jmp(dn);
                            a_bind(e.a, iz);
                            try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                            a_bind(e.a, dn);
                        },
                        .closure_dyn => {
                            const iz = try e.a.label();
                            const dn = try e.a.label();
                            try e.a.cmpRegImm32(.rsi, 0);
                            try e.a.jcc(.e, iz);
                            try e.a.shlRegImm8(.rdi, 8);
                            try e.a.orRegReg(.rsi, .rdi);
                            try e.a.movMemReg(loc.base, loc.disp, .rsi);
                            try e.a.movMemImm32(loc.base, loc.disp + 8, 4);
                            try e.a.jmp(dn);
                            a_bind(e.a, iz);
                            try e.a.movMemImm32(loc.base, loc.disp, 0);
                            try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                            a_bind(e.a, dn);
                        },
                        .ptr => try e.a.movMemImm32(loc.base, loc.disp + 8, 5),
                    }
                },
            }

            if (is_dyn_ret and ri >= target.min_rets) {
                try e.a.jmp(after_slot);
                a_bind(e.a, write_nil);
                try e.a.movMemImm32(loc.base, loc.disp, 0);
                if (dst_rep == .tagged or dst_rep == .closure_dyn) {
                    try e.a.movMemImm32(loc.base, loc.disp + 8, 0);
                }
                a_bind(e.a, after_slot);
            }
        }
        if (ins.c == bc.all_results) {
            if (!f.call_mult_is_fixed[pc]) {
                if (is_dyn_ret) {
                    try e.a.pop(.rax);
                    try e.a.movMemReg(.rbp, e.frameBase() + f.multret_off + @as(i32, q.max_rets) * 16, .rax);
                } else {
                    try e.a.movMemImm32(.rbp, e.frameBase() + f.multret_off + @as(i32, q.max_rets) * 16, target.max_rets_seen);
                }
            } else if (is_dyn_ret) {
                try e.a.addRegImm32(.rsp, 8);
            }
            out_mult.base = ins.a;
            out_mult.off = dest_mult_off;
            out_mult.count = target.max_rets_seen;
            out_mult.is_dyn = is_dyn_ret;
            for (0..target.max_rets_seen) |ri| {
                out_mult.reps[ri] = target.ret_reps[ri];
                out_mult.facts[ri] = remapFactoryFact(fs_opt, target.ret_facts[ri]);
            }
        } else if (is_dyn_ret) {
            try e.a.addRegImm32(.rsp, 8);
        }
        return false;
    }

    fn canReuseTailFrame(
        f: *const q.FnPlan,
        pc: usize,
        caller_fb: i32,
        ins: bc.Instr,
        cl: q.ClosureInstance,
        target: *const q.FnPlan,
        is_inline_tail: bool,
        caller_has_mem_env: bool,
    ) bool {
        if (!is_inline_tail or caller_has_mem_env or cl.env_kind == .slab_cell or f.has_local_tables) return false;
        if (ins.b == bc.all_results) return false;
        const tp = target.meta.proto;
        const nargs: usize = ins.b;
        const nw = @import("call_closure_webs.zig").no_web;
        // Verify parameter copy `pi = 0..tp.num_params-1` never clobbers a later argument `pj > pi`.
        for (0..tp.num_params) |pi| {
            const pw = target.webs.param_web[pi];
            const dst_rep: q.Rep = if (pw != nw) target.web_reps[pw] else .zero;
            if (dst_rep == .zero) continue;
            const dst_disp = caller_fb + (if (pw != nw and target.web_offs[pw] != 0) target.web_offs[pw] else target.reg_offs[pi]);
            const dst_end = dst_disp + dst_rep.byteSize();
            var pj: usize = pi + 1;
            while (pj < tp.num_params and pj < nargs) : (pj += 1) {
                const ar: u16 = ins.a + 1 + @as(u16, @intCast(pj));
                const srep = f.readRep(pc, ar);
                if (srep == .zero) continue;
                const sw = f.webs.readOf(pc, ar);
                if (sw != nw and f.web_cell[sw] != null) continue;
                if (f.proto_id == 0 and sw != nw and f.main_web_off[sw] != 0) continue;
                const src_disp = caller_fb + (if (sw != nw and f.web_offs[sw] != 0) f.web_offs[sw] else f.reg_offs[ar]);
                const src_end = src_disp + srep.byteSize();
                if (dst_disp < src_end and src_disp < dst_end) return false;
            }
        }
        return true;
    }

    fn emitInlinedCall(
        e: *Emitter,
        f: *const q.FnPlan,
        pc: u32,
        ins: bc.Instr,
        cid: u8,
        target: *const q.FnPlan,
        arg_regs: []const u16,
        env_on_stack: bool,
        mult_start: ?usize,
        mult_in: MultState,
        out_mult: *MultState,
        allow_inline_tail_fwd: bool,
    ) anyerror!bool {
        const cl = e.prog.closures[cid];
        const tp = target.meta.proto;
        const caller_fb = e.frameBase();
        const is_inline_tail = allow_inline_tail_fwd and e.inline_ctx != null and f.is_tail_call[pc];
        const caller_has_mem_env = if (e.inline_ctx) |ic| ic.has_mem_env else false;
        const child_fb = if (mult_start == null and canReuseTailFrame(f, pc, caller_fb, ins, cl, target, is_inline_tail, caller_has_mem_env))
            caller_fb
        else
            caller_fb - f.own_frame_size;
        const cur_depth: u8 = if (e.inline_ctx) |ic| ic.depth else 0;

        // Bind environment for inlined callee.
        var static_env_off: i32 = 0;
        var has_mem_env = false;
        if (cl.env_kind == .slab_cell) {
            has_mem_env = true;
            if (env_on_stack) {
                try e.a.pop(.r11);
                const cell = &e.prog.cells[cl.cell_id];
                try e.a.movRegMem(.r10, .r12, cell.main_off + alloc.hot_ptr);
                try ops.emitScaledAddr(e.a, .rax, .r10, .r11, @max(@as(u16, 8), cell.stride));
                try e.a.movMemReg(.rbp, child_fb - 8, .rax);
            } else {
                try e.a.movRegMem(.rax, .rbp, caller_fb - 8);
                try e.a.movMemReg(.rbp, child_fb - 8, .rax);
            }
        } else {
            if (env_on_stack) try e.a.addRegImm32(.rsp, 8);
            if (cl.env_kind == .static_cell) static_env_off = cl.static_off;
        }

        // Consume 1-slot basic-block forwarder for first argument (zero store-forwarding stall on `f(i % K)`!).
        const arg_pr = if (!has_mem_env and mult_start == null) e.prev_rax else null;
        const arg_px = if (!has_mem_env and mult_start == null) e.prev_xmm0 else null;
        e.prev_rax = null;
        e.prev_xmm0 = null;
        // Bind arguments directly into callee's frame slots (zero register ABI shuffling!).
        for (0..tp.num_params) |pi| {
            const pw = target.webs.param_web[pi];
            const raw_dst_rep: q.Rep = if (pw != @import("call_closure_webs.zig").no_web) target.web_reps[pw] else .zero;
            if (raw_dst_rep == .zero) continue;
            const dst_disp = child_fb + (if (pw != @import("call_closure_webs.zig").no_web and target.web_offs[pw] != 0) target.web_offs[pw] else target.reg_offs[pi]);
            const dst_rep = e.effSlotRep(target.proto_id, .rbp, dst_disp, raw_dst_rep);
            if (pi < arg_regs.len) {
                if (mult_start != null and pi >= mult_start.?) {
                    const mk = pi - mult_start.?;
                    const m_disp = caller_fb + mult_in.off + @as(i32, @intCast(mk)) * 16;
                    const m_rep = e.effSlotRep(f.proto_id, .rbp, m_disp, mult_in.reps[mk]);
                    const m_fact = e.effSlotFact(f.proto_id, .rbp, m_disp, mult_in.reps[mk], mult_in.facts[mk]);
                    if (mult_in.is_dyn and mk >= mult_in.min_count) {
                        const write_nil = try e.a.label();
                        const after = try e.a.label();
                        try e.a.cmpQwordMemImm32(.rbp, caller_fb + mult_in.off + @as(i32, q.max_rets) * 16, @intCast(mk));
                        try e.a.jcc(.be, write_nil);
                        try e.copySlot(.rbp, dst_disp, dst_rep, .rbp, m_disp, m_rep, m_fact);
                        try e.a.jmp(after);
                        a_bind(e.a, write_nil);
                        try e.storeZeroSlot(.rbp, dst_disp, dst_rep);
                        a_bind(e.a, after);
                    } else {
                        try e.copySlot(.rbp, dst_disp, dst_rep, .rbp, m_disp, m_rep, m_fact);
                    }
                } else {
                    const ar = arg_regs[pi];
                    const srep = e.effReadRep(f, pc, ar);
                    const sfact = e.effReadFact(f, pc, ar);
                    const s_slot = if (pi == 0) e.regStackSlot(f, pc, ar) else null;
                    if (pi == 0 and dst_rep == .int and srep == .int and slotEq(s_slot, arg_pr)) {
                        if (e.cacheFind(.rbp, dst_disp)) |dc| {
                            try e.a.movRegReg(dc.reg, .rax);
                        } else {
                            try e.a.movMemReg(.rbp, dst_disp, .rax);
                        }
                    } else if (pi == 0 and dst_rep == .float and srep == .float and slotEq(s_slot, arg_px)) {
                        if (e.cacheFind(.rbp, dst_disp)) |dc| {
                            try e.a.movapsRegReg(dc.reg, x.xmm0);
                        } else {
                            try e.a.movsdMemReg(.rbp, dst_disp, x.xmm0);
                        }
                    } else {
                        const s_loc = try e.regAddr(f, ar, .r10);
                        try e.copySlot(.rbp, dst_disp, dst_rep, s_loc.base, s_loc.disp, srep, sfact);
                    }
                }
            } else {
                try e.storeZeroSlot(.rbp, dst_disp, dst_rep);
            }
        }

        // Direct tail-call return forwarding inside an inlined callee (e.g. `passthrough -> mid -> leaf`),
        // INCLUDING when the outermost caller expects `all_results` (e.g. `combine(x, passthrough(...))`)!
        const dest_mult_off: i32 = if (f.call_mult_is_fixed[pc]) f.call_mult_off[pc] else f.multret_off;
        const done_lbl = if (is_inline_tail) e.inline_ctx.?.done_lbl else try e.a.label();
        const child_ctx: InlineCtx = if (is_inline_tail) .{
            .depth = cur_depth + 1,
            .frame_base = child_fb,
            .static_env_off = static_env_off,
            .has_mem_env = has_mem_env,
            .caller = e.inline_ctx.?.caller,
            .caller_call_ins = e.inline_ctx.?.caller_call_ins,
            .caller_call_pc = e.inline_ctx.?.caller_call_pc,
            .caller_frame_base = e.inline_ctx.?.caller_frame_base,
            .caller_mult_off = e.inline_ctx.?.caller_mult_off,
            .caller_mult_is_fixed = e.inline_ctx.?.caller_mult_is_fixed,
            .caller_ret_count = e.inline_ctx.?.caller_ret_count,
            .caller_ret_reps = e.inline_ctx.?.caller_ret_reps,
            .done_lbl = done_lbl,
            .out_mult = e.inline_ctx.?.out_mult,
        } else .{
            .depth = cur_depth + 1,
            .frame_base = child_fb,
            .static_env_off = static_env_off,
            .has_mem_env = has_mem_env,
            .caller = f,
            .caller_call_ins = ins,
            .caller_call_pc = pc,
            .caller_frame_base = caller_fb,
            .caller_mult_off = dest_mult_off,
            .caller_mult_is_fixed = f.call_mult_is_fixed[pc],
            .caller_ret_count = target.max_rets_seen,
            .caller_ret_reps = target.ret_reps,
            .done_lbl = done_lbl,
            .out_mult = out_mult,
        };

        const caller_line: u32 = if (pc < f.meta.proto.spans.len) f.meta.proto.spans[pc].line else 1;
        const callee_orig: ?[]const u8 = if (bc_names.originOf(f.meta.proto, pc, ins.a)) |orig| orig.name else null;
        const prev_ic = e.inline_ctx;
        const prev_pc = e.cur_pc;
        const prev_fl = e.inline_frame_len;
        if (e.inline_frame_len < q.max_inline_depth) {
            e.inline_frames[e.inline_frame_len] = .{
                .line = caller_line,
                .fn_name = e.faultName(f),
            };
            e.inline_callee_names[e.inline_frame_len] = callee_orig;
            e.inline_frame_len += 1;
        }
        e.inline_ctx = child_ctx;
        try e.emitBody(target, &.{});
        e.inline_frame_len = prev_fl;
        e.inline_ctx = prev_ic;
        e.cur_pc = prev_pc;
        e.bb_rax = null;
        e.bb_xmm0 = null;

        if (!is_inline_tail) {
            a_bind(e.a, done_lbl);
            if (ins.c == bc.all_results) {
                out_mult.base = ins.a;
                out_mult.off = dest_mult_off;
                out_mult.count = target.max_rets_seen;
                out_mult.min_count = target.min_rets;
                out_mult.is_dyn = (target.fixed_rets == null);
                for (0..target.max_rets_seen) |ri| {
                    out_mult.reps[ri] = target.ret_reps[ri];
                    out_mult.facts[ri] = target.ret_facts[ri];
                }
            }
        }
        return is_inline_tail;
    }

    fn emitInlineRet(
        e: *Emitter,
        f: *const q.FnPlan,
        ic: InlineCtx,
        ins: bc.Instr,
        last_mult: MultState,
    ) !void {
        var nret: usize = 0;
        var prefix: usize = 0;
        var src_regs: [q.max_rets]u16 = undefined;
        var src_reps: [q.max_rets]q.Rep = undefined;
        var src_facts: [q.max_rets]q.Fact = undefined;
        const is_mult_ret = (ins.b == bc.all_results);

        if (is_mult_ret) {
            const mb = last_mult.base orelse return error.Outside;
            prefix = mb - ins.a;
            for (0..prefix) |k| {
                src_regs[k] = ins.a + @as(u16, @intCast(k));
                src_reps[k] = e.effReadRep(f, e.cur_pc, src_regs[k]);
                src_facts[k] = e.effReadFact(f, e.cur_pc, src_regs[k]);
            }
            for (0..last_mult.count) |k| {
                src_regs[prefix + k] = mb + @as(u16, @intCast(k));
                src_reps[prefix + k] = last_mult.reps[k];
                src_facts[prefix + k] = last_mult.facts[k];
            }
            nret = prefix + last_mult.count;
        } else {
            nret = ins.b;
            for (0..nret) |k| {
                src_regs[k] = ins.a + @as(u16, @intCast(k));
                src_reps[k] = e.effReadRep(f, e.cur_pc, src_regs[k]);
                src_facts[k] = e.effReadFact(f, e.cur_pc, src_regs[k]);
            }
        }

        if (ic.caller_call_ins.c == bc.all_results) {
            const dst_mult_base = ic.caller_frame_base + ic.caller_mult_off;
            for (0..ic.caller_ret_count) |ri| {
                const raw_dst_rep = ic.caller_ret_reps[ri];
                if (raw_dst_rep == .zero) continue;
                const d_disp = dst_mult_base + @as(i32, @intCast(ri)) * 16;
                const dst_rep = e.effSlotRep(ic.caller.proto_id, .rbp, d_disp, raw_dst_rep);
                if (ri < nret) {
                    if (is_mult_ret and ri >= prefix) {
                        const mk = ri - prefix;
                        const m_disp = e.frameBase() + last_mult.off + @as(i32, @intCast(mk)) * 16;
                        const m_rep = e.effSlotRep(f.proto_id, .rbp, m_disp, src_reps[ri]);
                        const m_fact = e.effSlotFact(f.proto_id, .rbp, m_disp, src_reps[ri], src_facts[ri]);
                        if (last_mult.is_dyn and mk >= last_mult.min_count) {
                            const wn = try e.a.label();
                            const af = try e.a.label();
                            try e.a.cmpQwordMemImm32(.rbp, e.frameBase() + last_mult.off + @as(i32, q.max_rets) * 16, @intCast(mk));
                            try e.a.jcc(.be, wn);
                            try e.copySlot(.rbp, d_disp, dst_rep, .rbp, m_disp, m_rep, m_fact);
                            try e.a.jmp(af);
                            a_bind(e.a, wn);
                            try e.storeZeroSlot(.rbp, d_disp, dst_rep);
                            a_bind(e.a, af);
                        } else {
                            try e.copySlot(.rbp, d_disp, dst_rep, .rbp, m_disp, m_rep, m_fact);
                        }
                    } else {
                        const s_loc = try e.regAddr(f, src_regs[ri], .r10);
                        try e.copySlot(.rbp, d_disp, dst_rep, s_loc.base, s_loc.disp, src_reps[ri], src_facts[ri]);
                    }
                } else {
                    try e.storeZeroSlot(.rbp, d_disp, dst_rep);
                }
            }
            if (!ic.caller_mult_is_fixed) {
                if (is_mult_ret and last_mult.is_dyn) {
                    try e.a.movRegMem(.rax, .rbp, e.frameBase() + last_mult.off + @as(i32, q.max_rets) * 16);
                    if (prefix > 0) try e.a.addRegImm32(.rax, @intCast(prefix));
                    try e.a.movMemReg(.rbp, dst_mult_base + @as(i32, q.max_rets) * 16, .rax);
                } else {
                    try e.a.movMemImm32(.rbp, dst_mult_base + @as(i32, q.max_rets) * 16, @intCast(nret));
                }
            }
        } else {
            const wanted: usize = ic.caller_call_ins.c;
            for (0..wanted) |ri| {
                const dst_reg = ic.caller_call_ins.a + @as(u16, @intCast(ri));
                const dst_rep = e.effWriteRepAt(ic.caller, ic.caller_call_pc, dst_reg, ic.caller_frame_base);
                if (dst_rep == .zero) continue;
                const d_loc = try e.callerWriteAddr(ic, dst_reg, .r11);
                if (ri < nret) {
                    if (is_mult_ret and ri >= prefix) {
                        const mk = ri - prefix;
                        const m_disp = e.frameBase() + last_mult.off + @as(i32, @intCast(mk)) * 16;
                        const m_rep = e.effSlotRep(f.proto_id, .rbp, m_disp, src_reps[ri]);
                        const m_fact = e.effSlotFact(f.proto_id, .rbp, m_disp, src_reps[ri], src_facts[ri]);
                        if (last_mult.is_dyn and mk >= last_mult.min_count) {
                            const wn = try e.a.label();
                            const af = try e.a.label();
                            try e.a.cmpQwordMemImm32(.rbp, e.frameBase() + last_mult.off + @as(i32, q.max_rets) * 16, @intCast(mk));
                            try e.a.jcc(.be, wn);
                            try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .rbp, m_disp, m_rep, m_fact);
                            try e.a.jmp(af);
                            a_bind(e.a, wn);
                            try e.storeZeroSlot(d_loc.base, d_loc.disp, dst_rep);
                            a_bind(e.a, af);
                        } else {
                            try e.copySlot(d_loc.base, d_loc.disp, dst_rep, .rbp, m_disp, m_rep, m_fact);
                        }
                    } else {
                        const s_loc = try e.regAddr(f, src_regs[ri], .r10);
                        try e.copySlot(d_loc.base, d_loc.disp, dst_rep, s_loc.base, s_loc.disp, src_reps[ri], src_facts[ri]);
                    }
                } else {
                    try e.storeZeroSlot(d_loc.base, d_loc.disp, dst_rep);
                }
            }
        }
        if (ic.depth != 1 or e.cur_pc + 1 < f.meta.proto.code.len) {
            try e.a.jmp(ic.done_lbl);
        }
    }

    /// Load a value stored at `[base + disp]` with `src_rep` into `(w0_reg, w1_reg)` coerced to `dst_rep`.
    fn loadPairFromMem(
        e: *Emitter,
        base: x.Reg,
        disp: i32,
        src_rep: q.Rep,
        src_fact: q.Fact,
        dst_rep: q.Rep,
        w0_reg: x.Reg,
        w1_reg: x.Reg,
        tmp_reg: x.Reg,
    ) !void {
        switch (src_rep) {
            .zero => {
                if (src_fact.exact) |k| {
                    try e.a.movRegImm64(w0_reg, k);
                    try e.a.movRegImm32(w1_reg, 1);
                } else if (src_fact.exact_f64) |bits| {
                    try e.a.movRegImm64(w0_reg, @bitCast(bits));
                    try e.a.movRegImm32(w1_reg, 2);
                } else if (src_fact.exact_bool) |b| {
                    try e.a.movRegImm32(w0_reg, @intFromBool(b));
                    try e.a.movRegImm32(w1_reg, 3);
                } else if (src_fact.singleClosure()) |cid| {
                    try e.a.movRegImm32(w0_reg, @as(u32, cid) + 1);
                    try e.a.movRegImm32(w1_reg, if (dst_rep == .closure_dyn) 0 else 4);
                } else {
                    try e.a.xorRegReg(w0_reg, w0_reg);
                    try e.a.xorRegReg(w1_reg, w1_reg);
                }
            },
            .int, .float, .boolean, .closure_tag, .ptr => {
                try e.a.movRegMem(w0_reg, base, disp);
                if (dst_rep == .tagged) {
                    switch (src_rep) {
                        .int => try e.a.movRegImm32(w1_reg, 1),
                        .float => try e.a.movRegImm32(w1_reg, 2),
                        .boolean => try e.a.movRegImm32(w1_reg, 3),
                        .closure_tag => {
                            try e.a.xorRegReg(w1_reg, w1_reg);
                            try e.a.movRegImm32(tmp_reg, 4);
                            try e.a.cmpRegImm32(w0_reg, 0);
                            try e.a.cmovccRegReg(.ne, w1_reg, tmp_reg);
                        },
                        .ptr => try e.a.movRegImm32(w1_reg, 5),
                        else => unreachable,
                    }
                } else {
                    try e.a.xorRegReg(w1_reg, w1_reg);
                }
            },
            .closure_dyn => {
                try e.a.movRegMem(w0_reg, base, disp);
                try e.a.movRegMem(w1_reg, base, disp + 8);
                if (dst_rep == .tagged) {
                    try e.a.shlRegImm8(w1_reg, 8);
                    try e.a.orRegReg(w0_reg, w1_reg);
                    try e.a.xorRegReg(w1_reg, w1_reg);
                    try e.a.movRegImm32(tmp_reg, 4);
                    try e.a.cmpRegImm32(w0_reg, 0);
                    try e.a.cmovccRegReg(.ne, w1_reg, tmp_reg);
                }
            },
            .tagged => {
                try e.a.movRegMem(w0_reg, base, disp);
                try e.a.movRegMem(w1_reg, base, disp + 8);
            },
        }
    }

    /// Load argument register `ar` into `(rax, r10)` coerced to `dst_rep`.
    /// ONLY clobbers `rax, r10, r11` — NEVER touches `rdi, rsi, rdx, rcx, r8, r9` or `xmm0..7`!
    fn loadArgPair(e: *Emitter, f: *const q.FnPlan, ar: u16, src_rep: q.Rep, src_fact: q.Fact, dst_rep: q.Rep) !void {
        switch (src_rep) {
            .zero => {
                if (src_fact.exact) |k| {
                    try e.a.movRegImm64(.rax, k);
                    try e.a.movRegImm32(.r10, 1);
                } else if (src_fact.exact_f64) |bits| {
                    try e.a.movRegImm64(.rax, @bitCast(bits));
                    try e.a.movRegImm32(.r10, 2);
                } else if (src_fact.exact_bool) |b| {
                    try e.a.movRegImm32(.rax, @intFromBool(b));
                    try e.a.movRegImm32(.r10, 3);
                } else if (src_fact.singleClosure()) |cid| {
                    try e.a.movRegImm32(.rax, @as(u32, cid) + 1);
                    try e.a.movRegImm32(.r10, if (dst_rep == .closure_dyn) 0 else 4);
                } else {
                    try e.a.xorRegReg(.rax, .rax);
                    try e.a.xorRegReg(.r10, .r10);
                }
            },
            .int, .float, .boolean, .closure_tag, .ptr => {
                const loc = try e.regAddr(f, ar, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                if (dst_rep == .tagged) {
                    switch (src_rep) {
                        .int => try e.a.movRegImm32(.r10, 1),
                        .float => try e.a.movRegImm32(.r10, 2),
                        .boolean => try e.a.movRegImm32(.r10, 3),
                        .closure_tag => {
                            try e.a.xorRegReg(.r10, .r10);
                            try e.a.movRegImm32(.r11, 4);
                            try e.a.cmpRegImm32(.rax, 0);
                            try e.a.cmovccRegReg(.ne, .r10, .r11);
                        },
                        .ptr => try e.a.movRegImm32(.r10, 5),
                        else => unreachable,
                    }
                } else {
                    try e.a.xorRegReg(.r10, .r10);
                }
            },
            .closure_dyn => {
                const loc = try e.regAddr(f, ar, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.movRegMem(.r10, loc.base, loc.disp + 8);
                if (dst_rep == .tagged) {
                    try e.a.shlRegImm8(.r10, 8);
                    try e.a.orRegReg(.rax, .r10);
                    try e.a.xorRegReg(.r10, .r10);
                    try e.a.movRegImm32(.r11, 4);
                    try e.a.cmpRegImm32(.rax, 0);
                    try e.a.cmovccRegReg(.ne, .r10, .r11);
                }
            },
            .tagged => {
                const loc = try e.regAddr(f, ar, .r11);
                try e.a.movRegMem(.rax, loc.base, loc.disp);
                try e.a.movRegMem(.r10, loc.base, loc.disp + 8);
            },
        }
    }

    fn emitRet(
        e: *Emitter,
        f: *const q.FnPlan,
        ins: bc.Instr,
        ret_abi: []const AbiSlot,
        last_mult: MultState,
    ) !void {
        var nret: usize = 0;
        var prefix: usize = 0;
        var src_regs: [q.max_rets]u16 = undefined;
        var src_reps: [q.max_rets]q.Rep = undefined;
        var src_facts: [q.max_rets]q.Fact = undefined;
        const is_mult_ret = (ins.b == bc.all_results);

        if (is_mult_ret) {
            const mb = last_mult.base orelse return error.Outside;
            prefix = mb - ins.a;
            for (0..prefix) |k| {
                src_regs[k] = ins.a + @as(u16, @intCast(k));
                src_reps[k] = f.readRep(e.cur_pc, src_regs[k]);
                src_facts[k] = f.readFact(e.cur_pc, src_regs[k]);
            }
            for (0..last_mult.count) |k| {
                src_regs[prefix + k] = mb + @as(u16, @intCast(k));
                src_reps[prefix + k] = last_mult.reps[k];
                src_facts[prefix + k] = last_mult.facts[k];
            }
            nret = prefix + last_mult.count;
        } else {
            nret = ins.b;
            for (0..nret) |k| {
                src_regs[k] = ins.a + @as(u16, @intCast(k));
                src_reps[k] = f.readRep(e.cur_pc, src_regs[k]);
                src_facts[k] = f.readFact(e.cur_pc, src_regs[k]);
            }
        }

        // Load return values into `ret_abi` registers/spill slots.
        // Because `gp_ret_regs` = `{rax, rdx, rcx, r8, r9, r10}`, load into `(rsi, rdi)` first
        // (neither `rsi` nor `rdi` is in `gp_ret_regs`!), then move into the target return reg!
        for (0..f.max_rets_seen) |ri| {
            const s = ret_abi[ri];
            const dst_rep = f.ret_reps[ri];
            if (dst_rep == .zero) continue;
            if (ri < nret) {
                if (is_mult_ret and ri >= prefix) {
                    const mk = ri - prefix;
                    try e.loadPairFromMem(.rbp, e.frameBase() + last_mult.off + @as(i32, @intCast(mk)) * 16, src_reps[ri], src_facts[ri], dst_rep, .rsi, .rdi, .rbx);
                } else {
                    try e.loadRetPair(f, src_regs[ri], src_reps[ri], src_facts[ri], dst_rep);
                }
            } else {
                try e.a.xorRegReg(.rsi, .rsi);
                try e.a.xorRegReg(.rdi, .rdi);
            }
            switch (s.w0) {
                .none => {},
                .gp => |r| try e.a.movRegReg(r, .rsi),
                .xmm => |xr| try e.a.movqXmmReg(xr, .rsi),
                .spill => |off| try e.a.movMemReg(.r12, off, .rsi),
            }
            switch (s.w1) {
                .none => {},
                .gp => |r| try e.a.movRegReg(r, .rdi),
                .xmm => unreachable,
                .spill => |off| try e.a.movMemReg(.r12, off, .rdi),
            }
        }

        if (f.fixed_rets == null) {
            if (is_mult_ret and last_mult.is_dyn) {
                try e.a.movRegMem(.r11, .rbp, e.frameBase() + last_mult.off + @as(i32, q.max_rets) * 16);
                if (prefix > 0) try e.a.addRegImm32(.r11, @intCast(prefix));
            } else {
                try e.a.movRegImm32(.r11, @intCast(nret));
            }
        }

        // Standard epilogue
        try e.a.movRegReg(.rsp, .rbp);
        try e.a.pop(.rbp);
        try e.a.ret();
    }

    /// Load return value from `reg` into `(rsi, rdi)` coerced to `dst_rep`.
    /// ONLY clobbers `rsi, rdi, rbx` — NEVER touches `gp_ret_regs` (`rax, rdx, rcx, r8, r9, r10`) or `xmm0..5`!
    fn loadRetPair(e: *Emitter, f: *const q.FnPlan, reg: u16, src_rep: q.Rep, src_fact: q.Fact, dst_rep: q.Rep) !void {
        switch (src_rep) {
            .zero => {
                if (src_fact.exact) |k| {
                    try e.a.movRegImm64(.rsi, k);
                    try e.a.movRegImm32(.rdi, 1);
                } else if (src_fact.exact_f64) |bits| {
                    try e.a.movRegImm64(.rsi, @bitCast(bits));
                    try e.a.movRegImm32(.rdi, 2);
                } else if (src_fact.exact_bool) |b| {
                    try e.a.movRegImm32(.rsi, @intFromBool(b));
                    try e.a.movRegImm32(.rdi, 3);
                } else if (src_fact.singleClosure()) |cid| {
                    try e.a.movRegImm32(.rsi, @as(u32, cid) + 1);
                    try e.a.movRegImm32(.rdi, if (dst_rep == .closure_dyn) 0 else 4);
                } else {
                    try e.a.xorRegReg(.rsi, .rsi);
                    try e.a.xorRegReg(.rdi, .rdi);
                }
            },
            .int, .float, .boolean, .closure_tag, .ptr => {
                const loc = try e.regAddr(f, reg, .rbx);
                try e.a.movRegMem(.rsi, loc.base, loc.disp);
                if (dst_rep == .tagged) {
                    switch (src_rep) {
                        .int => try e.a.movRegImm32(.rdi, 1),
                        .float => try e.a.movRegImm32(.rdi, 2),
                        .boolean => try e.a.movRegImm32(.rdi, 3),
                        .closure_tag => {
                            try e.a.xorRegReg(.rdi, .rdi);
                            try e.a.movRegImm32(.rbx, 4);
                            try e.a.cmpRegImm32(.rsi, 0);
                            try e.a.cmovccRegReg(.ne, .rdi, .rbx);
                        },
                        .ptr => try e.a.movRegImm32(.rdi, 5),
                        else => unreachable,
                    }
                } else {
                    try e.a.xorRegReg(.rdi, .rdi);
                }
            },
            .closure_dyn => {
                const loc = try e.regAddr(f, reg, .rbx);
                try e.a.movRegMem(.rsi, loc.base, loc.disp);
                try e.a.movRegMem(.rdi, loc.base, loc.disp + 8);
                if (dst_rep == .tagged) {
                    try e.a.shlRegImm8(.rdi, 8);
                    try e.a.orRegReg(.rsi, .rdi);
                    try e.a.xorRegReg(.rdi, .rdi);
                    try e.a.movRegImm32(.rbx, 4);
                    try e.a.cmpRegImm32(.rsi, 0);
                    try e.a.cmovccRegReg(.ne, .rdi, .rbx);
                }
            },
            .tagged => {
                const loc = try e.regAddr(f, reg, .rbx);
                try e.a.movRegMem(.rsi, loc.base, loc.disp);
                try e.a.movRegMem(.rdi, loc.base, loc.disp + 8);
            },
        }
    }

    fn emitPrint(
        e: *Emitter,
        f: *const q.FnPlan,
        arg_regs: []const u16,
        add_newline: bool,
        mult_start: ?usize,
        mult_in: MultState,
    ) !void {
        const is_nested = (f.proto_id != 0);
        const done_args = try e.a.label();
        for (arg_regs, 0..) |ar, idx| {
            const is_mult_arg = (mult_start != null and idx >= mult_start.?);
            if (is_mult_arg and mult_in.is_dyn) {
                const mk = idx - mult_start.?;
                try e.a.cmpQwordMemImm32(.rbp, e.frameBase() + mult_in.off + @as(i32, q.max_rets) * 16, @intCast(mk));
                try e.a.jcc(.be, done_args);
            }
            if (add_newline and idx != 0) {
                if (is_nested) {
                    try e.a.push(.rbp);
                    try e.a.movRegReg(.rbp, .r12);
                    try rt.call(e.a, e.print.tab);
                    try e.a.pop(.rbp);
                } else {
                    try rt.call(e.a, e.print.tab);
                }
            }
            if (is_mult_arg) {
                const mk = idx - mult_start.?;
                try e.loadPairFromMem(.rbp, e.frameBase() + mult_in.off + @as(i32, @intCast(mk)) * 16, mult_in.reps[mk], mult_in.facts[mk], .tagged, .rax, .rdx, .r11);
            } else {
                const fact = f.readFact(e.cur_pc, ar);
                if (fact.mask == q.str_mask and fact.special == .none) {
                    const lbl = try e.literal(fact.text);
                    if (is_nested) {
                        try e.a.push(.rbp);
                        try e.a.movRegReg(.rbp, .r12);
                        try cli.span(e.a, lbl, fact.text.len);
                        try rt.call(e.a, e.print.span);
                        try e.a.pop(.rbp);
                    } else {
                        try cli.span(e.a, lbl, fact.text.len);
                        try rt.call(e.a, e.print.span);
                    }
                    continue;
                }
                try e.loadTagged(f, ar);
            }
            try e.a.movRegReg(.rdi, .rax);
            try e.a.push(.r12);
            if (is_nested) {
                try e.a.push(.rbp);
                try e.a.movRegReg(.rbp, .r12);
                try rt.call(e.a, e.show);
                try e.a.pop(.rbp);
            } else {
                try rt.call(e.a, e.show);
            }
            try e.a.pop(.r12);
        }
        a_bind(e.a, done_args);
        if (add_newline) {
            if (is_nested) {
                try e.a.push(.rbp);
                try e.a.movRegReg(.rbp, .r12);
                try rt.call(e.a, e.print.line);
                try e.a.pop(.rbp);
            } else {
                try rt.call(e.a, e.print.line);
            }
        }
    }

    fn emitStoreBuiltin(e: *Emitter, f: *const q.FnPlan, ins: bc.Instr, rep: q.Rep, val_reg: x.Reg, tag_reg: ?x.Reg) !void {
        if (ins.c == bc.all_results) {
            const moff = e.frameBase() + f.multret_off;
            try e.a.movMemReg(.rbp, moff, val_reg);
            if (rep == .tagged) {
                try e.a.movMemReg(.rbp, moff + 8, tag_reg.?);
            } else {
                try e.a.movMemImm32(.rbp, moff + 8, 0);
            }
            try e.a.movMemImm32(.rbp, moff + @as(i32, q.max_rets) * 16, 1);
        } else {
            try e.storeVal(f, ins.a, rep, val_reg, tag_reg);
        }
    }

    fn emitTonumber(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, arg_regs: []const u16) !void {
        e.parses = true;
        if (arg_regs.len == 0) {
            e.missing = true;
            const line: u32 = if (pc < f.meta.proto.spans.len) f.meta.proto.spans[pc].line else 1;
            try e.a.movRegImm32(.rcx, line);
            try e.a.movRegReg(.rbp, .r12);
            try e.a.jmp(e.l.failed);
            return;
        }
        const a0 = f.readFact(pc, arg_regs[0]);
        if (a0.special == .argv_slot) {
            const idx = a0.argv_idx orelse return error.Outside;
            if (idx < 1) {
                try e.a.xorRegReg(.rax, .rax);
                try e.a.xorRegReg(.rdx, .rdx);
                try e.emitStoreBuiltin(f, ins, .tagged, .rax, .rdx);
                return;
            }
            try e.a.movRegImm64(.rdi, idx);
            try e.a.xorRegReg(.rdx, .rdx);
            if (f.proto_id != 0) {
                try e.a.push(.rbp);
                try e.a.movRegReg(.rbp, .r12);
                try rt.call(e.a, e.l.argv);
                try e.a.pop(.rbp);
            } else {
                try rt.call(e.a, e.l.argv);
            }
            // `l.argv` -> `l.parse` returns payload in `rax`, tag in `rdx` (0=nil, 1=int, 2=float)!
            try e.emitStoreBuiltin(f, ins, .tagged, .rax, .rdx);
            return;
        }
        if (a0.mask == q.str_mask) {
            const lbl = try e.literal(a0.text);
            try cli.argument(e.a, lbl, a0.text.len);
            try e.a.xorRegReg(.rdx, .rdx);
            if (f.proto_id != 0) {
                try e.a.push(.rbp);
                try e.a.movRegReg(.rbp, .r12);
                try rt.call(e.a, e.l.parse);
                try e.a.pop(.rbp);
            } else {
                try rt.call(e.a, e.l.parse);
            }
            try e.emitStoreBuiltin(f, ins, .tagged, .rax, .rdx);
            return;
        }
        // Numeric argument passed to `tonumber(x)` -> identity!
        try e.loadTagged(f, arg_regs[0]);
        try e.emitStoreBuiltin(f, ins, .tagged, .rax, .rdx);
    }

    /// Inline x86-64-v3 `floor(xmm0)` -> `(rax, rdx)` (int tag 1 if in i64 range, else float tag 2).
    /// Only touches `rax, rcx, rdx, r10, xmm0` — 100% `loop_gp_pool`/`loop_xmm_pool`-clean!
    fn emitInlineFloorXmm0(e: *Emitter, need_tag: bool) !void {
        try rt.raw(e.a, &.{ 0xc4, 0xe3, 0x79, 0x0b, 0xc0, 9 }); // vroundsd xmm0, xmm0, xmm0, 9
        try e.a.cvttsd2siRegReg(.rax, x.xmm0);
        if (!need_tag) return;
        const int_res = try e.a.label();
        const done = try e.a.label();
        try e.a.cmpRegImm32(.rax, 1);
        try e.a.jcc(.no, int_res);
        try e.a.movqRegXmm(.rcx, x.xmm0);
        try e.a.movRegImm64(.r10, @bitCast(@as(u64, 0xc3e0000000000000)));
        try e.a.cmpRegReg(.rcx, .r10);
        try e.a.jcc(.e, int_res);
        try e.a.movRegReg(.rax, .rcx);
        try e.a.movRegImm32(.rdx, 2);
        try e.a.jmp(done);
        a_bind(e.a, int_res);
        try e.a.movRegImm32(.rdx, 1);
        a_bind(e.a, done);
    }

    fn emitMathFloor(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, arg0: u16) !q.Rep {
        const a0 = e.effReadFact(f, pc, arg0);
        if (a0.isPureInt()) {
            try e.loadRaw(f, arg0, .rax, null);
            try e.emitStoreBuiltin(f, ins, .int, .rax, null);
            return .int;
        }
        if (e.effReadVerKind(f, pc, arg0) == .int_or_nil) {
            try e.loadTagged(f, arg0);
            const fl = try e.addSimpleFault(f, pc, "bad argument #1 to 'floor' (number expected) at ");
            try e.a.cmpRegImm32(.rdx, 1);
            try e.a.jcc(.ne, fl);
            try e.emitStoreBuiltin(f, ins, .int, .rax, null);
            return .int;
        }
        if (a0.isPureFloat()) {
            try e.loadFloatToXmm(f, pc, arg0, x.xmm0);
            const dst_rep = if (ins.c == bc.all_results) q.Rep.tagged else e.effWriteRep(f, pc, ins.a);
            if (dst_rep == .int) {
                try e.emitInlineFloorXmm0(false);
                try e.emitStoreBuiltin(f, ins, .int, .rax, null);
                return .int;
            }
            try e.emitInlineFloorXmm0(true);
            try e.emitStoreBuiltin(f, ins, .tagged, .rax, .rdx);
            return .tagged;
        }
        // Dynamic `.tagged` math.floor (100% loop_gp_pool-clean + exact FaultTable traceback!)
        try e.loadTagged(f, arg0);
        const fl = try e.addSimpleFault(f, pc, "bad argument #1 to 'floor' (number expected) at ");
        const is_flt = try e.a.label();
        const done = try e.a.label();
        try e.a.cmpRegImm32(.rdx, 1);
        try e.a.jcc(.ne, is_flt);
        try e.a.jmp(done);
        a_bind(e.a, is_flt);
        try e.a.cmpRegImm32(.rdx, 2);
        try e.a.jcc(.ne, fl);
        try e.a.movqXmmReg(x.xmm0, .rax);
        try e.emitInlineFloorXmm0(true);
        a_bind(e.a, done);
        try e.emitStoreBuiltin(f, ins, .tagged, .rax, .rdx);
        return .tagged;
    }

    fn emitMathAbs(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, arg0: u16) !q.Rep {
        const a0 = e.effReadFact(f, pc, arg0);
        if (a0.isPureInt()) {
            try e.loadRaw(f, arg0, .rax, null);
            try e.a.movRegReg(.rcx, .rax);
            try e.a.negReg(.rcx);
            try e.a.cmpRegImm32(.rax, 0);
            try e.a.cmovccRegReg(.l, .rax, .rcx);
            try e.emitStoreBuiltin(f, ins, .int, .rax, null);
            return .int;
        }
        if (e.effReadVerKind(f, pc, arg0) == .int_or_nil) {
            try e.loadTagged(f, arg0);
            const fl = try e.addSimpleFault(f, pc, "bad argument #1 to 'abs' (number expected) at ");
            try e.a.cmpRegImm32(.rdx, 1);
            try e.a.jcc(.ne, fl);
            try e.a.movRegReg(.rcx, .rax);
            try e.a.negReg(.rcx);
            try e.a.cmpRegImm32(.rax, 0);
            try e.a.cmovccRegReg(.l, .rax, .rcx);
            try e.emitStoreBuiltin(f, ins, .int, .rax, null);
            return .int;
        }
        if (a0.isPureFloat()) {
            try e.loadFloatToXmm(f, pc, arg0, x.xmm0);
            try ops.emitFloatAbs(e.a, x.xmm0, .rcx);
            if (ins.c >= 1 and ins.c != bc.all_results and e.effWriteRep(f, pc, ins.a) == .float) {
                const d_loc = try e.writeAddr(f, ins.a, .r11);
                if (e.cacheFind(d_loc.base, d_loc.disp)) |dc| {
                    try e.a.movapsRegReg(dc.reg, x.xmm0);
                    return .float;
                }
            }
            try e.a.movqRegXmm(.rax, x.xmm0);
            try e.emitStoreBuiltin(f, ins, .float, .rax, null);
            return .float;
        }
        try e.loadTagged(f, arg0);
        const fl = try e.addSimpleFault(f, pc, "bad argument #1 to 'abs' (number expected) at ");
        const is_flt = try e.a.label();
        const done = try e.a.label();
        try e.a.cmpRegImm32(.rdx, 1);
        try e.a.jcc(.ne, is_flt);
        try e.a.movRegReg(.rcx, .rax);
        try e.a.negReg(.rcx);
        try e.a.cmpRegImm32(.rax, 0);
        try e.a.cmovccRegReg(.l, .rax, .rcx);
        try e.a.jmp(done);
        a_bind(e.a, is_flt);
        try e.a.cmpRegImm32(.rdx, 2);
        try e.a.jcc(.ne, fl);
        try e.a.movqXmmReg(x.xmm0, .rax);
        try ops.emitFloatAbs(e.a, x.xmm0, .rcx);
        try e.a.movqRegXmm(.rax, x.xmm0);
        a_bind(e.a, done);
        try e.emitStoreBuiltin(f, ins, .tagged, .rax, .rdx);
        return .tagged;
    }

    fn emitMathSqrt(e: *Emitter, f: *const q.FnPlan, pc: u32, ins: bc.Instr, arg0: u16) !void {
        const a0 = e.effReadFact(f, pc, arg0);
        if (a0.isPureInt()) {
            try e.loadRaw(f, arg0, .rax, null);
            try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
            try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
            if (ins.c >= 1 and ins.c != bc.all_results and e.effWriteRep(f, pc, ins.a) == .float) {
                const d_loc = try e.writeAddr(f, ins.a, .r11);
                if (e.cacheFind(d_loc.base, d_loc.disp)) |dc| {
                    try e.a.movapsRegReg(dc.reg, x.xmm0);
                    return;
                }
            }
            try e.a.movqRegXmm(.rax, x.xmm0);
            try e.emitStoreBuiltin(f, ins, .float, .rax, null);
            return;
        }
        if (e.effReadVerKind(f, pc, arg0) == .int_or_nil) {
            try e.loadTagged(f, arg0);
            const fl = try e.addSimpleFault(f, pc, "bad argument #1 to 'sqrt' (number expected) at ");
            try e.a.cmpRegImm32(.rdx, 1);
            try e.a.jcc(.ne, fl);
            try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
            try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
            if (ins.c >= 1 and ins.c != bc.all_results and e.effWriteRep(f, pc, ins.a) == .float) {
                const d_loc = try e.writeAddr(f, ins.a, .r11);
                if (e.cacheFind(d_loc.base, d_loc.disp)) |dc| {
                    try e.a.movapsRegReg(dc.reg, x.xmm0);
                    return;
                }
            }
            try e.a.movqRegXmm(.rax, x.xmm0);
            try e.emitStoreBuiltin(f, ins, .float, .rax, null);
            return;
        }
        if (a0.isPureFloat()) {
            if (e.effReadRep(f, pc, arg0) == .float) {
                const loc = try e.regAddr(f, arg0, .r11);
                if (e.cacheFind(loc.base, loc.disp)) |cs| {
                    try e.a.sqrtsdRegReg(x.xmm0, cs.reg);
                } else {
                    try e.loadRaw(f, arg0, .rax, null);
                    try e.a.movqXmmReg(x.xmm0, .rax);
                    try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
                }
            } else {
                try e.loadRaw(f, arg0, .rax, null);
                try e.a.movqXmmReg(x.xmm0, .rax);
                try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
            }
            if (ins.c >= 1 and ins.c != bc.all_results and e.effWriteRep(f, pc, ins.a) == .float) {
                const d_loc = try e.writeAddr(f, ins.a, .r11);
                if (e.cacheFind(d_loc.base, d_loc.disp)) |dc| {
                    try e.a.movapsRegReg(dc.reg, x.xmm0);
                    return;
                }
            }
            try e.a.movqRegXmm(.rax, x.xmm0);
            try e.emitStoreBuiltin(f, ins, .float, .rax, null);
            return;
        }
        try e.loadTagged(f, arg0);
        const fl = try e.addSimpleFault(f, pc, "bad argument #1 to 'sqrt' (number expected) at ");
        const is_flt = try e.a.label();
        const do_sqrt = try e.a.label();
        try e.a.cmpRegImm32(.rdx, 1);
        try e.a.jcc(.ne, is_flt);
        try e.a.cvtsi2sdRegReg(x.xmm0, .rax);
        try e.a.jmp(do_sqrt);
        a_bind(e.a, is_flt);
        try e.a.cmpRegImm32(.rdx, 2);
        try e.a.jcc(.ne, fl);
        try e.a.movqXmmReg(x.xmm0, .rax);
        a_bind(e.a, do_sqrt);
        try e.a.sqrtsdRegReg(x.xmm0, x.xmm0);
        try e.a.movqRegXmm(.rax, x.xmm0);
        try e.emitStoreBuiltin(f, ins, .float, .rax, null);
    }

    fn findRecip(e: *const Emitter, proto_id: u16, pc: u32) ?q.RecipSite {
        for (e.prog.recips[0..e.prog.recip_count]) |rc| {
            if (rc.proto_id == proto_id and rc.mod_pc == pc) return rc;
        }
        return null;
    }

    const CacheCand = struct {
        base: x.Reg,
        disp: i32,
        rep: q.Rep,
        reads: u16 = 0,
        writes: u16 = 0,
        first_read: bool = false,
        is_static_cell: bool = false,
        conflict: bool = false,
    };

    const ScanInlineRet = struct {
        caller: *const q.FnPlan,
        caller_call_ins: bc.Instr,
        caller_call_pc: usize,
        caller_frame_base: i32,
        caller_mult_off: i32,
        caller_mult_is_fixed: bool,
        caller_ret_count: u8,
        caller_ret_reps: [q.max_rets]q.Rep,
    };

    const ScanState = struct {
        loop_proto: u16,
        cands: [256]CacheCand = undefined,
        len: usize = 0,
        banned_ranges: [32]struct { base: x.Reg, lo: i32, hi: i32 } = undefined,
        banned_len: usize = 0,
        /// Set whenever any op in the loop invokes `Bodies`/`dense_loop_compare`/`emitGetIndex`
        /// (which clobber `rdi, rsi, r8, r9, xmm4`), narrowing the register pools to `{r13, r14, r15, rbx}` and `xmm5..xmm15`.
        uses_tagged_helper: bool = false,

        fn canon(self: *const ScanState, base: x.Reg) x.Reg {
            if (self.loop_proto == 0 and base == .r12) return .rbp;
            return base;
        }

        fn isInBannedRange(self: *const ScanState, cb: x.Reg, disp: i32) bool {
            for (self.banned_ranges[0..self.banned_len]) |r| {
                if (r.base == cb and disp >= r.lo and disp < r.hi) return true;
            }
            return false;
        }

        fn banRange(self: *ScanState, base: x.Reg, lo: i32, size: i32) bool {
            const cb = self.canon(base);
            const hi = lo + size;
            for (self.cands[0..self.len]) |*c| {
                if (c.base == cb and c.disp >= lo and c.disp < hi) c.conflict = true;
            }
            if (self.banned_len >= self.banned_ranges.len) return false;
            self.banned_ranges[self.banned_len] = .{ .base = cb, .lo = lo, .hi = hi };
            self.banned_len += 1;
            return true;
        }

        fn touch(self: *ScanState, base: x.Reg, disp: i32, rep: q.Rep, is_write: bool) bool {
            const cb = self.canon(base);
            if (cb != .rbp and cb != .r12) return false;
            if (rep == .zero) return true;
            if (self.isInBannedRange(cb, disp)) return true;
            if (rep == .tagged or rep == .closure_dyn) {
                if (!self.ban(cb, disp)) return false;
                if (!self.ban(cb, disp + 8)) return false;
                return true;
            }
            if (rep != .int and rep != .float) {
                return self.ban(cb, disp);
            }
            const static_cell = (base == .r12);
            for (self.cands[0..self.len]) |*c| {
                if (c.base == cb and c.disp == disp) {
                    if (c.rep != rep) c.conflict = true;
                    if (static_cell) c.is_static_cell = true;
                    if (is_write) c.writes +|= 1 else c.reads +|= 1;
                    return true;
                }
            }
            if (self.len >= self.cands.len) return false;
            self.cands[self.len] = .{
                .base = cb,
                .disp = disp,
                .rep = rep,
                .reads = if (is_write) 0 else 1,
                .writes = if (is_write) 1 else 0,
                .first_read = !is_write,
                .is_static_cell = static_cell,
                .conflict = false,
            };
            self.len += 1;
            return true;
        }

        fn ban(self: *ScanState, base: x.Reg, disp: i32) bool {
            const cb = self.canon(base);
            for (self.cands[0..self.len]) |*c| {
                if (c.base == cb and c.disp == disp) {
                    c.conflict = true;
                    return true;
                }
            }
            if (self.len >= self.cands.len) return false;
            self.cands[self.len] = .{
                .base = cb,
                .disp = disp,
                .rep = .zero,
                .conflict = true,
            };
            self.len += 1;
            return true;
        }
    };

    fn touchRegSlot(e: *const Emitter, st: *ScanState, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32, is_write: bool) bool {
        const rep = if (is_write) e.effWriteRepAt(f, pc, reg, frame_base) else e.effReadRepAt(f, pc, reg, frame_base);
        if (rep == .zero) return true;
        const web = if (is_write) f.webs.writeOf(f.meta.proto, pc, reg) else f.webs.readOf(pc, reg);
        if (web != @import("call_closure_webs.zig").no_web) {
            if (f.web_cell[web] != null) return false;
            if (f.proto_id == 0 and f.main_web_off[web] != 0) {
                return st.touch(.rbp, f.main_web_off[web], rep, is_write);
            }
            if (f.web_offs[web] != 0) {
                return st.touch(.rbp, frame_base + f.web_offs[web], rep, is_write);
            }
        }
        return st.touch(.rbp, frame_base + f.reg_offs[reg], rep, is_write);
    }

    fn scanLoopRange(
        e: *const Emitter,
        st: *ScanState,
        f: *const q.FnPlan,
        start_pc: usize,
        end_pc: usize,
        frame_base: i32,
        static_env_off: i32,
        depth: u8,
        inline_ret: ?ScanInlineRet,
    ) bool {
        const p = f.meta.proto;
        var last_mult_base: ?u16 = null;
        var last_mult_off: i32 = 0;
        var last_mult_is_fixed: bool = false;
        var last_mult_count: u8 = 0;
        var last_mult_reps: [q.max_rets]q.Rep = @splat(.zero);
        var pc: usize = start_pc;
        while (pc <= end_pc) : (pc += 1) {
            if (!p.dom.reachable(@intCast(pc))) continue;
            const ins = p.code[pc];
            switch (ins.op) {
                .load_nil, .load_bool, .load_int, .load_const => {
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                },
                .move => {
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                    if (q.isTruthyOrDefaultMove(p, pc)) pc += 1;
                },
                .get_global => {},
                .get_field => {
                    const tf = f.readFact(pc, ins.b);
                    if (tf.special == .none) {
                        if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                        if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                    }
                },
                .set_field => {
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.c, frame_base, false)) return false;
                },
                .get_index => {
                    const tf = f.readFact(pc, ins.b);
                    if (tf.special == .arg) return false;
                    st.uses_tagged_helper = true;
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.c, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                },
                .len => {
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                },
                .get_upval => {
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                    switch (f.upvals[ins.b]) {
                        .main_web => |w| {
                            const mf = &e.prog.fns[0];
                            const mrep = e.effSlotRep(0, .r12, mf.main_web_off[w], mf.web_reps[w]);
                            if (!st.touch(.r12, mf.main_web_off[w], mrep, false)) return false;
                        },
                        .const_closure => {},
                        .cell_field => |cf| {
                            if (static_env_off != 0) {
                                const dst_rep = e.effWriteRepAt(f, pc, ins.a, frame_base);
                                if (e.findStaticFactoryConst(static_env_off, cf.cell_id, cf.field_idx) != null and (dst_rep == .int or dst_rep == .tagged)) {
                                    // Materialized as immediate constant — no memory access to cache!
                                } else {
                                    const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                    const fdisp = static_env_off + @as(i32, @intCast(fld.offset));
                                    const frep = e.effSlotRep(0, .r12, fdisp, fld.rep);
                                    if (!st.touch(.r12, fdisp, frep, false)) return false;
                                }
                            }
                        },
                        .parent_cell_field => |pcf| {
                            for (e.prog.factory_sites[0..e.prog.factory_site_count]) |fs| {
                                if (e.prog.fns[fs.factory_proto].factory_cell == pcf.cell_id and fs.static_off != 0) {
                                    const stride: i32 = @max(@as(i32, 8), e.prog.cells[pcf.cell_id].stride);
                                    if (!st.banRange(.r12, fs.static_off, stride)) return false;
                                }
                            }
                        },
                    }
                },
                .set_upval => {
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, false)) return false;
                    switch (f.upvals[ins.b]) {
                        .main_web => |w| {
                            const mf = &e.prog.fns[0];
                            const mrep = e.effSlotRep(0, .r12, mf.main_web_off[w], mf.web_reps[w]);
                            if (!st.touch(.r12, mf.main_web_off[w], mrep, true)) return false;
                        },
                        .const_closure => return false,
                        .cell_field => |cf| {
                            if (static_env_off != 0) {
                                const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                const fdisp = static_env_off + @as(i32, @intCast(fld.offset));
                                const frep = e.effSlotRep(0, .r12, fdisp, fld.rep);
                                if (!st.touch(.r12, fdisp, frep, true)) return false;
                            }
                        },
                        .parent_cell_field => |pcf| {
                            for (e.prog.factory_sites[0..e.prog.factory_site_count]) |fs| {
                                if (e.prog.fns[fs.factory_proto].factory_cell == pcf.cell_id and fs.static_off != 0) {
                                    const stride: i32 = @max(@as(i32, 8), e.prog.cells[pcf.cell_id].stride);
                                    if (!st.banRange(.r12, fs.static_off, stride)) return false;
                                }
                            }
                        },
                    }
                },
                .close_upvalues, .loop => {},
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    const form = bc.arithFormOf(ins.op).?;
                    const l_fact = switch (form.shape) {
                        .rr, .rk => e.effReadFactAt(f, pc, ins.b, frame_base),
                        .kr => q.Fact.fromConst(p.constants[ins.c]) catch return false,
                    };
                    const r_fact = switch (form.shape) {
                        .rr => e.effReadFactAt(f, pc, ins.c, frame_base),
                        .rk => q.Fact.fromConst(p.constants[ins.c]) catch return false,
                        .kr => e.effReadFactAt(f, pc, ins.b, frame_base),
                    };
                    const l_rep = switch (form.shape) {
                        .rr, .rk => e.effReadRepAt(f, pc, ins.b, frame_base),
                        .kr => e.prog.repOf(l_fact),
                    };
                    const r_rep = switch (form.shape) {
                        .rr => e.effReadRepAt(f, pc, ins.c, frame_base),
                        .rk => e.prog.repOf(r_fact),
                        .kr => e.effReadRepAt(f, pc, ins.b, frame_base),
                    };
                    const l_vk: VerKind = switch (form.shape) {
                        .rr, .rk => e.effReadVerKindAt(f, pc, ins.b, frame_base),
                        .kr => if (l_fact.isPureInt()) .exact_int else .none,
                    };
                    const r_vk: VerKind = switch (form.shape) {
                        .rr => e.effReadVerKindAt(f, pc, ins.c, frame_base),
                        .rk => if (r_fact.isPureInt()) .exact_int else .none,
                        .kr => e.effReadVerKindAt(f, pc, ins.b, frame_base),
                    };
                    // Pure int/float ops and inline `int_or_nil` guards ONLY touch `rax, rcx, rdx, r10, r11, xmm0..xmm2`.
                    // `.tagged` arithmetic calls `Bodies` (clobbers `rdi, rsi, r8, r9, xmm4`) — keep
                    // LoopRegCache active on `{r13, r14, r15, rbx}` + `xmm5..xmm15` instead of bailing!
                    const pure_int = l_fact.isPureInt() and r_fact.isPureInt() and form.base != .div;
                    const int_or_nil_arith = (l_vk != .none and r_vk != .none and form.base != .div);
                    const pure_flt = l_fact.isPureNumeric() and r_fact.isPureNumeric() and
                        (l_fact.isPureFloat() or r_fact.isPureFloat() or form.base == .div) and
                        (form.base == .add or form.base == .sub or form.base == .mul or form.base == .div) and
                        (l_rep == .int or l_rep == .float or l_rep == .zero) and
                        (r_rep == .int or r_rep == .float or r_rep == .zero);
                    if (!pure_int and !pure_flt and !int_or_nil_arith) {
                        st.uses_tagged_helper = true;
                    }
                    if (form.shape == .rr or form.shape == .rk) {
                        if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    }
                    if (form.shape == .rr) {
                        if (!e.touchRegSlot(st, f, pc, ins.c, frame_base, false)) return false;
                    } else if (form.shape == .kr) {
                        if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    }
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                },
                .neg, .bnot, .not => {
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                },
                .eq, .ne, .lt, .le, .gt, .ge => {
                    const lf = e.effReadFactAt(f, pc, ins.b, frame_base);
                    const rf = e.effReadFactAt(f, pc, ins.c, frame_base);
                    const inline_ok = (lf.isPureNumeric() and rf.isPureNumeric());
                    if (!inline_ok) st.uses_tagged_helper = true;
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.c, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                },
                .eq_p, .ne_p, .eq_n, .ne_n => {
                    const lf = e.effReadFactAt(f, pc, ins.b, frame_base);
                    const konst: Value = if (ins.op == .eq_n or ins.op == .ne_n) Value.nil() else p.constants[ins.c];
                    const inline_ok = konst.isNil() or
                        (lf.isPureNumeric() and (konst.isInt() or konst.isFloat()));
                    if (!inline_ok) st.uses_tagged_helper = true;
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                },
                .jlt, .jle, .jgt, .jge, .jeq => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                    const lf = e.effReadFactAt(f, pc, ins.b, frame_base);
                    const rf = e.effReadFactAt(f, pc, ins.c, frame_base);
                    const inline_ok = (lf.isPureNumeric() and rf.isPureNumeric());
                    if (!inline_ok) st.uses_tagged_helper = true;
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                    if (!e.touchRegSlot(st, f, pc, ins.c, frame_base, false)) return false;
                },
                .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_n => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                    const lf = e.effReadFactAt(f, pc, ins.b, frame_base);
                    const konst: Value = if (ins.op == .jeq_n) Value.nil() else p.constants[ins.c];
                    const inline_ok = konst.isNil() or
                        (lf.isPureNumeric() and (konst.isInt() or konst.isFloat()));
                    if (!inline_ok) st.uses_tagged_helper = true;
                    if (!e.touchRegSlot(st, f, pc, ins.b, frame_base, false)) return false;
                },
                .jmp => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                },
                .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                    if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, false)) return false;
                },
                .for_loop => {
                    if (depth != 0 or pc != end_pc) return false;
                    const li = f.meta.enclosing_loop[pc];
                    if (singleForCounterOff(f, li)) |soff| {
                        if (!st.touch(.rbp, frame_base + soff, .int, false)) return false;
                        if (!st.touch(.rbp, frame_base + soff, .int, true)) return false;
                    } else {
                        if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, false)) return false;
                        if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, true)) return false;
                        if (!e.touchRegSlot(st, f, pc, ins.a + 3, frame_base, true)) return false;
                    }
                },
                .call => {
                    const cf = f.readFact(pc, ins.a);
                    if (cf.special != .none) {
                        // Allow register-clean inline math builtins (`abs`, `sqrt`, `floor`) on int, float, or tagged!
                        if (ins.b != 1) return false;
                        const ok_builtin = switch (cf.special) {
                            .abs, .sqrt, .floor => true,
                            else => false,
                        };
                        if (!ok_builtin) return false;
                        if (!e.touchRegSlot(st, f, pc, ins.a + 1, frame_base, false)) return false;
                        if (ins.c == bc.all_results) {
                            if (f.multret_off != 0) {
                                if (!st.banRange(.rbp, frame_base + f.multret_off, @as(i32, q.max_rets) * 16 + 8)) return false;
                            }
                            last_mult_base = ins.a;
                            last_mult_off = f.multret_off;
                            last_mult_is_fixed = false;
                            last_mult_count = 1;
                        } else {
                            for (0..ins.c) |ri| {
                                if (!e.touchRegSlot(st, f, pc, ins.a + @as(u16, @intCast(ri)), frame_base, true)) return false;
                            }
                            last_mult_base = null;
                        }
                        continue;
                    }
                    if (cf.closures == 0) {
                        // Always-faulting call (`attempt to call a nil/number/... value`) never returns!
                        if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, false)) return false;
                        continue;
                    }
                    if (depth >= q.max_inline_depth) return false;
                    if (depth == 0 and f.inline_scratch == 0) return false;

                    const is_singleton = (cf.singleClosure() != null);
                    if (!is_singleton) {
                        if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, false)) return false;
                    }
                    // Verify ALL candidate closures at this call site are inlineable!
                    {
                        var cm_chk = cf.closures;
                        while (cm_chk != 0) {
                            const cid: u8 = @intCast(@ctz(cm_chk));
                            cm_chk &= cm_chk - 1;
                            const cl = e.prog.closures[cid];
                            const target = &e.prog.fns[cl.proto_id];
                            if (!q.isInlineableTarget(e.prog, target, cl)) return false;
                        }
                    }

                    // Record reads of fixed caller arg registers + fixed multret slots
                    if (ins.b == bc.all_results) {
                        const mb = last_mult_base orelse return false;
                        const prefix = mb - (ins.a + 1);
                        for (0..prefix) |k| {
                            if (!e.touchRegSlot(st, f, pc, ins.a + 1 + @as(u16, @intCast(k)), frame_base, false)) return false;
                        }
                        if (last_mult_is_fixed) {
                            for (0..last_mult_count) |mk| {
                                const mdisp = frame_base + last_mult_off + @as(i32, @intCast(mk)) * 16;
                                if (!st.touch(.rbp, mdisp, e.effSlotRep(f.proto_id, .rbp, mdisp, last_mult_reps[mk]), false)) return false;
                            }
                        }
                    } else {
                        for (0..ins.b) |k| {
                            if (!e.touchRegSlot(st, f, pc, ins.a + 1 + @as(u16, @intCast(k)), frame_base, false)) return false;
                        }
                    }

                    const is_inline_tail = (is_singleton and depth > 0 and f.is_tail_call[pc]);
                    if (!is_inline_tail and ins.c == bc.all_results and !f.call_mult_is_fixed[pc] and f.multret_off != 0) {
                        if (!st.banRange(.rbp, frame_base + f.multret_off, @as(i32, q.max_rets) * 16 + 8)) return false;
                    }
                    const dest_mult_off: i32 = if (f.call_mult_is_fixed[pc]) f.call_mult_off[pc] else f.multret_off;

                    var max_ret_k: u8 = 0;
                    var merged_ret_reps: [q.max_rets]q.Rep = @splat(.zero);
                    var cm = cf.closures;
                    while (cm != 0) {
                        const cid: u8 = @intCast(@ctz(cm));
                        cm &= cm - 1;
                        const cl = e.prog.closures[cid];
                        const target = &e.prog.fns[cl.proto_id];
                        if (cl.env_kind == .slab_cell) {
                            if (!e.touchRegSlot(st, f, pc, ins.a, frame_base, false)) return false;
                        }
                        const child_fb = if (canReuseTailFrame(f, pc, frame_base, ins, cl, target, is_inline_tail, false))
                            frame_base
                        else
                            frame_base - f.own_frame_size;
                        if (cl.env_kind == .slab_cell) {
                            if (!st.ban(.rbp, child_fb - 8)) return false;
                        }
                        const child_env: i32 = if (cl.env_kind == .static_cell) cl.static_off else 0;
                        const tp = target.meta.proto;
                        for (0..tp.num_params) |pi| {
                            const pw = target.webs.param_web[pi];
                            const raw_prep: q.Rep = if (pw != @import("call_closure_webs.zig").no_web) target.web_reps[pw] else .zero;
                            if (raw_prep != .zero) {
                                const p_off = if (pw != @import("call_closure_webs.zig").no_web and target.web_offs[pw] != 0) target.web_offs[pw] else target.reg_offs[pi];
                                const prep = e.effSlotRep(target.proto_id, .rbp, child_fb + p_off, raw_prep);
                                if (!st.touch(.rbp, child_fb + p_off, prep, true)) return false;
                            }
                        }
                        const child_ret: ScanInlineRet = if (is_inline_tail) inline_ret.? else .{
                            .caller = f,
                            .caller_call_ins = ins,
                            .caller_call_pc = pc,
                            .caller_frame_base = frame_base,
                            .caller_mult_off = dest_mult_off,
                            .caller_mult_is_fixed = f.call_mult_is_fixed[pc],
                            .caller_ret_count = target.max_rets_seen,
                            .caller_ret_reps = target.ret_reps,
                        };
                        if (!e.scanLoopRange(st, target, 0, tp.code.len - 1, child_fb, child_env, depth + 1, child_ret)) return false;
                        if (target.max_rets_seen > max_ret_k) max_ret_k = target.max_rets_seen;
                        for (0..target.max_rets_seen) |ri| merged_ret_reps[ri] = target.ret_reps[ri];
                    }
                    if (!is_inline_tail) {
                        if (ins.c != bc.all_results) {
                            for (0..ins.c) |ri| {
                                if (!e.touchRegSlot(st, f, pc, ins.a + @as(u16, @intCast(ri)), frame_base, true)) return false;
                            }
                            last_mult_base = null;
                        } else {
                            last_mult_base = ins.a;
                            last_mult_off = dest_mult_off;
                            last_mult_is_fixed = f.call_mult_is_fixed[pc];
                            last_mult_count = max_ret_k;
                            last_mult_reps = merged_ret_reps;
                        }
                    } else {
                        pc += 1;
                    }
                },
                .ret => {
                    if (depth == 0) return false;
                    if (ins.b != bc.all_results) {
                        for (0..ins.b) |k| {
                            if (!e.touchRegSlot(st, f, pc, ins.a + @as(u16, @intCast(k)), frame_base, false)) return false;
                        }
                    } else if (last_mult_base) |mb| {
                        const prefix = mb - ins.a;
                        for (0..prefix) |k| {
                            if (!e.touchRegSlot(st, f, pc, ins.a + @as(u16, @intCast(k)), frame_base, false)) return false;
                        }
                        if (last_mult_is_fixed) {
                            for (0..last_mult_count) |mk| {
                                const mdisp = frame_base + last_mult_off + @as(i32, @intCast(mk)) * 16;
                                if (!st.touch(.rbp, mdisp, e.effSlotRep(f.proto_id, .rbp, mdisp, last_mult_reps[mk]), false)) return false;
                            }
                        }
                    }
                    if (inline_ret) |ir| {
                        if (ir.caller_call_ins.c == bc.all_results and ir.caller_mult_is_fixed) {
                            for (0..ir.caller_ret_count) |ri| {
                                const rdisp = ir.caller_frame_base + ir.caller_mult_off + @as(i32, @intCast(ri)) * 16;
                                if (!st.touch(.rbp, rdisp, e.effSlotRep(ir.caller.proto_id, .rbp, rdisp, ir.caller_ret_reps[ri]), true)) return false;
                            }
                        }
                    }
                },
                else => return false,
            }
        }
        return true;
    }

    const VerCand = struct {
        scope: u16,
        base: x.Reg,
        disp: i32,
        kind: VerKind,
        live_in: bool,
        live_out: bool,
        banned: bool = false,
        useful: bool = false,
    };

    const VerState = struct {
        loop_proto: u16,
        body_start: usize,
        end_pc: usize,
        cands: [256]VerCand = undefined,
        len: usize = 0,
        banned_ranges: [512]struct { scope: u16, base: x.Reg, lo: i32, hi: i32 } = undefined,
        banned_len: usize = 0,
        changed: bool = false,

        fn canon(self: *const VerState, base: x.Reg) x.Reg {
            if (self.loop_proto == 0 and base == .r12) return .rbp;
            return base;
        }

        fn scopeOf(self: *const VerState, proto_id: u16, base: x.Reg) u16 {
            if (base == .r12 or proto_id == self.loop_proto) return 0xffff;
            return proto_id;
        }

        fn mergeVer(a: VerKind, b: VerKind) VerKind {
            if (a == .none or b == .none) return .none;
            if (a == .int_or_nil or b == .int_or_nil) return .int_or_nil;
            return .exact_int;
        }

        fn isInBannedRange(self: *const VerState, sc: u16, cb: x.Reg, disp: i32, size: i32) bool {
            const hi = disp + size;
            for (self.banned_ranges[0..self.banned_len]) |br| {
                if (br.scope == sc and br.base == cb and disp < br.hi and br.lo < hi) return true;
            }
            return false;
        }

        fn banRange(self: *VerState, proto_id: u16, base: x.Reg, lo: i32, size: i32) bool {
            const cb = self.canon(base);
            if (cb != .rbp and cb != .r12) return false;
            const sc = self.scopeOf(proto_id, base);
            const hi = lo + size;
            for (self.cands[0..self.len]) |*c| {
                if (c.scope == sc and c.base == cb and c.disp < hi and lo < c.disp + 16) {
                    c.banned = true;
                    c.kind = .none;
                }
            }
            for (self.banned_ranges[0..self.banned_len]) |br| {
                if (br.scope == sc and br.base == cb and br.lo <= lo and br.hi >= hi) return true;
            }
            if (self.banned_len >= self.banned_ranges.len) return false;
            self.banned_ranges[self.banned_len] = .{ .scope = sc, .base = cb, .lo = lo, .hi = hi };
            self.banned_len += 1;
            return true;
        }

        fn registerSlot(self: *VerState, proto_id: u16, base: x.Reg, disp: i32, rep: q.Rep, fact: q.Fact, live_in: bool, live_out: bool) bool {
            const cb = self.canon(base);
            if (cb != .rbp and cb != .r12) return false;
            if (rep == .zero) return true;
            const sc = self.scopeOf(proto_id, base);
            const sz: i32 = @intCast(rep.byteSize());
            if (rep != .tagged) {
                return self.banRange(proto_id, base, disp, sz);
            }
            var partial_conflict = self.isInBannedRange(sc, cb, disp, 16);
            for (self.cands[0..self.len]) |*c| {
                if (c.scope == sc and c.base == cb and c.disp != disp and c.disp < disp + 16 and disp < c.disp + 16) {
                    c.banned = true;
                    c.kind = .none;
                    partial_conflict = true;
                }
            }
            for (self.cands[0..self.len]) |*c| {
                if (c.scope == sc and c.base == cb and c.disp == disp) {
                    c.live_in = c.live_in or live_in;
                    c.live_out = c.live_out or live_out;
                    if (partial_conflict) {
                        c.banned = true;
                        c.kind = .none;
                    }
                    return true;
                }
            }
            if (self.len >= self.cands.len) return false;
            const init_kind: VerKind = if (partial_conflict)
                .none
            else if ((fact.mask & q.int_mask) != 0)
                .exact_int
            else if (fact.mask == q.nil_mask)
                .int_or_nil
            else
                .none;
            self.cands[self.len] = .{
                .scope = sc,
                .base = cb,
                .disp = disp,
                .kind = init_kind,
                .live_in = live_in,
                .live_out = live_out,
                .banned = partial_conflict,
            };
            self.len += 1;
            return true;
        }

        fn kindOf(self: *const VerState, proto_id: u16, base: x.Reg, disp: i32) VerKind {
            const cb = self.canon(base);
            const sc = self.scopeOf(proto_id, base);
            for (self.cands[0..self.len]) |c| {
                if (c.scope == sc and c.base == cb and c.disp == disp) {
                    return if (c.banned) .none else c.kind;
                }
            }
            return .none;
        }

        fn weaken(self: *VerState, proto_id: u16, base: x.Reg, disp: i32, req: VerKind) void {
            const cb = self.canon(base);
            const sc = self.scopeOf(proto_id, base);
            for (self.cands[0..self.len]) |*c| {
                if (c.scope == sc and c.base == cb and c.disp == disp) {
                    if (c.banned or c.kind == .none) return;
                    const nk = mergeVer(c.kind, req);
                    if (nk != c.kind) {
                        c.kind = nk;
                        self.changed = true;
                    }
                    return;
                }
            }
        }

        fn markUseful(self: *VerState, proto_id: u16, base: x.Reg, disp: i32) void {
            const cb = self.canon(base);
            const sc = self.scopeOf(proto_id, base);
            for (self.cands[0..self.len]) |*c| {
                if (c.scope == sc and c.base == cb and c.disp == disp) {
                    if (!c.banned and c.kind != .none) c.useful = true;
                    return;
                }
            }
        }
    };

    fn verFactKind(fact: q.Fact) VerKind {
        if (fact.isPureInt()) return .exact_int;
        if (fact.isPureNil()) return .int_or_nil;
        return .none;
    }

    fn verConstKind(v: Value) VerKind {
        if (v.isInt()) return .exact_int;
        if (v.isNil()) return .int_or_nil;
        return .none;
    }

    fn collectVerReg(e: *const Emitter, st: *VerState, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32, depth: u8, is_write: bool) bool {
        _ = e;
        const rep = if (is_write) f.writeRep(pc, reg) else f.readRep(pc, reg);
        if (rep == .zero) return true;
        const nw = @import("call_closure_webs.zig").no_web;
        const w = if (is_write) f.webs.writeOf(f.meta.proto, pc, reg) else f.webs.readOf(pc, reg);
        const fact: q.Fact = if (w != nw) f.web_facts[w] else f.readFact(pc, reg);
        if (w != nw) {
            if (f.web_cell[w] != null) return false;
            if (f.proto_id == 0 and f.main_web_off[w] != 0) {
                return st.registerSlot(0, .rbp, f.main_web_off[w], rep, fact, true, true);
            }
            if (f.web_offs[w] != 0) {
                const r = f.webs.web_reg[w];
                const li = (depth == 0 and f.webs.readOf(st.body_start, r) == w);
                const lo = (depth == 0 and st.end_pc + 1 < f.meta.proto.code.len and f.webs.readOf(st.end_pc + 1, r) == w);
                return st.registerSlot(f.proto_id, .rbp, frame_base + f.web_offs[w], rep, fact, li, lo);
            }
        }
        return st.registerSlot(f.proto_id, .rbp, frame_base + f.reg_offs[reg], rep, fact, depth == 0, depth == 0);
    }

    fn collectVerRange(
        e: *const Emitter,
        st: *VerState,
        f: *const q.FnPlan,
        start_pc: usize,
        end_pc: usize,
        frame_base: i32,
        static_env_off: i32,
        depth: u8,
        inline_ret: ?ScanInlineRet,
    ) bool {
        const p = f.meta.proto;
        var last_mult_base: ?u16 = null;
        var last_mult_off: i32 = 0;
        var last_mult_count: u8 = 0;
        var last_mult_reps: [q.max_rets]q.Rep = @splat(.zero);
        var last_mult_facts: [q.max_rets]q.Fact = @splat(.{});
        var pc: usize = start_pc;
        while (pc <= end_pc) : (pc += 1) {
            if (!p.dom.reachable(@intCast(pc))) continue;
            const ins = p.code[pc];
            switch (ins.op) {
                .load_nil, .load_bool, .load_int, .load_const => {
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                },
                .move => {
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                    if (q.isTruthyOrDefaultMove(p, pc)) pc += 1;
                },
                .get_global, .close_upvalues, .loop => {},
                .get_field => {
                    const tf = f.readFact(pc, ins.b);
                    if (tf.special == .none) {
                        if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                        if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                    }
                },
                .set_field => {
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.c, frame_base, depth, false)) return false;
                },
                .get_index => {
                    const tf = f.readFact(pc, ins.b);
                    if (tf.special == .arg) return false;
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.c, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                },
                .len => {
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                },
                .get_upval => {
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                    switch (f.upvals[ins.b]) {
                        .main_web => |w| {
                            const mf = &e.prog.fns[0];
                            if (!st.registerSlot(0, .r12, mf.main_web_off[w], mf.web_reps[w], mf.web_facts[w], true, true)) return false;
                        },
                        .const_closure => {},
                        .cell_field => |cf| {
                            if (static_env_off != 0) {
                                if (e.findStaticFactoryConst(static_env_off, cf.cell_id, cf.field_idx) == null) {
                                    const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                    if (!st.registerSlot(0, .r12, static_env_off + @as(i32, @intCast(fld.offset)), fld.rep, fld.fact, true, true)) return false;
                                }
                            }
                        },
                        .parent_cell_field => |pcf| {
                            for (e.prog.factory_sites[0..e.prog.factory_site_count]) |fs| {
                                if (e.prog.fns[fs.factory_proto].factory_cell == pcf.cell_id and fs.static_off != 0) {
                                    const stride: i32 = @max(@as(i32, 8), e.prog.cells[pcf.cell_id].stride);
                                    if (!st.banRange(0, .r12, fs.static_off, stride)) return false;
                                }
                            }
                        },
                    }
                },
                .set_upval => {
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, false)) return false;
                    switch (f.upvals[ins.b]) {
                        .main_web => |w| {
                            const mf = &e.prog.fns[0];
                            if (!st.registerSlot(0, .r12, mf.main_web_off[w], mf.web_reps[w], mf.web_facts[w], true, true)) return false;
                        },
                        .const_closure => return false,
                        .cell_field => |cf| {
                            if (static_env_off != 0) {
                                const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                if (!st.registerSlot(0, .r12, static_env_off + @as(i32, @intCast(fld.offset)), fld.rep, fld.fact, true, true)) return false;
                            }
                        },
                        .parent_cell_field => |pcf| {
                            for (e.prog.factory_sites[0..e.prog.factory_site_count]) |fs| {
                                if (e.prog.fns[fs.factory_proto].factory_cell == pcf.cell_id and fs.static_off != 0) {
                                    const stride: i32 = @max(@as(i32, 8), e.prog.cells[pcf.cell_id].stride);
                                    if (!st.banRange(0, .r12, fs.static_off, stride)) return false;
                                }
                            }
                        },
                    }
                },
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    const form = bc.arithFormOf(ins.op).?;
                    if (form.shape == .rr or form.shape == .rk) {
                        if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    }
                    if (form.shape == .rr) {
                        if (!e.collectVerReg(st, f, pc, ins.c, frame_base, depth, false)) return false;
                    } else if (form.shape == .kr) {
                        if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    }
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                },
                .neg, .bnot, .not => {
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                },
                .eq, .ne, .lt, .le, .gt, .ge => {
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.c, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                },
                .eq_p, .ne_p, .eq_n, .ne_n => {
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, true)) return false;
                },
                .jlt, .jle, .jgt, .jge, .jeq => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                    if (!e.collectVerReg(st, f, pc, ins.c, frame_base, depth, false)) return false;
                },
                .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_n => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                    if (!e.collectVerReg(st, f, pc, ins.b, frame_base, depth, false)) return false;
                },
                .jmp => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                },
                .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
                    if (depth == 0) {
                        const t = cfg.jumpTarget(ins, pc);
                        if (t < start_pc or t > end_pc) return false;
                    }
                    if (!e.collectVerReg(st, f, pc, ins.a, frame_base, depth, false)) return false;
                },
                .for_loop => {
                    if (depth != 0 or pc != end_pc) return false;
                },
                .call => {
                    const cf = f.readFact(pc, ins.a);
                    if (cf.special != .none) {
                        if (ins.b != 1) return false;
                        const ok_builtin = switch (cf.special) {
                            .abs, .sqrt, .floor => true,
                            else => false,
                        };
                        if (!ok_builtin) return false;
                        if (!e.collectVerReg(st, f, pc, ins.a + 1, frame_base, depth, false)) return false;
                        if (ins.c == bc.all_results) {
                            const bf: q.Fact = if (cf.special == .sqrt) .{ .mask = q.float_mask } else .{ .mask = q.num_mask };
                            const br: q.Rep = if (cf.special == .sqrt) .float else .tagged;
                            if (f.multret_off != 0) {
                                if (!st.registerSlot(f.proto_id, .rbp, frame_base + f.multret_off, br, bf, false, false)) return false;
                                if (!st.banRange(f.proto_id, .rbp, frame_base + f.multret_off + @as(i32, q.max_rets) * 16, 8)) return false;
                            }
                            last_mult_base = ins.a;
                            last_mult_off = f.multret_off;
                            last_mult_count = 1;
                            last_mult_reps[0] = br;
                            last_mult_facts[0] = bf;
                        } else {
                            for (0..ins.c) |ri| {
                                if (!e.collectVerReg(st, f, pc, ins.a + @as(u16, @intCast(ri)), frame_base, depth, true)) return false;
                            }
                            last_mult_base = null;
                        }
                        continue;
                    }
                    if (cf.closures == 0) {
                        if (e.regSlotAddrAt(f, pc, ins.a, frame_base, false)) |slot| {
                            if (!st.banRange(f.proto_id, slot.base, slot.disp, @intCast(@max(@as(u8, 8), f.readRep(pc, ins.a).byteSize())))) return false;
                        }
                        continue;
                    }
                    if (depth >= q.max_inline_depth) return false;
                    if (depth == 0 and f.inline_scratch == 0) return false;

                    const is_singleton = (cf.singleClosure() != null);
                    if (!is_singleton) {
                        if (e.regSlotAddrAt(f, pc, ins.a, frame_base, false)) |slot| {
                            if (!st.banRange(f.proto_id, slot.base, slot.disp, @intCast(@max(@as(u8, 8), f.readRep(pc, ins.a).byteSize())))) return false;
                        }
                    }
                    {
                        var cm_chk = cf.closures;
                        while (cm_chk != 0) {
                            const cid: u8 = @intCast(@ctz(cm_chk));
                            cm_chk &= cm_chk - 1;
                            const cl = e.prog.closures[cid];
                            const target = &e.prog.fns[cl.proto_id];
                            if (!q.isInlineableTarget(e.prog, target, cl)) return false;
                        }
                    }
                    if (ins.b == bc.all_results) {
                        const mb = last_mult_base orelse return false;
                        const prefix = mb - (ins.a + 1);
                        for (0..prefix) |k| {
                            if (!e.collectVerReg(st, f, pc, ins.a + 1 + @as(u16, @intCast(k)), frame_base, depth, false)) return false;
                        }
                    } else {
                        for (0..ins.b) |k| {
                            if (!e.collectVerReg(st, f, pc, ins.a + 1 + @as(u16, @intCast(k)), frame_base, depth, false)) return false;
                        }
                    }
                    const is_inline_tail = (is_singleton and depth > 0 and f.is_tail_call[pc]);
                    const dest_mult_off: i32 = if (f.call_mult_is_fixed[pc]) f.call_mult_off[pc] else f.multret_off;
                    if (!is_inline_tail and ins.c == bc.all_results and !f.call_mult_is_fixed[pc] and dest_mult_off != 0) {
                        if (!st.banRange(f.proto_id, .rbp, frame_base + dest_mult_off + @as(i32, q.max_rets) * 16, 8)) return false;
                    }
                    var max_ret_k: u8 = 0;
                    var merged_ret_reps: [q.max_rets]q.Rep = @splat(.zero);
                    var merged_ret_facts: [q.max_rets]q.Fact = @splat(.{});
                    var cm = cf.closures;
                    while (cm != 0) {
                        const cid: u8 = @intCast(@ctz(cm));
                        cm &= cm - 1;
                        const cl = e.prog.closures[cid];
                        const target = &e.prog.fns[cl.proto_id];
                        if (cl.env_kind == .slab_cell) {
                            if (e.regSlotAddrAt(f, pc, ins.a, frame_base, false)) |slot| {
                                if (!st.banRange(f.proto_id, slot.base, slot.disp, @intCast(@max(@as(u8, 8), f.readRep(pc, ins.a).byteSize())))) return false;
                            }
                        }
                        const child_fb = if (canReuseTailFrame(f, pc, frame_base, ins, cl, target, is_inline_tail, false))
                            frame_base
                        else
                            frame_base - f.own_frame_size;
                        if (cl.env_kind == .slab_cell) {
                            if (!st.banRange(target.proto_id, .rbp, child_fb - 8, 8)) return false;
                        }
                        const child_env: i32 = if (cl.env_kind == .static_cell) cl.static_off else 0;
                        const tp = target.meta.proto;
                        const nw = @import("call_closure_webs.zig").no_web;
                        for (0..tp.num_params) |pi| {
                            const pw = target.webs.param_web[pi];
                            const prep: q.Rep = if (pw != nw) target.web_reps[pw] else .zero;
                            if (prep != .zero) {
                                const p_off = if (pw != nw and target.web_offs[pw] != 0) target.web_offs[pw] else target.reg_offs[pi];
                                const pfact = target.web_facts[pw];
                                if (!st.registerSlot(target.proto_id, .rbp, child_fb + p_off, prep, pfact, false, false)) return false;
                            }
                        }
                        const child_ret: ScanInlineRet = if (is_inline_tail) inline_ret.? else .{
                            .caller = f,
                            .caller_call_ins = ins,
                            .caller_call_pc = pc,
                            .caller_frame_base = frame_base,
                            .caller_mult_off = dest_mult_off,
                            .caller_mult_is_fixed = f.call_mult_is_fixed[pc],
                            .caller_ret_count = target.max_rets_seen,
                            .caller_ret_reps = target.ret_reps,
                        };
                        if (!is_inline_tail and ins.c == bc.all_results) {
                            for (0..target.max_rets_seen) |ri| {
                                const rdisp = frame_base + dest_mult_off + @as(i32, @intCast(ri)) * 16;
                                if (!st.registerSlot(f.proto_id, .rbp, rdisp, target.ret_reps[ri], target.ret_facts[ri], false, false)) return false;
                            }
                        }
                        if (!e.collectVerRange(st, target, 0, tp.code.len - 1, child_fb, child_env, depth + 1, child_ret)) return false;
                        if (target.max_rets_seen > max_ret_k) max_ret_k = target.max_rets_seen;
                        for (0..target.max_rets_seen) |ri| {
                            merged_ret_facts[ri] = merged_ret_facts[ri].join(target.ret_facts[ri]);
                            merged_ret_reps[ri] = e.prog.repOf(merged_ret_facts[ri]);
                        }
                    }
                    if (!is_inline_tail) {
                        if (ins.c != bc.all_results) {
                            for (0..ins.c) |ri| {
                                if (!e.collectVerReg(st, f, pc, ins.a + @as(u16, @intCast(ri)), frame_base, depth, true)) return false;
                            }
                            last_mult_base = null;
                        } else {
                            last_mult_base = ins.a;
                            last_mult_off = dest_mult_off;
                            last_mult_count = max_ret_k;
                            last_mult_reps = merged_ret_reps;
                            last_mult_facts = merged_ret_facts;
                        }
                    } else {
                        pc += 1;
                    }
                },
                .ret => {
                    if (depth == 0) return false;
                    if (ins.b != bc.all_results) {
                        for (0..ins.b) |k| {
                            if (!e.collectVerReg(st, f, pc, ins.a + @as(u16, @intCast(k)), frame_base, depth, false)) return false;
                        }
                    } else if (last_mult_base) |mb| {
                        const prefix = mb - ins.a;
                        for (0..prefix) |k| {
                            if (!e.collectVerReg(st, f, pc, ins.a + @as(u16, @intCast(k)), frame_base, depth, false)) return false;
                        }
                    }
                    if (inline_ret) |ir| {
                        if (ir.caller_call_ins.c == bc.all_results) {
                            for (0..ir.caller_ret_count) |ri| {
                                const rdisp = ir.caller_frame_base + ir.caller_mult_off + @as(i32, @intCast(ri)) * 16;
                                const rrep = ir.caller_ret_reps[ri];
                                if (rrep != .zero) {
                                    if (!st.registerSlot(ir.caller.proto_id, .rbp, rdisp, rrep, .{ .mask = q.num_mask | q.nil_mask }, false, false)) return false;
                                }
                            }
                        }
                    }
                },
                else => return false,
            }
        }
        return true;
    }

    fn readVerReg(e: *const Emitter, st: *const VerState, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32) VerKind {
        const fact = f.readFact(pc, reg);
        if (fact.isPureInt()) return .exact_int;
        if (fact.isPureNil()) return .int_or_nil;
        if (f.readRep(pc, reg) == .tagged) {
            if (e.regSlotAddrAt(f, pc, reg, frame_base, false)) |slot| {
                return st.kindOf(f.proto_id, slot.base, slot.disp);
            }
        }
        return .none;
    }

    fn weakenVerReg(e: *const Emitter, st: *VerState, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32, req: VerKind) void {
        if (f.writeRep(pc, reg) != .tagged) return;
        if (e.regSlotAddrAt(f, pc, reg, frame_base, true)) |slot| {
            st.weaken(f.proto_id, slot.base, slot.disp, req);
        }
    }

    fn markUsefulReg(e: *const Emitter, st: *VerState, f: *const q.FnPlan, pc: usize, reg: u16, frame_base: i32, is_write: bool) void {
        const rep = if (is_write) f.writeRep(pc, reg) else f.readRep(pc, reg);
        if (rep != .tagged) return;
        if (e.regSlotAddrAt(f, pc, reg, frame_base, is_write)) |slot| {
            st.markUseful(f.proto_id, slot.base, slot.disp);
        }
    }

    fn propagateVerRange(
        e: *const Emitter,
        st: *VerState,
        f: *const q.FnPlan,
        start_pc: usize,
        end_pc: usize,
        frame_base: i32,
        static_env_off: i32,
        depth: u8,
        inline_ret: ?ScanInlineRet,
    ) void {
        const p = f.meta.proto;
        var last_mult_base: ?u16 = null;
        var last_mult_off: i32 = 0;
        var last_mult_is_dyn: bool = false;
        var last_mult_count: u8 = 0;
        var last_mult_min: u8 = 0;
        var last_mult_reps: [q.max_rets]q.Rep = @splat(.zero);
        var last_mult_facts: [q.max_rets]q.Fact = @splat(.{});
        var pc: usize = start_pc;
        while (pc <= end_pc) : (pc += 1) {
            if (!p.dom.reachable(@intCast(pc))) continue;
            const ins = p.code[pc];
            switch (ins.op) {
                .load_nil => e.weakenVerReg(st, f, pc, ins.a, frame_base, .int_or_nil),
                .load_bool => e.weakenVerReg(st, f, pc, ins.a, frame_base, .none),
                .load_int => e.weakenVerReg(st, f, pc, ins.a, frame_base, .exact_int),
                .load_const => e.weakenVerReg(st, f, pc, ins.a, frame_base, verConstKind(p.constants[ins.b])),
                .move => {
                    if (q.isTruthyOrDefaultMove(p, pc)) {
                        const sk = e.readVerReg(st, f, pc, ins.b, frame_base);
                        if (sk == .exact_int or sk == .int_or_nil) {
                            e.weakenVerReg(st, f, pc, ins.a, frame_base, .exact_int);
                            e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                            e.markUsefulReg(st, f, pc, ins.a, frame_base, true);
                        } else {
                            e.weakenVerReg(st, f, pc, ins.a, frame_base, .none);
                        }
                        pc += 1;
                    } else {
                        e.weakenVerReg(st, f, pc, ins.a, frame_base, e.readVerReg(st, f, pc, ins.b, frame_base));
                    }
                },
                .get_field => {
                    const tf = f.readFact(pc, ins.b);
                    if (tf.special == .none) {
                        var rk: VerKind = .none;
                        if (!tf.isPureNil()) {
                            const ts = &e.prog.tables[tf.obj_id];
                            const name = @import("cli_number.zig").bytes(p.constants[ins.c]).?;
                            if (ts.findField(name)) |fi| {
                                rk = verFactKind(ts.fields[fi].fact);
                            } else {
                                rk = .int_or_nil;
                            }
                        }
                        e.weakenVerReg(st, f, pc, ins.a, frame_base, rk);
                    }
                },
                .get_index => {
                    const tf = f.readFact(pc, ins.b);
                    var rk: VerKind = .none;
                    if (!tf.isPureNil()) {
                        const ts = &e.prog.tables[tf.obj_id];
                        if (ts.kind == .prim_array and ts.elem_rep == .int) {
                            rk = .int_or_nil;
                        } else if (ts.kind == .record) {
                            const kf = f.readFact(pc, ins.c);
                            if (ts.findField(kf.text)) |fi| {
                                rk = verFactKind(ts.fields[fi].fact);
                            } else {
                                rk = .int_or_nil;
                            }
                        }
                    }
                    e.weakenVerReg(st, f, pc, ins.a, frame_base, rk);
                    e.markUsefulReg(st, f, pc, ins.c, frame_base, false);
                },
                .len => e.weakenVerReg(st, f, pc, ins.a, frame_base, .exact_int),
                .get_upval => {
                    var uk: VerKind = .none;
                    switch (f.upvals[ins.b]) {
                        .main_web => |w| {
                            const mf = &e.prog.fns[0];
                            if (mf.web_facts[w].isPureInt()) {
                                uk = .exact_int;
                            } else if (mf.web_facts[w].isPureNil()) {
                                uk = .int_or_nil;
                            } else if (mf.web_reps[w] == .tagged) {
                                uk = st.kindOf(0, .r12, mf.main_web_off[w]);
                            }
                        },
                        .cell_field => |cf| {
                            if (static_env_off != 0) {
                                if (e.findStaticFactoryConst(static_env_off, cf.cell_id, cf.field_idx) != null) {
                                    uk = .exact_int;
                                } else {
                                    const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                    if (fld.fact.isPureInt()) {
                                        uk = .exact_int;
                                    } else if (fld.fact.isPureNil()) {
                                        uk = .int_or_nil;
                                    } else if (fld.rep == .tagged) {
                                        uk = st.kindOf(0, .r12, static_env_off + @as(i32, @intCast(fld.offset)));
                                    }
                                }
                            } else {
                                const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                uk = verFactKind(fld.fact);
                            }
                        },
                        .const_closure, .parent_cell_field => uk = .none,
                    }
                    e.weakenVerReg(st, f, pc, ins.a, frame_base, uk);
                },
                .set_upval => {
                    const sk = e.readVerReg(st, f, pc, ins.a, frame_base);
                    switch (f.upvals[ins.b]) {
                        .main_web => |w| {
                            const mf = &e.prog.fns[0];
                            if (mf.web_reps[w] == .tagged) st.weaken(0, .r12, mf.main_web_off[w], sk);
                        },
                        .cell_field => |cf| {
                            if (static_env_off != 0) {
                                const fld = e.prog.cells[cf.cell_id].fields[cf.field_idx];
                                if (fld.rep == .tagged) st.weaken(0, .r12, static_env_off + @as(i32, @intCast(fld.offset)), sk);
                            }
                        },
                        .const_closure, .parent_cell_field => {},
                    }
                },
                .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                    const form = bc.arithFormOf(ins.op).?;
                    const lk: VerKind = switch (form.shape) {
                        .rr, .rk => e.readVerReg(st, f, pc, ins.b, frame_base),
                        .kr => verConstKind(p.constants[ins.c]),
                    };
                    const rk: VerKind = switch (form.shape) {
                        .rr => e.readVerReg(st, f, pc, ins.c, frame_base),
                        .rk => verConstKind(p.constants[ins.c]),
                        .kr => e.readVerReg(st, f, pc, ins.b, frame_base),
                    };
                    if (form.base != .div and lk != .none and rk != .none) {
                        e.weakenVerReg(st, f, pc, ins.a, frame_base, .exact_int);
                        if (form.shape == .rr or form.shape == .rk) e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                        if (form.shape == .rr) e.markUsefulReg(st, f, pc, ins.c, frame_base, false) else if (form.shape == .kr) e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                        e.markUsefulReg(st, f, pc, ins.a, frame_base, true);
                    } else {
                        e.weakenVerReg(st, f, pc, ins.a, frame_base, .none);
                        if (lk != .none and (form.shape == .rr or form.shape == .rk)) e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                        if (rk != .none and form.shape == .rr) e.markUsefulReg(st, f, pc, ins.c, frame_base, false);
                        if (rk != .none and form.shape == .kr) e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                    }
                },
                .neg, .bnot => {
                    const sk = e.readVerReg(st, f, pc, ins.b, frame_base);
                    if (sk != .none) {
                        e.weakenVerReg(st, f, pc, ins.a, frame_base, .exact_int);
                        e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                        e.markUsefulReg(st, f, pc, ins.a, frame_base, true);
                    } else {
                        e.weakenVerReg(st, f, pc, ins.a, frame_base, .none);
                    }
                },
                .not => e.weakenVerReg(st, f, pc, ins.a, frame_base, .none),
                .eq, .ne, .lt, .le, .gt, .ge => {
                    e.weakenVerReg(st, f, pc, ins.a, frame_base, .none);
                    e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                    e.markUsefulReg(st, f, pc, ins.c, frame_base, false);
                },
                .eq_p, .ne_p, .eq_n, .ne_n => {
                    e.weakenVerReg(st, f, pc, ins.a, frame_base, .none);
                    e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                },
                .jlt, .jle, .jgt, .jge, .jeq => {
                    e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                    e.markUsefulReg(st, f, pc, ins.c, frame_base, false);
                },
                .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_n => {
                    e.markUsefulReg(st, f, pc, ins.b, frame_base, false);
                },
                .call => {
                    const cf = f.readFact(pc, ins.a);
                    if (cf.special != .none) {
                        const ak = e.readVerReg(st, f, pc, ins.a + 1, frame_base);
                        const res_k: VerKind = if (cf.special != .sqrt and ak != .none) .exact_int else .none;
                        if (res_k != .none) e.markUsefulReg(st, f, pc, ins.a + 1, frame_base, false);
                        if (ins.c == bc.all_results) {
                            if (f.multret_off != 0) st.weaken(f.proto_id, .rbp, frame_base + f.multret_off, res_k);
                            last_mult_base = ins.a;
                            last_mult_off = f.multret_off;
                            last_mult_is_dyn = false;
                            last_mult_count = 1;
                            last_mult_min = 1;
                            last_mult_reps[0] = if (cf.special == .sqrt) .float else .tagged;
                            last_mult_facts[0] = if (cf.special == .sqrt) .{ .mask = q.float_mask } else .{ .mask = q.num_mask };
                        } else {
                            if (ins.c >= 1) e.weakenVerReg(st, f, pc, ins.a, frame_base, res_k);
                            for (1..ins.c) |ri| {
                                e.weakenVerReg(st, f, pc, ins.a + @as(u16, @intCast(ri)), frame_base, .int_or_nil);
                            }
                            last_mult_base = null;
                        }
                        continue;
                    }
                    if (cf.closures == 0) continue;

                    var arg_regs: [q.max_params]u16 = undefined;
                    var nargs: usize = 0;
                    var mult_start: ?usize = null;
                    if (ins.b == bc.all_results) {
                        const mb = last_mult_base.?;
                        const fixed_n: usize = mb - (ins.a + 1);
                        for (0..fixed_n) |k| arg_regs[k] = ins.a + 1 + @as(u16, @intCast(k));
                        for (0..last_mult_count) |k| arg_regs[fixed_n + k] = mb + @as(u16, @intCast(k));
                        nargs = fixed_n + last_mult_count;
                        mult_start = fixed_n;
                    } else {
                        nargs = ins.b;
                        for (0..nargs) |k| arg_regs[k] = ins.a + 1 + @as(u16, @intCast(k));
                    }

                    const is_singleton = (cf.singleClosure() != null);
                    const is_inline_tail = (is_singleton and depth > 0 and f.is_tail_call[pc]);
                    const dest_mult_off: i32 = if (f.call_mult_is_fixed[pc]) f.call_mult_off[pc] else f.multret_off;
                    var max_ret_k: u8 = 0;
                    var min_ret_k: u8 = q.max_rets;
                    var any_dyn = !f.call_mult_is_fixed[pc];
                    var merged_ret_reps: [q.max_rets]q.Rep = @splat(.zero);
                    var merged_ret_facts: [q.max_rets]q.Fact = @splat(.{});
                    const nw = @import("call_closure_webs.zig").no_web;
                    var cm = cf.closures;
                    while (cm != 0) {
                        const cid: u8 = @intCast(@ctz(cm));
                        cm &= cm - 1;
                        const cl = e.prog.closures[cid];
                        const target = &e.prog.fns[cl.proto_id];
                        const child_fb = if (canReuseTailFrame(f, pc, frame_base, ins, cl, target, is_inline_tail, false))
                            frame_base
                        else
                            frame_base - f.own_frame_size;
                        const child_env: i32 = if (cl.env_kind == .static_cell) cl.static_off else 0;
                        const tp = target.meta.proto;
                        for (0..tp.num_params) |pi| {
                            const pw = target.webs.param_web[pi];
                            const prep: q.Rep = if (pw != nw) target.web_reps[pw] else .zero;
                            if (prep != .tagged) continue;
                            const p_off = if (pw != nw and target.web_offs[pw] != 0) target.web_offs[pw] else target.reg_offs[pi];
                            var ak: VerKind = .int_or_nil;
                            if (pi < nargs) {
                                if (mult_start != null and pi >= mult_start.?) {
                                    const mk = pi - mult_start.?;
                                    const mdisp = frame_base + last_mult_off + @as(i32, @intCast(mk)) * 16;
                                    ak = if (last_mult_reps[mk] == .int)
                                        .exact_int
                                    else if (last_mult_reps[mk] == .tagged)
                                        st.kindOf(f.proto_id, .rbp, mdisp)
                                    else if (last_mult_reps[mk] == .zero)
                                        verFactKind(last_mult_facts[mk])
                                    else
                                        .none;
                                    if (last_mult_is_dyn and mk >= last_mult_min) {
                                        ak = VerState.mergeVer(ak, .int_or_nil);
                                    }
                                } else {
                                    ak = e.readVerReg(st, f, pc, arg_regs[pi], frame_base);
                                }
                            }
                            st.weaken(target.proto_id, .rbp, child_fb + p_off, ak);
                        }
                        const child_ret: ScanInlineRet = if (is_inline_tail) inline_ret.? else .{
                            .caller = f,
                            .caller_call_ins = ins,
                            .caller_call_pc = pc,
                            .caller_frame_base = frame_base,
                            .caller_mult_off = dest_mult_off,
                            .caller_mult_is_fixed = f.call_mult_is_fixed[pc],
                            .caller_ret_count = target.max_rets_seen,
                            .caller_ret_reps = target.ret_reps,
                        };
                        e.propagateVerRange(st, target, 0, tp.code.len - 1, child_fb, child_env, depth + 1, child_ret);
                        if (target.max_rets_seen > max_ret_k) max_ret_k = target.max_rets_seen;
                        if (target.min_rets < min_ret_k) min_ret_k = target.min_rets;
                        if (target.fixed_rets == null) any_dyn = true;
                        for (0..target.max_rets_seen) |ri| {
                            merged_ret_facts[ri] = merged_ret_facts[ri].join(target.ret_facts[ri]);
                            merged_ret_reps[ri] = e.prog.repOf(merged_ret_facts[ri]);
                        }
                    }
                    if (!is_inline_tail) {
                        if (ins.c == bc.all_results) {
                            last_mult_base = ins.a;
                            last_mult_off = dest_mult_off;
                            last_mult_is_dyn = any_dyn;
                            last_mult_count = max_ret_k;
                            last_mult_min = if (min_ret_k <= max_ret_k) min_ret_k else 0;
                            last_mult_reps = merged_ret_reps;
                            last_mult_facts = merged_ret_facts;
                        } else {
                            last_mult_base = null;
                        }
                    } else {
                        pc += 1;
                    }
                },
                .ret => {
                    const ir = inline_ret orelse continue;
                    var nret: usize = 0;
                    var src_k: [q.max_rets]VerKind = @splat(.int_or_nil);
                    if (ins.b == bc.all_results) {
                        if (last_mult_base) |mb| {
                            const prefix = mb - ins.a;
                            for (0..prefix) |k| {
                                src_k[k] = e.readVerReg(st, f, pc, ins.a + @as(u16, @intCast(k)), frame_base);
                            }
                            for (0..last_mult_count) |mk| {
                                const mdisp = frame_base + last_mult_off + @as(i32, @intCast(mk)) * 16;
                                var rk: VerKind = if (last_mult_reps[mk] == .int)
                                    .exact_int
                                else if (last_mult_reps[mk] == .tagged)
                                    st.kindOf(f.proto_id, .rbp, mdisp)
                                else if (last_mult_reps[mk] == .zero)
                                    verFactKind(last_mult_facts[mk])
                                else
                                    .none;
                                if (last_mult_is_dyn and mk >= last_mult_min) {
                                    rk = VerState.mergeVer(rk, .int_or_nil);
                                }
                                src_k[prefix + mk] = rk;
                            }
                            nret = prefix + last_mult_count;
                        }
                    } else {
                        nret = ins.b;
                        for (0..nret) |k| {
                            src_k[k] = e.readVerReg(st, f, pc, ins.a + @as(u16, @intCast(k)), frame_base);
                        }
                    }
                    if (ir.caller_call_ins.c == bc.all_results) {
                        for (0..ir.caller_ret_count) |ri| {
                            if (ir.caller_ret_reps[ri] != .tagged) continue;
                            const d_disp = ir.caller_frame_base + ir.caller_mult_off + @as(i32, @intCast(ri)) * 16;
                            const rk: VerKind = if (ri < nret) src_k[ri] else .int_or_nil;
                            st.weaken(ir.caller.proto_id, .rbp, d_disp, rk);
                        }
                    } else {
                        const wanted: usize = ir.caller_call_ins.c;
                        for (0..wanted) |ri| {
                            const dst_reg = ir.caller_call_ins.a + @as(u16, @intCast(ri));
                            const rk: VerKind = if (ri < nret) src_k[ri] else .int_or_nil;
                            e.weakenVerReg(st, ir.caller, ir.caller_call_pc, dst_reg, ir.caller_frame_base, rk);
                        }
                    }
                },
                else => {},
            }
        }
    }

    fn tryBuildIntVersion(e: *const Emitter, f: *const q.FnPlan, loop_idx: u16) ?IntVersionSet {
        const lp = f.meta.loops[loop_idx];
        if (lp.kind != .for_num or lp.has_early_exit or f.is_recursive) return null;
        if (f.loop_cell[loop_idx] != q.no_cell) return null;
        if (lp.body_start > lp.end_pc) return null;
        for (f.meta.loops, 0..) |other, oi| {
            if (oi == loop_idx) continue;
            if (other.header_pc >= lp.body_start and other.header_pc <= lp.end_pc) return null;
        }
        var st = VerState{
            .loop_proto = f.proto_id,
            .body_start = lp.body_start,
            .end_pc = lp.end_pc,
        };
        if (!st.banRange(f.proto_id, .rbp, f.reg_offs[lp.for_base + 1], 16)) return null;
        if (!st.banRange(f.proto_id, .rbp, f.reg_offs[lp.for_base + 2], 16)) return null;
        if (!e.collectVerRange(&st, f, lp.body_start, lp.end_pc, 0, 0, 0, null)) return null;
        if (st.len == 0) return null;

        // Monotone fixed-point propagation over the 3-state lattice (`exact_int -> int_or_nil -> none`).
        var iter: usize = 0;
        while (iter < 64) : (iter += 1) {
            st.changed = false;
            e.propagateVerRange(&st, f, lp.body_start, lp.end_pc, 0, 0, 0, null);
            if (!st.changed) break;
        }

        var out = IntVersionSet{ .loop_proto = f.proto_id };
        var guard_count: usize = 0;
        var any_useful = false;
        for (st.cands[0..st.len]) |c| {
            if (c.banned or c.kind == .none) continue;
            if (c.live_in) guard_count += 1;
            if (c.useful) any_useful = true;
            if (out.len >= out.slots.len) return null;
            out.slots[out.len] = .{
                .scope = c.scope,
                .base = c.base,
                .disp = c.disp,
                .kind = c.kind,
                .live_in = c.live_in,
                .live_out = c.live_out,
            };
            out.len += 1;
        }
        if (!any_useful or out.len == 0 or guard_count > 32) return null;
        return out;
    }

    fn tryBuildLoopCache(e: *const Emitter, f: *const q.FnPlan, loop_idx: u16) ?LoopRegCache {
        const lp = f.meta.loops[loop_idx];
        if (lp.kind != .for_num or lp.has_early_exit or f.is_recursive) return null;
        if (f.loop_cell[loop_idx] != q.no_cell) return null;
        for (f.meta.loops, 0..) |other, oi| {
            if (oi == loop_idx) continue;
            if (other.header_pc >= lp.body_start and other.header_pc <= lp.end_pc) return null;
        }
        var st = ScanState{ .loop_proto = f.proto_id };
        // Never cache hidden `for_num` limit/step control slots (`base+1`, `base+2`).
        if (!st.ban(.rbp, f.reg_offs[lp.for_base + 1])) return null;
        if (!st.ban(.rbp, f.reg_offs[lp.for_base + 2])) return null;
        if (!e.scanLoopRange(&st, f, lp.body_start, lp.end_pc, 0, 0, 0, null)) return null;

        var cache = LoopRegCache{ .loop_proto = f.proto_id };
        // Greedily pick hottest pure-int slots -> GP pool, hottest pure-float slots -> XMM pool.
        // Prioritize read+written loop-carried accumulators & static capture cells.
        var used: [256]bool = @splat(false);
        // When any op in the loop invokes `Bodies`/`dense_loop_compare`/`emitGetIndex`,
        // restrict GP pool to `{r13, r14, r15, rbx}` and XMM pool to `xmm5..xmm15` (all callee-safe across helpers!).
        const gp_pool: []const x.Reg = if (st.uses_tagged_helper) loop_gp_pool[0..4] else loop_gp_pool[0..];
        const xmm_pool: []const x.Reg = if (st.uses_tagged_helper) loop_xmm_pool[1..] else loop_xmm_pool[0..];
        for (gp_pool) |reg| {
            var best_i: ?usize = null;
            var best_score: u32 = 0;
            for (st.cands[0..st.len], 0..) |c, i| {
                if (used[i] or c.conflict or c.rep != .int) continue;
                const raw: u32 = @as(u32, c.reads) + @as(u32, c.writes);
                const is_outer = c.is_static_cell or (c.base == .rbp and c.disp >= -f.own_frame_size);
                const is_invar = (c.writes == 0 and c.reads >= 1 and is_outer);
                if (raw < 2 and !is_invar) continue;
                const loop_carried = (c.first_read and c.writes > 0 and is_outer);
                const bonus: u32 = (if (loop_carried) @as(u32, 48) else 0) +
                    (if (c.is_static_cell) @as(u32, 3) else if (is_outer and c.writes > 0) @as(u32, 2) else 0);
                const sc: u32 = raw * 4 + bonus;
                if (sc > best_score) {
                    best_score = sc;
                    best_i = i;
                }
            }
            const bi = best_i orelse break;
            used[bi] = true;
            const c = st.cands[bi];
            cache.slots[cache.len] = .{
                .base = c.base,
                .disp = c.disp,
                .is_float = false,
                .reg = reg,
                .written = c.writes > 0,
            };
            cache.len += 1;
            cache.saved_gp[cache.saved_gp_len] = reg;
            cache.saved_gp_len += 1;
        }
        for (xmm_pool) |xreg| {
            var best_i: ?usize = null;
            var best_score: u32 = 0;
            for (st.cands[0..st.len], 0..) |c, i| {
                if (used[i] or c.conflict or c.rep != .float) continue;
                const raw: u32 = @as(u32, c.reads) + @as(u32, c.writes);
                const is_outer = c.is_static_cell or (c.base == .rbp and c.disp >= -f.own_frame_size);
                const is_invar = (c.writes == 0 and c.reads >= 1 and is_outer);
                if (raw < 2 and !is_invar) continue;
                const loop_carried = (c.first_read and c.writes > 0 and is_outer);
                const bonus: u32 = (if (loop_carried) @as(u32, 48) else 0) +
                    (if (c.is_static_cell) @as(u32, 3) else if (is_outer and c.writes > 0) @as(u32, 2) else 0);
                const sc: u32 = raw * 4 + bonus;
                if (sc > best_score) {
                    best_score = sc;
                    best_i = i;
                }
            }
            const bi = best_i orelse break;
            used[bi] = true;
            const c = st.cands[bi];
            cache.slots[cache.len] = .{
                .base = c.base,
                .disp = c.disp,
                .is_float = true,
                .reg = xreg,
                .written = c.writes > 0,
            };
            cache.len += 1;
        }
        if (cache.len == 0) return null;
        return cache;
    }

    fn emitBeginLoopCache(e: *Emitter, cache: LoopRegCache, end_pc: usize) !void {
        const io_off = e.prog.loop_io_save_off;
        for (cache.saved_gp[0..cache.saved_gp_len]) |r| {
            if (r == .r13) {
                try e.a.movMemReg(.r12, io_off + 0, .r13);
            } else if (r == .r14) {
                try e.a.movMemReg(.r12, io_off + 8, .r14);
            } else if (r == .r15) {
                try e.a.movMemReg(.r12, io_off + 16, .r15);
            } else {
                try e.a.push(r);
            }
        }
        for (cache.slots[0..cache.len]) |s| {
            if (s.is_float) {
                try e.a.movsdRegMem(s.reg, s.base, s.disp);
            } else {
                try e.a.movRegMem(s.reg, s.base, s.disp);
            }
        }
        e.active_cache = cache;
        e.active_cache_end_pc = end_pc;
    }

    fn emitEndLoopCache(e: *Emitter) !void {
        const cache = e.active_cache orelse return;
        const io_off = e.prog.loop_io_save_off;
        for (cache.slots[0..cache.len]) |s| {
            if (!s.written) continue;
            if (s.is_float) {
                try e.a.movsdMemReg(s.base, s.disp, s.reg);
            } else {
                try e.a.movMemReg(s.base, s.disp, s.reg);
            }
        }
        var i: usize = cache.saved_gp_len;
        while (i > 0) {
            i -= 1;
            const r = cache.saved_gp[i];
            if (r == .r13) {
                try e.a.movRegMem(.r13, .r12, io_off + 0);
            } else if (r == .r14) {
                try e.a.movRegMem(.r14, .r12, io_off + 8);
            } else if (r == .r15) {
                try e.a.movRegMem(.r15, .r12, io_off + 16);
            } else {
                try e.a.pop(r);
            }
        }
        e.active_cache = null;
    }
};

fn a_bind(a: *A, l: L) void {
    a.bind(l);
}

fn invertCond(c: x.Cond) x.Cond {
    return switch (c) {
        .e => .ne,
        .ne => .e,
        .l => .ge,
        .ge => .l,
        .le => .g,
        .g => .le,
        .b => .ae,
        .ae => .b,
        .be => .a,
        .a => .be,
        .p => .np,
        .np => .p,
        .o => .no,
        .no => .o,
        else => unreachable,
    };
}

fn callErrorTypeName(mask: u8) []const u8 {
    if ((mask & q.num_mask) != 0) return "number";
    if ((mask & q.bool_mask) != 0) return "boolean";
    if ((mask & q.table_mask) != 0) return "table";
    if ((mask & q.str_mask) != 0) return "string";
    return "nil";
}

pub fn program(a: *A, prog: *q.Program, path: []const u8, options: *Options) !void {
    try a.code.ensureTotalCapacityPrecise(a.gpa, 16384 + 96 * prog.ops);
    try a.labels.ensureTotalCapacityPrecise(a.gpa, 512 + 4 * prog.ops);
    try a.fixups.ensureTotalCapacityPrecise(a.gpa, 512 + 3 * prog.ops);

    const fn_entry = try prog.mem.alloc(L, prog.fns.len);
    const fn_body = try prog.mem.alloc(L, prog.fns.len);
    for (0..prog.fns.len) |i| {
        fn_entry[i] = try a.label();
        fn_body[i] = try a.label();
    }

    var e = Emitter{
        .a = a,
        .prog = prog,
        .path = path,
        .print = try rt.Labels.init(a),
        .l = try cli.Labels.init(a),
        .mem = try alloc.Labels.init(a),
        .compare = try a.label(),
        .show = try a.label(),
        .finish = try a.label(),
        .oom_lbl = try a.label(),
        .faults = fault.FaultTable.init(prog.mem),
        .fn_entry = fn_entry,
        .fn_body = fn_body,
    };

    // 1. Startup prelude (`cli_startup` UTF-8 argv check + print stream init)
    try rt.start(a);
    try options.map.end(.startup, a.code.items.len);

    // Pin `r12 = main_rbp` globally across all functions!
    try a.movRegReg(.r12, .rbp);
    if (prog.main_frame > 0) {
        try a.subRegImm32(.rsp, prog.main_frame + 16);
    }

    // Clear all CellSlab / ArrayDesc / escaping-record slab descriptors upfront so every exit
    // (including early OOM or runtime fault!) safely releases only mapped regions.
    for (prog.cells[0..prog.cell_count]) |cell| {
        if (cell.is_slab) try alloc.clear(a, cell.main_off);
    }
    for (prog.tables[0..prog.table_count]) |ts| {
        if (ts.kind == .prim_array or ts.kind == .record_array or (ts.kind == .closure_array and ts.direct_slab == q.no_cell)) {
            try alloc.clear(a, ts.slot_off);
        } else if ((ts.kind == .record or ts.kind == .slot_tuple) and ts.escapes and ts.escape_is_slab) {
            try alloc.clear(a, ts.main_desc_off);
        }
    }

    // 2. Emit main body (`proto_id == 0`)
    try e.emitFunction(&prog.fns[0]);

    a.bind(e.finish);
    try rt.call(a, e.print.flush);
    try a.movRegReg(.r12, .rbp);
    try a.xorRegReg(.rdi, .rdi);
    try a.jmp(e.print.exit);

    // 3. Emit ONLY nested functions actually referenced by an out-of-line call or tail-jump!
    //    Fully-inlined helpers/closures emit ZERO dead out-of-line code or fault stubs.
    var fn_emitted: [cfg.max_protos]bool = @splat(false);
    while (true) {
        var emitted_any = false;
        for (prog.fns[1..]) |*f| {
            if (!f.reachable or !e.fn_needed[f.proto_id] or fn_emitted[f.proto_id]) continue;
            fn_emitted[f.proto_id] = true;
            emitted_any = true;
            try e.emitFunction(f);
        }
        if (!emitted_any) break;
    }
    try options.map.end(.body, a.code.items.len);

    // 4. Shared runtime helpers
    if (e.compares) {
        a.bind(e.compare);
        try cmp_mod.emit(a);
    }
    if (prog.uses_arrays) try e.mem.emit(a);
    try e.bodies.emit(a);
    try e.bodies.faults.emit(a, e.l, e.print, path, e.missing);

    // Clean OOM handler: switch rbp = r12, do NOT flush partial stdout? Wait: exit 1, empty stdout if OOM
    // occurred before print; write "OutOfMemory\n" to stderr and release all mappings via print.exit!
    const oom_msg = try a.label();
    a.bind(e.oom_lbl);
    try a.movRegReg(.rbp, .r12);
    try cli.span(a, oom_msg, "OutOfMemory\n".len);
    try rt.call(a, e.l.write);
    try a.movRegImm32(.rdi, 1);
    try a.jmp(e.print.exit);
    a.bind(oom_msg);
    try rt.raw(a, "OutOfMemory\n");

    // Emit custom fault stubs + zero-hot-cost stack traceback unwinder
    try e.faults.emit(a, e.l, e.print, path.len, prog.loop_io_save_off);

    if (e.parses) {
        try cli.argv(a, e.l);
        a.bind(e.l.parse);
        try @import("cli_number_parse.zig").emit(a, true);
    }

    // Value display helper (`show`)
    const no = try a.label();
    a.bind(e.show);
    try a.cmpRegImm32(.rdx, 3);
    try a.jcc(.ne, e.l.show);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.e, no);
    try cli.span(a, e.l.yes, 4);
    try a.jmp(e.print.span);
    a.bind(no);
    try cli.span(a, e.l.no, 5);
    try a.jmp(e.print.span);

    try cli.show(a, e.l, e.print, true);
    try rt.renderers(a, e.print, .{ .integer = true, .span = true, .direct_span = true, .floats = 1 });

    // Every exit releases every allocated slab/array mapping cleanly before exiting.
    a.bind(e.print.exit);
    if (prog.uses_arrays) {
        try a.push(.rdi);
        try a.movRegReg(.rbp, .r12);
        for (prog.cells[0..prog.cell_count]) |cell| {
            if (cell.is_slab) {
                try alloc.address(a, .rdi, cell.main_off);
                try rt.call(a, e.mem.release);
            }
        }
        for (prog.tables[0..prog.table_count]) |ts| {
            if (ts.kind == .prim_array or ts.kind == .record_array or (ts.kind == .closure_array and ts.direct_slab == q.no_cell)) {
                try alloc.address(a, .rdi, ts.slot_off);
                try rt.call(a, e.mem.release);
            } else if ((ts.kind == .record or ts.kind == .slot_tuple) and ts.escapes and ts.escape_is_slab) {
                try alloc.address(a, .rdi, ts.main_desc_off);
                try rt.call(a, e.mem.release);
            }
        }
        try a.pop(.rdi);
    }
    var os = e.print;
    os.exit = try a.label();
    try a.jmp(os.exit);
    try rt.linux(a, os);
    try options.map.end(.shared, a.code.items.len);

    // 5. Read-only data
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
    if (e.missing) {
        a.bind(e.l.reason);
        try rt.raw(a, cli.suffix);
    }
    for (e.literals.items) |lit| {
        a.bind(lit.label);
        try rt.raw(a, lit.bytes);
    }
    try options.map.end(.data, a.code.items.len);
}
