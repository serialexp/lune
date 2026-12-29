//! Whole-program type, string-interning, table-site, and deterministic lifetime
//! proof for Phase 2C table-fallback-v1 (100% lifetime-based, ZERO tracing GC).
//!
//! Explicitly refuses (error.UnprovedTableLifetime) any cyclic table-reference
//! graph (A ->+ A) rather than falling back to a tracing GC (doc 93 policy).
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const successors = @import("../../src/bc_liveness.zig").successors;
const cfg = @import("table_fallback_cfg.zig");

pub const Error = error{ Outside, UnprovedTableLifetime, OutOfMemory };

pub const max_sites = 128;

// Runtime tag constants (must match table_fallback_rt.zig & table_fallback_emit.zig)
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

pub const FieldSummary = struct {
    str_id: u32 = 0,
    tags: u8 = 0,
    sites: u128 = 0,
};

pub const max_tracked_fields = 16;

pub const TableSite = struct {
    id: u16,
    proto_id: u16,
    pc: u32,
    line: u32,
    loop_id: ?u16,
    lifetime: Lifetime = .enclosing_shared,
    owns_children: bool = false,
    /// Union of all table sites stored under any key (for ownership/cycle checks).
    val_sites: u128 = 0,
    /// Table sites stored under non-string keys (set_index with non-string key, set_list, set_index2).
    idx_val_sites: u128 = 0,
    idx_val_tags: u8 = m_nil,
    /// Per-field static string key summaries (set_field / get_field).
    fields: [max_tracked_fields]FieldSummary = @splat(.{}),
    field_count: u8 = 0,
    /// Overflow/dynamic string key summaries (set_index with possible string key or >max_tracked_fields).
    dyn_str_val_sites: u128 = 0,
    dyn_str_val_tags: u8 = 0,
    key_sites: u128 = 0,
    stored_into: u128 = 0,
    val_tags: u8 = m_nil,
    aliased: bool = false,
    captured: bool = false,
    passed_to_call_escaping: bool = false,
    returned_from_fn: bool = false,
    fresh_factory_return: bool = false,
    multi_stored: bool = false,
    escapes_loop: bool = false,
    used_as_key: bool = false,
    compared_identity: bool = false,
    read_survives_store: bool = false,
    has_non_int_key: bool = false,
    stores_nil: bool = false,
    uses_len: bool = false,
    /// When `lifetime == .loop_scratch` or `.fn_scratch`, frame offset of hoisted `*TableHeader` slot.
    scratch_hdr_off: i32 = 0,

    pub fn isPureDenseIntArray(self: *const TableSite) bool {
        return !self.has_non_int_key and !self.stores_nil and !self.owns_children and self.val_sites == 0 and (self.idx_val_tags & ~(m_i64 | m_nil)) == 0;
    }

    fn recordFieldStore(self: *TableSite, str_id: u32, vtags: u8, vsites: u128) bool {
        var ch = false;
        if ((self.val_tags | vtags) != self.val_tags) {
            self.val_tags |= vtags;
            ch = true;
        }
        if ((self.val_sites | vsites) != self.val_sites) {
            self.val_sites |= vsites;
            ch = true;
        }
        for (self.fields[0..self.field_count]) |*f| {
            if (f.str_id == str_id) {
                if ((f.tags | vtags) != f.tags) {
                    f.tags |= vtags;
                    ch = true;
                }
                if ((f.sites | vsites) != f.sites) {
                    f.sites |= vsites;
                    ch = true;
                }
                return ch;
            }
        }
        if (self.field_count < max_tracked_fields) {
            self.fields[self.field_count] = .{ .str_id = str_id, .tags = vtags, .sites = vsites };
            self.field_count += 1;
            return true;
        }
        if ((self.dyn_str_val_tags | vtags) != self.dyn_str_val_tags) {
            self.dyn_str_val_tags |= vtags;
            ch = true;
        }
        if ((self.dyn_str_val_sites | vsites) != self.dyn_str_val_sites) {
            self.dyn_str_val_sites |= vsites;
            ch = true;
        }
        return ch;
    }

    fn recordIndexStore(self: *TableSite, key_may_be_str: bool, vtags: u8, vsites: u128) bool {
        var ch = false;
        if ((self.val_tags | vtags) != self.val_tags) {
            self.val_tags |= vtags;
            ch = true;
        }
        if ((self.val_sites | vsites) != self.val_sites) {
            self.val_sites |= vsites;
            ch = true;
        }
        if ((self.idx_val_tags | vtags) != self.idx_val_tags) {
            self.idx_val_tags |= vtags;
            ch = true;
        }
        if ((self.idx_val_sites | vsites) != self.idx_val_sites) {
            self.idx_val_sites |= vsites;
            ch = true;
        }
        if (key_may_be_str) {
            if ((self.dyn_str_val_tags | vtags) != self.dyn_str_val_tags) {
                self.dyn_str_val_tags |= vtags;
                ch = true;
            }
            if ((self.dyn_str_val_sites | vsites) != self.dyn_str_val_sites) {
                self.dyn_str_val_sites |= vsites;
                ch = true;
            }
        }
        return ch;
    }

    fn readField(self: *const TableSite, str_id: u32) struct { tags: u8, sites: u128 } {
        var tags: u8 = self.dyn_str_val_tags;
        var sites: u128 = self.dyn_str_val_sites;
        for (self.fields[0..self.field_count]) |f| {
            if (f.str_id == str_id) {
                tags |= f.tags;
                sites |= f.sites;
                break;
            }
        }
        return .{ .tags = tags, .sites = sites };
    }

    fn readIndex(self: *const TableSite, key_may_be_str: bool) struct { tags: u8, sites: u128 } {
        if (key_may_be_str) {
            return .{ .tags = self.val_tags, .sites = self.val_sites };
        }
        return .{ .tags = self.idx_val_tags, .sites = self.idx_val_sites };
    }
};

pub const RegFact = struct {
    tags: u8 = 0,
    sites: u128 = 0,
    fns: u64 = 0,
    builtin: Builtin = .none,
    const_i64: ?i64 = null,
    has_const_i64: bool = false,
    /// Table site(s) from which this register was directly loaded via get_index/get_field.
    loaded_from: u128 = 0,
    /// True if this register may hold a table already stored into a parent or loaded from a table.
    already_stored: bool = false,

    fn merge(self: *RegFact, other: RegFact) bool {
        var changed = false;
        const was_empty = (self.tags == 0);
        const nt = self.tags | other.tags;
        if (nt != self.tags) {
            self.tags = nt;
            changed = true;
        }
        const ns = self.sites | other.sites;
        if (ns != self.sites) {
            self.sites = ns;
            changed = true;
        }
        const nf = self.fns | other.fns;
        if (nf != self.fns) {
            self.fns = nf;
            changed = true;
        }
        const nl = self.loaded_from | other.loaded_from;
        if (nl != self.loaded_from) {
            self.loaded_from = nl;
            changed = true;
        }
        if (other.already_stored and !self.already_stored) {
            self.already_stored = true;
            changed = true;
        }
        if (was_empty) {
            if (other.builtin != .none) {
                self.builtin = other.builtin;
                changed = true;
            }
        } else if (self.builtin != other.builtin) {
            if (self.builtin != .none) {
                self.builtin = .none;
                changed = true;
            }
        }
        if (was_empty and other.has_const_i64) {
            self.const_i64 = other.const_i64;
            self.has_const_i64 = true;
            changed = true;
        } else if (self.has_const_i64) {
            if (!other.has_const_i64 or self.const_i64 != other.const_i64) {
                self.const_i64 = null;
                self.has_const_i64 = false;
                changed = true;
            }
        }
        return changed;
    }
};

pub const MoveAction = enum(u8) {
    normal,
    /// Drop old owned table in `dst` before moving `src` into `dst`, then clear `src`.
    transfer_drop_dst,
};

pub const UpvalCell = struct {
    proto_id: u16,
    reg: u16,
    /// Frame offset in `proto_id` (16-byte `{bits, tag}` cell, or pointer if detached).
    cell_off: i32 = 0,
};

pub const PcFacts = struct {
    lhs_tags: u8 = 0,
    rhs_tags: u8 = 0,
    val_tags: u8 = 0,
    base_sites: u128 = 0,
    lhs_const_i64: ?i64 = null,
    rhs_const_i64: ?i64 = null,
    for_int_loop: bool = false,
    for_step_one: bool = false,
    for_step_pos: bool = false,
};

