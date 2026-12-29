//! Whole-program prototype tree budget, opcode gate, loop discovery, and
//! dynamic-table eligibility check for Phase 2C table-fallback-v1.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const String = @import("../../src/string.zig").String;
const successors = @import("../../src/bc_liveness.zig").successors;

pub const Error = error{ Outside, OutOfMemory };

pub const max_protos = 64;
pub const max_loops_per_proto = 32;
pub const max_instrs = 16384;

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
};

pub const Budget = struct {
    n: usize = 0,
    protos: usize = 0,
    loops: usize = 0,
    new_tables: usize = 0,
    closures: usize = 0,
    needs_dynamic_table: bool = false,
    has_refused_feature: bool = false,
    refuse_line: u32 = 1,
    refuse_op: []const u8 = "table_fallback",

    fn noteRefusal(self: *Budget, p: *const bc.Proto, pc: usize, op_name: []const u8) void {
        if (!self.has_refused_feature) {
            self.has_refused_feature = true;
            self.refuse_line = if (pc < p.spans.len) p.spans[pc].line else 1;
            self.refuse_op = op_name;
        }
    }

    pub fn count(self: *Budget, p: *const bc.Proto, depth: usize) Error!void {
        if (depth > 8 or self.protos >= max_protos or p.is_vararg or p.code.len == 0) return error.Outside;
        if (self.n + p.code.len > max_instrs) return error.Outside;
        self.protos += 1;
        self.n += p.code.len;

        const is_main = depth == 0;
        var in_loop_depth: usize = 0;
        var loop_starts: [max_loops_per_proto]usize = undefined;
        var loop_ends: [max_loops_per_proto]usize = undefined;
        var loop_end_count: usize = 0;

        // Track whether this proto looks like a pure top-level 1-based bool/int
        // array (such as dirty/frames/seating/inventory/sensors/survey in
        // aot/trials/images.tsv) so we never intercept those pinned legacy images.
        var has_non_scalar_table_store = false;
        var has_field_op = false;
        var has_non_for_index = false;
        var has_table_in_loop_or_fn = false;
        var has_table_eq = false;
        var has_table_move = false;
        var has_nested_or_multi_table = false;
        var has_extra_feature = false;

        // First scan: collect loop ranges in this proto for simple loop-nesting checks.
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

        // Track which registers hold simple int/bool scalars or new tables locally
        // for the lightweight pinned-image preservation heuristic.
        var reg_is_table: [256]bool = @splat(false);
        var reg_is_scalar: [256]bool = @splat(false);
        var reg_is_for_var: [256]bool = @splat(false);

        for (p.code, 0..) |ins, pc| {
            // Track active loop depth via simple pc inclusion in loop_ends.
            in_loop_depth = 0;
            for (0..loop_end_count) |li| {
                if (pc >= loop_starts[li] and pc <= loop_ends[li]) in_loop_depth += 1;
            }

            switch (ins.op) {
                .load_nil => {
                    if (ins.a < 256) {
                        reg_is_table[ins.a] = false;
                        reg_is_scalar[ins.a] = false;
                    }
                },
                .load_bool => {
                    if (ins.a < 256) {
                        reg_is_table[ins.a] = false;
                        reg_is_scalar[ins.a] = true;
                    }
                },
                .load_int => {
                    if (ins.a < 256) {
                        reg_is_table[ins.a] = false;
                        reg_is_scalar[ins.a] = true;
                    }
                },
                .load_const => {
                    const k = p.constants[ins.b];
                    if (k.isHeap() and k.heapType() != .string) return error.Outside;
                    if (k.isFloat() or (k.isHeap() and k.heapType() == .string)) has_extra_feature = true;
                    if (ins.a < 256) {
                        reg_is_table[ins.a] = false;
                        reg_is_scalar[ins.a] = k.isInt();
                    }
                },
                .move => {
                    if (ins.a < 256 and ins.b < 256) {
                        if (reg_is_table[ins.b] or reg_is_table[ins.a]) has_table_move = true;
                        reg_is_table[ins.a] = reg_is_table[ins.b];
                        reg_is_scalar[ins.a] = reg_is_scalar[ins.b];
                    }
                },
                .new_table => {
                    self.new_tables += 1;
                    if (!is_main or in_loop_depth > 0) has_table_in_loop_or_fn = true;
                    if (self.new_tables > 1) has_nested_or_multi_table = true;
                    if (ins.a < 256) {
                        reg_is_table[ins.a] = true;
                        reg_is_scalar[ins.a] = false;
                    }
                },
                .get_field, .set_field => {
                    has_field_op = true;
                    if (ins.op == .get_field and ins.a < 256) {
                        reg_is_table[ins.a] = false;
                        reg_is_scalar[ins.a] = false;
                    }
                },
                .set_index => {
                    if (ins.c < 256 and !reg_is_scalar[ins.c]) has_non_scalar_table_store = true;
                    if (ins.b < 256 and !reg_is_for_var[ins.b]) has_non_for_index = true;
                    if (ins.c < 256 and reg_is_table[ins.c]) has_nested_or_multi_table = true;
                },
                .get_index => {
                    if (ins.a < 256) {
                        reg_is_table[ins.a] = false;
                        reg_is_scalar[ins.a] = false;
                    }
                },
                .get_index2, .set_index2 => {
                    has_nested_or_multi_table = true;
                    if (ins.op == .get_index2 and ins.a < 256) {
                        reg_is_table[ins.a] = false;
                        reg_is_scalar[ins.a] = false;
                    }
                },
                .set_list => {
                    has_non_scalar_table_store = true;
                },
                .eq, .ne, .jeq => {
                    if ((ins.b < 256 and reg_is_table[ins.b]) or (ins.c < 256 and reg_is_table[ins.c])) {
                        has_table_eq = true;
                    }
                },
                .for_prep => {
                    self.loops += 1;
                    if (ins.a + 3 < 256) {
                        reg_is_for_var[ins.a + 3] = true;
                        reg_is_scalar[ins.a + 3] = true;
                    }
                },
                .for_loop => {},
                .loop => {
                    self.loops += 1;
                },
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
                .mod_rk,
                .idiv_rk,
                .pow_rk,
                .add_kr,
                .sub_kr,
                .mul_kr,
                .div_kr,
                .mod_kr,
                .idiv_kr,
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
                .jlt_k,
                .jle_k,
                .jgt_k,
                .jge_k,
                .jeq_p,
                .jeq_s,
                .jeq_n,
                .get_upval,
                .set_upval,
                .close_upvalues,
                .call,
                .ret,
                .halt,
                => {
                    if (ins.op == .not or ins.op == .lt or ins.op == .le or ins.op == .gt or ins.op == .ge or
                        ins.op == .eq_p or ins.op == .ne_p or ins.op == .eq_s or ins.op == .ne_s or
                        ins.op == .eq_n or ins.op == .ne_n)
                    {
                        if (ins.a < 256) {
                            reg_is_table[ins.a] = false;
                            reg_is_scalar[ins.a] = true;
                        }
                    } else if (ins.op == .add or ins.op == .sub or ins.op == .mul or ins.op == .idiv or ins.op == .mod or
                        ins.op == .band or ins.op == .bor or ins.op == .bxor or ins.op == .shl or ins.op == .shr or ins.op == .sar)
                    {
                        if (ins.a < 256) {
                            reg_is_table[ins.a] = false;
                            reg_is_scalar[ins.a] = (ins.b < 256 and reg_is_scalar[ins.b]) and (ins.c < 256 and reg_is_scalar[ins.c]);
                        }
                    } else if (ins.op == .add_rk or ins.op == .sub_rk or ins.op == .mul_rk or ins.op == .idiv_rk or ins.op == .mod_rk or
                        ins.op == .band_rk or ins.op == .bor_rk or ins.op == .bxor_rk or ins.op == .shl_rk or ins.op == .shr_rk)
                    {
                        if (ins.a < 256) {
                            reg_is_table[ins.a] = false;
                            reg_is_scalar[ins.a] = (ins.b < 256 and reg_is_scalar[ins.b]) and p.constants[ins.c].isInt();
                        }
                    } else if (ins.op == .add_kr or ins.op == .sub_kr or ins.op == .mul_kr or ins.op == .idiv_kr or ins.op == .mod_kr) {
                        if (ins.a < 256) {
                            reg_is_table[ins.a] = false;
                            reg_is_scalar[ins.a] = (ins.b < 256 and reg_is_scalar[ins.b]) and p.constants[ins.c].isInt();
                        }
                    } else if (ins.op == .neg or ins.op == .bnot) {
                        if (ins.a < 256) {
                            reg_is_table[ins.a] = false;
                            reg_is_scalar[ins.a] = (ins.b < 256 and reg_is_scalar[ins.b]);
                        }
                    } else if (ins.op == .div or ins.op == .pow or ins.op == .div_rk or ins.op == .pow_rk or ins.op == .div_kr or ins.op == .pow_kr or ins.op == .call or ins.op == .get_upval or ins.op == .len) {
                        if (ins.a < 256) {
                            reg_is_table[ins.a] = false;
                            reg_is_scalar[ins.a] = false;
                        }
                    }
                },
                .closure => {
                    self.closures += 1;
                    if (ins.b >= p.protos.len) return error.Outside;
                    try self.count(p.protos[ins.b], depth + 1);
                },
                .get_global => {
                    const k = p.constants[ins.b];
                    if (!k.isHeap() or k.heapType() != .string) return error.Outside;
                    const name = String.fromHeader(k.asHeap()).bytes();
                    if (std.mem.eql(u8, name, "setmetatable") or
                        std.mem.eql(u8, name, "getmetatable") or
                        std.mem.eql(u8, name, "coroutine") or
                        std.mem.eql(u8, name, "pcall") or
                        std.mem.eql(u8, name, "xpcall") or
                        std.mem.eql(u8, name, "load") or
                        std.mem.eql(u8, name, "loadfile") or
                        std.mem.eql(u8, name, "dofile") or
                        std.mem.eql(u8, name, "pairs") or
                        std.mem.eql(u8, name, "ipairs") or
                        std.mem.eql(u8, name, "next") or
                        std.mem.eql(u8, name, "rawget") or
                        std.mem.eql(u8, name, "rawset") or
                        std.mem.eql(u8, name, "rawequal") or
                        std.mem.eql(u8, name, "tostring"))
                    {
                        self.noteRefusal(p, pc, name);
                        return error.Outside;
                    }
                    if (std.mem.eql(u8, name, "math") or
                        std.mem.eql(u8, name, "io") or
                        std.mem.eql(u8, name, "type") or
                        std.mem.eql(u8, name, "error"))
                    {
                        has_extra_feature = true;
                    } else if (!std.mem.eql(u8, name, "arg") and
                        !std.mem.eql(u8, name, "print") and
                        !std.mem.eql(u8, name, "tonumber"))
                    {
                        return error.Outside;
                    }
                },
                .concat, .interp, .tostr, .itern, .tfor_prep, .tfor_loop, .set_global, .def_global, .tbc, .close, .ret_close, .vararg_first, .vararg_len, .vararg_get, .vararg_spread, .intrinsic, .native_act, .jfor_loop, .jloop, .jfunc_head, .jcont => {
                    self.noteRefusal(p, pc, @tagName(ins.op));
                    return error.Outside;
                },
            }
        }

        if (has_table_in_loop_or_fn or has_nested_or_multi_table or has_table_move or
            has_table_eq or has_field_op or has_non_scalar_table_store or has_non_for_index or
            has_extra_feature or self.closures > 0)
        {
            self.needs_dynamic_table = true;
        }
    }
};

