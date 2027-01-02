//! Stratum 1: Unified Monotone Proof, Effect, Escape, Alias & Static-Lifetime Engine.
//!
//! Single whole-program monotone dataflow analysis over `u_cfg.Program`:
//!   * Explicit doc 93 convergence budgets (widens soundly to `Fact.top()` on cap).
//!   * Flow-insensitive shared cell facts for all captured locals & upvalues
//!     (structurally prevents stale captured-local/builtin-clobber bugs C7/H7/H30).
//!   * Uniform `propagateStore` across `set_index`, `set_index2`, `set_field`,
//!     `set_list`, `set_upval`, and `ret` (fixes C8/C25/C31).
//!   * Overflow-aware integer intervals (never stamps `non_neg` across wrapping add).
//!   * Exact 100% static lifetime solver (ZERO tracing GC): accepts bounded
//!     enclosing-scope cycles, reuses loop-local scratch (G1), refuses unbounded
//!     escaping cyclic churn cleanly with `error.UnprovedTableLifetime`.

const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const value = @import("../../src/value.zig");
const cfg = @import("u_cfg.zig");
const passes = @import("passes.zig");

pub const TAG_NIL: u8 = 1 << @backingInt(cfg.ValTag.nil);
pub const TAG_INT: u8 = 1 << @backingInt(cfg.ValTag.int);
pub const TAG_FLOAT: u8 = 1 << @backingInt(cfg.ValTag.float);
pub const TAG_BOOL: u8 = 1 << @backingInt(cfg.ValTag.boolean);
pub const TAG_STR: u8 = 1 << @backingInt(cfg.ValTag.string);
pub const TAG_TABLE: u8 = 1 << @backingInt(cfg.ValTag.table);
pub const TAG_CLOSURE: u8 = 1 << @backingInt(cfg.ValTag.closure);
pub const TAG_BUILTIN: u8 = 1 << @backingInt(cfg.ValTag.builtin);
pub const TAG_NUM: u8 = TAG_INT | TAG_FLOAT;
pub const TAG_ANY: u8 = 0xFF;

pub const ConstKind = enum(u8) {
    bottom = 0,
    nil = 1,
    int = 2,
    float = 3,
    boolean = 4,
    string = 5,
    builtin = 6,
    top = 7,
};

pub const Fact = struct {
    tags: u8 = 0,
    const_kind: ConstKind = .bottom,
    const_i64: i64 = 0,
    const_f64: f64 = 0.0,
    const_u32: u32 = 0, // string_id or BuiltinId
    sites: u64 = 0,
    sites_overflow: bool = false,
    funcs: u64 = 0,
    funcs_overflow: bool = false,
    /// True when a builtin (`print`, `math.floor`, `math`, `arg`, ...) may really flow here. `top()`
    /// leaves it false: `build` refuses every flow that would drop the bit, so a false bit is proof.
    may_be_builtin: bool = false,

    pub fn bottom() Fact {
        return .{};
    }

    pub fn top() Fact {
        return .{
            .tags = TAG_ANY,
            .const_kind = .top,
            .sites_overflow = true,
            .funcs_overflow = true,
        };
    }

    pub fn ofNil() Fact {
        return .{ .tags = TAG_NIL, .const_kind = .nil };
    }

    pub fn ofBool(b: bool) Fact {
        return .{ .tags = TAG_BOOL, .const_kind = .boolean, .const_i64 = if (b) 1 else 0 };
    }

    pub fn ofBoolAny() Fact {
        return .{ .tags = TAG_BOOL, .const_kind = .top };
    }

    pub fn ofInt(v: i64) Fact {
        return .{
            .tags = TAG_INT,
            .const_kind = .int,
            .const_i64 = v,
        };
    }

    pub fn ofIntAny() Fact {
        return .{ .tags = TAG_INT, .const_kind = .top };
    }

    pub fn ofFloat(v: f64) Fact {
        return .{ .tags = TAG_FLOAT, .const_kind = .float, .const_f64 = v };
    }

    pub fn ofFloatAny() Fact {
        return .{ .tags = TAG_FLOAT, .const_kind = .top };
    }

    pub fn ofString(str_id: u32) Fact {
        return .{ .tags = TAG_STR, .const_kind = .string, .const_u32 = str_id };
    }

    pub fn ofStringAny() Fact {
        return .{ .tags = TAG_STR, .const_kind = .top };
    }

    pub fn ofBuiltin(bid: cfg.BuiltinId) Fact {
        return .{
            .tags = TAG_BUILTIN,
            .const_kind = .builtin,
            .const_u32 = @backingInt(bid),
            .may_be_builtin = true,
        };
    }

    pub fn ofSite(site_id: u32) Fact {
        if (site_id < 64) {
            return .{ .tags = TAG_TABLE, .const_kind = .top, .sites = @as(u64, 1) << @intCast(site_id) };
        }
        return .{ .tags = TAG_TABLE, .const_kind = .top, .sites_overflow = true };
    }

    pub fn ofFunc(func_id: u32) Fact {
        if (func_id < 64) {
            return .{ .tags = TAG_CLOSURE, .const_kind = .top, .funcs = @as(u64, 1) << @intCast(func_id) };
        }
        return .{ .tags = TAG_CLOSURE, .const_kind = .top, .funcs_overflow = true };
    }

    pub fn isBottom(self: Fact) bool {
        return self.tags == 0;
    }

    pub fn isPureInt(self: Fact) bool {
        return self.tags == TAG_INT;
    }

    pub fn isPureFloat(self: Fact) bool {
        return self.tags == TAG_FLOAT;
    }

    pub fn isPureNumber(self: Fact) bool {
        return self.tags != 0 and (self.tags & ~TAG_NUM) == 0;
    }

    pub fn isPureBool(self: Fact) bool {
        return self.tags == TAG_BOOL;
    }

    pub fn isPureTable(self: Fact) bool {
        return self.tags == TAG_TABLE;
    }

    pub fn isPureClosure(self: Fact) bool {
        return self.tags == TAG_CLOSURE;
    }

    pub fn isPureString(self: Fact) bool {
        return self.tags == TAG_STR;
    }

    pub fn singleTag(self: Fact) ?cfg.ValTag {
        return switch (self.tags) {
            TAG_NIL => .nil,
            TAG_INT => .int,
            TAG_FLOAT => .float,
            TAG_BOOL => .boolean,
            TAG_STR => .string,
            TAG_TABLE => .table,
            TAG_CLOSURE => .closure,
            else => null,
        };
    }

    pub fn singleBuiltin(self: Fact) ?cfg.BuiltinId {
        if (self.tags == TAG_BUILTIN and self.const_kind == .builtin) {
            return @fromBackingInt(@intCast(@as(u16, @intCast(self.const_u32))));
        }
        return null;
    }

    pub fn singleFunc(self: Fact) ?u32 {
        if ((self.tags & ~TAG_NIL) == TAG_CLOSURE and !self.funcs_overflow and @popCount(self.funcs) == 1) {
            return @ctz(self.funcs);
        }
        return null;
    }

    pub fn eql(a: Fact, b: Fact) bool {
        if (a.tags != b.tags or a.const_kind != b.const_kind) return false;
        if (a.sites != b.sites or a.sites_overflow != b.sites_overflow) return false;
        if (a.funcs != b.funcs or a.funcs_overflow != b.funcs_overflow) return false;
        if (a.may_be_builtin != b.may_be_builtin) return false;
        return switch (a.const_kind) {
            .int, .boolean => a.const_i64 == b.const_i64,
            .float => @as(u64, @bitCast(a.const_f64)) == @as(u64, @bitCast(b.const_f64)),
            .string, .builtin => a.const_u32 == b.const_u32,
            else => true,
        };
    }

    pub fn join(a: Fact, b: Fact) Fact {
        if (a.isBottom()) return b;
        if (b.isBottom()) return a;
        var out = Fact{
            .tags = a.tags | b.tags,
            .sites = a.sites | b.sites,
            .sites_overflow = a.sites_overflow or b.sites_overflow,
            .funcs = a.funcs | b.funcs,
            .funcs_overflow = a.funcs_overflow or b.funcs_overflow,
            .may_be_builtin = a.may_be_builtin or b.may_be_builtin,
        };
        if (a.const_kind == b.const_kind and a.const_kind != .top and a.const_kind != .bottom) {
            const same = switch (a.const_kind) {
                .nil => true,
                .int, .boolean => a.const_i64 == b.const_i64,
                .float => @as(u64, @bitCast(a.const_f64)) == @as(u64, @bitCast(b.const_f64)),
                .string, .builtin => a.const_u32 == b.const_u32,
                else => false,
            };
            if (same) {
                out.const_kind = a.const_kind;
                out.const_i64 = a.const_i64;
                out.const_f64 = a.const_f64;
                out.const_u32 = a.const_u32;
            } else {
                out.const_kind = .top;
            }
        } else {
            out.const_kind = .top;
        }
        return out;
    }
};

pub const LifetimeClass = enum(u8) {
    stack_frame,
    loop_scratch,
    loop_ping_pong,
    enclosing_region,
    program_arena,
};

pub const max_record_fields: usize = 64;

pub const SiteProof = struct {
    site_id: u32,
    key_tags: u8 = 0,
    val_tags: u8 = 0,
    val_sites: u64 = 0,
    val_sites_overflow: bool = false,
    key_sites: u64 = 0,
    key_sites_overflow: bool = false,
    val_funcs: u64 = 0,
    val_funcs_overflow: bool = false,
    /// Non-string-key (`set_index`/`set_list`) value summary, kept separate from string fields so
    /// numeric `get_index` reads on mixed `.dynamic` tables (e.g. `t.sub = {...}; t[1] = 42`) stay sharp.
    idx_val_tags: u8 = 0,
    idx_val_sites: u64 = 0,
    idx_val_sites_overflow: bool = false,
    idx_val_funcs: u64 = 0,
    idx_val_funcs_overflow: bool = false,
    has_nil_write: bool = false,
    has_explicit_nil_write: bool = false,
    has_pure_int_write: bool = false,
    has_pure_float_write: bool = false,
    has_index_access: bool = false,
    has_field_access: bool = false,
    has_dynamic_index: bool = false,
    has_non_pos_key: bool = false,
    has_non_seq_write: bool = false,
    has_len_query: bool = false,
    /// Closed-shape record fields (string_ids, up to 64).
    field_strs: [max_record_fields]u32 = @splat(0),
    field_val_tags: [max_record_fields]u8 = @splat(0),
    field_val_sites: [max_record_fields]u64 = @splat(0),
    field_val_funcs: [max_record_fields]u64 = @splat(0),
    field_const_kind: [max_record_fields]ConstKind = @splat(.bottom),
    field_const_i64: [max_record_fields]i64 = @splat(0),
    field_const_f64: [max_record_fields]f64 = @splat(0.0),
    field_count: u8 = 0,
    field_overflow: bool = false,
    /// Fields written unconditionally in the straight-line constructor block immediately
    /// after `new_table` before the table register is ever read, copied, or passed to a call.
    ctor_field_strs: [max_record_fields]u32 = @splat(0),
    ctor_field_count: u8 = 0,
    /// Escape & points-to graph for static lifetime & cycle detection.
    escapes_func: bool = false,
    escapes_loop: bool = false,
    loop_carried: bool = false,
    passed_as_call_arg: bool = false,
    stored_into_sites: u64 = 0,
    stored_into_overflow: bool = false,
    reach_sites: u64 = 0,
    has_cycle: bool = false,
    lifetime: LifetimeClass = .program_arena,
    /// For `.loop_ping_pong`: the unique live register carrying the prior iteration's instance.
    ping_pong_carry_reg: ?u16 = null,
    /// Disjoint union-find root for sites merged in the same register/field/element.
    merge_group: u32 = 0,

    pub fn hasCtorField(self: *const SiteProof, str_id: u32) bool {
        for (0..self.ctor_field_count) |i| {
            if (self.ctor_field_strs[i] == str_id) return true;
        }
        return false;
    }

    pub fn addCtorField(self: *SiteProof, str_id: u32) void {
        if (self.hasCtorField(str_id)) return;
        if (self.ctor_field_count < max_record_fields) {
            self.ctor_field_strs[self.ctor_field_count] = str_id;
            self.ctor_field_count += 1;
        }
    }

    pub fn addField(self: *SiteProof, str_id: u32, val_fact: Fact) bool {
        var changed = false;
        self.has_field_access = true;
        if (self.field_overflow) return false;
        for (0..self.field_count) |i| {
            if (self.field_strs[i] == str_id) {
                const nt = self.field_val_tags[i] | val_fact.tags;
                const ns = self.field_val_sites[i] | val_fact.sites;
                const nf = self.field_val_funcs[i] | val_fact.funcs;
                var nck = self.field_const_kind[i];
                var nci = self.field_const_i64[i];
                var ncf = self.field_const_f64[i];
                if (nck == .bottom) {
                    if (val_fact.const_kind == .int and val_fact.tags == TAG_INT) {
                        nck = .int;
                        nci = val_fact.const_i64;
                    } else if (val_fact.const_kind == .float and val_fact.tags == TAG_FLOAT) {
                        nck = .float;
                        ncf = val_fact.const_f64;
                    } else if (val_fact.tags != 0) {
                        nck = .top;
                    }
                } else if (nck == .int) {
                    if (!(val_fact.const_kind == .int and val_fact.tags == TAG_INT and val_fact.const_i64 == nci)) {
                        nck = .top;
                    }
                } else if (nck == .float) {
                    if (!(val_fact.const_kind == .float and val_fact.tags == TAG_FLOAT and @as(u64, @bitCast(val_fact.const_f64)) == @as(u64, @bitCast(ncf)))) {
                        nck = .top;
                    }
                }
                if (nt != self.field_val_tags[i] or ns != self.field_val_sites[i] or nf != self.field_val_funcs[i] or nck != self.field_const_kind[i]) {
                    self.field_val_tags[i] = nt;
                    self.field_val_sites[i] = ns;
                    self.field_val_funcs[i] = nf;
                    self.field_const_kind[i] = nck;
                    self.field_const_i64[i] = nci;
                    self.field_const_f64[i] = ncf;
                    changed = true;
                }
                return changed;
            }
        }
        if (self.field_count >= max_record_fields) {
            self.field_overflow = true;
            return true;
        }
        const idx = self.field_count;
        self.field_strs[idx] = str_id;
        self.field_val_tags[idx] = val_fact.tags;
        self.field_val_sites[idx] = val_fact.sites;
        self.field_val_funcs[idx] = val_fact.funcs;
        if (val_fact.const_kind == .int and val_fact.tags == TAG_INT) {
            self.field_const_kind[idx] = .int;
            self.field_const_i64[idx] = val_fact.const_i64;
        } else if (val_fact.const_kind == .float and val_fact.tags == TAG_FLOAT) {
            self.field_const_kind[idx] = .float;
            self.field_const_f64[idx] = val_fact.const_f64;
        } else if (val_fact.tags != 0) {
            self.field_const_kind[idx] = .top;
        } else {
            self.field_const_kind[idx] = .bottom;
        }
        self.field_count += 1;
        return true;
    }

    pub fn findField(self: *const SiteProof, str_id: u32) ?usize {
        for (0..self.field_count) |i| {
            if (self.field_strs[i] == str_id) return i;
        }
        return null;
    }
};

pub const FuncProof = struct {
    func_id: u32,
    reachable: bool = false,
    analyzed: bool = false,
    param_facts: []Fact = &.{},
    /// Monotone summary of return values: positional 0..7 + summary for >= 8.
    ret_facts: [8]Fact = @splat(Fact.bottom()),
    ret_extra_fact: Fact = Fact.bottom(),
    ret_min_count: u16 = 0,
    ret_max_count: u16 = 0,
    has_ret: bool = false,
    has_all_results_ret: bool = false,
    /// Per-local-cell shared monotone facts (length == func.num_local_cells).
    cell_facts: []Fact = &.{},
    /// Per PC, the cells (bit = cell index, the first 64) a live closure may share with the frame.
    pc_cell_shared: []const u64 = &.{},
    /// Per-block entry facts: `block_in[b * num_regs + r]`.
    block_in: []Fact = &.{},
    /// Interprocedural non-escaping table parameter summary (`param_escapes[pi] == false` iff
    /// parameter `pi` is strictly borrowed within `fid` and never stored/returned/captured/escaped).
    param_escapes: []bool = &.{},
    /// Interprocedural non-escaping table upvalue summary (`upval_escapes[ui] == false` iff
    /// upvalue `ui` is strictly borrowed within `fid` and never stored/returned/captured/escaped).
    upval_escapes: []bool = &.{},
    /// Per-block register liveness bitsets (`live_in`/`live_out` indexed by `[b * live_words + (r >> 6)]`).
    live_in: []u64 = &.{},
    live_out: []u64 = &.{},
    live_words: usize = 0,
    /// Union of all facts ever held by register `r` in this function.
    reg_union: []Fact = &.{},
    /// Per-PC snapshot of operand/result facts for codegen (`pc_result[pc]`).
    pc_result: []Fact = &.{},
    /// Side-effect summary
    may_grow_table: bool = false,
    mutates_table: bool = false,
    calls_any: bool = false,
    is_recursive: bool = false,
    /// Closed-allowlist fresh factory summaries:
    /// When non-zero, every table-returning `.ret` of this non-recursive function returns a fresh unaliased
    /// table in slot `fresh_table_factory_ret_slot` from `fresh_table_factory_sites` (and only non-table
    /// scalars/nil in all other return slots and on non-table return paths).
    fresh_table_factory_site: ?u32 = null,
    fresh_table_factory_sites: u64 = 0,
    fresh_table_factory_ret_slot: u8 = 0,

    pub fn isCellSharedAt(self: *const FuncProof, pc: u32, ci: u16) bool {
        if (ci >= 64) return true;
        return (self.pc_cell_shared[pc] & (@as(u64, 1) << @intCast(ci))) != 0;
    }

    /// What register `r` can hold at `pc`, given the block-local `state`. While a closure shares the
    /// register's cell, that includes everything ever stored in the cell. Before the capture and after
    /// `close_upvalues` the register is a plain one, so reusing its slot does not pollute the cell.
    pub fn readReg(self: *const FuncProof, f: *const cfg.FuncCfg, pc: u32, state: []const Fact, r: u16) Fact {
        if (r >= f.num_regs) return Fact.top();
        if (f.reg_cell_idx[r]) |ci| {
            if (self.isCellSharedAt(pc, ci)) return self.cell_facts[ci].join(state[r]);
        }
        return state[r];
    }

    /// `close_upvalues` from `first` up: what closures stored in the cells stays in the registers.
    pub fn closeCells(self: *const FuncProof, f: *const cfg.FuncCfg, state: []Fact, first: u16) void {
        for (f.reg_cell_idx, 0..) |cell, r| {
            if (r >= first) if (cell) |ci| {
                state[r] = state[r].join(self.cell_facts[ci]);
            };
        }
    }
};

pub fn isLiveIn(fp: *const FuncProof, bid: u32, reg: u16) bool {
    if (fp.live_words == 0) return true;
    const widx = @as(usize, bid) * fp.live_words + (reg >> 6);
    if (widx >= fp.live_in.len) return true;
    return (fp.live_in[widx] & (@as(u64, 1) << @intCast(reg & 63))) != 0;
}

