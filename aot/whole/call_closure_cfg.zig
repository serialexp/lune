//! Whole-program prototype tree budget, opcode gate, and loop-structure analysis
//! for Phase 2B call-closure-v1 AOT compilation.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const successors = @import("../../src/bc_liveness.zig").successors;
const num = @import("cli_number.zig");

pub const Error = error{ Outside, OutOfMemory };

pub const max_protos = 64;
pub const max_loops_per_proto = 32;

pub fn jumpTarget(ins: bc.Instr, pc: usize) usize {
    return @intCast(@as(i64, @intCast(pc)) + 1 + ins.aux);
}

pub const LoopKind = enum(u8) { for_num, while_loop, repeat_loop };

pub const LoopSpan = struct {
    kind: LoopKind,
    header_pc: u32,
    /// First instruction inside the loop body (for_prep + 1, loop + 1).
    body_start: u32,
    /// Inclusive end of the loop (for_loop pc, or closer jmp/branch pc).
    end_pc: u32,
    /// For numeric `for_prep`: base register `a` (`R[a..a+3]` = idx, limit, step, `R[a+3]` = loop var).
    for_base: u16 = 0,
    /// Whether any `break` (jump past `end_pc`) or `ret` occurs inside the loop body.
    has_early_exit: bool = false,
};

pub const ProtoMeta = struct {
    id: u16,
    parent: ?u16,
    depth: u8,
    proto: *const bc.Proto,
    loops: []LoopSpan = &.{},
    /// For each pc: innermost enclosing loop index, or `none_loop`.
    enclosing_loop: []u16 = &.{},
};

pub const none_loop: u16 = std.math.maxInt(u16);

pub const Budget = struct {
    n: usize = 0,
    protos: usize = 0,
    closures: usize = 0,
    loops: usize = 0,
    tables: usize = 0,
    calls: usize = 0,
    has_dynamic_call: bool = false,

    pub fn count(self: *Budget, p: *const bc.Proto, depth: usize) Error!void {
        if (depth > 8 or self.protos >= max_protos or !p.dom.available() or !p.reg_live.available() or p.code.len > 1048576 or p.tbc_vars.len != 0 or p.is_vararg) {
            return error.Outside;
        }
        self.protos += 1;
        // Track registers that definitely hold a whitelisted builtin function so we can tell
        // whether a zero-closure chunk contains a dynamic / table-element / nil call.
        var builtin_reg: [256]u8 = @splat(0); // 1 = math/io module, 2 = callable builtin
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            self.n +|= 1;
            switch (ins.op) {
                .load_nil,
                .load_bool,
                .load_int,
                .load_const,
                .move,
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
                .sar,
                .add_rk,
                .sub_rk,
                .mul_rk,
                .div_rk,
                .idiv_rk,
                .mod_rk,
                .add_kr,
                .sub_kr,
                .mul_kr,
                .div_kr,
                .idiv_kr,
                .mod_kr,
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
                .loop,
                .new_table,
                .set_list,
                .get_index,
                .set_index,
                .get_index2,
                .set_index2,
                .get_field,
                .set_field,
                .get_upval,
                .set_upval,
                .close_upvalues,
                .ret,
                .halt,
                => {},
                .get_global => {
                    const name = num.bytes(p.constants[ins.b]) orelse return error.Outside;
                    if (!isAllowedGlobal(name)) return error.Outside;
                    if (ins.a < builtin_reg.len) {
                        builtin_reg[ins.a] = if (std.mem.eql(u8, name, "math") or std.mem.eql(u8, name, "io"))
                            1
                        else if (std.mem.eql(u8, name, "print") or std.mem.eql(u8, name, "tonumber"))
                            2
                        else
                            0;
                    }
                },
                .closure => {
                    self.closures += 1;
                    if (ins.a < builtin_reg.len) builtin_reg[ins.a] = 0;
                },
                .call => {
                    self.calls += 1;
                    if (ins.b != bc.all_results) self.n +|= ins.b;
                    if (ins.a >= builtin_reg.len or builtin_reg[ins.a] != 2) {
                        self.has_dynamic_call = true;
                    }
                    if (ins.a < builtin_reg.len) builtin_reg[ins.a] = 0;
                },
                else => return error.Outside,
            }
            for (successors(ins, @intCast(pc), p.code.len)) |s| if (s != null) {
                self.n +|= 1;
            };
            if (ins.op == .get_field) {
                if (ins.a < builtin_reg.len) {
                    builtin_reg[ins.a] = if (ins.b < builtin_reg.len and builtin_reg[ins.b] == 1) 2 else 0;
                }
            } else if (ins.op == .move) {
                if (ins.a < builtin_reg.len) {
                    builtin_reg[ins.a] = if (ins.b < builtin_reg.len) builtin_reg[ins.b] else 0;
                }
            } else if (ins.op != .get_global and ins.op != .closure and ins.op != .call and @import("call_closure_webs.zig").insWritesReg(ins, ins.a)) {
                if (ins.a < builtin_reg.len) builtin_reg[ins.a] = 0;
            }
            if (ins.op == .for_prep or ins.op == .loop) self.loops += 1;
            if (ins.op == .new_table) self.tables += 1;
        }
        for (p.protos) |child| try self.count(child, depth + 1);
    }
};

