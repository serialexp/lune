//! Whole-program static inference for Phase 2B call-closure-v1:
//! - Closure instances, capture-cell groups (main frame, bounded static cells,
//!   contiguous AoS cell slabs for loop-detached closures/factories),
//! - Closed-shape records, fixed slot-tuples, direct-indexed & explicit closure
//!   arrays, and dense primitive arrays,
//! - Fixed-point interprocedural type & multi-value return propagation,
//! - Direct & mutual tail-call SCC detection,
//! - Loop-invariant positive modulo reciprocal proof.
//!
//! Refuses cleanly with `error.Outside` when a program falls outside the proven
//! lifetime-only domain.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const Value = @import("../../src/value.zig").Value;
const cfg = @import("call_closure_cfg.zig");
const webs_mod = @import("call_closure_webs.zig");
const num = @import("cli_number.zig");

pub const Error = cfg.Error;

pub const nil_mask: u8 = 1 << 0;
pub const int_mask: u8 = 1 << 1;
pub const float_mask: u8 = 1 << 2;
pub const bool_mask: u8 = 1 << 3;
pub const str_mask: u8 = 1 << 4;
pub const closure_mask: u8 = 1 << 5;
pub const table_mask: u8 = 1 << 6;
pub const num_mask: u8 = int_mask | float_mask;
pub const scalar_mask: u8 = nil_mask | int_mask | float_mask | bool_mask;

pub const max_closures = 64;
pub const max_cells = 64;
pub const max_tables = 64;
pub const max_fields = 32;
pub const max_tuple_len = 32;
pub const max_rets = 16;
pub const max_params = 32;
pub const max_cell_fields = 32;
pub const max_recips = 32;

pub const Special = enum(u8) {
    none,
    print,
    tonumber,
    arg,
    math,
    floor,
    abs,
    sqrt,
    io,
    io_write,
    argv_slot,
};

pub const ObjKind = enum(u8) {
    none,
    record,
    slot_tuple,
    closure_array,
    prim_array,
    record_array,
};

pub const Rep = enum(u8) {
    /// Compile-time nil, builtin, constant string, or static main table ref.
    zero,
    /// Unboxed 8-byte i64.
    int,
    /// Unboxed 8-byte IEEE binary64.
    float,
    /// Unboxed 8-byte bool (0 or 1).
    boolean,
    /// 8-byte closure tag (0 = nil, 1..64 = ClosureId + 1) when all targets have static env.
    closure_tag,
    /// 16-byte dynamic closure handle (word0 = tag, word1 = env_ptr).
    closure_dyn,
    /// 8-byte pointer to a closed-shape record struct or ArrayDesc.
    ptr,
    /// 16-byte tagged runtime value (word0 = payload, word1 = tag: 0=nil,1=int,2=float,3=bool,4=closure,5=table).
    tagged,

    pub fn byteSize(self: Rep) u16 {
        return switch (self) {
            .zero => 0,
            .int, .float, .boolean, .closure_tag, .ptr => 8,
            .closure_dyn, .tagged => 16,
        };
    }
};

pub const Fact = struct {
    mask: u8 = 0,
    closures: u64 = 0,
    obj_kind: ObjKind = .none,
    obj_id: u16 = 0,
    /// Multiple table sites merged (only allowed when compatible or treated as opaque table).
    multi_obj: bool = false,
    special: Special = .none,
    exact: ?i64 = null,
    exact_f64: ?u64 = null,
    exact_bool: ?bool = null,
    non_neg: bool = false,
    pos: bool = false,
    text: []const u8 = "",
    argv_idx: ?i64 = null,

    pub fn isBottom(self: Fact) bool {
        return self.mask == 0 and self.special == .none;
    }

    pub fn isPureInt(self: Fact) bool {
        return self.mask == int_mask and self.special == .none;
    }

    pub fn isPureFloat(self: Fact) bool {
        return self.mask == float_mask and self.special == .none;
    }

    pub fn isPureBool(self: Fact) bool {
        return self.mask == bool_mask and self.special == .none;
    }

    pub fn isPureNil(self: Fact) bool {
        return self.mask == nil_mask and self.special == .none;
    }

    pub fn isPureNumeric(self: Fact) bool {
        return self.special == .none and self.mask != 0 and (self.mask & ~num_mask) == 0;
    }

    pub fn isScalarOnly(self: Fact) bool {
        return self.special == .none and self.mask != 0 and (self.mask & ~scalar_mask) == 0;
    }

    pub fn isClosureOnly(self: Fact) bool {
        return self.special == .none and (self.mask & closure_mask) != 0 and (self.mask & ~(closure_mask | nil_mask)) == 0;
    }

    pub fn isTableOnly(self: Fact) bool {
        return self.special == .none and self.mask == table_mask and !self.multi_obj;
    }

    pub fn singleClosure(self: Fact) ?u8 {
        if (self.mask != closure_mask or self.closures == 0) return null;
        if ((self.closures & (self.closures - 1)) != 0) return null;
        return @intCast(@ctz(self.closures));
    }

    pub fn join(a: Fact, b: Fact) Fact {
        if (a.isBottom()) return b;
        if (b.isBottom()) return a;
        var out = Fact{
            .mask = a.mask | b.mask,
            .closures = a.closures | b.closures,
            .non_neg = a.non_neg and b.non_neg,
            .pos = a.pos and b.pos,
        };
        if (a.exact != null and b.exact != null and a.exact.? == b.exact.?) out.exact = a.exact;
        if (a.exact_f64 != null and b.exact_f64 != null and a.exact_f64.? == b.exact_f64.?) out.exact_f64 = a.exact_f64;
        if (a.exact_bool != null and b.exact_bool != null and a.exact_bool.? == b.exact_bool.?) out.exact_bool = a.exact_bool;
        if (a.special == b.special) {
            out.special = a.special;
            if (a.argv_idx != null and b.argv_idx != null and a.argv_idx.? == b.argv_idx.?) out.argv_idx = a.argv_idx;
        }
        if (a.mask == str_mask and b.mask == str_mask and std.mem.eql(u8, a.text, b.text)) {
            out.text = a.text;
        }
        if ((a.mask & table_mask) != 0 and (b.mask & table_mask) == 0) {
            out.obj_kind = a.obj_kind;
            out.obj_id = a.obj_id;
            out.multi_obj = a.multi_obj;
        } else if ((b.mask & table_mask) != 0 and (a.mask & table_mask) == 0) {
            out.obj_kind = b.obj_kind;
            out.obj_id = b.obj_id;
            out.multi_obj = b.multi_obj;
        } else if ((a.mask & table_mask) != 0 and (b.mask & table_mask) != 0) {
            if (a.obj_id == b.obj_id and !a.multi_obj and !b.multi_obj) {
                out.obj_kind = if (b.obj_kind != .none) b.obj_kind else a.obj_kind;
                out.obj_id = a.obj_id;
            } else {
                out.obj_kind = if (a.obj_kind != .none) a.obj_kind else b.obj_kind;
                out.obj_id = a.obj_id;
                out.multi_obj = true;
            }
        }
        return out;
    }

    pub fn eql(a: Fact, b: Fact) bool {
        return a.mask == b.mask and
            a.closures == b.closures and
            a.obj_kind == b.obj_kind and
            a.obj_id == b.obj_id and
            a.multi_obj == b.multi_obj and
            a.special == b.special and
            a.exact == b.exact and
            a.exact_f64 == b.exact_f64 and
            a.exact_bool == b.exact_bool and
            a.non_neg == b.non_neg and
            a.pos == b.pos and
            a.argv_idx == b.argv_idx and
            std.mem.eql(u8, a.text, b.text);
    }

    pub fn fromConst(v: Value) Error!Fact {
        if (v.isNil()) return .{ .mask = nil_mask };
        if (v.isBool()) {
            const b = v.asBool();
            return .{ .mask = bool_mask, .exact_bool = b };
        }
        if (v.isInt()) {
            const k = v.asInt();
            return .{ .mask = int_mask, .exact = k, .non_neg = k >= 0, .pos = k >= 1 };
        }
        if (v.isFloat()) {
            const f = v.asFloat();
            return .{ .mask = float_mask, .exact_f64 = @bitCast(f) };
        }
        if (num.bytes(v)) |s| {
            return .{ .mask = str_mask, .text = s };
        }
        return error.Outside;
    }
};

pub const EnvKind = enum(u8) {
    /// No capture cell needed (pure function or accesses main frame directly via r12).
    none,
    /// Static stack-allocated cell in main's frame at fixed `[r12 + static_off]`.
    static_cell,
    /// Dynamically allocated cell in a contiguous AoS CellSlab (runtime `env_ptr`).
    slab_cell,
};

pub const CellField = struct {
    /// Register web ID in the owning proto that this field stores.
    owner_web: u32,
    fact: Fact = .{},
    rep: Rep = .zero,
    offset: u16 = 0,
    mutated: bool = false,
};

pub const CellSpec = struct {
    id: u16,
    owner_proto: u16,
    /// `none_loop` if factory/block cell; otherwise loop index inside `owner_proto`.
    loop_idx: u16 = cfg.none_loop,
    /// True if allocated per-call in a factory or per-iteration in a loop.
    is_slab: bool = false,
    /// True if pre-reserved once before a counted `for i = 1, m` loop (`!has_early_exit`).
    pre_reserve: bool = false,
    /// For `static_cell`: offset in main's frame. For `slab_cell`: offset of 48-byte `ArrayDesc` in main's frame.
    main_off: i32 = 0,
    /// Optional 32 KiB stack scratch offset in main's frame (when `is_slab` and stack fast-path eligible).
    stack_off: i32 = 0,
    /// Byte stride of one cell in the slab (8-byte aligned).
    stride: u16 = 0,
    fields: [max_cell_fields]CellField = undefined,
    field_count: u8 = 0,
    /// If true, this cell carries a hidden `parent_env_ptr` at offset 0 (for depth >= 2 closures).
    has_parent_env: bool = false,

    pub fn findWeb(self: *const CellSpec, web: u32) ?u8 {
        for (self.fields[0..self.field_count], 0..) |f, i| {
            if (f.owner_web == web) return @intCast(i);
        }
        return null;
    }

    pub fn addWeb(self: *CellSpec, web: u32) Error!u8 {
        if (self.findWeb(web)) |idx| return idx;
        if (self.field_count >= max_cell_fields) return error.Outside;
        const idx = self.field_count;
        self.fields[idx] = .{ .owner_web = web };
        self.field_count += 1;
        return idx;
    }
};

pub const ClosureInstance = struct {
    id: u8,
    proto_id: u16,
    creator_proto: u16,
    creator_pc: u32,
    env_kind: EnvKind = .none,
    cell_id: u16 = no_cell,
    /// For non-loop factory specialization: which static cell instance (in main frame) this binds to.
    static_off: i32 = 0,
    /// Call-site origin name for anonymous traceback naming.
    call_name: ?[]const u8 = null,
};

pub const no_cell: u16 = std.math.maxInt(u16);
pub const no_table: u16 = std.math.maxInt(u16);

pub const UpvalBinding = union(enum) {
    /// Lives at its own isolated slot `[r12 + main_web_off[web]]` in `main`'s frame.
    main_web: u32,
    /// Compile-time known closure (e.g. forward-declared `state_a/b/c` or top-level `local function`).
    const_closure: u8,
    /// Field inside the closure's own `env_ptr` (`CellSpec` field index).
    cell_field: struct { cell_id: u16, field_idx: u8 },
    /// Field inside parent's `env_ptr` (loaded via `parent_env_ptr` at `[env_ptr + 0]`).
    parent_cell_field: struct { cell_id: u16, field_idx: u8 },
};

pub const RecordField = struct {
    name: []const u8,
    fact: Fact = .{},
    rep: Rep = .zero,
    offset: u16 = 0,
};

pub const TableSite = struct {
    id: u16,
    owner_proto: u16,
    pc: u32,
    kind: ObjKind = .none,
    /// For `.record`: fixed string fields.
    fields: [max_fields]RecordField = undefined,
    field_count: u8 = 0,
    rec_bytes: u16 = 0,
    is_zero_record: bool = false,
    /// For `.slot_tuple`: fixed length 1..K and joined element fact.
    tuple_len: u8 = 0,
    elem_fact: Fact = .{},
    elem_rep: Rep = .zero,
    /// For `.closure_array`: direct-indexed zero-storage slab optimization.
    direct_slab: u16 = no_cell,
    direct_closure: u8 = 0,
    direct_loop: u16 = cfg.none_loop,
    /// Write tracking for direct-slab proof.
    write_count: u16 = 0,
    only_write_pc: u32 = 0,
    only_write_proto: u16 = 0,
    only_write_loop: u16 = cfg.none_loop,
    only_write_exact_idx_is_loopvar: bool = false,
    /// For `.prim_array` / explicit `.closure_array` / `.record_array`: pre-reserve loop info.
    pre_reserve_loop: u16 = cfg.none_loop,
    elem_stride: u16 = 0,
    /// For `.record_array`: canonical `.record` TableSite ID holding the unified closed-shape schema.
    elem_rec_id: u16 = no_table,
    /// Storage offset:
    /// - `.slot_tuple`: offset in owner frame
    /// - `.record` (non-escaping): offset in owner frame (or cell slab if escaping!)
    /// - `.closure_array` (explicit) / `.prim_array`: 48-byte `ArrayDesc` offset in main frame
    slot_off: i32 = 0,
    /// Optional 32 KiB stack scratch offset in main frame for small array fast-path.
    stack_off: i32 = 0,
    /// True if record escapes its creating function (returned or stored in an array).
    escapes: bool = false,
    /// If escaping record created in a loop, backed by a slab `ArrayDesc` at `main_desc_off`.
    escape_is_slab: bool = false,
    main_desc_off: i32 = 0,

    pub fn findField(self: *const TableSite, name: []const u8) ?u8 {
        for (self.fields[0..self.field_count], 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        }
        return null;
    }

    pub fn addField(self: *TableSite, name: []const u8) Error!u8 {
        if (self.findField(name)) |idx| return idx;
        if (self.field_count >= max_fields) return error.Outside;
        const idx = self.field_count;
        self.fields[idx] = .{ .name = name };
        self.field_count += 1;
        return idx;
    }
};

pub const RecipSite = struct {
    proto_id: u16,
    loop_idx: u16,
    mod_pc: u32,
    divisor_reg: u16,
    /// 24-byte slot `{ mult, shift, is_pow2 }` in proto's frame (computed in loop preheader).
    frame_off: i32 = 0,
};

pub const CallEdge = struct {
    caller: u16,
    pc: u32,
    callee: u16,
    is_tail: bool,
};

pub const RegCellRef = struct { cell_id: u16, field_idx: u8 };

