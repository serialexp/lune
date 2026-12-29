//! Whole-program closed-shape record inference: type/schema/escape/alias/bounds.
//! Every admitted program has a closed set of static field names, non-escaping
//! object identities, uniform element shapes for retained arrays, and checked
//! dense 1-based prefix bounds. Anything outside returns error.Outside.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const successors = @import("../../src/bc_liveness.zig").successors;
const cfg = @import("record_shape_cfg.zig");
const lay = @import("record_shape_layout.zig");
const num = @import("cli_number.zig");
const alloc = @import("record_shape_alloc.zig");

pub const Error = cfg.Error;
pub const Id = cfg.Id;
pub const nil = lay.nil_mask;
pub const int = lay.int_mask;
pub const float = lay.float_mask;
pub const boolean = lay.bool_mask;
pub const string = lay.string_mask;
pub const number = lay.number_mask;
pub const scalar = lay.scalar_mask;

pub const max_sites = 32;
pub const max_shapes = 16;
pub const max_subs = 8;

pub const ObjKind = enum(u8) {
    none,
    record,
    record_array,
    prim_array,
    row_ref,
};

pub const Special = enum(u8) {
    none,
    print,
    tonumber,
    arg,
    math,
    floor,
    abs,
    sqrt,
    closure,
    argv,
    literal,
};

pub const Capture = struct { owner: *Plan, id: Id, slot: i32 };
pub const Closure = struct { target: *const bc.Proto, captures: []Capture };

pub const Fact = struct {
    mask: u8 = 0,
    obj: ObjKind = .none,
    sites: u32 = 0,
    prefix: []const u8 = "",
    special: Special = .none,
    closure: ?*Closure = null,
    exact: ?i64 = null,
    lower: i64 = -1,
    ordered: bool = false,
    floored: bool = false,
    text: []const u8 = "",

    pub fn bottom(f: Fact) bool {
        return f.mask == 0 and f.obj == .none and f.special == .none;
    }

    pub fn isScalar(f: Fact) bool {
        return f.obj == .none and f.special == .none and f.mask != 0 and (f.mask & ~scalar) == 0;
    }

    pub fn isNumeric(f: Fact) bool {
        return f.obj == .none and f.special == .none and f.mask != 0 and (f.mask & ~number) == 0;
    }

    pub fn nonNan(f: Fact) bool {
        return (f.mask & float) == 0 or f.ordered;
    }

    pub fn minimum(f: Fact) i64 {
        return @max(-1, f.exact orelse f.lower);
    }

    pub fn constant(v: num.Fact, p: *const bc.Proto) Error!Fact {
        return switch (v) {
            .integer => |k| .{ .mask = int, .exact = k, .lower = if (k >= 0) k else -1 },
            .float => |bits| blk: {
                const fv: f64 = @bitCast(bits);
                break :blk .{ .mask = float, .ordered = !std.math.isNan(fv) };
            },
            .nil => .{ .mask = nil },
            .boolean => .{ .mask = boolean },
            .literal => |k| .{ .mask = string, .special = .literal, .text = num.bytes(p.constants[k]).? },
            else => error.Outside,
        };
    }

    pub fn merge(f: *Fact, other: Fact) Error!bool {
        if (other.bottom()) return false;
        if (f.bottom()) {
            f.* = other;
            return true;
        }
        // Allow merging a row_ref (or nil) with nil (e.g., OOB branch or `row = nil`).
        if (f.obj == .row_ref and other.obj == .none and other.mask == nil and other.special == .none) {
            const ch = (f.mask & nil) == 0;
            f.mask |= nil;
            return ch;
        }
        if (other.obj == .row_ref and f.obj == .none and f.mask == nil and f.special == .none) {
            var next = other;
            next.mask |= nil;
            f.* = next;
            return true;
        }
        if (f.obj != other.obj or f.closure != other.closure or f.special != other.special) return error.Outside;
        if (f.obj != .none and !std.mem.eql(u8, f.prefix, other.prefix)) return error.Outside;
        if (f.special != .none and (f.exact != other.exact or !std.mem.eql(u8, f.text, other.text))) return error.Outside;
        const exact = if (f.exact == other.exact) f.exact else null;
        const ordered = f.nonNan() and other.nonNan();
        const floored = (f.floored or (f.mask & float) == 0) and (other.floored or (other.mask & float) == 0);
        const lower = @min(f.minimum(), other.minimum());
        const changed = exact != f.exact or (f.mask | other.mask) != f.mask or (f.sites | other.sites) != f.sites or ordered != f.ordered or lower != f.lower or floored != f.floored;
        f.exact = exact;
        f.mask |= other.mask;
        f.sites |= other.sites;
        f.ordered = ordered;
        f.floored = floored;
        f.lower = lower;
        return changed;
    }
};

pub const SiteKind = enum(u8) {
    unknown,
    record,
    record_array,
    prim_array,
};

pub const SubRecord = struct {
    key: []const u8 = "",
    prefix: []const u8 = "",
};

pub const Shape = struct {
    parent: u8 = 0,
    layout: lay.Layout = .{},
    subs: [max_subs]SubRecord = @splat(.{}),
    sub_count: u8 = 0,
    /// Per-field bitmask of whether ALL contributing RecordSites wrote this field unconditionally.
    all_init_mask: u32 = 0xffffffff,
    has_contributors: bool = false,

    pub fn findField(self: *const Shape, name: []const u8) ?u8 {
        for (self.layout.fields[0..self.layout.field_count], 0..) |f, idx| {
            if (std.mem.eql(u8, f.name, name)) return @intCast(idx);
        }
        return null;
    }

    pub fn addField(self: *Shape, name: []const u8) Error!u8 {
        if (self.findField(name)) |idx| return idx;
        if (self.layout.field_count >= lay.max_fields) return error.Outside;
        const idx = self.layout.field_count;
        self.layout.field_count += 1;
        self.layout.fields[idx] = .{ .name = name };
        return idx;
    }

    pub fn findSub(self: *const Shape, key: []const u8) ?[]const u8 {
        for (self.subs[0..self.sub_count]) |s| {
            if (std.mem.eql(u8, s.key, key)) return s.prefix;
        }
        return null;
    }

    pub fn addSub(self: *Shape, key: []const u8, prefix: []const u8) Error!void {
        if (self.findSub(key)) |existing| {
            if (!std.mem.eql(u8, existing, prefix)) return error.Outside;
            return;
        }
        if (self.sub_count >= max_subs) return error.Outside;
        self.subs[self.sub_count] = .{ .key = key, .prefix = prefix };
        self.sub_count += 1;
    }
};

pub const Site = struct {
    owner: *Plan,
    pc: u32,
    kind: SiteKind = .unknown,
    shape: u8 = 0,
    /// Frame offset of ArrayDesc (for arrays) or scalar field slots base (for scalar-replaced records).
    offset: i32 = 0,
    /// Frame offset of 32 KiB stack scratch (0 if none).
    stack_off: i32 = 0,
    /// Primitive element mask (for prim_array).
    elem_mask: u8 = 0,
    /// Ownership tracking for RecordSite stored into an array or parent record.
    stored_array: ?u8 = null,
    stored_pc: u32 = 0,
    stored_owner: ?*Plan = null,
    nested_parent: ?u8 = null,
    nested_prefix: []const u8 = "",
    nested_depth: u8 = 0,
    /// Pre-size / fill-loop proof for arrays.
    pre_sized: bool = false,
    fill_loop: ?u32 = null,
    fill_limit: Id = 0,
    fill_owner: ?*Plan = null,
    /// Bitmask of fields written unconditionally in this RecordSite's owner block before escape.
    init_written: u32 = 0,
    /// Earliest pc of unconditional write for each field (u32 max if none).
    init_pc: [lay.max_fields]u32 = @splat(std.math.maxInt(u32)),
    /// Bitmask of fields read before their unconditional init write.
    read_uninit: u32 = 0,
    /// True if site is created inside a loop (cannot use fixed main-frame stack scratch if live across iters,
    /// unless released every iteration).
    in_loop: bool = false,
    /// True if site is mutated by any dynamic-growth write outside its fill loop.
    dynamic_grow: bool = false,
    /// True if the fill loop body reads elements or #length of this array.
    fill_reads_self: bool = false,
    /// Scalar-replaced field frame offsets (16 bytes per field for uniform tagged or 8 bytes unboxed).
    field_offsets: [lay.max_fields]i32 = @splat(0),
};

pub const Info = struct {
    line: u32 = 0,
    site: ?u8 = null,
    child: ?*Plan = null,
    radix: u8 = 0,
    bits: ?i64 = null,
    closure: ?*Closure = null,
    /// Resolved field index (for get_field / set_field / get_index2 / set_index2).
    field_idx: ?u8 = null,
    /// Resolved sub-record prefix (for get_field returning a nested sub-ref).
    sub_prefix: []const u8 = "",
    /// True if an array read/write at this pc is proven in-bounds (1 <= idx <= len).
    in_bounds: bool = false,
    /// Bitmask of ArraySites pre-sized and filled by this for_prep loop.
    fill_sites: u32 = 0,
    /// For get_index2 / set_index2: step 1 target kind and step 2 field/key.
    step1_is_array: bool = false,
    step1_in_bounds: bool = false,
    step1_sites: u32 = 0,
    step1_nullable: bool = false,
    /// For set_index storing a RecordSite into a record_array.
    store_record_site: ?u8 = null,
    /// For set_field attaching a nested RecordSite into a parent RecordSite.
    attach_child_site: ?u8 = null,
    /// For get_upval: frame offset in capturing frame.
    upval_slot: i32 = 0,
};