pub const ProtoInfo = struct {
    id: u16,
    proto: *const bc.Proto,
    parent: ?u16,
    loops: []const cfg.LoopSpan,
    /// Per-register converged static fact across the whole proto.
    reg_facts: []RegFact,
    /// Per-pc flow-sensitive operand facts captured at converged replay.
    pc_facts: []PcFacts,
    /// Per-loop flow-sensitive entry register facts at `lp.header_pc`.
    loop_in_facts: [][]RegFact = &.{},
    /// Per-loop live-in register set at `lp.body_start`.
    loop_live_in: []LiveSet = &.{},
    /// Per-loop live-out register set at `lp.end_pc + 1`.
    loop_live_out: []LiveSet = &.{},
    /// Per-pc site ID if `code[pc].op == .new_table`.
    pc_site: []i16,
    /// Per-pc move ownership action (for `current = next_table` immediate reclamation).
    move_action: []MoveAction,
    /// Per-pc callee builtin (when `call` targets a known builtin).
    call_builtin: []Builtin,
    /// Per-pc base-table builtin (for `get_field`/`get_index` on `arg`/`math`/`io`).
    pc_base_builtin: []Builtin,
    /// Per-pc callee proto mask (when `call` targets user function(s)).
    call_fns: []u64,
    /// Per-register flag: true if this local is captured by an inner closure.
    is_captured: []bool,
    /// Upvalue resolution: for each upvalue index in `proto.upvalues`, which outer proto & reg it captures.
    upval_target_proto: []u16,
    upval_target_reg: []u16,
    /// Return value merged static facts (up to 4 multi-return slots).
    ret_facts: [4]RegFact = .{ .{}, .{}, .{}, .{} },
    ret_fresh: [4]bool = .{ false, false, false, false },
    mutates_sites: u128 = 0,
    max_rets: u8 = 0,
    is_called: bool = false,
    /// Pre-interned string constant ID per constant pool index (0 if not a string).
    const_str_id: []u32,
};

pub const FailureInfo = struct {
    line: u32 = 1,
    op: []const u8 = "table_fallback",
};

pub const Program = struct {
    protos: []ProtoInfo,
    sites: []TableSite,
    /// 1-based interned string table (`strings[id - 1]` = bytes).
    strings: [][]const u8,
    /// Pre-interned `type()` string IDs: nil, number, boolean, string, table, function.
    type_str_ids: [6]u32,
    ops: usize = 0,
    bodies: usize = 0,
    uses_closures: bool = false,

    pub fn findString(self: *const Program, bytes: []const u8) u32 {
        for (self.strings, 0..) |s, i| {
            if (std.mem.eql(u8, s, bytes)) return @intCast(i + 1);
        }
        return 0;
    }
};

fn internString(mem: std.mem.Allocator, list: *std.ArrayList([]const u8), bytes: []const u8) !u32 {
    for (list.items, 0..) |s, i| {
        if (std.mem.eql(u8, s, bytes)) return @intCast(i + 1);
    }
    try list.append(mem, bytes);
    return @intCast(list.items.len);
}

fn collectProtos(
    mem: std.mem.Allocator,
    p: *const bc.Proto,
    parent: ?u16,
    protos: *std.ArrayList(ProtoInfo),
    sites: *std.ArrayList(TableSite),
    strings: *std.ArrayList([]const u8),
    proto_map: *std.AutoHashMap(*const bc.Proto, u16),
) Error!u16 {
    if (protos.items.len >= cfg.max_protos) return error.Outside;
    const id: u16 = @intCast(protos.items.len);
    const loops = cfg.discoverLoops(mem, p) catch return error.Outside;

    const nregs = @max(@as(usize, p.num_registers), 1);
    const reg_facts = try mem.alloc(RegFact, nregs);
    @memset(reg_facts, .{});
    const pc_facts = try mem.alloc(PcFacts, p.code.len);
    @memset(pc_facts, .{});
    const is_captured = try mem.alloc(bool, nregs);
    @memset(is_captured, false);

    const pc_site = try mem.alloc(i16, p.code.len);
    @memset(pc_site, -1);
    const move_action = try mem.alloc(MoveAction, p.code.len);
    @memset(move_action, .normal);
    const call_builtin = try mem.alloc(Builtin, p.code.len);
    @memset(call_builtin, .none);
    const pc_base_builtin = try mem.alloc(Builtin, p.code.len);
    @memset(pc_base_builtin, .none);
    const call_fns = try mem.alloc(u64, p.code.len);
    @memset(call_fns, 0);

    const const_str_id = try mem.alloc(u32, p.constants.len);
    @memset(const_str_id, 0);
    for (p.constants, 0..) |k, ci| {
        if (k.isHeap() and k.heapType() == .string) {
            const_str_id[ci] = try internString(mem, strings, String.fromHeader(k.asHeap()).bytes());
        }
    }

    for (p.code, 0..) |ins, pc| {
        if (ins.op == .new_table) {
            if (sites.items.len >= max_sites) return error.Outside;
            const sid: u16 = @intCast(sites.items.len);
            pc_site[pc] = @intCast(sid);
            try sites.append(mem, .{
                .id = sid,
                .proto_id = id,
                .pc = @intCast(pc),
                .line = if (pc < p.spans.len) p.spans[pc].line else 1,
                .loop_id = cfg.enclosingLoop(loops, @intCast(pc)),
            });
        }
    }

    const upval_tp = try mem.alloc(u16, p.upvalues.len);
    const upval_tr = try mem.alloc(u16, p.upvalues.len);
    @memset(upval_tp, 0);
    @memset(upval_tr, 0);

    try protos.append(mem, .{
        .id = id,
        .proto = p,
        .parent = parent,
        .loops = loops,
        .reg_facts = reg_facts,
        .pc_facts = pc_facts,
        .pc_site = pc_site,
        .move_action = move_action,
        .call_builtin = call_builtin,
        .pc_base_builtin = pc_base_builtin,
        .call_fns = call_fns,
        .is_captured = is_captured,
        .upval_target_proto = upval_tp,
        .upval_target_reg = upval_tr,
        .const_str_id = const_str_id,
    });
    try proto_map.put(p, id);

    // Recursively collect child protos referenced by `.closure`.
    for (p.protos) |child| {
        if (!proto_map.contains(child)) {
            _ = try collectProtos(mem, child, id, protos, sites, strings, proto_map);
        }
    }
    return id;
}

fn resolveUpvalues(protos: []ProtoInfo) Error!void {
    for (protos) |*pi| {
        for (pi.proto.upvalues, 0..) |uv, ui| {
            const cur_parent = pi.parent orelse return error.Outside;
            if (uv.in_stack) {
                pi.upval_target_proto[ui] = cur_parent;
                pi.upval_target_reg[ui] = uv.index;
                if (uv.index < protos[cur_parent].is_captured.len) {
                    protos[cur_parent].is_captured[uv.index] = true;
                }
            } else {
                // Transitive upvalue from parent's upvalues
                if (uv.index >= protos[cur_parent].upval_target_proto.len) return error.Outside;
                pi.upval_target_proto[ui] = protos[cur_parent].upval_target_proto[uv.index];
                pi.upval_target_reg[ui] = protos[cur_parent].upval_target_reg[uv.index];
            }
        }
    }
}

fn globalBuiltin(name: []const u8) Builtin {
    if (std.mem.eql(u8, name, "arg")) return .arg_tbl;
    if (std.mem.eql(u8, name, "print")) return .print_fn;
    if (std.mem.eql(u8, name, "tonumber")) return .tonumber_fn;
    if (std.mem.eql(u8, name, "math")) return .math_tbl;
    if (std.mem.eql(u8, name, "io")) return .io_tbl;
    if (std.mem.eql(u8, name, "type")) return .type_fn;
    if (std.mem.eql(u8, name, "error")) return .error_fn;
    return .none;
}

fn fieldBuiltin(base: Builtin, field: []const u8) Builtin {
    if (base == .math_tbl) {
        if (std.mem.eql(u8, field, "floor")) return .math_floor;
        if (std.mem.eql(u8, field, "ceil")) return .math_ceil;
        if (std.mem.eql(u8, field, "abs")) return .math_abs;
        if (std.mem.eql(u8, field, "sqrt")) return .math_sqrt;
        if (std.mem.eql(u8, field, "min")) return .math_min;
        if (std.mem.eql(u8, field, "max")) return .math_max;
        if (std.mem.eql(u8, field, "fmod")) return .math_fmod;
    }
    if (base == .io_tbl) {
        if (std.mem.eql(u8, field, "write")) return .io_write;
    }
    return .none;
}

fn constFact(p: *const bc.Proto, idx: u16) RegFact {
    const k = p.constants[idx];
    if (k.isNil()) return .{ .tags = m_nil };
    if (k.isBool()) return .{ .tags = m_bool };
    if (k.isInt()) return .{ .tags = m_i64, .const_i64 = k.asInt(), .has_const_i64 = true };
    if (k.isFloat()) return .{ .tags = m_f64 };
    if (k.isHeap() and k.heapType() == .string) return .{ .tags = m_str };
    return .{ .tags = m_any };
}

fn isMathConstField(base: Builtin, field: []const u8) ?RegFact {
    if (base != .math_tbl) return null;
    if (std.mem.eql(u8, field, "huge") or std.mem.eql(u8, field, "pi")) return .{ .tags = m_f64 };
    if (std.mem.eql(u8, field, "maxinteger")) return .{ .tags = m_i64, .const_i64 = std.math.maxInt(i64), .has_const_i64 = true };
    if (std.mem.eql(u8, field, "mininteger")) return .{ .tags = m_i64, .const_i64 = std.math.minInt(i64), .has_const_i64 = true };
    return null;
}

fn markBitset(mask: u128, sites: []TableSite, comptime field: []const u8) void {
    var m = mask;
    while (m != 0) {
        const bit: usize = @ctz(m);
        if (bit < sites.len) @field(sites[bit], field) = true;
        m &= m - 1;
    }
}

/// Compute per-pc live-out register bitsets (supports up to 256 registers via [4]u64)
/// for accurate unique-ownership and overwrite-drop proofs.
pub const LiveSet = [4]u64;