pub const ProofResult = struct {
    funcs: []FuncProof,
    sites: []SiteProof,
    /// Per-loop constant step if proven invariant across all incoming edges (null if non-const/merged).
    /// Indexed as `loop_const_step[func_id][loop_id]`.
    loop_const_step: [][]?i64,
    /// Per-loop static integer trip count if `init`, `limit`, and nonzero `step` are all compile-time constants.
    loop_const_trips: [][]?u64,
    /// Resolved interprocedural call-graph edges `call_edges[from_fid] -> []to_fid`.
    call_edges: [][]u32,

    pub fn blockRegIn(self: *const ProofResult, prog: *const cfg.Program, fid: u32, bid: u32, r: u16) Fact {
        const f = &prog.funcs[fid];
        const fp = &self.funcs[fid];
        if (r >= f.num_regs or bid >= f.blocks.len) return Fact.top();
        return fp.block_in[@as(usize, bid) * @as(usize, f.num_regs) + @as(usize, r)];
    }

    pub fn regUnion(self: *const ProofResult, prog: *const cfg.Program, fid: u32, r: u16) Fact {
        const f = &prog.funcs[fid];
        const fp = &self.funcs[fid];
        if (r >= f.num_regs) return Fact.top();
        return fp.reg_union[r];
    }
};

