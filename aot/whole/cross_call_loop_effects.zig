//! Whole-program type, string-interning, 64-field table-site, closure,
//! deterministic lifetime (ZERO GC, explicit cycle refusal), and bounded
//! interprocedural effect/alias closure (Tarjan SCC + fixed-point) for
//! Phase 3 cross-call-loop-v1.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const bc_live = @import("../../src/bc_liveness.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const cfg = @import("cross_call_loop_cfg.zig");

pub const Error = error{ Outside, UnprovedTableLifetime, ProofBudget, OutOfMemory };

pub const FailureInfo = struct {
    line: u32 = 1,
    op: []const u8 = "cross_call_loop",
};

// Runtime tag constants (ABI-compatible with `table_fallback_rt.zig`)
pub const tag_nil: u8 = 0;
pub const tag_i64: u8 = 1;
pub const tag_f64: u8 = 2;
pub const tag_bool: u8 = 3;
pub const tag_str: u8 = 4;
pub const tag_table: u8 = 5;
pub const tag_fn: u8 = 6;

// Static tag bitmasks
pub const m_nil: u8 = 1 << 0;
pub const m_i64: u8 = 1 << 1;
pub const m_f64: u8 = 1 << 2;
pub const m_bool: u8 = 1 << 3;
pub const m_str: u8 = 1 << 4;
pub const m_table: u8 = 1 << 5;
pub const m_fn: u8 = 1 << 6;
pub const m_builtin: u8 = 1 << 7;
pub const m_num: u8 = m_i64 | m_f64;
pub const m_any: u8 = m_nil | m_i64 | m_f64 | m_bool | m_str | m_table | m_fn;

pub const Builtin = enum(u8) {
    none,
    arg_tbl,
    print_fn,
    tonumber_fn,
    math_tbl,
    io_tbl,
    math_floor,
    math_ceil,
    math_abs,
    math_sqrt,
    math_min,
    math_max,
    math_fmod,
    io_write,
    type_fn,
    error_fn,
};

pub const Lifetime = enum(u8) {
    enclosing_shared,
    loop_scratch,
    fn_scratch,
    unique_owned_child,
};

pub const ArrayKind = enum(u8) {
    boxed9,
    unboxed_i64,
    unboxed_f64,
};

pub const FieldConstState = enum(u8) {
    unset,
    exact_i64,
    non_const,
};

pub const FieldSummary = struct {
    str_id: u32 = 0,
    tags: u8 = 0,
    sites: u128 = 0,
    fn_mask: u64 = 0,
    written_in_loop: bool = false,
    const_state: FieldConstState = .unset,
    const_i64: i64 = 0,
};

pub const TableSite = struct {
    id: u16,
    proto_id: u16,
    pc: u32,
    line: u32,
    loop_id: ?u16,
    lifetime: Lifetime = .enclosing_shared,
    owns_children: bool = false,
    val_sites: u128 = 0,
    idx_val_sites: u128 = 0,
    idx_val_tags: u8 = m_nil,
    idx_written_tags: u8 = 0,
    idx_fn_mask: u64 = 0,
    fields: [cfg.max_record_fields]FieldSummary = @splat(.{}),
    field_count: u8 = 0,
    overflow_fields: bool = false,
    dyn_str_val_sites: u128 = 0,
    dyn_str_val_tags: u8 = 0,
    key_sites: u128 = 0,
    has_non_int_key: bool = false,
    has_non_num_key: bool = false,
    has_int_key: bool = false,
    has_field_key: bool = false,
    /// True if every integer-indexed store is proved in [-2^31, 2^31-1].
    idx_narrow_i32: bool = true,
    escaped_ret: bool = false,
    escaped_upval: bool = false,
    escaped_call_arg: bool = false,
    stored_into_parent: bool = false,
    aliased_reg_move: bool = false,
    uses_dyn_index: bool = false,
    is_flat_record: bool = false,
    array_kind: ArrayKind = .boxed9,
    parent_sites: u128 = 0,
    scratch_hdr_off: i32 = 0,
    /// First PC > `pc` in `proto_id` after any control transfer or join target.
    /// `set_field` in `(pc, init_block_end)` initializes the field unconditionally.
    init_block_end: u32 = 0,

    pub fn addField(self: *TableSite, str_id: u32, tags: u8, sites: u128, fn_mask: u64, in_loop: bool, uncond_init: bool, opt_const_i64: ?i64) bool {
        var changed = false;
        for (self.fields[0..self.field_count]) |*f| {
            if (f.str_id == str_id) {
                const nt = f.tags | tags;
                const ns = f.sites | sites;
                const nf = f.fn_mask | fn_mask;
                const nl = f.written_in_loop or in_loop;
                const new_cs: FieldConstState = if (uncond_init and opt_const_i64 != null and nt == m_i64 and f.const_state == .exact_i64 and f.const_i64 == opt_const_i64.?)
                    .exact_i64
                else
                    .non_const;
                if (nt != f.tags or ns != f.sites or nf != f.fn_mask or nl != f.written_in_loop or new_cs != f.const_state) {
                    f.tags = nt;
                    f.sites = ns;
                    f.fn_mask = nf;
                    f.written_in_loop = nl;
                    f.const_state = new_cs;
                    changed = true;
                }
                return changed;
            }
        }
        if (self.field_count < cfg.max_record_fields) {
            const init_const = uncond_init and opt_const_i64 != null and tags == m_i64;
            self.fields[self.field_count] = .{
                .str_id = str_id,
                .tags = if (uncond_init) tags else (tags | m_nil),
                .sites = sites,
                .fn_mask = fn_mask,
                .written_in_loop = in_loop,
                .const_state = if (init_const) .exact_i64 else .non_const,
                .const_i64 = opt_const_i64 orelse 0,
            };
            self.field_count += 1;
            return true;
        }
        self.overflow_fields = true;
        const nt = self.dyn_str_val_tags | tags;
        const ns = self.dyn_str_val_sites | sites;
        if (nt != self.dyn_str_val_tags or ns != self.dyn_str_val_sites) {
            self.dyn_str_val_tags = nt;
            self.dyn_str_val_sites = ns;
            return true;
        }
        return false;
    }

    pub fn getField(self: *const TableSite, str_id: u32) ?*const FieldSummary {
        for (self.fields[0..self.field_count]) |*f| {
            if (f.str_id == str_id) return f;
        }
        return null;
    }
};

pub const MoveAction = enum(u8) { none, transfer_drop_dst };

pub const EffectSummary = struct {
    callees: u64 = 0,
    is_recursive: bool = false,
    reads_param_mask: u16 = 0,
    writes_param_mask: u16 = 0,
    reads_sites: u128 = 0,
    writes_sites: u128 = 0,
    reads_upvals: u64 = 0,
    writes_upvals: u64 = 0,
    may_fault: bool = false,
    has_io: bool = false,
    has_loops: bool = false,
    has_alloc: bool = false,
    has_non_flat_scratch_alloc: bool = false,
    calls_indirect: bool = false,
    inline_ops: u32 = 0,
    can_inline_pure: bool = false,
    can_inline_call: bool = false,
    out_of_line_hoistable: bool = false,
};

pub const ProtoInfo = struct {
    id: u16,
    parent_id: ?u16,
    proto: *const bc.Proto,
    name: ?[]const u8,
    loops: []cfg.LoopSpan,
    reg_tags: []u8,
    reg_sites: []u128,
    reg_fns: []u64,
    reg_builtins: []Builtin,
    /// True if register is proved to hold a narrow i32 integer whenever it is i64.
    reg_narrow_i32: []bool,
    is_captured: []bool,
    upval_tags: []u8,
    upval_sites: []u128,
    upval_fns: []u64,
    upval_written: []bool,
    upval_const_i64: []?i64,
    ret_tags: u8 = 0,
    ret_sites: u128 = 0,
    ret_fns: u64 = 0,
    ret_pos_tags: [8]u8 = @splat(0),
    ret_pos_sites: [8]u128 = @splat(0),
    ret_pos_fns: [8]u64 = @splat(0),
    ret_pos_exact: bool = true,
    ret_count_max: u8 = 0,
    ret_count_min: u8 = 255,
    min_call_args: u16 = std.math.maxInt(u16),
    has_unknown_caller: bool = false,
    pc_site: []i16,
    pc_loop: []i16,
    pc_move_action: []MoveAction,
    /// Flow-sensitive per-PC builtin (for `get_index`, `get_field`, `call`) so register reuse
    /// between `arg`/`math`/`io`/builtins and ordinary local tables/closures never aliases!
    pc_builtin: []Builtin,
    /// Flow-sensitive pre-instruction operand tag masks at each PC (for sound unboxed emission).
    pc_a_tags: []u8,
    pc_b_tags: []u8,
    pc_c_tags: []u8,
    pc_def_tags: []u8,
    /// Flow-sensitive pre-instruction target table sites at each table-access PC.
    pc_tbl_sites: []u128,
    /// Flow-sensitive pre-instruction callee proto bitmask at each `.call` PC.
    pc_call_fns: []u64,
    effect: EffectSummary = .{},
    /// Attached per-loop optimization plans (populated by `cross_call_loop_plan.zig`).
    has_vec_loop: bool = false,
    has_hoisted_div: bool = false,
    has_cross_call_hoist: bool = false,

    pub fn exactRetCount(self: *const ProtoInfo) ?u16 {
        if (self.ret_count_min != 255 and self.ret_count_min == self.ret_count_max) {
            return self.ret_count_min;
        }
        return null;
    }

    /// Returns the exact single runtime tag when non-captured register `r` is
    /// statically guaranteed to hold only one tag on every read.
    pub fn singleStaticTag(self: *const ProtoInfo, r: u16) ?u8 {
        if (r >= self.reg_tags.len) return null;
        if (r < self.is_captured.len and self.is_captured[r]) return null;
        const t: u8 = switch (self.reg_tags[r]) {
            m_i64 => tag_i64,
            m_f64 => tag_f64,
            m_table => tag_table,
            m_bool => tag_bool,
            m_fn => tag_fn,
            m_str => tag_str,
            else => return null,
        };
        if (r < self.proto.num_params) {
            if (self.has_unknown_caller or self.min_call_args <= r) return null;
        } else {
            if (!self.proto.reg_live.available() or self.proto.reg_live.liveIn(0, @intCast(r))) return null;
        }
        return t;
    }

    pub fn retSlotTags(self: *const ProtoInfo, idx: usize) u8 {
        if (self.ret_pos_exact and idx < self.ret_pos_tags.len) return self.ret_pos_tags[idx];
        return self.ret_tags;
    }

    pub fn retSlotSites(self: *const ProtoInfo, idx: usize) u128 {
        if (self.ret_pos_exact and idx < self.ret_pos_sites.len) return self.ret_pos_sites[idx];
        return self.ret_sites;
    }

    pub fn retSlotFns(self: *const ProtoInfo, idx: usize) u64 {
        if (self.ret_pos_exact and idx < self.ret_pos_fns.len) return self.ret_pos_fns[idx];
        return self.ret_fns;
    }
};

pub const Program = struct {
    protos: []ProtoInfo,
    strings: [][]const u8,
    sites: []TableSite,
    ops: usize = 0,
    bodies: usize = 0,
    uses_floats: bool = false,
    uses_tonumber: bool = false,
    uses_math: bool = false,
    uses_print: bool = false,
    uses_argv: bool = false,
    uses_dynamic_table: bool = false,
    uses_dense_array: bool = false,
    uses_records: bool = false,
    uses_closures: bool = false,
    has_nested_index_fault: bool = false,
    has_loop_capturing_closure: bool = false,
    // Gate 6 countable metrics
    analysis_steps: usize = 0,
    type_iters: usize = 0,
    effect_iters: usize = 0,
    max_fields_seen: u8 = 0,
    vec_loops_found: usize = 0,
    hoisted_div_loops: usize = 0,
    cross_call_hoist_loops: usize = 0,

    /// 1-based interned string IDs for `type()` results: [nil, i64, f64, bool, str, table, fn].
    type_str_ids: [7]u32 = @splat(1),

    /// Returns 1-based string ID (`1..strings.len`) matching `rt_str_span` / `table_fallback_rt`.
    pub const FlatLookup = union(enum) {
        dynamic,
        slot: u8,
        missing,
    };

    pub fn unboxedKindMask(self: *const Program, sites_mask: u128) ArrayKind {
        if (sites_mask == 0) return .boxed9;
        var m = sites_mask;
        var first: ?ArrayKind = null;
        while (m != 0) {
            const bit: u7 = @intCast(@ctz(m));
            m &= m - 1;
            const k = self.sites[bit].array_kind;
            if (k == .boxed9) return .boxed9;
            if (first) |f| {
                if (f != k) return .boxed9;
            } else {
                first = k;
            }
        }
        return first orelse .boxed9;
    }

    pub fn isAllFlat(self: *const Program, sites_mask: u128) bool {
        if (sites_mask == 0) return false;
        var m = sites_mask;
        while (m != 0) {
            const bit: u7 = @intCast(@ctz(m));
            m &= m - 1;
            if (bit >= self.sites.len or !self.sites[bit].is_flat_record) return false;
        }
        return true;
    }

    pub fn flatFieldLookup(self: *const Program, sites_mask: u128, str_id: u32) FlatLookup {
        if (!self.isAllFlat(sites_mask)) return .dynamic;
        const first_bit: u7 = @intCast(@ctz(sites_mask));
        const ts = &self.sites[first_bit];
        for (ts.fields[0..ts.field_count], 0..) |f, idx| {
            if (f.str_id == str_id) return .{ .slot = @intCast(idx) };
        }
        return .missing;
    }

    pub fn flatFieldSingleTag(self: *const Program, sites_mask: u128, str_id: u32) ?u8 {
        if (!self.isAllFlat(sites_mask)) return null;
        var merged_tags: u8 = 0;
        var m = sites_mask;
        while (m != 0) {
            const bit: u7 = @intCast(@ctz(m));
            m &= m - 1;
            const ts = &self.sites[bit];
            if (ts.getField(str_id)) |fs| {
                merged_tags |= fs.tags;
            } else {
                return null;
            }
        }
        return switch (merged_tags) {
            m_i64 => tag_i64,
            m_f64 => tag_f64,
            m_table => tag_table,
            m_bool => tag_bool,
            m_fn => tag_fn,
            m_str => tag_str,
            else => null,
        };
    }

    pub fn flatFieldConstI64(self: *const Program, sites_mask: u128, str_id: u32) ?i64 {
        if (!self.isAllFlat(sites_mask)) return null;
        var val: ?i64 = null;
        var m = sites_mask;
        while (m != 0) {
            const bit: u7 = @intCast(@ctz(m));
            m &= m - 1;
            const ts = &self.sites[bit];
            const fs = ts.getField(str_id) orelse return null;
            if (fs.tags != m_i64 or fs.const_state != .exact_i64) return null;
            if (val) |v| {
                if (v != fs.const_i64) return null;
            } else {
                val = fs.const_i64;
            }
        }
        return val;
    }

    pub fn internString(self: *const Program, bytes: []const u8) ?u32 {
        for (self.strings, 0..) |s, idx| {
            if (std.mem.eql(u8, s, bytes)) return @intCast(idx + 1);
        }
        return null;
    }
};

