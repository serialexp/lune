//! Whole-program prototype tree walker, bounded compile-time budget (Gate 6),
//! opcode gate, and loop discovery for Phase 3 cross-call-loop-v1.
//!
//! All loops and traversals are strictly bounded (O(V+E)) with countable work
//! counters so adversarial inputs (large CFGs, mutual recursion, 17+ record
//! fields, many aliases, budget-zero) terminate cleanly in predictable memory.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const String = @import("../../src/string.zig").String;
const successors = @import("../../src/bc_liveness.zig").successors;

pub const Error = error{ Outside, ProofBudget, OutOfMemory };

pub const max_protos: usize = 64;
pub const max_loops_per_proto: usize = 32;
pub const max_instrs: usize = 16384;
pub const max_record_fields: usize = 64; // handles 17+ record fields cleanly (Gate 6)
pub const max_sites: usize = 128;
pub const max_small_set: usize = 8;

pub fn jumpTarget(ins: bc.Instr, pc: usize) usize {
    return @intCast(@as(i64, @intCast(pc)) + 1 + ins.aux);
}

pub const LoopKind = enum(u8) { for_num, while_loop, repeat_loop };

pub const LoopSpan = struct {
    kind: LoopKind,
    header_pc: u32,
    body_start: u32,
    end_pc: u32,
    for_base: u16 = 0,
    parent: ?u16 = null,
    depth: u8 = 1,
    init_step_seen: bool = false,
    init_step_may_float: bool = false,
    init_step_i64: bool = false,
    const_step: ?i64 = null,
};