pub const Context = struct {
    mem: std.mem.Allocator,
    budget: cfg.Budget,
    frame: i32 = 0,
    sites: [max_sites]Site = undefined,
    site_count: u8 = 0,
    shapes: [max_shapes]Shape = undefined,
    shape_count: u8 = 0,
    bodies: usize = 0,
    ops: usize = 0,
    loops: usize = 0,
    /// Set true if any closed-shape record or record array was actually discovered.
    has_records: bool = false,

    pub fn reserve(self: *Context, bytes: usize) Error!i32 {
        const aligned = (bytes + 15) & ~@as(usize, 15);
        if (aligned > 131072 or @as(usize, @intCast(self.frame)) + aligned > 131072) return error.Outside;
        self.frame += @intCast(aligned);
        return -self.frame;
    }

    pub fn newShape(self: *Context) Error!u8 {
        if (self.shape_count >= max_shapes) return error.Outside;
        const id = self.shape_count;
        self.shape_count += 1;
        self.shapes[id] = .{ .parent = id };
        return id;
    }

    pub fn findShape(self: *const Context, id: u8) u8 {
        var cur = id;
        while (self.shapes[cur].parent != cur) {
            cur = self.shapes[cur].parent;
        }
        return cur;
    }

    pub fn unifyShapes(self: *Context, a_in: u8, b_in: u8, changed: *bool) Error!u8 {
        const a = self.findShape(a_in);
        const b = self.findShape(b_in);
        if (a == b) return a;
        // Merge b's fields and sub-records into a.
        const sb = self.shapes[b];
        for (sb.layout.fields[0..sb.layout.field_count]) |fb| {
            const idx = try self.shapes[a].addField(fb.name);
            var fa = &self.shapes[a].layout.fields[idx];
            fa.mask |= fb.mask;
            _ = fa.mergeExact(fb.exact_state, fb.exact_val);
            _ = fa.mergeLower(fb.lower_set, fb.lower_val);
            _ = fa.mergeOrigin(fb.origin_state, fb.origin_plan, fb.origin_rep);
            fa.hot_reads = fa.hot_reads or fb.hot_reads;
            fa.random_access = fa.random_access or fb.random_access;
            fa.post_init_access = fa.post_init_access or fb.post_init_access;
        }
        for (sb.subs[0..sb.sub_count]) |sub| {
            try self.shapes[a].addSub(sub.key, sub.prefix);
        }
        self.shapes[b].parent = a;
        // Remap any sites pointing directly to b.
        for (self.sites[0..self.site_count]) |*s| {
            if (s.shape == b) s.shape = a;
        }
        changed.* = true;
        return a;
    }

    pub fn unifiedShapeForSites(self: *Context, mask: u32, changed: *bool) Error!u8 {
        var bits = mask;
        var root: ?u8 = null;
        while (bits != 0) : (bits &= bits - 1) {
            const s_idx: u8 = @intCast(@ctz(bits));
            const sh = self.findShape(self.sites[s_idx].shape);
            if (root) |r| {
                root = try self.unifyShapes(r, sh, changed);
            } else {
                root = sh;
            }
        }
        return root orelse return error.Outside;
    }

    pub fn joinKey(self: *Context, prefix: []const u8, key: []const u8) Error![]const u8 {
        if (prefix.len == 0) return key;
        const out = try self.mem.alloc(u8, prefix.len + key.len);
        @memcpy(out[0..prefix.len], prefix);
        @memcpy(out[prefix.len..], key);
        return out;
    }
};

