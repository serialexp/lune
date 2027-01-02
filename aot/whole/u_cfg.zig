//! Stratum 0: Unified Whole-Program CFG, Pre-SSA Upvalue Promotion & Frontend Refusal Gate.
//!
//! Parses a compiled `bc.Proto` tree into a flat, dynamic-sized whole-program CFG:
//!   * Zero `[256]` register arrays and zero `u256`/`StaticBitSet(256)` bitsets.
//!   * Upfront refusal (exact `line` + `operation`) of everything without its own native trial:
//!     string building (`..`, interpolation, `tostring`, `string.*`), user globals, `table.*`,
//!     `raw*`, `assert`, `select`, `io.*`, `pairs`/`ipairs`/`next`, varargs and `<close>`.
//!     `get_global` is an allowlist, so a builtin nobody listed is refused, not compiled.
//!   * Pre-SSA upvalue promotion: marks every captured local register and every
//!     `close_upvalues` / loop-capture edge BEFORE dataflow analysis (`u_proof.zig`).
//!   * Interned read-only string literal table.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const value = @import("../../src/value.zig");
const String = @import("../../src/string.zig").String;
const globals_mod = @import("globals.zig");

pub const FailureInfo = struct {
    line: u32 = 1,
    op: []const u8 = "source",
};

/// Unified runtime value tag (0..7) shared across registers, stack slots,
/// upvalue cells, dynamic tables, and runtime helpers.
pub const ValTag = enum(u8) {
    nil = 0,
    int = 1,
    float = 2,
    boolean = 3,
    string = 4,
    table = 5,
    closure = 6,
    builtin = 7,
};

/// Static builtin IDs stored in payload when tag == .builtin (never 0/NULL table ptr!).
pub const BuiltinId = enum(u16) {
    none = 0,
    // Global functions
    b_print = 1,
    b_tonumber = 2,
    b_type = 4,
    b_error = 6,
    // Global namespaces
    ns_arg = 20,
    ns_math = 21,
    // math.* functions (sealed/trialed surface only; Rule Z-0)
    math_floor = 30,
    math_ceil = 31,
    math_abs = 32,
    math_sqrt = 33,
    math_min = 34,
    math_max = 35,
    math_fmod = 43,

    pub fn fromGlobalName(name: []const u8) ?BuiltinId {
        if (std.mem.eql(u8, name, "print")) return .b_print;
        if (std.mem.eql(u8, name, "tonumber")) return .b_tonumber;
        if (std.mem.eql(u8, name, "type")) return .b_type;
        if (std.mem.eql(u8, name, "error")) return .b_error;
        if (std.mem.eql(u8, name, "arg")) return .ns_arg;
        if (std.mem.eql(u8, name, "math")) return .ns_math;
        return null;
    }

    pub fn fromMathField(name: []const u8) ?BuiltinId {
        if (std.mem.eql(u8, name, "floor")) return .math_floor;
        if (std.mem.eql(u8, name, "ceil")) return .math_ceil;
        if (std.mem.eql(u8, name, "abs")) return .math_abs;
        if (std.mem.eql(u8, name, "sqrt")) return .math_sqrt;
        if (std.mem.eql(u8, name, "min")) return .math_min;
        if (std.mem.eql(u8, name, "max")) return .math_max;
        if (std.mem.eql(u8, name, "fmod")) return .math_fmod;
        return null;
    }

    /// The whole `math` surface with a native trial. Any other member is refused.
    pub fn isTrialedMathMember(name: []const u8) bool {
        for ([_][]const u8{ "pi", "huge", "maxinteger", "mininteger" }) |c| if (std.mem.eql(u8, name, c)) return true;
        return fromMathField(name) != null;
    }
};

pub fn isReservedGlobal(name: []const u8) bool {
    for (globals_mod.reserved) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return false;
}

pub const Block = struct {
    id: u32,
    start_pc: u32,
    end_pc: u32, // exclusive
    succs: []u32 = &.{},
    preds: []u32 = &.{},
    loop_id: ?u32 = null,
};