pub const Budget = struct {
    n: usize = 0,
    protos: usize = 0,
    loops: usize = 0,
    new_tables: usize = 0,
    closures: usize = 0,
    calls_in_loops: usize = 0,
    divmod_in_loops: usize = 0,
    float_ops_in_loops: usize = 0,
    array_ops_in_loops: usize = 0,
    field_ops_in_loops: usize = 0,
    set_fields: usize = 0,
    has_nested_field_or_index: bool = false,
    has_refused_feature: bool = false,
    refuse_line: u32 = 1,
    refuse_op: []const u8 = "cross_call_loop",
    /// Gate 6 countable budget (0 triggers clean budget-zero fallback/refusal).
    max_steps: usize = 65536,
    steps: usize = 0,

    pub fn charge(self: *Budget, amount: usize) Error!void {
        if (self.steps +| amount > self.max_steps) return error.ProofBudget;
        self.steps += amount;
    }

    fn noteRefusal(self: *Budget, p: *const bc.Proto, pc: usize, op_name: []const u8) void {
        if (!self.has_refused_feature) {
            self.has_refused_feature = true;
            self.refuse_line = if (pc < p.spans.len) p.spans[pc].line else 1;
            self.refuse_op = op_name;
        }
    }

    /// Fast O(code.len) check: does this program have any loop with arrays,
    /// floor-div/mod, float ops, or calls that could benefit from Phase 3?
    pub fn mayBenefit(self: *const Budget) bool {
        if (self.set_fields > 16 or self.has_nested_field_or_index) return true;
        if (self.loops == 0) return false;
        return self.array_ops_in_loops > 0 or
            self.divmod_in_loops > 0 or
            self.float_ops_in_loops > 0 or
            self.calls_in_loops > 0;
    }

    pub fn count(self: *Budget, p: *const bc.Proto, depth: usize) Error!void {
        if (depth > 8 or self.protos >= max_protos or p.is_vararg or p.code.len == 0) return error.Outside;
        if (self.n + p.code.len > max_instrs) return error.Outside;
        try self.charge(p.code.len);
        self.protos += 1;
        self.n += p.code.len;

        var loop_starts: [max_loops_per_proto]usize = undefined;
        var loop_ends: [max_loops_per_proto]usize = undefined;
        var loop_end_count: usize = 0;

        for (p.code, 0..) |ins, pc| {
            switch (ins.op) {
                .for_prep => {
                    const target = jumpTarget(ins, pc);
                    if (target < p.code.len and p.code[target].op == .for_loop) {
                        if (loop_end_count < max_loops_per_proto) {
                            loop_starts[loop_end_count] = pc + 1;
                            loop_ends[loop_end_count] = target;
                            loop_end_count += 1;
                        }
                    }
                },
                .loop => {
                    const exit_pc = jumpTarget(ins, pc);
                    if (exit_pc > pc + 1 and exit_pc <= p.code.len) {
                        if (loop_end_count < max_loops_per_proto) {
                            loop_starts[loop_end_count] = pc + 1;
                            loop_ends[loop_end_count] = exit_pc - 1;
                            loop_end_count += 1;
                        }
                    }
                },
                else => {},
            }
        }

        for (p.code, 0..) |ins, pc| {
            var in_loop = false;
            for (0..loop_end_count) |li| {
                if (pc >= loop_starts[li] and pc <= loop_ends[li]) {
                    in_loop = true;
                    break;
                }
            }

            switch (ins.op) {
                .load_nil, .load_bool, .load_int, .move => {},
                .load_const => {
                    const k = p.constants[ins.b];
                    if (k.isHeap() and k.heapType() != .string) return error.Outside;
                    if (in_loop and k.isFloat()) self.float_ops_in_loops += 1;
                },
                .new_table => {
                    self.new_tables += 1;
                },
                .get_field, .set_field => {
                    if (ins.op == .set_field) self.set_fields += 1;
                    if (depth > 0) self.has_nested_field_or_index = true;
                    if (in_loop) self.field_ops_in_loops += 1;
                },
                .get_index, .set_index, .get_index2, .set_index2 => {
                    if (depth > 0) self.has_nested_field_or_index = true;
                    if (in_loop) self.array_ops_in_loops += 1;
                },
                .set_list => {},
                .for_prep => {
                    self.loops += 1;
                },
                .for_loop => {},
                .loop => {
                    self.loops += 1;
                },
                .idiv, .mod, .idiv_rk, .mod_rk, .idiv_kr, .mod_kr => {
                    if (in_loop) self.divmod_in_loops += 1;
                },
                .div, .div_rk, .div_kr => {
                    if (in_loop) self.float_ops_in_loops += 1;
                },
                .add,
                .sub,
                .mul,
                .pow,
                .add_rk,
                .sub_rk,
                .mul_rk,
                .pow_rk,
                .add_kr,
                .sub_kr,
                .mul_kr,
                .pow_kr,
                .neg,
                .band,
                .bor,
                .bxor,
                .bnot,
                .shl,
                .shr,
                .sar,
                .band_rk,
                .bor_rk,
                .bxor_rk,
                .shl_rk,
                .shr_rk,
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
                .jeq,
                .jlt,
                .jle,
                .jgt,
                .jge,
                .jlt_k,
                .jle_k,
                .jgt_k,
                .jge_k,
                .jeq_p,
                .jeq_s,
                .jeq_n,
                .not,
                .len,
                .jmp,
                .jmp_if_true,
                .jmp_if_false,
                .jmp_if_not_nil,
                .get_upval,
                .set_upval,
                .close_upvalues,
                .ret,
                .halt,
                => {},
                .call => {
                    if (in_loop) self.calls_in_loops += 1;
                },
                .closure => {
                    self.closures += 1;
                    const child = p.protos[ins.b];
                    try self.count(child, depth + 1);
                },
                .get_global => {
                    const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                    if (std.mem.eql(u8, name, "setmetatable") or
                        std.mem.eql(u8, name, "getmetatable") or
                        std.mem.eql(u8, name, "rawget") or
                        std.mem.eql(u8, name, "rawset") or
                        std.mem.eql(u8, name, "rawequal") or
                        std.mem.eql(u8, name, "pairs") or
                        std.mem.eql(u8, name, "ipairs") or
                        std.mem.eql(u8, name, "next"))
                    {
                        self.noteRefusal(p, pc, name);
                        return error.Outside;
                    }
                    if (!std.mem.eql(u8, name, "arg") and
                        !std.mem.eql(u8, name, "print") and
                        !std.mem.eql(u8, name, "tonumber") and
                        !std.mem.eql(u8, name, "math") and
                        !std.mem.eql(u8, name, "io") and
                        !std.mem.eql(u8, name, "type") and
                        !std.mem.eql(u8, name, "error"))
                    {
                        return error.Outside;
                    }
                },
                .set_global,
                .tfor_prep,
                .tfor_loop,
                .itern,
                .concat,
                => {
                    self.noteRefusal(p, pc, @tagName(ins.op));
                    return error.Outside;
                },
                else => return error.Outside,
            }
        }
    }
};