pub const FnPlan = struct {
    proto_id: u16,
    meta: cfg.ProtoMeta,
    reachable: bool = false,
    /// Whether this function is invoked as a factory returning closures tied to its own CellSpec.
    factory_cell: u16 = no_cell,
    /// Whether this function takes a runtime `env_ptr` in `rdi` (when invoked with `static_cell` or `slab_cell`).
    takes_env: bool = false,
    /// Whether this function takes an `out_cell_ptr` in `rdi` (when it is a non-loop factory).
    takes_out_cell: bool = false,
    /// Upvalue bindings for `0..proto.upvalues.len`.
    upvals: []UpvalBinding = &.{},
    /// Per-register live-range web map (eliminates register-reuse type pollution).
    webs: webs_mod.WebMap = undefined,
    /// Per-web inferred `Fact` and concrete `Rep` (`0..webs.num_webs`).
    web_facts: []Fact = &.{},
    web_reps: []Rep = &.{},
    /// Offset in this function's stack frame for each register (relative to `rbp`, negative).
    reg_offs: []i32 = &.{},
    /// Per-web stack frame offset (shares `reg_offs[r]` unless distinct reps reuse register `r`).
    web_offs: []i32 = &.{},
    /// If web `w` is captured in a `CellSpec` owned by this proto, its `{ cell_id, field_idx }`.
    web_cell: []?RegCellRef = &.{},
    /// For `main` (proto 0): whether non-loop web `w` is captured by any closure, and its dedicated frame offset.
    main_web_captured: []bool = &.{},
    main_web_off: []i32 = &.{},
    /// Per-pc dynamic call site return facts (so emitter knows exact return count/types of calls).
    call_rets_count: []u8 = &.{},
    /// Per-pc dedicated frame offset for statically fixed-arity `all_results` calls (register-cacheable!).
    call_mult_off: []i32 = &.{},
    /// True when `call pc` (`c == all_results`, non-tail) has a statically fixed return count `call_rets_count[pc]`.
    call_mult_is_fixed: []bool = &.{},
    /// Per-pc tail-call flag (`call a, b, all_results` followed immediately by `ret a, all_results`).
    is_tail_call: []bool = &.{},
    /// Parameter facts (`0..num_params`).
    param_facts: [max_params]Fact = @splat(.{}),
    param_reps: [max_params]Rep = @splat(.zero),
    /// Return facts (`0..max_ret_count`).
    ret_facts: [max_rets]Fact = @splat(.{}),
    ret_reps: [max_rets]Rep = @splat(.zero),
    min_rets: u8 = max_rets,
    max_rets_seen: u8 = 0,
    has_ret: bool = false,
    /// True if all `ret` instructions return the same count.
    fixed_rets: ?u8 = null,
    /// True if function contains no calls and no fault edges.
    is_leaf: bool = true,
    can_fault: bool = false,
    /// Tail-call SCC ID (`no_scc` if not in any self/mutual tail-call SCC).
    scc_id: u16 = no_scc,
    /// Local stack frame size (rounded to 16 bytes; aligned across SCC members).
    frame_size: i32 = 0,
    /// Size of this function's own frame slots (16-byte aligned, excluding `inline_scratch`).
    own_frame_size: i32 = 0,
    /// Extra stack frame bytes reserved below `-own_frame_size` for bounded non-recursive inlining.
    inline_scratch: i32 = 0,
    /// True if this function lies on a direct or mutual call cycle (never inlined, never expands frame for inlining).
    is_recursive: bool = false,
    /// True if this function contains any reachable `new_table` instruction.
    has_local_tables: bool = false,
    /// Dedicated staging buffer `[rbp + multret_off]` (`max_rets * 16 + 8` bytes) for `all_results` forwarding.
    multret_off: i32 = 0,
    /// Per-loop `CellSpec` ID if loop creates a `CellSlab` (`no_cell` otherwise).
    loop_cell: []u16 = &.{},
    /// Per-loop current cell pointer frame offset (`[rbp - off]`).
    loop_cell_ptr_off: []i32 = &.{},
    /// Per-loop `for_num` hidden control slots `(idx, limit, step)` offset if needed.
    /// (Actually regular `reg_offs[base..base+4]` already hold them!)
    /// Resolved traceback name for this proto.
    display_name: []const u8 = "",
    /// If non-loop factory, map of static call sites -> `static_cell` offsets in main frame.
    factory_call_sites: u8 = 0,
    /// True when this function (or all members of its SCC) can emit a fast unboxed-int
    /// twin when all `tagged` numeric parameters arrive with `tag == 1` (int).
    has_int_spec: bool = false,

    pub fn readFact(self: *const FnPlan, pc: usize, reg: u16) Fact {
        const w = self.webs.readOf(pc, reg);
        return if (w == webs_mod.no_web) .{} else self.web_facts[w];
    }

    pub fn readRep(self: *const FnPlan, pc: usize, reg: u16) Rep {
        const w = self.webs.readOf(pc, reg);
        return if (w == webs_mod.no_web) .zero else self.web_reps[w];
    }

    pub fn writeFact(self: *const FnPlan, pc: usize, reg: u16) Fact {
        const w = self.webs.writeOf(self.meta.proto, pc, reg);
        return if (w == webs_mod.no_web) .{} else self.web_facts[w];
    }

    pub fn writeRep(self: *const FnPlan, pc: usize, reg: u16) Rep {
        const w = self.webs.writeOf(self.meta.proto, pc, reg);
        return if (w == webs_mod.no_web) .zero else self.web_reps[w];
    }
};

pub const no_scc: u16 = std.math.maxInt(u16);
pub const max_inline_depth: u8 = 5;

/// Return true if any reachable branch/jump/loop instruction in `p` jumps to `target_pc`.
pub fn isJumpTarget(p: *const bc.Proto, target_pc: usize) bool {
    for (p.code, 0..) |ins, pc| {
        if (!p.dom.reachable(@intCast(pc))) continue;
        switch (ins.op) {
            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .for_prep, .for_loop => {
                if (cfg.jumpTarget(ins, pc) == target_pc) return true;
            },
            else => {},
        }
    }
    return false;
}

/// Detect the canonical Lua `a or default` / `a ?? default` bytecode pattern:
///   pc:   move dst, src        (dst != src)
///   pc+1: jmp_if_true/jmp_if_not_nil dst, pc+3   (not a jump target)
///   pc+2: pure value write to dst without reading dst (not a jump target)
/// Because `dst` is overwritten on the fallthrough path, `src` only reaches `pc+3`
/// when truthy (`jmp_if_true`) or non-nil (`jmp_if_not_nil`), so `nil_mask` can be
/// stripped cleanly when joining `src` into `dst` (and emitter fuses `pc`+`pc+1`!).
pub fn isTruthyOrDefaultMove(p: *const bc.Proto, pc: usize) bool {
    if (pc + 2 >= p.code.len) return false;
    const m = p.code[pc];
    if (m.op != .move or m.a == m.b) return false;
    const j = p.code[pc + 1];
    if (j.op != .jmp_if_true and j.op != .jmp_if_not_nil) return false;
    if (j.a != m.a or cfg.jumpTarget(j, pc + 1) != pc + 3) return false;
    if (isJumpTarget(p, pc + 1) or isJumpTarget(p, pc + 2)) return false;
    const w = p.code[pc + 2];
    return switch (w.op) {
        .load_int, .load_const, .load_bool, .load_nil => w.a == m.a,
        .move => w.a == m.a and w.b != m.a,
        else => false,
    };
}

/// General bounded non-recursive call inlining predicate (Rule Z-6: structural, zero benchmark heuristics).
pub fn isInlineableTarget(prog: *const Program, target: *const FnPlan, cl: ClosureInstance) bool {
    _ = prog;
    if (target.proto_id == 0 or !target.reachable) return false;
    if (target.is_recursive or target.scc_id != no_scc) return false;
    if (target.factory_cell != no_cell or target.takes_out_cell) return false;
    if (target.meta.loops.len != 0 or target.has_local_tables) return false;
    if (target.meta.proto.code.len > 160 or target.own_frame_size > 1024) return false;
    switch (cl.env_kind) {
        .none => {},
        .static_cell => if (cl.static_off == 0) return false,
        .slab_cell => {},
    }
    const tp = target.meta.proto;
    for (tp.code, 0..) |ins, pc| {
        if (!tp.dom.reachable(@intCast(pc))) continue;
        if (ins.op == .closure) return false;
        if (ins.op == .call) {
            const cf = target.readFact(pc, ins.a);
            if (cf.special == .print or cf.special == .io_write or cf.special == .tonumber) return false;
        }
    }
    return true;
}

pub const Program = struct {
    mem: std.mem.Allocator,
    budget: cfg.Budget,
    fns: []FnPlan,
    closures: [max_closures]ClosureInstance = undefined,
    closure_count: u8 = 0,
    cells: [max_cells]CellSpec = undefined,
    cell_count: u16 = 0,
    tables: [max_tables]TableSite = undefined,
    table_count: u16 = 0,
    recips: [max_recips]RecipSite = undefined,
    recip_count: u8 = 0,
    scc_count: u16 = 0,
    scc_frame_sizes: [cfg.max_protos]i32 = @splat(0),
    /// Non-loop factory call-site specialization: maps `(caller_proto, call_pc)` -> `{ static_cell_off, closure_ids[] }`.
    factory_sites: [32]FactoryCallSite = undefined,
    factory_site_count: u8 = 0,
    /// Total frame bytes needed in `main` (excluding `cli_print_rt` buffer).
    main_frame: i32 = 0,
    /// Scratch slot in `main` for passing extra return values beyond 6 GP / 6 XMM (unused in common case).
    ret_spill_off: i32 = 0,
    /// Dedicated 24-byte slot in `main` for saving `cli_print_rt` `r13/r14/r15` across `LoopRegCache` loops
    /// so any fault inside an inlined loop callee restores stdout state cleanly before flushing.
    loop_io_save_off: i32 = 0,
    uses_argv: bool = false,
    uses_print: bool = false,
    uses_arrays: bool = false,
    ops: usize = 0,
    bodies: usize = 0,

    pub fn closureHasDynEnv(self: *const Program, mask: u64) bool {
        var m = mask;
        while (m != 0) {
            const bit: u8 = @intCast(@ctz(m));
            m &= m - 1;
            if (bit < self.closure_count and self.closures[bit].env_kind == .slab_cell) return true;
        }
        return false;
    }

    pub fn repOf(self: *const Program, f: Fact) Rep {
        if (f.isBottom() or f.isPureNil() or f.special != .none or f.mask == str_mask) return .zero;
        if (f.isPureInt()) return .int;
        if (f.isPureFloat()) return .float;
        if (f.isPureBool()) return .boolean;
        if (f.isClosureOnly()) {
            if (f.singleClosure()) |cid| {
                if (cid < self.closure_count and self.closures[cid].env_kind != .slab_cell) return .zero;
            }
            return if (self.closureHasDynEnv(f.closures)) .closure_dyn else .closure_tag;
        }
        if (f.isTableOnly()) {
            const ts = &self.tables[f.obj_id];
            if (ts.kind == .record) return if (ts.is_zero_record) .zero else .ptr;
            // Static arrays / slot tuples in main need no runtime register storage if never passed as dynamic ptr;
            // using `.ptr` cleanly allows passing arrays/records into helpers too!
            if (ts.kind == .prim_array or ts.kind == .closure_array or ts.kind == .record_array or (ts.kind == .slot_tuple and ts.escapes)) return .ptr;
            return .zero;
        }
        return .tagged;
    }

    pub fn findTable(self: *const Program, proto_id: u16, pc: u32) ?u16 {
        for (self.tables[0..self.table_count], 0..) |t, i| {
            if (t.owner_proto == proto_id and t.pc == pc) return @intCast(i);
        }
        return null;
    }

    pub fn findClosure(self: *const Program, creator_proto: u16, creator_pc: u32, static_off: i32) ?u8 {
        for (self.closures[0..self.closure_count], 0..) |c, i| {
            if (c.creator_proto == creator_proto and c.creator_pc == creator_pc and c.static_off == static_off) {
                return @intCast(i);
            }
        }
        return null;
    }

    pub fn findFactorySite(self: *Program, caller_proto: u16, call_pc: u32) ?*FactoryCallSite {
        for (self.factory_sites[0..self.factory_site_count]) |*fs| {
            if (fs.caller_proto == caller_proto and fs.call_pc == call_pc) return fs;
        }
        return null;
    }
};

pub const FactoryCallSite = struct {
    caller_proto: u16,
    call_pc: u32,
    factory_proto: u16,
    static_off: i32 = 0,
    /// Map from base `ClosureId` -> specialized `ClosureId` bound to `static_off`.
    map_base_cid: [8]u8 = @splat(0),
    map_cid: [8]u8 = @splat(0),
    map_len: u8 = 0,
    /// Map from base returned pure-closure `TableSite` -> specialized `TableSite` in `main`.
    map_base_tid: [4]u16 = @splat(no_table),
    map_tid: [4]u16 = @splat(no_table),
    map_tbl_len: u8 = 0,
    /// Per-instance known constant `i64` for immutable fields of this static factory cell.
    const_i64: [max_cell_fields]?i64 = @splat(null),
};

pub fn analyze(mem: std.mem.Allocator, root: *const bc.Proto, budget: cfg.Budget) Error!Program {
    const metas = try cfg.collectProtos(mem, root, budget.protos);
    const fns = try mem.alloc(FnPlan, metas.len);
    for (metas, 0..) |m, i| {
        const nr = m.proto.num_registers;
        if (m.proto.num_params > max_params) return error.Outside;
        const reg_offs = try mem.alloc(i32, nr);
        @memset(reg_offs, 0);

        const call_rets_count = try mem.alloc(u8, m.proto.code.len);
        @memset(call_rets_count, 0);
        const call_mult_off = try mem.alloc(i32, m.proto.code.len);
        @memset(call_mult_off, 0);
        const call_mult_is_fixed = try mem.alloc(bool, m.proto.code.len);
        @memset(call_mult_is_fixed, false);
        const is_tail_call = try mem.alloc(bool, m.proto.code.len);
        @memset(is_tail_call, false);
        const loop_cell = try mem.alloc(u16, m.loops.len);
        @memset(loop_cell, no_cell);
        const loop_cell_ptr_off = try mem.alloc(i32, m.loops.len);
        @memset(loop_cell_ptr_off, 0);
        const upvals = try mem.alloc(UpvalBinding, m.proto.upvalues.len);

        fns[i] = .{
            .proto_id = @intCast(i),
            .meta = m,
            .reachable = (i == 0),
            .upvals = upvals,
            .reg_offs = reg_offs,
            .call_rets_count = call_rets_count,
            .call_mult_off = call_mult_off,
            .call_mult_is_fixed = call_mult_is_fixed,
            .is_tail_call = is_tail_call,
            .loop_cell = loop_cell,
            .loop_cell_ptr_off = loop_cell_ptr_off,
            .display_name = m.proto.name,
        };
    }

    var prog = Program{
        .mem = mem,
        .budget = budget,
        .fns = fns,
    };

    try buildWebs(&prog);
    try discoverCellsAndTables(&prog);
    try detectTailCalls(&prog);
    try solveTypes(&prog);
    detectImmutableFactoryConsts(&prog);
    try finalizeTables(&prog);
    try detectTailSccs(&prog);
    try detectRecips(&prog);
    try finalizeLayouts(&prog);
    try verifyClosureIdentity(&prog);

    // Count ops and reachable bodies for Options accounting.
    var bodies: usize = 0;
    var ops: usize = 0;
    for (prog.fns) |f| {
        if (!f.reachable) continue;
        bodies += 1;
        for (f.meta.proto.code, 0..) |_, pc| {
            if (f.meta.proto.dom.reachable(@intCast(pc))) ops += 1;
        }
    }
    prog.bodies = bodies;
    prog.ops = ops;
    return prog;
}