pub const LoopInfo = struct {
    id: u32,
    header_pc: u32,
    latch_pc: u32,
    exit_pc: u32,
    parent_loop: ?u32 = null,
    depth: u16 = 1,
    has_child_loop: bool = false,
    is_for_loop: bool = false,
    for_base_reg: u16 = 0,
    for_prep_pc: ?u32 = null,
};

pub const AllocSite = struct {
    id: u32,
    func_id: u32,
    pc: u32,
    line: u32,
    dst_reg: u16,
    hint_hash: u16,
    loop_id: ?u32,
};

pub const UpvalBinding = struct {
    in_stack: bool,
    index: u16,
    /// If in_stack == true, points to parent's local capture cell index.
    /// If in_stack == false, points to parent's upvalue index.
    parent_cell_idx: u16 = 0,
};

pub const FuncCfg = struct {
    id: u32,
    parent_id: ?u32,
    proto: *const bc.Proto,
    fn_name: ?[]const u8,
    num_regs: u16,
    num_params: u16,
    blocks: []Block = &.{},
    pc_to_block: []u32 = &.{},
    loops: []LoopInfo = &.{},
    /// Dynamic per-register capture metadata (length == num_regs; zero [256] caps!).
    reg_captured: []bool = &.{},
    reg_captured_mutated: []bool = &.{},
    /// Maps a captured register `r` to a dense local cell index `0..num_local_cells-1`, or `null`.
    reg_cell_idx: []?u16 = &.{},
    num_local_cells: u16 = 0,
    /// Child proto index -> flat func_id.
    child_func_ids: []u32 = &.{},
    /// Upvalue descriptions matching `proto.upvalues`.
    upvals: []UpvalBinding = &.{},
    has_close_upvalues: bool = false,
    has_calls: bool = false,
    has_all_results: bool = false,
    /// Per-pc allocation site ID if `code[pc].op == .new_table`, else null.
    pc_site_id: []?u32 = &.{},
    /// Per-pc enclosing loop ID (innermost), or null.
    pc_loop_id: []?u32 = &.{},
};

pub const Program = struct {
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    funcs: []FuncCfg,
    sites: []AllocSite,
    strings: [][]const u8,
    string_map: std.StringHashMapUnmanaged(u32) = .empty,
    has_any_print: bool = false,
    has_any_arg: bool = false,
    has_any_table: bool = false,
    has_any_closure: bool = false,
    has_any_call: bool = false,
    has_any_float: bool = false,
    has_any_pow: bool = false,
    has_any_fmod: bool = false,
    has_any_tonumber: bool = false,

    pub fn deinit(self: *Program) void {
        self.arena.deinit();
    }

    pub fn internString(self: *Program, bytes: []const u8) u32 {
        return self.string_map.get(bytes) orelse 0;
    }

    pub fn lineOf(proto: *const bc.Proto, pc: u32) u32 {
        if (pc < proto.spans.len) return proto.spans[pc].line;
        if (proto.spans.len > 0) return proto.spans[proto.spans.len - 1].line;
        return 1;
    }

    pub fn constString(proto: *const bc.Proto, idx: u16) ?[]const u8 {
        if (idx >= proto.constants.len) return null;
        const v = proto.constants[idx];
        if (v.tag != .heap_ref) return null;
        const hdr = v.payload.ptr orelse return null;
        return String.fromHeader(hdr).bytes();
    }
};

const BuildState = struct {
    mem: std.mem.Allocator,
    funcs: std.ArrayList(FuncCfg) = .empty,
    sites: std.ArrayList(AllocSite) = .empty,
    strings: std.ArrayList([]const u8) = .empty,
    string_map: std.StringHashMapUnmanaged(u32) = .empty,
    failure: *FailureInfo,
    has_any_print: bool = false,
    has_any_arg: bool = false,
    has_any_table: bool = false,
    has_any_closure: bool = false,
    has_any_call: bool = false,
    has_any_float: bool = false,
    has_any_pow: bool = false,
    has_any_fmod: bool = false,
    has_any_tonumber: bool = false,

    fn fail(self: *BuildState, proto: *const bc.Proto, pc: u32, op_name: []const u8, err: anyerror) anyerror {
        self.failure.* = .{
            .line = Program.lineOf(proto, pc),
            .op = op_name,
        };
        return err;
    }

    fn addString(self: *BuildState, bytes: []const u8) !u32 {
        if (self.string_map.get(bytes)) |id| return id;
        const id: u32 = @intCast(self.strings.items.len);
        const dup = try self.mem.dupe(u8, bytes);
        try self.strings.append(self.mem, dup);
        try self.string_map.put(self.mem, dup, id);
        return id;
    }
};