pub fn findLoops(mem: std.mem.Allocator, p: *const bc.Proto) Error![]LoopSpan {
    var list: std.ArrayList(LoopSpan) = .empty;
    var seen_headers = try mem.alloc(bool, p.code.len);
    @memset(seen_headers, false);

    // 1. Numeric `for_prep .. for_loop`
    for (p.code, 0..) |ins, pc| {
        if (ins.op == .for_prep) {
            const target = jumpTarget(ins, pc);
            if (target < p.code.len and p.code[target].op == .for_loop and p.code[target].a == ins.a) {
                try list.append(mem, .{
                    .kind = .for_num,
                    .header_pc = @intCast(pc),
                    .body_start = @intCast(pc + 1),
                    .end_pc = @intCast(target),
                    .for_base = ins.a,
                });
                seen_headers[pc] = true;
            }
        }
    }

    // 2. Structured `loop` markers (`while` / `repeat`)
    for (p.code, 0..) |ins, pc| {
        if (ins.op == .loop) {
            const exit_pc = jumpTarget(ins, pc);
            if (exit_pc > pc + 1 and exit_pc <= p.code.len) {
                var back_pc: usize = exit_pc - 1;
                var kind: LoopKind = .while_loop;
                var found = false;
                var scan = exit_pc;
                while (scan > pc + 1) {
                    scan -= 1;
                    const s = p.code[scan];
                    if (s.op == .jmp or s.op == .jmp_if_false or s.op == .jmp_if_true) {
                        const tgt = jumpTarget(s, scan);
                        if (tgt <= pc + 1 and tgt >= pc) {
                            back_pc = scan;
                            kind = if (s.op == .jmp) .while_loop else .repeat_loop;
                            found = true;
                            break;
                        }
                    }
                }
                if (found and !seen_headers[pc]) {
                    try list.append(mem, .{
                        .kind = kind,
                        .header_pc = @intCast(pc),
                        .body_start = @intCast(pc + 1),
                        .end_pc = @intCast(back_pc),
                    });
                    seen_headers[pc] = true;
                }
            }
        }
    }

    // 3. Fallback backward-branch loop detection
    for (p.code, 0..) |ins, pc| {
        const s = successors(ins, @intCast(pc), p.code.len);
        for (s) |opt_tgt| {
            const tgt = opt_tgt orelse continue;
            if (tgt <= pc and !seen_headers[tgt] and ins.op != .for_loop) {
                const kind: LoopKind = if (ins.op == .jmp) .while_loop else .repeat_loop;
                try list.append(mem, .{
                    .kind = kind,
                    .header_pc = @intCast(tgt),
                    .body_start = @intCast(tgt),
                    .end_pc = @intCast(pc),
                });
                seen_headers[tgt] = true;
            }
        }
    }

    if (list.items.len > max_loops_per_proto) return error.Outside;

    // Sort outer-before-inner and assign parent / depth
    std.mem.sort(LoopSpan, list.items, {}, struct {
        fn less(_: void, a: LoopSpan, b: LoopSpan) bool {
            if (a.header_pc != b.header_pc) return a.header_pc < b.header_pc;
            return a.end_pc > b.end_pc;
        }
    }.less);

    for (list.items, 0..) |*lp, i| {
        var best_parent: ?u16 = null;
        var best_span: u32 = std.math.maxInt(u32);
        for (list.items, 0..) |cand, j| {
            if (i == j) continue;
            if (cand.header_pc <= lp.header_pc and cand.end_pc >= lp.end_pc) {
                const span = cand.end_pc - cand.header_pc;
                if (span < best_span) {
                    best_span = span;
                    best_parent = @intCast(j);
                }
            }
        }
        lp.parent = best_parent;
        if (best_parent) |pi| {
            lp.depth = list.items[pi].depth + 1;
        } else {
            lp.depth = 1;
        }
    }

    return list.toOwnedSlice(mem);
}