/// Phase 1: Scan all protos to discover:
/// - which registers of each proto are captured by descendant protos,
/// - loop-detached CaptureCells (`CellSlab`),
/// - factory CaptureCells (`factory_cell`),
/// - all `new_table` sites,
/// - base `ClosureInstance`s and `UpvalBinding`s.
fn discoverCellsAndTables(prog: *Program) Error!void {
    // 1. Register all `new_table` instructions.
    for (prog.fns) |*f| {
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op == .new_table) {
                if (prog.table_count >= max_tables) return error.Outside;
                const tid = prog.table_count;
                prog.table_count += 1;
                prog.tables[tid] = .{
                    .id = tid,
                    .owner_proto = f.proto_id,
                    .pc = @intCast(pc),
                };
            }
        }
    }

    // 2. Mark which local WEBS of each proto are captured by any reachable `closure` instruction.
    const captured_web = try prog.mem.alloc([]bool, prog.fns.len);
    for (prog.fns, 0..) |f, i| {
        captured_web[i] = try prog.mem.alloc(bool, f.webs.num_webs);
        @memset(captured_web[i], false);
    }
    for (prog.fns, 0..) |f, i| {
        const p = f.meta.proto;
        for (p.code, 0..) |ins, cpc| {
            if (!p.dom.reachable(@intCast(cpc))) continue;
            if (ins.op != .closure) continue;
            const child = p.protos[ins.b];
            for (child.upvalues) |uv| {
                if (uv.in_stack) {
                    const w = f.webs.webAtClosure(p, cpc, uv.index);
                    if (w == webs_mod.no_web) return error.Outside;
                    captured_web[i][w] = true;
                }
            }
        }
    }

    // 3. For each proto, decide how its captured lexical webs are stored:
    //    - Loop-closed webs (`close_upvalues a` with `a <= r` inside loop `li`) -> loop `CellSlab`.
    //    - Non-loop captured webs in `main` (proto 0) -> dedicated isolated `main_web_off[w]` slot
    //      so sibling `do ... end` blocks reusing the same register never alias!
    //    - Non-loop captured webs in non-main proto `F` -> `F.factory_cell` (distinct field per web).
    for (prog.fns) |*f| {
        const p = f.meta.proto;
        for (f.meta.loops, 0..) |lp, li| {
            var min_close: u16 = std.math.maxInt(u16);
            var pc: usize = lp.body_start;
            while (pc <= lp.end_pc) : (pc += 1) {
                if (!p.dom.reachable(@intCast(pc))) continue;
                if (p.code[pc].op == .close_upvalues) {
                    if (p.code[pc].a < min_close) min_close = p.code[pc].a;
                }
            }
            if (min_close < std.math.maxInt(u16)) {
                var has_loop_cap = false;
                var cpc: usize = lp.body_start;
                while (cpc <= lp.end_pc) : (cpc += 1) {
                    if (!p.dom.reachable(@intCast(cpc))) continue;
                    if (p.code[cpc].op == .closure) {
                        const child = p.protos[p.code[cpc].b];
                        for (child.upvalues) |uv| {
                            if (uv.in_stack and uv.index >= min_close) {
                                has_loop_cap = true;
                            }
                        }
                    }
                }
                if (has_loop_cap) {
                    if (prog.cell_count >= max_cells) return error.Outside;
                    const cid = prog.cell_count;
                    prog.cell_count += 1;
                    prog.cells[cid] = .{
                        .id = cid,
                        .owner_proto = f.proto_id,
                        .loop_idx = @intCast(li),
                        .is_slab = true,
                    };
                    f.loop_cell[li] = cid;
                    cpc = lp.body_start;
                    while (cpc <= lp.end_pc) : (cpc += 1) {
                        if (!p.dom.reachable(@intCast(cpc))) continue;
                        if (p.code[cpc].op == .closure) {
                            const child = p.protos[p.code[cpc].b];
                            for (child.upvalues) |uv| {
                                if (uv.in_stack and uv.index >= min_close) {
                                    const w = f.webs.webAtClosure(p, cpc, uv.index);
                                    if (w == webs_mod.no_web) return error.Outside;
                                    const fi = try prog.cells[cid].addWeb(w);
                                    if (f.web_cell[w] != null and f.web_cell[w].?.cell_id != cid) {
                                        return error.Outside;
                                    }
                                    f.web_cell[w] = .{ .cell_id = cid, .field_idx = fi };
                                }
                            }
                        }
                    }
                }
            }
        }

        if (f.proto_id == 0) {
            for (0..f.webs.num_webs) |w| {
                if (captured_web[0][w] and f.web_cell[w] == null) {
                    f.main_web_captured[w] = true;
                }
            }
        } else {
            var has_factory_cap = false;
            for (0..f.webs.num_webs) |w| {
                if (captured_web[f.proto_id][w] and f.web_cell[w] == null) {
                    has_factory_cap = true;
                    break;
                }
            }
            if (has_factory_cap) {
                if (prog.cell_count >= max_cells) return error.Outside;
                const cid = prog.cell_count;
                prog.cell_count += 1;
                prog.cells[cid] = .{
                    .id = cid,
                    .owner_proto = f.proto_id,
                    .loop_idx = cfg.none_loop,
                    .is_slab = false, // upgraded to true if factory is called in a loop!
                };
                f.factory_cell = cid;
                for (0..f.webs.num_webs) |w| {
                    if (captured_web[f.proto_id][w] and f.web_cell[w] == null) {
                        const fi = try prog.cells[cid].addWeb(@intCast(w));
                        f.web_cell[w] = .{ .cell_id = cid, .field_idx = fi };
                    }
                }
            }
        }
    }

    // 4. Bind every proto's upvalues (`UpvalBinding`), ordered by depth so transitive captures resolve cleanly.
    var max_depth: u8 = 0;
    for (prog.fns) |f| if (f.meta.depth > max_depth) {
        max_depth = f.meta.depth;
    };
    var depth: u8 = 1;
    while (depth <= max_depth) : (depth += 1) {
        for (prog.fns) |*f| {
            if (f.proto_id == 0 or f.meta.depth != depth) continue;
            const parent_id = f.meta.parent orelse return error.Outside;
            const parent = &prog.fns[parent_id];
            var creator_pc: ?usize = null;
            for (parent.meta.proto.code, 0..) |ins, cpc| {
                if (!parent.meta.proto.dom.reachable(@intCast(cpc))) continue;
                if (ins.op == .closure and parent.meta.proto.protos[ins.b] == f.meta.proto) {
                    if (creator_pc != null) return error.Outside;
                    creator_pc = cpc;
                }
            }
            if (creator_pc == null) continue;
            var needs_env = false;
            var env_cell_id: u16 = no_cell;
            for (f.meta.proto.upvalues, 0..) |uv, ui| {
                const binding = try resolveUpval(prog, parent_id, creator_pc.?, uv);
                f.upvals[ui] = binding;
                switch (binding) {
                    .main_web, .const_closure => {},
                    .cell_field => |cf| {
                        if (env_cell_id != no_cell and env_cell_id != cf.cell_id) {
                            return error.Outside;
                        }
                        env_cell_id = cf.cell_id;
                        needs_env = true;
                    },
                    .parent_cell_field => |pcf| {
                        if (prog.fns[parent_id].factory_cell != no_cell) {
                            prog.cells[prog.fns[parent_id].factory_cell].has_parent_env = true;
                            needs_env = true;
                        } else {
                            _ = pcf;
                            return error.Outside;
                        }
                    },
                }
            }
            f.takes_env = needs_env;
        }
    }

    // 5. Register base `ClosureInstance` for every reachable `closure` instruction.
    for (prog.fns) |*f| {
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op != .closure) continue;
            const child_ptr = p.protos[ins.b];
            const child_id = cfg.findChildProtoId(
                blk: {
                    const arr = try prog.mem.alloc(cfg.ProtoMeta, prog.fns.len);
                    for (prog.fns, 0..) |ff, idx| arr[idx] = ff.meta;
                    break :blk arr;
                },
                f.proto_id,
                child_ptr,
            ) orelse return error.Outside;

            var env_kind: EnvKind = .none;
            var cell_id: u16 = no_cell;
            const child_fn = &prog.fns[child_id];
            if (child_fn.takes_env) {
                // Find which cell this child captures.
                for (child_fn.upvals) |ub| {
                    switch (ub) {
                        .cell_field => |cf| {
                            cell_id = cf.cell_id;
                            env_kind = if (prog.cells[cf.cell_id].is_slab) .slab_cell else .static_cell;
                            break;
                        },
                        else => {},
                    }
                }
            }
            if (prog.closure_count >= max_closures) return error.Outside;
            const cid = prog.closure_count;
            prog.closure_count += 1;
            prog.closures[cid] = .{
                .id = cid,
                .proto_id = child_id,
                .creator_proto = f.proto_id,
                .creator_pc = @intCast(pc),
                .env_kind = env_kind,
                .cell_id = cell_id,
            };
        }
    }
}

fn resolveUpval(prog: *const Program, parent_id: u16, creator_pc: usize, uv: bc.UpvalDesc) Error!UpvalBinding {
    const parent = &prog.fns[parent_id];
    if (uv.in_stack) {
        const w = parent.webs.webAtClosure(parent.meta.proto, creator_pc, uv.index);
        if (w == webs_mod.no_web) return error.Outside;
        if (parent.web_cell[w]) |rc| {
            return .{ .cell_field = .{ .cell_id = rc.cell_id, .field_idx = rc.field_idx } };
        }
        if (parent_id == 0) {
            return .{ .main_web = w };
        }
        // Captured local in non-main parent MUST have been added to a cell above.
        return error.Outside;
    } else {
        // Transitive capture of parent's upvalue `uv.index`.
        if (uv.index >= parent.upvals.len) return error.Outside;
        return switch (parent.upvals[uv.index]) {
            .main_web => |w| .{ .main_web = w },
            .const_closure => |c| .{ .const_closure = c },
            .cell_field => |cf| .{ .cell_field = cf },
            .parent_cell_field => |pcf| .{ .parent_cell_field = pcf },
        };
    }
}

fn buildWebs(prog: *Program) Error!void {
    for (prog.fns) |*f| {
        f.webs = try webs_mod.build(prog.mem, f.meta.proto);
        const nw = f.webs.num_webs;
        f.web_facts = try prog.mem.alloc(Fact, nw);
        @memset(f.web_facts, .{});
        f.web_reps = try prog.mem.alloc(Rep, nw);
        @memset(f.web_reps, .zero);
        f.web_offs = try prog.mem.alloc(i32, nw);
        @memset(f.web_offs, 0);
        f.web_cell = try prog.mem.alloc(?RegCellRef, nw);
        @memset(f.web_cell, null);
        if (f.proto_id == 0) {
            f.main_web_captured = try prog.mem.alloc(bool, nw);
            @memset(f.main_web_captured, false);
            f.main_web_off = try prog.mem.alloc(i32, nw);
            @memset(f.main_web_off, 0);
        }
    }
}

/// Identify tail-call instructions (`call a, b, all_results` immediately followed by `ret a, all_results`).
fn detectTailCalls(prog: *Program) Error!void {
    for (prog.fns) |*f| {
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op == .call and ins.c == bc.all_results and pc + 1 < p.code.len) {
                const next = p.code[pc + 1];
                if (next.op == .ret and next.a == ins.a and next.b == bc.all_results) {
                    f.is_tail_call[pc] = true;
                }
            }
        }
    }
}

/// Phase 2: Whole-program fixed-point type, closure-set, table, and return inference.
fn solveTypes(prog: *Program) Error!void {
    // First pass: check whether any factory is called inside a loop or from a non-main proto.
    // We detect this dynamically during fixed-point iteration too; if a factory's `is_slab` flips
    // from false -> true, we update all its child closures to `.slab_cell` and re-converge!
    var iter: usize = 0;
    while (iter < 48) : (iter += 1) {
        var changed = false;
        for (prog.fns) |*f| {
            if (!f.reachable) continue;
            if (try abstractInterpretFn(prog, f)) changed = true;
        }
        // Propagate main-frame constant closure bindings for forward-declared mutually recursive
        // functions (e.g. `local state_a, state_b; function state_a...`).
        for (prog.fns) |*f| {
            if (!f.reachable) continue;
            for (f.upvals) |*ub| {
                switch (ub.*) {
                    .main_web => |w| {
                        const mf = prog.fns[0].web_facts[w];
                        if (mf.singleClosure()) |sc| {
                            if (mf.mask == closure_mask) {
                                ub.* = .{ .const_closure = sc };
                                changed = true;
                            }
                        }
                    },
                    else => {},
                }
            }
        }
        if (!changed) break;
    }

    // Recompute `can_fault` cleanly from converged facts so unconverged early
    // fixed-point iterations never permanently poison `can_fault`.
    for (prog.fns) |*f| f.can_fault = false;
    for (prog.fns) |*f| {
        if (!f.reachable) continue;
        _ = try abstractInterpretFn(prog, f);
    }
    for (0..prog.fns.len) |_| {
        var fault_changed = false;
        for (prog.fns) |*f| {
            if (!f.reachable or f.can_fault) continue;
            const p = f.meta.proto;
            for (p.code, 0..) |ins, pc| {
                if (!p.dom.reachable(@intCast(pc)) or ins.op != .call) continue;
                const cf = f.readFact(pc, ins.a);
                if (cf.special != .none) continue;
                var cm = cf.closures;
                while (cm != 0) {
                    const cid: u8 = @intCast(@ctz(cm));
                    cm &= cm - 1;
                    if (prog.fns[prog.closures[cid].proto_id].can_fault) {
                        f.can_fault = true;
                        fault_changed = true;
                        break;
                    }
                }
                if (f.can_fault) break;
            }
        }
        if (!fault_changed) break;
    }

    // Finalize fixed_rets and factory `takes_out_cell`.
    for (prog.fns) |*f| {
        if (!f.reachable) continue;
        if (!f.has_ret) {
            f.min_rets = 0;
            f.max_rets_seen = 0;
            f.fixed_rets = 0;
        } else if (f.min_rets == f.max_rets_seen) {
            f.fixed_rets = f.min_rets;
        } else {
            f.fixed_rets = null;
        }
        if (f.factory_cell != no_cell) {
            const cell = &prog.cells[f.factory_cell];
            if (!cell.is_slab and f.factory_call_sites > 0) {
                f.takes_out_cell = true;
                // Ensure every closure created by this factory has `static_cell` env_kind
                // unless already specialized per call site.
            } else if (cell.is_slab) {
                f.takes_out_cell = false;
            }
        }
    }
}

fn setFact(slot: *Fact, v: Fact, changed: *bool) void {
    const joined = slot.join(v);
    if (!joined.eql(slot.*)) {
        slot.* = joined;
        changed.* = true;
    }
}