fn inferChildName(parent: *const bc.Proto, closure_pc: u32, child: *const bc.Proto) ?[]const u8 {
    if (child.name.len > 0 and !std.mem.eql(u8, child.name, bc.anonymous_name)) {
        return child.name;
    }
    const dst = parent.code[closure_pc].a;
    // Check if the immediate next instruction assigns this closure to a field
    if (closure_pc + 1 < parent.code.len) {
        const next = parent.code[closure_pc + 1];
        if (next.op == .set_field and next.c == dst) {
            if (Program.constString(parent, next.b)) |nm| return nm;
        }
    }
    // Check LocalVar table for a local becoming visible right after `closure`
    for (parent.locals) |loc| {
        switch (loc.loc) {
            .reg => |r| {
                if (r == dst and (loc.start_pc == closure_pc or loc.start_pc == closure_pc + 1)) {
                    return loc.name;
                }
            },
            .literal => {},
        }
    }
    return bc.anonymous_name;
}

fn flattenProto(
    st: *BuildState,
    proto: *const bc.Proto,
    parent_id: ?u32,
    fn_name: ?[]const u8,
) anyerror!u32 {
    const fid: u32 = @intCast(st.funcs.items.len);
    const num_regs: u16 = @max(proto.num_registers, @as(u16, proto.num_params));

    // Reserve slot
    try st.funcs.append(st.mem, .{
        .id = fid,
        .parent_id = parent_id,
        .proto = proto,
        .fn_name = fn_name,
        .num_regs = num_regs,
        .num_params = proto.num_params,
    });

    // Intern all string constants & scan for floats
    for (proto.constants) |cv| {
        if (cv.tag == .float) st.has_any_float = true;
        if (cv.tag == .heap_ref) {
            if (cv.payload.ptr) |hdr| {
                _ = try st.addString(String.fromHeader(hdr).bytes());
            }
        }
    }

    // Track known builtin regs locally to refuse untrialed `math.*` fields and builtin writes upfront
    const ns_reg = try st.mem.alloc(BuiltinId, @as(usize, num_regs) + 1);
    @memset(ns_reg, .none);

    var has_close_upvalues = false;
    var has_calls = false;
    var has_all_results = false;

    // Validate opcodes, refuse untrialed features upfront, and collect needs
    for (proto.code, 0..) |ins, pc_usize| {
        const pc: u32 = @intCast(pc_usize);
        switch (ins.op) {
            // Explicitly refused untrialed ops (Rule Z-0)
            .concat,
            .tostr,
            .interp,
            .vararg_first,
            .vararg_len,
            .vararg_get,
            .vararg_spread,
            .tbc,
            .close,
            .ret_close,
            .tfor_prep,
            .tfor_loop,
            .itern,
            .intrinsic,
            .native_act,
            .jfor_loop,
            .jloop,
            .jfunc_head,
            .jcont,
            => return st.fail(proto, pc, @tagName(ins.op), error.UnsupportedOperation),

            .get_global => {
                const name = Program.constString(proto, ins.b) orelse
                    return st.fail(proto, pc, "get_global", error.UnsupportedOperation);
                const bid = BuiltinId.fromGlobalName(name) orelse
                    return st.fail(proto, pc, name, error.UnsupportedOperation);
                if (ins.a < ns_reg.len) ns_reg[ins.a] = bid;
                if (bid == .b_print) st.has_any_print = true;
                if (bid == .ns_arg) st.has_any_arg = true;
                if (bid == .b_tonumber) st.has_any_tonumber = true;
            },
            .set_global, .def_global => {
                const name = Program.constString(proto, ins.b) orelse
                    return st.fail(proto, pc, @tagName(ins.op), error.UnsupportedOperation);
                if (isReservedGlobal(name)) {
                    return st.fail(proto, pc, name, error.UnsupportedBuiltinAssignment);
                }
                return st.fail(proto, pc, name, error.UnsupportedOperation);
            },
            .get_field => {
                const fname = Program.constString(proto, ins.c) orelse
                    return st.fail(proto, pc, "get_field", error.UnsupportedOperation);
                if (ins.b < ns_reg.len) {
                    switch (ns_reg[ins.b]) {
                        .ns_math => if (!BuiltinId.isTrialedMathMember(fname)) {
                            return st.fail(proto, pc, fname, error.UnsupportedOperation);
                        },
                        else => {},
                    }
                }
                if (ins.a < ns_reg.len) ns_reg[ins.a] = .none;
            },
            .move => {
                if (ins.a < ns_reg.len and ins.b < ns_reg.len) {
                    ns_reg[ins.a] = ns_reg[ins.b];
                }
            },
            .new_table => {
                st.has_any_table = true;
                if (ins.a < ns_reg.len) ns_reg[ins.a] = .none;
            },
            .closure => {
                st.has_any_closure = true;
                if (ins.a < ns_reg.len) ns_reg[ins.a] = .none;
            },
            .close_upvalues => {
                has_close_upvalues = true;
            },
            .set_field, .set_index, .set_index2 => {
                if (ins.a < ns_reg.len and ns_reg[ins.a] != .none) {
                    return st.fail(proto, pc, @tagName(ins.op), error.UnsupportedBuiltinAssignment);
                }
            },
            .call => {
                has_calls = true;
                st.has_any_call = true;
                if (ins.b == bc.all_results or ins.c == bc.all_results) has_all_results = true;
                if (ins.c == bc.all_results) {
                    var r: usize = ins.a;
                    while (r < ns_reg.len) : (r += 1) ns_reg[r] = .none;
                } else {
                    var k: usize = 0;
                    while (k < ins.c and @as(usize, ins.a) + k < ns_reg.len) : (k += 1) {
                        ns_reg[@as(usize, ins.a) + k] = .none;
                    }
                }
            },
            .ret => {
                if (ins.b == bc.all_results) has_all_results = true;
            },
            .set_list => {
                if (ins.b == bc.all_results) has_all_results = true;
                if (ins.c < ns_reg.len and ns_reg[ins.c] != .none) {
                    return st.fail(proto, pc, "set_list", error.UnsupportedBuiltinAssignment);
                }
            },
            .for_prep, .for_loop => {
                if (@as(usize, ins.a) + 3 < ns_reg.len) ns_reg[@as(usize, ins.a) + 3] = .none;
            },
            .div, .div_rk, .div_kr => {
                st.has_any_float = true;
                if (ins.a < ns_reg.len) ns_reg[ins.a] = .none;
            },
            .pow, .pow_rk, .pow_kr => {
                st.has_any_float = true;
                st.has_any_pow = true;
                if (ins.a < ns_reg.len) ns_reg[ins.a] = .none;
            },
            .mod, .mod_rk, .mod_kr => {
                st.has_any_fmod = true;
                if (ins.a < ns_reg.len) ns_reg[ins.a] = .none;
            },
            else => {
                if (ins.a < ns_reg.len) {
                    // Conservative reset for dst reg of other ops that write R[a]
                    switch (ins.op) {
                        .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .set_index, .set_index2, .set_field, .set_upval, .halt, .loop => {},
                        else => ns_reg[ins.a] = .none,
                    }
                }
            },
        }
    }

    // Build basic blocks & natural loops
    const code_len = proto.code.len;
    const is_leader = try st.mem.alloc(bool, code_len + 1);
    @memset(is_leader, false);
    if (code_len > 0) is_leader[0] = true;

    var loops_list = std.ArrayList(LoopInfo).empty;

    for (proto.code, 0..) |ins, pc_usize| {
        const pc: u32 = @intCast(pc_usize);
        switch (ins.op) {
            .jmp => {
                const target = jumpTarget(pc, ins.aux, code_len);
                is_leader[target] = true;
                if (pc + 1 < code_len) is_leader[pc + 1] = true;
                if (target <= pc) {
                    try loops_list.append(st.mem, .{
                        .id = @intCast(loops_list.items.len),
                        .header_pc = target,
                        .latch_pc = pc,
                        .exit_pc = pc + 1,
                        .is_for_loop = false,
                    });
                }
            },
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
            => {
                const target = jumpTarget(pc, ins.aux, code_len);
                is_leader[target] = true;
                if (pc + 1 < code_len) is_leader[pc + 1] = true;
                if (target <= pc) {
                    try loops_list.append(st.mem, .{
                        .id = @intCast(loops_list.items.len),
                        .header_pc = target,
                        .latch_pc = pc,
                        .exit_pc = pc + 1,
                        .is_for_loop = false,
                    });
                }
            },
            .for_prep => {
                // `aux` points to matching `for_loop`; skipping runs `pc + 1 + aux + 1`
                const loop_pc = jumpTarget(pc, ins.aux, code_len);
                const after_loop = @min(loop_pc + 1, @as(u32, @intCast(code_len)));
                is_leader[after_loop] = true;
                if (pc + 1 < code_len) is_leader[pc + 1] = true;
            },
            .for_loop => {
                const body_pc = jumpTarget(pc, ins.aux, code_len);
                is_leader[body_pc] = true;
                if (pc + 1 < code_len) is_leader[pc + 1] = true;
                // Find matching for_prep if present right before body_pc
                var prep_pc: ?u32 = null;
                if (body_pc > 0 and proto.code[body_pc - 1].op == .for_prep and proto.code[body_pc - 1].a == ins.a) {
                    prep_pc = body_pc - 1;
                }
                try loops_list.append(st.mem, .{
                    .id = @intCast(loops_list.items.len),
                    .header_pc = body_pc,
                    .latch_pc = pc,
                    .exit_pc = pc + 1,
                    .is_for_loop = true,
                    .for_base_reg = ins.a,
                    .for_prep_pc = prep_pc,
                });
            },
            .ret, .halt => {
                if (pc + 1 < code_len) is_leader[pc + 1] = true;
            },
            else => {},
        }
    }

    // Resolve loop nesting (parent_loop, depth) by interval containment in O(L log L + L * depth).
    if (loops_list.items.len > 0) {
        const order = try st.mem.alloc(u32, loops_list.items.len);
        for (order, 0..) |*slot, i| slot.* = @intCast(i);
        const SortCtx = struct {
            loops: []const LoopInfo,
            fn lessThan(ctx: @This(), a: u32, b: u32) bool {
                const la = ctx.loops[a];
                const lb = ctx.loops[b];
                if (la.header_pc != lb.header_pc) return la.header_pc < lb.header_pc;
                if (la.latch_pc != lb.latch_pc) return la.latch_pc > lb.latch_pc;
                return a < b;
            }
        };
        std.mem.sortUnstable(u32, order, SortCtx{ .loops = loops_list.items }, SortCtx.lessThan);
        var active: std.ArrayList(u32) = .empty;
        for (order) |li| {
            const lp = &loops_list.items[li];
            // Drop loops that ended before lp.header_pc; they cannot contain lp or any later loop.
            var write_idx: usize = 0;
            for (active.items) |oi| {
                if (loops_list.items[oi].latch_pc >= lp.header_pc) {
                    active.items[write_idx] = oi;
                    write_idx += 1;
                }
            }
            active.items.len = write_idx;
            var best_parent: ?u32 = null;
            var best_span: u32 = std.math.maxInt(u32);
            for (active.items) |oi| {
                const other = loops_list.items[oi];
                if (other.header_pc <= lp.header_pc and lp.latch_pc <= other.latch_pc) {
                    loops_list.items[oi].has_child_loop = true;
                    const span = other.latch_pc - other.header_pc;
                    if (span < best_span or (span == best_span and oi < li)) {
                        best_span = span;
                        best_parent = oi;
                    }
                }
            }
            lp.parent_loop = best_parent;
            try active.append(st.mem, li);
        }
        for (loops_list.items) |*lp| {
            var d: u16 = 1;
            var p = lp.parent_loop;
            while (p != null) {
                d += 1;
                p = loops_list.items[p.?].parent_loop;
            }
            lp.depth = d;
        }
    }

    // Map each PC to innermost enclosing loop in O(sum of loop body sizes).
    const pc_loop_id = try st.mem.alloc(?u32, code_len);
    @memset(pc_loop_id, null);
    for (loops_list.items) |lp| {
        const end_u: usize = @min(@as(usize, lp.latch_pc) + 1, code_len);
        for (@as(usize, lp.header_pc)..end_u) |pc_u| {
            if (pc_loop_id[pc_u]) |cur_id| {
                if (lp.depth > loops_list.items[cur_id].depth) {
                    pc_loop_id[pc_u] = lp.id;
                }
            } else {
                pc_loop_id[pc_u] = lp.id;
            }
        }
    }

    // Build basic block table & pc_to_block
    const pc_to_block = try st.mem.alloc(u32, code_len);
    var blocks_list = std.ArrayList(Block).empty;
    var cur_pc: u32 = 0;
    while (cur_pc < code_len) {
        const bid: u32 = @intCast(blocks_list.items.len);
        const start = cur_pc;
        cur_pc += 1;
        while (cur_pc < code_len and !is_leader[cur_pc]) : (cur_pc += 1) {}
        for (start..cur_pc) |p| pc_to_block[p] = bid;
        try blocks_list.append(st.mem, .{
            .id = bid,
            .start_pc = start,
            .end_pc = cur_pc,
            .loop_id = pc_loop_id[start],
        });
    }

    // Populate block succs and preds
    const nblocks = blocks_list.items.len;
    const pred_lists = try st.mem.alloc(std.ArrayList(u32), nblocks);
    for (pred_lists) |*pl| pl.* = .empty;

    for (blocks_list.items) |*blk| {
        if (blk.end_pc == 0) continue;
        const last_pc = blk.end_pc - 1;
        const ins = proto.code[last_pc];
        var succ_buf = std.ArrayList(u32).empty;
        switch (ins.op) {
            .ret, .halt => {},
            .jmp => {
                const t = jumpTarget(last_pc, ins.aux, code_len);
                if (t < code_len) try succ_buf.append(st.mem, pc_to_block[t]);
            },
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
            .for_loop,
            => {
                if (blk.end_pc < code_len) try succ_buf.append(st.mem, pc_to_block[blk.end_pc]);
                const t = jumpTarget(last_pc, ins.aux, code_len);
                if (t < code_len) {
                    const tb = pc_to_block[t];
                    if (succ_buf.items.len == 0 or succ_buf.items[0] != tb) {
                        try succ_buf.append(st.mem, tb);
                    }
                }
            },
            .for_prep => {
                if (blk.end_pc < code_len) try succ_buf.append(st.mem, pc_to_block[blk.end_pc]);
                const loop_pc = jumpTarget(last_pc, ins.aux, code_len);
                const after_loop = loop_pc + 1;
                if (after_loop < code_len) {
                    const ab = pc_to_block[after_loop];
                    if (succ_buf.items.len == 0 or succ_buf.items[0] != ab) {
                        try succ_buf.append(st.mem, ab);
                    }
                }
            },
            else => {
                if (blk.end_pc < code_len) try succ_buf.append(st.mem, pc_to_block[blk.end_pc]);
            },
        }
        blk.succs = try succ_buf.toOwnedSlice(st.mem);
        for (blk.succs) |sb| {
            try pred_lists[sb].append(st.mem, blk.id);
        }
    }
    for (blocks_list.items, 0..) |*blk, bi| {
        blk.preds = try pred_lists[bi].toOwnedSlice(st.mem);
    }

    // Record allocation sites for every `new_table`
    const pc_site_id = try st.mem.alloc(?u32, code_len);
    @memset(pc_site_id, null);
    for (proto.code, 0..) |ins, pc_usize| {
        if (ins.op == .new_table) {
            const pc: u32 = @intCast(pc_usize);
            const sid: u32 = @intCast(st.sites.items.len);
            try st.sites.append(st.mem, .{
                .id = sid,
                .func_id = fid,
                .pc = pc,
                .line = Program.lineOf(proto, pc),
                .dst_reg = ins.a,
                .hint_hash = ins.c,
                .loop_id = pc_loop_id[pc_usize],
            });
            pc_site_id[pc_usize] = sid;
        }
    }

    // Allocate dynamic per-register capture tables
    const reg_captured = try st.mem.alloc(bool, num_regs);
    @memset(reg_captured, false);
    const reg_captured_mutated = try st.mem.alloc(bool, num_regs);
    @memset(reg_captured_mutated, false);
    const reg_cell_idx = try st.mem.alloc(?u16, num_regs);
    @memset(reg_cell_idx, null);

    // Flatten child protos
    const child_func_ids = try st.mem.alloc(u32, proto.protos.len);
    for (proto.protos, 0..) |child, ci| {
        // Find first `closure` referencing `ci` to infer local/global name
        var cname: ?[]const u8 = child.name;
        if (cname == null or cname.?.len == 0) {
            for (proto.code, 0..) |ins, pc_u| {
                if (ins.op == .closure and ins.b == ci) {
                    cname = inferChildName(proto, @intCast(pc_u), child);
                    break;
                }
            }
        }
        child_func_ids[ci] = try flattenProto(st, child, fid, cname);
    }

    // Upvalue binding descriptions for this proto
    const upvals = try st.mem.alloc(UpvalBinding, proto.upvalues.len);
    for (proto.upvalues, 0..) |uv, ui| {
        upvals[ui] = .{
            .in_stack = uv.in_stack,
            .index = uv.index,
        };
    }

    // Write completed FuncCfg back into st.funcs.items[fid]
    st.funcs.items[fid] = .{
        .id = fid,
        .parent_id = parent_id,
        .proto = proto,
        .fn_name = fn_name,
        .num_regs = num_regs,
        .num_params = proto.num_params,
        .blocks = try blocks_list.toOwnedSlice(st.mem),
        .pc_to_block = pc_to_block,
        .loops = try loops_list.toOwnedSlice(st.mem),
        .reg_captured = reg_captured,
        .reg_captured_mutated = reg_captured_mutated,
        .reg_cell_idx = reg_cell_idx,
        .num_local_cells = 0,
        .child_func_ids = child_func_ids,
        .upvals = upvals,
        .has_close_upvalues = has_close_upvalues,
        .has_calls = has_calls,
        .has_all_results = has_all_results,
        .pc_site_id = pc_site_id,
        .pc_loop_id = pc_loop_id,
    };

    return fid;
}