pub fn discoverLoops(mem: std.mem.Allocator, p: *const bc.Proto) Error![]LoopSpan {
    var list: std.ArrayList(LoopSpan) = .empty;
    for (p.code, 0..) |ins, pc| {
        switch (ins.op) {
            .for_prep => {
                const target = jumpTarget(ins, pc);
                if (target >= p.code.len or p.code[target].op != .for_loop) return error.Outside;
                if (list.items.len >= max_loops_per_proto) return error.Outside;
                try list.append(mem, .{
                    .kind = .for_num,
                    .header_pc = @intCast(pc),
                    .body_start = @intCast(pc + 1),
                    .end_pc = @intCast(target),
                    .for_base = ins.a,
                });
            },
            .loop => {
                const exit_pc = jumpTarget(ins, pc);
                if (exit_pc <= pc + 1 or exit_pc > p.code.len) return error.Outside;
                const kind: LoopKind = if (ins.b == 1) .repeat_loop else .while_loop;
                if (list.items.len >= max_loops_per_proto) return error.Outside;
                try list.append(mem, .{
                    .kind = kind,
                    .header_pc = @intCast(pc),
                    .body_start = @intCast(pc + 1),
                    .end_pc = @intCast(exit_pc - 1),
                });
            },
            else => {},
        }
    }
    // Compute parent & nesting depth for each discovered loop.
    for (list.items, 0..) |*lp, i| {
        var best_parent: ?u16 = null;
        var best_len: u32 = std.math.maxInt(u32);
        for (list.items, 0..) |other, j| {
            if (i == j) continue;
            if (other.header_pc < lp.header_pc and other.end_pc >= lp.end_pc) {
                const span = other.end_pc - other.header_pc;
                if (span < best_len) {
                    best_len = span;
                    best_parent = @intCast(j);
                }
            }
        }
        lp.parent = best_parent;
    }
    for (list.items) |*lp| {
        var d: u8 = 1;
        var cur = lp.parent;
        while (cur) |pi| : (cur = list.items[pi].parent) {
            d +|= 1;
            if (d > 16) return error.Outside;
        }
        lp.depth = d;
    }
    return try list.toOwnedSlice(mem);
}

pub fn enclosingLoop(loops: []const LoopSpan, pc: u32) ?u16 {
    var best: ?u16 = null;
    var best_span: u32 = std.math.maxInt(u32);
    for (loops, 0..) |lp, i| {
        if (pc >= lp.body_start and pc <= lp.end_pc) {
            const span = lp.end_pc - lp.header_pc;
            if (span < best_span) {
                best_span = span;
                best = @intCast(i);
            }
        }
    }
    return best;
}

pub fn verifyReachableCfg(mem: std.mem.Allocator, p: *const bc.Proto) Error![]bool {
    const reach = try mem.alloc(bool, p.code.len);
    @memset(reach, false);
    const work = try mem.alloc(usize, p.code.len);
    var head: usize = 0;
    var tail: usize = 0;
    reach[0] = true;
    work[tail] = 0;
    tail += 1;
    while (head < tail) {
        const pc = work[head];
        head += 1;
        const succ = successors(p, pc);
        for (succ.slice()) |s| {
            if (s < p.code.len and !reach[s]) {
                reach[s] = true;
                work[tail] = s;
                tail += 1;
            }
        }
    }
    return reach;
}