const Solver = struct {
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    funcs: []FuncProof,
    sites: []SiteProof,
    closure_created: []bool,
    call_edges: []std.ArrayList(u32),
    state_buf: []Fact,
    changed: bool = false,
    /// Union of all return-slot facts from the immediately preceding open-result `.call` (`c == all_results`),
    /// used by an adjacent `.set_list` (`b == all_results`) so `{ f(), g(), h() }` keeps exact element facts.
    last_open_call_fid: ?u32 = null,
    last_open_call_pc: ?u32 = null,
    last_open_call_exact_one: bool = false,
    last_open_ret_union: Fact = Fact.top(),
    last_open_ret_facts: [8]Fact = @splat(Fact.top()),
    last_open_ret_extra: Fact = Fact.top(),

    fn addCallEdge(self: *Solver, from_fid: u32, to_fid: u32) void {
        if (from_fid >= self.call_edges.len or to_fid >= self.call_edges.len) return;
        for (self.call_edges[from_fid].items) |e| {
            if (e == to_fid) return;
        }
        self.call_edges[from_fid].append(self.mem, to_fid) catch {};
    }

    fn computePcCellShared(mem: std.mem.Allocator, prog: *const cfg.Program) ![][]u64 {
        const out = try mem.alloc([]u64, prog.funcs.len);
        for (prog.funcs, 0..) |f, fid| {
            const pc_mask = try mem.alloc(u64, f.proto.code.len);
            @memset(pc_mask, 0);
            out[fid] = pc_mask;
            if (f.blocks.len == 0 or f.num_local_cells == 0) continue;
            const blk_in = try mem.alloc(u64, f.blocks.len);
            @memset(blk_in, 0);
            var dirty = true;
            while (dirty) {
                dirty = false;
                for (f.blocks) |blk| {
                    var cur = blk_in[blk.id];
                    var pc = blk.start_pc;
                    while (pc < blk.end_pc) : (pc += 1) {
                        const ins = f.proto.code[pc];
                        if (ins.op == .closure) {
                            const child = &prog.funcs[f.child_func_ids[ins.b]];
                            for (child.upvals) |uv| {
                                if (uv.in_stack and uv.index < f.num_regs) {
                                    if (f.reg_cell_idx[uv.index]) |ci| {
                                        if (ci < 64) cur |= (@as(u64, 1) << @intCast(ci));
                                    }
                                }
                            }
                        }
                        // The scope is over: existing closures keep the old cells, and the registers
                        // are plain ones until something captures them again.
                        if (ins.op == .close_upvalues) {
                            for (f.reg_cell_idx, 0..) |cell, r| {
                                const ci = cell orelse continue;
                                if (r >= ins.a and ci < 64) cur &= ~(@as(u64, 1) << @intCast(ci));
                            }
                        }
                        pc_mask[pc] = cur;
                    }
                    for (blk.succs) |sb| {
                        const next = blk_in[sb] | cur;
                        if (next != blk_in[sb]) {
                            blk_in[sb] = next;
                            dirty = true;
                        }
                    }
                }
            }
        }
        return out;
    }

    fn markChanged(self: *Solver, c: bool) void {
        if (c) self.changed = true;
    }

    /// Sets bits in a flag or mask that the solver itself reads, and asks for another round when
    /// that adds any. Flags nobody reads before the solve ends may be set directly: the last round
    /// visits every reachable instruction with the final facts.
    fn addBits(self: *Solver, dst: anytype, bits: @TypeOf(dst.*)) void {
        const new = if (@TypeOf(dst.*) == bool) dst.* or bits else dst.* | bits;
        if (new != dst.*) {
            dst.* = new;
            self.changed = true;
        }
    }

    fn joinInto(self: *Solver, dst: *Fact, src: Fact) void {
        if (src.isBottom()) return;
        if (dst.isBottom()) {
            dst.* = src;
            self.changed = true;
            return;
        }
        if (dst.tags == src.tags and
            dst.const_kind == .top and src.const_kind == .top and
            (dst.may_be_builtin or !src.may_be_builtin) and
            (dst.sites | src.sites) == dst.sites and
            (dst.funcs | src.funcs) == dst.funcs and
            (dst.sites_overflow or !src.sites_overflow) and
            (dst.funcs_overflow or !src.funcs_overflow))
        {
            return;
        }
        const joined = dst.join(src);
        if (!dst.eql(joined)) {
            dst.* = joined;
            self.changed = true;
        }
    }

    fn findRoot(self: *Solver, sid: u32) u32 {
        var cur = sid;
        while (self.sites[cur].merge_group != cur) {
            cur = self.sites[cur].merge_group;
        }
        return cur;
    }

    fn unionSitesMask(self: *Solver, mask: u64) void {
        if (@popCount(mask) <= 1) return;
        var m = mask;
        const first: u32 = @ctz(m);
        if (first >= self.sites.len) return;
        const r0 = self.findRoot(first);
        m &= m - 1;
        while (m != 0) {
            const idx: u32 = @ctz(m);
            m &= m - 1;
            if (idx >= self.sites.len) break;
            const ri = self.findRoot(idx);
            if (ri != r0) {
                const lo = @min(r0, ri);
                const hi = @max(r0, ri);
                self.sites[hi].merge_group = lo;
                self.changed = true;
            }
        }
    }

    fn markEscapeMask(self: *Solver, sites_mask: u64, overflow: bool, esc_func: bool, esc_loop: bool, cur_loop: ?u32) void {
        if (overflow) {
            for (self.sites) |*sp| {
                if (esc_func and !sp.escapes_func) {
                    sp.escapes_func = true;
                    self.changed = true;
                }
                if (esc_loop and !sp.escapes_loop) {
                    sp.escapes_loop = true;
                    self.changed = true;
                }
            }
            return;
        }
        var m = sites_mask;
        while (m != 0) {
            const sid: u32 = @ctz(m);
            m &= m - 1;
            if (sid >= self.sites.len) break;
            const sp = &self.sites[sid];
            if (esc_func and !sp.escapes_func) {
                sp.escapes_func = true;
                self.changed = true;
            }
            if (esc_loop) {
                const site_lp = self.prog.sites[sid].loop_id;
                if (site_lp != null and (cur_loop == null or cur_loop.? != site_lp.?)) {
                    if (!sp.escapes_loop) {
                        sp.escapes_loop = true;
                        self.changed = true;
                    }
                } else if (esc_func and site_lp != null) {
                    if (!sp.escapes_loop) {
                        sp.escapes_loop = true;
                        self.changed = true;
                    }
                }
            }
        }
    }

    fn markPassedAsCallArg(self: *Solver, sites_mask: u64, overflow: bool) void {
        if (overflow) {
            for (self.sites) |*sp| sp.passed_as_call_arg = true;
            return;
        }
        var m = sites_mask;
        while (m != 0) {
            const sid: u32 = @ctz(m);
            m &= m - 1;
            if (sid >= self.sites.len) break;
            self.sites[sid].passed_as_call_arg = true;
        }
    }

    /// Resolve owning `(func_id, cell_idx)` of an upvalue in function `fid`.
    fn resolveUpvalCell(self: *Solver, fid: u32, uv_idx: u16) ?struct { owner: u32, cell: u16 } {
        var cur_fid = fid;
        var cur_uv = uv_idx;
        var depth: usize = 0;
        while (depth < 64) : (depth += 1) {
            const f = &self.prog.funcs[cur_fid];
            if (cur_uv >= f.upvals.len) return null;
            const bind = f.upvals[cur_uv];
            const pid = f.parent_id orelse return null;
            if (bind.in_stack) {
                return .{ .owner = pid, .cell = bind.parent_cell_idx };
            }
            cur_fid = pid;
            cur_uv = bind.index;
        }
        return null;
    }

    fn readRegAt(self: *Solver, fid: u32, pc: u32, state: []const Fact, r: u16) Fact {
        return self.funcs[fid].readReg(&self.prog.funcs[fid], pc, state, r);
    }

    fn writeRegAt(self: *Solver, fid: u32, pc: u32, state: []Fact, r: u16, val: Fact, cur_loop: ?u32) void {
        const f = &self.prog.funcs[fid];
        if (r >= f.num_regs) return;
        state[r] = val;
        self.joinInto(&self.funcs[fid].reg_union[r], val);
        if (val.sites != 0) self.unionSitesMask(val.sites);
        if (f.reg_captured[r]) {
            if (f.reg_cell_idx[r]) |ci| {
                if (self.funcs[fid].isCellSharedAt(pc, ci)) {
                    self.joinInto(&self.funcs[fid].cell_facts[ci], val);
                    if ((val.tags & TAG_TABLE) != 0) {
                        self.markEscapeMask(val.sites, val.sites_overflow, true, true, cur_loop);
                    }
                }
            }
        }
    }

    /// Uniform store propagation across ALL table-mutating ops (C8, C25, C31, H8, H19).
    fn propagateStore(
        self: *Solver,
        fid: u32,
        tbl: Fact,
        key: Fact,
        val: Fact,
        is_field: bool,
        field_str_id: u32,
        is_seq_append: bool,
        cur_loop: ?u32,
    ) void {
        self.addBits(&self.funcs[fid].mutates_table, true);
        self.addBits(&self.funcs[fid].may_grow_table, true);
        if ((tbl.tags & TAG_TABLE) == 0) return;

        // If the stored value (or key!) is a table, propagate escape & points-to edges!
        const val_has_tbl = (val.tags & TAG_TABLE) != 0;
        const key_has_tbl = (key.tags & TAG_TABLE) != 0;

        if (tbl.sites_overflow) {
            if (val_has_tbl) self.markEscapeMask(val.sites, val.sites_overflow, true, true, cur_loop);
            if (key_has_tbl) self.markEscapeMask(key.sites, key.sites_overflow, true, true, cur_loop);
            for (self.sites) |*sp| {
                self.addBits(&sp.val_tags, val.tags);
                self.addBits(&sp.key_tags, key.tags);
                if ((val.tags & TAG_NIL) != 0) sp.has_nil_write = true;
                if (val.const_kind == .nil or val.tags == TAG_NIL) sp.has_explicit_nil_write = true;
                if (val.isPureInt()) sp.has_pure_int_write = true;
                if (val.isPureFloat()) sp.has_pure_float_write = true;
                if (!is_field) {
                    sp.has_dynamic_index = true;
                    self.addBits(&sp.idx_val_tags, val.tags);
                    self.addBits(&sp.idx_val_sites, val.sites);
                    self.addBits(&sp.idx_val_sites_overflow, val.sites_overflow);
                    self.addBits(&sp.idx_val_funcs, val.funcs);
                    self.addBits(&sp.idx_val_funcs_overflow, val.funcs_overflow);
                }
            }
            return;
        }

        var m = tbl.sites;
        while (m != 0) {
            const sid: u32 = @ctz(m);
            m &= m - 1;
            if (sid >= self.sites.len) break;
            const sp = &self.sites[sid];
            self.addBits(&sp.val_tags, val.tags);
            self.addBits(&sp.key_tags, key.tags);
            self.addBits(&sp.val_sites, val.sites);
            self.addBits(&sp.val_sites_overflow, val.sites_overflow);
            self.addBits(&sp.key_sites, key.sites);
            self.addBits(&sp.key_sites_overflow, key.sites_overflow);
            self.addBits(&sp.val_funcs, val.funcs);
            self.addBits(&sp.val_funcs_overflow, val.funcs_overflow);

            if (val.isPureInt() and !sp.has_pure_int_write) {
                sp.has_pure_int_write = true;
                self.changed = true;
            }
            if (val.isPureFloat() and !sp.has_pure_float_write) {
                sp.has_pure_float_write = true;
                self.changed = true;
            }
            if ((val.tags & TAG_NIL) != 0) {
                if (!sp.has_nil_write) {
                    sp.has_nil_write = true;
                    self.changed = true;
                }
                if (val.const_kind == .nil or val.tags == TAG_NIL) {
                    if (!sp.has_explicit_nil_write) {
                        sp.has_explicit_nil_write = true;
                        self.changed = true;
                    }
                }
            }
            if (is_field) {
                if (sp.addField(field_str_id, val)) self.changed = true;
            } else {
                sp.has_index_access = true;
                self.addBits(&sp.idx_val_tags, val.tags);
                self.addBits(&sp.idx_val_sites, val.sites);
                self.addBits(&sp.idx_val_sites_overflow, val.sites_overflow);
                self.addBits(&sp.idx_val_funcs, val.funcs);
                self.addBits(&sp.idx_val_funcs_overflow, val.funcs_overflow);
                const key_is_numeric_or_nil = (key.tags & ~(TAG_INT | TAG_FLOAT | TAG_NIL)) == 0;
                if (!key_is_numeric_or_nil) {
                    if (!sp.has_dynamic_index) {
                        sp.has_dynamic_index = true;
                        self.changed = true;
                    }
                } else if (key.isPureInt()) {
                    if (key.const_kind == .int and key.const_i64 <= 0) {
                        sp.has_non_pos_key = true;
                    }
                    if (!is_seq_append) {
                        if (!sp.has_non_seq_write) {
                            sp.has_non_seq_write = true;
                            self.changed = true;
                        }
                    }
                } else {
                    if (!sp.has_non_seq_write) {
                        sp.has_non_seq_write = true;
                        self.changed = true;
                    }
                }
            }

            if (sp.val_sites != 0) self.unionSitesMask(sp.val_sites);

            // Points-to edge & escape propagation (parent escapes -> child escapes!)
            if (val_has_tbl) {
                const prev_edges = sp.stored_into_sites;
                sp.stored_into_sites |= val.sites;
                sp.stored_into_overflow = sp.stored_into_overflow or val.sites_overflow;
                if (sp.stored_into_sites != prev_edges) self.changed = true;

                const parent_lp = self.prog.sites[sid].loop_id;
                const esc_lp = sp.escapes_loop or sp.escapes_func or parent_lp == null or (cur_loop != null and parent_lp.? != cur_loop.?);
                const prop_lp = if (sp.escapes_loop or sp.escapes_func) null else parent_lp;
                self.markEscapeMask(val.sites, val.sites_overflow, sp.escapes_func, esc_lp, prop_lp);
            }
            if (key_has_tbl) {
                const prev_edges = sp.stored_into_sites;
                sp.stored_into_sites |= key.sites;
                sp.stored_into_overflow = sp.stored_into_overflow or key.sites_overflow;
                if (sp.stored_into_sites != prev_edges) self.changed = true;
                self.markEscapeMask(key.sites, key.sites_overflow, true, true, cur_loop);
            }
        }
    }

    fn readFromTable(self: *Solver, tbl: Fact, key: Fact, is_field: bool, field_str_id: u32) Fact {
        // Builtin namespace reads (`math.*`, `arg[i]`)
        if (tbl.singleBuiltin()) |bid| {
            if (is_field) {
                const fname = self.prog.strings[field_str_id];
                switch (bid) {
                    .ns_math => {
                        if (std.mem.eql(u8, fname, "huge")) return Fact.ofFloat(std.math.inf(f64));
                        if (std.mem.eql(u8, fname, "pi")) return Fact.ofFloat(std.math.pi);
                        if (std.mem.eql(u8, fname, "maxinteger")) return Fact.ofInt(std.math.maxInt(i64));
                        if (std.mem.eql(u8, fname, "mininteger")) return Fact.ofInt(std.math.minInt(i64));
                        if (cfg.BuiltinId.fromMathField(fname)) |mf| return Fact.ofBuiltin(mf);
                        return Fact.ofNil();
                    },
                    .ns_arg => return Fact.ofNil(),
                    else => return Fact.top(),
                }
            } else if (bid == .ns_arg) {
                return .{ .tags = TAG_STR | TAG_NIL, .const_kind = .top };
            } else {
                // `math[k]` is refused in `build`; stay conservative until then.
                return Fact.top();
            }
        }
        if (tbl.isBottom()) return Fact.bottom();
        if ((tbl.tags & TAG_TABLE) == 0) {
            if ((tbl.tags & TAG_BUILTIN) != 0) return Fact.top();
            // Indexing a non-table, non-namespace value (e.g. `nil` during iter-0 before a
            // table factory converges) faults unconditionally and produces no value!
            return Fact.bottom();
        }
        if (tbl.sites_overflow) return Fact.top();

        // If every possible receiver site is a closed record that unconditionally initializes
        // `field_str_id` in its straight-line constructor block before first observation, then
        // `get_field` only yields `TAG_NIL` if `nil` is actually stored into that field!
        var guaranteed_present = false;
        if (is_field and tbl.tags == TAG_TABLE and tbl.sites != 0) {
            guaranteed_present = true;
            var cm = tbl.sites;
            while (cm != 0) {
                const csid: u32 = @ctz(cm);
                cm &= cm - 1;
                if (csid >= self.sites.len) {
                    guaranteed_present = false;
                    break;
                }
                const csp = &self.sites[csid];
                if (csp.has_dynamic_index or csp.field_overflow or !csp.hasCtorField(field_str_id)) {
                    guaranteed_present = false;
                    break;
                }
            }
        }

        // Reading from any table can return nil unless separately proved present at construction
        var out = if (guaranteed_present) Fact.bottom() else Fact.ofNil();
        var m = tbl.sites;
        var const_ok = guaranteed_present;
        var const_kind: ConstKind = .bottom;
        var const_i64: i64 = 0;
        var const_f64: f64 = 0.0;
        while (m != 0) {
            const sid: u32 = @ctz(m);
            m &= m - 1;
            if (sid >= self.sites.len) break;
            const sp = &self.sites[sid];
            if (is_field) {
                sp.has_field_access = true;
                if (sp.findField(field_str_id)) |fi| {
                    out.tags |= sp.field_val_tags[fi];
                    out.sites |= sp.field_val_sites[fi];
                    out.sites_overflow = out.sites_overflow or sp.val_sites_overflow;
                    out.funcs |= sp.field_val_funcs[fi];
                    out.funcs_overflow = out.funcs_overflow or sp.val_funcs_overflow;
                    if (const_ok and !sp.has_index_access and !sp.has_dynamic_index and !sp.field_overflow) {
                        const fck = sp.field_const_kind[fi];
                        if (fck == .int) {
                            if (const_kind == .bottom) {
                                const_kind = .int;
                                const_i64 = sp.field_const_i64[fi];
                            } else if (const_kind != .int or const_i64 != sp.field_const_i64[fi]) {
                                const_ok = false;
                            }
                        } else if (fck == .float) {
                            if (const_kind == .bottom) {
                                const_kind = .float;
                                const_f64 = sp.field_const_f64[fi];
                            } else if (const_kind != .float or @as(u64, @bitCast(const_f64)) != @as(u64, @bitCast(sp.field_const_f64[fi]))) {
                                const_ok = false;
                            }
                        } else {
                            const_ok = false;
                        }
                    } else {
                        const_ok = false;
                    }
                    out.const_kind = .top;
                } else if (sp.has_dynamic_index or sp.field_overflow) {
                    const_ok = false;
                    out.tags |= sp.val_tags;
                    out.sites |= sp.val_sites;
                    out.sites_overflow = out.sites_overflow or sp.val_sites_overflow;
                    out.funcs |= sp.val_funcs;
                    out.funcs_overflow = out.funcs_overflow or sp.val_funcs_overflow;
                    out.const_kind = .top;
                } else {
                    const_ok = false;
                }
            } else {
                sp.has_index_access = true;
                // Reads never add keys to a table; `tbl_get` already normalizes exact-integer
                // floats and returns nil for non-matching keys on dense/record tables.
                // A non-string key (int/float/bool/table/closure/nil) can NEVER match a string field
                // written via `set_field`, so join only `idx_val_*` when `key` cannot be a string.
                const key_no_str = (key.tags & TAG_STR) == 0;
                if (key_no_str) {
                    out.tags |= sp.idx_val_tags;
                    out.sites |= sp.idx_val_sites;
                    out.sites_overflow = out.sites_overflow or sp.idx_val_sites_overflow;
                    out.funcs |= sp.idx_val_funcs;
                    out.funcs_overflow = out.funcs_overflow or sp.idx_val_funcs_overflow;
                } else {
                    out.tags |= sp.val_tags;
                    out.sites |= sp.val_sites;
                    out.sites_overflow = out.sites_overflow or sp.val_sites_overflow;
                    out.funcs |= sp.val_funcs;
                    out.funcs_overflow = out.funcs_overflow or sp.val_funcs_overflow;
                }
                out.const_kind = .top;
                const_ok = false;
            }
        }
        if (is_field and const_ok) {
            if (const_kind == .int and out.tags == TAG_INT) {
                out.const_kind = .int;
                out.const_i64 = const_i64;
            } else if (const_kind == .float and out.tags == TAG_FLOAT) {
                out.const_kind = .float;
                out.const_f64 = const_f64;
            }
        }
        return out;
    }

    fn constFact(self: *Solver, proto: *const bc.Proto, kidx: u16) Fact {
        if (kidx >= proto.constants.len) return Fact.ofNil();
        const cv = proto.constants[kidx];
        return switch (cv.tag) {
            .nil => Fact.ofNil(),
            .boolean => Fact.ofBool(cv.payload.bits != 0),
            .int => Fact.ofInt(cv.payload.int),
            .float => Fact.ofFloat(cv.payload.float),
            .heap_ref => blk: {
                if (cfg.Program.constString(proto, kidx)) |bytes| {
                    const sid = self.prog.string_map.get(bytes) orelse 0;
                    break :blk Fact.ofString(sid);
                }
                break :blk Fact.top();
            },
            else => Fact.top(),
        };
    }

    fn evalArith(op: bc.OpCode, lhs: Fact, rhs: Fact) Fact {
        if (lhs.isBottom() or rhs.isBottom()) return Fact.bottom();
        // Division & pow always produce float
        switch (op) {
            .div, .div_rk, .div_kr, .pow, .pow_rk, .pow_kr => return Fact.ofFloatAny(),
            else => {},
        }
        if (lhs.isPureInt() and rhs.isPureInt()) {
            if (lhs.const_kind != .int or rhs.const_kind != .int) return Fact.ofIntAny();
            const folded = switch (op) {
                .add, .add_rk, .add_kr => @addWithOverflow(lhs.const_i64, rhs.const_i64),
                .sub, .sub_rk, .sub_kr => @subWithOverflow(lhs.const_i64, rhs.const_i64),
                .mul, .mul_rk, .mul_kr => @mulWithOverflow(lhs.const_i64, rhs.const_i64),
                else => return Fact.ofIntAny(),
            };
            return if (folded[1] == 0) Fact.ofInt(folded[0]) else Fact.ofIntAny();
        }
        // Arithmetic rejects all non-numbers with TypeError (`src/arith.zig:61-63`),
        // so any non-faulting result tag depends strictly on the numeric subset of each operand.
        const lnum = lhs.tags & TAG_NUM;
        const rnum = rhs.tags & TAG_NUM;
        if (lnum == TAG_INT and rnum == TAG_INT) return Fact.ofIntAny();
        if (lnum != 0 and rnum != 0 and (lnum == TAG_FLOAT or rnum == TAG_FLOAT)) {
            return Fact.ofFloatAny();
        }
        return .{ .tags = TAG_NUM, .const_kind = .top };
    }

    fn evalCall(
        self: *Solver,
        fid: u32,
        pc: u32,
        ins: bc.Instr,
        state: []Fact,
        cur_loop: ?u32,
    ) void {
        const f = &self.prog.funcs[fid];
        const callee = self.readRegAt(fid, pc, state, ins.a);
        const is_var_args = ins.b == bc.all_results;
        const nargs: u16 = if (is_var_args) 0 else ins.b;
        const want_rets: u16 = if (ins.c == bc.all_results) 8 else ins.c;
        self.funcs[fid].calls_any = true;

        // 1. Known single builtin call
        if (callee.singleBuiltin()) |bid| {
            const has_adj_open_b = is_var_args and pc > 0 and
                f.pc_to_block[pc - 1] == f.pc_to_block[pc] and
                self.last_open_call_fid == fid and self.last_open_call_pc == pc - 1 and
                self.last_open_call_exact_one and
                f.proto.code[pc - 1].op == .call and f.proto.code[pc - 1].c == bc.all_results and
                f.proto.code[pc - 1].a > ins.a;
            const eff_nargs: u16 = if (has_adj_open_b) f.proto.code[pc - 1].a - ins.a else nargs;
            const ret0: Fact = switch (bid) {
                .b_print, .b_error => Fact.ofNil(),
                .b_tonumber => .{ .tags = TAG_INT | TAG_FLOAT | TAG_NIL, .const_kind = .top },
                .b_type => Fact.ofStringAny(),
                .math_floor, .math_ceil => blk: {
                    // Exact VM semantics: returns int if fits i64, else float (NEVER force int for large/inf float! Fixes C12/H22!)
                    if (eff_nargs >= 1) {
                        const a1 = self.readRegAt(fid, pc, state, ins.a + 1);
                        const nt = a1.tags & TAG_NUM;
                        if (nt == 0) break :blk Fact.bottom();
                        if (a1.isPureInt()) break :blk a1;
                        if (nt == TAG_INT) break :blk Fact.ofIntAny();
                    }
                    break :blk .{ .tags = TAG_INT | TAG_FLOAT, .const_kind = .top };
                },
                .math_abs => blk: {
                    if (eff_nargs >= 1) {
                        const a1 = self.readRegAt(fid, pc, state, ins.a + 1);
                        // Non-numeric inputs (e.g. `nil` from a dense array read) always fault in `math.abs`.
                        const nt = a1.tags & TAG_NUM;
                        if (nt == 0) break :blk Fact.bottom();
                        if (nt == TAG_INT) break :blk Fact.ofIntAny();
                        if (nt == TAG_FLOAT) break :blk Fact.ofFloatAny();
                    }
                    break :blk .{ .tags = TAG_INT | TAG_FLOAT, .const_kind = .top };
                },
                .math_sqrt => Fact.ofFloatAny(),
                .math_fmod => blk: {
                    // Exact VM semantics (`src/stdlib/math.zig:233-239`):
                    // Two ints yield `int`; if either arg is `float` (and both numeric), yields `float`.
                    // Non-numeric inputs fault, so any non-faulting result tag depends strictly on `tags & TAG_NUM`.
                    if (eff_nargs >= 2) {
                        const a1 = self.readRegAt(fid, pc, state, ins.a + 1);
                        const a2 = self.readRegAt(fid, pc, state, ins.a + 2);
                        const n1 = a1.tags & TAG_NUM;
                        const n2 = a2.tags & TAG_NUM;
                        if (n1 == 0 or n2 == 0) break :blk Fact.bottom();
                        if (n1 == TAG_INT and n2 == TAG_INT) break :blk Fact.ofIntAny();
                        if (n1 == TAG_FLOAT or n2 == TAG_FLOAT) break :blk Fact.ofFloatAny();
                    }
                    break :blk .{ .tags = TAG_INT | TAG_FLOAT, .const_kind = .top };
                },
                .math_min, .math_max => blk: {
                    // Every argument is validated as `int|float` (faults otherwise) and one is returned unchanged.
                    if (eff_nargs >= 1) {
                        var acc_num: u8 = 0;
                        var any_empty = false;
                        var k: u16 = 1;
                        while (k <= eff_nargs) : (k += 1) {
                            const nt = self.readRegAt(fid, pc, state, ins.a + k).tags & TAG_NUM;
                            if (nt == 0) any_empty = true;
                            acc_num |= nt;
                        }
                        if (any_empty) break :blk Fact.bottom();
                        if (acc_num == TAG_INT) break :blk Fact.ofIntAny();
                        if (acc_num == TAG_FLOAT) break :blk Fact.ofFloatAny();
                    }
                    break :blk .{ .tags = TAG_INT | TAG_FLOAT, .const_kind = .top };
                },
                else => Fact.top(),
            };
            // Pure 1-result builtins return exactly one value, so an open call to one is as exact as a fixed one.
            if (ins.c == bc.all_results) {
                self.last_open_call_fid = fid;
                self.last_open_call_pc = pc;
                self.last_open_call_exact_one = (bid != .b_print and bid != .b_error);
                self.last_open_ret_union = ret0;
                self.last_open_ret_facts = @splat(Fact.ofNil());
                self.last_open_ret_facts[0] = ret0;
                self.last_open_ret_extra = Fact.ofNil();
            }
            // Write return slots cleanly (zero stale facts even when want_rets > 4! Fixes H29!)
            var r_idx: u16 = 0;
            while (r_idx < want_rets) : (r_idx += 1) {
                const dst = ins.a + r_idx;
                if (dst >= f.num_regs) break;
                const rf = if (r_idx == 0) ret0 else Fact.ofNil();
                self.writeRegAt(fid, pc, state, dst, rf, cur_loop);
            }
            return;
        }

        // 2. User closure call (direct, guarded multi-target, or unknown)
        var ret_joined: [8]Fact = @splat(Fact.bottom());
        var ret_extra = Fact.bottom();
        var any_known_callee = false;
        var pending_callee = false;

        if ((callee.tags & TAG_CLOSURE) != 0) {
            if (callee.funcs_overflow) {
                for (1..self.prog.funcs.len) |target_fid_usize| {
                    if (!self.closure_created[target_fid_usize]) continue;
                    const target_fid: u32 = @intCast(target_fid_usize);
                    self.addCallEdge(fid, target_fid);
                    const tf = &self.prog.funcs[target_fid];
                    const tfp = &self.funcs[target_fid];
                    if (!tfp.reachable) {
                        tfp.reachable = true;
                        self.changed = true;
                    }
                    if (target_fid == fid) tfp.is_recursive = true;
                    for (0..tf.num_params) |pi| {
                        self.joinInto(&tfp.param_facts[pi], Fact.top());
                    }
                }
            } else if (callee.funcs != 0) {
                var fm = callee.funcs;
                while (fm != 0) {
                    const target_fid: u32 = @ctz(fm);
                    fm &= fm - 1;
                    if (target_fid >= self.prog.funcs.len) break;
                    any_known_callee = true;
                    self.addCallEdge(fid, target_fid);
                    const tf = &self.prog.funcs[target_fid];
                    const tfp = &self.funcs[target_fid];
                    if (!tfp.reachable) {
                        tfp.reachable = true;
                        self.changed = true;
                    }
                    if (target_fid == fid) tfp.is_recursive = true;
                    const has_adj_open = is_var_args and pc > 0 and
                        f.pc_to_block[pc - 1] == f.pc_to_block[pc] and
                        self.last_open_call_fid == fid and self.last_open_call_pc == pc - 1 and
                        f.proto.code[pc - 1].op == .call and f.proto.code[pc - 1].c == bc.all_results and
                        f.proto.code[pc - 1].a > ins.a;
                    const open_prefix: usize = if (has_adj_open) f.proto.code[pc - 1].a - (ins.a + 1) else 0;
                    // Propagate arguments to callee parameters (exact arity; missing args -> nil!)
                    for (0..tf.num_params) |pi| {
                        const arg_fact = if (is_var_args) blk_va: {
                            if (has_adj_open) {
                                if (pi < open_prefix) {
                                    break :blk_va self.readRegAt(fid, pc, state, ins.a + 1 + @as(u16, @intCast(pi)));
                                }
                                const ri = pi - open_prefix;
                                break :blk_va if (ri < 8) self.last_open_ret_facts[ri] else self.last_open_ret_extra;
                            }
                            break :blk_va Fact.top();
                        } else if (pi < nargs) self.readRegAt(fid, pc, state, ins.a + 1 + @as(u16, @intCast(pi))) else Fact.ofNil();
                        self.joinInto(&tfp.param_facts[pi], arg_fact);
                        if ((arg_fact.tags & TAG_TABLE) != 0) {
                            if (is_var_args) {
                                self.markEscapeMask(arg_fact.sites, arg_fact.sites_overflow, true, true, cur_loop);
                            }
                            self.markPassedAsCallArg(arg_fact.sites, arg_fact.sites_overflow);
                        }
                    }
                    if (is_var_args and has_adj_open and (self.last_open_ret_union.tags & TAG_TABLE) != 0) {
                        self.markEscapeMask(self.last_open_ret_union.sites, self.last_open_ret_union.sites_overflow, true, true, cur_loop);
                        self.markPassedAsCallArg(self.last_open_ret_union.sites, self.last_open_ret_union.sites_overflow);
                    }
                    // Propagate callee side effects to caller
                    self.addBits(&self.funcs[fid].may_grow_table, tfp.may_grow_table);
                    self.addBits(&self.funcs[fid].mutates_table, tfp.mutates_table);

                    // Merge callee return facts (wait until the callee has been analyzed at least once
                    // so call sites get no spurious `nil`; its first analysis asks for another round)
                    if (!tfp.analyzed) {
                        pending_callee = true;
                    } else if (tfp.has_ret) {
                        for (0..8) |ri| {
                            const rf = if (ri < tfp.ret_max_count or tfp.has_all_results_ret) tfp.ret_facts[ri] else Fact.ofNil();
                            if (rf.isBottom() and (ri < tfp.ret_max_count or tfp.has_all_results_ret)) {
                                pending_callee = true;
                            } else {
                                ret_joined[ri] = ret_joined[ri].join(rf);
                            }
                        }
                        ret_extra = ret_extra.join(tfp.ret_extra_fact).join(Fact.ofNil());
                    } else {
                        for (0..8) |ri| ret_joined[ri] = ret_joined[ri].join(Fact.ofNil());
                        ret_extra = ret_extra.join(Fact.ofNil());
                    }
                }
            }
        }

        if (callee.isBottom()) {
            // Nothing is known yet: whatever supplies the callee asks for another round.
            if (ins.c == bc.all_results) {
                self.last_open_call_fid = fid;
                self.last_open_call_pc = pc;
                self.last_open_call_exact_one = false;
                self.last_open_ret_union = Fact.bottom();
                self.last_open_ret_facts = @splat(Fact.bottom());
                self.last_open_ret_extra = Fact.bottom();
            }
            return;
        }
        if (!any_known_callee or (callee.tags & ~(TAG_CLOSURE | TAG_NIL)) != 0 or callee.funcs_overflow) {
            // Unknown / polymorphic callee: conservatively widen args & results
            var k: u16 = 1;
            while (k <= nargs) : (k += 1) {
                const af = self.readRegAt(fid, pc, state, ins.a + k);
                if ((af.tags & TAG_TABLE) != 0) {
                    self.markEscapeMask(af.sites, af.sites_overflow, true, true, cur_loop);
                    self.markPassedAsCallArg(af.sites, af.sites_overflow);
                }
            }
            self.addBits(&self.funcs[fid].may_grow_table, true);
            self.addBits(&self.funcs[fid].mutates_table, true);
            // Only a closure returns: calling anything else faults, so it adds no result.
            if (!hasExactCallees(callee)) {
                ret_joined = @splat(Fact.top());
                ret_extra = Fact.top();
            }
        }

        // Record exact union of all return slots when `ins.c == bc.all_results` for adjacent `set_list`!
        if (ins.c == bc.all_results) {
            var ru = Fact.bottom();
            for (0..8) |ri| {
                const rf = ret_joined[ri];
                if (!rf.isBottom() and !(rf.tags == TAG_NIL and ri > 0)) {
                    ru = ru.join(rf);
                }
            }
            if (!ret_extra.isBottom() and ret_extra.tags != TAG_NIL) {
                ru = ru.join(ret_extra);
            }
            if (ru.isBottom() and !pending_callee) ru = Fact.ofNil();
            self.last_open_call_fid = fid;
            self.last_open_call_pc = pc;
            self.last_open_call_exact_one = false;
            self.last_open_ret_union = ru;
            for (0..8) |ri| {
                const rf = ret_joined[ri];
                self.last_open_ret_facts[ri] = if (rf.isBottom() and !pending_callee) Fact.ofNil() else rf;
            }
            self.last_open_ret_extra = if (ret_extra.isBottom() and !pending_callee) Fact.ofNil() else ret_extra;
        }

        // Write EVERY requested return slot (even > 4! Fixes H29!)
        const write_count: u16 = if (ins.c == bc.all_results) @min(@as(u16, 8), f.num_regs -| ins.a) else ins.c;
        var r_idx: u16 = 0;
        while (r_idx < write_count) : (r_idx += 1) {
            const dst = ins.a + r_idx;
            if (dst >= f.num_regs) break;
            const rf = if (r_idx < 8) ret_joined[r_idx] else ret_extra;
            const wf = if (rf.isBottom() and !pending_callee) Fact.ofNil() else rf;
            self.writeRegAt(fid, pc, state, dst, wf, cur_loop);
        }
    }

    fn analyzeFunc(self: *Solver, fid: u32) !void {
        const f = &self.prog.funcs[fid];
        const fp = &self.funcs[fid];
        if (!fp.reachable or f.blocks.len == 0) return;

        const nregs: usize = f.num_regs;
        const state = self.state_buf[0..nregs];

        // Seed block 0 entry with parameter facts (and nil for non-param locals).
        // Non-param local cells are seeded only when a capturing `.closure` executes,
        // preventing pre-capture temporary register reuse from polluting `cell_facts`.
        for (0..nregs) |r| {
            const init_f = if (r < f.num_params) fp.param_facts[r] else Fact.ofNil();
            self.joinInto(&fp.block_in[r], init_f);
            self.joinInto(&fp.reg_union[r], init_f);
            if (r < f.num_params and f.reg_captured[r]) {
                if (f.reg_cell_idx[r]) |ci| self.joinInto(&fp.cell_facts[ci], init_f);
            }
        }

        // Every fact here only ever grows, in a lattice of finite height, so this ends.
        while (true) {
            const before = self.changed;
            self.changed = false;

            for (f.blocks) |blk| {
                const base = @as(usize, blk.id) * nregs;
                @memcpy(state, fp.block_in[base .. base + nregs]);

                // Skip dead blocks except block 0
                if (blk.id != 0) {
                    var any_live = false;
                    for (state) |sf| {
                        if (!sf.isBottom()) {
                            any_live = true;
                            break;
                        }
                    }
                    if (!any_live) continue;
                }

                var pc = blk.start_pc;
                while (pc < blk.end_pc) : (pc += 1) {
                    const ins = f.proto.code[pc];
                    const cur_loop = f.pc_loop_id[pc];
                    switch (ins.op) {
                        .load_nil => self.writeRegAt(fid, pc, state, ins.a, Fact.ofNil(), cur_loop),
                        .load_bool => self.writeRegAt(fid, pc, state, ins.a, Fact.ofBool(ins.b != 0), cur_loop),
                        .load_int => self.writeRegAt(fid, pc, state, ins.a, Fact.ofInt(ins.aux), cur_loop),
                        .load_const => self.writeRegAt(fid, pc, state, ins.a, self.constFact(f.proto, ins.b), cur_loop),
                        .close_upvalues => fp.closeCells(f, state, ins.a),
                        .move => {
                            const v = self.readRegAt(fid, pc, state, ins.b);
                            self.writeRegAt(fid, pc, state, ins.a, v, cur_loop);
                        },
                        .add, .sub, .mul, .div, .idiv, .mod, .pow => {
                            const l = self.readRegAt(fid, pc, state, ins.b);
                            const r = self.readRegAt(fid, pc, state, ins.c);
                            self.writeRegAt(fid, pc, state, ins.a, evalArith(ins.op, l, r), cur_loop);
                        },
                        .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk => {
                            const l = self.readRegAt(fid, pc, state, ins.b);
                            const r = self.constFact(f.proto, ins.c);
                            self.writeRegAt(fid, pc, state, ins.a, evalArith(ins.op, l, r), cur_loop);
                        },
                        .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => {
                            const l = self.constFact(f.proto, ins.c);
                            const r = self.readRegAt(fid, pc, state, ins.b);
                            self.writeRegAt(fid, pc, state, ins.a, evalArith(ins.op, l, r), cur_loop);
                        },
                        .band, .bor, .bxor, .shl, .shr, .sar, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .bnot => {
                            self.writeRegAt(fid, pc, state, ins.a, Fact.ofIntAny(), cur_loop);
                        },
                        .neg => {
                            const v = self.readRegAt(fid, pc, state, ins.b);
                            const res: Fact = if (v.isPureInt())
                                (if (v.const_kind == .int and v.const_i64 != std.math.minInt(i64)) Fact.ofInt(-v.const_i64) else Fact.ofIntAny())
                            else if (v.isPureFloat())
                                Fact.ofFloatAny()
                            else
                                .{ .tags = TAG_NUM, .const_kind = .top };
                            self.writeRegAt(fid, pc, state, ins.a, res, cur_loop);
                        },
                        .not, .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                            self.writeRegAt(fid, pc, state, ins.a, Fact.ofBoolAny(), cur_loop);
                        },
                        .len => {
                            const obj = self.readRegAt(fid, pc, state, ins.b);
                            if ((obj.tags & TAG_TABLE) != 0 and obj.sites_overflow) {
                                for (self.sites) |*sp| sp.has_len_query = true;
                            } else if ((obj.tags & TAG_TABLE) != 0) {
                                var m = obj.sites;
                                while (m != 0) {
                                    const sid: u32 = @ctz(m);
                                    m &= m - 1;
                                    if (sid < self.sites.len) self.sites[sid].has_len_query = true;
                                }
                            }
                            self.writeRegAt(fid, pc, state, ins.a, Fact.ofIntAny(), cur_loop);
                        },
                        .new_table => {
                            const sid = f.pc_site_id[pc] orelse 0;
                            self.writeRegAt(fid, pc, state, ins.a, Fact.ofSite(sid), cur_loop);
                        },
                        .get_index => {
                            const tbl = self.readRegAt(fid, pc, state, ins.b);
                            const key = self.readRegAt(fid, pc, state, ins.c);
                            const res = self.readFromTable(tbl, key, false, 0);
                            self.writeRegAt(fid, pc, state, ins.a, res, cur_loop);
                        },
                        .set_index => {
                            const tbl = self.readRegAt(fid, pc, state, ins.a);
                            const key = self.readRegAt(fid, pc, state, ins.b);
                            const val = self.readRegAt(fid, pc, state, ins.c);
                            // Sequential append check: is key the loop induction variable of a step-1 numeric for loop?
                            var seq = false;
                            if (cur_loop) |lid| {
                                const lp = f.loops[lid];
                                if (lp.is_for_loop and ins.b == lp.for_base_reg + 3) {
                                    seq = true;
                                }
                            }
                            self.propagateStore(fid, tbl, key, val, false, 0, seq, cur_loop);
                        },
                        .get_index2 => {
                            const tbl = self.readRegAt(fid, pc, state, ins.b);
                            const k1 = self.readRegAt(fid, pc, state, ins.c);
                            const k2 = self.readRegAt(fid, pc, state, @intCast(ins.aux));
                            const mid = self.readFromTable(tbl, k1, false, 0);
                            const res = self.readFromTable(mid, k2, false, 0);
                            self.writeRegAt(fid, pc, state, ins.a, res, cur_loop);
                        },
                        .set_index2 => {
                            const tbl = self.readRegAt(fid, pc, state, ins.a);
                            const k1 = self.readRegAt(fid, pc, state, ins.b);
                            const k2 = self.readRegAt(fid, pc, state, ins.c);
                            const val = self.readRegAt(fid, pc, state, @intCast(ins.aux));
                            const mid = self.readFromTable(tbl, k1, false, 0);
                            self.propagateStore(fid, mid, k2, val, false, 0, false, cur_loop);
                        },
                        .get_field => {
                            const tbl = self.readRegAt(fid, pc, state, ins.b);
                            const fname = cfg.Program.constString(f.proto, ins.c) orelse "";
                            const str_id = self.prog.string_map.get(fname) orelse 0;
                            const res = self.readFromTable(tbl, Fact.ofString(str_id), true, str_id);
                            self.writeRegAt(fid, pc, state, ins.a, res, cur_loop);
                        },
                        .set_field => {
                            const tbl = self.readRegAt(fid, pc, state, ins.a);
                            const fname = cfg.Program.constString(f.proto, ins.b) orelse "";
                            const str_id = self.prog.string_map.get(fname) orelse 0;
                            const val = self.readRegAt(fid, pc, state, ins.c);
                            self.propagateStore(fid, tbl, Fact.ofString(str_id), val, true, str_id, false, cur_loop);
                        },
                        .set_list => {
                            const tbl = self.readRegAt(fid, pc, state, ins.c);
                            if (ins.b == bc.all_results) {
                                // Dynamic multi-return into table constructor (`{ e1, e2, f(...) }`):
                                // if preceded directly by an open `.call`, preserve exact fixed + open return facts!
                                if (pc > blk.start_pc and self.last_open_call_fid == fid and self.last_open_call_pc == pc - 1 and
                                    f.proto.code[pc - 1].op == .call and f.proto.code[pc - 1].c == bc.all_results and
                                    f.proto.code[pc - 1].a >= ins.a)
                                {
                                    const prev_a = f.proto.code[pc - 1].a;
                                    var rr: u16 = ins.a;
                                    while (rr < prev_a) : (rr += 1) {
                                        const v = self.readRegAt(fid, pc, state, rr);
                                        const idx_val: i64 = @as(i64, ins.aux) + @as(i64, rr - ins.a);
                                        self.propagateStore(fid, tbl, Fact.ofInt(idx_val), v, false, 0, true, cur_loop);
                                    }
                                    if (!self.last_open_ret_union.isBottom()) {
                                        self.propagateStore(fid, tbl, Fact.ofIntAny(), self.last_open_ret_union, false, 0, false, cur_loop);
                                    }
                                } else {
                                    self.propagateStore(fid, tbl, Fact.ofIntAny(), Fact.top(), false, 0, false, cur_loop);
                                }
                            } else {
                                var k: u16 = 0;
                                while (k < ins.b) : (k += 1) {
                                    const v = self.readRegAt(fid, pc, state, ins.a + k);
                                    const idx_val: i64 = @as(i64, ins.aux) + @as(i64, k);
                                    self.propagateStore(fid, tbl, Fact.ofInt(idx_val), v, false, 0, true, cur_loop);
                                }
                            }
                        },
                        .get_global => {
                            // `u_cfg` admits only named builtins.
                            const name = cfg.Program.constString(f.proto, ins.b) orelse "";
                            const bid = cfg.BuiltinId.fromGlobalName(name) orelse return error.UnsupportedOperation;
                            self.writeRegAt(fid, pc, state, ins.a, Fact.ofBuiltin(bid), cur_loop);
                        },
                        .closure => {
                            const child_fid = f.child_func_ids[ins.b];
                            if (!self.closure_created[child_fid]) {
                                self.closure_created[child_fid] = true;
                                self.changed = true;
                            }
                            self.writeRegAt(fid, pc, state, ins.a, Fact.ofFunc(child_fid), cur_loop);
                            // Also mark child's captured stack regs as escaped and seed their cell_facts
                            const child = &self.prog.funcs[child_fid];
                            for (child.upvals) |uv| {
                                if (uv.in_stack and uv.index < f.num_regs) {
                                    const cv = state[uv.index];
                                    if (f.reg_cell_idx[uv.index]) |ci| {
                                        self.joinInto(&fp.cell_facts[ci], cv);
                                    }
                                    if ((cv.tags & TAG_TABLE) != 0) {
                                        self.markEscapeMask(cv.sites, cv.sites_overflow, true, true, cur_loop);
                                    }
                                }
                            }
                        },
                        .get_upval => {
                            if (self.resolveUpvalCell(fid, ins.b)) |loc| {
                                const uv_f = self.funcs[loc.owner].cell_facts[loc.cell];
                                self.writeRegAt(fid, pc, state, ins.a, if (uv_f.isBottom()) Fact.ofNil() else uv_f, cur_loop);
                            } else {
                                self.writeRegAt(fid, pc, state, ins.a, Fact.top(), cur_loop);
                            }
                        },
                        .set_upval => {
                            const val = self.readRegAt(fid, pc, state, ins.a);
                            if (self.resolveUpvalCell(fid, ins.b)) |loc| {
                                self.joinInto(&self.funcs[loc.owner].cell_facts[loc.cell], val);
                            }
                            if ((val.tags & TAG_TABLE) != 0) {
                                self.markEscapeMask(val.sites, val.sites_overflow, true, true, cur_loop);
                            }
                        },
                        .for_prep => {
                            const init_f = self.readRegAt(fid, pc, state, ins.a);
                            const step_f = self.readRegAt(fid, pc, state, ins.a + 2);
                            const inum = init_f.tags & TAG_NUM;
                            const snum = step_f.tags & TAG_NUM;
                            const iv_fact: Fact = if (inum == TAG_INT and snum == TAG_INT)
                                Fact.ofIntAny()
                            else if (inum != 0 and snum != 0 and (inum == TAG_FLOAT or snum == TAG_FLOAT))
                                Fact.ofFloatAny()
                            else
                                .{ .tags = TAG_NUM, .const_kind = .top };
                            self.writeRegAt(fid, pc, state, ins.a, iv_fact, cur_loop);
                            self.writeRegAt(fid, pc, state, ins.a + 3, iv_fact, cur_loop);
                            if (inum == TAG_INT and snum == TAG_INT and ins.a + 1 < f.num_regs and !f.reg_captured[ins.a + 1]) {
                                const lim_f = self.readRegAt(fid, pc, state, ins.a + 1);
                                if (!lim_f.isPureInt()) {
                                    self.writeRegAt(fid, pc, state, ins.a + 1, Fact.ofIntAny(), cur_loop);
                                }
                            } else if (inum != 0 and snum != 0 and (inum == TAG_FLOAT or snum == TAG_FLOAT) and ins.a + 1 < f.num_regs and !f.reg_captured[ins.a + 1]) {
                                const lim_f = self.readRegAt(fid, pc, state, ins.a + 1);
                                if (!lim_f.isPureFloat()) {
                                    self.writeRegAt(fid, pc, state, ins.a + 1, Fact.ofFloatAny(), cur_loop);
                                }
                            }
                        },
                        .for_loop => {
                            const iv = self.readRegAt(fid, pc, state, ins.a);
                            self.writeRegAt(fid, pc, state, ins.a + 3, iv, cur_loop);
                        },
                        .call => {
                            self.evalCall(fid, pc, ins, state, cur_loop);
                        },
                        .ret => {
                            self.addBits(&fp.has_ret, true);
                            if (ins.b == bc.all_results) {
                                self.addBits(&fp.has_all_results_ret, true);
                                if (pc > blk.start_pc and self.last_open_call_fid == fid and self.last_open_call_pc == pc - 1 and
                                    f.proto.code[pc - 1].op == .call and f.proto.code[pc - 1].c == bc.all_results and
                                    f.proto.code[pc - 1].a >= ins.a)
                                {
                                    const prev_a = f.proto.code[pc - 1].a;
                                    const prefix: usize = prev_a - ins.a;
                                    var rr: u16 = ins.a;
                                    while (rr < prev_a) : (rr += 1) {
                                        const rv = self.readRegAt(fid, pc, state, rr);
                                        const slot: usize = rr - ins.a;
                                        if (slot < 8) {
                                            self.joinInto(&fp.ret_facts[slot], rv);
                                        } else {
                                            self.joinInto(&fp.ret_extra_fact, rv);
                                        }
                                        if ((rv.tags & TAG_TABLE) != 0) {
                                            self.markEscapeMask(rv.sites, rv.sites_overflow, true, true, cur_loop);
                                        }
                                    }
                                    for (0..8) |ri| {
                                        const slot = prefix + ri;
                                        if (slot < 8) {
                                            self.joinInto(&fp.ret_facts[slot], self.last_open_ret_facts[ri]);
                                        } else {
                                            self.joinInto(&fp.ret_extra_fact, self.last_open_ret_facts[ri]);
                                        }
                                    }
                                    self.joinInto(&fp.ret_extra_fact, self.last_open_ret_extra);
                                    if ((self.last_open_ret_union.tags & TAG_TABLE) != 0) {
                                        self.markEscapeMask(self.last_open_ret_union.sites, self.last_open_ret_union.sites_overflow, true, true, cur_loop);
                                    }
                                } else {
                                    for (0..8) |ri| self.joinInto(&fp.ret_facts[ri], Fact.top());
                                    self.joinInto(&fp.ret_extra_fact, Fact.top());
                                    // Escaping all tables reachable in return range
                                    var r = ins.a;
                                    while (r < f.num_regs) : (r += 1) {
                                        const rv = self.readRegAt(fid, pc, state, r);
                                        if ((rv.tags & TAG_TABLE) != 0) {
                                            self.markEscapeMask(rv.sites, rv.sites_overflow, true, true, cur_loop);
                                        }
                                    }
                                }
                            } else {
                                if (ins.b > fp.ret_max_count) {
                                    fp.ret_max_count = ins.b;
                                    self.changed = true;
                                }
                                var k: u16 = 0;
                                while (k < ins.b) : (k += 1) {
                                    const rv = self.readRegAt(fid, pc, state, ins.a + k);
                                    if (k < 8) {
                                        self.joinInto(&fp.ret_facts[k], rv);
                                    } else {
                                        self.joinInto(&fp.ret_extra_fact, rv);
                                    }
                                    if ((rv.tags & TAG_TABLE) != 0) {
                                        self.markEscapeMask(rv.sites, rv.sites_overflow, true, true, cur_loop);
                                    }
                                }
                                var nk: u16 = ins.b;
                                while (nk < 8) : (nk += 1) {
                                    self.joinInto(&fp.ret_facts[nk], Fact.ofNil());
                                }
                                self.joinInto(&fp.ret_extra_fact, Fact.ofNil());
                            }
                        },
                        else => {},
                    }
                    if (ins.op == .call) {
                        if ((ins.c > 0 or ins.c == bc.all_results) and ins.a < f.num_regs) {
                            fp.pc_result[pc] = fp.pc_result[pc].join(state[ins.a]);
                        }
                    } else if (ins.op == .for_prep or ins.op == .for_loop) {
                        if (ins.a + 3 < f.num_regs) {
                            fp.pc_result[pc] = fp.pc_result[pc].join(state[ins.a + 3]);
                        }
                    } else if (cfg.writtenReg(ins)) |wr| {
                        if (wr < f.num_regs) {
                            fp.pc_result[pc] = fp.pc_result[pc].join(state[wr]);
                        }
                    }
                }

                // Propagate block exit state into all successor block entries.
                // When a block ends in `.for_prep` with int init & int step and uncaptured limit slot,
                // `emitForPrep` normalizes float limits to exact i64 (`for_norm_limit`) on the loop-body
                // fallthrough edge (skipping NaN / out-of-range), so `ins.a + 1` and `ins.a + 2` are
                // guaranteed pure `TAG_INT` inside the loop body!
                var for_body_blk: ?u32 = null;
                var for_base_r: u16 = 0;
                var for_body_is_flt: bool = false;
                var narrow_reg: ?u16 = null;
                var narrow_non_nil_blk: ?u32 = null;
                var narrow_falsy_blk: ?u32 = null;
                var narrow_nil_only_blk: ?u32 = null;
                if (blk.end_pc > blk.start_pc and blk.end_pc < f.proto.code.len) {
                    const last_pc = blk.end_pc - 1;
                    const last_ins = f.proto.code[last_pc];
                    const fall_blk = f.pc_to_block[blk.end_pc];
                    if (last_ins.op == .for_prep and last_ins.a + 3 < nregs and !f.reg_captured[last_ins.a + 1]) {
                        const i_tags = state[last_ins.a].tags & TAG_NUM;
                        const s_tags = state[last_ins.a + 2].tags & TAG_NUM;
                        if (i_tags == TAG_INT and s_tags == TAG_INT) {
                            for_body_blk = fall_blk;
                            for_base_r = last_ins.a;
                        } else if (i_tags != 0 and s_tags != 0 and (i_tags == TAG_FLOAT or s_tags == TAG_FLOAT)) {
                            for_body_blk = fall_blk;
                            for_base_r = last_ins.a;
                            for_body_is_flt = true;
                        }
                    } else if (last_ins.op == .jmp_if_true or last_ins.op == .jmp_if_false or last_ins.op == .jmp_if_not_nil or last_ins.op == .jeq_p) {
                        const tgt_i: i64 = @as(i64, last_pc) + 1 + last_ins.aux;
                        if (tgt_i >= 0 and @as(usize, @intCast(tgt_i)) < f.proto.code.len) {
                            const tgt_blk = f.pc_to_block[@intCast(tgt_i)];
                            if (tgt_blk != fall_blk) {
                                switch (last_ins.op) {
                                    .jmp_if_true => if (last_ins.a < nregs and !f.reg_captured[last_ins.a]) {
                                        narrow_reg = last_ins.a;
                                        narrow_non_nil_blk = tgt_blk;
                                        narrow_falsy_blk = fall_blk;
                                    },
                                    .jmp_if_false => if (last_ins.a < nregs and !f.reg_captured[last_ins.a]) {
                                        narrow_reg = last_ins.a;
                                        narrow_non_nil_blk = fall_blk;
                                        narrow_falsy_blk = tgt_blk;
                                    },
                                    .jmp_if_not_nil => if (last_ins.a < nregs and !f.reg_captured[last_ins.a]) {
                                        narrow_reg = last_ins.a;
                                        narrow_non_nil_blk = tgt_blk;
                                        narrow_nil_only_blk = fall_blk;
                                    },
                                    .jeq_p => {
                                        const prim: bc.Prim = @fromBackingInt(@intCast(last_ins.c));
                                        if (prim == .nil and last_ins.b < nregs and !f.reg_captured[last_ins.b]) {
                                            const on_true = (last_ins.a & bc.cmp_on_true) != 0;
                                            narrow_reg = last_ins.b;
                                            if (on_true) {
                                                narrow_nil_only_blk = tgt_blk;
                                                narrow_non_nil_blk = fall_blk;
                                            } else {
                                                narrow_non_nil_blk = tgt_blk;
                                                narrow_nil_only_blk = fall_blk;
                                            }
                                        }
                                    },
                                    else => {},
                                }
                            }
                        }
                    }
                }
                for (blk.succs) |sb| {
                    const sbase = @as(usize, sb) * nregs;
                    const is_for_body = (for_body_blk != null and sb == for_body_blk.?);
                    for (0..nregs) |r| {
                        if (is_for_body and !for_body_is_flt and (r == for_base_r + 1 or r == for_base_r + 2) and !state[r].isPureInt()) {
                            self.joinInto(&fp.block_in[sbase + r], Fact.ofIntAny());
                        } else if (is_for_body and for_body_is_flt and r == for_base_r + 1 and !state[r].isPureFloat()) {
                            self.joinInto(&fp.block_in[sbase + r], Fact.ofFloatAny());
                        } else if (narrow_reg != null and r == narrow_reg.?) {
                            var nf = state[r];
                            if (narrow_non_nil_blk != null and sb == narrow_non_nil_blk.?) {
                                const rem = nf.tags & ~TAG_NIL;
                                if (rem != 0) {
                                    nf.tags = rem;
                                    if (nf.const_kind == .nil) nf.const_kind = .top;
                                    self.joinInto(&fp.block_in[sbase + r], nf);
                                }
                            } else if (narrow_nil_only_blk != null and sb == narrow_nil_only_blk.?) {
                                if ((nf.tags & TAG_NIL) != 0) {
                                    self.joinInto(&fp.block_in[sbase + r], Fact.ofNil());
                                }
                            } else if (narrow_falsy_blk != null and sb == narrow_falsy_blk.?) {
                                const rem = nf.tags & (TAG_NIL | TAG_BOOL);
                                if (rem != 0) {
                                    if (rem == TAG_NIL) {
                                        self.joinInto(&fp.block_in[sbase + r], Fact.ofNil());
                                    } else {
                                        nf.tags = rem;
                                        nf.sites = 0;
                                        nf.sites_overflow = false;
                                        nf.funcs = 0;
                                        nf.funcs_overflow = false;
                                        if (nf.const_kind != .nil and nf.const_kind != .boolean) nf.const_kind = .top;
                                        self.joinInto(&fp.block_in[sbase + r], nf);
                                    }
                                }
                            } else {
                                self.joinInto(&fp.block_in[sbase + r], nf);
                            }
                        } else {
                            self.joinInto(&fp.block_in[sbase + r], state[r]);
                        }
                    }
                }
            }

            if (!self.changed) {
                self.changed = before;
                break;
            }
            self.changed = true;
        }
        if (!fp.analyzed) {
            fp.analyzed = true;
            self.changed = true;
        }
    }

    fn solveLifetimes(self: *Solver, failure: *cfg.FailureInfo) !void {
        const n = self.sites.len;

        // Compute sound backward register liveness for EVERY reachable function (used by both
        // table lifetime escape analysis AND loop-local string scratch / leaf inlining proofs).
        // only registers genuinely LIVE-IN at block `b` (or captured) taint `escapes_loop`
        // or `loop_carried`, preventing dead locals overwritten each iteration from blocking
        // G1 loop-scratch reuse or falsely tripping `UnprovedTableLifetime`.
        for (self.prog.funcs, 0..) |f, fid| {
            const fp = &self.funcs[fid];
            if (!fp.reachable) continue;
            const nblk = f.blocks.len;
            const words: usize = (@as(usize, f.num_regs) + 63) / 64;
            if (words == 0 or nblk == 0) continue;
            const blk_use = try self.mem.alloc(u64, nblk * words);
            const blk_def = try self.mem.alloc(u64, nblk * words);
            const live_in = try self.mem.alloc(u64, nblk * words);
            @memset(blk_use, 0);
            @memset(blk_def, 0);
            @memset(live_in, 0);

            const markUse = struct {
                fn run(u_arr: []u64, d_arr: []const u64, base: usize, r: u16, nregs: u16) void {
                    if (r >= nregs) return;
                    const w = r >> 6;
                    const bit = @as(u64, 1) << @intCast(r & 63);
                    if ((d_arr[base + w] & bit) == 0) u_arr[base + w] |= bit;
                }
            }.run;
            const markDef = struct {
                fn run(d_arr: []u64, base: usize, r: u16, nregs: u16) void {
                    if (r >= nregs) return;
                    const w = r >> 6;
                    const bit = @as(u64, 1) << @intCast(r & 63);
                    d_arr[base + w] |= bit;
                }
            }.run;

            for (f.blocks) |b| {
                const base = @as(usize, b.id) * words;
                var pc = b.start_pc;
                while (pc < b.end_pc) : (pc += 1) {
                    const ins = f.proto.code[pc];
                    switch (ins.op) {
                        .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table => {
                            markDef(blk_def, base, ins.a, f.num_regs);
                        },
                        .closure => {
                            for (0..f.num_regs) |rr| {
                                if (f.reg_captured[rr]) markUse(blk_use, blk_def, base, @intCast(rr), f.num_regs);
                            }
                            markDef(blk_def, base, ins.a, f.num_regs);
                        },
                        .move, .neg, .not, .bnot, .len, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .get_field => {
                            markUse(blk_use, blk_def, base, ins.b, f.num_regs);
                            markDef(blk_def, base, ins.a, f.num_regs);
                        },
                        .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .gt, .ge, .get_index => {
                            markUse(blk_use, blk_def, base, ins.b, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.c, f.num_regs);
                            markDef(blk_def, base, ins.a, f.num_regs);
                        },
                        .get_index2 => {
                            markUse(blk_use, blk_def, base, ins.b, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.c, f.num_regs);
                            if (ins.aux >= 0) markUse(blk_use, blk_def, base, @intCast(ins.aux), f.num_regs);
                            markDef(blk_def, base, ins.a, f.num_regs);
                        },
                        .set_upval, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
                            markUse(blk_use, blk_def, base, ins.a, f.num_regs);
                        },
                        .set_field => {
                            markUse(blk_use, blk_def, base, ins.a, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.c, f.num_regs);
                        },
                        .set_index => {
                            markUse(blk_use, blk_def, base, ins.a, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.b, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.c, f.num_regs);
                        },
                        .set_index2 => {
                            markUse(blk_use, blk_def, base, ins.a, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.b, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.c, f.num_regs);
                            if (ins.aux >= 0) markUse(blk_use, blk_def, base, @intCast(ins.aux), f.num_regs);
                        },

                        .for_prep => {
                            // `for_prep` reads only `a, a+1, a+2` and defines `a+3` on the body edge.
                            markUse(blk_use, blk_def, base, ins.a, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.a + 1, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.a + 2, f.num_regs);
                        },
                        .for_loop => {
                            // `for_loop` reads `a+3` directly when `for_idx_unmodified` is active.
                            markUse(blk_use, blk_def, base, ins.a, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.a + 1, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.a + 2, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.a + 3, f.num_regs);
                        },
                        .call => {
                            markUse(blk_use, blk_def, base, ins.a, f.num_regs);
                            if (ins.b == bc.all_results) {
                                var hi: u16 = f.num_regs;
                                if (pc > b.start_pc) {
                                    const prev = f.proto.code[pc - 1];
                                    if (prev.op == .call and prev.c == bc.all_results and prev.a >= ins.a + 1 and prev.a < hi) {
                                        hi = prev.a;
                                    }
                                }
                                var rr: u16 = ins.a + 1;
                                while (rr < hi) : (rr += 1) markUse(blk_use, blk_def, base, rr, f.num_regs);
                            } else {
                                var k: u16 = 1;
                                while (k <= ins.b) : (k += 1) markUse(blk_use, blk_def, base, ins.a + k, f.num_regs);
                            }
                            if (ins.c != bc.all_results) {
                                var k: u16 = 0;
                                while (k < ins.c) : (k += 1) markDef(blk_def, base, ins.a + k, f.num_regs);
                            }
                        },
                        .ret => {
                            if (ins.b == bc.all_results) {
                                var hi: u16 = f.num_regs;
                                if (pc > b.start_pc) {
                                    const prev = f.proto.code[pc - 1];
                                    if (prev.op == .call and prev.c == bc.all_results and prev.a >= ins.a and prev.a < hi) {
                                        hi = prev.a;
                                    }
                                }
                                var rr: u16 = ins.a;
                                while (rr < hi) : (rr += 1) markUse(blk_use, blk_def, base, rr, f.num_regs);
                            } else {
                                var k: u16 = 0;
                                while (k < ins.b) : (k += 1) markUse(blk_use, blk_def, base, ins.a + k, f.num_regs);
                            }
                        },
                        .set_list => {
                            markUse(blk_use, blk_def, base, ins.c, f.num_regs);
                            if (ins.b == bc.all_results) {
                                var rr: u16 = ins.a;
                                while (rr < f.num_regs) : (rr += 1) markUse(blk_use, blk_def, base, rr, f.num_regs);
                            } else {
                                var k: u16 = 0;
                                while (k < ins.b) : (k += 1) markUse(blk_use, blk_def, base, ins.a + k, f.num_regs);
                            }
                        },
                        .jlt, .jle, .jgt, .jge, .jeq => {
                            markUse(blk_use, blk_def, base, ins.b, f.num_regs);
                            markUse(blk_use, blk_def, base, ins.c, f.num_regs);
                        },
                        .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
                            markUse(blk_use, blk_def, base, ins.b, f.num_regs);
                        },
                        .jmp, .close_upvalues, .loop, .halt => {},
                        else => {
                            for (0..f.num_regs) |rr| markUse(blk_use, blk_def, base, @intCast(rr), f.num_regs);
                        },
                    }
                }
            }

            var lchanged = true;
            while (lchanged) {
                lchanged = false;
                var bi: usize = nblk;
                while (bi > 0) {
                    bi -= 1;
                    const b = f.blocks[bi];
                    const base = @as(usize, b.id) * words;
                    // On `for_prep` (fallthrough -> body) and `for_loop` (backedge -> body),
                    // the instruction defines `R[a+3]` specifically on the loop-body edge
                    // (not on the loop-skip/exit edge).
                    var edge_def_blk: ?u32 = null;
                    var edge_def_reg: u16 = 0;
                    if (b.end_pc > b.start_pc) {
                        const last_pc = b.end_pc - 1;
                        const last_ins = f.proto.code[last_pc];
                        if (last_ins.op == .for_prep and b.end_pc < f.proto.code.len) {
                            const body_b = f.pc_to_block[b.end_pc];
                            const loop_pc_i: i64 = @as(i64, last_pc) + 1 + last_ins.aux;
                            const after_pc: usize = if (loop_pc_i >= 0 and @as(usize, @intCast(loop_pc_i)) + 1 < f.proto.code.len)
                                @as(usize, @intCast(loop_pc_i)) + 1
                            else
                                f.proto.code.len;
                            const skip_b: ?u32 = if (after_pc < f.proto.code.len) f.pc_to_block[after_pc] else null;
                            if (skip_b == null or skip_b.? != body_b) {
                                edge_def_blk = body_b;
                                edge_def_reg = last_ins.a + 3;
                            }
                        } else if (last_ins.op == .for_loop) {
                            const t_i: i64 = @as(i64, last_pc) + 1 + last_ins.aux;
                            if (t_i >= 0 and @as(usize, @intCast(t_i)) < f.proto.code.len) {
                                const body_b = f.pc_to_block[@intCast(t_i)];
                                const exit_b: ?u32 = if (b.end_pc < f.proto.code.len) f.pc_to_block[b.end_pc] else null;
                                if (exit_b == null or exit_b.? != body_b) {
                                    edge_def_blk = body_b;
                                    edge_def_reg = last_ins.a + 3;
                                }
                            }
                        }
                    }
                    for (0..words) |w| {
                        var out_w: u64 = 0;
                        for (b.succs) |sid_b| {
                            var s_w = live_in[@as(usize, sid_b) * words + w];
                            if (edge_def_blk != null and sid_b == edge_def_blk.? and edge_def_reg < f.num_regs and (edge_def_reg >> 6) == w) {
                                s_w &= ~(@as(u64, 1) << @intCast(edge_def_reg & 63));
                            }
                            out_w |= s_w;
                        }
                        const new_in = blk_use[base + w] | (out_w & ~blk_def[base + w]);
                        if (new_in != live_in[base + w]) {
                            live_in[base + w] = new_in;
                            lchanged = true;
                        }
                    }
                }
            }

            const live_out = try self.mem.alloc(u64, nblk * words);
            @memset(live_out, 0);
            for (f.blocks) |b| {
                const base = @as(usize, b.id) * words;
                for (b.succs) |sid_b| {
                    const sbase = @as(usize, sid_b) * words;
                    for (0..words) |w| live_out[base + w] |= live_in[sbase + w];
                }
            }
            fp.live_in = live_in;
            fp.live_out = live_out;
            fp.live_words = words;
            if (n == 0) continue;

            for (f.blocks) |b| {
                const blk_loop = b.loop_id;
                const is_hdr = blk: {
                    if (blk_loop) |lid| {
                        if (f.loops[lid].header_pc == b.start_pc) break :blk true;
                    }
                    break :blk false;
                };
                const base = @as(usize, b.id) * words;
                for (0..f.num_regs) |r| {
                    const is_live = f.reg_captured[r] or ((live_in[base + (r >> 6)] & (@as(u64, 1) << @intCast(r & 63))) != 0);
                    if (!is_live) continue;
                    const rf = fp.block_in[@as(usize, b.id) * @as(usize, f.num_regs) + r];
                    if (rf.sites == 0) continue;
                    var m = rf.sites;
                    while (m != 0) {
                        const sid: usize = @ctz(m);
                        m &= m - 1;
                        if (sid >= n) break;
                        const sinfo = self.prog.sites[sid];
                        if (sinfo.func_id != fid) continue;
                        if (sinfo.loop_id) |slid| {
                            if (blk_loop == null or blk_loop.? != slid or is_hdr) {
                                self.sites[sid].escapes_loop = true;
                            }
                            if (is_hdr and blk_loop != null and blk_loop.? == slid) {
                                self.sites[sid].loop_carried = true;
                            }
                        }
                    }
                }
            }
        }

        // Closed-allowlist interprocedural parameter-escape summary (`param_escapes[fid][pi]`):
        // determines whether a table passed as parameter `pi` to user function `fid` can escape `fid`
        // (returned, stored into a table/upvalue/closure, captured, or passed to an escaping arg).
        for (self.prog.funcs, 0..) |f, fid| {
            const pe = try self.mem.alloc(bool, f.num_params);
            @memset(pe, n == 0 or !self.funcs[fid].reachable);
            self.funcs[fid].param_escapes = pe;
            const ue = try self.mem.alloc(bool, f.upvals.len);
            @memset(ue, n == 0 or !self.funcs[fid].reachable);
            self.funcs[fid].upval_escapes = ue;
        }
        if (n > 0) {
            // Alternate directions, so a chain of calls settles in a few rounds either way.
            var pe_changed = true;
            var pe_forward = true;
            while (pe_changed) : (pe_forward = !pe_forward) {
                pe_changed = false;
                for (0..self.prog.funcs.len) |order| {
                    const fid = if (pe_forward) order else self.prog.funcs.len - 1 - order;
                    const f = &self.prog.funcs[fid];
                    const fp = &self.funcs[fid];
                    if (!fp.reachable or (f.num_params == 0 and f.upvals.len == 0) or f.blocks.len == 0) continue;
                    const nreg = f.num_regs;
                    const nblk = f.blocks.len;
                    const words: usize = (@as(usize, nreg) + 63) / 64;
                    if (words == 0) continue;
                    const blk_in = try self.mem.alloc(u64, nblk * words);
                    const cur = try self.mem.alloc(u64, words);
                    const fstate = try self.mem.alloc(Fact, nreg);

                    // Check both parameters (kind=0) and upvalues (kind=1) with the exact same closed allowlist.
                    const total_slots = f.num_params + f.upvals.len;
                    for (0..total_slots) |slot_idx| {
                        const is_upval = slot_idx >= f.num_params;
                        const pi: usize = if (is_upval) slot_idx - f.num_params else slot_idx;
                        if (is_upval) {
                            if (fp.upval_escapes[pi]) continue;
                            // Reject if any nested child re-captures this upvalue.
                            var recap = false;
                            for (f.child_func_ids) |cfid| {
                                for (self.prog.funcs[cfid].upvals) |cuv| {
                                    if (!cuv.in_stack and cuv.index == pi) recap = true;
                                }
                            }
                            if (recap) {
                                fp.upval_escapes[pi] = true;
                                pe_changed = true;
                                continue;
                            }
                        } else {
                            if (fp.param_escapes[pi]) continue;
                            if (pi >= nreg or f.reg_captured[pi]) {
                                fp.param_escapes[pi] = true;
                                pe_changed = true;
                                continue;
                            }
                        }
                        @memset(blk_in, 0);
                        if (!is_upval) setBitSlice(blk_in[0..words], @intCast(pi));
                        var esc = false;
                        var chg = true;
                        var first_pass = true;
                        while (chg and !esc) {
                            chg = false;
                            for (f.blocks, 0..) |b, bi| {
                                const in_s = blk_in[bi * words .. (bi + 1) * words];
                                var any_in = is_upval and first_pass;
                                if (!any_in) {
                                    for (in_s) |w| {
                                        if (w != 0) {
                                            any_in = true;
                                            break;
                                        }
                                    }
                                }
                                if (!any_in) continue;
                                @memcpy(cur, in_s);
                                @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
                                var pc: u32 = b.start_pc;
                                while (pc < b.end_pc and !esc) : (pc += 1) {
                                    const ins = f.proto.code[pc];
                                    defer {
                                        if (ins.op == .call) {
                                            if (ins.c == bc.all_results) {
                                                var rr: u16 = ins.a;
                                                while (rr < nreg) : (rr += 1) fstate[rr] = Fact.top();
                                            } else {
                                                var rk: u16 = 0;
                                                while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) {
                                                    fstate[ins.a + rk] = if (rk == 0) fp.pc_result[pc] else Fact.top();
                                                }
                                            }
                                        } else if (ins.op == .for_prep or ins.op == .for_loop) {
                                            if (ins.a + 3 < nreg) fstate[ins.a + 3] = fp.pc_result[pc];
                                        } else if (cfg.writtenReg(ins)) |wr| {
                                            if (wr < nreg) fstate[wr] = fp.pc_result[pc];
                                        }
                                    }
                                    if (is_upval and ins.op == .get_upval and ins.b == pi) {
                                        if (ins.a >= nreg or f.reg_captured[ins.a]) {
                                            esc = true;
                                        } else {
                                            setBitSlice(cur, ins.a);
                                        }
                                        continue;
                                    }
                                    if (is_upval) {
                                        var any_c = false;
                                        for (cur) |w| if (w != 0) {
                                            any_c = true;
                                            break;
                                        };
                                        if (!any_c) continue;
                                    }

                                    switch (ins.op) {
                                        .move => {
                                            if (hasBitSlice(cur, ins.b)) {
                                                if (ins.a >= nreg or f.reg_captured[ins.a]) {
                                                    esc = true;
                                                } else {
                                                    setBitSlice(cur, ins.a);
                                                }
                                            } else {
                                                clearBitSlice(cur, ins.a);
                                            }
                                        },
                                        .get_field, .get_index => {
                                            if (ins.op == .get_index and hasBitSlice(cur, ins.c)) esc = true;
                                            clearBitSlice(cur, ins.a);
                                        },
                                        .get_index2 => {
                                            if (hasBitSlice(cur, ins.c)) esc = true;
                                            if (ins.aux >= 0 and hasBitSlice(cur, @intCast(ins.aux))) esc = true;
                                            clearBitSlice(cur, ins.a);
                                        },
                                        .set_field => {
                                            if (hasBitSlice(cur, ins.c)) esc = true;
                                            if (hasBitSlice(cur, ins.a) and (fp.readReg(f, pc, fstate, ins.c).tags & TAG_TABLE) != 0) esc = true;
                                        },
                                        .set_index => {
                                            if (hasBitSlice(cur, ins.b) or hasBitSlice(cur, ins.c)) esc = true;
                                            if (hasBitSlice(cur, ins.a) and (fp.readReg(f, pc, fstate, ins.c).tags & TAG_TABLE) != 0) esc = true;
                                        },
                                        .set_list => {
                                            if (hasBitSlice(cur, ins.c)) {
                                                if (ins.b == bc.all_results) {
                                                    esc = true;
                                                } else {
                                                    var k: u16 = 0;
                                                    while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                                        if (hasBitSlice(cur, ins.a + k) or (fp.readReg(f, pc, fstate, ins.a + k).tags & TAG_TABLE) != 0) esc = true;
                                                    }
                                                }
                                            } else if (ins.b == bc.all_results) {
                                                var rr: u16 = ins.a;
                                                while (rr < nreg) : (rr += 1) {
                                                    if (hasBitSlice(cur, rr)) esc = true;
                                                }
                                            } else {
                                                var k: u16 = 0;
                                                while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                                                    if (hasBitSlice(cur, ins.a + k)) esc = true;
                                                }
                                            }
                                        },
                                        .set_index2 => {
                                            if (hasBitSlice(cur, ins.a) or hasBitSlice(cur, ins.b) or hasBitSlice(cur, ins.c)) esc = true;
                                            if (ins.aux >= 0 and hasBitSlice(cur, @intCast(ins.aux))) esc = true;
                                        },
                                        .len, .not, .eq, .ne, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table, .closure => {
                                            clearBitSlice(cur, ins.a);
                                        },
                                        .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .lt, .le, .gt, .ge, .concat => {
                                            if (hasBitSlice(cur, ins.b) or hasBitSlice(cur, ins.c)) esc = true;
                                            clearBitSlice(cur, ins.a);
                                        },
                                        .set_global => {
                                            if (hasBitSlice(cur, ins.a)) esc = true;
                                        },
                                        .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot => {
                                            if (hasBitSlice(cur, ins.b)) esc = true;
                                            clearBitSlice(cur, ins.a);
                                        },
                                        .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jeq, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues, .halt => {},
                                        .jlt, .jle, .jgt, .jge => {
                                            if (hasBitSlice(cur, ins.b) or hasBitSlice(cur, ins.c)) esc = true;
                                        },
                                        .jlt_k, .jle_k, .jgt_k, .jge_k => {
                                            if (hasBitSlice(cur, ins.b)) esc = true;
                                        },
                                        .for_prep, .for_loop => {
                                            if (hasBitSlice(cur, ins.a) or hasBitSlice(cur, ins.a + 1) or hasBitSlice(cur, ins.a + 2)) esc = true;
                                            clearBitSlice(cur, ins.a + 3);
                                            if (ins.op == .for_prep) clearBitSlice(cur, ins.a);
                                        },
                                        .call => {
                                            // Calling a closure parameter/upvalue (`ins.a`) invokes it via CLOSURE_ENV
                                            // without escaping the closure value itself; still check all arguments below!
                                            if (ins.b == bc.all_results) {
                                                var rr: u16 = ins.a + 1;
                                                while (rr < nreg) : (rr += 1) {
                                                    if (hasBitSlice(cur, rr)) esc = true;
                                                }
                                            } else {
                                                const cf = fp.readReg(f, pc, fstate, ins.a);
                                                var k: u16 = 0;
                                                while (k < ins.b and ins.a + 1 + k < nreg and !esc) : (k += 1) {
                                                    if (!hasBitSlice(cur, ins.a + 1 + k)) continue;
                                                    if (cf.singleBuiltin()) |bid| {
                                                        if (bid != .b_print and bid != .b_type) esc = true;
                                                    } else if ((cf.tags & ~(TAG_CLOSURE | TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                                                        var fm = cf.funcs;
                                                        while (fm != 0) {
                                                            const cfid: usize = @ctz(fm);
                                                            fm &= fm - 1;
                                                            if (cfid >= self.prog.funcs.len) {
                                                                esc = true;
                                                                break;
                                                            }
                                                            if (k < self.funcs[cfid].param_escapes.len and self.funcs[cfid].param_escapes[k]) {
                                                                esc = true;
                                                                break;
                                                            }
                                                        }
                                                    } else {
                                                        esc = true;
                                                    }
                                                }
                                            }
                                            if (ins.c == bc.all_results) {
                                                var rr: u16 = ins.a;
                                                while (rr < nreg) : (rr += 1) clearBitSlice(cur, rr);
                                            } else {
                                                var rk: u16 = 0;
                                                while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) clearBitSlice(cur, ins.a + rk);
                                            }
                                        },
                                        .set_upval => {
                                            if (hasBitSlice(cur, ins.a)) esc = true;
                                        },
                                        .ret => {
                                            if (ins.b == bc.all_results) {
                                                var rr: u16 = ins.a;
                                                while (rr < nreg) : (rr += 1) {
                                                    if (hasBitSlice(cur, rr)) esc = true;
                                                }
                                            } else {
                                                var rk: u16 = 0;
                                                while (rk < ins.b and ins.a + rk < nreg) : (rk += 1) {
                                                    if (hasBitSlice(cur, ins.a + rk)) esc = true;
                                                }
                                            }
                                        },
                                        else => {
                                            // Any other opcode (set_list, set_index2, etc.) conservatively escapes if `cur` is non-empty!
                                            for (cur) |w| {
                                                if (w != 0) esc = true;
                                            }
                                        },
                                    }
                                }
                                if (!esc) {
                                    for (b.succs) |sb| {
                                        const sbase = @as(usize, sb) * words;
                                        for (0..words) |w| {
                                            const edge_w = cur[w] & fp.live_in[sbase + w];
                                            const next = blk_in[sbase + w] | edge_w;
                                            if (next != blk_in[sbase + w]) {
                                                blk_in[sbase + w] = next;
                                                chg = true;
                                            }
                                        }
                                    }
                                }
                            }
                            first_pass = false;
                        }
                        if (esc) {
                            if (is_upval) {
                                fp.upval_escapes[pi] = true;
                            } else {
                                fp.param_escapes[pi] = true;
                            }
                            pe_changed = true;
                        }
                    }
                }
            }

            // Now apply exact call-argument escape using converged `param_escapes`!
            for (self.prog.funcs, 0..) |f, fid| {
                const fp = &self.funcs[fid];
                if (!fp.reachable or f.num_regs == 0) continue;
                const nreg = f.num_regs;
                const fstate = try self.mem.alloc(Fact, nreg);
                for (f.blocks, 0..) |b, bi| {
                    @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
                    var pc: u32 = b.start_pc;
                    while (pc < b.end_pc) : (pc += 1) {
                        const ins = f.proto.code[pc];
                        defer {
                            if (ins.op == .call) {
                                if (ins.c == bc.all_results) {
                                    var rr: u16 = ins.a;
                                    while (rr < nreg) : (rr += 1) fstate[rr] = Fact.top();
                                } else {
                                    var rk: u16 = 0;
                                    while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) {
                                        fstate[ins.a + rk] = if (rk == 0) fp.pc_result[pc] else Fact.top();
                                    }
                                }
                            } else if (ins.op == .for_prep or ins.op == .for_loop) {
                                if (ins.a + 3 < nreg) fstate[ins.a + 3] = fp.pc_result[pc];
                            } else if (cfg.writtenReg(ins)) |wr| {
                                if (wr < nreg) fstate[wr] = fp.pc_result[pc];
                            }
                        }
                        if (ins.op != .call or ins.b == bc.all_results) continue;
                        const cf = fp.readReg(&f, pc, fstate, ins.a);
                        if ((cf.tags & ~(TAG_CLOSURE | TAG_NIL)) != 0 or cf.funcs_overflow or cf.funcs == 0) continue;
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                            const af = fp.readReg(&f, pc, fstate, ins.a + 1 + k);
                            if ((af.tags & TAG_TABLE) == 0) continue;
                            var arg_esc = false;
                            var fm = cf.funcs;
                            while (fm != 0) {
                                const cfid: usize = @ctz(fm);
                                fm &= fm - 1;
                                if (cfid >= self.prog.funcs.len) {
                                    arg_esc = true;
                                    break;
                                }
                                if (k < self.funcs[cfid].param_escapes.len and self.funcs[cfid].param_escapes[k]) {
                                    arg_esc = true;
                                    break;
                                }
                            }
                            if (arg_esc) {
                                self.markEscapeMask(af.sites, af.sites_overflow, true, true, b.loop_id);
                            }
                        }
                    }
                }
            }
        }

        if (n == 0) return;

        // Transitive closure on container points-to graph (up to 64 sites via bitmask)
        const reach = try self.mem.alloc(u64, n);
        for (self.sites, 0..) |sp, i| reach[i] = sp.stored_into_sites;

        var changed = true;
        while (changed) {
            changed = false;
            for (0..n) |i| {
                var m = reach[i];
                var next = m;
                while (m != 0) {
                    const j: usize = @ctz(m);
                    m &= m - 1;
                    if (j < n) next |= reach[j];
                }
                if (next != reach[i]) {
                    reach[i] = next;
                    changed = true;
                }
            }
        }

        // Transitively propagate escapes_func and escapes_loop along stored_into_sites edges:
        // any child stored inside a loop-escaping / func-escaping parent MUST also escape!
        var esc_changed = true;
        while (esc_changed) {
            esc_changed = false;
            for (self.sites, 0..) |sp_p, i| {
                const p_lp = self.prog.sites[i].loop_id;
                const p_esc_lp = sp_p.escapes_loop or sp_p.escapes_func or p_lp == null;
                if (!p_esc_lp and !sp_p.escapes_func) continue;
                if (sp_p.stored_into_overflow) {
                    for (self.sites) |*sp_c| {
                        if (sp_p.escapes_func and !sp_c.escapes_func) {
                            sp_c.escapes_func = true;
                            esc_changed = true;
                        }
                        if (p_esc_lp and !sp_c.escapes_loop) {
                            sp_c.escapes_loop = true;
                            esc_changed = true;
                        }
                    }
                    continue;
                }
                var m = sp_p.stored_into_sites;
                while (m != 0) {
                    const j: usize = @ctz(m);
                    m &= m - 1;
                    if (j >= n) break;
                    if (sp_p.escapes_func and !self.sites[j].escapes_func) {
                        self.sites[j].escapes_func = true;
                        esc_changed = true;
                    }
                    if (p_esc_lp and !self.sites[j].escapes_loop) {
                        self.sites[j].escapes_loop = true;
                        esc_changed = true;
                    }
                }
            }
        }

        // Collect all sites ever stored into any container or capture cell.
        var stored_any: u64 = 0;
        var stored_any_ovf: bool = false;
        for (self.sites) |sp_o| {
            stored_any |= sp_o.stored_into_sites;
            stored_any_ovf = stored_any_ovf or sp_o.stored_into_overflow;
        }
        for (self.funcs) |fp_o| {
            for (fp_o.cell_facts) |cf| {
                stored_any |= cf.sites;
                stored_any_ovf = stored_any_ovf or cf.sites_overflow;
            }
        }

        // Compute per-function live_in again? We already have it per-function below via a helper,
        // or inspect candidate non-escaping loop sites directly using sound per-PC backward liveness!
        for (self.sites, 0..) |*sp, i| {
            const site_info = self.prog.sites[i];
            sp.reach_sites = reach[i];
            const self_cycle = if (i < 64) ((reach[i] & (@as(u64, 1) << @intCast(i))) != 0) else sp.stored_into_overflow;
            sp.has_cycle = self_cycle;

            if (self_cycle and site_info.loop_id != null and sp.loop_carried) {
                // Unbounded loop-allocated escaping cyclic churn -> clean lifetime refusal (ZERO tracing GC!)
                failure.* = .{
                    .line = site_info.line,
                    .op = "new_table",
                };
                return error.UnprovedTableLifetime;
            }

            if (!sp.escapes_func and site_info.loop_id == null) {
                sp.lifetime = .stack_frame;
            } else if (!sp.escapes_loop and site_info.loop_id != null) {
                sp.lifetime = .loop_scratch;
            } else if (!sp.escapes_func) {
                sp.lifetime = .enclosing_region;
                // Deterministic 2-slot ping-pong replacement lifetime (ZERO tracing GC):
                // If a loop-allocated table never escapes its function, is never stored into any
                // container/cell, and at its `new_table` PC at most ONE non-captured live
                // register can hold a prior instance of this site, then 1 slot (count=0) or
                // 2 ping-pong slots (count=1) are 100% sound and keep RSS flat!
                if (site_info.loop_id != null and i < 64 and !stored_any_ovf and
                    (stored_any & (@as(u64, 1) << @intCast(i))) == 0)
                {
                    if (try self.checkPingPong(site_info.func_id, site_info.pc, @intCast(i))) |pp_res| {
                        if (pp_res.carry_reg) |creg| {
                            sp.lifetime = .loop_ping_pong;
                            sp.ping_pong_carry_reg = creg;
                        } else {
                            sp.lifetime = .loop_scratch;
                        }
                    }
                }
            } else {
                sp.lifetime = .program_arena;
            }
        }
    }

    const PingPongRes = struct { carry_reg: ?u16 };

    /// Sound per-PC backward liveness check at `site_pc` (`new_table`) for site `sid`.
    /// Returns `.{ .carry_reg = null }` if 0 live regs hold `sid` (single-slot `.loop_scratch`),
    /// `.{ .carry_reg = r }` if exactly 1 non-captured live reg holds `sid` (2-slot `.loop_ping_pong`),
    /// or `null` if >1 regs, a captured reg, or site-mask overflow could hold `sid`.
    fn checkPingPong(self: *Solver, fid: u32, site_pc: u32, sid: u32) !?PingPongRes {
        const f = &self.prog.funcs[fid];
        const fp = &self.funcs[fid];
        const nblk = f.blocks.len;
        const words: usize = (@as(usize, f.num_regs) + 63) / 64;
        if (words == 0 or nblk == 0 or sid >= 64) return null;
        const site_bit: u64 = @as(u64, 1) << @intCast(sid);

        // Find block containing `site_pc`
        var site_blk: ?usize = null;
        for (f.blocks, 0..) |b, bi| {
            if (site_pc >= b.start_pc and site_pc < b.end_pc) {
                site_blk = bi;
                break;
            }
        }
        const sbi = site_blk orelse return null;

        // Compute block-level live_in for `f`
        const blk_use = try self.mem.alloc(u64, nblk * words);
        const blk_def = try self.mem.alloc(u64, nblk * words);
        const live_in = try self.mem.alloc(u64, nblk * words);
        @memset(blk_use, 0);
        @memset(blk_def, 0);
        @memset(live_in, 0);

        const stepBack = livenessStep;

        const tmp = try self.mem.alloc(u64, words);
        for (f.blocks) |b| {
            const base = @as(usize, b.id) * words;
            @memset(tmp, 0);
            var pc = b.end_pc;
            while (pc > b.start_pc) {
                pc -= 1;
                stepBack(tmp, f, f.proto.code[pc]);
            }
            @memcpy(blk_use[base .. base + words], tmp);
            // Also compute exact blk_def by running with all-1s start: anything cleared is defined before use
            @memset(tmp, ~@as(u64, 0));
            pc = b.end_pc;
            while (pc > b.start_pc) {
                pc -= 1;
                stepBack(tmp, f, f.proto.code[pc]);
            }
            for (0..words) |w| blk_def[base + w] = ~tmp[w];
        }

        var changed = true;
        while (changed) {
            changed = false;
            var bi: usize = nblk;
            while (bi > 0) {
                bi -= 1;
                const b = f.blocks[bi];
                const base = @as(usize, b.id) * words;
                for (0..words) |w| {
                    var out_w: u64 = 0;
                    for (b.succs) |sid_b| out_w |= live_in[@as(usize, sid_b) * words + w];
                    const new_in = blk_use[base + w] | (out_w & ~blk_def[base + w]);
                    if (new_in != live_in[base + w]) {
                        live_in[base + w] = new_in;
                        changed = true;
                    }
                }
            }
        }

        // Compute exact `live_after[site_pc]` by walking backward from `b.end_pc` down to `site_pc + 1`
        const sb = f.blocks[sbi];
        @memset(tmp, 0);
        for (sb.succs) |sid_b| {
            for (0..words) |w| tmp[w] |= live_in[@as(usize, sid_b) * words + w];
        }
        var pc = sb.end_pc;
        while (pc > site_pc + 1) {
            pc -= 1;
            stepBack(tmp, f, f.proto.code[pc]);
        }

        const dst_reg = f.proto.code[site_pc].a;
        var carry: ?u16 = null;
        for (0..f.num_regs) |r| {
            if (r == dst_reg) continue;
            const live_r = f.reg_captured[r] or ((tmp[r >> 6] & (@as(u64, 1) << @intCast(r & 63))) != 0);
            if (!live_r) continue;
            const rf = fp.reg_union[r];
            if (rf.sites_overflow) return null;
            if ((rf.sites & site_bit) != 0) {
                if (f.reg_captured[r]) return null;
                if (carry != null) return null; // >1 live register can hold `sid` -> reject!
                carry = @intCast(r);
            }
        }
        return .{ .carry_reg = carry };
    }
};