pub const Plan = struct {
    graph: cfg.Graph,
    values: []Fact,
    info: []Info,
    /// Base offset in frame for this plan's bytecode registers (16 bytes each).
    base: i32,
    results: [8]Fact = @splat(.{}),
    arity: ?usize = null,
    min_arity: ?usize = null,
    captures: []const Capture = &.{},
    parent: ?*Plan = null,
    repeated: bool = false,
    running: bool = false,
    wanted: u16 = 0,
    call_pc: u32 = 0,
    prints: bool = false,

    pub fn reg(self: *const Plan, r: u16) i32 {
        return self.base + 16 * @as(i32, r);
    }

    pub fn build(ctx: *Context, p: *const bc.Proto, root: bool) Error!*Plan {
        if (!root) try ctx.budget.clone(p.code.len);
        const self = try ctx.mem.create(Plan);
        const graph = try cfg.Graph.init(ctx.mem, p, &ctx.budget);
        self.* = .{
            .graph = graph,
            .values = try ctx.mem.alloc(Fact, graph.count + 1),
            .info = try ctx.mem.alloc(Info, p.code.len),
            .base = try ctx.reserve(@as(usize, p.num_registers) * 16),
        };
        @memset(self.values, .{});
        @memset(self.info, .{});
        ctx.bodies += 1;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            ctx.ops += 1;
            self.info[pc].line = p.spans[pc].line;
            if (ins.op == .for_prep or ins.op == .loop) ctx.loops += 1;
            if (ins.op == .new_table) {
                if (ctx.site_count >= max_sites) return error.Outside;
                const s_idx = ctx.site_count;
                ctx.site_count += 1;
                const sh = try ctx.newShape();
                self.info[pc].site = s_idx;
                ctx.sites[s_idx] = .{
                    .owner = self,
                    .pc = @intCast(pc),
                    .shape = sh,
                    .in_loop = graph.nodes[pc].owner != null or !root,
                };
            }
        }
        return self;
    }

    /// Refine a fact along a conditional branch edge (non-nil narrowing).
    fn refineEdge(self: *const Plan, edge: cfg.Input, dest: usize, base_fact: Fact) Fact {
        const g = self.graph;
        const pred_ins = g.p.code[edge.pred];
        const pred_n = g.nodes[edge.pred];
        const branch = bc.condBranchOf(pred_ins, edge.pred) orelse return base_fact;
        if (branch.target == edge.pred + 1) return base_fact;
        const taken = dest == branch.target;
        const tested_true = (taken == branch.on_true);
        const target_rep = g.reps[edge.id];

        switch (branch.cond) {
            .truthy => {
                if (g.reps[pred_n.a] == target_rep and tested_true) {
                    var f = base_fact;
                    f.mask &= ~nil;
                    return f;
                }
            },
            .not_nil => {
                if (g.reps[pred_n.a] == target_rep) {
                    var f = base_fact;
                    if (tested_true) {
                        f.mask &= ~nil;
                    } else {
                        f = .{ .mask = nil };
                    }
                    return f;
                }
            },
            .compare => {
                const cmp = bc.cmpBranchOf(pred_ins.op) orelse return base_fact;
                if (cmp.rel == .eq) {
                    const k = bc.cmpConstant(pred_ins, g.p);
                    if (k) |kv| {
                        if (kv.isNil() and g.reps[pred_n.b] == target_rep) {
                            var f = base_fact;
                            if (tested_true) {
                                f = .{ .mask = nil };
                            } else {
                                f.mask &= ~nil;
                            }
                            return f;
                        }
                    } else {
                        const b_nil = self.values[pred_n.b].mask == nil and self.values[pred_n.b].obj == .none;
                        const c_nil = self.values[pred_n.c].mask == nil and self.values[pred_n.c].obj == .none;
                        if (c_nil and g.reps[pred_n.b] == target_rep) {
                            var f = base_fact;
                            if (tested_true) f = .{ .mask = nil } else f.mask &= ~nil;
                            return f;
                        }
                        if (b_nil and g.reps[pred_n.c] == target_rep) {
                            var f = base_fact;
                            if (tested_true) f = .{ .mask = nil } else f.mask &= ~nil;
                            return f;
                        }
                    }
                } else if (base_fact.mask == int and g.reps[pred_n.b] == target_rep) {
                    if (bc.cmpConstant(pred_ins, g.p)) |kv| {
                        if (kv.isInt()) {
                            const k_int = kv.asInt();
                            var lb: i64 = -1;
                            switch (cmp.rel) {
                                .lt => if (!tested_true and k_int >= 0) {
                                    lb = k_int;
                                },
                                .le => if (!tested_true and k_int >= -1 and k_int < std.math.maxInt(i64)) {
                                    lb = k_int + 1;
                                },
                                .ge => if (tested_true and k_int >= 0) {
                                    lb = k_int;
                                },
                                .gt => if (tested_true and k_int >= -1 and k_int < std.math.maxInt(i64)) {
                                    lb = k_int + 1;
                                },
                                .eq => {},
                            }
                            if (lb > base_fact.lower) {
                                var f = base_fact;
                                f.lower = lb;
                                return f;
                            }
                        }
                    }
                }
            },
        }
        return base_fact;
    }

    pub fn solve(self: *Plan, ctx: *Context, root: bool) Error!void {
        const p = self.graph.p;
        if (self.running) return error.Outside;
        self.running = true;
        defer self.running = false;
        var changed = true;
        while (changed) {
            changed = false;
            try ctx.budget.charge(p.code.len);
            for (p.code, 0..) |_, pc| {
                if (!p.dom.reachable(@intCast(pc))) continue;
                const n = self.graph.nodes[pc];
                if (n.leader) {
                    for (n.args) |arg| {
                        for (arg.inputs) |edge| {
                            const src = self.values[edge.id];
                            if (src.bottom()) continue;
                            const refined = self.refineEdge(edge, pc, src);
                            if (try self.values[arg.id].merge(refined)) changed = true;
                        }
                    }
                }
                const out = try self.infer(ctx, @intCast(pc), root, &changed);
                if (n.out != 0 and p.code[pc].op != .call and p.code[pc].op != .move) {
                    if (try self.values[n.out].merge(out)) changed = true;
                }
            }
        }
    }

    fn resolveKey(self: *const Plan, p: *const bc.Proto, ins: bc.Instr, key_id: Id, is_const_field: bool) ?[]const u8 {
        if (is_const_field) {
            const idx = if (ins.op == .get_field) ins.c else ins.b;
            return num.bytes(p.constants[idx]);
        }
        const kf = self.values[key_id];
        if (kf.special == .literal) return kf.text;
        return null;
    }

    fn accessField(
        self: *Plan,
        ctx: *Context,
        pc: u32,
        obj: Fact,
        key: []const u8,
        write: bool,
        val: Fact,
        val_id: Id,
        is_random_loop: bool,
        changed: *bool,
    ) Error!Fact {
        const info = &self.info[pc];
        // Special math constants / floor.
        if (!write and obj.special == .math) {
            if (std.mem.eql(u8, key, "floor")) return .{ .special = .floor };
            if (std.mem.eql(u8, key, "abs")) return .{ .special = .abs };
            if (std.mem.eql(u8, key, "sqrt")) return .{ .special = .sqrt };
            const Value = @import("../../src/value.zig").Value;
            const constants = [_]struct { field: []const u8, value: Value }{
                .{ .field = "pi", .value = Value.float(std.math.pi) },
                .{ .field = "huge", .value = Value.float(std.math.inf(f64)) },
                .{ .field = "maxinteger", .value = Value.int(std.math.maxInt(i64)) },
                .{ .field = "mininteger", .value = Value.int(std.math.minInt(i64)) },
            };
            for (constants) |entry| if (std.mem.eql(u8, key, entry.field)) {
                const v = entry.value;
                info.bits = if (v.isInt()) v.asInt() else @bitCast(v.asFloat());
                return if (v.isInt())
                    .{ .mask = int, .exact = v.asInt(), .lower = if (v.asInt() >= 0) v.asInt() else -1 }
                else
                    .{ .mask = float, .ordered = !std.math.isNan(v.asFloat()) };
            };
            return error.Outside;
        }

        // Indexing a known nil value: valid at compile time, faults at runtime with exact VM message!
        if (obj.obj == .none and obj.mask == nil and obj.special == .none) {
            return .{ .mask = nil };
        }
        // Indexing a known scalar non-table value (number/bool): faults at runtime with exact VM message!
        if (obj.obj == .none and obj.special == .none and obj.isScalar()) {
            return .{ .mask = nil };
        }

        if (obj.obj != .record and obj.obj != .row_ref) return error.Outside;
        if (obj.sites == 0) return error.Outside;

        // Upgrade unknown sites to .record when accessed via field ops.
        var bits = obj.sites;
        while (bits != 0) : (bits &= bits - 1) {
            const s_idx: u8 = @intCast(@ctz(bits));
            const s = &ctx.sites[s_idx];
            if (obj.obj == .record) {
                if (s.kind == .unknown) {
                    s.kind = .record;
                    changed.* = true;
                } else if (s.kind != .record) return error.Outside;
            } else {
                if (s.kind != .record_array) return error.Outside;
            }
        }
        ctx.has_records = true;

        const shape_id = try ctx.unifiedShapeForSites(obj.sites, changed);
        const full_key = try ctx.joinKey(obj.prefix, key);

        if (write) {
            // Nested closed-shape record attachment: parent.sub = child_record!
            if (val.obj == .record) {
                if (@popCount(val.sites) != 1 or @popCount(obj.sites) != 1) return error.Outside;
                if (obj.obj != .record) return error.Outside; // attaching nested record directly to row_ref not needed yet
                const child_idx: u8 = @intCast(@ctz(val.sites));
                const parent_idx: u8 = @intCast(@ctz(obj.sites));
                if (child_idx == parent_idx) return error.Outside; // cyclic!
                const child = &ctx.sites[child_idx];
                const parent = &ctx.sites[parent_idx];
                if (parent.nested_depth >= 2) return error.Outside; // shallow nesting max depth 3
                if (child.stored_array != null) return error.Outside;
                if (child.nested_parent != null and child.nested_parent.? != parent_idx) return error.Outside;
                if (child.kind == .unknown) child.kind = .record;
                if (child.kind != .record) return error.Outside;
                const sub_prefix = try ctx.joinKey(full_key, ".");
                try ctx.shapes[shape_id].addSub(full_key, sub_prefix);
                child.nested_parent = parent_idx;
                child.nested_prefix = sub_prefix;
                child.nested_depth = parent.nested_depth + 1;
                info.attach_child_site = child_idx;

                // Flatten all fields of child's shape into parent's shape under sub_prefix!
                const child_sh_id = ctx.findShape(child.shape);
                const child_sh = &ctx.shapes[child_sh_id];
                for (child_sh.layout.fields[0..child_sh.layout.field_count]) |cf| {
                    const flat_name = try ctx.joinKey(sub_prefix, cf.name);
                    const f_idx = try ctx.shapes[shape_id].addField(flat_name);
                    const pf = &ctx.shapes[shape_id].layout.fields[f_idx];
                    const combined = pf.mask | cf.mask;
                    if (pf.mask != combined) {
                        pf.mask = combined;
                        changed.* = true;
                    }
                    const cf_idx = child_sh.findField(cf.name).?;
                    if (child_sh.layout.fields[cf_idx].mask != combined) {
                        child_sh.layout.fields[cf_idx].mask = combined;
                        changed.* = true;
                    }
                    if (pf.mergeExact(cf.exact_state, cf.exact_val)) changed.* = true;
                    if (child_sh.layout.fields[cf_idx].mergeExact(pf.exact_state, pf.exact_val)) changed.* = true;
                    if (pf.mergeLower(cf.lower_set, cf.lower_val)) changed.* = true;
                    if (child_sh.layout.fields[cf_idx].mergeLower(pf.lower_set, pf.lower_val)) changed.* = true;
                    if (pf.mergeOrigin(cf.origin_state, cf.origin_plan, cf.origin_rep)) changed.* = true;
                    if (child_sh.layout.fields[cf_idx].mergeOrigin(pf.origin_state, pf.origin_plan, pf.origin_rep)) changed.* = true;
                    // Propagate unconditional init bits from child to parent!
                    if (child.init_written & (@as(u32, 1) << @intCast(child_sh.findField(cf.name).?)) != 0) {
                        parent.init_written |= (@as(u32, 1) << @intCast(f_idx));
                        if (pc < parent.init_pc[f_idx]) parent.init_pc[f_idx] = pc;
                    }
                }
                for (child_sh.subs[0..child_sh.sub_count]) |csub| {
                    const flat_sub_key = try ctx.joinKey(sub_prefix, csub.key);
                    const flat_sub_pre = try ctx.joinKey(sub_prefix, csub.prefix);
                    try ctx.shapes[shape_id].addSub(flat_sub_key, flat_sub_pre);
                }
                return .{};
            }

            if (!val.isScalar()) return error.Outside;
            const f_idx = try ctx.shapes[shape_id].addField(full_key);
            info.field_idx = f_idx;
            const field = &ctx.shapes[shape_id].layout.fields[f_idx];
            if ((field.mask | val.mask) != field.mask) {
                field.mask |= val.mask;
                changed.* = true;
            }
            const w_st: lay.ExactState = if (val.mask == int and val.exact != null) .exact else .varied;
            if (field.mergeExact(w_st, val.exact orelse 0)) changed.* = true;
            const w_lo: i64 = if (val.mask == int) val.minimum() else -1;
            if (field.mergeLower(true, w_lo)) changed.* = true;
            if (val_id != 0 and obj.obj == .record) {
                if (field.mergeOrigin(.exact, @ptrCast(self), self.graph.reps[val_id])) changed.* = true;
            } else {
                if (field.mergeOrigin(.varied, null, 0)) changed.* = true;
            }
            if (obj.obj == .row_ref) {
                field.post_init_access = true;
                if (is_random_loop) field.random_access = true;
            } else if (@popCount(obj.sites) == 1) {
                const s_idx: u8 = @intCast(@ctz(obj.sites));
                const s = &ctx.sites[s_idx];
                // If this write is in the same block as new_table and non-nil, record unconditional init.
                if (s.owner == self and (val.mask & nil) == 0 and self.graph.p.dom.dominates(s.pc, pc) and
                    self.graph.nodes[pc].owner == self.graph.nodes[s.pc].owner and !self.graph.nodes[pc].leader)
                {
                    // Check no branch between s.pc and pc (same basic block!).
                    var same_block = true;
                    for (s.pc + 1..pc + 1) |k| {
                        if (self.graph.nodes[k].leader) {
                            same_block = false;
                            break;
                        }
                    }
                    if (same_block) {
                        s.init_written |= (@as(u32, 1) << @intCast(f_idx));
                        if (pc < s.init_pc[f_idx]) s.init_pc[f_idx] = pc;
                    }
                }
            }
            return .{};
        } else {
            // Read field! Check if full_key names a nested sub-record first.
            if (ctx.shapes[shape_id].findSub(full_key)) |sub_prefix| {
                info.sub_prefix = sub_prefix;
                return .{
                    .mask = obj.mask & nil,
                    .obj = obj.obj,
                    .sites = obj.sites,
                    .prefix = sub_prefix,
                };
            }
            if (ctx.shapes[shape_id].findField(full_key)) |f_idx| {
                info.field_idx = f_idx;
                const field = &ctx.shapes[shape_id].layout.fields[f_idx];
                if (obj.obj == .row_ref) {
                    field.post_init_access = true;
                    if (is_random_loop) field.random_access = true;
                }
                // During fixpoint solving, be conservative with nil unless proven always_written later.
                // Wait: if every contributing site has already written this field unconditionally,
                // keep the exact non-nil mask so arithmetic/loops specialize cleanly!
                var m = field.mask;
                if (m == 0) m = nil;
                const aw = self.fieldAlwaysWritten(ctx, pc, obj, shape_id, f_idx);
                if (!aw) {
                    m |= nil;
                }
                if (aw and m == int and field.exact_state == .exact) {
                    return .{
                        .mask = m,
                        .exact = field.exact_val,
                        .lower = if (field.exact_val >= 0) field.exact_val else -1,
                    };
                }
                if (aw and m == int and field.lower_set and field.lower_val >= 0) {
                    return .{ .mask = m, .lower = field.lower_val };
                }
                return .{ .mask = m };
            }
            // Field not yet written on this shape: returns nil (may converge if written later).
            return .{ .mask = nil };
        }
    }

    fn fieldAlwaysWritten(self: *const Plan, ctx: *Context, pc: u32, obj: Fact, shape_id: u8, f_idx: u8) bool {
        const f = ctx.shapes[shape_id].layout.fields[f_idx];
        if ((f.mask & nil) != 0) return false;
        const bit: u32 = @as(u32, 1) << @intCast(f_idx);
        if (obj.obj == .record) {
            var bits = obj.sites;
            while (bits != 0) : (bits &= bits - 1) {
                const s_idx: u8 = @intCast(@ctz(bits));
                const s = &ctx.sites[s_idx];
                if ((s.init_written & bit) == 0) {
                    s.read_uninit |= bit;
                    return false;
                }
                if (s.owner == self and (pc <= s.init_pc[f_idx] or !self.graph.p.dom.dominates(s.init_pc[f_idx], pc))) {
                    s.read_uninit |= bit;
                    return false;
                }
            }
            return true;
        }
        var found_any = false;
        for (ctx.sites[0..ctx.site_count]) |s| {
            if (s.kind == .record and s.stored_array != null) {
                if (ctx.findShape(s.shape) == shape_id) {
                    found_any = true;
                    if ((s.init_written & bit) == 0 or (s.read_uninit & bit) != 0) return false;
                }
            }
        }
        return found_any;
    }

    fn isRandomIndex(self: *const Plan, pc: u32, idx_id: Id) bool {
        const g = self.graph;
        const loop_head = g.nodes[pc].owner orelse return false;
        if (g.p.code[loop_head].op != .for_prep) return true;
        const iv_id = g.nodes[loop_head].out;
        const back = cfg.jumpTarget(g.p.code[loop_head], loop_head);
        const loop_iv = g.nodes[back].out;
        const rep = g.reps[idx_id];
        if (rep == g.reps[iv_id] or rep == g.reps[loop_iv]) return false;
        // Also allow simple header phi of iv.
        for (g.nodes[loop_head + 1].args) |arg| {
            if (g.reps[arg.id] == rep) {
                for (arg.inputs) |edge| {
                    if (g.reps[edge.id] == g.reps[iv_id] or g.reps[edge.id] == g.reps[loop_iv]) return false;
                }
            }
        }
        return true;
    }

    fn infer(self: *Plan, ctx: *Context, pc: u32, root: bool, changed: *bool) Error!Fact {
        const p = self.graph.p;
        const i = p.code[pc];
        const n = self.graph.nodes[pc];
        const info = &self.info[pc];
        const a = self.values[n.a];
        const b = self.values[n.b];
        const c = self.values[n.c];

        switch (i.op) {
            .ret, .halt => {
                if (root) {
                    if (i.b != 0) return error.Outside;
                } else {
                    if (n.tail.len > self.results.len) return error.Outside;
                    const prev_max = self.arity orelse 0;
                    const next_max = @max(prev_max, n.tail.len);
                    const next_min = if (self.min_arity) |m| @min(m, n.tail.len) else n.tail.len;
                    self.arity = next_max;
                    self.min_arity = next_min;
                    for (n.tail, 0..) |id, k| {
                        const f = self.values[id];
                        if (f.bottom() or f.special == .closure) return error.Outside;
                        if (try self.results[k].merge(f)) changed.* = true;
                    }
                    for (next_min..next_max) |k| {
                        if (try self.results[k].merge(.{ .mask = nil })) changed.* = true;
                    }
                }
                return .{};
            },
            .get_global => {
                const key = num.bytes(p.constants[i.b]) orelse return error.Outside;
                inline for (.{ "arg", "print", "tonumber", "math" }) |name| {
                    if (std.mem.eql(u8, key, name)) return .{ .special = @field(Special, name) };
                }
                return error.Outside;
            },
            .closure => return self.inferClosure(ctx, pc),
            .get_upval => {
                const cap = self.captures[i.b];
                info.upval_slot = cap.slot;
                return cap.owner.values[cap.id];
            },
            .set_upval => return error.Outside, // Reject mutating captured upvalues
            .close_upvalues, .loop, .jmp => return .{},
            .load_const => return Fact.constant(num.known(p.constants[i.b], i.b), p),
            .load_int => return .{ .mask = int, .exact = i.aux, .lower = if (i.aux >= 0) i.aux else -1 },
            .load_nil => return .{ .mask = nil },
            .load_bool => return .{ .mask = boolean },
            .not => return .{ .mask = boolean },
            .move => return b,
            .for_prep => {
                if (!a.isScalar() or !b.isScalar() or !c.isScalar()) return error.Outside;
                const mask: u8 = if (a.mask == int and c.mask == int) int else if (a.mask == float or c.mask == float) float else number;
                const lower: i64 = if (a.minimum() >= 0 and c.exact != null and c.exact.? > 0) a.minimum() else -1;
                return .{ .mask = mask, .lower = lower, .ordered = true };
            },
            .for_loop => return a,
            .new_table => {
                const s_idx = info.site.?;
                const obj_kind: ObjKind = switch (ctx.sites[s_idx].kind) {
                    .record_array => .record_array,
                    .prim_array => .prim_array,
                    else => .record,
                };
                return .{ .obj = obj_kind, .sites = @as(u32, 1) << @intCast(s_idx) };
            },

            .get_field => {
                const key = num.bytes(p.constants[i.c]) orelse return error.Outside;
                return self.accessField(ctx, pc, b, key, false, .{}, 0, false, changed);
            },
            .set_field => {
                const key = num.bytes(p.constants[i.b]) orelse return error.Outside;
                return self.accessField(ctx, pc, a, key, true, c, n.c, false, changed);
            },

            .get_index => {
                if (b.special == .arg) {
                    return .{ .special = .argv, .exact = c.exact orelse return error.Outside };
                }
                if (c.special == .literal) {
                    return self.accessField(ctx, pc, b, c.text, false, .{}, 0, false, changed);
                }
                // Numeric index into array (record_array or prim_array).
                if (b.obj == .none and b.isScalar()) {
                    // Indexing nil/number/bool faults at runtime.
                    return .{ .mask = nil };
                }
                if (b.obj != .record_array and b.obj != .prim_array and b.obj != .record) return error.Outside;
                if (!c.isScalar()) return error.Outside;
                // If an unknown new_table is numerically indexed before any write, treat as prim_array.
                if (b.obj == .record) {
                    var bits = b.sites;
                    while (bits != 0) : (bits &= bits - 1) {
                        const s = &ctx.sites[@ctz(bits)];
                        if (s.kind != .unknown and s.kind != .prim_array and s.kind != .record_array) return error.Outside;
                    }
                    // Check if all sites are already record_array or prim_array.
                    var has_ra = false;
                    var has_pa = false;
                    bits = b.sites;
                    while (bits != 0) : (bits &= bits - 1) {
                        const s = &ctx.sites[@ctz(bits)];
                        if (s.kind == .record_array) has_ra = true;
                        if (s.kind == .prim_array) has_pa = true;
                    }
                    if (has_ra and has_pa) return error.Outside;
                    if (has_ra) {
                        return .{ .obj = .row_ref, .sites = b.sites, .mask = nil };
                    }
                }
                if (b.obj == .record_array) {
                    _ = try ctx.unifiedShapeForSites(b.sites, changed);
                    return .{ .obj = .row_ref, .sites = b.sites, .mask = nil };
                }
                // prim_array read
                var elem: u8 = nil;
                var bits = b.sites;
                while (bits != 0) : (bits &= bits - 1) {
                    elem |= ctx.sites[@ctz(bits)].elem_mask;
                }
                return .{ .mask = elem };
            },

            .set_index => {
                if (b.special == .literal) {
                    return self.accessField(ctx, pc, a, b.text, true, c, n.c, false, changed);
                }
                if (a.obj == .none and a.isScalar()) return .{}; // faults at runtime
                if (a.sites == 0) return error.Outside;
                if (!b.isScalar()) return error.Outside;

                if (c.obj == .record) {
                    // Storing a closed-shape record (single site or merged phi of sites) into a record_array!
                    if (c.sites == 0) return error.Outside;
                    if (@popCount(a.sites) != 1 and a.obj != .record_array) return error.Outside;

                    // Upgrade target array sites from .unknown to .record_array.
                    var abits = a.sites;
                    var arr_first: u8 = 0;
                    var first_set = false;
                    while (abits != 0) : (abits &= abits - 1) {
                        const a_idx: u8 = @intCast(@ctz(abits));
                        if (!first_set) {
                            arr_first = a_idx;
                            first_set = true;
                        }
                        const as = &ctx.sites[a_idx];
                        if (as.kind == .unknown) {
                            as.kind = .record_array;
                            changed.* = true;
                        } else if (as.kind != .record_array) return error.Outside;
                    }
                    // Also fix the SSA fact of `a` if it started as `.record` from `new_table`!
                    if (a.obj == .record) {
                        self.retagSiteValues(a.sites, .record_array, changed);
                    }
                    const arr_shape = try ctx.unifiedShapeForSites(a.sites, changed);
                    var rbits = c.sites;
                    while (rbits != 0) : (rbits &= rbits - 1) {
                        const rec_idx: u8 = @intCast(@ctz(rbits));
                        const rec_site = &ctx.sites[rec_idx];
                        if (rec_site.kind == .unknown) rec_site.kind = .record;
                        if (rec_site.kind != .record) return error.Outside;
                        if (rec_site.nested_parent != null) return error.Outside;
                        // Check single-owner escape: record cannot be stored into two different arrays/stores!
                        if (rec_site.stored_array != null and (rec_site.stored_array.? != arr_first or rec_site.stored_pc != pc or rec_site.stored_owner != self)) {
                            return error.Outside;
                        }
                        // Reject storing an outer-scope record into an array inside a loop (shared identity!).
                        if (rec_site.owner == self and self.graph.nodes[pc].owner != null and self.graph.nodes[rec_site.pc].owner != self.graph.nodes[pc].owner) {
                            return error.Outside;
                        }
                        rec_site.stored_array = arr_first;
                        rec_site.stored_pc = pc;
                        rec_site.stored_owner = self;
                        _ = try ctx.unifyShapes(arr_shape, rec_site.shape, changed);
                    }
                    info.store_record_site = if (@popCount(c.sites) == 1) @intCast(@ctz(c.sites)) else null;
                    ctx.has_records = true;
                    return .{};
                }

                if (c.isScalar()) {
                    // Dense primitive array write!
                    var abits = a.sites;
                    while (abits != 0) : (abits &= abits - 1) {
                        const a_idx: u8 = @intCast(@ctz(abits));
                        const as = &ctx.sites[a_idx];
                        if (as.kind == .unknown) {
                            as.kind = .prim_array;
                            changed.* = true;
                        } else if (as.kind != .prim_array) return error.Outside;
                        const vm = c.mask & scalar;
                        if ((vm & ~as.elem_mask) != 0) {
                            as.elem_mask |= vm;
                            changed.* = true;
                        }
                    }
                    if (a.obj == .record) {
                        self.retagSiteValues(a.sites, .prim_array, changed);
                    }
                    return .{};
                }
                return error.Outside;
            },

            .get_index2 => {
                // a = b[c][aux]
                const aux_f = self.values[n.aux];
                const key2 = if (aux_f.special == .literal) aux_f.text else return error.Outside;
                // Case 1: b is record_array, c is numeric index, aux is string literal key -> rows[i].field
                if (b.obj == .record_array or (b.obj == .record and self.allRecordArrays(ctx, b.sites))) {
                    if (!c.isScalar()) return error.Outside;
                    _ = try ctx.unifiedShapeForSites(b.sites, changed);
                    info.step1_is_array = true;
                    info.step1_sites = b.sites;
                    info.step1_nullable = true;
                    const mid = Fact{ .obj = .row_ref, .sites = b.sites, .mask = nil };
                    const rand = self.isRandomIndex(pc, n.c);
                    return self.accessField(ctx, pc, mid, key2, false, .{}, 0, rand, changed);
                }
                // Case 2: b is record or row_ref, c is string literal key1, aux is string literal key2 -> rec.pos.x
                if (c.special == .literal) {
                    const mid = try self.accessField(ctx, pc, b, c.text, false, .{}, 0, false, changed);
                    info.step1_is_array = false;
                    info.sub_prefix = "";
                    info.field_idx = null;
                    return self.accessField(ctx, pc, mid, key2, false, .{}, 0, false, changed);
                }
                return error.Outside;
            },

            .set_index2 => {
                // a[b][c] = aux
                const aux_f = self.values[n.aux];
                const key2 = if (c.special == .literal) c.text else return error.Outside;
                if (a.obj == .record_array or (a.obj == .record and self.allRecordArrays(ctx, a.sites))) {
                    if (!b.isScalar()) return error.Outside;
                    _ = try ctx.unifiedShapeForSites(a.sites, changed);
                    info.step1_is_array = true;
                    info.step1_sites = a.sites;
                    info.step1_nullable = true;
                    const mid = Fact{ .obj = .row_ref, .sites = a.sites, .mask = nil };
                    const rand = self.isRandomIndex(pc, n.b);
                    return self.accessField(ctx, pc, mid, key2, true, aux_f, n.aux, rand, changed);
                }
                if (b.special == .literal) {
                    const mid = try self.accessField(ctx, pc, a, b.text, false, .{}, 0, false, changed);
                    info.step1_is_array = false;
                    info.sub_prefix = "";
                    info.field_idx = null;
                    return self.accessField(ctx, pc, mid, key2, true, aux_f, n.aux, false, changed);
                }
                return error.Outside;
            },

            .set_list => {
                // Array literal `{1, 2, 3}` or `{{a=1}, {a=2}}`
                if (@popCount(c.sites) != 1 or i.aux < 1) return error.Outside;
                const s_idx: u8 = @intCast(@ctz(c.sites));
                const s = &ctx.sites[s_idx];
                var any_rec = false;
                var any_scalar = false;
                for (n.tail) |id| {
                    const vf = self.values[id];
                    if (vf.obj == .record) any_rec = true else if (vf.isScalar()) any_scalar = true else return error.Outside;
                }
                if (any_rec and any_scalar) return error.Outside;
                if (any_rec) {
                    if (s.kind == .unknown) {
                        s.kind = .record_array;
                        changed.* = true;
                    } else if (s.kind != .record_array) return error.Outside;
                    self.retagSiteValues(c.sites, .record_array, changed);
                    for (n.tail) |id| {
                        const vf = self.values[id];
                        if (@popCount(vf.sites) != 1) return error.Outside;
                        const r_idx: u8 = @intCast(@ctz(vf.sites));
                        const rs = &ctx.sites[r_idx];
                        if (rs.kind == .unknown) rs.kind = .record;
                        rs.stored_array = s_idx;
                        rs.stored_pc = pc;
                        rs.stored_owner = self;
                        _ = try ctx.unifyShapes(s.shape, rs.shape, changed);
                    }
                    ctx.has_records = true;
                } else {
                    if (s.kind == .unknown) {
                        s.kind = .prim_array;
                        changed.* = true;
                    } else if (s.kind != .prim_array) return error.Outside;
                    self.retagSiteValues(c.sites, .prim_array, changed);
                    for (n.tail) |id| {
                        const vm = self.values[id].mask & scalar;
                        if ((vm & ~s.elem_mask) != 0) {
                            s.elem_mask |= vm;
                            changed.* = true;
                        }
                    }
                }
                return .{};
            },

            .len => {
                if (b.obj == .record_array or b.obj == .prim_array or b.obj == .record or b.obj == .row_ref) {
                    return .{ .mask = int, .lower = 0 };
                }
                if (b.obj == .none and b.isScalar()) return .{ .mask = int, .lower = 0 }; // faults at runtime
                return error.Outside;
            },

            .call => return self.inferCall(ctx, pc, changed),

            .neg => {
                if (!b.isScalar()) return error.Outside;
                return .{ .mask = b.mask & number, .exact = if (b.exact) |k| -%k else null, .ordered = b.nonNan() };
            },

            .bnot => {
                if (!b.isScalar()) return error.Outside;
                return .{ .mask = int };
            },

            .lt, .le, .gt, .ge => {
                if (!b.isScalar() or !c.isScalar()) return error.Outside;
                return .{ .mask = boolean };
            },

            else => {
                if (bc.condBranchOf(i, pc)) |br| {
                    if (br.cond == .compare) {
                        const cmp = bc.cmpBranchOf(i.op).?;
                        const k = bc.cmpConstant(i, p);
                        if (cmp.rel == .eq) {
                            try checkEqOperands(b, if (k == null) c else null, k);
                        } else {
                            if (!b.isScalar()) return error.Outside;
                            if (k == null and !c.isScalar()) return error.Outside;
                        }
                    }
                    return .{};
                }
                if (bc.eqFormOf(i.op) != null) {
                    const k = bc.eqConstant(i, p);
                    try checkEqOperands(b, if (k == null) c else null, k);
                    return .{ .mask = boolean };
                }
                const form = bc.arithFormOf(i.op) orelse return error.Outside;
                const lhs = if (form.shape == .kr) try Fact.constant(num.known(p.constants[i.c], i.c), p) else b;
                const rhs = if (form.shape == .rk) try Fact.constant(num.known(p.constants[i.c], i.c), p) else if (form.shape == .kr) b else c;
                if (!lhs.isScalar() or !rhs.isScalar()) return error.Outside;
                switch (form.base) {
                    .band, .bor, .bxor, .shl, .shr, .sar => {
                        const lo: i64 = if (form.base == .band and ((lhs.exact != null and lhs.exact.? >= 0) or (rhs.exact != null and rhs.exact.? >= 0))) 0 else -1;
                        return .{ .mask = int, .lower = lo };
                    },
                    .add, .sub, .mul, .idiv, .mod => {
                        const integral = lhs.mask & rhs.mask & int;
                        const floating = (lhs.mask | rhs.mask) & float;
                        const lo: i64 = if (form.base == .mod and rhs.exact != null and rhs.exact.? > 0 and integral != 0 and floating == 0) 0 else -1;
                        return .{ .mask = integral | floating, .lower = lo, .ordered = lhs.nonNan() and rhs.nonNan() };
                    },
                    .div => return .{ .mask = float, .ordered = false },
                    else => return error.Outside,
                }
            },
        }
    }

    fn checkEqOperands(lhs: Fact, rhs_opt: ?Fact, k: ?@import("../../src/value.zig").Value) Error!void {
        if (k) |kv| {
            // Comparing object against constant nil/bool/num/str is allowed (never reveals table identity!).
            _ = kv;
            return;
        }
        const rhs = rhs_opt.?;
        // FORBID comparing two table/record/array/row_ref objects with each other (observable identity)!
        if (lhs.obj != .none and rhs.obj != .none) return error.Outside;
        if (lhs.special == .closure or rhs.special == .closure) return error.Outside;
    }

    fn allRecordArrays(self: *const Plan, ctx: *const Context, sites: u32) bool {
        _ = self;
        if (sites == 0) return false;
        var bits = sites;
        while (bits != 0) : (bits &= bits - 1) {
            if (ctx.sites[@ctz(bits)].kind != .record_array) return false;
        }
        return true;
    }

    fn retagSiteValues(self: *Plan, sites: u32, new_kind: ObjKind, changed: *bool) void {
        for (self.values) |*v| {
            if (v.obj == .record and (v.sites & sites) != 0) {
                v.obj = new_kind;
                changed.* = true;
            }
        }
        for (self.info) |inf| {
            if (inf.child) |child| child.retagSiteValues(sites, new_kind, changed);
        }
    }

    fn inferClosure(self: *Plan, ctx: *Context, pc: u32) Error!Fact {
        const p = self.graph.p;
        const i = p.code[pc];
        const n = self.graph.nodes[pc];
        const info = &self.info[pc];
        if (info.closure) |cl| return .{ .special = .closure, .closure = cl };
        const target = p.protos[i.b];
        const caps = try ctx.mem.alloc(Capture, target.upvalues.len);
        for (target.upvalues, caps, 0..) |uv, *cap, k| {
            if (uv.in_stack) {
                const id = n.tail[k];
                const f = self.values[id];
                // Reject capturing mutable record/array that changes or closure recursion.
                if (f.bottom()) return error.Outside;
                cap.* = .{ .owner = self, .id = id, .slot = self.reg(uv.index) };
            } else {
                cap.* = self.captures[uv.index];
            }
        }
        const cl = try ctx.mem.create(Closure);
        cl.* = .{ .target = target, .captures = caps };
        info.closure = cl;
        return .{ .special = .closure, .closure = cl };
    }

    fn inferCall(self: *Plan, ctx: *Context, pc: u32, changed: *bool) Error!Fact {
        const p = self.graph.p;
        const i = p.code[pc];
        const n = self.graph.nodes[pc];
        const info = &self.info[pc];
        const f = self.values[n.a];
        try ctx.budget.charge(n.tail.len);

        if (f.special == .print) {
            if (i.c != 0) return error.Outside;
            // Reject printing tables/records/arrays/closures (observable identity address!).
            for (n.tail) |id| {
                const af = self.values[id];
                if (af.obj != .none or (af.special != .none and af.special != .literal and af.special != .argv)) return error.Outside;
            }
            self.prints = true;
            return .{};
        }

        if (f.special == .closure) {
            const cl = f.closure.?;
            const target = cl.target;
            if (target.num_params != n.tail.len or target.is_vararg) return error.Outside;
            var owner: ?*Plan = self;
            var depth: u32 = 0;
            while (owner) |o| : (owner = o.parent) {
                depth += 1;
                if (depth > 8 or o.graph.p == target) return error.Outside; // no recursion!
            }
            if (info.child == null) {
                const child = try Plan.build(ctx, target, false);
                child.parent = self;
                child.call_pc = pc;
                child.captures = cl.captures;
                child.repeated = self.repeated or n.owner != null;
                info.child = child;
            }
            const child = info.child.?;
            for (n.tail, 1..) |id, k| {
                const arg = self.values[id];
                if (arg.bottom()) return error.Outside;
                _ = try child.values[k].merge(arg);
            }
            try child.solve(ctx, false);
            self.prints = self.prints or child.prints;
            const arity = child.arity orelse return error.Outside;
            if (i.c == bc.all_results and arity != 1) return error.Outside;
            const wanted = if (i.c == bc.all_results) 1 else i.c;
            child.wanted = wanted;
            for (0..wanted) |k| {
                const res = if (k < arity) child.results[k] else Fact{ .mask = nil };
                if (try self.values[n.out + k].merge(res)) changed.* = true;
            }
            return .{};
        }

        if (n.tail.len == 0 or n.tail.len > 2 or (i.c > 1 and i.c != bc.all_results)) return error.Outside;
        const arg = self.values[n.tail[0]];
        if (f.special == .tonumber) {
            if (n.tail.len == 2) {
                const base = self.values[n.tail[1]];
                if (base.mask != nil) {
                    const k = base.exact orelse return error.Outside;
                    if (base.mask != int or k < 2 or k > 36) return error.Outside;
                    info.radix = @intCast(k);
                }
            }
            if (arg.special == .argv or arg.special == .literal) {
                const res = Fact{ .mask = if (info.radix == 0) number | nil else int | nil, .ordered = true };
                if (try self.values[n.out].merge(res)) changed.* = true;
                return .{};
            }
            if (info.radix == 0 and arg.isScalar() and (arg.mask & ~(number | nil)) == 0) {
                if (try self.values[n.out].merge(arg)) changed.* = true;
                return .{};
            }
        }
        if (f.special == .floor and n.tail.len == 1 and arg.isScalar()) {
            const res = Fact{
                .mask = if (arg.mask == int) int else number,
                .ordered = arg.nonNan(),
                .floored = true,
                .lower = arg.minimum(),
            };
            if (try self.values[n.out].merge(res)) changed.* = true;
            return .{};
        }
        if (f.special == .abs and n.tail.len == 1 and arg.isScalar()) {
            const res = Fact{ .mask = arg.mask & number, .ordered = arg.nonNan() };
            if (try self.values[n.out].merge(res)) changed.* = true;
            return .{};
        }
        if (f.special == .sqrt and n.tail.len == 1 and arg.isScalar()) {
            const res = Fact{ .mask = float };
            if (try self.values[n.out].merge(res)) changed.* = true;
            return .{};
        }
        return error.Outside;
    }

    /// Post-solve pass: validate escape/dense-prefix/bounds, mark fill loops,
    /// finalize layouts and allocate frame slots for descriptors & scalar-replaced records.
    pub fn finalize(self: *Plan, ctx: *Context) Error!void {
        if (!ctx.has_records) return error.Outside;

        // 1. Check RecordSites stored into arrays have no post-store uses, and in-loop arrays do not escape!
        try self.checkRecordEscapes(ctx);
        for (ctx.sites[0..ctx.site_count], 0..) |s, s_idx| {
            if ((s.kind == .record_array or s.kind == .prim_array) and s.in_loop) {
                const bit = @as(u32, 1) << @intCast(s_idx);
                const g = s.owner.graph;
                if (g.nodes[s.pc].owner) |lh| {
                    for ([_]usize{ lh, lh + 1 }) |phi_pc| {
                        if (phi_pc < g.nodes.len) {
                            for (g.nodes[phi_pc].args) |arg| {
                                if ((s.owner.values[arg.id].sites & bit) != 0) return error.Outside;
                            }
                        }
                    }
                }
                for (s.owner.results) |res| {
                    if ((res.sites & bit) != 0) return error.Outside;
                }
            }
        }

        // 2. Certify fill loops (for i = 1, limit do arr[i] = ... end) and in-bounds reads/writes.
        try self.certifyBounds(ctx);

        // 3. Finalize always_written bits on each Shape, then run Gate 4 layout planner.
        for (ctx.shapes[0..ctx.shape_count]) |*sh| {
            sh.all_init_mask = 0xffffffff;
            sh.has_contributors = false;
        }
        for (ctx.sites[0..ctx.site_count]) |s| {
            if (s.kind == .record) {
                const sh_id = ctx.findShape(s.shape);
                var sh = &ctx.shapes[sh_id];
                sh.has_contributors = true;
                sh.all_init_mask &= (s.init_written & ~s.read_uninit);
            }
        }
        for (ctx.shapes[0..ctx.shape_count], 0..) |*sh, sh_idx| {
            if (sh.parent != sh_idx) continue;
            for (sh.layout.fields[0..sh.layout.field_count], 0..) |*f, f_idx| {
                const bit: u32 = @as(u32, 1) << @intCast(f_idx);
                f.always_written = sh.has_contributors and ((sh.all_init_mask & bit) != 0) and ((f.mask & nil) == 0);
            }
            // Allow hot/cold split only if ALL record_arrays of this shape are pre_sized (never dynamic_grow).
            var allow_split = true;
            var has_arr = false;
            for (ctx.sites[0..ctx.site_count]) |s| {
                if (s.kind == .record_array and ctx.findShape(s.shape) == sh_idx) {
                    has_arr = true;
                    if (!s.pre_sized or s.dynamic_grow) allow_split = false;
                }
            }
            sh.layout.plan(has_arr and allow_split);
        }

        // 4. Allocate frame slots for ArrayDescs, optional 32 KiB stack scratch, and scalar-replaced RecordSites.
        var stack_used: usize = 0;
        for (ctx.sites[0..ctx.site_count]) |*s| {
            switch (s.kind) {
                .record_array, .prim_array => {
                    s.offset = try ctx.reserve(alloc.desc_size);
                    // Give up to 2 top-level pre-sized arrays a 32 KiB stack scratch buffer (within 64 KiB budget).
                    if (s.pre_sized and !s.in_loop and stack_used + alloc.stack_limit <= 65536) {
                        s.stack_off = try ctx.reserve(alloc.stack_limit);
                        stack_used += alloc.stack_limit;
                    }
                },
                .record => {
                    // Scalar-replaced record (whether short-lived, single struct, or staged before array store).
                    // If nested child of a single non-array parent, alias directly to parent's flattened field slots!
                    if (s.nested_parent == null) {
                        const sh = &ctx.shapes[ctx.findShape(s.shape)];
                        const count = @max(@as(usize, 1), sh.layout.field_count);
                        s.offset = try ctx.reserve(16 * count);
                        for (0..sh.layout.field_count) |f_idx| {
                            s.field_offsets[f_idx] = s.offset + @as(i32, @intCast(16 * f_idx));
                        }
                    }
                },
                .unknown => {
                    // Unused empty table `{}` — treat as empty prim_array.
                    s.kind = .prim_array;
                    s.offset = try ctx.reserve(alloc.desc_size);
                },
            }
        }
        // Alias nested child record slots directly to their parent's flattened slots!
        for (ctx.sites[0..ctx.site_count]) |*s| {
            if (s.kind == .record and s.nested_parent != null) {
                var root_p = s.nested_parent.?;
                var depth: u8 = 0;
                while (ctx.sites[root_p].nested_parent) |up| {
                    root_p = up;
                    depth += 1;
                    if (depth > 4) return error.Outside;
                }
                const parent = &ctx.sites[root_p];
                const parent_sh = &ctx.shapes[ctx.findShape(parent.shape)];
                const child_sh = &ctx.shapes[ctx.findShape(s.shape)];
                for (child_sh.layout.fields[0..child_sh.layout.field_count], 0..) |cf, cf_idx| {
                    const flat = try ctx.joinKey(s.nested_prefix, cf.name);
                    const pf_idx = parent_sh.findField(flat) orelse return error.Outside;
                    s.field_offsets[cf_idx] = parent.field_offsets[pf_idx];
                }
            }
        }
    }

    fn checkRecordEscapes(self: *Plan, ctx: *Context) Error!void {
        const p = self.graph.p;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (self.info[pc].child) |child| try child.checkRecordEscapes(ctx);
            const n = self.graph.nodes[pc];
            // Check no RecordSite stored into an array is used after its store!
            const reads_a = switch (ins.op) {
                .set_field, .set_index, .set_index2, .jmp_if_false, .jmp_if_true, .jmp_if_not_nil, .for_prep, .for_loop, .call => true,
                else => false,
            };
            const reads_b = switch (ins.op) {
                .move, .neg, .not, .bnot, .len, .get_field, .get_index, .get_index2, .set_index, .set_index2, .for_prep, .for_loop, .lt, .le, .gt, .ge => true,
                else => bc.arithFormOf(ins.op) != null or bc.cmpBranchOf(ins.op) != null or bc.eqFormOf(ins.op) != null,
            };
            const reads_c = switch (ins.op) {
                .set_field, .get_index, .get_index2, .set_index, .set_index2, .set_list, .for_prep, .for_loop, .lt, .le, .gt, .ge => true,
                else => blk: {
                    if (bc.arithFormOf(ins.op)) |af| break :blk af.shape == .rr;
                    if (bc.cmpBranchOf(ins.op)) |cf| break :blk cf.rhs == .reg;
                    if (bc.eqFormOf(ins.op)) |ef| break :blk ef.rhs == .reg;
                    break :blk false;
                },
            };
            const reads_aux = ins.op == .get_index2 or ins.op == .set_index2;
            const ids = [_]Id{
                if (reads_a) n.a else 0,
                if (reads_b) n.b else 0,
                if (reads_c) n.c else 0,
                if (reads_aux) n.aux else 0,
            };
            for (ids) |id| {
                if (id == 0) continue;
                try self.checkIdNotEscaped(ctx, pc, id);
            }
            for (n.tail) |id| {
                if (id == 0) continue;
                try self.checkIdNotEscaped(ctx, pc, id);
            }
        }
    }

    fn checkIdNotEscaped(self: *const Plan, ctx: *const Context, pc: usize, id: Id) Error!void {
        const p = self.graph.p;
        const f = self.values[id];
        if (f.obj == .record and f.sites != 0) {
            var bits = f.sites;
            while (bits != 0) : (bits &= bits - 1) {
                const s = &ctx.sites[@ctz(bits)];
                if (s.stored_array != null and s.stored_owner == self and pc != s.stored_pc and p.dom.dominates(s.stored_pc, @intCast(pc))) {
                    return error.Outside;
                }
            }
        }
    }

    fn certifyBounds(self: *Plan, ctx: *Context) Error!void {
        const p = self.graph.p;
        // Pass 1: identify simple `for i = 1, limit do arr[i] = ... end` fill loops!
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            if (self.info[pc].child) |child| try child.certifyBounds(ctx);
            if (ins.op != .for_prep) continue;
            const n = self.graph.nodes[pc];
            const init_f = self.values[n.a];
            const step_f = self.values[n.c];
            if (init_f.exact != 1 or step_f.exact != 1) continue;
            const back = cfg.jumpTarget(ins, pc);
            const iv_id = n.out;
            // Check no break/return/exit inside the loop body.
            var clean = true;
            var cand_mask: u32 = 0;
            for (pc + 1..back) |k| {
                if (!p.dom.reachable(@intCast(k))) continue;
                const ki = p.code[k];
                if (ki.op == .ret or ki.op == .halt) {
                    clean = false;
                    break;
                }
                if (ki.op == .jmp) {
                    const tgt = cfg.jumpTarget(ki, k);
                    if (tgt > back) {
                        clean = false;
                        break;
                    }
                }
                if (bc.condBranchOf(ki, k)) |br| {
                    if (br.target > back) {
                        clean = false;
                        break;
                    }
                }
                if (ki.op == .set_index) {
                    const kn = self.graph.nodes[k];
                    const arr_f = self.values[kn.a];
                    if ((arr_f.obj == .record_array or arr_f.obj == .prim_array) and @popCount(arr_f.sites) == 1) {
                        const s_idx: u8 = @intCast(@ctz(arr_f.sites));
                        const s = &ctx.sites[s_idx];
                        const site_before = s.owner != self or p.dom.dominates(s.pc, @intCast(pc));
                        if (s.fill_loop == null and site_before and (self.graph.reps[kn.b] == self.graph.reps[iv_id] or self.isLoopIv(pc, back, kn.b))) {
                            cand_mask |= (@as(u32, 1) << @intCast(s_idx));
                        }
                    }
                }
            }
            var filled_mask: u32 = 0;
            if (clean and cand_mask != 0) {
                var cbits = cand_mask;
                while (cbits != 0) : (cbits &= cbits - 1) {
                    const s_idx: u8 = @intCast(@ctz(cbits));
                    if (self.mustWriteBeforeBack(pc, back, s_idx, iv_id)) {
                        filled_mask |= (@as(u32, 1) << @intCast(s_idx));
                    }
                }
            }
            if (clean and filled_mask != 0) {
                for (pc + 1..back) |k| {
                    if (!p.dom.reachable(@intCast(k)) or p.code[k].op != .set_index) continue;
                    const kn = self.graph.nodes[k];
                    const arr_f = self.values[kn.a];
                    if ((arr_f.obj == .record_array or arr_f.obj == .prim_array) and @popCount(arr_f.sites) == 1) {
                        const s_idx: u8 = @intCast(@ctz(arr_f.sites));
                        if ((filled_mask & (@as(u32, 1) << @intCast(s_idx))) != 0 and
                            (self.graph.reps[kn.b] == self.graph.reps[iv_id] or self.isLoopIv(pc, back, kn.b)))
                        {
                            self.info[k].in_bounds = true;
                        }
                    }
                }
                var bits = filled_mask;
                while (bits != 0) : (bits &= bits - 1) {
                    const s_idx: u8 = @intCast(@ctz(bits));
                    var s = &ctx.sites[s_idx];
                    s.pre_sized = true;
                    s.fill_loop = @intCast(pc);
                    s.fill_limit = n.b;
                    s.fill_owner = self;
                }
                self.info[pc].fill_sites = filled_mask;
            }
        }

        // Pass 2: mark reads/writes inside loops over `1..#arr` or `1..fill_limit` as in-bounds,
        // and check if any write outside fill_loop can grow an array dynamically.
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            const n = self.graph.nodes[pc];
            if (ins.op == .len) {
                const obj_f = self.values[n.b];
                if (obj_f.obj == .record_array or obj_f.obj == .prim_array) {
                    if (n.owner) |lh| {
                        var bits = obj_f.sites;
                        while (bits != 0) : (bits &= bits - 1) {
                            const s = &ctx.sites[@ctz(bits)];
                            if (s.fill_owner == self and s.fill_loop == lh) s.fill_reads_self = true;
                        }
                    }
                }
            }
            if (ins.op == .get_index or ins.op == .get_index2 or ins.op == .set_index2) {
                const arr_f = if (ins.op == .set_index2) self.values[n.a] else self.values[n.b];
                const idx_id = if (ins.op == .set_index2) n.b else n.c;
                if (arr_f.obj == .record_array or arr_f.obj == .prim_array) {
                    if (n.owner) |lh| {
                        var bits = arr_f.sites;
                        while (bits != 0) : (bits &= bits - 1) {
                            const s = &ctx.sites[@ctz(bits)];
                            if (s.fill_owner == self and s.fill_loop == lh) s.fill_reads_self = true;
                        }
                    }
                    if (self.isProvenInBounds(ctx, @intCast(pc), arr_f.sites, idx_id)) {
                        self.info[pc].in_bounds = true;
                        self.info[pc].step1_in_bounds = true;
                        self.info[pc].step1_nullable = false;
                        // Refine output row_ref to non-nil!
                        if (ins.op == .get_index and n.out != 0) {
                            self.values[n.out].mask &= ~nil;
                        }
                    }
                }
            }
            if (ins.op == .set_index and !self.info[pc].in_bounds) {
                const arr_f = self.values[n.a];
                if (arr_f.obj == .record_array or arr_f.obj == .prim_array) {
                    if (self.isProvenInBounds(ctx, @intCast(pc), arr_f.sites, n.b)) {
                        self.info[pc].in_bounds = true;
                    } else if (self.isDenseAppend(ctx, @intCast(pc), arr_f.sites, n.b)) {
                        var bits = arr_f.sites;
                        while (bits != 0) : (bits &= bits - 1) {
                            ctx.sites[@ctz(bits)].dynamic_grow = true;
                        }
                    } else {
                        // Unproven sparse/arbitrary array write: refuse cleanly rather than creating holes!
                        return error.Outside;
                    }
                }
            }
        }
    }

    fn isDenseAppend(self: *const Plan, ctx: *const Context, pc: u32, sites: u32, idx_id: Id) bool {
        _ = ctx;
        const g = self.graph;
        const idx_f = self.values[idx_id];
        // Allow `#arr + 1` append pattern.
        const rep = g.reps[idx_id];
        if (g.defs[rep]) |def_pc| {
            const di = g.p.code[def_pc];
            const dn = g.nodes[def_pc];
            if (di.op == .add_rk or di.op == .add) {
                const rhs_exact = if (di.op == .add_rk) blk: {
                    const kf = num.known(g.p.constants[di.c], di.c);
                    break :blk switch (kf) {
                        .integer => |k| k,
                        else => null,
                    };
                } else self.values[dn.c].exact;
                if (rhs_exact == 1) {
                    const lrep = g.reps[dn.b];
                    if (g.defs[lrep]) |lpc| {
                        if (g.p.code[lpc].op == .len and self.values[g.nodes[lpc].b].sites == sites) return true;
                    }
                }
            }
        }
        // Allow exact integer `1` write or sequential counter starting at 0 incremented by 1 in same loop.
        if (idx_f.exact == 1 and g.nodes[pc].owner == null) return true;
        if (g.nodes[pc].owner) |head| {
            if (g.defs[rep]) |def_pc| {
                const di = g.p.code[def_pc];
                const dn = g.nodes[def_pc];
                if ((di.op == .add_rk or di.op == .add) and g.nodes[def_pc].owner == head) {
                    const rhs_exact = if (di.op == .add_rk) blk: {
                        const kf = num.known(g.p.constants[di.c], di.c);
                        break :blk switch (kf) {
                            .integer => |k| k,
                            else => null,
                        };
                    } else self.values[dn.c].exact;
                    if (rhs_exact == 1 and g.p.dom.dominates(def_pc, pc)) {
                        // Verify counter initialized to 0 before the loop!
                        for (g.nodes[head + 1].args) |arg| {
                            if (g.reps[arg.id] == g.reps[dn.b]) {
                                var init_zero = false;
                                var step_ok = true;
                                for (arg.inputs) |edge| {
                                    if (edge.pred <= head) {
                                        if (self.values[edge.id].exact == 0) init_zero = true else step_ok = false;
                                    } else {
                                        if (g.reps[edge.id] != g.reps[arg.id] and g.reps[edge.id] != rep) step_ok = false;
                                    }
                                }
                                if (init_zero and step_ok) return true;
                            }
                        }
                    }
                }
            }
        }
        return false;
    }

    fn isLoopIv(self: *const Plan, prep_pc: usize, back_pc: usize, id: Id) bool {
        const g = self.graph;
        const rep = g.reps[id];
        if (rep == g.reps[g.nodes[prep_pc].out] or rep == g.reps[g.nodes[back_pc].out]) return true;
        if (prep_pc + 1 < g.nodes.len) {
            for (g.nodes[prep_pc + 1].args) |arg| {
                if (g.reps[arg.id] == rep) {
                    for (arg.inputs) |edge| {
                        if (g.reps[edge.id] == g.reps[g.nodes[prep_pc].out] or g.reps[edge.id] == g.reps[g.nodes[back_pc].out]) return true;
                    }
                }
            }
        }
        return false;
    }

    fn writesSiteAtIv(self: *const Plan, prep_pc: usize, back: usize, k: usize, s_idx: u8, iv_id: Id) bool {
        const p = self.graph.p;
        if (!p.dom.reachable(@intCast(k)) or p.code[k].op != .set_index) return false;
        const kn = self.graph.nodes[k];
        const arr_f = self.values[kn.a];
        if ((arr_f.obj != .record_array and arr_f.obj != .prim_array) or @popCount(arr_f.sites) != 1) return false;
        if (@ctz(arr_f.sites) != s_idx) return false;
        return self.graph.reps[kn.b] == self.graph.reps[iv_id] or self.isLoopIv(prep_pc, back, kn.b);
    }

    fn mustWriteBeforeBack(self: *const Plan, prep_pc: usize, back: usize, s_idx: u8, iv_id: Id) bool {
        const p = self.graph.p;
        for (prep_pc + 1..back) |k| {
            if (self.writesSiteAtIv(prep_pc, back, k, s_idx, iv_id) and p.dom.dominates(@intCast(k), @intCast(back))) {
                return true;
            }
        }
        const span = back - prep_pc;
        if (span == 0 or span > 2048) return false;
        var visited: [2049]bool = @splat(false);
        var stack: [2049]usize = undefined;
        var top: usize = 0;
        stack[top] = prep_pc + 1;
        top += 1;
        visited[1] = true;
        while (top > 0) {
            top -= 1;
            const cur = stack[top];
            if (cur == back) return false;
            if (!p.dom.reachable(@intCast(cur))) continue;
            if (self.writesSiteAtIv(prep_pc, back, cur, s_idx, iv_id)) continue;
            for (successors(p.code[cur], @intCast(cur), p.code.len)) |ms| {
                const succ = ms orelse continue;
                if (succ <= prep_pc or succ > back) continue;
                const rel = succ - prep_pc;
                if (!visited[rel]) {
                    visited[rel] = true;
                    stack[top] = succ;
                    top += 1;
                }
            }
        }
        return true;
    }

    const Origin = struct {
        plan: *const Plan,
        rep: Id,
    };

    fn resolveOrigin(self: *const Plan, ctx: *const Context, id: Id) Origin {
        var cur_plan: *const Plan = self;
        var cur_rep: Id = self.graph.reps[id];
        var hops: usize = 0;
        while (hops < 16) : (hops += 1) {
            if (cur_plan.parent) |par| {
                if (cur_rep >= 1 and cur_rep <= cur_plan.graph.p.num_params) {
                    const arg_id = par.graph.nodes[cur_plan.call_pc].tail[cur_rep - 1];
                    cur_plan = par;
                    cur_rep = par.graph.reps[arg_id];
                    continue;
                }
            }
            if (cur_plan.graph.defs[cur_rep]) |def_pc| {
                const di = cur_plan.graph.p.code[def_pc];
                const dn = cur_plan.graph.nodes[def_pc];
                if (di.op == .get_upval) {
                    const cap = cur_plan.captures[di.b];
                    cur_plan = cap.owner;
                    cur_rep = cap.owner.graph.reps[cap.id];
                    continue;
                }
                if (di.op == .get_field or (di.op == .get_index and cur_plan.values[dn.c].special == .literal)) {
                    const obj = cur_plan.values[dn.b];
                    if (obj.obj == .record and @popCount(obj.sites) == 1) {
                        if (cur_plan.info[def_pc].field_idx) |f_idx| {
                            const s_idx: u8 = @intCast(@ctz(obj.sites));
                            const sh = &ctx.shapes[ctx.findShape(ctx.sites[s_idx].shape)];
                            const field = sh.layout.fields[f_idx];
                            if (field.origin_state == .exact and field.origin_plan != null) {
                                const origin_p: *const Plan = @ptrCast(@alignCast(field.origin_plan.?));
                                cur_plan = origin_p;
                                cur_rep = origin_p.graph.reps[field.origin_rep];
                                continue;
                            }
                        }
                    }
                }
            }
            break;
        }
        return .{ .plan = cur_plan, .rep = cur_rep };
    }

    fn fillPrecedesUse(self: *const Plan, use_pc: u32, fo: *const Plan, fill_pc: u32) bool {
        const fl_back = cfg.jumpTarget(fo.graph.p.code[fill_pc], fill_pc);
        // Case 1: fill_owner is `self` or an ancestor of `self`.
        var cur: ?*const Plan = self;
        var cur_pc: u32 = use_pc;
        while (cur) |c| {
            if (c == fo) {
                return fo.graph.p.dom.dominates(fill_pc, cur_pc) and cur_pc > fl_back;
            }
            cur_pc = c.call_pc;
            cur = c.parent;
        }
        // Case 2: fill_owner is a sibling/helper called earlier from a common ancestor.
        var fcur: ?*const Plan = fo;
        var fpc: u32 = fill_pc;
        while (fcur) |fc| {
            var ucur: ?*const Plan = self;
            var upc: u32 = use_pc;
            while (ucur) |uc| {
                if (uc == fc) {
                    return fc.graph.p.dom.dominates(fpc, upc) and fpc < upc;
                }
                upc = uc.call_pc;
                ucur = uc.parent;
            }
            fpc = fc.call_pc;
            fcur = fc.parent;
        }
        return false;
    }

    fn sameProvenLength(self: *const Plan, ctx: *const Context, pc: u32, a_sites: u32, b_sites: u32) bool {
        if (a_sites == 0 or b_sites == 0) return false;
        if (a_sites == b_sites) return true;
        const combined = a_sites | b_sites;
        var first_orig: ?Origin = null;
        var bits = combined;
        while (bits != 0) : (bits &= bits - 1) {
            const s = ctx.sites[@ctz(bits)];
            if (s.dynamic_grow or s.fill_loop == null) return false;
            const fo = s.fill_owner orelse return false;
            if (!self.fillPrecedesUse(pc, fo, s.fill_loop.?)) return false;
            const orig = fo.resolveOrigin(ctx, s.fill_limit);
            if (first_orig) |fo0| {
                if (fo0.plan != orig.plan or fo0.rep != orig.rep) return false;
            } else {
                first_orig = orig;
            }
        }
        return first_orig != null;
    }

    fn dominatedByPeerNonNil(self: *const Plan, ctx: *const Context, pc: u32, sites: u32, idx_id: Id) bool {
        const g = self.graph;
        const p = g.p;
        const idx_rep = g.reps[idx_id];
        for (p.code, 0..) |b_ins, b_pc| {
            if (!p.dom.reachable(@intCast(b_pc)) or !p.dom.dominates(@intCast(b_pc), pc)) continue;
            const br = bc.condBranchOf(b_ins, b_pc) orelse continue;
            const b_n = g.nodes[b_pc];
            if (br.target < 0 or br.target >= @as(i64, @intCast(p.code.len))) continue;
            const target_pc: usize = @intCast(br.target);
            var test_id: Id = 0;
            var non_nil_succ: usize = p.code.len;
            switch (br.cond) {
                .truthy, .not_nil => {
                    test_id = b_n.a;
                    non_nil_succ = if (br.on_true) target_pc else b_pc + 1;
                },
                .compare => {
                    const cmp = bc.cmpBranchOf(b_ins.op) orelse continue;
                    if (cmp.rel != .eq) continue;
                    if (bc.cmpConstant(b_ins, p)) |kv| {
                        if (!kv.isNil()) continue;
                        test_id = b_n.b;
                    } else {
                        const b_nil = self.values[b_n.b].mask == nil and self.values[b_n.b].obj == .none;
                        const c_nil = self.values[b_n.c].mask == nil and self.values[b_n.c].obj == .none;
                        if (c_nil) {
                            test_id = b_n.b;
                        } else if (b_nil) {
                            test_id = b_n.c;
                        } else continue;
                    }
                    non_nil_succ = if (br.on_true) b_pc + 1 else target_pc;
                },
            }
            if (test_id == 0 or non_nil_succ >= p.code.len) continue;
            if (g.nodes[non_nil_succ].preds != 1 or !p.dom.dominates(@intCast(non_nil_succ), pc)) continue;
            const def_pc = g.defs[g.reps[test_id]] orelse continue;
            if (p.code[def_pc].op != .get_index) continue;
            const gn = g.nodes[def_pc];
            if (g.reps[gn.c] != idx_rep) continue;
            const peer = self.values[gn.b];
            if (peer.obj == .record_array) {
                if (self.sameProvenLength(ctx, pc, peer.sites, sites)) return true;
            } else if (peer.obj == .prim_array and peer.sites != 0) {
                var no_nil = true;
                var pbits = peer.sites;
                while (pbits != 0) : (pbits &= pbits - 1) {
                    if ((ctx.sites[@ctz(pbits)].elem_mask & nil) != 0) no_nil = false;
                }
                if (no_nil and self.sameProvenLength(ctx, pc, peer.sites, sites)) return true;
            }
        }
        return false;
    }

    fn matchesArrayExtent(self: *const Plan, ctx: *const Context, sites: u32, loop_head: u32, bound_id: Id) bool {
        const g = self.graph;
        const bound_rep = g.reps[bound_id];
        if (g.defs[bound_rep]) |def_pc| {
            if (g.p.code[def_pc].op == .len) {
                const len_obj = self.values[g.nodes[def_pc].b];
                if (len_obj.sites == sites and (len_obj.obj == .record_array or len_obj.obj == .prim_array)) return true;
            }
        }
        const bound_orig = self.resolveOrigin(ctx, bound_id);
        var bits = sites;
        while (bits != 0) : (bits &= bits - 1) {
            const s = ctx.sites[@ctz(bits)];
            if (s.dynamic_grow or s.fill_loop == null) return false;
            const fo = s.fill_owner orelse return false;
            if (!self.fillPrecedesUse(loop_head, fo, s.fill_loop.?)) return false;
            const fill_orig = fo.resolveOrigin(ctx, s.fill_limit);
            if (fill_orig.plan != bound_orig.plan or fill_orig.rep != bound_orig.rep) return false;
        }
        return true;
    }

    fn isProvenInBounds(self: *const Plan, ctx: *const Context, pc: u32, sites: u32, idx_id: Id) bool {
        if (self.dominatedByPeerNonNil(ctx, pc, sites, idx_id)) return true;
        const g = self.graph;
        const loop_head = g.nodes[pc].owner orelse return false;
        if (g.p.code[loop_head].op != .for_prep) return false;
        const prep_n = g.nodes[loop_head];
        const init_f = self.values[prep_n.a];
        const lim_f = self.values[prep_n.b];
        const step_f = self.values[prep_n.c];
        const pos_step = (step_f.exact != null and step_f.exact.? > 0) or (step_f.mask == int and step_f.minimum() >= 1);
        const neg_step = step_f.exact != null and step_f.exact.? < 0;
        const fwd = init_f.exact == 1 and pos_step;
        const rev = lim_f.exact == 1 and neg_step;
        if (!fwd and !rev) return false;
        const back = cfg.jumpTarget(g.p.code[loop_head], loop_head);
        if (!self.isLoopIv(loop_head, back, idx_id)) return false;

        const bound_id = if (fwd) prep_n.b else prep_n.a;
        return self.matchesArrayExtent(ctx, sites, loop_head, bound_id);
    }
};