/// Pre-SSA upvalue promotion pass: marks every captured local register in its owning
/// parent function, assigns dense local cell indices, and propagates `set_upval`
/// mutations up through transitive capture chains to the owning local register.
fn promoteUpvalues(funcs: []FuncCfg) void {
    // 1. Mark captured locals in parent functions
    for (funcs) |*f| {
        const pid = f.parent_id orelse continue;
        const parent = &funcs[pid];
        for (f.upvals) |*uv| {
            if (uv.in_stack and uv.index < parent.num_regs) {
                if (!parent.reg_captured[uv.index]) {
                    parent.reg_captured[uv.index] = true;
                    parent.reg_cell_idx[uv.index] = parent.num_local_cells;
                    parent.num_local_cells += 1;
                }
                uv.parent_cell_idx = parent.reg_cell_idx[uv.index].?;
            } else if (!uv.in_stack) {
                uv.parent_cell_idx = uv.index;
            }
        }
    }

    // 2. Propagate `set_upval` mutations up the capture chain to the owning local
    for (funcs) |*f| {
        for (f.proto.code) |ins| {
            if (ins.op == .set_upval) {
                var cur_fid: u32 = f.id;
                var cur_uv: u16 = ins.b;
                var depth: usize = 0;
                while (depth < 64) : (depth += 1) {
                    const cf = &funcs[cur_fid];
                    if (cur_uv >= cf.upvals.len) break;
                    const bind = cf.upvals[cur_uv];
                    const pid = cf.parent_id orelse break;
                    if (bind.in_stack) {
                        if (bind.index < funcs[pid].num_regs) {
                            funcs[pid].reg_captured_mutated[bind.index] = true;
                        }
                        break;
                    }
                    cur_fid = pid;
                    cur_uv = bind.index;
                }
            }
        }
        // Also mark captured locals written more than once (or inside any loop) in parent
        for (f.proto.code, 0..) |ins, pc_u| {
            const wr = writtenReg(ins);
            if (wr) |r| {
                if (r < f.num_regs and f.reg_captured[r]) {
                    if (f.pc_loop_id[pc_u] != null) {
                        f.reg_captured_mutated[r] = true;
                    }
                }
            }
        }
    }
}