pub fn solve(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    options: *const passes.Options,
    failure: *cfg.FailureInfo,
) !ProofResult {
    _ = options;
    const funcs = try mem.alloc(FuncProof, prog.funcs.len);
    for (prog.funcs, 0..) |f, fid| {
        const param_facts = try mem.alloc(Fact, f.num_params);
        @memset(param_facts, Fact.bottom());
        const cell_facts = try mem.alloc(Fact, f.num_local_cells);
        @memset(cell_facts, Fact.bottom());
        const block_in = try mem.alloc(Fact, f.blocks.len * @as(usize, f.num_regs));
        @memset(block_in, Fact.bottom());
        const reg_union = try mem.alloc(Fact, f.num_regs);
        @memset(reg_union, Fact.bottom());
        const pc_result = try mem.alloc(Fact, f.proto.code.len);
        @memset(pc_result, Fact.bottom());

        funcs[fid] = .{
            .func_id = @intCast(fid),
            .reachable = (fid == 0),
            .param_facts = param_facts,
            .cell_facts = cell_facts,
            .block_in = block_in,
            .reg_union = reg_union,
            .pc_result = pc_result,
        };
    }

    const sites = try mem.alloc(SiteProof, prog.sites.len);
    for (sites, 0..) |*sp, i| {
        sp.* = .{
            .site_id = @intCast(i),
            .merge_group = @intCast(i),
        };
    }

    for (funcs, try Solver.computePcCellShared(mem, prog)) |*fp, shared| fp.pc_cell_shared = shared;
    const closure_created = try mem.alloc(bool, prog.funcs.len);
    @memset(closure_created, false);
    const call_edges = try mem.alloc(std.ArrayList(u32), prog.funcs.len);
    for (call_edges) |*el| el.* = .empty;

    var max_nregs: usize = 0;
    for (prog.funcs) |f| {
        if (f.num_regs > max_nregs) max_nregs = f.num_regs;
    }
    const state_buf = try mem.alloc(Fact, max_nregs);

    // Syntactic pre-pass: collect straight-line constructor `set_field` keys for each `new_table` site
    // before the table register is ever read, copied, overwritten, or crosses a branch/call.
    for (prog.sites, 0..) |sinfo, sid| {
        const sf = &prog.funcs[sinfo.func_id];
        const scode = sf.proto.code;
        if (sinfo.pc >= scode.len) continue;
        const treg = scode[sinfo.pc].a;
        if (treg >= sf.num_regs) continue;
        // Locate basic block end for `sinfo.pc`
        var bend: u32 = @intCast(scode.len);
        for (sf.blocks) |blk| {
            if (sinfo.pc >= blk.start_pc and sinfo.pc < blk.end_pc) {
                bend = blk.end_pc;
                break;
            }
        }
        var spc: u32 = sinfo.pc + 1;
        while (spc < bend) : (spc += 1) {
            const sins = scode[spc];
            switch (sins.op) {
                .set_field => {
                    if (sins.a == treg and sins.c != treg) {
                        const fname = cfg.Program.constString(sf.proto, sins.b) orelse "";
                        if (prog.string_map.get(fname)) |str_id| {
                            sites[sid].addCtorField(str_id);
                        }
                    } else if (sins.c == treg) {
                        break;
                    }
                },
                .load_nil, .load_bool, .load_int, .load_const, .new_table => {
                    if (sins.a == treg) break;
                },
                .set_list => {
                    if (sins.c == treg or sins.b == bc.all_results) break;
                    if (treg >= sins.a and treg < sins.a +| sins.b) break;
                },
                .set_index => {
                    if (sins.a == treg or sins.b == treg or sins.c == treg) break;
                },
                .move, .neg, .not, .bnot, .len, .get_field, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => {
                    if (sins.a == treg or sins.b == treg) break;
                },
                .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .get_index => {
                    if (sins.a == treg or sins.b == treg or sins.c == treg) break;
                },
                .get_upval, .get_global => {
                    if (sins.a == treg) break;
                },
                else => break,
            }
        }
    }

    var solver = Solver{
        .mem = mem,
        .prog = prog,
        .funcs = funcs,
        .sites = sites,
        .closure_created = closure_created,
        .call_edges = call_edges,
        .state_buf = state_buf,
    };

    // Interprocedural fixpoint. Facts only grow, in a lattice of finite height, so it ends; stopping
    // earlier would leave facts that are not true. Rounds alternate direction so that a chain of
    // calls settles in a few rounds whether facts flow up or down the function numbering.
    var forward = true;
    while (true) {
        solver.changed = false;
        for (0..prog.funcs.len) |i| {
            try solver.analyzeFunc(@intCast(if (forward) i else prog.funcs.len - 1 - i));
        }
        if (!solver.changed) break;
        forward = !forward;
    }

    // A parameter that no executable call fills carries no information
    for (funcs) |*fp| {
        if (!fp.reachable) continue;
        for (fp.param_facts) |*pf| {
            if (pf.isBottom()) pf.* = Fact.top();
        }
    }

    try checkBuiltinFlows(&solver, failure);

    // Compute true call-graph recursion (both direct and mutual SCC cycles) from exact evalCall
    // call edges so proper tail-call elimination triggers on recursive SCCs without eliding
    // frames from non-recursive tracebacks.
    {
        const nfn = prog.funcs.len;
        const vis = try mem.alloc(bool, nfn);
        const queue = try mem.alloc(u32, nfn);
        for (0..nfn) |start| {
            if (!funcs[start].reachable or funcs[start].is_recursive) continue;
            @memset(vis, false);
            var qh: usize = 0;
            var qt: usize = 0;
            for (solver.call_edges[start].items) |nxt| {
                if (nxt == start) {
                    funcs[start].is_recursive = true;
                    break;
                }
                if (!vis[nxt]) {
                    vis[nxt] = true;
                    queue[qt] = nxt;
                    qt += 1;
                }
            }
            while (!funcs[start].is_recursive and qh < qt) {
                const cur = queue[qh];
                qh += 1;
                for (solver.call_edges[cur].items) |nxt| {
                    if (nxt == start) {
                        funcs[start].is_recursive = true;
                        break;
                    }
                    if (!vis[nxt]) {
                        vis[nxt] = true;
                        queue[qt] = nxt;
                        qt += 1;
                    }
                }
            }
        }
    }

    // Static lifetime & cycle analysis (refuses unbounded escaping cyclic churn!)
    try solver.solveLifetimes(failure);

    // Compute per-loop CFG-sound constant step AND exact static constant trip count
    // (`for_prep` init/limit/step regs must each have a single integer constant across all incoming paths).
    const loop_const_step = try mem.alloc([]?i64, prog.funcs.len);
    const loop_const_trips = try mem.alloc([]?u64, prog.funcs.len);
    for (prog.funcs, 0..) |f, fid| {
        const steps = try mem.alloc(?i64, f.loops.len);
        const trips = try mem.alloc(?u64, f.loops.len);
        @memset(steps, null);
        @memset(trips, null);
        for (f.loops, 0..) |lp, lid| {
            if (lp.is_for_loop) {
                if (lp.for_prep_pc) |ppc| {
                    const bid = f.pc_to_block[ppc];
                    const init_r = lp.for_base_reg;
                    const lim_r = lp.for_base_reg + 1;
                    const step_r = lp.for_base_reg + 2;
                    var in_fact = funcs[fid].block_in[@as(usize, bid) * @as(usize, f.num_regs) + @as(usize, init_r)];
                    var lm_fact = funcs[fid].block_in[@as(usize, bid) * @as(usize, f.num_regs) + @as(usize, lim_r)];
                    var st_fact = funcs[fid].block_in[@as(usize, bid) * @as(usize, f.num_regs) + @as(usize, step_r)];
                    var p = f.blocks[bid].start_pc;
                    while (p < ppc) : (p += 1) {
                        const ins = f.proto.code[p];
                        if (cfg.writtenReg(ins)) |wr| {
                            if (wr == init_r) in_fact = funcs[fid].pc_result[p];
                            if (wr == lim_r) lm_fact = funcs[fid].pc_result[p];
                            if (wr == step_r) st_fact = funcs[fid].pc_result[p];
                        }
                    }
                    if (st_fact.tags == TAG_INT and st_fact.const_kind == .int and st_fact.const_i64 != 0) {
                        const step_v = st_fact.const_i64;
                        steps[lid] = step_v;
                        if (in_fact.tags == TAG_INT and in_fact.const_kind == .int and
                            lm_fact.tags == TAG_INT and lm_fact.const_kind == .int)
                        {
                            const init_v = in_fact.const_i64;
                            const lim_v = lm_fact.const_i64;
                            if ((step_v > 0 and init_v > lim_v) or (step_v < 0 and init_v < lim_v)) {
                                trips[lid] = 0;
                            } else {
                                const diff: i128 = if (step_v > 0)
                                    @as(i128, lim_v) - @as(i128, init_v)
                                else
                                    @as(i128, init_v) - @as(i128, lim_v);
                                const astep: i128 = if (step_v > 0) @as(i128, step_v) else -@as(i128, step_v);
                                const cnt: i128 = @divTrunc(diff, astep) + 1;
                                if (cnt >= 0 and cnt <= std.math.maxInt(u64)) {
                                    trips[lid] = @intCast(cnt);
                                }
                            }
                        }
                    }
                }
            }
        }
        loop_const_step[fid] = steps;
        loop_const_trips[fid] = trips;
    }

    // Closed-allowlist fresh factory summaries (fixed-point over non-recursive user callees for transitive factories)
    var ftf_changed = true;
    var ftf_iters: usize = 0;
    while (ftf_changed and ftf_iters < prog.funcs.len + 2) : (ftf_iters += 1) {
        ftf_changed = false;
        for (prog.funcs, 0..) |_, fid| {
            if (fid == 0 or !funcs[fid].reachable or funcs[fid].is_recursive) continue;
            const fres = try analyzeFreshTableFactory(mem, prog, funcs, sites, @intCast(fid));
            if (fres.sites != funcs[fid].fresh_table_factory_sites or fres.ret_slot != funcs[fid].fresh_table_factory_ret_slot) {
                funcs[fid].fresh_table_factory_sites = fres.sites;
                funcs[fid].fresh_table_factory_site = if (fres.sites != 0 and @popCount(fres.sites) == 1) @intCast(@ctz(fres.sites)) else null;
                funcs[fid].fresh_table_factory_ret_slot = fres.ret_slot;
                ftf_changed = true;
            }
        }
    }

    const out_edges = try mem.alloc([]u32, prog.funcs.len);
    for (solver.call_edges, 0..) |*el, i| {
        out_edges[i] = try el.toOwnedSlice(mem);
    }

    return .{
        .funcs = funcs,
        .sites = sites,
        .loop_const_step = loop_const_step,
        .loop_const_trips = loop_const_trips,
        .call_edges = out_edges,
    };
}