fn addString(mem: std.mem.Allocator, list: *std.ArrayList([]const u8), bytes: []const u8) !u32 {
    for (list.items, 0..) |s, idx| {
        if (std.mem.eql(u8, s, bytes)) return @intCast(idx + 1);
    }
    try list.append(mem, bytes);
    return @intCast(list.items.len);
}

fn collectProtos(
    mem: std.mem.Allocator,
    p: *const bc.Proto,
    parent: ?u16,
    protos: *std.ArrayList(ProtoInfo),
    strings: *std.ArrayList([]const u8),
    sites: *std.ArrayList(TableSite),
    budget: *cfg.Budget,
) Error!u16 {
    if (protos.items.len >= cfg.max_protos) return error.Outside;
    try budget.charge(p.code.len + p.constants.len + 1);
    const id: u16 = @intCast(protos.items.len);
    const loops = try cfg.findLoops(mem, p);
    const nregs: usize = @max(1, @as(usize, p.num_registers));

    const reg_tags = try mem.alloc(u8, nregs);
    @memset(reg_tags, 0);
    const reg_sites = try mem.alloc(u128, nregs);
    @memset(reg_sites, 0);
    const reg_fns = try mem.alloc(u64, nregs);
    @memset(reg_fns, 0);
    const reg_builtins = try mem.alloc(Builtin, nregs);
    @memset(reg_builtins, .none);
    const reg_narrow_i32 = try mem.alloc(bool, nregs);
    @memset(reg_narrow_i32, true);
    const is_captured = try mem.alloc(bool, nregs);
    @memset(is_captured, false);

    const nup: usize = p.upvalues.len;
    const upval_tags = try mem.alloc(u8, nup);
    @memset(upval_tags, 0);
    const upval_sites = try mem.alloc(u128, nup);
    @memset(upval_sites, 0);
    const upval_fns = try mem.alloc(u64, nup);
    @memset(upval_fns, 0);
    const upval_written = try mem.alloc(bool, nup);
    @memset(upval_written, false);
    const upval_const_i64 = try mem.alloc(?i64, nup);
    @memset(upval_const_i64, null);

    const pc_site = try mem.alloc(i16, p.code.len);
    @memset(pc_site, -1);
    const pc_loop = try mem.alloc(i16, p.code.len);
    @memset(pc_loop, -1);
    const pc_move_action = try mem.alloc(MoveAction, p.code.len);
    @memset(pc_move_action, .none);
    const pc_builtin = try mem.alloc(Builtin, p.code.len);
    @memset(pc_builtin, .none);
    const pc_a_tags = try mem.alloc(u8, p.code.len);
    @memset(pc_a_tags, 0);
    const pc_b_tags = try mem.alloc(u8, p.code.len);
    @memset(pc_b_tags, 0);
    const pc_c_tags = try mem.alloc(u8, p.code.len);
    @memset(pc_c_tags, 0);
    const pc_def_tags = try mem.alloc(u8, p.code.len);
    @memset(pc_def_tags, 0);
    const pc_tbl_sites = try mem.alloc(u128, p.code.len);
    @memset(pc_tbl_sites, 0);
    const pc_call_fns = try mem.alloc(u64, p.code.len);
    @memset(pc_call_fns, 0);

    // Exact bounded forward CFG dataflow for per-PC register builtins.
    // Lattice: 0 = uninit, 1..N = @intFromEnum(Builtin), 255 = mixed (.none).
    // Preserves e.g. `math.floor(tonumber(arg[1]) or 0)` across the `or` branch join
    // while soundly meeting conflicting paths (e.g. `arg` vs `{}`) to `.none`.
    {
        const bi_uninit: u8 = 0;
        const bi_mixed: u8 = 255;
        const toLat = struct {
            fn f(b: Builtin) u8 {
                return if (b == .none) bi_mixed else @backingInt(b);
            }
            fn fromLat(v: u8) Builtin {
                return if (v == bi_uninit or v == bi_mixed) .none else @fromBackingInt(@intCast(v));
            }
            fn meet(a: u8, b: u8) u8 {
                if (a == bi_uninit) return b;
                if (b == bi_uninit) return a;
                return if (a == b) a else bi_mixed;
            }
        };

        const nregs_bi = @min(nregs, 256);
        const bi_pc_to_join = try mem.alloc(i16, p.code.len);
        @memset(bi_pc_to_join, -1);
        var bi_num_joins: usize = 0;
        for (p.code, 0..) |ins, pc| {
            switch (ins.op) {
                .jmp,
                .jmp_if_true,
                .jmp_if_false,
                .jmp_if_not_nil,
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
                .for_prep,
                .for_loop,
                => {
                    const t = cfg.jumpTarget(ins, pc);
                    if (t < p.code.len and bi_pc_to_join[t] == -1) {
                        bi_pc_to_join[t] = @intCast(bi_num_joins);
                        bi_num_joins += 1;
                    }
                },
                else => {},
            }
        }
        const use_bi_joins = bi_num_joins > 0 and bi_num_joins <= 256;
        const bi_join_in: []u8 = if (use_bi_joins) try mem.alloc(u8, bi_num_joins * nregs_bi) else &.{};
        if (bi_join_in.len > 0) @memset(bi_join_in, bi_uninit);

        var bi_iter: usize = 0;
        var bi_changed = true;
        while (bi_changed and bi_iter < 12) : (bi_iter += 1) {
            bi_changed = false;
            var cur_bi: [256]u8 = @splat(bi_mixed);
            var reachable = true;
            for (p.code, 0..) |ins, pc| {
                const jid = bi_pc_to_join[pc];
                if (use_bi_joins and jid >= 0) {
                    const base_j: usize = @as(usize, @intCast(jid)) * nregs_bi;
                    if (reachable) {
                        for (0..nregs_bi) |r| {
                            const m = toLat.meet(bi_join_in[base_j + r], cur_bi[r]);
                            if (m != bi_join_in[base_j + r]) {
                                bi_join_in[base_j + r] = m;
                                bi_changed = true;
                            }
                        }
                    }
                    var any_init = false;
                    for (0..nregs_bi) |r| {
                        cur_bi[r] = bi_join_in[base_j + r];
                        if (cur_bi[r] != bi_uninit) any_init = true;
                    }
                    reachable = any_init;
                } else if (!use_bi_joins and jid >= 0) {
                    @memset(&cur_bi, bi_mixed);
                    reachable = true;
                }
                if (!reachable) continue;

                switch (ins.op) {
                    .get_global => {
                        const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                        const gbi = resolveBuiltinGlobal(name);
                        pc_builtin[pc] = gbi;
                        if (ins.a < 256) cur_bi[ins.a] = toLat.f(gbi);
                    },
                    .move => {
                        if (ins.a < 256 and ins.b < 256) cur_bi[ins.a] = cur_bi[ins.b];
                    },
                    .get_field => {
                        const src_bi = if (ins.b < 256) toLat.fromLat(cur_bi[ins.b]) else .none;
                        pc_builtin[pc] = src_bi;
                        const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                        if (ins.a < 256) cur_bi[ins.a] = toLat.f(resolveBuiltinField(src_bi, fname));
                    },
                    .get_index => {
                        pc_builtin[pc] = if (ins.b < 256) toLat.fromLat(cur_bi[ins.b]) else .none;
                        if (ins.a < 256) cur_bi[ins.a] = bi_mixed;
                    },
                    .call => {
                        pc_builtin[pc] = if (ins.a < 256) toLat.fromLat(cur_bi[ins.a]) else .none;
                        const nres: usize = if (ins.c == bc.all_results) nregs_bi else ins.c;
                        var ri: usize = 0;
                        while (ri < nres and ins.a + ri < 256) : (ri += 1) cur_bi[ins.a + ri] = bi_mixed;
                    },
                    .for_prep => {
                        var ri: usize = 0;
                        while (ri < 4 and ins.a + ri < 256) : (ri += 1) cur_bi[ins.a + ri] = bi_mixed;
                    },
                    .jmp,
                    .jmp_if_true,
                    .jmp_if_false,
                    .jmp_if_not_nil,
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
                    .set_index,
                    .set_field,
                    .set_index2,
                    .set_list,
                    .set_upval,
                    .close_upvalues,
                    .for_loop,
                    .loop,
                    .ret,
                    .halt,
                    => {},
                    else => {
                        if (ins.a < 256) cur_bi[ins.a] = bi_mixed;
                    },
                }

                // Propagate along outgoing jump edges
                switch (ins.op) {
                    .jmp,
                    .jmp_if_true,
                    .jmp_if_false,
                    .jmp_if_not_nil,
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
                    .for_prep,
                    .for_loop,
                    => {
                        if (use_bi_joins) {
                            const t = cfg.jumpTarget(ins, pc);
                            if (t < p.code.len and bi_pc_to_join[t] >= 0) {
                                const base_t: usize = @as(usize, @intCast(bi_pc_to_join[t])) * nregs_bi;
                                for (0..nregs_bi) |r| {
                                    const m = toLat.meet(bi_join_in[base_t + r], cur_bi[r]);
                                    if (m != bi_join_in[base_t + r]) {
                                        bi_join_in[base_t + r] = m;
                                        bi_changed = true;
                                    }
                                }
                            }
                        }
                        if (ins.op == .jmp) reachable = false;
                    },
                    .ret, .halt => reachable = false,
                    else => {},
                }
            }
        }
    }

    for (0..p.code.len) |pc| {
        var best: i16 = -1;
        var best_depth: u8 = 0;
        for (loops, 0..) |lp, li| {
            if (pc >= lp.header_pc and pc <= lp.end_pc and lp.depth >= best_depth) {
                best = @intCast(li);
                best_depth = lp.depth;
            }
        }
        pc_loop[pc] = best;
    }

    for (p.constants) |k| {
        if (k.isHeap() and k.heapType() == .string) {
            _ = try addString(mem, strings, String.fromHeader(k.asHeap()).bytes());
        }
    }

    try protos.append(mem, .{
        .id = id,
        .parent_id = parent,
        .proto = p,
        .name = if (parent == null) null else p.name,
        .loops = loops,
        .reg_tags = reg_tags,
        .reg_sites = reg_sites,
        .reg_fns = reg_fns,
        .reg_builtins = reg_builtins,
        .reg_narrow_i32 = reg_narrow_i32,
        .is_captured = is_captured,
        .upval_tags = upval_tags,
        .upval_sites = upval_sites,
        .upval_fns = upval_fns,
        .upval_written = upval_written,
        .upval_const_i64 = upval_const_i64,
        .pc_site = pc_site,
        .pc_loop = pc_loop,
        .pc_move_action = pc_move_action,
        .pc_builtin = pc_builtin,
        .pc_a_tags = pc_a_tags,
        .pc_b_tags = pc_b_tags,
        .pc_c_tags = pc_c_tags,
        .pc_def_tags = pc_def_tags,
        .pc_tbl_sites = pc_tbl_sites,
        .pc_call_fns = pc_call_fns,
    });

    // Allocate TableSites for every `new_table`
    for (p.code, 0..) |ins, pc| {
        if (ins.op == .new_table) {
            if (sites.items.len >= cfg.max_sites) return error.Outside;
            const sid: u16 = @intCast(sites.items.len);
            const li = pc_loop[pc];
            try sites.append(mem, .{
                .id = sid,
                .proto_id = id,
                .pc = @intCast(pc),
                .line = if (pc < p.spans.len) p.spans[pc].line else 1,
                .loop_id = if (li >= 0) @intCast(li) else null,
            });
            protos.items[id].pc_site[pc] = @intCast(sid);
        }
    }

    // Recurse into child protos
    for (p.protos) |child| {
        const cid = try collectProtos(mem, child, id, protos, strings, sites, budget);
        _ = cid;
        // Mark captured parent locals
        for (child.upvalues) |uv| {
            if (uv.in_stack and uv.index < protos.items[id].is_captured.len) {
                protos.items[id].is_captured[uv.index] = true;
            }
        }
    }
    return id;
}

fn findChildProtoId(protos: []const ProtoInfo, child: *const bc.Proto) ?u16 {
    for (protos) |pr| {
        if (pr.proto == child) return pr.id;
    }
    return null;
}

fn resolveBuiltinGlobal(name: []const u8) Builtin {
    if (std.mem.eql(u8, name, "arg")) return .arg_tbl;
    if (std.mem.eql(u8, name, "print")) return .print_fn;
    if (std.mem.eql(u8, name, "tonumber")) return .tonumber_fn;
    if (std.mem.eql(u8, name, "math")) return .math_tbl;
    if (std.mem.eql(u8, name, "io")) return .io_tbl;
    if (std.mem.eql(u8, name, "type")) return .type_fn;
    if (std.mem.eql(u8, name, "error")) return .error_fn;
    return .none;
}

fn resolveBuiltinField(base: Builtin, name: []const u8) Builtin {
    if (base == .math_tbl) {
        if (std.mem.eql(u8, name, "floor")) return .math_floor;
        if (std.mem.eql(u8, name, "ceil")) return .math_ceil;
        if (std.mem.eql(u8, name, "abs")) return .math_abs;
        if (std.mem.eql(u8, name, "sqrt")) return .math_sqrt;
        if (std.mem.eql(u8, name, "min")) return .math_min;
        if (std.mem.eql(u8, name, "max")) return .math_max;
        if (std.mem.eql(u8, name, "fmod")) return .math_fmod;
    } else if (base == .io_tbl) {
        if (std.mem.eql(u8, name, "write")) return .io_write;
    }
    return .none;
}

inline fn fitsI32(v: i64) bool {
    return v >= std.math.minInt(i32) and v <= std.math.maxInt(i32);
}

fn orMask(dst: *u8, val: u8) bool {
    const n = dst.* | val;
    if (n != dst.*) {
        dst.* = n;
        return true;
    }
    return false;
}

fn sameFlatLayout(a: *const TableSite, b: *const TableSite) bool {
    if (a.field_count != b.field_count) return false;
    for (0..a.field_count) |i| {
        if (a.fields[i].str_id != b.fields[i].str_id) return false;
    }
    return true;
}