const written_a_ops = std.EnumSet(bc.OpCode).init(.{
    .load_nil = true,
    .load_bool = true,
    .load_int = true,
    .load_const = true,
    .move = true,
    .add = true,
    .sub = true,
    .mul = true,
    .div = true,
    .idiv = true,
    .mod = true,
    .pow = true,
    .band = true,
    .bor = true,
    .bxor = true,
    .shl = true,
    .shr = true,
    .sar = true,
    .neg = true,
    .not = true,
    .bnot = true,
    .len = true,
    .eq = true,
    .ne = true,
    .lt = true,
    .le = true,
    .gt = true,
    .ge = true,
    .new_table = true,
    .get_index = true,
    .get_index2 = true,
    .get_global = true,
    .closure = true,
    .get_upval = true,
    .get_field = true,
    .add_rk = true,
    .sub_rk = true,
    .mul_rk = true,
    .div_rk = true,
    .mod_rk = true,
    .idiv_rk = true,
    .pow_rk = true,
    .add_kr = true,
    .sub_kr = true,
    .mul_kr = true,
    .div_kr = true,
    .mod_kr = true,
    .idiv_kr = true,
    .pow_kr = true,
    .band_rk = true,
    .bor_rk = true,
    .bxor_rk = true,
    .shl_rk = true,
    .shr_rk = true,
    .eq_p = true,
    .ne_p = true,
    .eq_s = true,
    .ne_s = true,
    .eq_n = true,
    .ne_n = true,
});