const string_methods = [_][]const u8{
    "byte",   "char",   "codepoint", "codes",    "decode", "dump",
    "encode", "find",   "format",    "gmatch",   "gsub",   "len",
    "lower",  "match",  "pack",      "packsize", "rep",    "reverse",
    "sub",    "unpack", "upper",
};

/// True when every possible callee is a listed user function, so parameter facts see every argument.
/// Every function a call to `cf` can reach is in `cf.funcs`. The rest of what `cf` can be faults.
fn hasExactCallees(cf: Fact) bool {
    return !cf.funcs_overflow and !cf.may_be_builtin;
}

/// Fact of result slot `k` of a call to `cf` (`first` is the solver's own fact for slot 0).
fn callResultFact(funcs: []const FuncProof, cf: Fact, first: Fact, k: usize) Fact {
    if (cf.singleBuiltin() != null) return if (k == 0) first else Fact.ofNil();
    if (!hasExactCallees(cf)) return Fact.top();
    var out = Fact.bottom();
    var fm = cf.funcs;
    while (fm != 0) {
        const fp = &funcs[@ctz(fm)];
        fm &= fm - 1;
        if (fp.has_ret and (k < fp.ret_max_count or fp.has_all_results_ret)) {
            out = out.join(if (k < 8) fp.ret_facts[k] else fp.ret_extra_fact);
        } else {
            out = out.join(Fact.ofNil());
        }
    }
    return if (out.isBottom()) Fact.ofNil() else out;
}