fn abstractInterpretFn(prog: *Program, f: *FnPlan) Error!bool {
    const p = f.meta.proto;
    var changed = false;

    // Seed parameter webs from `f.param_facts`.
    for (0..p.num_params) |i| {
        if (!f.param_facts[i].isBottom()) {
            const pw = f.webs.param_web[i];
            if (pw != webs_mod.no_web) {
                setFact(&f.web_facts[pw], f.param_facts[i], &changed);
            }
            if (pw != webs_mod.no_web) {
                if (f.web_cell[pw]) |rc| {
                    setFact(&prog.cells[rc.cell_id].fields[rc.field_idx].fact, f.param_facts[i], &changed);
                }
            }
        }
    }

    // Track last multret producer (`call ..., all_results`) for `ret a, all_results` and `call base, all_results, c`.
    var last_mult_base: ?u16 = null;
    var last_mult_count: u8 = 0;
    var last_mult_min: u8 = 0;
    var last_mult_ready = false;
    var last_mult_facts: [max_rets]Fact = @splat(.{});

    for (p.code, 0..) |ins, pc| {
        if (!p.dom.reachable(@intCast(pc))) continue;
        const cur_loop = f.meta.enclosing_loop[pc];
        const in_loop = (cur_loop != cfg.none_loop);

        switch (ins.op) {
            .load_nil => setReg(prog, f, pc, ins.a, .{ .mask = nil_mask }, &changed),
            .load_bool => setReg(prog, f, pc, ins.a, .{ .mask = bool_mask, .exact_bool = (ins.b != 0) }, &changed),
            .load_int => {
                const k: i64 = ins.aux;
                setReg(prog, f, pc, ins.a, .{ .mask = int_mask, .exact = k, .non_neg = k >= 0, .pos = k >= 1 }, &changed);
            },
            .load_const => {
                const c = try Fact.fromConst(p.constants[ins.b]);
                setReg(prog, f, pc, ins.a, c, &changed);
            },
            .move => {
                var sf = f.readFact(pc, ins.b);
                if (isTruthyOrDefaultMove(p, pc)) {
                    const is_truthy = (p.code[pc + 1].op == .jmp_if_true);
                    if (!sf.isBottom()) {
                        if (sf.isPureNil() or (is_truthy and sf.exact_bool != null and !sf.exact_bool.?)) {
                            // Truthy/non-nil branch is statically untaken; `pc+2` overwrites `ins.a`.
                        } else {
                            sf.mask &= ~nil_mask;
                            if (is_truthy and sf.mask == bool_mask) {
                                sf.exact_bool = true;
                            }
                            if (sf.mask != 0 or sf.special != .none) {
                                setReg(prog, f, pc, ins.a, sf, &changed);
                            }
                        }
                    }
                } else {
                    setReg(prog, f, pc, ins.a, sf, &changed);
                }
            },
            .get_global => {
                const name = num.bytes(p.constants[ins.b]) orelse return error.Outside;
                const sp: Special = if (std.mem.eql(u8, name, "print"))
                    .print
                else if (std.mem.eql(u8, name, "tonumber"))
                    .tonumber
                else if (std.mem.eql(u8, name, "arg"))
                    .arg
                else if (std.mem.eql(u8, name, "math"))
                    .math
                else if (std.mem.eql(u8, name, "io"))
                    .io
                else
                    return error.Outside;
                setReg(prog, f, pc, ins.a, .{ .special = sp }, &changed);
            },
            .new_table => {
                const tid = prog.findTable(f.proto_id, @intCast(pc)) orelse return error.Outside;
                const ts = &prog.tables[tid];
                setReg(prog, f, pc, ins.a, .{ .mask = table_mask, .obj_kind = ts.kind, .obj_id = tid }, &changed);
            },
            .set_list => {
                const tf = f.readFact(pc, ins.c);
                if (tf.isBottom()) {
                    last_mult_base = null;
                    last_mult_ready = false;
                    continue;
                }
                if (!tf.isTableOnly()) return error.Outside;
                const ts = &prog.tables[tf.obj_id];
                if (ins.aux != 1) return error.Outside;
                var fixed_cnt: u16 = 0;
                var mult_cnt: u16 = 0;
                if (ins.b == bc.all_results) {
                    const mb = last_mult_base orelse return error.Outside;
                    if (mb < ins.a) return error.Outside;
                    if (!last_mult_ready) {
                        last_mult_base = null;
                        last_mult_ready = false;
                        continue;
                    }
                    if (last_mult_min != last_mult_count) return error.Outside;
                    fixed_cnt = mb - ins.a;
                    mult_cnt = last_mult_count;
                } else {
                    fixed_cnt = ins.b;
                }
                const cnt: u16 = fixed_cnt + mult_cnt;
                if (cnt > max_tuple_len) return error.Outside;
                if (ts.kind == .none or ts.kind == .record) {
                    if (ts.field_count != 0) return error.Outside;
                    ts.kind = .slot_tuple;
                    changed = true;
                }
                if (ts.kind != .slot_tuple and ts.kind != .prim_array) return error.Outside;
                if (cnt > ts.tuple_len) {
                    ts.tuple_len = @intCast(cnt);
                    changed = true;
                }
                for (0..fixed_cnt) |j| {
                    setFact(&ts.elem_fact, f.readFact(pc, ins.a + @as(u16, @intCast(j))), &changed);
                }
                for (0..mult_cnt) |j| {
                    setFact(&ts.elem_fact, last_mult_facts[j], &changed);
                }
                const tw = f.webs.readOf(pc, ins.c);
                if (tw != webs_mod.no_web) {
                    setFact(&f.web_facts[tw], .{ .mask = table_mask, .obj_kind = ts.kind, .obj_id = ts.id }, &changed);
                }
                last_mult_base = null;
                last_mult_ready = false;
            },
            .set_field => {
                const tf = f.readFact(pc, ins.a);
                if (tf.isBottom()) continue;
                if (tf.isPureNil()) {
                    f.can_fault = true;
                    continue;
                }
                if ((tf.mask & table_mask) == 0 or (tf.mask & ~(table_mask | nil_mask)) != 0 or tf.multi_obj) return error.Outside;
                if ((tf.mask & nil_mask) != 0) f.can_fault = true;
                const ts = &prog.tables[tf.obj_id];
                if (ts.kind == .none) {
                    ts.kind = .record;
                    changed = true;
                }
                if (ts.kind != .record) return error.Outside;
                const name = num.bytes(p.constants[ins.b]) orelse return error.Outside;
                const fi = try ts.addField(name);
                setFact(&ts.fields[fi].fact, f.readFact(pc, ins.c), &changed);
            },
            .get_field => {
                const tf = f.readFact(pc, ins.b);
                if (tf.isBottom()) continue;
                const name = num.bytes(p.constants[ins.c]) orelse return error.Outside;
                if (tf.special == .math) {
                    const sp: Special = if (std.mem.eql(u8, name, "floor"))
                        .floor
                    else if (std.mem.eql(u8, name, "abs"))
                        .abs
                    else if (std.mem.eql(u8, name, "sqrt"))
                        .sqrt
                    else
                        return error.Outside;
                    setReg(prog, f, pc, ins.a, .{ .special = sp }, &changed);
                    continue;
                }
                if (tf.special == .io) {
                    if (!std.mem.eql(u8, name, "write")) return error.Outside;
                    setReg(prog, f, pc, ins.a, .{ .special = .io_write }, &changed);
                    continue;
                }
                if ((tf.mask & nil_mask) != 0) f.can_fault = true;
                if ((tf.mask & table_mask) != 0 and !tf.multi_obj) {
                    const ts = &prog.tables[tf.obj_id];
                    if (ts.kind == .record) {
                        if (ts.findField(name)) |fi| {
                            setReg(prog, f, pc, ins.a, ts.fields[fi].fact, &changed);
                        } else {
                            setReg(prog, f, pc, ins.a, .{ .mask = nil_mask }, &changed);
                        }
                    } else if (ts.kind == .none) {
                        setReg(prog, f, pc, ins.a, .{ .mask = nil_mask }, &changed);
                    } else {
                        return error.Outside;
                    }
                } else if (tf.isPureNil()) {
                    f.can_fault = true;
                    setReg(prog, f, pc, ins.a, .{ .mask = nil_mask }, &changed);
                } else {
                    return error.Outside;
                }
            },
            .set_index => {
                const tf = f.readFact(pc, ins.a);
                const kf = f.readFact(pc, ins.b);
                const vf = f.readFact(pc, ins.c);
                if (tf.isBottom() or kf.isBottom() or vf.isBottom()) continue;
                if (tf.isPureNil()) {
                    f.can_fault = true;
                    continue;
                }
                if ((tf.mask & table_mask) == 0 or (tf.mask & ~(table_mask | nil_mask)) != 0 or tf.multi_obj) return error.Outside;
                if ((tf.mask & nil_mask) != 0) f.can_fault = true;
                const ts = &prog.tables[tf.obj_id];
                if (kf.mask == str_mask and kf.text.len != 0) {
                    if (ts.kind == .none) ts.kind = .record;
                    if (ts.kind != .record) return error.Outside;
                    const fi = try ts.addField(kf.text);
                    setFact(&ts.fields[fi].fact, vf, &changed);
                    continue;
                }
                if (!kf.isPureNumeric()) return error.Outside;
                if ((vf.mask & closure_mask) != 0) {
                    if (ts.kind == .none or ts.kind == .record or ts.kind == .prim_array) {
                        if (ts.field_count != 0) return error.Outside;
                        ts.kind = .closure_array;
                        changed = true;
                    }
                    if (ts.kind != .closure_array and ts.kind != .slot_tuple) return error.Outside;
                    setFact(&ts.elem_fact, vf, &changed);
                    if (ts.kind == .closure_array) {
                        recordArrayWrite(f, ts, @intCast(pc), ins.b, cur_loop);
                    }
                } else if (vf.isTableOnly() and (prog.tables[vf.obj_id].kind == .record or prog.tables[vf.obj_id].kind == .none)) {
                    const src_rec = &prog.tables[vf.obj_id];
                    if (src_rec.kind == .none) {
                        src_rec.kind = .record;
                        changed = true;
                    }
                    if (ts.kind == .none or ts.kind == .record) {
                        if (ts.field_count != 0) return error.Outside;
                        ts.kind = .record_array;
                        ts.elem_rec_id = vf.obj_id;
                        changed = true;
                    }
                    if (ts.kind != .record_array) return error.Outside;
                    if (ts.elem_rec_id != vf.obj_id) {
                        // Unify secondary record literal schema into the canonical `elem_rec_id` schema.
                        const dst_rec = &prog.tables[ts.elem_rec_id];
                        for (src_rec.fields[0..src_rec.field_count]) |sf| {
                            const dfi = try dst_rec.addField(sf.name);
                            setFact(&dst_rec.fields[dfi].fact, sf.fact, &changed);
                        }
                        for (dst_rec.fields[0..dst_rec.field_count]) |*df| {
                            if (src_rec.findField(df.name) == null) {
                                setFact(&df.fact, .{ .mask = nil_mask }, &changed);
                            }
                        }
                    }
                    recordArrayWrite(f, ts, @intCast(pc), ins.b, cur_loop);
                } else if (vf.isScalarOnly()) {
                    if (ts.kind == .none or ts.kind == .record) {
                        if (ts.field_count != 0) return error.Outside;
                        ts.kind = .prim_array;
                        changed = true;
                    }
                    if (ts.kind != .prim_array and ts.kind != .slot_tuple and ts.kind != .closure_array) return error.Outside;
                    setFact(&ts.elem_fact, vf, &changed);
                    if (ts.kind == .prim_array) {
                        recordArrayWrite(f, ts, @intCast(pc), ins.b, cur_loop);
                    }
                } else {
                    return error.Outside;
                }
            },
            .get_index => {
                const tf = f.readFact(pc, ins.b);
                const kf = f.readFact(pc, ins.c);
                if (tf.isBottom() or kf.isBottom()) continue;
                if (tf.special == .arg) {
                    if (!kf.isPureNumeric()) return error.Outside;
                    prog.uses_argv = true;
                    setReg(prog, f, pc, ins.a, .{ .special = .argv_slot, .argv_idx = kf.exact }, &changed);
                    continue;
                }
                if ((tf.mask & nil_mask) != 0) f.can_fault = true;
                if ((tf.mask & table_mask) != 0 and !tf.multi_obj) {
                    const ts = &prog.tables[tf.obj_id];
                    if (ts.kind == .record and kf.mask == str_mask and kf.text.len != 0) {
                        if (ts.findField(kf.text)) |fi| {
                            setReg(prog, f, pc, ins.a, ts.fields[fi].fact, &changed);
                        } else {
                            setReg(prog, f, pc, ins.a, .{ .mask = nil_mask }, &changed);
                        }
                        continue;
                    }
                    if (ts.kind == .record_array) {
                        if (!kf.isScalarOnly()) return error.Outside;
                        if (ts.elem_rec_id != no_table) {
                            setReg(prog, f, pc, ins.a, .{
                                .mask = table_mask | nil_mask,
                                .obj_kind = .record,
                                .obj_id = ts.elem_rec_id,
                            }, &changed);
                        }
                        continue;
                    }
                    if (ts.kind == .slot_tuple or ts.kind == .closure_array or ts.kind == .prim_array) {
                        if (!kf.isScalarOnly()) return error.Outside;
                        var res = ts.elem_fact;
                        if (!res.isBottom()) {
                            const proven_in_bounds = (ts.kind == .slot_tuple and kf.exact != null and kf.exact.? >= 1 and kf.exact.? <= ts.tuple_len);
                            if (!proven_in_bounds) {
                                res.mask |= nil_mask;
                            }
                            setReg(prog, f, pc, ins.a, res, &changed);
                        }
                        continue;
                    }
                    if (ts.kind == .none) {
                        continue;
                    }
                    return error.Outside;
                }
                if (tf.isPureNil()) {
                    f.can_fault = true;
                    setReg(prog, f, pc, ins.a, .{ .mask = nil_mask }, &changed);
                    continue;
                }
                return error.Outside;
            },
            .len => {
                const tf = f.readFact(pc, ins.b);
                if (tf.isBottom()) continue;
                if ((tf.mask & table_mask) != 0 and !tf.multi_obj) {
                    const ts = &prog.tables[tf.obj_id];
                    if (ts.kind == .prim_array or ts.kind == .closure_array or ts.kind == .record_array or ts.kind == .slot_tuple or ts.kind == .none) {
                        setReg(prog, f, pc, ins.a, .{ .mask = int_mask, .non_neg = true }, &changed);
                        continue;
                    }
                }
                return error.Outside;
            },
            .closure => {
                const cid = prog.findClosure(f.proto_id, @intCast(pc), 0) orelse return error.Outside;
                setReg(prog, f, pc, ins.a, .{ .mask = closure_mask, .closures = @as(u64, 1) << @intCast(cid) }, &changed);
            },
            .get_upval => {
                const ub = f.upvals[ins.b];
                const vf: Fact = switch (ub) {
                    .main_web => |w| prog.fns[0].web_facts[w],
                    .const_closure => |cid| .{ .mask = closure_mask, .closures = @as(u64, 1) << @intCast(cid) },
                    .cell_field => |cf| prog.cells[cf.cell_id].fields[cf.field_idx].fact,
                    .parent_cell_field => |pcf| prog.cells[pcf.cell_id].fields[pcf.field_idx].fact,
                };
                if (!vf.isBottom()) setReg(prog, f, pc, ins.a, vf, &changed);
            },
            .set_upval => {
                const vf = f.readFact(pc, ins.a);
                if (vf.isBottom()) continue;
                const ub = f.upvals[ins.b];
                switch (ub) {
                    .main_web => |w| {
                        setFact(&prog.fns[0].web_facts[w], vf, &changed);
                    },
                    .const_closure => return error.Outside,
                    .cell_field => |cf| setFact(&prog.cells[cf.cell_id].fields[cf.field_idx].fact, vf, &changed),
                    .parent_cell_field => |pcf| setFact(&prog.cells[pcf.cell_id].fields[pcf.field_idx].fact, vf, &changed),
                }
            },
            .close_upvalues => {},
            .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk => {
                const form = bc.arithFormOf(ins.op).?;
                const lhs = switch (form.shape) {
                    .rr, .rk => f.readFact(pc, ins.b),
                    .kr => try Fact.fromConst(p.constants[ins.c]),
                };
                const rhs = switch (form.shape) {
                    .rr => f.readFact(pc, ins.c),
                    .rk => try Fact.fromConst(p.constants[ins.c]),
                    .kr => f.readFact(pc, ins.b),
                };
                if (lhs.isBottom() or rhs.isBottom()) continue;
                const res = try inferArith(f, form.base, lhs, rhs);
                setReg(prog, f, pc, ins.a, res, &changed);
            },
            .neg => {
                const op = f.readFact(pc, ins.b);
                if (op.isBottom()) continue;
                if ((op.mask & ~num_mask) != 0) f.can_fault = true;
                var res = Fact{ .mask = op.mask & num_mask };
                if (res.mask == 0) res.mask = int_mask;
                if (op.exact) |k| {
                    const nk = -%k;
                    res.exact = nk;
                    res.non_neg = nk >= 0;
                    res.pos = nk >= 1;
                }
                setReg(prog, f, pc, ins.a, res, &changed);
            },
            .bnot => {
                const op = f.readFact(pc, ins.b);
                if (op.isBottom()) continue;
                if (!op.isPureInt()) f.can_fault = true;
                setReg(prog, f, pc, ins.a, .{ .mask = int_mask }, &changed);
            },
            .not => {
                const op = f.readFact(pc, ins.b);
                if (op.isBottom()) continue;
                var res = Fact{ .mask = bool_mask };
                if (op.exact_bool) |b| res.exact_bool = !b;
                setReg(prog, f, pc, ins.a, res, &changed);
            },
            .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                if (ins.op == .lt or ins.op == .le or ins.op == .gt or ins.op == .ge) {
                    const lf = f.readFact(pc, ins.b);
                    if ((lf.mask & ~num_mask) != 0) f.can_fault = true;
                    const rf = f.readFact(pc, ins.c);
                    if ((rf.mask & ~num_mask) != 0) f.can_fault = true;
                }
                setReg(prog, f, pc, ins.a, .{ .mask = bool_mask }, &changed);
            },
            .jlt, .jle, .jgt, .jge, .jlt_k, .jle_k, .jgt_k, .jge_k => {
                const lf = f.readFact(pc, ins.b);
                if ((lf.mask & ~num_mask) != 0) f.can_fault = true;
                if (ins.op == .jlt or ins.op == .jle or ins.op == .jgt or ins.op == .jge) {
                    const rf = f.readFact(pc, ins.c);
                    if ((rf.mask & ~num_mask) != 0) f.can_fault = true;
                }
            },
            .for_prep => {
                const init_f = f.readFact(pc, ins.a);
                const lim_f = f.readFact(pc, ins.a + 1);
                const step_f = f.readFact(pc, ins.a + 2);
                if (init_f.isBottom() or lim_f.isBottom() or step_f.isBottom()) continue;
                if (!init_f.isPureNumeric() or !lim_f.isPureNumeric() or !step_f.isPureNumeric()) f.can_fault = true;
                const is_int_loop = ((init_f.mask & float_mask) == 0 and (step_f.mask & float_mask) == 0);
                var idx_f = Fact{ .mask = if (is_int_loop) int_mask else float_mask };
                if (is_int_loop and init_f.pos and step_f.pos) {
                    idx_f.pos = true;
                    idx_f.non_neg = true;
                } else if (is_int_loop and init_f.non_neg and step_f.non_neg) {
                    idx_f.non_neg = true;
                }
                setReg(prog, f, pc, ins.a, idx_f, &changed);
                setReg(prog, f, pc, ins.a + 3, idx_f, &changed);
            },
            .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
                if (f.readFact(pc, ins.a).special != .none) return error.Outside;
            },
            .jeq => {
                if (f.readFact(pc, ins.b).special != .none or f.readFact(pc, ins.c).special != .none) return error.Outside;
            },
            .for_loop, .loop, .jmp, .jeq_p, .jeq_s, .jeq_n, .halt => {},
            .call => {
                const callee = f.readFact(pc, ins.a);
                if (callee.isBottom()) {
                    if (ins.c == bc.all_results) {
                        last_mult_base = ins.a;
                        last_mult_count = 0;
                        last_mult_min = 0;
                        last_mult_ready = false;
                    } else {
                        last_mult_base = null;
                        last_mult_ready = false;
                    }
                    continue;
                }

                // Determine argument list (handling last-arg multret expansion `ins.b == all_results`).
                var arg_buf: [max_params]Fact = @splat(.{});
                var nargs: usize = 0;
                if (ins.b == bc.all_results) {
                    const mb = last_mult_base orelse return error.Outside;
                    if (mb < ins.a + 1) return error.Outside;
                    const fixed_n: usize = mb - (ins.a + 1);
                    if (fixed_n + last_mult_count > max_params) return error.Outside;
                    for (0..fixed_n) |k| arg_buf[k] = f.readFact(pc, ins.a + 1 + @as(u16, @intCast(k)));
                    for (0..last_mult_count) |k| arg_buf[fixed_n + k] = last_mult_facts[k];
                    nargs = fixed_n + last_mult_count;
                } else {
                    if (ins.b > max_params) return error.Outside;
                    nargs = ins.b;
                    for (0..nargs) |k| arg_buf[k] = f.readFact(pc, ins.a + 1 + @as(u16, @intCast(k)));
                }
                const args = arg_buf[0..nargs];

                // Builtins
                if (callee.special != .none) {
                    switch (callee.special) {
                        .print, .io_write => {
                            for (args) |af| if (af.special != .none) return error.Outside;
                            prog.uses_print = true;
                            if (ins.c == bc.all_results) {
                                last_mult_base = ins.a;
                                last_mult_count = 0;
                                last_mult_min = 0;
                                last_mult_ready = true;
                            } else {
                                for (0..ins.c) |k| setReg(prog, f, pc, ins.a + @as(u16, @intCast(k)), .{ .mask = nil_mask }, &changed);
                            }
                        },
                        .tonumber => {
                            if (nargs > 1) return error.Outside;
                            prog.uses_argv = true;
                            if (nargs < 1) {
                                f.can_fault = true;
                                continue;
                            }
                            const res = Fact{ .mask = num_mask | nil_mask };
                            if (ins.c == bc.all_results) {
                                last_mult_base = ins.a;
                                last_mult_count = 1;
                                last_mult_min = 1;
                                last_mult_ready = true;
                                last_mult_facts[0] = res;
                            } else if (ins.c >= 1) {
                                setReg(prog, f, pc, ins.a, res, &changed);
                                for (1..ins.c) |k| setReg(prog, f, pc, ins.a + @as(u16, @intCast(k)), .{ .mask = nil_mask }, &changed);
                            }
                        },
                        .floor => {
                            if (nargs < 1) return error.Outside;
                            const a0 = args[0];
                            if ((a0.mask & ~num_mask) != 0) f.can_fault = true;
                            const res = Fact{ .mask = int_mask };
                            if (ins.c == bc.all_results) {
                                last_mult_base = ins.a;
                                last_mult_count = 1;
                                last_mult_min = 1;
                                last_mult_ready = true;
                                last_mult_facts[0] = res;
                            } else if (ins.c >= 1) {
                                setReg(prog, f, pc, ins.a, res, &changed);
                                for (1..ins.c) |k| setReg(prog, f, pc, ins.a + @as(u16, @intCast(k)), .{ .mask = nil_mask }, &changed);
                            }
                        },
                        .abs => {
                            if (nargs < 1) return error.Outside;
                            const a0 = args[0];
                            if ((a0.mask & ~num_mask) != 0) f.can_fault = true;
                            const res = Fact{ .mask = if (a0.mask & num_mask != 0) (a0.mask & num_mask) else int_mask };
                            if (ins.c == bc.all_results) {
                                last_mult_base = ins.a;
                                last_mult_count = 1;
                                last_mult_min = 1;
                                last_mult_ready = true;
                                last_mult_facts[0] = res;
                            } else if (ins.c >= 1) {
                                setReg(prog, f, pc, ins.a, res, &changed);
                                for (1..ins.c) |k| setReg(prog, f, pc, ins.a + @as(u16, @intCast(k)), .{ .mask = nil_mask }, &changed);
                            }
                        },
                        .sqrt => {
                            if (nargs < 1) return error.Outside;
                            const a0 = args[0];
                            if ((a0.mask & ~num_mask) != 0) f.can_fault = true;
                            const res = Fact{ .mask = float_mask };
                            if (ins.c == bc.all_results) {
                                last_mult_base = ins.a;
                                last_mult_count = 1;
                                last_mult_min = 1;
                                last_mult_ready = true;
                                last_mult_facts[0] = res;
                            } else if (ins.c >= 1) {
                                setReg(prog, f, pc, ins.a, res, &changed);
                                for (1..ins.c) |k| setReg(prog, f, pc, ins.a + @as(u16, @intCast(k)), .{ .mask = nil_mask }, &changed);
                            }
                        },
                        else => return error.Outside,
                    }
                    if (ins.c != bc.all_results) {
                        last_mult_base = null;
                        last_mult_ready = false;
                    }
                    continue;
                }

                // Non-builtin call!
                f.is_leaf = false;
                if ((callee.mask & ~closure_mask) != 0) {
                    f.can_fault = true;
                }

                const args_ready = (ins.b != bc.all_results or last_mult_ready);
                var ret_merged: [max_rets]Fact = @splat(.{});
                var max_ret_k: u8 = 0;
                var min_ret_k: u8 = max_rets;
                var any_target = false;
                var all_targets_have_ret = true;

                if (@popCount(callee.closures) > 8) return error.Outside;
                var cmask = callee.closures;
                while (cmask != 0) {
                    const cid: u8 = @intCast(@ctz(cmask));
                    cmask &= cmask - 1;
                    const cl = prog.closures[cid];
                    const target = &prog.fns[cl.proto_id];
                    any_target = true;

                    if (!target.reachable) {
                        target.reachable = true;
                        changed = true;
                    }
                    if (target.can_fault) f.can_fault = true;

                    for (0..target.meta.proto.num_params) |pi| {
                        if (pi < nargs) {
                            const af = args[pi];
                            if (af.special != .none) return error.Outside;
                            if (!af.isBottom()) {
                                setFact(&target.param_facts[pi], af, &changed);
                            }
                        } else if (args_ready) {
                            setFact(&target.param_facts[pi], .{ .mask = nil_mask }, &changed);
                        }
                    }

                    var spec_site: ?*FactoryCallSite = null;
                    if (target.factory_cell != no_cell) {
                        const fcell = &prog.cells[target.factory_cell];
                        if (f.proto_id != 0 or in_loop) {
                            if (!fcell.is_slab) {
                                fcell.is_slab = true;
                                upgradeCellClosuresToSlab(prog, target.factory_cell);
                                changed = true;
                            }
                        } else if (!fcell.is_slab) {
                            spec_site = try ensureFactorySite(prog, f.proto_id, @intCast(pc), target.proto_id, &changed);
                        }
                    }

                    if (target.has_ret) {
                        if (target.max_rets_seen > max_ret_k) max_ret_k = target.max_rets_seen;
                        if (target.min_rets < min_ret_k) min_ret_k = target.min_rets;
                        for (0..target.max_rets_seen) |ri| {
                            var rf = target.ret_facts[ri];
                            if (spec_site) |fs| {
                                rf = try specializeReturnFact(prog, fs, rf, &changed);
                            }
                            if (ri >= target.min_rets) {
                                rf.mask |= nil_mask;
                            }
                            ret_merged[ri] = ret_merged[ri].join(rf);
                        }
                    } else {
                        all_targets_have_ret = false;
                    }
                }

                if (!any_target) {
                    f.can_fault = true;
                    min_ret_k = 0;
                    max_ret_k = 0;
                    all_targets_have_ret = true;
                }
                if (min_ret_k == max_rets) min_ret_k = 0;

                f.call_rets_count[pc] = max_ret_k;

                if (ins.c == bc.all_results) {
                    last_mult_base = ins.a;
                    last_mult_count = max_ret_k;
                    last_mult_min = min_ret_k;
                    last_mult_ready = all_targets_have_ret;
                    for (0..max_ret_k) |ri| {
                        var rf = ret_merged[ri];
                        if (all_targets_have_ret and ri >= min_ret_k) rf.mask |= nil_mask;
                        last_mult_facts[ri] = rf;
                    }
                } else {
                    last_mult_base = null;
                    last_mult_ready = false;
                    for (0..ins.c) |ri| {
                        if (ri < max_ret_k) {
                            var rf = ret_merged[ri];
                            if (all_targets_have_ret and ri >= min_ret_k) rf.mask |= nil_mask;
                            if (!rf.isBottom()) {
                                setReg(prog, f, pc, ins.a + @as(u16, @intCast(ri)), rf, &changed);
                            }
                        } else if (all_targets_have_ret) {
                            setReg(prog, f, pc, ins.a + @as(u16, @intCast(ri)), .{ .mask = nil_mask }, &changed);
                        }
                    }
                }
            },
            .ret => {
                if (f.proto_id == 0) continue;
                var nret_min: u8 = 0;
                var nret_max: u8 = 0;
                if (ins.b == bc.all_results) {
                    const mb = last_mult_base orelse return error.Outside;
                    if (mb < ins.a) return error.Outside;
                    if (!last_mult_ready) {
                        last_mult_base = null;
                        last_mult_ready = false;
                        continue;
                    }
                    const prefix: u8 = @intCast(mb - ins.a);
                    if (@as(usize, prefix) + last_mult_count > max_rets) return error.Outside;
                    for (0..prefix) |k| {
                        const rf = f.readFact(pc, ins.a + @as(u16, @intCast(k)));
                        if (!rf.isBottom()) setFact(&f.ret_facts[k], rf, &changed);
                    }
                    for (0..last_mult_count) |k| {
                        if (!last_mult_facts[k].isBottom()) setFact(&f.ret_facts[prefix + k], last_mult_facts[k], &changed);
                    }
                    nret_min = prefix + last_mult_min;
                    nret_max = prefix + last_mult_count;
                } else {
                    if (ins.b > max_rets) return error.Outside;
                    nret_min = @intCast(ins.b);
                    nret_max = nret_min;
                    for (0..nret_max) |k| {
                        const rf = f.readFact(pc, ins.a + @as(u16, @intCast(k)));
                        if (rf.special != .none) return error.Outside;
                        if (!rf.isBottom()) {
                            if (rf.isTableOnly() and (prog.tables[rf.obj_id].kind == .record or prog.tables[rf.obj_id].kind == .slot_tuple)) {
                                const ts = &prog.tables[rf.obj_id];
                                if (!canSpecializeFactoryRecord(prog, f, ts)) {
                                    if (!ts.escapes) {
                                        ts.escapes = true;
                                        changed = true;
                                    }
                                    // If this factory returns a record or tuple holding its own closures,
                                    // use a slab cell so each returned object carries distinct `(tag, env_ptr)` handles!
                                    if (f.factory_cell != no_cell and !prog.cells[f.factory_cell].is_slab) {
                                        var has_cl = (ts.kind == .slot_tuple and (ts.elem_fact.mask & closure_mask) != 0);
                                        if (ts.kind == .record) {
                                            for (ts.fields[0..ts.field_count]) |fld| {
                                                if ((fld.fact.mask & closure_mask) != 0) {
                                                    has_cl = true;
                                                    break;
                                                }
                                            }
                                        }
                                        if (has_cl) {
                                            prog.cells[f.factory_cell].is_slab = true;
                                            upgradeCellClosuresToSlab(prog, f.factory_cell);
                                            changed = true;
                                        }
                                    }
                                }
                            }
                            setFact(&f.ret_facts[k], rf, &changed);
                        }
                    }
                }
                if (!f.has_ret) {
                    f.has_ret = true;
                    f.min_rets = nret_min;
                    f.max_rets_seen = nret_max;
                    changed = true;
                } else {
                    if (nret_min < f.min_rets) {
                        f.min_rets = nret_min;
                        changed = true;
                    }
                    if (nret_max > f.max_rets_seen) {
                        f.max_rets_seen = nret_max;
                        changed = true;
                    }
                }
                last_mult_base = null;
                last_mult_ready = false;
            },
            else => return error.Outside,
        }
    }

    return changed;
}