fn reconcileFlatMask(sites: []TableSite, mask: u128) bool {
    if (mask == 0 or (mask & (mask - 1)) == 0) return false;
    var any_flat = false;
    var any_non_flat = false;
    var differs = false;
    var first_idx: ?usize = null;
    var m = mask;
    while (m != 0) {
        const bit: usize = @intCast(@ctz(m));
        m &= m - 1;
        if (bit >= sites.len or !sites[bit].is_flat_record) {
            any_non_flat = true;
            continue;
        }
        any_flat = true;
        if (first_idx) |fi| {
            if (!sameFlatLayout(&sites[fi], &sites[bit])) differs = true;
        } else {
            first_idx = bit;
        }
    }
    if (!any_flat) return false;

    // If ALL sites in `mask` are pure-flat records whose sorted field union fits in `max_record_fields` (64),
    // unify their schemas AND per-field tag/const summaries across the equivalence class so every write site
    // agrees with every wider-mask read site on whether a field's tag is single-valued (100% sound tag elision!).
    // Missing fields start as nil (sound because flat-record allocation zeroes all `field_count * 16` bytes).
    if (!any_non_flat) {
        var union_ids: [cfg.max_record_fields]u32 = undefined;
        var union_len: usize = 0;
        var fits = true;
        var um = mask;
        while (um != 0 and fits) {
            const bit: usize = @intCast(@ctz(um));
            um &= um - 1;
            const s = &sites[bit];
            for (s.fields[0..s.field_count]) |f| {
                var found = false;
                for (union_ids[0..union_len]) |uid| {
                    if (uid == f.str_id) {
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    if (union_len >= cfg.max_record_fields) {
                        fits = false;
                        break;
                    }
                    union_ids[union_len] = f.str_id;
                    union_len += 1;
                }
            }
        }
        if (fits and union_len > 0) {
            // Insertion sort union_ids ascending
            for (1..union_len) |i| {
                const key = union_ids[i];
                var j: usize = i;
                while (j > 0 and union_ids[j - 1] > key) : (j -= 1) {
                    union_ids[j] = union_ids[j - 1];
                }
                union_ids[j] = key;
            }
            // Merge tags & const_state across every site in `mask` for each unified field
            var merged_tags: [cfg.max_record_fields]u8 = @splat(0);
            var merged_cs: [cfg.max_record_fields]FieldConstState = @splat(.unset);
            var merged_ci: [cfg.max_record_fields]i64 = @splat(0);
            for (union_ids[0..union_len], 0..) |uid, i| {
                var tm = mask;
                while (tm != 0) {
                    const bit: usize = @intCast(@ctz(tm));
                    tm &= tm - 1;
                    const s = &sites[bit];
                    if (s.getField(uid)) |ef_old| {
                        merged_tags[i] |= ef_old.tags;
                        if (ef_old.const_state == .exact_i64 and ef_old.tags == m_i64) {
                            if (merged_cs[i] == .unset) {
                                merged_cs[i] = .exact_i64;
                                merged_ci[i] = ef_old.const_i64;
                            } else if (merged_cs[i] == .exact_i64 and merged_ci[i] != ef_old.const_i64) {
                                merged_cs[i] = .non_const;
                            }
                        } else {
                            merged_cs[i] = .non_const;
                        }
                    } else {
                        merged_tags[i] |= m_nil;
                        merged_cs[i] = .non_const;
                    }
                }
                if (merged_tags[i] != m_i64) merged_cs[i] = .non_const;
            }
            var changed = false;
            var am = mask;
            while (am != 0) {
                const bit: usize = @intCast(@ctz(am));
                am &= am - 1;
                const s = &sites[bit];
                var same = (s.field_count == union_len);
                if (same) {
                    for (0..union_len) |i| {
                        if (s.fields[i].str_id != union_ids[i] or
                            s.fields[i].tags != merged_tags[i] or
                            s.fields[i].const_state != merged_cs[i] or
                            (merged_cs[i] == .exact_i64 and s.fields[i].const_i64 != merged_ci[i]))
                        {
                            same = false;
                            break;
                        }
                    }
                }
                if (same) continue;
                var next_fields: [cfg.max_record_fields]FieldSummary = @splat(.{});
                for (union_ids[0..union_len], 0..) |uid, i| {
                    if (s.getField(uid)) |ef_old| {
                        next_fields[i] = ef_old.*;
                    } else {
                        next_fields[i] = .{ .str_id = uid };
                    }
                    next_fields[i].tags = merged_tags[i];
                    next_fields[i].const_state = merged_cs[i];
                    next_fields[i].const_i64 = merged_ci[i];
                }
                s.fields = next_fields;
                s.field_count = @intCast(union_len);
                changed = true;
            }
            return changed;
        }
    }
    if (!any_non_flat and !differs) return false;

    var changed = false;
    var c = mask;
    while (c != 0) {
        const bit: usize = @intCast(@ctz(c));
        c &= c - 1;
        if (bit < sites.len and sites[bit].is_flat_record) {
            sites[bit].is_flat_record = false;
            changed = true;
        }
    }
    return changed;
}

fn orU128(dst: *u128, val: u128) bool {
    const n = dst.* | val;
    if (n != dst.*) {
        dst.* = n;
        return true;
    }
    return false;
}

fn orU64(dst: *u64, val: u64) bool {
    const n = dst.* | val;
    if (n != dst.*) {
        dst.* = n;
        return true;
    }
    return false;
}

fn computeTarjanScc(protos: []ProtoInfo) void {
    const n = protos.len;
    var index_arr: [cfg.max_protos]i32 = @splat(-1);
    var lowlink: [cfg.max_protos]i32 = @splat(0);
    var on_stack: [cfg.max_protos]bool = @splat(false);
    var stack: [cfg.max_protos]u16 = undefined;
    var sp: usize = 0;
    var next_index: i32 = 0;

    // Iterative Tarjan SCC to guarantee zero host stack growth
    const Frame = struct { v: u16, next_w: u16 };
    var call_stack: [cfg.max_protos]Frame = undefined;
    var csp: usize = 0;

    for (0..n) |start| {
        if (index_arr[start] != -1) continue;
        call_stack[0] = .{ .v = @intCast(start), .next_w = 0 };
        csp = 1;
        index_arr[start] = next_index;
        lowlink[start] = next_index;
        next_index += 1;
        stack[sp] = @intCast(start);
        sp += 1;
        on_stack[start] = true;

        while (csp > 0) {
            var fr = &call_stack[csp - 1];
            const v = fr.v;
            const edges = protos[v].effect.callees;
            var pushed = false;
            while (fr.next_w < n) {
                const w = fr.next_w;
                fr.next_w += 1;
                if ((edges & (@as(u64, 1) << @intCast(w))) == 0) continue;
                if (w == v) protos[v].effect.is_recursive = true;
                if (index_arr[w] == -1) {
                    index_arr[w] = next_index;
                    lowlink[w] = next_index;
                    next_index += 1;
                    stack[sp] = w;
                    sp += 1;
                    on_stack[w] = true;
                    call_stack[csp] = .{ .v = w, .next_w = 0 };
                    csp += 1;
                    pushed = true;
                    break;
                } else if (on_stack[w]) {
                    lowlink[v] = @min(lowlink[v], index_arr[w]);
                }
            }
            if (pushed) continue;

            if (lowlink[v] == index_arr[v]) {
                var scc_nodes: [cfg.max_protos]u16 = undefined;
                var cnt: usize = 0;
                while (sp > 0) {
                    sp -= 1;
                    const w = stack[sp];
                    on_stack[w] = false;
                    scc_nodes[cnt] = w;
                    cnt += 1;
                    if (w == v) break;
                }
                if (cnt >= 2) {
                    for (scc_nodes[0..cnt]) |node| {
                        protos[node].effect.is_recursive = true;
                    }
                }
            }
            csp -= 1;
            if (csp > 0) {
                const pv = call_stack[csp - 1].v;
                lowlink[pv] = @min(lowlink[pv], lowlink[v]);
            }
        }
    }
}

pub fn analyze(
    mem: std.mem.Allocator,
    root: *const bc.Proto,
    budget_in: cfg.Budget,
    failure: *FailureInfo,
) Error!Program {
    var budget = budget_in;
    var protos_list: std.ArrayList(ProtoInfo) = .empty;
    var strings_list: std.ArrayList([]const u8) = .empty;
    var sites_list: std.ArrayList(TableSite) = .empty;

    var type_str_ids: [7]u32 = undefined;
    const type_names = [7][]const u8{ "nil", "number", "number", "boolean", "string", "table", "function" };
    for (type_names, 0..) |tn, ti| {
        type_str_ids[ti] = try addString(mem, &strings_list, tn);
    }
    _ = try collectProtos(mem, root, null, &protos_list, &strings_list, &sites_list, &budget);

    const body_count = protos_list.items.len;
    var prog = Program{
        .protos = try protos_list.toOwnedSlice(mem),
        .strings = try strings_list.toOwnedSlice(mem),
        .sites = try sites_list.toOwnedSlice(mem),
        .type_str_ids = type_str_ids,
        .bodies = body_count,
        .ops = budget.n,
        .uses_closures = budget.closures > 0,
    };

    // Precompute per-proto CFG join maps for sound, exact forward `cur_sites` dataflow
    // (prevents register reuse after a loop/block from flowing backwards and causing phantom cycles!)
    const ProtoJoin = struct {
        pc_to_join: []i16,
        join_in: []u128, // [num_joins * nregs]
        join_tags: []u8, // [num_joins * nregs]
        join_fns: []u64, // [num_joins * nregs]
        join_reached: []bool, // [num_joins]
        nregs: usize,
        num_joins: usize,
    };
    const proto_joins = try mem.alloc(ProtoJoin, prog.protos.len);
    for (prog.protos, 0..) |pr, pi_idx| {
        const p = pr.proto;
        const nregs = pr.reg_sites.len;
        const pc_to_join = try mem.alloc(i16, p.code.len);
        @memset(pc_to_join, -1);
        var num_joins: usize = 0;
        for (p.code, 0..) |jins, jpc| {
            switch (jins.op) {
                .jmp,
                .jmp_if_true,
                .jmp_if_false,
                .jmp_if_not_nil,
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
                .for_prep,
                .for_loop,
                => {
                    const tgt = cfg.jumpTarget(jins, jpc);
                    if (tgt < p.code.len and pc_to_join[tgt] == -1) {
                        pc_to_join[tgt] = @intCast(num_joins);
                        num_joins += 1;
                    }
                },
                else => {},
            }
        }
        const join_in: []u128 = if (num_joins > 0 and num_joins <= 256)
            try mem.alloc(u128, num_joins * nregs)
        else
            &.{};
        const join_tags: []u8 = if (join_in.len > 0)
            try mem.alloc(u8, num_joins * nregs)
        else
            &.{};
        const join_fns: []u64 = if (join_in.len > 0)
            try mem.alloc(u64, num_joins * nregs)
        else
            &.{};
        const join_reached: []bool = if (join_in.len > 0)
            try mem.alloc(bool, num_joins)
        else
            &.{};
        if (join_in.len > 0) {
            @memset(join_in, 0);
            @memset(join_tags, 0);
            @memset(join_fns, 0);
            @memset(join_reached, false);
        }
        proto_joins[pi_idx] = .{
            .pc_to_join = pc_to_join,
            .join_in = join_in,
            .join_tags = join_tags,
            .join_fns = join_fns,
            .join_reached = join_reached,
            .nregs = nregs,
            .num_joins = if (join_in.len > 0) num_joins else 0,
        };
    }

    // Precompute `init_block_end` for every `new_table` site: the first PC > `ts.pc`
    // that is a join target or follows any control transfer (so only straight-line
    // constructor `set_field`s mark fields as unconditionally initialized).
    for (prog.sites) |*ts| {
        const pr = &prog.protos[ts.proto_id];
        const p = pr.proto;
        const pj = &proto_joins[ts.proto_id];
        var end_pc: usize = @as(usize, ts.pc) + 1;
        while (end_pc < p.code.len) : (end_pc += 1) {
            if (pj.pc_to_join[end_pc] >= 0) break;
            const prev_op = p.code[end_pc - 1].op;
            const is_ctrl = switch (prev_op) {
                .jmp,
                .jmp_if_true,
                .jmp_if_false,
                .jmp_if_not_nil,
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
                .for_prep,
                .for_loop,
                .ret,
                .halt,
                => true,
                else => false,
            };
            if (is_ctrl) break;
        }
        ts.init_block_end = @intCast(end_pc);
    }

    // Pass 1: Bounded whole-program type, flow-sensitive site, closure & builtin fixed point
    const max_type_iters: usize = 16;
    var iter: usize = 0;
    var changed = true;
    while (changed and iter < max_type_iters) : (iter += 1) {
        changed = false;
        for (prog.protos, 0..) |*pr, pi_idx| {
            try budget.charge(pr.proto.code.len);
            const p = pr.proto;
            const pj = &proto_joins[pi_idx];
            const nregs = @min(pr.reg_sites.len, 256);
            var cur_sites: [256]u128 = @splat(0);
            var cur_tags: [256]u8 = @splat(m_nil);
            var cur_fns: [256]u64 = @splat(0);
            // Identify non-captured locals whose LAST write is a mandatory-spine constant i64 load
            // (dominating all later PCs, outside any loop, and never overwritten or jumped back past).
            var imm_const_i64: [256]?i64 = @splat(null);
            var imm_const_pc: [256]usize = @splat(std.math.maxInt(usize));
            {
                var wval: [256]?i64 = @splat(null);
                var wpc: [256]usize = @splat(std.math.maxInt(usize));
                var max_fwd_target: usize = 0;
                for (p.code, 0..) |ci, cpc| {
                    const is_dom = (cpc >= max_fwd_target) and (pr.pc_loop[cpc] < 0);
                    switch (ci.op) {
                        .load_int => {
                            if (ci.a < nregs) {
                                if (is_dom) {
                                    wval[ci.a] = @as(i64, ci.aux);
                                    wpc[ci.a] = cpc;
                                } else {
                                    wval[ci.a] = null;
                                    wpc[ci.a] = std.math.maxInt(usize);
                                }
                            }
                        },
                        .load_const => {
                            if (ci.a < nregs) {
                                const ck = p.constants[ci.b];
                                if (is_dom and ck.isInt()) {
                                    wval[ci.a] = ck.asInt();
                                    wpc[ci.a] = cpc;
                                } else {
                                    wval[ci.a] = null;
                                    wpc[ci.a] = std.math.maxInt(usize);
                                }
                            }
                        },
                        .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                            const tgt = cfg.jumpTarget(ci, cpc);
                            if (tgt > max_fwd_target) max_fwd_target = tgt;
                        },
                        .for_prep => {
                            const tgt = cfg.jumpTarget(ci, cpc) + 1;
                            if (tgt > max_fwd_target) max_fwd_target = tgt;
                            for (0..nregs) |rr| {
                                if (bc_live.mayWrite(ci, @intCast(cpc), p.code.len, @intCast(rr))) {
                                    wval[rr] = null;
                                    wpc[rr] = std.math.maxInt(usize);
                                }
                            }
                        },
                        else => {
                            for (0..nregs) |rr| {
                                if (bc_live.mayWrite(ci, @intCast(cpc), p.code.len, @intCast(rr))) {
                                    wval[rr] = null;
                                    wpc[rr] = std.math.maxInt(usize);
                                }
                            }
                        },
                    }
                }
                for (p.num_params..nregs) |rr| {
                    if (pr.is_captured[rr] or wval[rr] == null) continue;
                    const dpc = wpc[rr];
                    var ok_dom = true;
                    for (p.code, 0..) |ci, cpc| {
                        switch (ci.op) {
                            .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .for_prep, .for_loop => {
                                const tgt = cfg.jumpTarget(ci, cpc);
                                if (cpc >= dpc and tgt < dpc) {
                                    ok_dom = false;
                                    break;
                                }
                            },
                            else => {},
                        }
                    }
                    if (ok_dom) {
                        imm_const_i64[rr] = wval[rr];
                        imm_const_pc[rr] = dpc;
                    }
                }
            }
            var cur_const_i64: [256]?i64 = @splat(null);
            for (0..@min(@as(usize, p.num_params), nregs)) |r| {
                cur_sites[r] = pr.reg_sites[r];
                cur_tags[r] = pr.reg_tags[r];
                cur_fns[r] = pr.reg_fns[r];
            }
            var reachable: bool = true;
            for (p.code, 0..) |ins, pc| {
                if (pj.num_joins > 0) {
                    const jid = pj.pc_to_join[pc];
                    if (jid >= 0) {
                        const ju: usize = @intCast(jid);
                        if (pc == 0) {
                            const base_j: usize = ju * pj.nregs;
                            for (0..nregs) |r| {
                                if (orU128(&pj.join_in[base_j + r], cur_sites[r])) changed = true;
                                if (orMask(&pj.join_tags[base_j + r], cur_tags[r])) changed = true;
                                if (orU64(&pj.join_fns[base_j + r], cur_fns[r])) changed = true;
                            }
                            if (!pj.join_reached[ju]) {
                                pj.join_reached[ju] = true;
                                changed = true;
                            }
                        }
                        if (!pj.join_reached[ju]) {
                            reachable = false;
                            continue;
                        }
                        reachable = true;
                        const base_j: usize = ju * pj.nregs;
                        for (0..nregs) |r| {
                            cur_sites[r] = pj.join_in[base_j + r];
                            cur_tags[r] = pj.join_tags[base_j + r];
                            cur_fns[r] = pj.join_fns[base_j + r];
                        }
                        for (0..nregs) |r| {
                            cur_const_i64[r] = if (pc > imm_const_pc[r]) imm_const_i64[r] else null;
                        }
                    }
                } else if (pj.pc_to_join[pc] >= 0) {
                    reachable = true;
                    for (0..nregs) |r| {
                        cur_sites[r] |= pr.reg_sites[r];
                        cur_tags[r] |= pr.reg_tags[r];
                        cur_fns[r] |= pr.reg_fns[r];
                        cur_const_i64[r] = if (pc > imm_const_pc[r]) imm_const_i64[r] else null;
                    }
                }
                if (!reachable) continue;
                if (ins.a < nregs) {
                    const ta = if (pr.is_captured[ins.a]) pr.reg_tags[ins.a] else cur_tags[ins.a];
                    pr.pc_a_tags[pc] |= ta;
                }
                if (ins.b < nregs) {
                    const tb = if (pr.is_captured[ins.b]) pr.reg_tags[ins.b] else cur_tags[ins.b];
                    pr.pc_b_tags[pc] |= tb;
                }
                if (ins.c < nregs) {
                    const tc = if (pr.is_captured[ins.c]) pr.reg_tags[ins.c] else cur_tags[ins.c];
                    pr.pc_c_tags[pc] |= tc;
                }
                switch (ins.op) {
                    .get_field, .get_index, .get_index2 => {
                        if (ins.b < nregs) {
                            const sm = if (pr.is_captured[ins.b]) pr.reg_sites[ins.b] else cur_sites[ins.b];
                            pr.pc_tbl_sites[pc] |= sm;
                        }
                    },
                    .set_field, .set_index, .set_index2 => {
                        if (ins.a < nregs) {
                            const sm = if (pr.is_captured[ins.a]) pr.reg_sites[ins.a] else cur_sites[ins.a];
                            pr.pc_tbl_sites[pc] |= sm;
                        }
                    },
                    else => {},
                }
                const in_loop = pr.pc_loop[pc] >= 0;
                switch (ins.op) {
                    .load_int, .move, .set_field => {},
                    .load_const => {
                        if (!p.constants[ins.b].isInt()) cur_const_i64[ins.a] = null;
                    },
                    .call, .for_prep, .for_loop => {
                        for (0..nregs) |rr| {
                            cur_const_i64[rr] = if (pc > imm_const_pc[rr]) imm_const_i64[rr] else null;
                        }
                    },
                    else => {
                        if (ins.a < 256) cur_const_i64[ins.a] = null;
                    },
                }
                switch (ins.op) {
                    .load_nil => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_nil;
                        if (orMask(&pr.reg_tags[ins.a], m_nil)) changed = true;
                    },
                    .load_bool => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_bool;
                        if (orMask(&pr.reg_tags[ins.a], m_bool)) changed = true;
                    },
                    .load_int => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_i64;
                        cur_const_i64[ins.a] = @as(i64, ins.aux);
                        if (orMask(&pr.reg_tags[ins.a], m_i64)) changed = true;
                    },
                    .load_const => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        const k = p.constants[ins.b];
                        if (k.isNil()) {
                            cur_tags[ins.a] = m_nil;
                            if (orMask(&pr.reg_tags[ins.a], m_nil)) changed = true;
                        } else if (k.isBool()) {
                            cur_tags[ins.a] = m_bool;
                            if (orMask(&pr.reg_tags[ins.a], m_bool)) changed = true;
                        } else if (k.isInt()) {
                            cur_tags[ins.a] = m_i64;
                            cur_const_i64[ins.a] = k.asInt();
                            if (orMask(&pr.reg_tags[ins.a], m_i64)) changed = true;
                            if (!fitsI32(k.asInt()) and pr.reg_narrow_i32[ins.a]) {
                                pr.reg_narrow_i32[ins.a] = false;
                                changed = true;
                            }
                        } else if (k.isFloat()) {
                            prog.uses_floats = true;
                            cur_tags[ins.a] = m_f64;
                            if (orMask(&pr.reg_tags[ins.a], m_f64)) changed = true;
                        } else if (k.isHeap() and k.heapType() == .string) {
                            cur_tags[ins.a] = m_str;
                            if (orMask(&pr.reg_tags[ins.a], m_str)) changed = true;
                        }
                    },
                    .move => {
                        cur_sites[ins.a] = cur_sites[ins.b];
                        cur_tags[ins.a] = cur_tags[ins.b];
                        cur_fns[ins.a] = cur_fns[ins.b];
                        if (orMask(&pr.reg_tags[ins.a], cur_tags[ins.b])) changed = true;
                        cur_const_i64[ins.a] = cur_const_i64[ins.b];
                        if (orU128(&pr.reg_sites[ins.a], cur_sites[ins.b])) changed = true;
                        if (orU64(&pr.reg_fns[ins.a], cur_fns[ins.b])) changed = true;
                        if (pr.reg_builtins[ins.b] != .none and pr.reg_builtins[ins.a] == .none) {
                            pr.reg_builtins[ins.a] = pr.reg_builtins[ins.b];
                            changed = true;
                        }
                        if (!pr.reg_narrow_i32[ins.b] and pr.reg_narrow_i32[ins.a]) {
                            pr.reg_narrow_i32[ins.a] = false;
                            changed = true;
                        }
                        var sm = cur_sites[ins.b];
                        while (sm != 0) {
                            const bit: u7 = @intCast(@ctz(sm));
                            sm &= sm - 1;
                            if (!prog.sites[bit].aliased_reg_move) {
                                prog.sites[bit].aliased_reg_move = true;
                                changed = true;
                            }
                        }
                    },
                    .get_global => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                        const bi = resolveBuiltinGlobal(name);
                        if (bi != .none) {
                            if (pr.reg_builtins[ins.a] != bi) {
                                pr.reg_builtins[ins.a] = bi;
                                changed = true;
                            }
                            switch (bi) {
                                .arg_tbl => {
                                    prog.uses_argv = true;
                                    cur_tags[ins.a] = m_table;
                                    if (orMask(&pr.reg_tags[ins.a], m_table)) changed = true;
                                },
                                .math_tbl => {
                                    prog.uses_math = true;
                                    cur_tags[ins.a] = m_table;
                                    if (orMask(&pr.reg_tags[ins.a], m_table)) changed = true;
                                },
                                .io_tbl => {
                                    cur_tags[ins.a] = m_table;
                                    if (orMask(&pr.reg_tags[ins.a], m_table)) changed = true;
                                },
                                .print_fn => {
                                    prog.uses_print = true;
                                    cur_tags[ins.a] = m_fn | m_builtin;
                                    if (orMask(&pr.reg_tags[ins.a], m_fn | m_builtin)) changed = true;
                                },
                                .tonumber_fn => {
                                    prog.uses_tonumber = true;
                                    cur_tags[ins.a] = m_fn | m_builtin;
                                    if (orMask(&pr.reg_tags[ins.a], m_fn | m_builtin)) changed = true;
                                },
                                else => {
                                    cur_tags[ins.a] = m_fn | m_builtin;
                                    if (orMask(&pr.reg_tags[ins.a], m_fn | m_builtin)) changed = true;
                                },
                            }
                        }
                    },
                    .new_table => {
                        const sid: usize = @intCast(pr.pc_site[pc]);
                        const mask = @as(u128, 1) << @intCast(sid);
                        cur_sites[ins.a] = mask;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_table;
                        if (orMask(&pr.reg_tags[ins.a], m_table)) changed = true;
                        if (orU128(&pr.reg_sites[ins.a], mask)) changed = true;
                    },
                    .closure => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_fn;
                        if (orMask(&pr.reg_tags[ins.a], m_fn)) changed = true;
                        if (findChildProtoId(prog.protos, p.protos[ins.b])) |cid| {
                            const fbit = @as(u64, 1) << @intCast(cid);
                            cur_fns[ins.a] = fbit;
                            if (orU64(&pr.reg_fns[ins.a], fbit)) changed = true;
                            const cp = &prog.protos[cid];
                            for (cp.proto.upvalues, 0..) |uv, ui| {
                                if (uv.in_stack) {
                                    // For a read-only captured binding (not reassigned after `.closure` and
                                    // never mutated by any `.set_upval`), propagate the flow-sensitive value
                                    // at `.closure` (`cur_tags`/`cur_sites`) instead of flow-insensitive
                                    // `pr.reg_tags` (which may include unrelated pre-declaration temporaries!).
                                    var slot_mutated = pr.pc_loop[pc] >= 0;
                                    if (!slot_mutated) {
                                        var k: usize = pc + 1;
                                        while (k < p.code.len) : (k += 1) {
                                            const ki = p.code[k];
                                            if (ki.op == .close_upvalues and ki.a <= uv.index) break;
                                            if (bc_live.mayWrite(ki, @intCast(k), p.code.len, uv.index)) {
                                                slot_mutated = true;
                                                break;
                                            }
                                        }
                                    }
                                    if (!slot_mutated) {
                                        for (prog.protos) |other| {
                                            if (other.parent_id == pr.id) {
                                                for (other.proto.upvalues, 0..) |ouv, oui| {
                                                    if (ouv.in_stack and ouv.index == uv.index and other.upval_written[oui]) {
                                                        slot_mutated = true;
                                                        break;
                                                    }
                                                }
                                            }
                                            if (slot_mutated) break;
                                        }
                                    }
                                    const src_tags = if (slot_mutated) pr.reg_tags[uv.index] else cur_tags[uv.index];
                                    const src_sites = if (slot_mutated) pr.reg_sites[uv.index] else cur_sites[uv.index];
                                    const src_fns = if (slot_mutated) pr.reg_fns[uv.index] else cur_fns[uv.index];
                                    if (orMask(&cp.upval_tags[ui], src_tags)) changed = true;
                                    if (orU128(&cp.upval_sites[ui], src_sites)) changed = true;
                                    if (orU64(&cp.upval_fns[ui], src_fns)) changed = true;
                                    var sm = src_sites;
                                    while (sm != 0) {
                                        const bit: u7 = @intCast(@ctz(sm));
                                        sm &= sm - 1;
                                        prog.sites[bit].escaped_upval = true;
                                    }
                                } else if (uv.index < pr.upval_tags.len) {
                                    if (orMask(&cp.upval_tags[ui], pr.upval_tags[uv.index])) changed = true;
                                    if (orU128(&cp.upval_sites[ui], pr.upval_sites[uv.index])) changed = true;
                                    if (orU64(&cp.upval_fns[ui], pr.upval_fns[uv.index])) changed = true;
                                }
                            }
                        }
                    },
                    .get_upval => {
                        if (ins.b < pr.upval_tags.len) {
                            cur_sites[ins.a] = pr.upval_sites[ins.b];
                            cur_tags[ins.a] = pr.upval_tags[ins.b];
                            cur_fns[ins.a] = pr.upval_fns[ins.b];
                            if (orMask(&pr.reg_tags[ins.a], pr.upval_tags[ins.b])) changed = true;
                            if (orU128(&pr.reg_sites[ins.a], pr.upval_sites[ins.b])) changed = true;
                            if (orU64(&pr.reg_fns[ins.a], pr.upval_fns[ins.b])) changed = true;
                            pr.reg_narrow_i32[ins.a] = false;
                        } else {
                            cur_sites[ins.a] = 0;
                            cur_tags[ins.a] = 0;
                            cur_fns[ins.a] = 0;
                        }
                    },
                    .set_upval => {
                        // VM bytecode encoding: `set_upval` writes `upval[ins.b] = R[ins.a]`!
                        if (ins.b < pr.upval_tags.len) {
                            pr.upval_written[ins.b] = true;
                            const vt = cur_tags[ins.a];
                            const vs = cur_sites[ins.a];
                            const vf = cur_fns[ins.a];
                            if (orMask(&pr.upval_tags[ins.b], vt)) changed = true;
                            if (orU128(&pr.upval_sites[ins.b], vs)) changed = true;
                            if (orU64(&pr.upval_fns[ins.b], vf)) changed = true;
                            // Propagate transitively up the enclosing parent chain to the owning stack slot!
                            var cur_pr: *ProtoInfo = pr;
                            var cur_ui: usize = ins.b;
                            while (cur_pr.parent_id) |pid| {
                                const uv = cur_pr.proto.upvalues[cur_ui];
                                const parent = &prog.protos[pid];
                                if (uv.in_stack and uv.index < parent.reg_tags.len) {
                                    if (orMask(&parent.reg_tags[uv.index], vt)) changed = true;
                                    if (orU128(&parent.reg_sites[uv.index], vs)) changed = true;
                                    if (orU64(&parent.reg_fns[uv.index], vf)) changed = true;
                                    parent.reg_narrow_i32[uv.index] = false;
                                    break;
                                } else if (!uv.in_stack and uv.index < parent.upval_tags.len) {
                                    parent.upval_written[uv.index] = true;
                                    if (orMask(&parent.upval_tags[uv.index], vt)) changed = true;
                                    if (orU128(&parent.upval_sites[uv.index], vs)) changed = true;
                                    if (orU64(&parent.upval_fns[uv.index], vf)) changed = true;
                                    cur_pr = parent;
                                    cur_ui = uv.index;
                                } else break;
                            }
                            var sm = vs;
                            while (sm != 0) {
                                const bit: u7 = @intCast(@ctz(sm));
                                sm &= sm - 1;
                                prog.sites[bit].escaped_upval = true;
                            }
                        }
                    },
                    .get_field => {
                        const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                        const pbi = pr.pc_builtin[pc];
                        const bi = resolveBuiltinField(pbi, fname);
                        if (bi != .none) {
                            cur_sites[ins.a] = 0;
                            cur_fns[ins.a] = 0;
                            if (pr.reg_builtins[ins.a] != bi) {
                                pr.reg_builtins[ins.a] = bi;
                                changed = true;
                            }
                            cur_tags[ins.a] = m_fn | m_builtin;
                            if (orMask(&pr.reg_tags[ins.a], m_fn | m_builtin)) changed = true;
                            if (bi == .io_write) prog.uses_print = true;
                        } else if (pbi == .math_tbl) {
                            cur_sites[ins.a] = 0;
                            cur_fns[ins.a] = 0;
                            if (std.mem.eql(u8, fname, "huge") or std.mem.eql(u8, fname, "pi")) {
                                prog.uses_floats = true;
                                cur_tags[ins.a] = m_f64;
                                if (orMask(&pr.reg_tags[ins.a], m_f64)) changed = true;
                            } else if (std.mem.eql(u8, fname, "maxinteger") or std.mem.eql(u8, fname, "mininteger")) {
                                cur_tags[ins.a] = m_i64;
                                if (orMask(&pr.reg_tags[ins.a], m_i64)) changed = true;
                                pr.reg_narrow_i32[ins.a] = false;
                            } else {
                                return error.Outside;
                            }
                        } else if (pbi == .io_tbl) {
                            return error.Outside;
                        } else if (pbi == .arg_tbl) {
                            cur_sites[ins.a] = 0;
                            cur_fns[ins.a] = 0;
                            cur_tags[ins.a] = m_nil;
                            if (orMask(&pr.reg_tags[ins.a], m_nil)) changed = true;
                        } else if (cur_sites[ins.b] == 0 and (cur_tags[ins.b] & m_str) != 0) {
                            return error.Outside;
                        } else if (prog.internString(fname)) |sid_str| {
                            var sm = cur_sites[ins.b];
                            var got_tags: u8 = 0;
                            var got_sites: u128 = 0;
                            var got_fns: u64 = 0;
                            while (sm != 0) {
                                const bit: u7 = @intCast(@ctz(sm));
                                sm &= sm - 1;
                                const ts = &prog.sites[bit];
                                if (ts.getField(sid_str)) |fs| {
                                    got_tags |= fs.tags;
                                    got_sites |= fs.sites;
                                    got_fns |= fs.fn_mask;
                                } else {
                                    got_tags |= m_nil;
                                }
                                got_tags |= ts.dyn_str_val_tags;
                                got_sites |= ts.dyn_str_val_sites;
                            }
                            if (got_tags == 0 and cur_sites[ins.b] != 0) got_tags = m_nil;
                            cur_sites[ins.a] = got_sites;
                            cur_tags[ins.a] = got_tags;
                            cur_fns[ins.a] = got_fns;
                            if (orMask(&pr.reg_tags[ins.a], got_tags)) changed = true;
                            if (orU128(&pr.reg_sites[ins.a], got_sites)) changed = true;
                            if (orU64(&pr.reg_fns[ins.a], got_fns)) changed = true;
                            pr.reg_narrow_i32[ins.a] = false;
                        }
                    },
                    .set_field => {
                        const fname = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                        if (prog.internString(fname)) |sid_str| {
                            const vt = cur_tags[ins.c];
                            const vs = cur_sites[ins.c];
                            const vf = cur_fns[ins.c];
                            var sm = cur_sites[ins.a];
                            while (sm != 0) {
                                const bit: u7 = @intCast(@ctz(sm));
                                sm &= sm - 1;
                                const ts = &prog.sites[bit];
                                ts.has_field_key = true;
                                const uncond_init = (ts.proto_id == pr.id and pc > ts.pc and pc < ts.init_block_end);
                                if (ts.addField(sid_str, vt, vs, vf, in_loop, uncond_init, cur_const_i64[ins.c])) changed = true;
                                if (orU128(&ts.val_sites, vs)) changed = true;
                                var csm = vs;
                                while (csm != 0) {
                                    const cbit: u7 = @intCast(@ctz(csm));
                                    csm &= csm - 1;
                                    prog.sites[cbit].stored_into_parent = true;
                                    if (orU128(&prog.sites[cbit].parent_sites, @as(u128, 1) << bit)) changed = true;
                                }
                            }
                        }
                    },
                    .get_index => {
                        if (pr.pc_builtin[pc] == .arg_tbl) {
                            cur_sites[ins.a] = 0;
                            cur_fns[ins.a] = 0;
                            cur_tags[ins.a] = m_str | m_nil;
                            prog.uses_argv = true;
                            if (orMask(&pr.reg_tags[ins.a], m_str | m_nil)) changed = true;
                        } else if (cur_sites[ins.b] == 0 and (cur_tags[ins.b] & m_str) != 0) {
                            return error.Outside;
                        } else {
                            var sm = cur_sites[ins.b];
                            var got_tags: u8 = m_nil;
                            var got_sites: u128 = 0;
                            var got_fns: u64 = 0;
                            var all_narrow = true;
                            while (sm != 0) {
                                const bit: u7 = @intCast(@ctz(sm));
                                sm &= sm - 1;
                                const ts = &prog.sites[bit];
                                ts.uses_dyn_index = true;
                                got_tags |= ts.idx_val_tags | ts.dyn_str_val_tags;
                                got_sites |= ts.idx_val_sites | ts.dyn_str_val_sites;
                                got_fns |= ts.idx_fn_mask;
                                if ((pr.reg_tags[ins.c] & m_str) != 0) {
                                    for (ts.fields[0..ts.field_count]) |fs| {
                                        got_tags |= fs.tags;
                                        got_sites |= fs.sites;
                                        got_fns |= fs.fn_mask;
                                    }
                                }
                                if (!ts.idx_narrow_i32) all_narrow = false;
                            }
                            cur_sites[ins.a] = got_sites;
                            cur_tags[ins.a] = got_tags;
                            cur_fns[ins.a] = got_fns;
                            if (orMask(&pr.reg_tags[ins.a], got_tags)) changed = true;
                            if (orU128(&pr.reg_sites[ins.a], got_sites)) changed = true;
                            if (orU64(&pr.reg_fns[ins.a], got_fns)) changed = true;
                            if (!all_narrow and pr.reg_narrow_i32[ins.a]) {
                                pr.reg_narrow_i32[ins.a] = false;
                                changed = true;
                            }
                        }
                    },
                    .set_index => {
                        const kt = cur_tags[ins.b];
                        const ks = cur_sites[ins.b];
                        const vt = cur_tags[ins.c];
                        const vs = cur_sites[ins.c];
                        const vf = cur_fns[ins.c];
                        var sm = cur_sites[ins.a];
                        while (sm != 0) {
                            const bit: u7 = @intCast(@ctz(sm));
                            sm &= sm - 1;
                            const ts = &prog.sites[bit];
                            ts.uses_dyn_index = true;
                            if ((kt & m_i64) != 0) ts.has_int_key = true;
                            if ((kt & ~m_i64) != 0) ts.has_non_int_key = true;
                            if ((kt & ~(m_i64 | m_f64)) != 0) ts.has_non_num_key = true;
                            if ((kt & m_str) != 0) {
                                if (orMask(&ts.dyn_str_val_tags, vt)) changed = true;
                                if (orU128(&ts.dyn_str_val_sites, vs)) changed = true;
                            }
                            if (orMask(&ts.idx_val_tags, vt)) changed = true;
                            if (orMask(&ts.idx_written_tags, vt)) changed = true;
                            if (orU128(&ts.idx_val_sites, vs)) changed = true;
                            if (orU64(&ts.idx_fn_mask, vf)) changed = true;
                            if (orU128(&ts.val_sites, vs)) changed = true;
                            if (orU128(&ts.key_sites, ks)) changed = true;
                            if (!pr.reg_narrow_i32[ins.c] and ts.idx_narrow_i32) {
                                ts.idx_narrow_i32 = false;
                                changed = true;
                            }
                            var csm = vs;
                            while (csm != 0) {
                                const cbit: u7 = @intCast(@ctz(csm));
                                csm &= csm - 1;
                                prog.sites[cbit].stored_into_parent = true;
                                if (orU128(&prog.sites[cbit].parent_sites, @as(u128, 1) << bit)) changed = true;
                            }
                        }
                    },
                    .get_index2 => {
                        cur_tags[ins.a] = m_any;
                        if (orMask(&pr.reg_tags[ins.a], m_any)) changed = true;
                        pr.reg_narrow_i32[ins.a] = false;
                        var got_s: u128 = 0;
                        var got_f: u64 = 0;
                        var sm = cur_sites[ins.b];
                        while (sm != 0) {
                            const bit: u7 = @intCast(@ctz(sm));
                            sm &= sm - 1;
                            prog.sites[bit].uses_dyn_index = true;
                            var mid = prog.sites[bit].val_sites;
                            while (mid != 0) {
                                const mbit: u7 = @intCast(@ctz(mid));
                                mid &= mid - 1;
                                prog.sites[mbit].uses_dyn_index = true;
                                got_s |= prog.sites[mbit].val_sites;
                                got_f |= prog.sites[mbit].idx_fn_mask;
                            }
                        }
                        cur_sites[ins.a] = got_s;
                        cur_fns[ins.a] = got_f;
                        if (orU128(&pr.reg_sites[ins.a], got_s)) changed = true;
                        if (orU64(&pr.reg_fns[ins.a], got_f)) changed = true;
                    },
                    .set_index2 => {
                        const val_r: usize = @intCast(ins.aux);
                        const vs = if (val_r < 256) cur_sites[val_r] else 0;
                        const vt = if (val_r < 256) cur_tags[val_r] else m_any;
                        var sm = cur_sites[ins.a];
                        while (sm != 0) {
                            const bit: u7 = @intCast(@ctz(sm));
                            sm &= sm - 1;
                            prog.sites[bit].uses_dyn_index = true;
                            var mid = prog.sites[bit].val_sites;
                            while (mid != 0) {
                                const mbit: u7 = @intCast(@ctz(mid));
                                mid &= mid - 1;
                                const mts = &prog.sites[mbit];
                                mts.uses_dyn_index = true;
                                mts.has_int_key = true;
                                if (orMask(&mts.idx_val_tags, vt)) changed = true;
                                if (orMask(&mts.idx_written_tags, vt)) changed = true;
                                if (orU128(&mts.idx_val_sites, vs)) changed = true;
                                if (orU128(&mts.val_sites, vs)) changed = true;
                                if (val_r < 256) {
                                    if (orU64(&mts.idx_fn_mask, cur_fns[val_r])) changed = true;
                                }
                                mts.idx_narrow_i32 = false;
                                var csm = vs;
                                while (csm != 0) {
                                    const cbit: u7 = @intCast(@ctz(csm));
                                    csm &= csm - 1;
                                    prog.sites[cbit].stored_into_parent = true;
                                    if (orU128(&prog.sites[cbit].parent_sites, @as(u128, 1) << mbit)) changed = true;
                                }
                            }
                        }
                    },
                    .set_list => {
                        const cnt: usize = ins.b;
                        var sm = cur_sites[ins.c];
                        while (sm != 0) {
                            const bit: u7 = @intCast(@ctz(sm));
                            sm &= sm - 1;
                            const ts = &prog.sites[bit];
                            ts.uses_dyn_index = true;
                            ts.has_int_key = true;
                            for (0..cnt) |k| {
                                const r = ins.a + k;
                                if (r >= pr.reg_tags.len) break;
                                if (orMask(&ts.idx_val_tags, cur_tags[r])) changed = true;
                                if (orMask(&ts.idx_written_tags, cur_tags[r])) changed = true;
                                if (orU128(&ts.idx_val_sites, cur_sites[r])) changed = true;
                                if (orU64(&ts.idx_fn_mask, cur_fns[r])) changed = true;
                                if (orU128(&ts.val_sites, cur_sites[r])) changed = true;
                                if (!pr.reg_narrow_i32[r]) ts.idx_narrow_i32 = false;
                                var csm = cur_sites[r];
                                while (csm != 0) {
                                    const cbit: u7 = @intCast(@ctz(csm));
                                    csm &= csm - 1;
                                    prog.sites[cbit].stored_into_parent = true;
                                    if (orU128(&prog.sites[cbit].parent_sites, @as(u128, 1) << bit)) changed = true;
                                }
                            }
                        }
                    },
                    .add, .sub, .mul, .idiv, .mod => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        const bt = cur_tags[ins.b];
                        const ct = cur_tags[ins.c];
                        var ot: u8 = 0;
                        if (bt != 0 and ct != 0) {
                            if ((bt & m_f64) != 0 or (ct & m_f64) != 0) {
                                ot |= m_f64;
                                prog.uses_floats = true;
                            }
                            if ((bt & m_i64) != 0 and (ct & m_i64) != 0) ot |= m_i64;
                        }
                        cur_tags[ins.a] = ot;
                        if (orMask(&pr.reg_tags[ins.a], ot)) changed = true;
                        if (pr.reg_narrow_i32[ins.a]) {
                            pr.reg_narrow_i32[ins.a] = false;
                            changed = true;
                        }
                    },
                    .div, .pow, .div_rk, .pow_rk, .div_kr, .pow_kr => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_f64;
                        prog.uses_floats = true;
                        if (orMask(&pr.reg_tags[ins.a], m_f64)) changed = true;
                        pr.reg_narrow_i32[ins.a] = false;
                    },
                    .add_rk, .sub_rk, .mul_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .idiv_kr, .mod_kr => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        const bt = cur_tags[ins.b];
                        const k = p.constants[ins.c];
                        var ot: u8 = 0;
                        if (k.isFloat()) {
                            ot |= m_f64;
                            prog.uses_floats = true;
                        } else if (bt != 0) {
                            if ((bt & m_f64) != 0) {
                                ot |= m_f64;
                                prog.uses_floats = true;
                            }
                            if (k.isInt() and (bt & m_i64) != 0) ot |= m_i64;
                        }
                        cur_tags[ins.a] = ot;
                        if (orMask(&pr.reg_tags[ins.a], ot)) changed = true;
                        if (pr.reg_narrow_i32[ins.a]) {
                            pr.reg_narrow_i32[ins.a] = false;
                            changed = true;
                        }
                    },
                    .band, .bor, .bxor, .shl, .shr, .sar, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .bnot => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_i64;
                        if (orMask(&pr.reg_tags[ins.a], m_i64)) changed = true;
                        pr.reg_narrow_i32[ins.a] = false;
                    },
                    .len => {
                        var lsm = cur_sites[ins.b];
                        while (lsm != 0) {
                            const lbit: u7 = @intCast(@ctz(lsm));
                            lsm &= lsm - 1;
                            prog.sites[lbit].uses_dyn_index = true;
                        }
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_i64;
                        if (orMask(&pr.reg_tags[ins.a], m_i64)) changed = true;
                        pr.reg_narrow_i32[ins.a] = false;
                    },
                    .neg => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        const bt = cur_tags[ins.b];
                        const ot = bt & m_num;
                        cur_tags[ins.a] = ot;
                        if (orMask(&pr.reg_tags[ins.a], ot)) changed = true;
                        pr.reg_narrow_i32[ins.a] = false;
                    },
                    .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .not => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        cur_tags[ins.a] = m_bool;
                        if (orMask(&pr.reg_tags[ins.a], m_bool)) changed = true;
                    },
                    .for_prep => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        if (ins.a + 1 < 256) {
                            cur_sites[ins.a + 1] = 0;
                            cur_fns[ins.a + 1] = 0;
                        }
                        if (ins.a + 2 < 256) {
                            cur_sites[ins.a + 2] = 0;
                            cur_fns[ins.a + 2] = 0;
                        }
                        if (ins.a + 3 < 256) {
                            cur_sites[ins.a + 3] = 0;
                            cur_fns[ins.a + 3] = 0;
                        }
                        const it = cur_tags[ins.a] | cur_tags[ins.a + 2];
                        var lt: u8 = 0;
                        if ((it & m_f64) != 0) {
                            lt |= m_f64;
                            prog.uses_floats = true;
                        }
                        if ((it & m_i64) != 0 or it == 0) lt |= m_i64;
                        cur_tags[ins.a] = lt;
                        if (ins.a + 3 < 256) cur_tags[ins.a + 3] = lt;
                        if (orMask(&pr.reg_tags[ins.a], lt)) changed = true;
                        if (orMask(&pr.reg_tags[ins.a + 3], lt)) changed = true;
                        pr.reg_narrow_i32[ins.a + 3] = false;
                        for (pr.loops) |*lp| {
                            if (lp.kind == .for_num and lp.header_pc == pc) {
                                if (cur_tags[ins.a] == m_i64 and cur_tags[ins.a + 2] == m_i64) {
                                    lp.init_step_seen = true;
                                } else if ((it & ~m_i64) != 0) {
                                    lp.init_step_may_float = true;
                                }
                                break;
                            }
                        }
                    },
                    .call => {
                        const base = ins.a;
                        const nargs: usize = blk_na: {
                            if (ins.b != bc.all_results) break :blk_na ins.b;
                            if (pc > 0) {
                                const prev = p.code[pc - 1];
                                if (prev.op == .call and prev.c == bc.all_results and prev.a > base) {
                                    const pbi = pr.pc_builtin[pc - 1];
                                    const prev_max: usize = if (pbi != .none)
                                        (switch (pbi) {
                                            .print_fn, .io_write, .error_fn => @as(usize, 0),
                                            else => @as(usize, 1),
                                        })
                                    else pblk: {
                                        var pm = pr.pc_call_fns[pc - 1];
                                        var mx: usize = 0;
                                        while (pm != 0) {
                                            const pid: u6 = @intCast(@ctz(pm));
                                            pm &= pm - 1;
                                            mx = @max(mx, @as(usize, prog.protos[pid].ret_count_max));
                                        }
                                        break :pblk @max(mx, 1);
                                    };
                                    break :blk_na (@as(usize, prev.a) + prev_max) - (@as(usize, base) + 1);
                                }
                            }
                            break :blk_na 0;
                        };
                        const nres: usize = ins.c;
                        const bi = pr.pc_builtin[pc];
                        if (bi != .none) {
                            if (nres >= 1 and base < 256) {
                                cur_sites[base] = 0;
                                cur_fns[base] = 0;
                            }
                            if (bi == .tonumber_fn) {
                                prog.uses_tonumber = true;
                                prog.uses_floats = true;
                                if (nres >= 1 and base < pr.reg_tags.len) {
                                    cur_tags[base] = m_i64 | m_f64 | m_nil;
                                    if (orMask(&pr.reg_tags[base], m_i64 | m_f64 | m_nil)) changed = true;
                                    pr.reg_narrow_i32[base] = false;
                                }
                            } else if (bi == .math_floor or bi == .math_ceil) {
                                prog.uses_math = true;
                                if (nres >= 1 and base < pr.reg_tags.len) {
                                    cur_tags[base] = m_i64 | m_f64;
                                    if (orMask(&pr.reg_tags[base], m_i64 | m_f64)) changed = true;
                                    pr.reg_narrow_i32[base] = false;
                                }
                            } else if (bi == .math_sqrt or bi == .math_fmod) {
                                prog.uses_math = true;
                                prog.uses_floats = true;
                                if (nres >= 1 and base < pr.reg_tags.len) {
                                    cur_tags[base] = m_f64;
                                    if (orMask(&pr.reg_tags[base], m_f64)) changed = true;
                                    pr.reg_narrow_i32[base] = false;
                                }
                            } else if (bi == .math_abs or bi == .math_min or bi == .math_max) {
                                prog.uses_math = true;
                                var mt: u8 = 0;
                                for (0..nargs) |ai| {
                                    if (base + 1 + ai < 256) mt |= cur_tags[base + 1 + ai];
                                }
                                if (nres >= 1 and base < pr.reg_tags.len) {
                                    cur_tags[base] = mt & m_num;
                                    if (orMask(&pr.reg_tags[base], mt & m_num)) changed = true;
                                    pr.reg_narrow_i32[base] = false;
                                }
                            } else if (bi == .type_fn) {
                                if (nres >= 1 and base < pr.reg_tags.len) {
                                    cur_tags[base] = m_str;
                                    if (orMask(&pr.reg_tags[base], m_str)) changed = true;
                                }
                            } else if (bi == .print_fn or bi == .io_write) {
                                prog.uses_print = true;
                                for (0..nargs) |ai| {
                                    const arg_r = base + 1 + ai;
                                    if (arg_r >= 256) break;
                                    var psm = cur_sites[arg_r];
                                    while (psm != 0) {
                                        const pbit: u7 = @intCast(@ctz(psm));
                                        psm &= psm - 1;
                                        prog.sites[pbit].uses_dyn_index = true;
                                    }
                                }
                            }
                        } else {
                            // Flow-sensitive callee mask at this `.call` PC (prevents temp-register reuse
                            // across sequential helper calls from fabricating phantom multi-target dispatches!).
                            const call_fm = if (base < nregs and pr.is_captured[base]) pr.reg_fns[base] else cur_fns[base];
                            if (orU64(&pr.pc_call_fns[pc], call_fm)) changed = true;
                            // Step 1: Propagate pre-call arguments to every possible callee BEFORE clobbering
                            // result slots `base .. base + nres - 1` (multi-return calls overlap `base + 1..`!).
                            {
                                var fm_arg = call_fm;
                                while (fm_arg != 0) {
                                    const cid: u6 = @intCast(@ctz(fm_arg));
                                    fm_arg &= fm_arg - 1;
                                    const cp = &prog.protos[cid];
                                    for (0..@min(nargs, @as(usize, cp.proto.num_params))) |ai| {
                                        const ar = base + 1 + ai;
                                        if (ar >= pr.reg_tags.len) break;
                                        if (orMask(&cp.reg_tags[ai], cur_tags[ar])) changed = true;
                                        if (orU128(&cp.reg_sites[ai], cur_sites[ar])) changed = true;
                                        if (orU64(&cp.reg_fns[ai], cur_fns[ar])) changed = true;
                                        if (!pr.reg_narrow_i32[ar] and cp.reg_narrow_i32[ai]) {
                                            cp.reg_narrow_i32[ai] = false;
                                            changed = true;
                                        }
                                        var sm = cur_sites[ar];
                                        while (sm != 0) {
                                            const bit: u7 = @intCast(@ctz(sm));
                                            sm &= sm - 1;
                                            prog.sites[bit].escaped_call_arg = true;
                                        }
                                    }
                                    if (nargs < cp.proto.num_params) {
                                        for (nargs..cp.proto.num_params) |mi| {
                                            if (mi < cp.reg_tags.len) {
                                                if (orMask(&cp.reg_tags[mi], m_nil)) changed = true;
                                                cp.reg_narrow_i32[mi] = false;
                                            }
                                        }
                                    }
                                }
                                // NOTE: Do NOT poison `uses_dyn_index` when `call_fm == 0` inside Pass 1!
                                // Callback parameters, table-field callees, closure tables, and forward-declared
                                // helpers resolve on iteration 1+; truly-unknown callees are handled AFTER Pass 1 converges.
                            }
                            // Step 2: Clear result slots (and overwritten arg slots when `nres == all_results`!)
                            // BEFORE merging callee return summaries so `print(..., helper(rec))` never sees
                            // stale argument table sites left behind in `base + 1..`!
                            const clear_cnt: usize = if (nres != bc.all_results) nres else blk_cc: {
                                var mx: usize = @max(@as(usize, 1), nargs + 1);
                                var cfm = call_fm;
                                while (cfm != 0) {
                                    const cid: u6 = @intCast(@ctz(cfm));
                                    cfm &= cfm - 1;
                                    mx = @max(mx, @as(usize, prog.protos[cid].ret_count_max));
                                }
                                break :blk_cc mx;
                            };
                            for (0..clear_cnt) |ri| {
                                if (base + ri < 256) {
                                    cur_sites[base + ri] = 0;
                                    cur_tags[base + ri] = 0;
                                    cur_fns[base + ri] = 0;
                                }
                            }
                            var fm = call_fm;
                            while (fm != 0) {
                                const cid: u6 = @intCast(@ctz(fm));
                                fm &= fm - 1;
                                const cp = &prog.protos[cid];
                                const out_cnt = if (nres == bc.all_results) @as(usize, @max(1, cp.ret_count_max)) else nres;
                                for (0..out_cnt) |ri| {
                                    if (base + ri >= pr.reg_tags.len) break;
                                    const r_tags = cp.retSlotTags(ri);
                                    const r_sites = cp.retSlotSites(ri);
                                    const r_fns = cp.retSlotFns(ri);
                                    const extra_nil: u8 = if (cp.ret_count_min != 255 and ri >= cp.ret_count_min) m_nil else 0;
                                    cur_sites[base + ri] |= r_sites;
                                    cur_fns[base + ri] |= r_fns;
                                    cur_tags[base + ri] |= r_tags | extra_nil;
                                    if (orMask(&pr.reg_tags[base + ri], r_tags | extra_nil)) changed = true;
                                    if (orU128(&pr.reg_sites[base + ri], r_sites)) changed = true;
                                    if (orU64(&pr.reg_fns[base + ri], r_fns)) changed = true;
                                    pr.reg_narrow_i32[base + ri] = false;
                                }
                            }
                            // NOTE: Do NOT poison result slots with `m_any` while `call_fm == 0` during Pass 1;
                            // post-convergence pass handles truly-unknown dynamic callees cleanly.
                        }
                    },
                    .ret => {
                        const rcnt: usize = ins.b;
                        if (rcnt == bc.all_results) {
                            var resolved_tail = false;
                            if (pc > 0) {
                                const prev = p.code[pc - 1];
                                if (prev.op == .call and prev.c == bc.all_results and prev.a >= ins.a) {
                                    const prefix: usize = prev.a - ins.a;
                                    for (0..prefix) |ri| {
                                        const r = ins.a + ri;
                                        if (r >= pr.reg_tags.len) break;
                                        if (orMask(&pr.ret_tags, cur_tags[r])) changed = true;
                                        if (orU128(&pr.ret_sites, cur_sites[r])) changed = true;
                                        if (orU64(&pr.ret_fns, cur_fns[r])) changed = true;
                                        if (ri < pr.ret_pos_tags.len) {
                                            if (orMask(&pr.ret_pos_tags[ri], cur_tags[r])) changed = true;
                                            if (orU128(&pr.ret_pos_sites[ri], cur_sites[r])) changed = true;
                                            if (orU64(&pr.ret_pos_fns[ri], cur_fns[r])) changed = true;
                                        }
                                        var sm = cur_sites[r];
                                        while (sm != 0) {
                                            const bit: u7 = @intCast(@ctz(sm));
                                            sm &= sm - 1;
                                            prog.sites[bit].escaped_ret = true;
                                        }
                                    }
                                    const pbi = pr.pc_builtin[pc - 1];
                                    if (pbi != .none) {
                                        const bcnt: usize = switch (pbi) {
                                            .print_fn, .io_write, .error_fn => 0,
                                            else => 1,
                                        };
                                        const tot8: u8 = @intCast(@min(prefix + bcnt, 16));
                                        if (tot8 > pr.ret_count_max) {
                                            pr.ret_count_max = tot8;
                                            changed = true;
                                        }
                                        if (tot8 < pr.ret_count_min) {
                                            pr.ret_count_min = tot8;
                                            changed = true;
                                        }
                                        if (bcnt > 0 and prev.a < pr.reg_tags.len) {
                                            if (orMask(&pr.ret_tags, cur_tags[prev.a])) changed = true;
                                            if (prefix < pr.ret_pos_tags.len) {
                                                if (orMask(&pr.ret_pos_tags[prefix], cur_tags[prev.a])) changed = true;
                                            }
                                        } else if (tot8 == 0) {
                                            if (orMask(&pr.ret_tags, m_nil)) changed = true;
                                            if (orMask(&pr.ret_pos_tags[0], m_nil)) changed = true;
                                        }
                                        resolved_tail = true;
                                    } else {
                                        var pm = pr.pc_call_fns[pc - 1];
                                        if (pm != 0) {
                                            var cmin: u8 = 255;
                                            var cmax: u8 = 0;
                                            while (pm != 0) {
                                                const cid: u6 = @intCast(@ctz(pm));
                                                pm &= pm - 1;
                                                const cp = &prog.protos[cid];
                                                if (cp.ret_count_min != 255) {
                                                    cmin = @min(cmin, cp.ret_count_min);
                                                    cmax = @max(cmax, cp.ret_count_max);
                                                }
                                                if (orMask(&pr.ret_tags, cp.ret_tags)) changed = true;
                                                if (orU128(&pr.ret_sites, cp.ret_sites)) changed = true;
                                                if (orU64(&pr.ret_fns, cp.ret_fns)) changed = true;
                                                if (!cp.ret_pos_exact) pr.ret_pos_exact = false;
                                                const tail_cnt: usize = @max(@as(usize, 1), @as(usize, cp.ret_count_max));
                                                for (0..tail_cnt) |ti| {
                                                    if (prefix + ti < pr.ret_pos_tags.len) {
                                                        if (orMask(&pr.ret_pos_tags[prefix + ti], cp.retSlotTags(ti))) changed = true;
                                                        if (orU128(&pr.ret_pos_sites[prefix + ti], cp.retSlotSites(ti))) changed = true;
                                                        if (orU64(&pr.ret_pos_fns[prefix + ti], cp.retSlotFns(ti))) changed = true;
                                                    }
                                                }
                                            }
                                            if (cmin != 255) {
                                                const tot_min: u8 = @intCast(@min(prefix + @as(usize, cmin), 16));
                                                const tot_max: u8 = @intCast(@min(prefix + @as(usize, cmax), 16));
                                                if (tot_max > pr.ret_count_max) {
                                                    pr.ret_count_max = tot_max;
                                                    changed = true;
                                                }
                                                if (tot_min < pr.ret_count_min) {
                                                    pr.ret_count_min = tot_min;
                                                    changed = true;
                                                }
                                            }
                                            resolved_tail = true;
                                        } else {
                                            // Wait for `pc_call_fns[pc - 1]` to converge on next iter!
                                            resolved_tail = true;
                                        }
                                    }
                                }
                            }
                            if (!resolved_tail) {
                                pr.ret_pos_exact = false;
                                if (pr.ret_count_min != 0) {
                                    pr.ret_count_min = 0;
                                    changed = true;
                                }
                                if (orMask(&pr.ret_tags, m_any)) changed = true;
                            }
                        } else {
                            const rc8: u8 = @intCast(@min(rcnt, 16));
                            if (rc8 > pr.ret_count_max) {
                                pr.ret_count_max = rc8;
                                changed = true;
                            }
                            if (rc8 < pr.ret_count_min) {
                                pr.ret_count_min = rc8;
                                changed = true;
                            }
                            if (rcnt == 0) {
                                if (orMask(&pr.ret_tags, m_nil)) changed = true;
                                if (orMask(&pr.ret_pos_tags[0], m_nil)) changed = true;
                            } else {
                                for (0..rcnt) |ri| {
                                    const r = ins.a + ri;
                                    if (r >= pr.reg_tags.len) break;
                                    if (orMask(&pr.ret_tags, cur_tags[r])) changed = true;
                                    if (orU128(&pr.ret_sites, cur_sites[r])) changed = true;
                                    if (orU64(&pr.ret_fns, cur_fns[r])) changed = true;
                                    if (ri < pr.ret_pos_tags.len) {
                                        if (orMask(&pr.ret_pos_tags[ri], cur_tags[r])) changed = true;
                                        if (orU128(&pr.ret_pos_sites[ri], cur_sites[r])) changed = true;
                                        if (orU64(&pr.ret_pos_fns[ri], cur_fns[r])) changed = true;
                                    }
                                    var sm = cur_sites[r];
                                    while (sm != 0) {
                                        const bit: u7 = @intCast(@ctz(sm));
                                        sm &= sm - 1;
                                        prog.sites[bit].escaped_ret = true;
                                    }
                                }
                            }
                        }
                    },
                    .for_loop => {
                        cur_sites[ins.a] = 0;
                        cur_fns[ins.a] = 0;
                        if (ins.a + 1 < 256) {
                            cur_sites[ins.a + 1] = 0;
                            cur_fns[ins.a + 1] = 0;
                        }
                        if (ins.a + 2 < 256) {
                            cur_sites[ins.a + 2] = 0;
                            cur_fns[ins.a + 2] = 0;
                        }
                        if (ins.a + 3 < 256) {
                            cur_sites[ins.a + 3] = 0;
                            cur_fns[ins.a + 3] = 0;
                        }
                    },
                    else => {},
                }
                if (ins.a < nregs) {
                    const da = if (pr.is_captured[ins.a]) pr.reg_tags[ins.a] else cur_tags[ins.a];
                    pr.pc_def_tags[pc] |= da;
                }

                // Propagate `cur_sites` along outgoing CFG edges into successor `join_in` blocks
                if (pj.num_joins > 0) {
                    const is_branch = switch (ins.op) {
                        .jmp,
                        .jmp_if_true,
                        .jmp_if_false,
                        .jmp_if_not_nil,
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
                        .for_prep,
                        .for_loop,
                        => true,
                        else => false,
                    };
                    if (is_branch) {
                        const tgt = cfg.jumpTarget(ins, pc);
                        if (tgt < p.code.len and pj.pc_to_join[tgt] >= 0) {
                            const ju_t: usize = @intCast(pj.pc_to_join[tgt]);
                            if (!pj.join_reached[ju_t]) {
                                pj.join_reached[ju_t] = true;
                                changed = true;
                            }
                            const base_t: usize = ju_t * pj.nregs;
                            for (0..nregs) |r| {
                                if (orU128(&pj.join_in[base_t + r], cur_sites[r])) changed = true;
                                if (orMask(&pj.join_tags[base_t + r], cur_tags[r])) changed = true;
                                if (orU64(&pj.join_fns[base_t + r], cur_fns[r])) changed = true;
                            }
                        }
                    }
                    const falls_through = (ins.op != .jmp and ins.op != .ret and ins.op != .halt);
                    if (falls_through and pc + 1 < p.code.len and pj.pc_to_join[pc + 1] >= 0) {
                        const ju_n: usize = @intCast(pj.pc_to_join[pc + 1]);
                        if (!pj.join_reached[ju_n]) {
                            pj.join_reached[ju_n] = true;
                            changed = true;
                        }
                        const base_n: usize = ju_n * pj.nregs;
                        for (0..nregs) |r| {
                            if (orU128(&pj.join_in[base_n + r], cur_sites[r])) changed = true;
                            if (orMask(&pj.join_tags[base_n + r], cur_tags[r])) changed = true;
                            if (orU64(&pj.join_fns[base_n + r], cur_fns[r])) changed = true;
                        }
                    }
                }
                if (ins.op == .jmp or ins.op == .ret or ins.op == .halt) {
                    reachable = false;
                }
            }
            if (reachable) {
                if (pr.ret_count_min != 0) {
                    pr.ret_count_min = 0;
                    changed = true;
                }
                if (orMask(&pr.ret_tags, m_nil)) changed = true;
            }
        }
    }
    prog.type_iters = iter;

    // Post-Pass-1 sound fallback ONLY for truly-unknown dynamic call sites (still `pc_call_fns == 0` after convergence),
    // plus exact `min_call_args` accounting across all static callers for each proto.
    var any_unknown_call = false;
    for (prog.protos) |*pr| {
        const p = pr.proto;
        for (p.code, 0..) |ins, pc| {
            if (ins.op == .call and pr.pc_builtin[pc] == .none) {
                const fm = pr.pc_call_fns[pc];
                if (fm == 0) {
                    any_unknown_call = true;
                    const base = ins.a;
                    const nargs: usize = if (ins.b == bc.all_results) 0 else ins.b;
                    for (0..nargs) |ai| {
                        const ar = base + 1 + ai;
                        if (ar >= pr.reg_sites.len) break;
                        var usm = pr.reg_sites[ar];
                        while (usm != 0) {
                            const ubit: u7 = @intCast(@ctz(usm));
                            usm &= usm - 1;
                            prog.sites[ubit].uses_dyn_index = true;
                        }
                    }
                    const nres: usize = ins.c;
                    if (nres > 0) {
                        const out_cnt = if (nres == bc.all_results) 1 else nres;
                        for (0..out_cnt) |ri| {
                            if (base + ri < pr.reg_tags.len) {
                                pr.reg_tags[base + ri] = m_any;
                                pr.reg_narrow_i32[base + ri] = false;
                            }
                        }
                    }
                } else {
                    var eff_min_args: ?u16 = null;
                    if (ins.b != bc.all_results) {
                        eff_min_args = ins.b;
                    } else if (pc > 0) {
                        const prev = p.code[pc - 1];
                        if (prev.op == .call and prev.c == bc.all_results and prev.a > ins.a) {
                            const pbi = pr.pc_builtin[pc - 1];
                            if (pbi != .none) {
                                const bc_n: u16 = switch (pbi) {
                                    .print_fn, .io_write, .error_fn => 0,
                                    else => 1,
                                };
                                eff_min_args = (prev.a + bc_n) - (ins.a + 1);
                            } else {
                                var pm = pr.pc_call_fns[pc - 1];
                                var mn: u16 = std.math.maxInt(u16);
                                while (pm != 0) {
                                    const pid: u6 = @intCast(@ctz(pm));
                                    pm &= pm - 1;
                                    const c_min = prog.protos[pid].ret_count_min;
                                    if (c_min == 255) {
                                        mn = 0;
                                    } else {
                                        mn = @min(mn, @as(u16, c_min));
                                    }
                                }
                                if (mn != std.math.maxInt(u16)) {
                                    eff_min_args = (prev.a + mn) - (ins.a + 1);
                                }
                            }
                        }
                    }
                    var m = fm;
                    while (m != 0) {
                        const cid: u6 = @intCast(@ctz(m));
                        m &= m - 1;
                        if (eff_min_args) |ma| {
                            if (ma < prog.protos[cid].min_call_args) prog.protos[cid].min_call_args = ma;
                        } else {
                            prog.protos[cid].has_unknown_caller = true;
                        }
                    }
                }
            } else if (ins.op == .ret and ins.b == bc.all_results and pc > 0) {
                const prev = p.code[pc - 1];
                if (prev.op == .call and prev.c == bc.all_results and pr.pc_builtin[pc - 1] == .none and pr.pc_call_fns[pc - 1] == 0) {
                    pr.ret_count_min = 0;
                    pr.ret_tags |= m_any;
                    pr.ret_pos_exact = false;
                }
            }
        }
    }
    if (any_unknown_call) {
        for (prog.protos) |*pr| {
            pr.has_unknown_caller = true;
            if (pr.id > 0) {
                for (0..@min(@as(usize, pr.proto.num_params), pr.reg_tags.len)) |r| {
                    pr.reg_tags[r] = m_any;
                    pr.reg_narrow_i32[r] = false;
                }
            }
        }
        // Propagate unknown-call `m_any` conservatively to per-PC operand masks in any proto with unknown calls.
        for (prog.protos) |*pr| {
            for (pr.proto.code, 0..) |ins, pc| {
                if (ins.a < pr.reg_tags.len and pr.reg_tags[ins.a] == m_any) pr.pc_a_tags[pc] = m_any;
                if (ins.b < pr.reg_tags.len and pr.reg_tags[ins.b] == m_any) pr.pc_b_tags[pc] = m_any;
                if (ins.c < pr.reg_tags.len and pr.reg_tags[ins.c] == m_any) pr.pc_c_tags[pc] = m_any;
            }
        }
    }

    // Pass 2: Explicit cycle refusal on the static table-reference graph (ZERO GC!)
    const ns = prog.sites.len;
    if (ns > 0) {
        var reach: [cfg.max_sites]u128 = @splat(0);
        for (prog.sites, 0..) |ts, i| {
            reach[i] = ts.val_sites | ts.key_sites;
            if (ts.field_count > prog.max_fields_seen) prog.max_fields_seen = ts.field_count;
            if (ts.has_int_key and !ts.has_non_num_key and !ts.has_field_key) prog.uses_dense_array = true;
            if (ts.has_field_key and !ts.has_non_int_key) prog.uses_records = true;
            if (ts.has_non_num_key or ts.overflow_fields or (ts.has_field_key and ts.has_int_key)) prog.uses_dynamic_table = true;
        }
        // Floyd-Warshall bitset closure: O(ns^2) with u128 ops (~microseconds for ns<=128)
        for (0..ns) |k| {
            const kbit: u128 = @as(u128, 1) << @intCast(k);
            for (0..ns) |i| {
                if ((reach[i] & kbit) != 0) reach[i] |= reach[k];
            }
        }
        for (prog.sites, 0..) |ts, i| {
            if ((reach[i] & (@as(u128, 1) << @intCast(i))) != 0) {
                failure.* = .{ .line = ts.line, .op = "cyclic table reference" };
                return error.UnprovedTableLifetime;
            }
        }

        var all_key_sites: u128 = 0;
        for (prog.sites) |ts| {
            all_key_sites |= ts.key_sites;
        }

        // G4 Step 2a: Closed-shape flat record layout proof + alias-closure fixed point FIRST!
        // Propagate immutable compile-time integer constant upvalues (e.g. `local m = 256` captured by helper)
        for (prog.protos[1..]) |*cp| {
            const pid = cp.parent_id orelse continue;
            const parent = &prog.protos[pid];
            const pp = parent.proto;
            for (cp.proto.upvalues, 0..) |uv, ui| {
                if (cp.upval_written[ui] or !uv.in_stack) continue;
                if (uv.index < pp.num_params) continue;
                // Ensure no sibling closure writes this parent slot
                var any_uv_write = false;
                for (prog.protos[1..]) |other| {
                    if (other.parent_id != cp.parent_id) continue;
                    for (other.proto.upvalues, 0..) |ouv, oui| {
                        if (ouv.in_stack and ouv.index == uv.index and other.upval_written[oui]) {
                            any_uv_write = true;
                            break;
                        }
                    }
                    if (any_uv_write) break;
                }
                if (any_uv_write) continue;
                // Find the last write to uv.index before the first `.closure` of cp, with ZERO writes at/after it.
                // (Slots may have been used as call temporaries earlier before the local binding was initialized.)
                var first_cl_pc: usize = pp.code.len;
                for (pp.code, 0..) |pins, ppc| {
                    if (pins.op == .closure and pins.b < pp.protos.len) {
                        if (findChildProtoId(prog.protos, pp.protos[pins.b])) |cid| {
                            if (cid == cp.id and ppc < first_cl_pc) first_cl_pc = ppc;
                        }
                    }
                }
                if (first_cl_pc >= pp.code.len) continue;
                var def_pc: ?usize = null;
                var const_val: ?i64 = null;
                var written_after = false;
                for (pp.code, 0..) |pins, ppc| {
                    if (bc_live.mayWrite(pins, @intCast(ppc), pp.code.len, uv.index)) {
                        if (ppc >= first_cl_pc) {
                            written_after = true;
                            break;
                        }
                        def_pc = ppc;
                        if (pins.op == .load_int) {
                            const_val = pins.aux;
                        } else if (pins.op == .load_const and pins.b < pp.constants.len and pp.constants[pins.b].isInt()) {
                            const_val = pp.constants[pins.b].asInt();
                        } else {
                            const_val = null;
                        }
                    }
                }
                if (written_after or def_pc == null or const_val == null) continue;
                const dpc = def_pc.?;
                if (parent.pc_loop[dpc] >= 0) continue;
                // Require dpc to dominate all code after it: no branch in 0..dpc jumps past dpc, and no backward jump
                // from >= dpc returns to < dpc (so earlier temp writes before dpc can never re-execute).
                var dominates = true;
                for (pp.code, 0..) |pre_ins, pre_pc| {
                    switch (pre_ins.op) {
                        .ret => if (pre_pc < dpc) {
                            dominates = false;
                            break;
                        },
                        .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_n, .jeq_s, .jeq_p, .for_prep, .for_loop => {
                            const tgt = cfg.jumpTarget(pre_ins, pre_pc);
                            if (pre_pc < dpc and tgt > dpc) {
                                dominates = false;
                                break;
                            }
                            if (pre_pc >= dpc and tgt < dpc) {
                                dominates = false;
                                break;
                            }
                        },
                        else => {},
                    }
                }
                if (dominates) cp.upval_const_i64[ui] = const_val;
            }
        }
        var uv_c_changed = true;
        while (uv_c_changed) {
            uv_c_changed = false;
            for (prog.protos[1..]) |*cp| {
                const pid = cp.parent_id orelse continue;
                const parent = &prog.protos[pid];
                for (cp.proto.upvalues, 0..) |uv, ui| {
                    if (cp.upval_written[ui] or uv.in_stack or cp.upval_const_i64[ui] != null) continue;
                    if (uv.index < parent.upval_const_i64.len) {
                        if (parent.upval_const_i64[uv.index]) |cv| {
                            cp.upval_const_i64[ui] = cv;
                            uv_c_changed = true;
                        }
                    }
                }
            }
        }

        // Allows records stored into parent arrays/records (`rows[i] = { x=..., y=... }`) AND
        // context/state records holding arrays/sub-records (`ctx = { a = a, b = b, k = 3 }`).
        for (prog.sites, 0..) |*ts, si| {
            const bit: u128 = @as(u128, 1) << @intCast(si);
            const pure_flat = ts.field_count >= 1 and
                !ts.overflow_fields and
                !ts.has_int_key and
                !ts.has_non_int_key and
                !ts.uses_dyn_index and
                ts.dyn_str_val_tags == 0 and
                ts.key_sites == 0 and
                (all_key_sites & bit) == 0;
            if (pure_flat) {
                // Insertion sort fields[0..field_count] by str_id
                const fc: usize = ts.field_count;
                for (1..fc) |fi| {
                    const key = ts.fields[fi];
                    var j: usize = fi;
                    while (j > 0 and ts.fields[j - 1].str_id > key.str_id) : (j -= 1) {
                        ts.fields[j] = ts.fields[j - 1];
                    }
                    ts.fields[j] = key;
                }
                ts.is_flat_record = true;
            }
        }
        var flat_changed = true;
        var flat_iter: usize = 0;
        while (flat_changed and flat_iter < 16) : (flat_iter += 1) {
            flat_changed = false;
            for (prog.protos) |pr| {
                for (pr.proto.code, 0..) |ins, pc| {
                    if (ins.op == .get_field or ins.op == .set_field or ins.op == .get_index or ins.op == .set_index or ins.op == .get_index2 or ins.op == .set_index2) {
                        if (reconcileFlatMask(prog.sites, pr.pc_tbl_sites[pc])) flat_changed = true;
                    }
                }
                const np: usize = @min(@as(usize, pr.proto.num_params), pr.reg_sites.len);
                for (pr.reg_sites[0..np]) |m| {
                    if (reconcileFlatMask(prog.sites, m)) flat_changed = true;
                }
                for (pr.upval_sites) |m| {
                    if (reconcileFlatMask(prog.sites, m)) flat_changed = true;
                }
                if (pr.ret_pos_exact) {
                    for (pr.ret_pos_sites) |m| {
                        if (reconcileFlatMask(prog.sites, m)) flat_changed = true;
                    }
                } else {
                    if (reconcileFlatMask(prog.sites, pr.ret_sites)) flat_changed = true;
                }
            }
            for (prog.sites) |ts| {
                if (reconcileFlatMask(prog.sites, ts.idx_val_sites)) flat_changed = true;
                if (reconcileFlatMask(prog.sites, ts.dyn_str_val_sites)) flat_changed = true;
                for (ts.fields[0..ts.field_count]) |fs| {
                    if (reconcileFlatMask(prog.sites, fs.sites)) flat_changed = true;
                }
            }
        }

        // Step 2b: Deterministic lifetime classification SECOND (flat records never get TableHdr owns_children/table_drop!)
        for (prog.sites) |*ts| {
            if (ts.loop_id != null and !ts.escaped_ret and !ts.escaped_upval and !ts.stored_into_parent and !ts.aliased_reg_move) {
                ts.lifetime = .loop_scratch;
            } else if (!ts.is_flat_record and ts.stored_into_parent and !ts.escaped_ret and !ts.escaped_upval and @popCount(ts.parent_sites) == 1) {
                const pbit: u7 = @intCast(@ctz(ts.parent_sites));
                if (!prog.sites[pbit].is_flat_record) {
                    ts.lifetime = .unique_owned_child;
                    prog.sites[pbit].owns_children = true;
                } else {
                    ts.lifetime = .enclosing_shared;
                }
            } else if (ts.proto_id != 0 and (ts.loop_id == null or !ts.aliased_reg_move) and !ts.escaped_ret and !ts.escaped_upval and !ts.stored_into_parent) {
                ts.lifetime = .fn_scratch;
            } else {
                ts.lifetime = .enclosing_shared;
            }
        }

        // Step 2c: Unboxed 8-byte homogeneous dense numeric arrays (100% sound via dynamic demotion on incompatible write).
        // Allows arrays stored inside flat context records (`ctx = { a = a }`) as long as no parent owns_children,
        // and numeric-only keys (`!has_non_num_key`, e.g. `out[n] = a[n]` where `n = tonumber(arg[1]) or 10`).
        for (prog.sites, 0..) |*ts, si| {
            const bit: u128 = @as(u128, 1) << @intCast(si);
            var owned_by_parent = false;
            var pm = ts.parent_sites;
            while (pm != 0) {
                const pbit: u7 = @intCast(@ctz(pm));
                pm &= pm - 1;
                if (prog.sites[pbit].owns_children) {
                    owned_by_parent = true;
                    break;
                }
            }
            if (!ts.is_flat_record and
                ts.has_int_key and
                !ts.has_non_num_key and
                !ts.has_field_key and
                !ts.overflow_fields and
                !owned_by_parent and
                !ts.owns_children and
                ts.val_sites == 0 and
                ts.key_sites == 0 and
                (all_key_sites & bit) == 0)
            {
                const wt_non_nil = ts.idx_written_tags & ~m_nil;
                if (wt_non_nil == m_i64) {
                    ts.array_kind = .unboxed_i64;
                } else if (wt_non_nil == m_f64) {
                    ts.array_kind = .unboxed_f64;
                }
            }
        }
    }

    // Pass 3: Local effect collection + call graph + Tarjan SCC + bounded effect closure
    for (prog.protos) |*pr| {
        const p = pr.proto;
        var ef = &pr.effect;
        ef.inline_ops = @intCast(p.code.len);
        ef.has_loops = pr.loops.len > 0;
        for (p.code, 0..) |ins, pc| {
            switch (ins.op) {
                .new_table => {
                    ef.has_alloc = true;
                    const sid = pr.pc_site[pc];
                    const is_flat_scratch = sid >= 0 and blk_fs: {
                        const ts = &prog.sites[@intCast(sid)];
                        break :blk_fs ts.is_flat_record and (ts.lifetime == .fn_scratch or ts.lifetime == .loop_scratch);
                    };
                    if (!is_flat_scratch) ef.has_non_flat_scratch_alloc = true;
                },
                .closure => {
                    ef.has_alloc = true;
                    ef.has_non_flat_scratch_alloc = true;
                    if (pr.pc_loop[pc] >= 0) {
                        if (findChildProtoId(prog.protos, p.protos[ins.b])) |cid| {
                            if (prog.protos[cid].proto.upvalues.len > 0) {
                                prog.has_loop_capturing_closure = true;
                            }
                        }
                    }
                },
                .get_index, .get_field, .get_index2 => {
                    ef.reads_sites |= pr.reg_sites[ins.b];
                    if (ins.b < p.num_params and ins.b < 16) ef.reads_param_mask |= @as(u16, 1) << @intCast(ins.b);
                    if (ins.op == .get_index2) {
                        ef.may_fault = true;
                        if (pr.id > 0) prog.has_nested_index_fault = true;
                    } else if (pr.id > 0 and pr.pc_builtin[pc] == .none) {
                        if (pr.pc_b_tags[pc] != m_table) prog.has_nested_index_fault = true;
                    }
                },
                .set_index, .set_field, .set_index2 => {
                    ef.writes_sites |= pr.reg_sites[ins.a];
                    if (ins.a < p.num_params and ins.a < 16) ef.writes_param_mask |= @as(u16, 1) << @intCast(ins.a);
                    if (ins.op == .set_index or ins.op == .set_index2) ef.may_fault = true;
                    if (pr.id > 0) {
                        if (ins.op == .set_index2) {
                            prog.has_nested_index_fault = true;
                        } else {
                            if (pr.pc_a_tags[pc] != m_table) prog.has_nested_index_fault = true;
                        }
                    }
                },
                .get_upval => {
                    if (ins.b < 64) ef.reads_upvals |= @as(u64, 1) << @intCast(ins.b);
                },
                .set_upval => {
                    if (ins.b < 64) ef.writes_upvals |= @as(u64, 1) << @intCast(ins.b);
                },
                .idiv, .mod, .idiv_rk, .mod_rk, .idiv_kr, .mod_kr => {
                    ef.may_fault = true;
                },
                .call => {
                    const bi = pr.pc_builtin[pc];
                    if (bi == .print_fn or bi == .io_write) {
                        ef.has_io = true;
                    } else if (bi == .error_fn) {
                        ef.may_fault = true;
                    } else if (bi == .none) {
                        const fm = pr.pc_call_fns[pc];
                        ef.callees |= fm;
                        if (fm == 0 or @popCount(fm) > cfg.max_small_set) {
                            ef.calls_indirect = true;
                            ef.may_fault = true;
                        }
                        const ct = if (pr.pc_a_tags[pc] != 0) pr.pc_a_tags[pc] else pr.reg_tags[ins.a];
                        if ((ct & ~m_fn) != 0) ef.may_fault = true;
                    }
                },
                else => {},
            }
        }
    }

    computeTarjanScc(prog.protos);

    const max_ef_iters: usize = 16;
    var ef_iter: usize = 0;
    var ef_changed = true;
    while (ef_changed and ef_iter < max_ef_iters) : (ef_iter += 1) {
        ef_changed = false;
        for (prog.protos) |*pr| {
            try budget.charge(1);
            var ef = &pr.effect;
            var cm = ef.callees;
            while (cm != 0) {
                const cid: u6 = @intCast(@ctz(cm));
                cm &= cm - 1;
                const cef = prog.protos[cid].effect;
                if (orU128(&ef.reads_sites, cef.reads_sites)) ef_changed = true;
                if (orU128(&ef.writes_sites, cef.writes_sites)) ef_changed = true;
                if (cef.may_fault and !ef.may_fault) {
                    ef.may_fault = true;
                    ef_changed = true;
                }
                if (cef.has_io and !ef.has_io) {
                    ef.has_io = true;
                    ef_changed = true;
                }
                if (cef.has_alloc and !ef.has_alloc) {
                    ef.has_alloc = true;
                    ef_changed = true;
                }
                if (cef.has_non_flat_scratch_alloc and !ef.has_non_flat_scratch_alloc) {
                    ef.has_non_flat_scratch_alloc = true;
                    ef_changed = true;
                }
                if (cef.calls_indirect and !ef.calls_indirect) {
                    ef.calls_indirect = true;
                    ef_changed = true;
                }
            }
        }
    }
    prog.effect_iters = ef_iter;

    for (prog.protos) |*pr| {
        for (pr.loops) |*lp| {
            if (lp.kind == .for_num) {
                lp.init_step_i64 = lp.init_step_seen and !lp.init_step_may_float;
                const step_r = lp.for_base + 2;
                var spc: usize = lp.header_pc;
                var steps: usize = 0;
                while (spc > 0 and steps < 8) : (steps += 1) {
                    spc -= 1;
                    const sins = pr.proto.code[spc];
                    if (sins.op == .load_int and sins.a == step_r) {
                        lp.const_step = sins.aux;
                        break;
                    } else if (sins.op == .load_const and sins.a == step_r) {
                        const k = pr.proto.constants[sins.b];
                        if (k.isInt()) lp.const_step = k.asInt();
                        break;
                    } else if (bc_live.mayWrite(sins, @intCast(spc), pr.proto.code.len, step_r)) {
                        break;
                    }
                }
            }
        }
        var ef = &pr.effect;
        ef.can_inline_pure = !ef.is_recursive and
            !ef.has_loops and
            !ef.has_io and
            !ef.has_alloc and
            !ef.calls_indirect and
            ef.writes_sites == 0 and
            ef.writes_upvals == 0 and
            ef.writes_param_mask == 0 and
            ef.inline_ops <= 64;
        ef.can_inline_call = !ef.is_recursive and
            !ef.has_loops and
            ef.inline_ops <= 192;
        ef.out_of_line_hoistable = !ef.has_io and !ef.calls_indirect;
    }

    prog.analysis_steps = budget.steps;
    return prog;
}