fn liveEmpty() LiveSet {
    return .{ 0, 0, 0, 0 };
}

fn liveSet(s: *LiveSet, r: u16) void {
    if (r < 256) s[r >> 6] |= (@as(u64, 1) << @intCast(r & 63));
}

fn liveClear(s: *LiveSet, r: u16) void {
    if (r < 256) s[r >> 6] &= ~(@as(u64, 1) << @intCast(r & 63));
}

pub fn liveHas(s: LiveSet, r: u16) bool {
    if (r >= 256) return true;
    return (s[r >> 6] & (@as(u64, 1) << @intCast(r & 63))) != 0;
}

fn liveUnion(dst: *LiveSet, src: LiveSet) bool {
    var ch = false;
    for (0..4) |i| {
        const v = dst[i] | src[i];
        if (v != dst[i]) {
            dst[i] = v;
            ch = true;
        }
    }
    return ch;
}

fn insUseDef(ins: bc.Instr, use: *LiveSet, def: *LiveSet) void {
    switch (ins.op) {
        .load_nil, .load_bool, .load_int, .load_const, .new_table, .get_global, .get_upval, .closure => {
            liveSet(def, ins.a);
        },
        .move, .neg, .not, .bnot, .len, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n, .add_rk, .sub_rk, .mul_rk, .div_rk, .mod_rk, .idiv_rk, .pow_rk, .add_kr, .sub_kr, .mul_kr, .div_kr, .mod_kr, .idiv_kr, .pow_kr, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .get_field => {
            liveSet(use, ins.b);
            liveSet(def, ins.a);
        },
        .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .gt, .ge, .get_index => {
            liveSet(use, ins.b);
            liveSet(use, ins.c);
            liveSet(def, ins.a);
        },
        .get_index2 => {
            liveSet(use, ins.b);
            liveSet(use, ins.c);
            liveSet(use, @intCast(ins.aux));
            liveSet(def, ins.a);
        },
        .set_index => {
            liveSet(use, ins.a);
            liveSet(use, ins.b);
            liveSet(use, ins.c);
        },
        .set_index2 => {
            liveSet(use, ins.a);
            liveSet(use, ins.b);
            liveSet(use, ins.c);
            liveSet(use, @intCast(ins.aux));
        },
        .set_field => {
            liveSet(use, ins.a);
            liveSet(use, ins.c);
        },
        .set_list => {
            liveSet(use, ins.c);
            var i: u16 = 0;
            while (i < ins.b and i < 64) : (i += 1) liveSet(use, ins.a + i);
        },
        .set_upval => {
            liveSet(use, ins.a);
        },
        .jmp_if_false, .jmp_if_true, .jmp_if_not_nil => {
            liveSet(use, ins.a);
        },
        .jlt, .jle, .jgt, .jge, .jeq => {
            liveSet(use, ins.b);
            liveSet(use, ins.c);
        },
        .jlt_k, .jle_k, .jgt_k, .jge_k, .jeq_p, .jeq_s, .jeq_n => {
            liveSet(use, ins.b);
        },
        .for_prep => {
            liveSet(use, ins.a);
            liveSet(use, ins.a + 1);
            liveSet(use, ins.a + 2);
            liveSet(def, ins.a + 3);
        },
        .for_loop => {
            liveSet(use, ins.a);
            liveSet(use, ins.a + 1);
            liveSet(use, ins.a + 2);
            liveSet(def, ins.a + 3);
        },
        .call => {
            liveSet(use, ins.a);
            const na: u16 = if (ins.b == bc.all_results) 16 else @min(ins.b, 32);
            var i: u16 = 0;
            while (i < na and ins.a + 1 + i < 256) : (i += 1) liveSet(use, ins.a + 1 + i);
            const nret: u16 = if (ins.c == bc.all_results) 4 else ins.c;
            var r: u16 = 0;
            while (r < nret and r < 16 and ins.a + r < 256) : (r += 1) liveSet(def, ins.a + r);
        },
        .ret => {
            var i: u16 = 0;
            while (i < ins.b and i < 16) : (i += 1) liveSet(use, ins.a + i);
        },
        else => {},
    }
}

fn computeLiveness(mem: std.mem.Allocator, p: *const bc.Proto) !struct { in: []LiveSet, out: []LiveSet } {
    const n = p.code.len;
    const live_in = try mem.alloc(LiveSet, n);
    const live_out = try mem.alloc(LiveSet, n);
    @memset(live_in, liveEmpty());
    @memset(live_out, liveEmpty());

    var iter: usize = 0;
    while (iter < 64) : (iter += 1) {
        var changed = false;
        var pc: usize = n;
        while (pc > 0) {
            pc -= 1;
            var out = liveEmpty();
            const succ = successors(p.code[pc], @intCast(pc), p.code.len);
            for (succ) |opt_s| {
                if (opt_s) |s| {
                    if (s < n) _ = liveUnion(&out, live_in[s]);
                }
            }
            if (liveUnion(&live_out[pc], out)) changed = true;

            var use = liveEmpty();
            var def = liveEmpty();
            insUseDef(p.code[pc], &use, &def);
            var in_s = out;
            for (0..4) |w| in_s[w] = (in_s[w] & ~def[w]) | use[w];
            if (liveUnion(&live_in[pc], in_s)) changed = true;
        }
        if (!changed) break;
    }
    return .{ .in = live_in, .out = live_out };
}