/// Refuses, with line and operation, every use of a builtin that no native trial covers. Builtins are
/// resolved at compile time only: one that would need a runtime dispatch, or that flows somewhere the
/// solver stops tracking it (a table, a return value, an unknown callee), is refused. This is what
/// lets a `.call` whose callee fact lacks `may_be_builtin` skip builtins altogether.
/// It also refuses `print` of anything that could be a table or function, `error` with anything but
/// one string, and lookups of string methods and untrialed `math` members.
fn checkBuiltinFlows(solver: *Solver, failure: *cfg.FailureInfo) !void {
    const prog = solver.prog;
    const funcs = solver.funcs;
    const Ctx = struct {
        solver: *Solver,
        failure: *cfg.FailureInfo,
        f: *const cfg.FuncCfg,
        fid: u32,
        pc: u32 = 0,
        state: []Fact,

        fn read(c: *const @This(), r: u16) Fact {
            return c.solver.readRegAt(c.fid, c.pc, c.state, r);
        }

        fn refuse(c: *const @This(), op: []const u8, err: anyerror) anyerror {
            c.failure.* = .{ .line = cfg.Program.lineOf(c.f.proto, c.pc), .op = op };
            return err;
        }

        fn refuseBuiltin(c: *const @This(), r: u16) !void {
            if (r < c.f.num_regs and c.read(r).may_be_builtin) {
                return c.refuse("builtin function used as a value", error.UnsupportedOperation);
            }
        }

        fn refuseBuiltins(c: *const @This(), first: u16, count: u16) !void {
            const end = if (count == bc.all_results) c.f.num_regs else first +| count;
            var r = first;
            while (r < end) : (r += 1) try c.refuseBuiltin(r);
        }
    };

    for (prog.funcs, 0..) |*f, fid| {
        const fp = &funcs[fid];
        if (!fp.reachable or f.num_regs == 0) continue;
        const nregs: usize = f.num_regs;
        const state = try solver.mem.alloc(Fact, nregs);
        for (f.blocks) |b| {
            const base = @as(usize, b.id) * nregs;
            @memcpy(state, fp.block_in[base .. base + nregs]);
            var c = Ctx{ .solver = solver, .failure = failure, .f = f, .fid = @intCast(fid), .state = state };
            // Where an open-result call left its results, and the union of what they can be.
            var open_reg: u16 = f.num_regs;
            var open_fact = Fact.top();
            var pc = b.start_pc;
            while (pc < b.end_pc) : (pc += 1) {
                c.pc = pc;
                const ins = f.proto.code[pc];
                switch (ins.op) {
                    .get_field, .get_index, .get_index2 => {
                        const obj = c.read(ins.b);
                        const name: ?[]const u8 = if (ins.op == .get_field)
                            cfg.Program.constString(f.proto, ins.c)
                        else blk: {
                            const key = c.read(ins.c);
                            break :blk if (key.const_kind == .string and key.const_u32 < prog.strings.len) prog.strings[key.const_u32] else null;
                        };
                        if (ins.op != .get_field) try c.refuseBuiltin(ins.c);
                        if ((obj.tags & TAG_STR) != 0) {
                            if (name == null and (c.read(ins.c).tags & TAG_STR) != 0) {
                                return c.refuse("string index by a string that is not constant", error.UnsupportedStringMethod);
                            }
                            if (name) |nm| {
                                for (string_methods) |sm| {
                                    if (std.mem.eql(u8, nm, sm)) return c.refuse(nm, error.UnsupportedStringMethod);
                                }
                            }
                        }
                        if (obj.may_be_builtin) {
                            const bid = obj.singleBuiltin() orelse .none;
                            const known = switch (ins.op) {
                                .get_field => bid == .ns_math and cfg.BuiltinId.isTrialedMathMember(name orelse ""),
                                .get_index => bid == .ns_arg and c.read(ins.c).isPureInt(),
                                else => false,
                            };
                            if (!known) return c.refuse(name orelse @tagName(ins.op), error.UnsupportedOperation);
                        }
                    },
                    .set_field, .set_index, .set_index2, .set_list => {
                        const obj = if (ins.op == .set_list) ins.c else ins.a;
                        if (c.read(obj).may_be_builtin) return c.refuse(@tagName(ins.op), error.UnsupportedBuiltinAssignment);
                        switch (ins.op) {
                            .set_field => try c.refuseBuiltin(ins.c),
                            .set_list => try c.refuseBuiltins(ins.a, ins.b),
                            else => {
                                try c.refuseBuiltin(ins.b);
                                try c.refuseBuiltin(ins.c);
                                if (ins.op == .set_index2 and ins.aux >= 0) try c.refuseBuiltin(@intCast(ins.aux));
                            },
                        }
                    },
                    .set_upval => if (solver.resolveUpvalCell(@intCast(fid), ins.b) == null) try c.refuseBuiltin(ins.a),
                    .ret => try c.refuseBuiltins(ins.a, ins.b),
                    .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .lt, .le, .gt, .ge, .jlt, .jle, .jgt, .jge => {
                        try c.refuseBuiltin(ins.b);
                        try c.refuseBuiltin(ins.c);
                    },
                    .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot, .len, .jlt_k, .jle_k, .jgt_k, .jge_k => {
                        try c.refuseBuiltin(ins.b);
                    },
                    .close_upvalues => fp.closeCells(f, state, ins.a),
                    .for_prep => try c.refuseBuiltins(ins.a, 3),
                    .call => {
                        const cf = c.read(ins.a);
                        if (cf.singleBuiltin()) |bid| switch (bid) {
                            .none, .ns_arg, .ns_math => return c.refuse("call", error.UnsupportedOperation),
                            .b_print => {
                                const last = if (ins.b == bc.all_results) @min(open_reg, f.num_regs) else ins.a +| 1 +| ins.b;
                                var tags: u8 = if (ins.b == bc.all_results) open_fact.tags else 0;
                                var r = ins.a + 1;
                                while (r < last) : (r += 1) tags |= c.read(r).tags;
                                if ((tags & (TAG_TABLE | TAG_CLOSURE | TAG_BUILTIN)) != 0) {
                                    return c.refuse("print of a value that may be a table or function", error.UnsupportedOperation);
                                }
                            },
                            .b_error => if (ins.b != 1 or (c.read(ins.a + 1).tags & ~TAG_STR) != 0) {
                                return c.refuse("error with anything but one string", error.UnsupportedOperation);
                            },
                            else => {},
                        } else {
                            try c.refuseBuiltin(ins.a);
                            if (!hasExactCallees(cf) or ins.b == bc.all_results) try c.refuseBuiltins(ins.a + 1, ins.b);
                        }
                        const first = fp.pc_result[pc];
                        if (ins.c == bc.all_results) {
                            open_reg = ins.a;
                            open_fact = Fact.bottom();
                            for (0..9) |k| open_fact = open_fact.join(callResultFact(funcs, cf, first, k));
                            for (ins.a..f.num_regs) |r| state[r] = callResultFact(funcs, cf, first, r - ins.a);
                        } else {
                            var k: u16 = 0;
                            while (k < ins.c and ins.a + k < f.num_regs) : (k += 1) {
                                state[ins.a + k] = callResultFact(funcs, cf, first, k);
                            }
                        }
                    },
                    else => {},
                }
                if (cfg.writtenReg(ins)) |wr| {
                    if (wr < f.num_regs) state[wr] = fp.pc_result[pc];
                }
            }
        }
    }
}