fn setReg(prog: *Program, f: *FnPlan, pc: usize, reg: u16, v: Fact, changed: *bool) void {
    const w = f.webs.writeOf(f.meta.proto, pc, reg);
    if (w != webs_mod.no_web) {
        setFact(&f.web_facts[w], v, changed);
        if (f.web_cell[w]) |rc| {
            setFact(&prog.cells[rc.cell_id].fields[rc.field_idx].fact, v, changed);
        }
    }
}

fn recordArrayWrite(f: *FnPlan, ts: *TableSite, pc: u32, idx_reg: u16, cur_loop: u16) void {
    if (ts.write_count == 0) {
        ts.write_count = 1;
        ts.only_write_pc = pc;
        ts.only_write_proto = f.proto_id;
        ts.only_write_loop = cur_loop;
        if (cur_loop != cfg.none_loop) {
            const lp = f.meta.loops[cur_loop];
            if (lp.kind == .for_num and idx_reg == lp.for_base + 3) {
                ts.only_write_exact_idx_is_loopvar = true;
            }
        }
    } else if (ts.only_write_proto != f.proto_id or ts.only_write_pc != pc) {
        ts.write_count = 2;
    }
}

fn upgradeCellClosuresToSlab(prog: *Program, cell_id: u16) void {
    for (prog.closures[0..prog.closure_count]) |*cl| {
        if (cl.cell_id == cell_id) {
            cl.env_kind = .slab_cell;
        }
    }
}