pub fn analyze(mem: std.mem.Allocator, root: *const bc.Proto, budget: cfg.Budget, fail: *FailureInfo) Error!Program {
    var protos_list: std.ArrayList(ProtoInfo) = .empty;
    var sites_list: std.ArrayList(TableSite) = .empty;
    var strings_list: std.ArrayList([]const u8) = .empty;
    var proto_map = std.AutoHashMap(*const bc.Proto, u16).init(mem);

    // Pre-intern `type()` result strings (IDs 1..6)
    const type_names = [_][]const u8{ "nil", "number", "boolean", "string", "table", "function" };
    var type_str_ids: [6]u32 = undefined;
    for (type_names, 0..) |tn, i| {
        type_str_ids[i] = try internString(mem, &strings_list, tn);
    }

    _ = try collectProtos(mem, root, null, &protos_list, &sites_list, &strings_list, &proto_map);
    const protos = try protos_list.toOwnedSlice(mem);
    const sites = try sites_list.toOwnedSlice(mem);
    try resolveUpvalues(protos);

    protos[0].is_called = true;

    // Build basic blocks for flow-sensitive forward dataflow per proto.
    const Block = struct {
        start: usize,
        end: usize,
    };
    const ProtoFlow = struct {
        blocks: []Block,
        pc_to_block: []usize,
        block_in: [][]RegFact,
        block_reach: []bool,
        param_in: []RegFact,
        captured: []RegFact,
        upval_written: []RegFact,
    };

    const flows = try mem.alloc(ProtoFlow, protos.len);
    for (protos, 0..) |*pi, idx| {
        const p = pi.proto;
        const n = p.code.len;
        const nregs = pi.reg_facts.len;
        const is_leader = try mem.alloc(bool, n);
        @memset(is_leader, false);
        if (n > 0) is_leader[0] = true;
        for (p.code, 0..) |ins, pc| {
            const succ = successors(ins, @intCast(pc), n);
            const non_linear = (succ[1] != null) or (succ[0] == null) or (succ[0].? != pc + 1);
            if (non_linear and pc + 1 < n) is_leader[pc + 1] = true;
            for (succ) |opt_s| {
                if (opt_s) |s| {
                    if (s < n and s != pc + 1) is_leader[s] = true;
                }
            }
        }
        var blist: std.ArrayList(Block) = .empty;
        const pc_to_block = try mem.alloc(usize, n);
        var bstart: usize = 0;
        for (0..n) |pc| {
            if (pc > 0 and is_leader[pc]) {
                try blist.append(mem, .{ .start = bstart, .end = pc - 1 });
                bstart = pc;
            }
            pc_to_block[pc] = blist.items.len;
        }
        if (n > 0) try blist.append(mem, .{ .start = bstart, .end = n - 1 });
        const blocks = try blist.toOwnedSlice(mem);

        const block_in = try mem.alloc([]RegFact, blocks.len);
        for (blocks, 0..) |_, bi| {
            block_in[bi] = try mem.alloc(RegFact, nregs);
            @memset(block_in[bi], .{});
        }
        const block_reach = try mem.alloc(bool, blocks.len);
        @memset(block_reach, false);
        const param_in = try mem.alloc(RegFact, @max(@as(usize, p.num_params), 1));
        @memset(param_in, .{});
        const captured = try mem.alloc(RegFact, nregs);
        @memset(captured, .{});
        const upval_written = try mem.alloc(RegFact, nregs);
        @memset(upval_written, .{});

        flows[idx] = .{
            .blocks = blocks,
            .pc_to_block = pc_to_block,
            .block_in = block_in,
            .block_reach = block_reach,
            .param_in = param_in,
            .captured = captured,
            .upval_written = upval_written,
        };
    }
    if (flows[0].block_reach.len > 0) flows[0].block_reach[0] = true;

    const max_nregs = blk: {
        var m: usize = 1;
        for (protos) |pi| m = @max(m, pi.reg_facts.len);
        break :blk m;
    };
    const cur = try mem.alloc(RegFact, max_nregs);

    const stepInstr = struct {
        fn run(
            pi: *ProtoInfo,
            pf: *ProtoFlow,
            protos_all: []ProtoInfo,
            flows_all: []ProtoFlow,
            sites_all: []TableSite,
            pmap: *std.AutoHashMap(*const bc.Proto, u16),
            cur_regs: []RegFact,
            pc: usize,
            record_summary: bool,
        ) Error!bool {
            var ch = false;
            const p = pi.proto;
            const ins = p.code[pc];
            const nregs = pi.reg_facts.len;

            const readReg = struct {
                inline fn get(pi_: *const ProtoInfo, pf_: *const ProtoFlow, cr: []const RegFact, r: u16) RegFact {
                    var f = cr[r];
                    if (pi_.is_captured[r] and f.builtin == .none and pf_.upval_written[r].tags != 0) _ = f.merge(pf_.upval_written[r]);
                    return f;
                }
            }.get;
            const writeReg = struct {
                inline fn set(pi_: *const ProtoInfo, pf_: *ProtoFlow, cr: []RegFact, r: u16, f: RegFact, ch_ptr: *bool) void {
                    cr[r] = f;
                    if (pi_.is_captured[r] and f.builtin == .none and pf_.captured[r].tags != 0) {
                        if (pf_.captured[r].merge(f)) ch_ptr.* = true;
                    }
                }
            }.set;

            switch (ins.op) {
                .load_nil => writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_nil }, &ch),
                .load_bool => writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_bool }, &ch),
                .load_int => writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_i64, .const_i64 = ins.aux, .has_const_i64 = true }, &ch),
                .load_const => writeReg(pi, pf, cur_regs, ins.a, constFact(p, ins.b), &ch),
                .move => {
                    const src = readReg(pi, pf, cur_regs, ins.b);
                    writeReg(pi, pf, cur_regs, ins.a, src, &ch);
                },
                .new_table => {
                    const sid: usize = @intCast(pi.pc_site[pc]);
                    const bit: u128 = @as(u128, 1) << @intCast(sid);
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_table, .sites = bit }, &ch);
                },
                .get_global => {
                    const name = String.fromHeader(p.constants[ins.b].asHeap()).bytes();
                    const b = globalBuiltin(name);
                    const f: RegFact = switch (b) {
                        .arg_tbl, .math_tbl, .io_tbl => .{ .tags = m_table, .builtin = b },
                        .print_fn, .tonumber_fn, .type_fn, .error_fn => .{ .tags = m_fn, .builtin = b },
                        else => .{ .tags = m_nil },
                    };
                    writeReg(pi, pf, cur_regs, ins.a, f, &ch);
                },
                .get_field => {
                    const base = readReg(pi, pf, cur_regs, ins.b);
                    if (base.builtin != .none) pi.pc_base_builtin[pc] = base.builtin;
                    const fname = String.fromHeader(p.constants[ins.c].asHeap()).bytes();
                    const fb = fieldBuiltin(base.builtin, fname);
                    if (fb != .none) {
                        writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_fn, .builtin = fb }, &ch);
                    } else if (isMathConstField(base.builtin, fname)) |mc| {
                        writeReg(pi, pf, cur_regs, ins.a, mc, &ch);
                    } else if (base.builtin == .arg_tbl) {
                        writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_str | m_nil }, &ch);
                    } else {
                        if ((base.tags & m_str) != 0) return error.Outside;
                        const str_id = pi.const_str_id[ins.c];
                        var rf = RegFact{ .tags = m_nil };
                        var sm = base.sites;
                        while (sm != 0) {
                            const bidx: usize = @ctz(sm);
                            const fs = sites_all[bidx].readField(str_id);
                            rf.tags |= fs.tags;
                            rf.sites |= fs.sites;
                            sm &= sm - 1;
                        }
                        if (rf.sites != 0) {
                            rf.loaded_from = base.sites;
                            rf.already_stored = true;
                        }
                        if (base.sites == 0) rf.tags = m_any;
                        writeReg(pi, pf, cur_regs, ins.a, rf, &ch);
                    }
                },
                .get_index => {
                    const base = readReg(pi, pf, cur_regs, ins.b);
                    const key = readReg(pi, pf, cur_regs, ins.c);
                    if (base.builtin != .none) pi.pc_base_builtin[pc] = base.builtin;
                    if (base.builtin == .arg_tbl) {
                        writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_str | m_nil }, &ch);
                    } else {
                        if ((base.tags & m_str) != 0) return error.Outside;
                        const key_may_be_str = (key.tags == 0) or ((key.tags & m_str) != 0);
                        var rf = RegFact{ .tags = m_nil };
                        var sm = base.sites;
                        while (sm != 0) {
                            const bidx: usize = @ctz(sm);
                            const is = sites_all[bidx].readIndex(key_may_be_str);
                            rf.tags |= is.tags;
                            rf.sites |= is.sites;
                            sm &= sm - 1;
                        }
                        if (rf.sites != 0) {
                            rf.loaded_from = base.sites;
                            rf.already_stored = true;
                        }
                        if (base.sites == 0) rf.tags = m_any;
                        writeReg(pi, pf, cur_regs, ins.a, rf, &ch);
                    }
                },
                .get_index2 => {
                    const base = readReg(pi, pf, cur_regs, ins.b);
                    const k1 = readReg(pi, pf, cur_regs, ins.c);
                    const k2 = readReg(pi, pf, cur_regs, @intCast(ins.aux));
                    const k1_str = (k1.tags == 0) or ((k1.tags & m_str) != 0);
                    const k2_str = (k2.tags == 0) or ((k2.tags & m_str) != 0);
                    var mid_sites: u128 = 0;
                    var sm = base.sites;
                    while (sm != 0) {
                        const bidx: usize = @ctz(sm);
                        mid_sites |= sites_all[bidx].readIndex(k1_str).sites;
                        sm &= sm - 1;
                    }
                    var rf = RegFact{ .tags = m_nil };
                    var mm = mid_sites;
                    while (mm != 0) {
                        const midx: usize = @ctz(mm);
                        const is = sites_all[midx].readIndex(k2_str);
                        rf.tags |= is.tags;
                        rf.sites |= is.sites;
                        mm &= mm - 1;
                    }
                    if (rf.sites != 0) {
                        rf.loaded_from = mid_sites;
                        rf.already_stored = true;
                    }
                    if (base.sites == 0) rf.tags = m_any;
                    writeReg(pi, pf, cur_regs, ins.a, rf, &ch);
                },
                .set_index => {
                    const tbl = readReg(pi, pf, cur_regs, ins.a);
                    const key = readReg(pi, pf, cur_regs, ins.b);
                    const val = readReg(pi, pf, cur_regs, ins.c);
                    const key_may_be_str = (key.tags == 0) or ((key.tags & m_str) != 0);
                    const key_non_int = (key.tags == 0) or ((key.tags & ~m_i64) != 0);
                    const val_may_be_nil = (val.tags == 0) or ((val.tags & m_nil) != 0);
                    if ((pi.mutates_sites | tbl.sites) != pi.mutates_sites) {
                        pi.mutates_sites |= tbl.sites;
                        ch = true;
                    }
                    var sm = tbl.sites;
                    while (sm != 0) {
                        const bidx: usize = @ctz(sm);
                        if (sites_all[bidx].recordIndexStore(key_may_be_str, val.tags, val.sites)) ch = true;
                        if (key_non_int and !sites_all[bidx].has_non_int_key) {
                            sites_all[bidx].has_non_int_key = true;
                            ch = true;
                        }
                        if (val_may_be_nil and !sites_all[bidx].stores_nil) {
                            sites_all[bidx].stores_nil = true;
                            ch = true;
                        }
                        if ((sites_all[bidx].key_sites | key.sites) != sites_all[bidx].key_sites) {
                            sites_all[bidx].key_sites |= key.sites;
                            ch = true;
                        }
                        var vm = val.sites;
                        while (vm != 0) {
                            const vidx: usize = @ctz(vm);
                            const pbit = @as(u128, 1) << @intCast(bidx);
                            if ((sites_all[vidx].stored_into & pbit) == 0) {
                                sites_all[vidx].stored_into |= pbit;
                                ch = true;
                            }
                            vm &= vm - 1;
                        }
                        sm &= sm - 1;
                    }
                    if (val.sites != 0) {
                        if (val.already_stored) {
                            markBitset(val.sites, sites_all, "multi_stored");
                        }
                        cur_regs[ins.c].already_stored = true;
                    }
                    if (key.sites != 0) {
                        markBitset(key.sites, sites_all, "used_as_key");
                        markBitset(key.sites, sites_all, "aliased");
                    }
                },
                .set_field => {
                    const tbl = readReg(pi, pf, cur_regs, ins.a);
                    const val = readReg(pi, pf, cur_regs, ins.c);
                    const str_id = pi.const_str_id[ins.b];
                    const val_may_be_nil = (val.tags == 0) or ((val.tags & m_nil) != 0);
                    if ((pi.mutates_sites | tbl.sites) != pi.mutates_sites) {
                        pi.mutates_sites |= tbl.sites;
                        ch = true;
                    }
                    var sm = tbl.sites;
                    while (sm != 0) {
                        const bidx: usize = @ctz(sm);
                        if (!sites_all[bidx].has_non_int_key) {
                            sites_all[bidx].has_non_int_key = true;
                            ch = true;
                        }
                        if (val_may_be_nil and !sites_all[bidx].stores_nil) {
                            sites_all[bidx].stores_nil = true;
                            ch = true;
                        }
                        if (sites_all[bidx].recordFieldStore(str_id, val.tags, val.sites)) ch = true;
                        var vm = val.sites;
                        while (vm != 0) {
                            const vidx: usize = @ctz(vm);
                            const pbit = @as(u128, 1) << @intCast(bidx);
                            if ((sites_all[vidx].stored_into & pbit) == 0) {
                                sites_all[vidx].stored_into |= pbit;
                                ch = true;
                            }
                            vm &= vm - 1;
                        }
                        sm &= sm - 1;
                    }
                    if (val.sites != 0) {
                        if (val.already_stored) {
                            markBitset(val.sites, sites_all, "multi_stored");
                        }
                        cur_regs[ins.c].already_stored = true;
                    }
                },
                .set_index2 => {
                    const tbl = readReg(pi, pf, cur_regs, ins.a);
                    const k1 = readReg(pi, pf, cur_regs, ins.b);
                    const k2 = readReg(pi, pf, cur_regs, ins.c);
                    const val = readReg(pi, pf, cur_regs, @intCast(ins.aux));
                    const k1_str = (k1.tags == 0) or ((k1.tags & m_str) != 0);
                    const k2_str = (k2.tags == 0) or ((k2.tags & m_str) != 0);
                    const k2_non_int = (k2.tags == 0) or ((k2.tags & ~m_i64) != 0);
                    const val_may_be_nil = (val.tags == 0) or ((val.tags & m_nil) != 0);
                    var mid_sites: u128 = 0;
                    var sm = tbl.sites;
                    while (sm != 0) {
                        const bidx: usize = @ctz(sm);
                        mid_sites |= sites_all[bidx].readIndex(k1_str).sites;
                        sm &= sm - 1;
                    }
                    if ((pi.mutates_sites | mid_sites) != pi.mutates_sites) {
                        pi.mutates_sites |= mid_sites;
                        ch = true;
                    }
                    var mm = mid_sites;
                    while (mm != 0) {
                        const midx: usize = @ctz(mm);
                        if (k2_non_int and !sites_all[midx].has_non_int_key) {
                            sites_all[midx].has_non_int_key = true;
                            ch = true;
                        }
                        if (val_may_be_nil and !sites_all[midx].stores_nil) {
                            sites_all[midx].stores_nil = true;
                            ch = true;
                        }
                        if (sites_all[midx].recordIndexStore(k2_str, val.tags, val.sites)) ch = true;
                        var vm = val.sites;
                        while (vm != 0) {
                            const vidx: usize = @ctz(vm);
                            const pbit = @as(u128, 1) << @intCast(midx);
                            if ((sites_all[vidx].stored_into & pbit) == 0) {
                                sites_all[vidx].stored_into |= pbit;
                                ch = true;
                            }
                            vm &= vm - 1;
                        }
                        mm &= mm - 1;
                    }
                    if (val.sites != 0) {
                        if (val.already_stored) {
                            markBitset(val.sites, sites_all, "multi_stored");
                        }
                        cur_regs[@intCast(ins.aux)].already_stored = true;
                    }
                },
                .set_list => {
                    const tbl = readReg(pi, pf, cur_regs, ins.c);
                    var vtags: u8 = 0;
                    var vsites: u128 = 0;
                    var i: u16 = 0;
                    while (i < ins.b and i < 64) : (i += 1) {
                        const vf = readReg(pi, pf, cur_regs, ins.a + i);
                        vtags |= vf.tags;
                        vsites |= vf.sites;
                        if (vf.sites != 0) {
                            if (vf.already_stored) markBitset(vf.sites, sites_all, "multi_stored");
                            cur_regs[ins.a + i].already_stored = true;
                        }
                    }
                    if ((pi.mutates_sites | tbl.sites) != pi.mutates_sites) {
                        pi.mutates_sites |= tbl.sites;
                        ch = true;
                    }
                    var sm = tbl.sites;
                    while (sm != 0) {
                        const bidx: usize = @ctz(sm);
                        if ((vtags & m_nil) != 0 and !sites_all[bidx].stores_nil) {
                            sites_all[bidx].stores_nil = true;
                            ch = true;
                        }
                        if (sites_all[bidx].recordIndexStore(false, vtags, vsites)) ch = true;
                        var vm = vsites;
                        while (vm != 0) {
                            const vidx: usize = @ctz(vm);
                            const pbit = @as(u128, 1) << @intCast(bidx);
                            if ((sites_all[vidx].stored_into & pbit) == 0) {
                                sites_all[vidx].stored_into |= pbit;
                                ch = true;
                            }
                            vm &= vm - 1;
                        }
                        sm &= sm - 1;
                    }
                },
                .closure => {
                    const child_proto = p.protos[ins.b];
                    const child_id = pmap.get(child_proto) orelse return error.Outside;
                    for (child_proto.upvalues) |uv| {
                        if (uv.in_stack and uv.index < cur_regs.len) {
                            const cf = cur_regs[uv.index];
                            if (cf.builtin == .none and cf.tags != 0) {
                                if (pf.captured[uv.index].merge(cf)) ch = true;
                            }
                        }
                    }
                    const fbit = @as(u64, 1) << @intCast(child_id);
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_fn, .fns = fbit }, &ch);
                },
                .get_upval => {
                    const tp = pi.upval_target_proto[ins.b];
                    const tr = pi.upval_target_reg[ins.b];
                    var src = flows_all[tp].captured[tr];
                    if (src.sites != 0) {
                        markBitset(src.sites, sites_all, "captured");
                        markBitset(src.sites, sites_all, "aliased");
                        src.already_stored = true;
                    }
                    writeReg(pi, pf, cur_regs, ins.a, src, &ch);
                },
                .set_upval => {
                    const tp = pi.upval_target_proto[ins.b];
                    const tr = pi.upval_target_reg[ins.b];
                    const src = readReg(pi, pf, cur_regs, ins.a);
                    if (src.sites != 0) {
                        markBitset(src.sites, sites_all, "captured");
                        markBitset(src.sites, sites_all, "aliased");
                    }
                    if (flows_all[tp].captured[tr].merge(src)) ch = true;
                    if (flows_all[tp].upval_written[tr].merge(src)) ch = true;
                },
                .add, .sub, .mul, .idiv, .mod, .add_rk, .sub_rk, .mul_rk, .idiv_rk, .mod_rk, .add_kr, .sub_kr, .mul_kr, .idiv_kr, .mod_kr => {
                    const lf = readReg(pi, pf, cur_regs, ins.b);
                    const rf = switch (ins.op) {
                        .add, .sub, .mul, .idiv, .mod => readReg(pi, pf, cur_regs, ins.c),
                        else => constFact(p, ins.c),
                    };
                    const t: u8 = if (((lf.tags | rf.tags) & m_f64) == 0 and (lf.tags & m_i64) != 0 and (rf.tags & m_i64) != 0)
                        m_i64
                    else if (((lf.tags | rf.tags) & m_f64) != 0)
                        (if (((lf.tags & m_i64) != 0 and (rf.tags & m_i64) != 0)) m_num else m_f64)
                    else
                        m_num;
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = t }, &ch);
                },
                .div, .pow, .div_rk, .pow_rk, .div_kr, .pow_kr => {
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_f64 }, &ch);
                },
                .band, .bor, .bxor, .shl, .shr, .sar, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .bnot => {
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_i64 }, &ch);
                },
                .len => {
                    const sf = readReg(pi, pf, cur_regs, ins.b);
                    if (sf.sites != 0) markBitset(sf.sites, sites_all, "uses_len");
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_i64 }, &ch);
                },
                .neg => {
                    const sf = readReg(pi, pf, cur_regs, ins.b);
                    const t: u8 = if ((sf.tags & m_f64) == 0 and (sf.tags & m_i64) != 0)
                        m_i64
                    else if ((sf.tags & m_i64) == 0 and (sf.tags & m_f64) != 0)
                        m_f64
                    else
                        m_num;
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = t }, &ch);
                },
                .not, .eq, .ne, .lt, .le, .gt, .ge, .eq_p, .ne_p, .eq_s, .ne_s, .eq_n, .ne_n => {
                    if (ins.op == .eq or ins.op == .ne) {
                        const ls = readReg(pi, pf, cur_regs, ins.b).sites;
                        const rs = readReg(pi, pf, cur_regs, ins.c).sites;
                        if (ls != 0 and rs != 0) {
                            markBitset(ls | rs, sites_all, "compared_identity");
                        }
                    }
                    writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_bool }, &ch);
                },
                .jeq => {
                    const ls = readReg(pi, pf, cur_regs, ins.b).sites;
                    const rs = readReg(pi, pf, cur_regs, ins.c).sites;
                    if (ls != 0 and rs != 0) {
                        markBitset(ls | rs, sites_all, "compared_identity");
                    }
                },
                .for_prep => {
                    const init_f = readReg(pi, pf, cur_regs, ins.a);
                    const step_f = readReg(pi, pf, cur_regs, ins.a + 2);
                    const t: u8 = if ((init_f.tags & m_f64) == 0 and (step_f.tags & m_f64) == 0 and (init_f.tags & m_i64) != 0 and (step_f.tags & m_i64) != 0) m_i64 else m_num;
                    writeReg(pi, pf, cur_regs, ins.a + 3, .{ .tags = t }, &ch);
                    if (t == m_i64) {
                        // for_prep coerces limit (ins.a + 1) to i64 when init & step are i64.
                        writeReg(pi, pf, cur_regs, ins.a + 1, .{ .tags = m_i64 }, &ch);
                    }
                },
                .call => {
                    const callee = readReg(pi, pf, cur_regs, ins.a);
                    const n_args_eff: u16 = if (ins.b == bc.all_results)
                        @intCast(@min(@as(usize, 16), if (nregs > ins.a + 1) nregs - (ins.a + 1) else 0))
                    else
                        ins.b;
                    const nret: u16 = if (ins.c == bc.all_results)
                        (if (callee.builtin != .none) @as(u16, 1) else @as(u16, 4))
                    else
                        ins.c;
                    if (callee.builtin != .none) {
                        pi.call_builtin[pc] = callee.builtin;
                        if (record_summary and (callee.builtin == .print_fn or callee.builtin == .io_write or callee.builtin == .error_fn)) {
                            const check_n: u16 = if (ins.b == bc.all_results) blk: {
                                if (pc > 0 and p.code[pc - 1].op == .call and p.code[pc - 1].c == bc.all_results and p.code[pc - 1].a > ins.a) {
                                    const prev_a = p.code[pc - 1].a;
                                    const prev_b = pi.call_builtin[pc - 1];
                                    const extra: u16 = if (prev_b != .none) 1 else 4;
                                    break :blk @intCast(@min(if (nregs > ins.a + 1) nregs - (ins.a + 1) else 0, @as(usize, (prev_a - (ins.a + 1)) + extra)));
                                }
                                break :blk 0;
                            } else ins.b;
                            var ai: u16 = 0;
                            while (ai < check_n and ins.a + 1 + ai < nregs) : (ai += 1) {
                                const af = readReg(pi, pf, cur_regs, ins.a + 1 + ai);
                                if ((af.tags & (m_table | m_fn)) != 0) return error.Outside;
                                if (callee.builtin == .io_write and (af.tags & (m_nil | m_bool)) != 0) return error.Outside;
                            }
                        }
                        const ret0: RegFact = switch (callee.builtin) {
                            .print_fn, .io_write, .error_fn => .{ .tags = m_nil },
                            .tonumber_fn => .{ .tags = m_i64 | m_f64 | m_nil },
                            .math_floor, .math_ceil => .{ .tags = m_i64 | m_f64 },
                            .math_abs => blk: {
                                const a0 = if (n_args_eff >= 1) readReg(pi, pf, cur_regs, ins.a + 1).tags else m_num;
                                break :blk .{ .tags = if ((a0 & m_f64) == 0 and (a0 & m_i64) != 0) m_i64 else m_num };
                            },
                            .math_sqrt, .math_fmod => .{ .tags = m_f64 },
                            .math_min, .math_max => .{ .tags = m_num },
                            .type_fn => .{ .tags = m_str },
                            else => .{ .tags = m_any },
                        };
                        if (nret >= 1 and ins.a < nregs) writeReg(pi, pf, cur_regs, ins.a, ret0, &ch);
                        var r: u16 = 1;
                        while (r < nret and ins.a + r < nregs) : (r += 1) {
                            writeReg(pi, pf, cur_regs, ins.a + r, .{ .tags = m_nil }, &ch);
                        }
                    } else if (callee.fns != 0) {
                        pi.call_fns[pc] = callee.fns;
                        var merged_ret: [4]RegFact = .{ .{}, .{}, .{}, .{} };
                        var fm = callee.fns;
                        while (fm != 0) {
                            const cid: usize = @ctz(fm);
                            const cp = &protos_all[cid];
                            const cf = &flows_all[cid];
                            if (!cp.is_called) {
                                cp.is_called = true;
                                if (cf.block_reach.len > 0) cf.block_reach[0] = true;
                                ch = true;
                            }
                            if ((pi.mutates_sites | cp.mutates_sites) != pi.mutates_sites) {
                                pi.mutates_sites |= cp.mutates_sites;
                                ch = true;
                            }
                            var ai: u16 = 0;
                            while (ai < cp.proto.num_params) : (ai += 1) {
                                const arg_f: RegFact = if (ai < n_args_eff and ins.a + 1 + ai < nregs) readReg(pi, pf, cur_regs, ins.a + 1 + ai) else .{ .tags = m_nil };
                                if (cf.param_in[ai].merge(arg_f)) ch = true;
                                if (cp.is_captured[ai]) {
                                    if (cf.captured[ai].merge(arg_f)) ch = true;
                                }
                            }
                            var ri: u16 = 0;
                            while (ri < nret and ri < 4) : (ri += 1) {
                                const rf = if (ri < cp.max_rets) cp.ret_facts[ri] else RegFact{ .tags = m_nil };
                                _ = merged_ret[ri].merge(rf);
                            }
                            fm &= fm - 1;
                        }
                        var ri: u16 = 0;
                        while (ri < nret and ri < 4 and ins.a + ri < nregs) : (ri += 1) {
                            writeReg(pi, pf, cur_regs, ins.a + ri, merged_ret[ri], &ch);
                        }
                    } else {
                        var ai: u16 = 0;
                        while (ai < n_args_eff and ins.a + 1 + ai < nregs) : (ai += 1) {
                            const af = readReg(pi, pf, cur_regs, ins.a + 1 + ai);
                            if (af.sites != 0) {
                                markBitset(af.sites, sites_all, "passed_to_call_escaping");
                                markBitset(af.sites, sites_all, "aliased");
                            }
                        }
                        if (nret >= 1) writeReg(pi, pf, cur_regs, ins.a, .{ .tags = m_any, .already_stored = true }, &ch);
                        var r: u16 = 1;
                        while (r < nret and ins.a + r < nregs) : (r += 1) {
                            writeReg(pi, pf, cur_regs, ins.a + r, .{ .tags = m_nil }, &ch);
                        }
                    }
                    for (0..nregs) |r| {
                        if (pi.is_captured[r] and pf.upval_written[r].tags != 0) _ = cur_regs[r].merge(pf.upval_written[r]);
                    }
                },
                .ret => {
                    const nb: u8 = @intCast(@min(ins.b, 4));
                    if (nb > pi.max_rets) {
                        pi.max_rets = nb;
                        ch = true;
                    }
                    var ri: u8 = 0;
                    while (ri < nb) : (ri += 1) {
                        const rf = readReg(pi, pf, cur_regs, ins.a + ri);
                        if (rf.sites != 0) {
                            markBitset(rf.sites, sites_all, "returned_from_fn");
                        }
                        if (pi.ret_facts[ri].merge(rf)) ch = true;
                    }
                },
                else => {},
            }

            if (record_summary) {
                for (0..nregs) |r| {
                    _ = pi.reg_facts[r].merge(cur_regs[r]);
                }
            }
            return ch;
        }
    }.run;

    // Interprocedural flow-sensitive fixed-point dataflow across all protos
    var iter: usize = 0;
    while (iter < 48) : (iter += 1) {
        var changed = false;
        for (protos, 0..) |*pi, idx| {
            if (!pi.is_called) continue;
            const pf = &flows[idx];
            const p = pi.proto;
            const nregs = pi.reg_facts.len;
            for (pf.blocks, 0..) |blk, bi| {
                if (!pf.block_reach[bi]) continue;
                @memcpy(cur[0..nregs], pf.block_in[bi]);
                if (bi == 0) {
                    var ai: usize = 0;
                    while (ai < p.num_params and ai < nregs) : (ai += 1) {
                        _ = cur[ai].merge(pf.param_in[ai]);
                    }
                }
                for (0..nregs) |r| {
                    if (pi.is_captured[r] and pf.upval_written[r].tags != 0) _ = cur[r].merge(pf.upval_written[r]);
                }
                var pc = blk.start;
                while (pc <= blk.end) : (pc += 1) {
                    if (try stepInstr(pi, pf, protos, flows, sites, &proto_map, cur[0..nregs], pc, false)) {
                        changed = true;
                    }
                }
                const term = p.code[blk.end];
                const succ = successors(term, @intCast(blk.end), p.code.len);
                for (succ) |opt_s| {
                    if (opt_s) |s| {
                        if (s < p.code.len) {
                            const sb = pf.pc_to_block[s];
                            if (!pf.block_reach[sb]) {
                                pf.block_reach[sb] = true;
                                changed = true;
                            }
                            const narrow_truthy_reg: ?u16 = switch (term.op) {
                                .jmp_if_false => if (s == blk.end + 1) term.a else null,
                                .jmp_if_true, .jmp_if_not_nil => if (s != blk.end + 1) term.a else null,
                                else => null,
                            };
                            for (0..nregs) |r| {
                                var rf_edge = cur[r];
                                if (narrow_truthy_reg) |nr| {
                                    if (r == nr and (rf_edge.tags & ~m_nil) != 0) {
                                        rf_edge.tags &= ~m_nil;
                                    }
                                }
                                if (pf.block_in[sb][r].merge(rf_edge)) changed = true;
                            }
                        }
                    }
                }
            }
        }
        if (!changed) break;
    }

    // 1. EXPLICIT CYCLIC TABLE-REFERENCE CHECK (Doc 93: Zero GC, Explicit Refusal!)
    // Compute transitive reachability over site -> (val_sites | key_sites).
    var reach: [max_sites]u128 = @splat(0);
    for (sites, 0..) |s, i| {
        reach[i] = s.val_sites | s.key_sites;
    }
    var rchanged = true;
    while (rchanged) {
        rchanged = false;
        for (0..sites.len) |i| {
            var m = reach[i];
            var next = m;
            while (m != 0) {
                const j: usize = @ctz(m);
                next |= reach[j];
                m &= m - 1;
            }
            if (next != reach[i]) {
                reach[i] = next;
                rchanged = true;
            }
        }
    }
    for (sites, 0..) |s, i| {
        if ((reach[i] & (@as(u128, 1) << @intCast(i))) != 0) {
            fail.* = .{ .line = s.line, .op = "cyclic_table_lifetime" };
            return error.UnprovedTableLifetime;
        }
    }

    // 2. Flow-sensitive replay + backward liveness for escape/aliasing/ownership analysis
    for (protos, 0..) |*pi, idx| {
        const pf = &flows[idx];
        const p = pi.proto;
        const nregs = pi.reg_facts.len;
        const lv = try computeLiveness(mem, p);
        pi.loop_in_facts = try mem.alloc([]RegFact, pi.loops.len);
        pi.loop_live_in = try mem.alloc(LiveSet, pi.loops.len);
        pi.loop_live_out = try mem.alloc(LiveSet, pi.loops.len);
        for (pi.loops, 0..) |lp, li| {
            pi.loop_in_facts[li] = try mem.alloc(RegFact, nregs);
            @memset(pi.loop_in_facts[li], .{});
            pi.loop_live_in[li] = if (lp.body_start < lv.in.len) lv.in[lp.body_start] else liveEmpty();
            pi.loop_live_out[li] = if (lp.end_pc + 1 < lv.in.len) lv.in[lp.end_pc + 1] else liveEmpty();
        }

        for (pf.blocks, 0..) |blk, bi| {
            if (!pf.block_reach[bi]) continue;
            @memcpy(cur[0..nregs], pf.block_in[bi]);
            if (bi == 0) {
                var ai: usize = 0;
                while (ai < p.num_params and ai < nregs) : (ai += 1) {
                    _ = cur[ai].merge(pf.param_in[ai]);
                    _ = pi.reg_facts[ai].merge(cur[ai]);
                }
            }
            for (0..nregs) |r| {
                if (pi.is_captured[r] and pf.upval_written[r].tags != 0) _ = cur[r].merge(pf.upval_written[r]);
            }
            var pc = blk.start;
            while (pc <= blk.end) : (pc += 1) {
                const ins = p.code[pc];
                // Record flow-sensitive per-PC operand facts before stepping.
                switch (ins.op) {
                    .get_index => {
                        const bf = cur[ins.b];
                        const kf = cur[ins.c];
                        pi.pc_facts[pc].lhs_tags |= bf.tags;
                        pi.pc_facts[pc].rhs_tags |= kf.tags;
                        pi.pc_facts[pc].base_sites |= bf.sites;
                    },
                    .get_field => {
                        const bf = cur[ins.b];
                        pi.pc_facts[pc].lhs_tags |= bf.tags;
                        pi.pc_facts[pc].base_sites |= bf.sites;
                    },
                    .set_index => {
                        const bf = cur[ins.a];
                        const kf = cur[ins.b];
                        const vf = cur[ins.c];
                        pi.pc_facts[pc].lhs_tags |= bf.tags;
                        pi.pc_facts[pc].rhs_tags |= kf.tags;
                        pi.pc_facts[pc].val_tags |= vf.tags;
                        pi.pc_facts[pc].base_sites |= bf.sites;
                    },
                    .set_field => {
                        const bf = cur[ins.a];
                        const vf = cur[ins.c];
                        pi.pc_facts[pc].lhs_tags |= bf.tags;
                        pi.pc_facts[pc].val_tags |= vf.tags;
                        pi.pc_facts[pc].base_sites |= bf.sites;
                    },
                    .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr, .sar, .eq, .ne, .lt, .le, .gt, .ge, .jeq, .jlt, .jle, .jgt, .jge => {
                        const lf = cur[ins.b];
                        const rf = cur[ins.c];
                        pi.pc_facts[pc].lhs_tags |= lf.tags;
                        pi.pc_facts[pc].rhs_tags |= rf.tags;
                        if (lf.has_const_i64 and lf.const_i64 != null) pi.pc_facts[pc].lhs_const_i64 = lf.const_i64;
                        if (rf.has_const_i64 and rf.const_i64 != null) pi.pc_facts[pc].rhs_const_i64 = rf.const_i64;
                    },
                    .add_rk, .sub_rk, .mul_rk, .div_rk, .idiv_rk, .mod_rk, .pow_rk, .band_rk, .bor_rk, .bxor_rk, .shl_rk, .shr_rk, .jlt_k, .jle_k, .jgt_k, .jge_k => {
                        const lf = cur[ins.b];
                        const rf = constFact(p, ins.c);
                        pi.pc_facts[pc].lhs_tags |= lf.tags;
                        pi.pc_facts[pc].rhs_tags |= rf.tags;
                        if (lf.has_const_i64 and lf.const_i64 != null) pi.pc_facts[pc].lhs_const_i64 = lf.const_i64;
                        if (rf.has_const_i64 and rf.const_i64 != null) pi.pc_facts[pc].rhs_const_i64 = rf.const_i64;
                    },
                    .add_kr, .sub_kr, .mul_kr, .div_kr, .idiv_kr, .mod_kr, .pow_kr => {
                        const lf = constFact(p, ins.c);
                        const rf = cur[ins.b];
                        pi.pc_facts[pc].lhs_tags |= lf.tags;
                        pi.pc_facts[pc].rhs_tags |= rf.tags;
                        if (lf.has_const_i64 and lf.const_i64 != null) pi.pc_facts[pc].lhs_const_i64 = lf.const_i64;
                        if (rf.has_const_i64 and rf.const_i64 != null) pi.pc_facts[pc].rhs_const_i64 = rf.const_i64;
                    },
                    .neg, .bnot, .len => {
                        pi.pc_facts[pc].lhs_tags |= cur[ins.b].tags;
                        pi.pc_facts[pc].base_sites |= cur[ins.b].sites;
                    },
                    .for_prep, .for_loop => {
                        const fi = cur[ins.a];
                        const fl = cur[ins.a + 1];
                        const fs = cur[ins.a + 2];
                        pi.pc_facts[pc].lhs_tags |= fi.tags;
                        pi.pc_facts[pc].rhs_tags |= fl.tags;
                        pi.pc_facts[pc].val_tags |= fs.tags;
                        pi.pc_facts[pc].for_int_loop = (fi.tags == m_i64 and fs.tags == m_i64);
                        if (fs.has_const_i64 and fs.const_i64 != null) {
                            pi.pc_facts[pc].for_step_one = (fs.const_i64.? == 1);
                            pi.pc_facts[pc].for_step_pos = (fs.const_i64.? > 0);
                        }
                        if (ins.op == .for_prep) {
                            for (pi.loops, 0..) |lp, li| {
                                if (lp.header_pc == pc) {
                                    for (0..nregs) |r| {
                                        _ = pi.loop_in_facts[li][r].merge(cur[r]);
                                    }
                                    break;
                                }
                            }
                        }
                    },
                    else => {},
                }

                switch (ins.op) {
                    .new_table => {
                        const sid_i = pi.pc_site[pc];
                        if (sid_i >= 0) {
                            const sid: usize = @intCast(sid_i);
                            const sbit = @as(u128, 1) << @intCast(sid);
                            var r: u16 = 0;
                            while (r < nregs) : (r += 1) {
                                if (liveHas(lv.in[pc], r) and (cur[r].sites & sbit) != 0) {
                                    sites[sid].escapes_loop = true;
                                }
                            }
                        }
                    },
                    .move => {
                        const dst = ins.a;
                        const src = ins.b;
                        if (dst != src) {
                            const src_f = cur[src];
                            const dst_f = cur[dst];
                            if (src_f.sites != 0 and liveHas(lv.out[pc], src) and liveHas(lv.out[pc], dst)) {
                                markBitset(src_f.sites, sites, "aliased");
                            }
                            if (dst_f.sites != 0 and src_f.sites != 0 and
                                !liveHas(lv.out[pc], src) and
                                !pi.is_captured[dst] and !pi.is_captured[src] and
                                (dst_f.tags & ~(m_table | m_nil)) == 0 and (src_f.tags & ~(m_table | m_nil)) == 0)
                            {
                                var safe = true;
                                var dm = dst_f.sites | src_f.sites;
                                while (dm != 0) {
                                    const sid: usize = @ctz(dm);
                                    if (sites[sid].aliased or sites[sid].used_as_key or sites[sid].compared_identity or sites[sid].stored_into != 0 or sites[sid].captured or sites[sid].returned_from_fn) {
                                        safe = false;
                                    }
                                    dm &= dm - 1;
                                }
                                if (safe) {
                                    var r: u16 = 0;
                                    while (r < nregs) : (r += 1) {
                                        if (r == dst or r == src) continue;
                                        if (liveHas(lv.out[pc], r) and (cur[r].sites & dst_f.sites) != 0) {
                                            safe = false;
                                            break;
                                        }
                                    }
                                }
                                if (safe) {
                                    pi.move_action[pc] = .transfer_drop_dst;
                                }
                            }
                        }
                    },
                    .set_index, .set_field => {
                        const tbl = cur[ins.a];
                        const val_reg = ins.c;
                        const val_f = cur[val_reg];
                        if (tbl.sites != 0) {
                            var tbl_val_sites: u128 = 0;
                            var sm = tbl.sites;
                            while (sm != 0) {
                                tbl_val_sites |= sites[@ctz(sm)].val_sites;
                                sm &= sm - 1;
                            }
                            var r: u16 = 0;
                            while (r < nregs) : (r += 1) {
                                if (!liveHas(lv.out[pc], r)) continue;
                                if (cur[r].sites == 0) continue;
                                // Allow val_reg to stay live transiently right after storing a fresh child
                                // (e.g. `local fresh = {}; parent[idx] = fresh; fresh.tag = 1`);
                                // any OTHER live register holding a child of `tbl` (or already-stored val_reg)
                                // could alias the evicted child across overwrite!
                                if (r == val_reg and !val_f.already_stored) continue;
                                if ((cur[r].loaded_from & tbl.sites) != 0 or (cur[r].sites & tbl_val_sites) != 0) {
                                    markBitset(tbl.sites, sites, "read_survives_store");
                                }
                            }
                        }
                    },
                    .set_index2 => {
                        const tbl = cur[ins.a];
                        const k1 = cur[ins.b];
                        const val_reg: u16 = @intCast(ins.aux);
                        const val_f = cur[val_reg];
                        const k1_str = (k1.tags == 0) or ((k1.tags & m_str) != 0);
                        var mid_sites: u128 = 0;
                        var sm = tbl.sites;
                        while (sm != 0) {
                            mid_sites |= sites[@ctz(sm)].readIndex(k1_str).sites;
                            sm &= sm - 1;
                        }
                        if (mid_sites != 0) {
                            var mid_val_sites: u128 = 0;
                            var mm = mid_sites;
                            while (mm != 0) {
                                mid_val_sites |= sites[@ctz(mm)].val_sites;
                                mm &= mm - 1;
                            }
                            var r: u16 = 0;
                            while (r < nregs) : (r += 1) {
                                if (!liveHas(lv.out[pc], r) or cur[r].sites == 0) continue;
                                if (r == val_reg and !val_f.already_stored) continue;
                                if ((cur[r].loaded_from & mid_sites) != 0 or (cur[r].sites & mid_val_sites) != 0) {
                                    markBitset(mid_sites, sites, "read_survives_store");
                                }
                            }
                        }
                    },
                    .call => {
                        const fmask = pi.call_fns[pc];
                        if (fmask != 0) {
                            var mutated: u128 = 0;
                            var fm = fmask;
                            while (fm != 0) {
                                mutated |= protos[@ctz(fm)].mutates_sites;
                                fm &= fm - 1;
                            }
                            if (mutated != 0) {
                                var mutated_children: u128 = 0;
                                var mm = mutated;
                                while (mm != 0) {
                                    mutated_children |= sites[@ctz(mm)].val_sites;
                                    mm &= mm - 1;
                                }
                                var r: u16 = 0;
                                while (r < nregs) : (r += 1) {
                                    if (!liveHas(lv.out[pc], r) or cur[r].sites == 0) continue;
                                    if ((cur[r].loaded_from & mutated) != 0 or (cur[r].sites & mutated_children) != 0) {
                                        markBitset(mutated, sites, "read_survives_store");
                                    }
                                }
                            }
                        }
                    },
                    .ret => {
                        const nb: u8 = @intCast(@min(ins.b, 4));
                        var ri: u8 = 0;
                        while (ri < nb) : (ri += 1) {
                            const rf = cur[ins.a + ri];
                            if (rf.sites != 0 and rf.already_stored) {
                                markBitset(rf.sites, sites, "multi_stored");
                            }
                        }
                    },
                    else => {},
                }
                _ = try stepInstr(pi, pf, protos, flows, sites, &proto_map, cur[0..nregs], pc, true);
            }
        }

        for (p.code, 0..) |ins, pc| {
            if (pi.move_action[pc] != .transfer_drop_dst) continue;
            const bidx = pf.pc_to_block[pc];
            if (!pf.block_reach[bidx]) continue;
            var dm = pi.reg_facts[ins.a].sites | pi.reg_facts[ins.b].sites;
            var ok = true;
            while (dm != 0) {
                const sid: usize = @ctz(dm);
                if (sites[sid].aliased or sites[sid].used_as_key or sites[sid].compared_identity or sites[sid].stored_into != 0 or sites[sid].captured or sites[sid].returned_from_fn) {
                    ok = false;
                }
                dm &= dm - 1;
            }
            if (!ok) pi.move_action[pc] = .normal;
        }

        for (sites) |*s| {
            if (s.proto_id != pi.id) continue;
            const lid = s.loop_id orelse continue;
            const lp = pi.loops[lid];
            const sbit = @as(u128, 1) << @intCast(s.id);

            var pm = s.stored_into;
            while (pm != 0) {
                const pid: usize = @ctz(pm);
                if (sites[pid].proto_id != pi.id or sites[pid].loop_id != lid) {
                    s.escapes_loop = true;
                }
                pm &= pm - 1;
            }

            const hdr_blk = pf.pc_to_block[lp.header_pc];
            var r: u16 = 0;
            while (r < nregs) : (r += 1) {
                if ((pf.block_in[hdr_blk][r].sites & sbit) != 0 and liveHas(lv.in[lp.header_pc], r)) {
                    s.escapes_loop = true;
                }
                if (lp.end_pc + 1 < p.code.len) {
                    const exit_blk = pf.pc_to_block[lp.end_pc + 1];
                    if ((pf.block_in[exit_blk][r].sites & sbit) != 0 and liveHas(lv.in[lp.end_pc + 1], r)) {
                        s.escapes_loop = true;
                    }
                }
                if (pi.is_captured[r] and (pf.captured[r].sites & sbit) != 0) {
                    s.escapes_loop = true;
                }
            }
            var pc: usize = lp.body_start;
            while (pc <= lp.end_pc) : (pc += 1) {
                const succ = successors(p.code[pc], @intCast(pc), p.code.len);
                for (succ) |opt_t| {
                    if (opt_t) |tpc| {
                        if ((tpc < lp.header_pc or tpc > lp.end_pc) and tpc < p.code.len) {
                            const tb = pf.pc_to_block[tpc];
                            var rr: u16 = 0;
                            while (rr < nregs) : (rr += 1) {
                                if ((pf.block_in[tb][rr].sites & sbit) != 0 and liveHas(lv.in[tpc], rr)) {
                                    s.escapes_loop = true;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    // Identify clean fresh factory returns (created in a helper proto, never stored/captured/keyed inside helper).
    for (sites) |*s| {
        if (s.returned_from_fn and s.proto_id != 0 and !s.captured and !s.used_as_key and !s.multi_stored and !s.passed_to_call_escaping) {
            if (s.loop_id == null or !s.escapes_loop) {
                s.fresh_factory_return = true;
            }
        }
    }

    // 3. Final deterministic lifetime classification (100% lifetime-based, ZERO GC!)
    for (sites) |*s| {
        if (s.loop_id != null and !s.escapes_loop and s.stored_into == 0 and !s.used_as_key and !s.captured and !s.passed_to_call_escaping and !s.returned_from_fn) {
            s.lifetime = .loop_scratch;
            continue;
        }
        if (s.proto_id != 0 and s.loop_id == null and s.stored_into == 0 and !s.used_as_key and !s.captured and !s.passed_to_call_escaping and !s.returned_from_fn) {
            s.lifetime = .fn_scratch;
            continue;
        }
        if (s.stored_into != 0 and @popCount(s.stored_into) == 1 and !s.multi_stored and !s.used_as_key and !s.captured and !s.passed_to_call_escaping and (!s.returned_from_fn or s.fresh_factory_return)) {
            const pid: usize = @ctz(s.stored_into);
            if (!sites[pid].read_survives_store) {
                s.lifetime = .unique_owned_child;
            }
        }
    }

    // Mark parent sites as `owns_children` iff they store table values and EVERY stored table site is `unique_owned_child`
    // (and no read from the parent survives a store to the parent).
    for (sites) |*s| {
        if (s.val_sites == 0 or s.read_survives_store) continue;
        var all_owned = true;
        var vm = s.val_sites;
        while (vm != 0) {
            const cid: usize = @ctz(vm);
            if (sites[cid].lifetime != .unique_owned_child) {
                all_owned = false;
                break;
            }
            vm &= vm - 1;
        }
        if (all_owned) {
            s.owns_children = true;
        }
    }

    // If a move has `transfer_drop_dst`, make sure the transferred sites are NOT marked `loop_scratch`
    // (already guaranteed because `current` is live at loop header -> `escapes_loop = true`).

    return .{
        .protos = protos,
        .sites = sites,
        .strings = try strings_list.toOwnedSlice(mem),
        .type_str_ids = type_str_ids,
        .ops = budget.n,
        .bodies = protos.len,
        .uses_closures = budget.closures > 0,
    };
}