pub fn hasBitSlice(arr: []const u64, r: u16) bool {
    const w = r >> 6;
    if (w >= arr.len) return false;
    return (arr[w] & (@as(u64, 1) << @intCast(r & 63))) != 0;
}

pub fn setBitSlice(arr: []u64, r: u16) void {
    const w = r >> 6;
    if (w >= arr.len) return;
    arr[w] |= (@as(u64, 1) << @intCast(r & 63));
}

pub fn clearBitSlice(arr: []u64, r: u16) void {
    const w = r >> 6;
    if (w >= arr.len) return;
    arr[w] &= ~(@as(u64, 1) << @intCast(r & 63));
}

/// Closed-allowlist analysis: returns non-zero site bitmask iff EVERY return in non-recursive `fid`
/// returns a freshly-allocated table in slot 0 from those sites (allocated outside any loop of `fid`
/// directly or via a non-recursive fresh factory callee), returns only non-table scalars/nil in any
/// extra return slots `1..`, and never escapes the fresh table via upvalues, escaping calls, captures,
/// or external containers.
const FreshFactoryRes = struct {
    sites: u64 = 0,
    ret_slot: u8 = 0,
};

fn analyzeFreshTableFactory(
    mem: std.mem.Allocator,
    prog: *const cfg.Program,
    funcs: []const FuncProof,
    sites: []const SiteProof,
    fid: u32,
) !FreshFactoryRes {
    const f = &prog.funcs[fid];
    const fp = &funcs[fid];
    if (f.blocks.len == 0 or f.num_regs == 0) return .{};
    if (!fp.has_ret) return .{};

    const Origin = union(enum) {
        none,
        fresh: u64,
        loop_fresh: u64,
        mixed,
        fn join(a: @This(), b: @This()) @This() {
            if (a == .none and b == .none) return .none;
            if (a == .fresh and b == .fresh) return .{ .fresh = a.fresh | b.fresh };
            if (a == .loop_fresh and b == .loop_fresh) return .{ .loop_fresh = a.loop_fresh | b.loop_fresh };
            return .mixed;
        }
        fn eql(a: @This(), b: @This()) bool {
            return switch (a) {
                .none => b == .none,
                .mixed => b == .mixed,
                .fresh => |ma| b == .fresh and b.fresh == ma,
                .loop_fresh => |ma| b == .loop_fresh and b.loop_fresh == ma,
            };
        }
        fn freshMask(a: @This()) ?u64 {
            return switch (a) {
                .fresh => |m| m,
                .loop_fresh => |m| m,
                else => null,
            };
        }
    };

    const nblk = f.blocks.len;
    const nreg = f.num_regs;
    const blk_reach = try mem.alloc(bool, nblk);
    @memset(blk_reach, false);
    blk_reach[0] = true;
    var r_chg = true;
    while (r_chg) {
        r_chg = false;
        for (f.blocks, 0..) |b, bi| {
            if (!blk_reach[bi]) continue;
            for (b.succs) |sb| {
                if (sb < nblk and !blk_reach[sb]) {
                    blk_reach[sb] = true;
                    r_chg = true;
                }
            }
        }
    }
    const blk_seeded = try mem.alloc(bool, nblk);
    @memset(blk_seeded, false);
    blk_seeded[0] = true;
    const in_orig = try mem.alloc(Origin, nblk * nreg);
    @memset(in_orig, .none);
    const cur = try mem.alloc(Origin, nreg);
    const fstate = try mem.alloc(Fact, nreg);

    var ret_mask: u64 = 0;
    var ret_slot_opt: ?u8 = null;
    var bad_ret = false;

    var changed = true;
    while (changed) {
        changed = false;
        ret_mask = 0;
        ret_slot_opt = null;
        bad_ret = false;
        for (f.blocks, 0..) |b, bi| {
            if (!blk_reach[bi] or !blk_seeded[bi]) continue;
            @memcpy(cur, in_orig[bi * nreg .. (bi + 1) * nreg]);
            @memcpy(fstate, fp.block_in[bi * nreg .. (bi + 1) * nreg]);
            var open_call_pc: ?u32 = null;
            var open_call_a: u16 = 0;
            var open_call_mask: u64 = 0;
            var open_call_slot: u8 = 0;
            var pc: u32 = b.start_pc;
            while (pc < b.end_pc) : (pc += 1) {
                const ins = f.proto.code[pc];
                defer {
                    if (ins.op == .call) {
                        if (ins.c == bc.all_results) {
                            var rr: u16 = ins.a;
                            while (rr < nreg) : (rr += 1) fstate[rr] = Fact.top();
                        } else {
                            var rk: u16 = 0;
                            while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) {
                                fstate[ins.a + rk] = if (rk == 0) fp.pc_result[pc] else Fact.top();
                            }
                        }
                    } else if (ins.op == .for_prep or ins.op == .for_loop) {
                        if (ins.a + 3 < nreg) fstate[ins.a + 3] = fp.pc_result[pc];
                    } else if (cfg.writtenReg(ins)) |wr| {
                        if (wr < nreg) fstate[wr] = fp.pc_result[pc];
                    }
                }
                switch (ins.op) {
                    .new_table => {
                        if (f.pc_site_id[pc]) |sid| {
                            if (ins.a < nreg and !f.reg_captured[ins.a] and sid < 64) {
                                if (prog.sites[sid].loop_id == null) {
                                    cur[ins.a] = .{ .fresh = @as(u64, 1) << @intCast(sid) };
                                } else {
                                    cur[ins.a] = .{ .loop_fresh = @as(u64, 1) << @intCast(sid) };
                                }
                            } else if (ins.a < nreg) {
                                cur[ins.a] = .mixed;
                            }
                        } else if (ins.a < nreg) {
                            cur[ins.a] = .mixed;
                        }
                    },
                    .move => {
                        if (ins.a < nreg and ins.b < nreg) {
                            if (f.reg_captured[ins.a] and cur[ins.b] != .none) return .{};
                            cur[ins.a] = cur[ins.b];
                        }
                    },
                    .set_field => {
                        // Allowed: mutating a fresh table's field with a scalar, borrowed outer table (non-owning),
                        // or a disjoint fresh/loop_fresh child site (owned child). Never escape a fresh table into a non-fresh one!
                        if (ins.c < nreg and cur[ins.c] != .none) {
                            const cm = cur[ins.c].freshMask() orelse return .{};
                            if (ins.a >= nreg or cur[ins.a] != .fresh or (cm & cur[ins.a].fresh) != 0) {
                                return .{};
                            }
                        }
                    },
                    .set_index => {
                        if (ins.b < nreg and cur[ins.b] != .none) return .{};
                        if (ins.c < nreg and cur[ins.c] != .none) {
                            const cm = cur[ins.c].freshMask() orelse return .{};
                            if (ins.a >= nreg or cur[ins.a] != .fresh or (cm & cur[ins.a].fresh) != 0) {
                                return .{};
                            }
                        }
                    },
                    .set_list => {
                        if (ins.b == bc.all_results) return .{};
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + k < nreg) : (k += 1) {
                            if (cur[ins.a + k] != .none) {
                                const cm = cur[ins.a + k].freshMask() orelse return .{};
                                if (ins.c >= nreg or cur[ins.c] != .fresh or (cm & cur[ins.c].fresh) != 0) {
                                    return .{};
                                }
                            }
                        }
                    },
                    .get_field, .get_index, .len => {
                        if (ins.op == .get_index and ins.c < nreg and cur[ins.c] != .none) return .{};
                        if (ins.a < nreg) cur[ins.a] = .none;
                    },
                    .get_index2 => {
                        if (ins.c < nreg and cur[ins.c] != .none) return .{};
                        if (ins.aux >= 0 and @as(usize, @intCast(ins.aux)) < nreg and cur[@intCast(ins.aux)] != .none) return .{};
                        if (ins.a < nreg) cur[ins.a] = .none;
                    },
                    .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval => {
                        if (ins.a < nreg) cur[ins.a] = .none;
                    },
                    .set_global => {
                        if (ins.a < nreg and cur[ins.a] != .none) return .{};
                    },
                    .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .gt, .ge, .concat => {
                        if (ins.b < nreg and cur[ins.b] != .none) return .{};
                        if (ins.c < nreg and cur[ins.c] != .none) return .{};
                        if (ins.a < nreg) cur[ins.a] = .none;
                    },
                    .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .neg, .bnot => {
                        if (ins.b < nreg and cur[ins.b] != .none) return .{};
                        if (ins.a < nreg) cur[ins.a] = .none;
                    },
                    .not, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                        if (ins.a < nreg) cur[ins.a] = .none;
                    },
                    .jmp, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .jlt, .jle, .jgt, .jge, .jeq, .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n, .loop, .close_upvalues => {},
                    .for_prep, .for_loop => {
                        if (ins.a + 3 < nreg) cur[ins.a + 3] = .none;
                        if (ins.op == .for_prep and ins.a < nreg) cur[ins.a] = .none;
                    },
                    .ret => {
                        var found_fresh_slot: ?u8 = null;
                        if (ins.b == bc.all_results) {
                            if (open_call_pc == null or open_call_pc.? + 1 != pc or open_call_a < ins.a) {
                                bad_ret = true;
                            } else {
                                const prefix: u16 = open_call_a - ins.a;
                                var ek: u16 = 0;
                                while (ek < prefix) : (ek += 1) {
                                    if (ins.a + ek >= nreg) {
                                        bad_ret = true;
                                        break;
                                    }
                                    switch (cur[ins.a + ek]) {
                                        .fresh => |fm| {
                                            if (ek >= 8 or found_fresh_slot != null) {
                                                bad_ret = true;
                                                break;
                                            }
                                            found_fresh_slot = @intCast(ek);
                                            ret_mask |= fm;
                                        },
                                        .loop_fresh, .mixed => {
                                            bad_ret = true;
                                            break;
                                        },
                                        .none => {
                                            if ((fp.readReg(f, pc, fstate, ins.a + ek).tags & TAG_TABLE) != 0) {
                                                bad_ret = true;
                                                break;
                                            }
                                        },
                                    }
                                }
                                if (!bad_ret and open_call_mask != 0) {
                                    const slot_sum = @as(u32, prefix) + @as(u32, open_call_slot);
                                    if (slot_sum >= 8 or found_fresh_slot != null) {
                                        bad_ret = true;
                                    } else {
                                        found_fresh_slot = @intCast(slot_sum);
                                        ret_mask |= open_call_mask;
                                    }
                                }
                            }
                        } else {
                            var ek: u16 = 0;
                            while (ek < ins.b) : (ek += 1) {
                                if (ins.a + ek >= nreg) {
                                    bad_ret = true;
                                    break;
                                }
                                switch (cur[ins.a + ek]) {
                                    .fresh => |fm| {
                                        if (ek >= 8 or found_fresh_slot != null) {
                                            bad_ret = true;
                                            break;
                                        }
                                        found_fresh_slot = @intCast(ek);
                                        ret_mask |= fm;
                                    },
                                    .loop_fresh, .mixed => {
                                        bad_ret = true;
                                        break;
                                    },
                                    .none => {
                                        if ((fp.readReg(f, pc, fstate, ins.a + ek).tags & TAG_TABLE) != 0) {
                                            bad_ret = true;
                                            break;
                                        }
                                    },
                                }
                            }
                        }
                        if (!bad_ret) {
                            if (found_fresh_slot) |fs_u| {
                                if (ret_slot_opt) |prev_s| {
                                    if (prev_s != fs_u) bad_ret = true;
                                } else {
                                    ret_slot_opt = fs_u;
                                }
                            }
                        }
                    },
                    .set_upval => {
                        if (ins.a < nreg and cur[ins.a] != .none) return .{};
                    },
                    .call => {
                        if (ins.a < nreg and cur[ins.a] != .none) return .{};
                        if (ins.b == bc.all_results) return .{};
                        const cf = fp.readReg(f, pc, fstate, ins.a);
                        var k: u16 = 0;
                        while (k < ins.b and ins.a + 1 + k < nreg) : (k += 1) {
                            if (cur[ins.a + 1 + k] == .none) continue;
                            if (cf.singleBuiltin()) |bid| {
                                if (bid != .b_print and bid != .b_type) return .{};
                            } else if ((cf.tags & ~(TAG_CLOSURE | TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0) {
                                var fm = cf.funcs;
                                while (fm != 0) {
                                    const cfid: usize = @ctz(fm);
                                    fm &= fm - 1;
                                    if (cfid >= prog.funcs.len) return .{};
                                    if (k < funcs[cfid].param_escapes.len and funcs[cfid].param_escapes[k]) return .{};
                                }
                            } else {
                                return .{};
                            }
                        }
                        // Compute transitive factory result mask if all callees are non-recursive fresh factories
                        // returning their fresh table in the SAME return slot `call_ret_slot`.
                        var call_fresh_mask: u64 = 0;
                        var call_ret_slot: u8 = 0;
                        if (b.loop_id == null and
                            (cf.tags & ~(TAG_CLOSURE | TAG_NIL)) == 0 and !cf.funcs_overflow and cf.funcs != 0)
                        {
                            var all_ftf = true;
                            var slot_set = false;
                            var fm2 = cf.funcs;
                            while (fm2 != 0) {
                                const cfid2: usize = @ctz(fm2);
                                fm2 &= fm2 - 1;
                                if (cfid2 >= prog.funcs.len or funcs[cfid2].is_recursive or funcs[cfid2].fresh_table_factory_sites == 0) {
                                    all_ftf = false;
                                    break;
                                }
                                if (!slot_set) {
                                    call_ret_slot = funcs[cfid2].fresh_table_factory_ret_slot;
                                    slot_set = true;
                                } else if (call_ret_slot != funcs[cfid2].fresh_table_factory_ret_slot) {
                                    all_ftf = false;
                                    break;
                                }
                                call_fresh_mask |= funcs[cfid2].fresh_table_factory_sites;
                            }
                            if (!all_ftf) {
                                call_fresh_mask = 0;
                            } else if (ins.c != bc.all_results and (call_ret_slot >= ins.c or ins.a + call_ret_slot >= nreg or f.reg_captured[ins.a + call_ret_slot])) {
                                call_fresh_mask = 0;
                            }
                        }
                        if (ins.c == bc.all_results) {
                            var r: u16 = ins.a;
                            while (r < nreg) : (r += 1) cur[r] = .none;
                            if (call_fresh_mask != 0) {
                                open_call_pc = pc;
                                open_call_a = ins.a;
                                open_call_mask = call_fresh_mask;
                                open_call_slot = call_ret_slot;
                            } else {
                                open_call_pc = null;
                            }
                        } else {
                            open_call_pc = null;
                            var rk: u16 = 0;
                            while (rk < ins.c and ins.a + rk < nreg) : (rk += 1) cur[ins.a + rk] = .none;
                            if (call_fresh_mask != 0) {
                                cur[ins.a + call_ret_slot] = .{ .fresh = call_fresh_mask };
                            }
                        }
                    },
                    else => return .{},
                }
            }
            for (b.succs) |sb| {
                if (!blk_seeded[sb]) {
                    blk_seeded[sb] = true;
                    @memcpy(in_orig[sb * nreg .. (sb + 1) * nreg], cur);
                    changed = true;
                } else {
                    for (0..nreg) |r| {
                        const joined = Origin.join(in_orig[sb * nreg + r], cur[r]);
                        if (!Origin.eql(joined, in_orig[sb * nreg + r])) {
                            in_orig[sb * nreg + r] = joined;
                            changed = true;
                        }
                    }
                }
            }
        }
    }
    if (bad_ret or ret_mask == 0) return .{};
    // Verify every returned factory site exists and has no cycles.
    var rm = ret_mask;
    while (rm != 0) {
        const rsid: usize = @ctz(rm);
        rm &= rm - 1;
        if (rsid >= sites.len or sites[rsid].has_cycle) return .{};
    }
    return .{ .sites = ret_mask, .ret_slot = ret_slot_opt orelse 0 };
}