fn ensureFactorySite(
    prog: *Program,
    caller_proto: u16,
    call_pc: u32,
    factory_proto: u16,
    changed: *bool,
) Error!*FactoryCallSite {
    if (prog.findFactorySite(caller_proto, call_pc)) |fs| return fs;
    if (prog.factory_site_count >= prog.factory_sites.len) return error.Outside;
    const idx = prog.factory_site_count;
    prog.factory_site_count += 1;
    prog.factory_sites[idx] = .{
        .caller_proto = caller_proto,
        .call_pc = call_pc,
        .factory_proto = factory_proto,
        .static_off = @intCast(idx + 1), // placeholder non-zero ID; assigned real frame offset in finalizeLayouts
    };
    prog.fns[factory_proto].factory_call_sites += 1;
    changed.* = true;
    return &prog.factory_sites[idx];
}

fn webIsOnlyGetField(f: *const FnPlan, def_pc: usize, def_reg: u16, depth: u8) bool {
    if (depth > 4) return false;
    const p = f.meta.proto;
    const w = f.webs.writeOf(p, def_pc, def_reg);
    if (w == webs_mod.no_web) return false;
    if (f.web_cell[w] != null or f.main_web_captured[w]) return false;
    for (p.code, 0..) |ins, pc| {
        if (!p.dom.reachable(@intCast(pc))) continue;
        if (pc != def_pc) {
            // Reject any second write to the same web.
            const wr: ?u16 = switch (ins.op) {
                .load_nil, .load_bool, .load_int, .load_const, .move, .get_global, .new_table, .get_field, .get_index, .get_index2, .len, .closure, .get_upval, .neg, .not, .bnot, .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => ins.a,
                else => null,
            };
            if (wr) |r| {
                if (f.webs.writeOf(p, pc, r) == w) return false;
            }
            if (ins.op == .call and ins.c != bc.all_results) {
                for (0..ins.c) |k| {
                    if (f.webs.writeOf(p, pc, ins.a + @as(u16, @intCast(k))) == w) return false;
                }
            }
        }
        // Check every register read/capture of `w`: ONLY `get_field` base `ins.b` (or simple `move` forwarding to get_field-only web) is permitted!
        for (0..p.num_registers) |r| {
            if (f.webs.readOf(pc, @intCast(r)) != w) continue;
            if (webs_mod.closureCapturesReg(p, ins, @intCast(r))) return false;
            if (!webs_mod.insReadsReg(ins, @intCast(r))) continue;
            if (ins.op == .get_field and ins.b == r) continue;
            if (ins.op == .move and ins.b == r and !isTruthyOrDefaultMove(p, pc)) {
                if (webIsOnlyGetField(f, pc, ins.a, depth + 1)) continue;
            }
            return false;
        }
    }
    return true;
}

fn canSpecializeFactoryRecord(prog: *const Program, f: *const FnPlan, ts: *const TableSite) bool {
    if (f.factory_cell == no_cell or prog.cells[f.factory_cell].is_slab) return false;
    if (ts.kind != .record or ts.owner_proto != f.proto_id or ts.escapes or ts.field_count == 0) return false;
    for (ts.fields[0..ts.field_count]) |fld| {
        if (fld.fact.isBottom()) continue;
        const cid = fld.fact.singleClosure() orelse return false;
        const cl = prog.closures[cid];
        if (cl.env_kind != .static_cell or cl.cell_id != f.factory_cell or cl.static_off != 0) return false;
    }
    // Verify EVERY call site targeting `f` is a non-loop `ins.c == 1` call in `main` whose result web is get_field-only!
    var any_site = false;
    for (prog.fns) |caller| {
        if (!caller.reachable) continue;
        const cp = caller.meta.proto;
        for (cp.code, 0..) |ins, cpc| {
            if (!cp.dom.reachable(@intCast(cpc)) or ins.op != .call) continue;
            const cf = caller.readFact(cpc, ins.a);
            if (cf.special != .none) continue;
            var cm = cf.closures;
            var targets_f = false;
            while (cm != 0) {
                const cid: u8 = @intCast(@ctz(cm));
                cm &= cm - 1;
                if (prog.closures[cid].proto_id == f.proto_id) targets_f = true;
            }
            if (!targets_f) continue;
            if (caller.proto_id != 0 or caller.meta.enclosing_loop[cpc] != cfg.none_loop) return false;
            if (ins.c != 1 or cf.singleClosure() == null) return false;
            if (!webIsOnlyGetField(&caller, cpc, ins.a, 0)) return false;
            any_site = true;
        }
    }
    return any_site;
}

fn getOrCreateSpecRecord(
    prog: *Program,
    fs: *FactoryCallSite,
    base_tid: u16,
    changed: *bool,
) Error!u16 {
    var spec_tid: u16 = no_table;
    for (0..fs.map_tbl_len) |i| {
        if (fs.map_base_tid[i] == base_tid) {
            spec_tid = fs.map_tid[i];
            break;
        }
    }
    if (spec_tid == no_table) {
        if (fs.map_tbl_len >= fs.map_base_tid.len or prog.table_count >= max_tables) return error.Outside;
        spec_tid = prog.table_count;
        prog.table_count += 1;
        prog.tables[spec_tid] = .{
            .id = spec_tid,
            .owner_proto = 0,
            .pc = std.math.maxInt(u32),
            .kind = .record,
            .escapes = false,
        };
        fs.map_base_tid[fs.map_tbl_len] = base_tid;
        fs.map_tid[fs.map_tbl_len] = spec_tid;
        fs.map_tbl_len += 1;
        changed.* = true;
    }
    // Sync all fields of `base_tid` into `spec_tid`, specializing every closure field through `fs`!
    const fcnt = prog.tables[base_tid].field_count;
    for (0..fcnt) |fi| {
        const fname = prog.tables[base_tid].fields[fi].name;
        const bfact = prog.tables[base_tid].fields[fi].fact;
        const sfact = try specializeReturnFact(prog, fs, bfact, changed);
        const dfi = try prog.tables[spec_tid].addField(fname);
        setFact(&prog.tables[spec_tid].fields[dfi].fact, sfact, changed);
    }
    return spec_tid;
}

fn specializeReturnFact(prog: *Program, fs: *FactoryCallSite, rf: Fact, changed: *bool) Error!Fact {
    const fcell_id = prog.fns[fs.factory_proto].factory_cell;
    if (rf.isTableOnly() and !prog.cells[fcell_id].is_slab) {
        const ts = &prog.tables[rf.obj_id];
        if (ts.kind == .record and ts.owner_proto == fs.factory_proto and !ts.escapes) {
            const spec_tid = try getOrCreateSpecRecord(prog, fs, rf.obj_id, changed);
            return .{ .mask = table_mask, .obj_kind = .record, .obj_id = spec_tid };
        }
    }
    if ((rf.mask & closure_mask) == 0) return rf;
    var out = rf;
    out.closures = 0;
    var cm = rf.closures;
    while (cm != 0) {
        const cid: u8 = @intCast(@ctz(cm));
        cm &= cm - 1;
        const base_cl = prog.closures[cid];
        if (base_cl.env_kind == .static_cell and base_cl.cell_id == fcell_id and base_cl.static_off == 0) {
            // Map to specialized ClosureId for this call site's static_off!
            const spec_cid = try getOrCreateSpecClosure(prog, fs, base_cl, changed);
            out.closures |= @as(u64, 1) << @intCast(spec_cid);
        } else {
            out.closures |= @as(u64, 1) << @intCast(cid);
        }
    }
    return out;
}

fn getOrCreateSpecClosure(
    prog: *Program,
    fs: *FactoryCallSite,
    base_cl: ClosureInstance,
    changed: *bool,
) Error!u8 {
    for (0..fs.map_len) |i| {
        if (fs.map_base_cid[i] == base_cl.id) return fs.map_cid[i];
    }
    if (fs.map_len >= fs.map_base_cid.len or prog.closure_count >= max_closures) return error.Outside;
    const new_cid = prog.closure_count;
    prog.closure_count += 1;
    prog.closures[new_cid] = .{
        .id = new_cid,
        .proto_id = base_cl.proto_id,
        .creator_proto = base_cl.creator_proto,
        .creator_pc = base_cl.creator_pc,
        .env_kind = .static_cell,
        .cell_id = base_cl.cell_id,
        .static_off = fs.static_off,
    };
    fs.map_base_cid[fs.map_len] = base_cl.id;
    fs.map_cid[fs.map_len] = new_cid;
    fs.map_len += 1;
    changed.* = true;
    return new_cid;
}

fn inferArith(f: *FnPlan, op: bc.OpCode, lhs: Fact, rhs: Fact) Error!Fact {
    if ((lhs.mask & ~num_mask) != 0 or (rhs.mask & ~num_mask) != 0) {
        f.can_fault = true;
    }
    const lnum = lhs.mask & num_mask;
    const rnum = rhs.mask & num_mask;
    if (lnum == 0 or rnum == 0) return .{ .mask = int_mask };

    switch (op) {
        .band, .bor, .bxor, .shl, .shr, .sar => {
            if (lnum != int_mask or rnum != int_mask) f.can_fault = true;
            var out = Fact{ .mask = int_mask };
            if (op == .band) {
                if ((lhs.exact != null and lhs.exact.? >= 0) or (rhs.exact != null and rhs.exact.? >= 0) or lhs.non_neg or rhs.non_neg) {
                    out.non_neg = true;
                }
            } else if (op == .shr) {
                if (rhs.exact != null and rhs.exact.? >= 1) {
                    out.non_neg = true;
                }
            } else if (op == .sar) {
                if (lhs.non_neg and rhs.exact != null and rhs.exact.? >= 0 and rhs.exact.? < 64) {
                    out.non_neg = true;
                }
            }
            if (lhs.exact != null and rhs.exact != null) {
                const a = lhs.exact.?;
                const b = rhs.exact.?;
                const res: ?i64 = switch (op) {
                    .band => a & b,
                    .bor => a | b,
                    .bxor => a ^ b,
                    .shl => if (b >= 0 and b < 64) @as(i64, @bitCast(@as(u64, @bitCast(a)) << @intCast(b))) else null,
                    .shr => if (b >= 0 and b < 64) @as(i64, @bitCast(@as(u64, @bitCast(a)) >> @intCast(b))) else null,
                    .sar => if (b >= 0 and b < 63) (a >> @intCast(b)) else null,
                    else => null,
                };
                if (res) |k| {
                    out.exact = k;
                    out.non_neg = k >= 0;
                    out.pos = k >= 1;
                }
            }
            return out;
        },
        .div => return .{ .mask = float_mask },
        .add, .sub, .mul, .idiv, .mod => {
            if (op == .idiv or op == .mod) {
                if (!rhs.pos and (rhs.exact == null or rhs.exact.? == 0)) f.can_fault = true;
            }
            const mask: u8 = if (lnum == int_mask and rnum == int_mask)
                int_mask
            else if (lnum == float_mask or rnum == float_mask)
                float_mask
            else
                num_mask;
            var out = Fact{ .mask = mask };
            if (mask == int_mask) {
                if (op == .mod and rhs.pos) out.non_neg = true;
                if (op == .add and lhs.non_neg and rhs.pos) {
                    out.non_neg = true;
                    out.pos = true;
                } else if (op == .add and lhs.pos and rhs.non_neg) {
                    out.non_neg = true;
                    out.pos = true;
                }
                if (lhs.exact != null and rhs.exact != null) {
                    const a = lhs.exact.?;
                    const b = rhs.exact.?;
                    const res: ?i64 = switch (op) {
                        .add => a +% b,
                        .sub => a -% b,
                        .mul => a *% b,
                        else => null,
                    };
                    if (res) |k| {
                        out.exact = k;
                        out.non_neg = k >= 0;
                        out.pos = k >= 1;
                    }
                }
            }
            return out;
        },
        else => return error.Outside,
    }
}

fn dominatesAllLoopExits(meta: *const cfg.ProtoMeta, lp: cfg.LoopSpan, target_pc: u32) bool {
    const p = meta.proto;
    if (!p.dom.dominates(target_pc, lp.end_pc)) return false;
    if (!lp.has_early_exit) return true;
    var pc: u32 = lp.header_pc + 1;
    while (pc < lp.end_pc) : (pc += 1) {
        if (!p.dom.reachable(pc)) continue;
        const ins = p.code[pc];
        if (ins.op == .ret) {
            if (!p.dom.dominates(target_pc, pc)) return false;
        } else switch (ins.op) {
            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                const tgt: u32 = @intCast(cfg.jumpTarget(ins, pc));
                if (tgt < lp.header_pc or tgt > lp.end_pc) {
                    if (!p.dom.dominates(target_pc, pc)) return false;
                }
            },
            else => {},
        }
    }
    return true;
}

fn hasAllResultsCall(f: *const FnPlan) bool {
    for (f.meta.proto.code, 0..) |ins, pc| {
        if (ins.op == .call and ins.c == bc.all_results and f.meta.proto.dom.reachable(@intCast(pc))) {
            return true;
        }
    }
    return false;
}