fn isAllowedGlobal(name: []const u8) bool {
    return std.mem.eql(u8, name, "arg") or
        std.mem.eql(u8, name, "tonumber") or
        std.mem.eql(u8, name, "print") or
        std.mem.eql(u8, name, "math") or
        std.mem.eql(u8, name, "io");
}

pub fn collectProtos(mem: std.mem.Allocator, root: *const bc.Proto, total: usize) Error![]ProtoMeta {
    const list = try mem.alloc(ProtoMeta, total);
    var count: usize = 0;
    try collectWalk(mem, root, null, 0, list, &count);
    std.debug.assert(count == total);
    return list;
}

fn collectWalk(
    mem: std.mem.Allocator,
    p: *const bc.Proto,
    parent: ?u16,
    depth: u8,
    out: []ProtoMeta,
    count: *usize,
) Error!void {
    const id: u16 = @intCast(count.*);
    count.* += 1;
    out[id] = .{
        .id = id,
        .parent = parent,
        .depth = depth,
        .proto = p,
    };
    try analyzeLoops(mem, &out[id]);
    for (p.protos) |child| {
        try collectWalk(mem, child, id, depth + 1, out, count);
    }
}

fn analyzeLoops(mem: std.mem.Allocator, meta: *ProtoMeta) Error!void {
    const p = meta.proto;
    var loops_buf: [max_loops_per_proto]LoopSpan = undefined;
    var nloops: usize = 0;

    for (p.code, 0..) |ins, pc| {
        if (!p.dom.reachable(@intCast(pc))) continue;
        switch (ins.op) {
            .for_prep => {
                const end_pc = jumpTarget(ins, pc);
                if (end_pc >= p.code.len or p.code[end_pc].op != .for_loop) return error.Outside;
                if (nloops >= max_loops_per_proto) return error.Outside;
                loops_buf[nloops] = .{
                    .kind = .for_num,
                    .header_pc = @intCast(pc),
                    .body_start = @intCast(pc + 1),
                    .end_pc = @intCast(end_pc),
                    .for_base = ins.a,
                };
                nloops += 1;
            },
            .loop => {
                const exit_pc = bc.loopMarkerExitChecked(ins, pc, p.code.len) orelse return error.Outside;
                if (exit_pc == 0 or exit_pc - 1 <= pc) return error.Outside;
                const lk = std.enums.fromInt(bc.LoopKind, ins.b) orelse return error.Outside;
                if (nloops >= max_loops_per_proto) return error.Outside;
                const kind: LoopKind = switch (lk) {
                    .while_loop => .while_loop,
                    .repeat_loop => .repeat_loop,
                };
                // For a while loop, the condition header precedes `loop` (target of closer jmp).
                var header_pc: u32 = @intCast(pc);
                if (kind == .while_loop and p.code[exit_pc - 1].op == .jmp) {
                    const t = jumpTarget(p.code[exit_pc - 1], exit_pc - 1);
                    if (t <= pc) header_pc = @intCast(t);
                }
                loops_buf[nloops] = .{
                    .kind = kind,
                    .header_pc = header_pc,
                    .body_start = @intCast(pc + 1),
                    .end_pc = @intCast(exit_pc - 1),
                };
                nloops += 1;
            },
            else => {},
        }
    }

    // Check early exits (`break` or `ret`) inside each loop body.
    for (loops_buf[0..nloops]) |*lp| {
        var pc: usize = lp.body_start;
        while (pc < lp.end_pc) : (pc += 1) {
            const ins = p.code[pc];
            if (ins.op == .ret) {
                lp.has_early_exit = true;
                break;
            }
            if (ins.op == .jmp) {
                const tgt = jumpTarget(ins, pc);
                if (tgt > lp.end_pc or tgt < lp.header_pc) {
                    lp.has_early_exit = true;
                    break;
                }
            }
            if (bc.condBranchOf(ins, pc)) |cb| {
                if (cb.target > @as(i64, lp.end_pc) or cb.target < @as(i64, lp.header_pc)) {
                    lp.has_early_exit = true;
                    break;
                }
            }
        }
    }

    meta.loops = try mem.dupe(LoopSpan, loops_buf[0..nloops]);
    meta.enclosing_loop = try mem.alloc(u16, p.code.len);
    @memset(meta.enclosing_loop, none_loop);
    for (0..p.code.len) |pc| {
        var best: u16 = none_loop;
        var best_span: u32 = std.math.maxInt(u32);
        for (meta.loops, 0..) |lp, li| {
            if (pc >= lp.header_pc and pc <= lp.end_pc) {
                const span = lp.end_pc - lp.header_pc;
                if (span < best_span) {
                    best_span = span;
                    best = @intCast(li);
                }
            }
        }
        meta.enclosing_loop[pc] = best;
    }
}

pub fn findChildProtoId(protos: []const ProtoMeta, parent_id: u16, child_ptr: *const bc.Proto) ?u16 {
    for (protos) |m| {
        if (m.parent == parent_id and m.proto == child_ptr) return m.id;
    }
    return null;
}