pub fn livenessStep(live: []u64, f_arg: *const cfg.FuncCfg, ins: bc.Instr) void {
    const setBit = struct {
        fn run(arr: []u64, r: u16, nregs: u16) void {
            if (r >= nregs or (r >> 6) >= arr.len) return;
            arr[r >> 6] |= @as(u64, 1) << @intCast(r & 63);
        }
    }.run;
    const clearBit = struct {
        fn run(arr: []u64, r: u16, nregs: u16) void {
            if (r >= nregs or (r >> 6) >= arr.len) return;
            arr[r >> 6] &= ~(@as(u64, 1) << @intCast(r & 63));
        }
    }.run;
    const nregs = f_arg.num_regs;
    switch (ins.op) {
        .load_nil, .load_bool, .load_int, .load_const, .get_global, .get_upval, .new_table => {
            clearBit(live, ins.a, nregs);
        },
        .closure => {
            clearBit(live, ins.a, nregs);
            for (0..nregs) |rr| if (f_arg.reg_captured[rr]) setBit(live, @intCast(rr), nregs);
        },
        .move, .neg, .not, .bnot, .len, .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .get_field => {
            clearBit(live, ins.a, nregs);
            setBit(live, ins.b, nregs);
        },
        .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .gt, .ge, .get_index => {
            clearBit(live, ins.a, nregs);
            setBit(live, ins.b, nregs);
            setBit(live, ins.c, nregs);
        },
        .get_index2 => {
            clearBit(live, ins.a, nregs);
            setBit(live, ins.b, nregs);
            setBit(live, ins.c, nregs);
            if (ins.aux >= 0) setBit(live, @intCast(ins.aux), nregs);
        },
        .set_upval, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
            setBit(live, ins.a, nregs);
        },
        .set_field => {
            setBit(live, ins.a, nregs);
            setBit(live, ins.c, nregs);
        },
        .set_index => {
            setBit(live, ins.a, nregs);
            setBit(live, ins.b, nregs);
            setBit(live, ins.c, nregs);
        },
        .set_index2 => {
            setBit(live, ins.a, nregs);
            setBit(live, ins.b, nregs);
            setBit(live, ins.c, nregs);
            if (ins.aux >= 0) setBit(live, @intCast(ins.aux), nregs);
        },
        .for_prep => {
            clearBit(live, ins.a + 3, nregs);
            setBit(live, ins.a, nregs);
            setBit(live, ins.a + 1, nregs);
            setBit(live, ins.a + 2, nregs);
        },
        .for_loop => {
            setBit(live, ins.a, nregs);
            setBit(live, ins.a + 1, nregs);
            setBit(live, ins.a + 2, nregs);
            setBit(live, ins.a + 3, nregs);
        },
        .call => {
            if (ins.c != bc.all_results) {
                var k: u16 = 0;
                while (k < ins.c) : (k += 1) clearBit(live, ins.a + k, nregs);
            }
            setBit(live, ins.a, nregs);
            if (ins.b == bc.all_results) {
                var rr: u16 = ins.a + 1;
                while (rr < nregs) : (rr += 1) setBit(live, rr, nregs);
            } else {
                var k: u16 = 1;
                while (k <= ins.b) : (k += 1) setBit(live, ins.a + k, nregs);
            }
        },
        .ret => {
            if (ins.b == bc.all_results) {
                var rr: u16 = ins.a;
                while (rr < nregs) : (rr += 1) setBit(live, rr, nregs);
            } else {
                var k: u16 = 0;
                while (k < ins.b) : (k += 1) setBit(live, ins.a + k, nregs);
            }
        },
        .set_list => {
            setBit(live, ins.c, nregs);
            if (ins.b == bc.all_results) {
                var rr: u16 = ins.a;
                while (rr < nregs) : (rr += 1) setBit(live, rr, nregs);
            } else {
                var k: u16 = 0;
                while (k < ins.b) : (k += 1) setBit(live, ins.a + k, nregs);
            }
        },
        .jlt, .jle, .jgt, .jge, .jeq => {
            setBit(live, ins.b, nregs);
            setBit(live, ins.c, nregs);
        },
        .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
            setBit(live, ins.b, nregs);
        },
        .jmp, .close_upvalues, .loop, .halt => {},
        else => {
            for (0..nregs) |rr| setBit(live, @intCast(rr), nregs);
        },
    }
}