/// Post-convergence pass: propagate per-instance immutable constant `i64` values
/// into non-loop `FactoryCallSite` static cells (e.g. constant divisors/multipliers/masks
/// captured by independent factory instances) so inlined closures can constant-fold
/// and strength-reduce `%`, `//`, shifts, and masks without hardware `idiv`.
fn detectImmutableFactoryConsts(prog: *Program) void {
    // 1. Mark any cell field written by a reachable `set_upval` as mutated.
    for (prog.fns) |*f| {
        if (!f.reachable) continue;
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op != .set_upval) continue;
            switch (f.upvals[ins.b]) {
                .cell_field => |cf| prog.cells[cf.cell_id].fields[cf.field_idx].mutated = true,
                .parent_cell_field => |pcf| prog.cells[pcf.cell_id].fields[pcf.field_idx].mutated = true,
                else => {},
            }
        }
    }
    // 2. For each non-loop static FactoryCallSite, populate `const_i64` for immutable cell fields.
    for (prog.factory_sites[0..prog.factory_site_count]) |*fs| {
        const fp = &prog.fns[fs.factory_proto];
        const fcid = fp.factory_cell;
        if (fcid == no_cell) continue;
        const cell = &prog.cells[fcid];
        if (cell.is_slab) continue;
        const fproto = fp.meta.proto;
        const caller = &prog.fns[fs.caller_proto];
        const caller_ok = (fs.caller_proto == 0 and caller.meta.enclosing_loop[fs.call_pc] == cfg.none_loop);
        const call_ins = caller.meta.proto.code[fs.call_pc];
        const fixed_nargs: ?u16 = if (call_ins.b != bc.all_results) call_ins.b else null;

        for (0..cell.field_count) |fi| {
            const fld = cell.fields[fi];
            if (fld.mutated) continue;
            if ((fld.fact.mask & int_mask) == 0) continue;
            const w = fld.owner_web;

            // Check if `w` is a parameter web of `fp`.
            var param_idx: ?u16 = null;
            for (0..fproto.num_params) |pi| {
                if (fp.webs.param_web[pi] == w) {
                    param_idx = @intCast(pi);
                    break;
                }
            }
            // Count reachable writes to `w` inside `fp`.
            const w_reg = fp.webs.web_reg[w];
            var write_count: u32 = 0;
            var only_wpc: usize = 0;
            for (fproto.code, 0..) |wins, wpc| {
                if (!fproto.dom.reachable(@intCast(wpc))) continue;
                const may_write = webs_mod.insWritesReg(wins, w_reg) or
                    (wins.op == .call and w_reg >= wins.a) or
                    ((wins.op == .for_prep or wins.op == .for_loop) and w_reg >= wins.a and w_reg <= wins.a + 3);
                if (may_write and fp.webs.writeOf(fproto, wpc, w_reg) == w) {
                    write_count += 1;
                    only_wpc = wpc;
                }
            }
            if (param_idx) |pi| {
                if (write_count == 0 and caller_ok and fixed_nargs != null and pi < fixed_nargs.?) {
                    if (caller.readFact(fs.call_pc, call_ins.a + 1 + pi).exact) |kv| {
                        fs.const_i64[fi] = kv;
                    }
                }
            } else if (write_count == 1) {
                const wins = fproto.code[only_wpc];
                if (wins.op == .load_int) {
                    fs.const_i64[fi] = wins.aux;
                } else if (wins.op == .load_const) {
                    const cv = fproto.constants[wins.b];
                    if (cv.isInt()) fs.const_i64[fi] = cv.asInt();
                } else if (wins.op == .move and caller_ok and fixed_nargs != null) {
                    const sw = fp.webs.readOf(only_wpc, wins.b);
                    var sp_idx: ?u16 = null;
                    for (0..fproto.num_params) |pi| {
                        if (fp.webs.param_web[pi] == sw) {
                            sp_idx = @intCast(pi);
                            break;
                        }
                    }
                    if (sp_idx) |pi| {
                        // Ensure parameter web `sw` is never overwritten in `fp`.
                        const sw_reg = fp.webs.web_reg[sw];
                        var sw_writes: u32 = 0;
                        for (fproto.code, 0..) |sins, spc| {
                            if (!fproto.dom.reachable(@intCast(spc))) continue;
                            const may_write = webs_mod.insWritesReg(sins, sw_reg) or
                                (sins.op == .call and sw_reg >= sins.a) or
                                ((sins.op == .for_prep or sins.op == .for_loop) and sw_reg >= sins.a and sw_reg <= sins.a + 3);
                            if (may_write and fp.webs.writeOf(fproto, spc, sw_reg) == sw) {
                                sw_writes += 1;
                            }
                        }
                        if (sw_writes == 0 and pi < fixed_nargs.?) {
                            if (caller.readFact(fs.call_pc, call_ins.a + 1 + pi).exact) |kv| {
                                fs.const_i64[fi] = kv;
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Phase 3: Finalize table classifications, direct-slab closure arrays, and pre-reserve loops.
fn finalizeTables(prog: *Program) Error!void {
    for (prog.tables[0..prog.table_count]) |*ts| {
        if (ts.kind == .none) {
            ts.kind = .record;
        }
        if (ts.kind == .closure_array) {
            // Check direct-indexed zero-storage slab eligibility!
            if (ts.owner_proto == 0 and
                ts.write_count == 1 and
                ts.only_write_proto == 0 and
                ts.only_write_loop != cfg.none_loop and
                ts.only_write_exact_idx_is_loopvar)
            {
                const main_fn = &prog.fns[0];
                const lp = main_fn.meta.loops[ts.only_write_loop];
                const slab_id = main_fn.loop_cell[ts.only_write_loop];
                if (lp.kind == .for_num and
                    slab_id != no_cell and
                    dominatesAllLoopExits(&main_fn.meta, lp, ts.only_write_pc))
                {
                    const init_f = main_fn.readFact(lp.header_pc, lp.for_base);
                    const step_f = main_fn.readFact(lp.header_pc, lp.for_base + 2);
                    if (init_f.exact != null and init_f.exact.? == 1 and
                        step_f.exact != null and step_f.exact.? == 1)
                    {
                        if (ts.elem_fact.singleClosure()) |sc| {
                            if (prog.closures[sc].env_kind == .slab_cell and prog.closures[sc].cell_id == slab_id) {
                                ts.direct_slab = slab_id;
                                ts.direct_closure = sc;
                                ts.direct_loop = ts.only_write_loop;
                                prog.cells[slab_id].pre_reserve = true;
                                prog.uses_arrays = true;
                                continue;
                            }
                        }
                    }
                }
            }
            // Explicit closure array: check pre-reserve eligibility.
            prog.uses_arrays = true;
            if (ts.owner_proto == 0 and ts.write_count == 1 and ts.only_write_proto == 0 and
                ts.only_write_loop != cfg.none_loop and ts.only_write_exact_idx_is_loopvar)
            {
                const main_fn = &prog.fns[0];
                const lp = main_fn.meta.loops[ts.only_write_loop];
                const init_f = main_fn.readFact(lp.header_pc, lp.for_base);
                const step_f = main_fn.readFact(lp.header_pc, lp.for_base + 2);
                if (lp.kind == .for_num and !lp.has_early_exit and
                    init_f.exact != null and init_f.exact.? == 1 and
                    step_f.exact != null and step_f.exact.? == 1)
                {
                    ts.pre_reserve_loop = ts.only_write_loop;
                }
            }
        } else if (ts.kind == .prim_array or ts.kind == .record_array) {
            if (ts.kind == .record_array and (ts.owner_proto != 0 or ts.elem_rec_id == no_table)) return error.Outside;
            prog.uses_arrays = true;
            if (ts.owner_proto == 0 and ts.write_count == 1 and ts.only_write_proto == 0 and
                ts.only_write_loop != cfg.none_loop and ts.only_write_exact_idx_is_loopvar)
            {
                const main_fn = &prog.fns[0];
                const lp = main_fn.meta.loops[ts.only_write_loop];
                const init_f = main_fn.readFact(lp.header_pc, lp.for_base);
                const step_f = main_fn.readFact(lp.header_pc, lp.for_base + 2);
                if (lp.kind == .for_num and !lp.has_early_exit and
                    init_f.exact != null and init_f.exact.? == 1 and
                    step_f.exact != null and step_f.exact.? == 1)
                {
                    ts.pre_reserve_loop = ts.only_write_loop;
                }
            }
        }
    }

    // Also mark loop CellSlabs as `pre_reserve` when their loop is a clean `for i = 1, m` (step 1, no early exit).
    for (prog.cells[0..prog.cell_count]) |*cell| {
        if (cell.is_slab) prog.uses_arrays = true;
        if (cell.is_slab and cell.owner_proto == 0 and cell.loop_idx != cfg.none_loop) {
            const main_fn = &prog.fns[0];
            const lp = main_fn.meta.loops[cell.loop_idx];
            const init_f = main_fn.readFact(lp.header_pc, lp.for_base);
            const step_f = main_fn.readFact(lp.header_pc, lp.for_base + 2);
            if (lp.kind == .for_num and !lp.has_early_exit and
                init_f.exact != null and init_f.exact.? == 1 and
                step_f.exact != null and step_f.exact.? == 1)
            {
                cell.pre_reserve = true;
            }
        }
    }
}

/// Phase 4: Detect direct self-tail recursion and mutually tail-recursive SCCs.
fn detectTailSccs(prog: *Program) Error!void {
    const n = prog.fns.len;
    // Build adjacency matrix `tail_adj[u][v]`: u has a tail call targeting v.
    var adj: [cfg.max_protos]u64 = @splat(0);
    for (prog.fns) |f| {
        if (!f.reachable or f.proto_id == 0) continue;
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!f.is_tail_call[pc]) continue;
            const callee = f.readFact(pc, ins.a);
            if (callee.special != .none) continue;
            var cm = callee.closures;
            while (cm != 0) {
                const cid: u8 = @intCast(@ctz(cm));
                cm &= cm - 1;
                const tid = prog.closures[cid].proto_id;
                if (tid != 0) adj[f.proto_id] |= @as(u64, 1) << @intCast(tid);
            }
        }
    }
    // Floyd-Warshall transitive closure over tail-call edges.
    var reach = adj;
    for (0..n) |k| {
        for (0..n) |i| {
            if ((reach[i] & (@as(u64, 1) << @intCast(k))) != 0) {
                reach[i] |= reach[k];
            }
        }
    }
    // Group mutually reachable functions (plus self-tail-recursive functions!) into SCCs.
    for (1..n) |i| {
        if (prog.fns[i].scc_id != no_scc) continue;
        if ((reach[i] & (@as(u64, 1) << @intCast(i))) == 0) continue;
        const sid = prog.scc_count;
        prog.scc_count += 1;
        for (1..n) |j| {
            if ((reach[i] & (@as(u64, 1) << @intCast(j))) != 0 and
                (reach[j] & (@as(u64, 1) << @intCast(i))) != 0)
            {
                prog.fns[j].scc_id = sid;
            }
        }
    }
}

/// Phase 5: Detect loop-invariant positive integer modulo (`u % m`) for exact reciprocal hoisting.
fn detectRecips(prog: *Program) Error!void {
    for (prog.fns) |f| {
        if (!f.reachable) continue;
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op != .mod) continue;
            const li = f.meta.enclosing_loop[pc];
            if (li == cfg.none_loop) continue;
            const lf = f.readFact(pc, ins.b);
            const rf = f.readFact(pc, ins.c);
            if (!lf.isPureInt() or !lf.non_neg) continue;
            if ((rf.mask & int_mask) == 0 or rf.exact != null) continue; // constant divisors use simple idiv/mask
            // Check divisor `ins.c` is loop-invariant in loop `li` (not written inside `[header..end]`).
            const lp = f.meta.loops[li];
            if (regWrittenInRange(p, ins.c, lp.header_pc, lp.end_pc)) continue;
            // Also check divisor is proven > 0 (e.g. `if m > 0 then ...` or loop bound `for i = 1, m`).
            if (prog.recip_count >= max_recips) continue;
            prog.recips[prog.recip_count] = .{
                .proto_id = f.proto_id,
                .loop_idx = li,
                .mod_pc = @intCast(pc),
                .divisor_reg = ins.c,
            };
            prog.recip_count += 1;
        }
    }
}

pub fn regWrittenInRange(p: *const bc.Proto, reg: u16, start: u32, end: u32) bool {
    var pc: usize = start;
    while (pc <= end) : (pc += 1) {
        const ins = p.code[pc];
        switch (ins.op) {
            .load_nil, .load_bool, .load_int, .load_const, .move, .get_global, .new_table, .get_field, .get_index, .get_index2, .len, .closure, .get_upval, .neg, .not, .bnot, .add, .sub, .mul, .div, .idiv, .mod, .band, .bor, .bxor, .shl, .shr, .sar, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                if (ins.a == reg) return true;
            },
            .for_prep => {
                if (reg >= ins.a and reg <= ins.a + 3) return true;
            },
            .call => {
                if (ins.c == bc.all_results) {
                    if (reg >= ins.a) return true;
                } else {
                    if (reg >= ins.a and reg < ins.a + ins.c) return true;
                }
            },
            else => {},
        }
    }
    return false;
}

fn regMaxSlotBytes(f: *const FnPlan, r: u16) i32 {
    var sz: i32 = 0;
    for (0..f.webs.num_webs) |w| {
        if (f.webs.web_reg[w] == r) {
            const ws: i32 = f.web_reps[w].byteSize();
            if (ws > sz) sz = ws;
        }
    }
    // Hidden numeric `for` control registers `(base..base+2)` always store normalized 8-byte values.
    for (f.meta.loops) |lp| {
        if (lp.kind == .for_num and r >= lp.for_base and r <= lp.for_base + 2) {
            if (sz < 8) sz = 8;
        }
    }
    // `call a, b, all_results` spills forwarded returns into `a..a+k-1` even if not part of a normal web.
    for (f.meta.proto.code, 0..) |ins, pc| {
        if (ins.op == .call and ins.c == bc.all_results and f.meta.proto.dom.reachable(@intCast(pc))) {
            const cnt: u16 = @max(@as(u16, 1), f.call_rets_count[pc]);
            if (r >= ins.a and r < ins.a + cnt) {
                if (sz < 16) sz = 16;
            }
        }
    }
    return sz;
}

/// Phase 6: Assign concrete `Rep`s, CaptureCell layouts, TableSite layouts, and stack frame offsets.
fn verifyClosureIdentity(prog: *const Program) Error!void {
    for (prog.fns) |*f| {
        if (!f.reachable) continue;
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op != .eq and ins.op != .ne and ins.op != .jeq) continue;
            const lf = f.readFact(@intCast(pc), ins.b);
            const rf = f.readFact(@intCast(pc), ins.c);
            if ((lf.mask & closure_mask) == 0 or (rf.mask & closure_mask) == 0) continue;
            var cm = lf.closures | rf.closures;
            while (cm != 0) {
                const cid: u8 = @intCast(@ctz(cm));
                cm &= cm - 1;
                const cl = prog.closures[cid];
                switch (cl.env_kind) {
                    .slab_cell => {},
                    .static_cell => if (cl.static_off == 0) return error.Outside,
                    .none => {
                        if (cl.creator_proto != 0 or prog.fns[0].meta.enclosing_loop[cl.creator_pc] != cfg.none_loop) {
                            return error.Outside;
                        }
                    },
                }
            }
        }
    }
}