pub inline fn writtenReg(ins: bc.Instr) ?u16 {
    return if (written_a_ops.contains(ins.op)) ins.a else null;
}

pub fn jumpTarget(pc: u32, aux: i32, code_len: usize) u32 {
    const next: i64 = @as(i64, pc) + 1 + @as(i64, aux);
    if (next < 0) return 0;
    const u: usize = @intCast(next);
    if (u >= code_len) return @intCast(code_len);
    return @intCast(u);
}

pub fn build(
    gpa: std.mem.Allocator,
    root_proto: *const bc.Proto,
    path: []const u8,
    failure: *FailureInfo,
) !Program {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const mem = arena.allocator();

    var st = BuildState{
        .mem = mem,
        .failure = failure,
    };
    // Intern empty string at index 0 for convenience
    _ = try st.addString("");

    _ = try flattenProto(&st, root_proto, null, null);
    promoteUpvalues(st.funcs.items);

    const dup_path = try mem.dupe(u8, path);
    const funcs = try st.funcs.toOwnedSlice(mem);
    const sites = try st.sites.toOwnedSlice(mem);
    const strings = try st.strings.toOwnedSlice(mem);

    return .{
        .arena = arena,
        .path = dup_path,
        .funcs = funcs,
        .sites = sites,
        .strings = strings,
        .string_map = st.string_map,
        .has_any_print = st.has_any_print,
        .has_any_arg = st.has_any_arg,
        .has_any_table = st.has_any_table,
        .has_any_closure = st.has_any_closure,
        .has_any_call = st.has_any_call,
        .has_any_float = st.has_any_float,
        .has_any_pow = st.has_any_pow,
        .has_any_fmod = st.has_any_fmod,
        .has_any_tonumber = st.has_any_tonumber,
    };
}