fn finalizeLayouts(prog: *Program) Error!void {
    // 1. Record TableSite field reps & byte sizes first (so `is_zero_record` is exact before cell/fn reps!).
    for (prog.tables[0..prog.table_count]) |*ts| {
        if (ts.kind != .record) continue;
        var off: u16 = 0;
        for (ts.fields[0..ts.field_count]) |*fld| {
            fld.rep = prog.repOf(fld.fact);
            fld.offset = off;
            off += fld.rep.byteSize();
        }
        ts.rec_bytes = (off + 7) & ~@as(u16, 7);
        if (!ts.escapes and ts.rec_bytes == 0) {
            ts.is_zero_record = true;
        }
    }

    // 2. CaptureCell field reps & AoS stride.
    for (prog.cells[0..prog.cell_count]) |*cell| {
        var off: u16 = if (cell.has_parent_env) 8 else 0;
        for (cell.fields[0..cell.field_count]) |*fld| {
            fld.rep = prog.repOf(fld.fact);
            const sz = fld.rep.byteSize();
            fld.offset = off;
            off += sz;
        }
        cell.stride = (off + 7) & ~@as(u16, 7);
    }

    // 2b. Remaining TableSite element reps & strides.
    for (prog.tables[0..prog.table_count]) |*ts| {
        switch (ts.kind) {
            .record => {},
            .slot_tuple => {
                ts.elem_rep = prog.repOf(ts.elem_fact);
                ts.elem_stride = @max(@as(u16, 8), ts.elem_rep.byteSize());
            },
            .closure_array => {
                ts.elem_rep = prog.repOf(ts.elem_fact);
                ts.elem_stride = if (ts.direct_slab != no_cell) 0 else @max(@as(u16, 8), ts.elem_rep.byteSize());
            },
            .prim_array => {
                ts.elem_rep = prog.repOf(ts.elem_fact);
                ts.elem_stride = switch (ts.elem_rep) {
                    .boolean => 1,
                    .int, .float => 8,
                    .zero => 0,
                    else => 16,
                };
            },
            .record_array => {},
            .none => {},
        }
    }
    // Second pass for `.record_array`: stride = canonical element `.record` `rec_bytes` (>= 8).
    for (prog.tables[0..prog.table_count]) |*ts| {
        if (ts.kind == .record_array) {
            ts.elem_stride = @max(@as(u16, 8), prog.tables[ts.elem_rec_id].rec_bytes);
        }
    }

    // 3. Assign parameter, return, and register Reps for every reachable function.
    for (prog.fns) |*f| {
        if (!f.reachable) continue;
        for (0..f.meta.proto.num_params) |i| {
            f.param_reps[i] = prog.repOf(f.param_facts[i]);
        }
        for (0..f.max_rets_seen) |i| {
            f.ret_reps[i] = prog.repOf(f.ret_facts[i]);
        }
        for (0..f.webs.num_webs) |w| {
            f.web_reps[w] = prog.repOf(f.web_facts[w]);
        }
    }

    // 4. Layout `main`'s stack frame (relative to `rbp`, negative offsets, growing downward).
    //    `main` holds:
    //    - All its own register slots
    //    - Static cells for non-loop factory call sites (`factory_sites`)
    //    - 48-byte `ArrayDesc`s for all `CellSlab`s and explicit `closure_array`/`prim_array`s
    //    - Optional 32 KiB stack scratch buffers (at most 2, so total stack stays <= ~72 KiB, or 1 if >1 slab!)
    //      Wait: keep total main stack scratch <= 32 KiB so stack stays well inside 64 KiB budget!
    //    - Non-escaping records & slot_tuples owned by main
    //    - Reciprocal slots owned by main
    //    - 64-byte extra return spill area
    var main_cursor: i32 = 0;
    const allocMain = struct {
        fn take(cur: *i32, bytes: i32) i32 {
            const aligned = (bytes + 7) & ~@as(i32, 7);
            cur.* += aligned;
            return -cur.*;
        }
    }.take;

    // Return spill area (8 slots = 64 bytes)
    prog.ret_spill_off = allocMain(&main_cursor, 64);

    // Main's register slots
    {
        const mf = &prog.fns[0];
        for (0..mf.meta.proto.num_registers) |r| {
            const sz: i32 = regMaxSlotBytes(mf, @intCast(r));
            if (sz > 0) mf.reg_offs[r] = allocMain(&main_cursor, sz);
        }
        // Assign per-web offsets: share `reg_offs[r]` for the primary rep; split distinct int/float reps!
        for (0..mf.meta.proto.num_registers) |r| {
            var rep_off: [8]i32 = @splat(0);
            var primary: ?Rep = null;
            for (0..mf.webs.num_webs) |w| {
                if (mf.webs.web_reg[w] != r) continue;
                const rep = mf.web_reps[w];
                if (rep == .zero) continue;
                if (primary == null) {
                    primary = rep;
                    rep_off[@backingInt(rep)] = mf.reg_offs[r];
                } else if (rep_off[@backingInt(rep)] == 0) {
                    rep_off[@backingInt(rep)] = allocMain(&main_cursor, rep.byteSize());
                }
                mf.web_offs[w] = rep_off[@backingInt(rep)];
            }
        }
        for (0..mf.webs.num_webs) |w| {
            if (mf.main_web_captured[w] and mf.web_cell[w] == null) {
                const sz: i32 = mf.web_reps[w].byteSize();
                if (sz > 0) mf.main_web_off[w] = allocMain(&main_cursor, sz);
            }
        }
        for (0..mf.meta.loops.len) |li| {
            if (mf.loop_cell[li] != no_cell) {
                mf.loop_cell_ptr_off[li] = allocMain(&main_cursor, 8);
            }
        }
        // Allocate dedicated non-overlapping slots for statically fixed-arity `all_results` calls!
        for (mf.meta.proto.code, 0..) |ins, pc| {
            if (!mf.meta.proto.dom.reachable(@intCast(pc)) or ins.op != .call or ins.c != bc.all_results or mf.is_tail_call[pc]) continue;
            const cf = mf.readFact(pc, ins.a);
            if (cf.special != .none or cf.closures == 0) continue;
            var fixed_k: ?u8 = null;
            var first_reps: [max_rets]Rep = @splat(.zero);
            var ok = true;
            var cm = cf.closures;
            while (cm != 0) {
                const cid: u8 = @intCast(@ctz(cm));
                cm &= cm - 1;
                const t = &prog.fns[prog.closures[cid].proto_id];
                if (t.fixed_rets) |fr| {
                    if (fixed_k == null) {
                        fixed_k = fr;
                        first_reps = t.ret_reps;
                    } else if (fixed_k.? != fr) {
                        ok = false;
                    } else {
                        for (0..fr) |ri| {
                            if (t.ret_reps[ri] != first_reps[ri]) ok = false;
                        }
                    }
                } else {
                    ok = false;
                }
            }
            if (ok and fixed_k != null and fixed_k.? > 0) {
                mf.call_mult_is_fixed[pc] = true;
                mf.call_rets_count[pc] = fixed_k.?;
                mf.call_mult_off[pc] = allocMain(&main_cursor, @as(i32, fixed_k.?) * 16);
            }
        }
        if (hasAllResultsCall(mf)) {
            mf.multret_off = allocMain(&main_cursor, @as(i32, max_rets) * 16 + 8);
        }
    }

    // Non-loop factory call-site static cells (in main frame)
    for (prog.factory_sites[0..prog.factory_site_count]) |*fs| {
        const fcell_id = prog.fns[fs.factory_proto].factory_cell;
        const stride: i32 = @max(@as(i32, 8), prog.cells[fcell_id].stride);
        const placeholder = fs.static_off;
        const real_off = allocMain(&main_cursor, stride);
        fs.static_off = real_off;
        // Patch specialized ClosureInstances carrying `placeholder` to `real_off`!
        for (prog.closures[0..prog.closure_count]) |*cl| {
            if (cl.env_kind == .static_cell and cl.cell_id == fcell_id and cl.static_off == placeholder) {
                cl.static_off = real_off;
            }
        }
    }

    // CellSlabs: 48-byte ArrayDesc in main frame + bounded stack scratch (total <= 32 KiB across program!)
    var stack_scratch_budget: i32 = 32768;
    for (prog.cells[0..prog.cell_count]) |*cell| {
        if (!cell.is_slab) continue;
        cell.main_off = allocMain(&main_cursor, 48);
        if (stack_scratch_budget >= 32768) {
            // Reserve 32 KiB 16-byte-aligned stack scratch for the primary slab!
            main_cursor = (main_cursor + 15) & ~@as(i32, 15);
            cell.stack_off = allocMain(&main_cursor, 32768);
            stack_scratch_budget -= 32768;
        }
    }

    // Tables: ArrayDescs, slot_tuples, and records owned by main.
    for (prog.tables[0..prog.table_count]) |*ts| {
        switch (ts.kind) {
            .closure_array => {
                if (ts.direct_slab == no_cell) {
                    ts.slot_off = allocMain(&main_cursor, 48);
                    if (stack_scratch_budget >= 32768) {
                        main_cursor = (main_cursor + 15) & ~@as(i32, 15);
                        ts.stack_off = allocMain(&main_cursor, 32768);
                        stack_scratch_budget -= 32768;
                    }
                }
            },
            .prim_array, .record_array => {
                ts.slot_off = allocMain(&main_cursor, 48);
                if (stack_scratch_budget >= 32768) {
                    main_cursor = (main_cursor + 15) & ~@as(i32, 15);
                    ts.stack_off = allocMain(&main_cursor, 32768);
                    stack_scratch_budget -= 32768;
                }
            },
            .slot_tuple => {
                const bytes: u16 = @max(@as(u16, 8), ts.tuple_len * ts.elem_stride);
                if (ts.escapes) {
                    ts.rec_bytes = (bytes + 7) & ~@as(u16, 7);
                    ts.escape_is_slab = true;
                    ts.main_desc_off = allocMain(&main_cursor, 48);
                    prog.uses_arrays = true;
                } else if (ts.owner_proto == 0) {
                    ts.slot_off = allocMain(&main_cursor, bytes);
                }
            },
            .record => {
                if (ts.owner_proto == 0 and !ts.escapes) {
                    const bytes: i32 = @max(@as(i32, 8), ts.rec_bytes);
                    ts.slot_off = allocMain(&main_cursor, bytes);
                } else if (ts.escapes) {
                    // Allocate escaping records from a slab in main frame (0 GC, clean munmap on exit!).
                    ts.escape_is_slab = true;
                    ts.main_desc_off = allocMain(&main_cursor, 48);
                    prog.uses_arrays = true;
                }
            },
            .none => {},
        }
    }

    // Main recips
    for (prog.recips[0..prog.recip_count]) |*rc| {
        if (rc.proto_id == 0) rc.frame_off = allocMain(&main_cursor, 24);
    }

    // Dedicated 24-byte save area for `r13/r14/r15` across `LoopRegCache` loops.
    prog.loop_io_save_off = allocMain(&main_cursor, 24);

    prog.main_frame = (main_cursor + 15) & ~@as(i32, 15);
    prog.fns[0].own_frame_size = prog.main_frame;
    prog.fns[0].frame_size = prog.main_frame;

    // 5. Layout every non-main reachable function's own stack frame.
    for (prog.fns[1..]) |*f| {
        if (!f.reachable) continue;
        var cur: i32 = 0;
        // Reserve 8 bytes for saved `env_ptr` / `out_cell_ptr` if `takes_env or takes_out_cell or factory_cell != no_cell`.
        if (f.takes_env or f.takes_out_cell or f.factory_cell != no_cell) {
            cur += 8; // at [rbp - 8]
        }
        var reg_is_pure_float: [256]bool = @splat(false);
        var has_pure_float = false;
        for (0..f.meta.proto.num_registers) |r| {
            const sz: i32 = regMaxSlotBytes(f, @intCast(r));
            if (sz == 8) {
                var all_f = true;
                var any_w = false;
                for (0..f.webs.num_webs) |w| {
                    if (f.webs.web_reg[w] != r or f.web_reps[w] == .zero) continue;
                    any_w = true;
                    if (f.web_reps[w] != .float) all_f = false;
                }
                if (any_w and all_f) {
                    reg_is_pure_float[r] = true;
                    has_pure_float = true;
                }
            }
            if (sz > 0 and !reg_is_pure_float[r]) {
                cur += (sz + 7) & ~@as(i32, 7);
                f.reg_offs[r] = -cur;
            }
        }
        if (has_pure_float) {
            if (cur < 128) cur = 128;
            for (0..f.meta.proto.num_registers) |r| {
                if (!reg_is_pure_float[r]) continue;
                cur += 8;
                f.reg_offs[r] = -cur;
            }
        }
        for (0..f.meta.proto.num_registers) |r| {
            var rep_off: [8]i32 = @splat(0);
            var primary: ?Rep = null;
            for (0..f.webs.num_webs) |w| {
                if (f.webs.web_reg[w] != r) continue;
                const rep = f.web_reps[w];
                if (rep == .zero) continue;
                if (primary == null) {
                    primary = rep;
                    rep_off[@backingInt(rep)] = f.reg_offs[r];
                } else if (rep_off[@backingInt(rep)] == 0) {
                    const bsz: i32 = (rep.byteSize() + 7) & ~@as(i32, 7);
                    cur += bsz;
                    rep_off[@backingInt(rep)] = -cur;
                }
                f.web_offs[w] = rep_off[@backingInt(rep)];
            }
        }
        for (0..f.meta.loops.len) |li| {
            if (f.loop_cell[li] != no_cell) {
                cur += 8;
                f.loop_cell_ptr_off[li] = -cur;
            }
        }
        for (f.meta.proto.code, 0..) |ins, pc| {
            if (!f.meta.proto.dom.reachable(@intCast(pc)) or ins.op != .call or ins.c != bc.all_results or f.is_tail_call[pc]) continue;
            const cf = f.readFact(pc, ins.a);
            if (cf.special != .none or cf.closures == 0) continue;
            var fixed_k: ?u8 = null;
            var first_reps: [max_rets]Rep = @splat(.zero);
            var ok = true;
            var cm = cf.closures;
            while (cm != 0) {
                const cid: u8 = @intCast(@ctz(cm));
                cm &= cm - 1;
                const t = &prog.fns[prog.closures[cid].proto_id];
                if (t.fixed_rets) |fr| {
                    if (fixed_k == null) {
                        fixed_k = fr;
                        first_reps = t.ret_reps;
                    } else if (fixed_k.? != fr) {
                        ok = false;
                    } else {
                        for (0..fr) |ri| {
                            if (t.ret_reps[ri] != first_reps[ri]) ok = false;
                        }
                    }
                } else {
                    ok = false;
                }
            }
            if (ok and fixed_k != null and fixed_k.? > 0) {
                f.call_mult_is_fixed[pc] = true;
                f.call_rets_count[pc] = fixed_k.?;
                cur += @as(i32, fixed_k.?) * 16;
                f.call_mult_off[pc] = -cur;
            }
        }
        if (hasAllResultsCall(f)) {
            cur += @as(i32, max_rets) * 16 + 8;
            f.multret_off = -cur;
        }
        for (prog.tables[0..prog.table_count]) |*ts| {
            if (ts.owner_proto == f.proto_id and !ts.escapes) {
                if (ts.kind == .record) {
                    const bytes: i32 = @max(@as(i32, 8), ts.rec_bytes);
                    cur += (bytes + 7) & ~@as(i32, 7);
                    ts.slot_off = -cur;
                } else if (ts.kind == .slot_tuple) {
                    const bytes: i32 = @as(i32, ts.tuple_len) * @as(i32, ts.elem_stride);
                    if (bytes > 0) {
                        cur += (bytes + 7) & ~@as(i32, 7);
                        ts.slot_off = -cur;
                    }
                }
            }
        }
        for (prog.recips[0..prog.recip_count]) |*rc| {
            if (rc.proto_id == f.proto_id) {
                cur += 24;
                rc.frame_off = -cur;
            }
        }
        f.own_frame_size = (cur + 15) & ~@as(i32, 15);
        f.frame_size = f.own_frame_size;
    }

    // 5b. Compute `has_local_tables`, `is_recursive` (all call cycles), and `inline_scratch`.
    computeInlineScratch(prog);

    // 6. Equalize `frame_size` across all members of each tail-call SCC so `jmp target_body`
    //    shares the exact same stack frame (strictly O(1) stack!).
    for (0..prog.scc_count) |sid| {
        var max_fs: i32 = 0;
        for (prog.fns[1..]) |f| {
            if (f.reachable and f.scc_id == sid and f.frame_size > max_fs) {
                max_fs = f.frame_size;
            }
        }
        prog.scc_frame_sizes[sid] = max_fs;
        for (prog.fns[1..]) |*f| {
            if (f.reachable and f.scc_id == sid) {
                f.frame_size = max_fs;
            }
        }
    }
}

fn computeInlineScratch(prog: *Program) void {
    const n = prog.fns.len;
    var adj: [cfg.max_protos]u64 = @splat(0);
    for (prog.fns, 0..) |*f, fi| {
        if (!f.reachable) continue;
        const p = f.meta.proto;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (ins.op == .new_table) f.has_local_tables = true;
            if (ins.op == .call) {
                const cf = f.readFact(pc, ins.a);
                var cm = cf.closures;
                while (cm != 0) {
                    const cid: u8 = @intCast(@ctz(cm));
                    cm &= cm - 1;
                    if (cid < prog.closure_count) {
                        const dst = prog.closures[cid].proto_id;
                        if (dst < 64) adj[fi] |= (@as(u64, 1) << @intCast(dst));
                    }
                }
            }
        }
    }
    // Transitive closure of call graph: `reach[u]` has bit `v` if `u` can reach `v` in >= 1 call.
    var reach = adj;
    for (0..n) |k| {
        if (k >= 64) break;
        const kbit = (@as(u64, 1) << @intCast(k));
        for (0..n) |i| {
            if ((reach[i] & kbit) != 0) reach[i] |= reach[k];
        }
    }
    for (prog.fns, 0..) |*f, fi| {
        if (fi < 64 and (reach[fi] & (@as(u64, 1) << @intCast(fi))) != 0) {
            f.is_recursive = true;
        }
    }

    // Reserve `inline_scratch` in every non-recursive reachable caller so inlined callees
    // use pre-allocated stack frame space with ZERO runtime `rsp` adjustments!
    for (prog.fns) |*f| {
        if (!f.reachable or f.is_recursive) continue;
        const need = inlineScratchNeeded(prog, f.proto_id, 0);
        if (need > 0) {
            f.inline_scratch = (need + 15) & ~@as(i32, 15);
            f.frame_size = f.own_frame_size + f.inline_scratch;
            if (f.proto_id == 0) prog.main_frame = f.frame_size;
        }
    }
}

fn inlineScratchNeeded(prog: *const Program, fn_id: u16, depth: u8) i32 {
    if (depth >= max_inline_depth) return 0;
    const f = &prog.fns[fn_id];
    const p = f.meta.proto;
    var best: i32 = 0;
    for (p.code, 0..) |ins, pc| {
        if (!p.dom.reachable(@intCast(pc))) continue;
        if (ins.op != .call) continue;
        const cf = f.readFact(pc, ins.a);
        if (cf.special != .none or cf.closures == 0) continue;
        var cm = cf.closures;
        while (cm != 0) {
            const cid: u8 = @intCast(@ctz(cm));
            cm &= cm - 1;
            const cl = prog.closures[cid];
            const target = &prog.fns[cl.proto_id];
            if (isInlineableTarget(prog, target, cl)) {
                const need = target.own_frame_size + inlineScratchNeeded(prog, target.proto_id, depth + 1);
                if (need > best) best = need;
            }
        }
    }
    return best;
}
