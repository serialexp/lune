//! Finite unions and exact identities; choose storage only after closure.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const cfg = @import("dense_loop_cfg.zig");
const num = @import("cli_number.zig");
const arith = @import("cli_arith.zig");
const Error = cfg.Error;
const Id = cfg.Id;
pub const nil: u8 = 1;
pub const int: u8 = 2;
pub const float: u8 = 4;
pub const boolean: u8 = 8;
pub const string: u8 = 16;
pub const number = int | float;
pub const scalar = number | nil | boolean;
pub const Fact = struct {
    mask: u8 = 0,
    // Edge-local facts, joined by intersection. Numeric argv conversion
    // accepts infinity but never manufactures a NaN.
    ordered: bool = false,
    // Thresholds are nonnegative. -1 denotes no useful lower bound,
    // not a claim that every input is at least -1.
    lower: i64 = -1,
    floored: bool = false,
    filled_limit: bool = false,
    proven_value: bool = false, // local to the ordered validation pass
    sites: u16 = 0,
    closure: ?*Closure = null,
    special: enum { none, print, tonumber, arg, math, floor, closure, argv, literal } = .none,
    exact: ?i64 = null,
    text: []const u8 = "",
    pub fn bottom(f: Fact) bool {
        return f.mask == 0 and f.sites == 0 and f.special == .none;
    }
    pub fn subset(f: Fact, k: u8) bool {
        return f.mask != 0 and f.mask & ~k == 0 and f.special == .none;
    }
    pub fn kind(f: Fact) arith.Kind {
        return switch (f.mask) {
            int => .integer,
            float => .float,
            else => .dynamic,
        };
    }
    pub fn constant(v: num.Fact, p: *const bc.Proto) Error!Fact {
        return switch (v) {
            .integer => |k| .{ .mask = int, .exact = k },
            .float => .{ .mask = float },
            .nil => .{ .mask = nil },
            .boolean => .{ .mask = boolean },
            .literal => |k| .{ .mask = string, .special = .literal, .text = num.bytes(p.constants[k]).? },
            else => error.Outside,
        };
    }
    pub fn nonNan(f: Fact) bool {
        return f.mask & float == 0 or f.ordered;
    }
    pub fn minimum(f: Fact) i64 {
        return @max(-1, f.exact orelse f.lower);
    }
    pub fn merge(f: *Fact, other: Fact) Error!bool {
        if (other.bottom()) return false;
        if (f.bottom()) {
            f.* = other;
            return true;
        }
        if (f.closure != other.closure or f.special != other.special or (f.sites == 0) != (other.sites == 0)) return error.Outside;
        if (f.special != .none and (f.exact != other.exact or !std.mem.eql(u8, f.text, other.text))) return error.Outside;
        const exact = if (f.exact == other.exact) f.exact else null;
        const ordered = f.nonNan() and other.nonNan();
        const floored = (f.floored or f.mask & float == 0) and (other.floored or other.mask & float == 0);
        const filled_limit = (f.filled_limit or f.mask & float == 0) and (other.filled_limit or other.mask & float == 0);
        const lower = @min(f.minimum(), other.minimum());
        const changed = exact != f.exact or f.mask | other.mask != f.mask or f.sites | other.sites != f.sites or ordered != f.ordered or lower != f.lower or floored != f.floored or filled_limit != f.filled_limit;
        f.filled_limit = filled_limit;
        f.ordered = ordered;
        f.floored = floored;
        f.lower = lower;
        f.exact = exact;
        f.mask |= other.mask;
        f.sites |= other.sites;
        return changed;
    }
};
pub const Capture = struct { owner: *Plan, id: Id, slot: i32 };
pub const Closure = struct { target: *const bc.Proto, captures: []Capture };
pub const Site = struct { owner: *Plan, pc: u32, offset: i32, element: u8 = 0, fields: u8 = 0, scratch: i32 = 0, bound: ?usize = 0 };
pub const Info = struct { copy: bool = false, checked: bool = false, prior_guard: ?u32 = null, completed: Id = 0, distinct_role: Id = 0, line: u32 = 0, present: bool = false, overwrite: bool = false, counter: ?u16 = null, closure: ?*Closure = null, bits: ?i64 = null, radix: u8 = 0, child: ?*Plan = null, site: ?u8 = null, field: i32 = 0, exact: bool = false, header: ?u32 = null };
pub const Context = struct {
    mem: std.mem.Allocator,
    budget: cfg.Budget,
    frame: i32 = 0,
    sites: [16]Site = undefined,
    count: u8 = 0,
    fields: [64]struct { site: u8, key: []const u8, value: Fact, offset: i32 } = undefined,
    field_count: usize = 0,
    bodies: usize = 0,
    ops: usize = 0,
    loops: usize = 0,
    pub fn reserve(self: *Context, bytes: usize) Error!i32 {
        if (bytes > 65536 or @as(usize, @intCast(self.frame)) + bytes > 65536) return error.Outside;
        self.frame += @intCast(bytes);
        return -self.frame;
    }
};
pub const Plan = struct {
    graph: cfg.Graph,
    values: []Fact,
    info: []Info,
    base: i32,
    results: [8]Fact = @splat(.{}),
    arity: ?usize = null,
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
        self.* = .{ .graph = graph, .values = try ctx.mem.alloc(Fact, graph.count + 1), .info = try ctx.mem.alloc(Info, p.code.len), .base = try ctx.reserve(@as(usize, p.num_registers) * 16) };
        @memset(self.values, .{});
        @memset(self.info, .{});
        ctx.bodies += 1;
        for (p.code, 0..) |ins, pc| {
            if (!p.dom.reachable(@intCast(pc))) continue;
            ctx.ops += 1;
            if (ins.op == .for_prep) {
                ctx.loops += 1;
                try @import("dense_loop_bounds.zig").markFill(ctx, self, @intCast(pc));
            }
            if (ins.op == .new_table) {
                if (ctx.count == ctx.sites.len) return error.Outside;
                self.info[pc].site = ctx.count;
                ctx.sites[ctx.count] = .{ .owner = self, .pc = @intCast(pc), .offset = try ctx.reserve(@import("dense_alloc.zig").size) };
                ctx.count += 1;
            }
        }
        return self;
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
            for (self.graph.nodes, 0..) |n, pc| {
                if (!p.dom.reachable(@intCast(pc))) continue;
                for (n.args) |arg| {
                    if (arg.inputs.len == 1 and arg.id == arg.inputs[0].id) continue;
                    try ctx.budget.charge(arg.inputs.len);
                    for (arg.inputs) |edge| {
                        var v = self.values[edge.id];
                        if (v.mask & nil != 0 and @import("dense_loop_calls.zig").nonNil(self, edge, pc)) v.mask &= ~nil;
                        @import("dense_loop_bounds.zig").refine(self, edge, pc, &v);
                        if (try self.values[arg.id].merge(v)) changed = true;
                    }
                }
                // Joins above still run on control-only instructions. They
                // have neither a new definition nor heap or call effects;
                // validate their operands once at closure instead.
                const op = p.code[pc].op;
                if (op == .move or op == .jmp or op == .close_upvalues or bc.condBranchOf(p.code[pc], pc) != null) continue;
                const v = try self.infer(ctx, @intCast(pc), &changed, root);
                if (n.out != 0 and try self.values[n.out].merge(v)) changed = true;
            }
        }
        if (!root and self.arity == null) return error.Outside;
        // Validate the clone tree only after caller facts reach closure.
        if (root) try @import("dense_loop_roles.zig").verify(ctx, self);
    }
    fn infer(self: *Plan, ctx: *Context, pc: u32, changed: *bool, root: bool) Error!Fact {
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
                    if (n.tail.len > self.results.len or (self.arity != null and self.arity.? != n.tail.len)) return error.Outside;
                    self.arity = n.tail.len;
                    for (n.tail, 0..) |id, k| {
                        const f = self.values[id];
                        if (f.bottom() or f.special == .closure or (self.repeated and f.sites != 0)) return error.Outside;
                        if (try self.results[k].merge(f)) changed.* = true;
                    }
                }
                return .{};
            },
            .get_global => {
                const key = num.bytes(p.constants[i.b]) orelse return error.Outside;
                inline for (.{ "arg", "print", "tonumber", "math" }) |name| if (std.mem.eql(u8, key, name)) return .{ .special = @field(@FieldType(Fact, "special"), name) };
                return error.Outside;
            },
            .closure => return @import("dense_loop_calls.zig").closure(ctx, self, pc),
            .get_upval => {
                const cap = self.captures[i.b];
                info.field = cap.slot;
                return cap.owner.values[cap.id];
            },
            .load_const => return Fact.constant(num.known(p.constants[i.b], i.b), p),
            .load_int => return .{ .mask = int, .exact = i.aux },
            .load_nil => return .{ .mask = nil },
            .load_bool, .not, .lt, .le, .gt, .ge => return .{ .mask = boolean },
            .for_prep => return .{ .mask = if (a.mask == int and c.mask == int) int else if (a.mask == float or c.mask == float) float else number },
            .for_loop => return a,
            .new_table => return .{ .sites = @as(u16, 1) << @intCast(info.site.?) },
            .set_field, .get_field => return @import("dense_loop_calls.zig").record(ctx, self, pc, changed),
            .get_index => {
                if (c.special == .literal) return @import("dense_loop_calls.zig").record(ctx, self, pc, changed);
                if (b.special == .arg) return .{ .special = .argv, .exact = c.exact orelse return error.Outside };
                if (b.sites == 0) return error.Outside;
                var mask: u8 = nil;
                for (ctx.sites[0..ctx.count], 0..) |s, k| if (has(b, k)) {
                    mask |= s.element;
                };
                return .{ .mask = mask };
            },
            .len => {
                if (b.sites == 0) return error.Outside;
                return .{ .mask = int, .lower = 0 };
            },
            .set_list => {
                if (@popCount(c.sites) != 1 or i.aux < 1) return error.Outside;
                const site = &ctx.sites[@ctz(c.sites)];
                for (n.tail) |id| {
                    const mask = self.values[id].mask & number;
                    if (mask & ~site.element != 0) {
                        site.element |= mask;
                        changed.* = true;
                    }
                }
                return .{};
            },
            .set_index => {
                if (b.special == .literal) return @import("dense_loop_calls.zig").record(ctx, self, pc, changed);
                if (a.sites == 0) return error.Outside;
                for (ctx.sites[0..ctx.count], 0..) |*s, k| if (has(a, k)) {
                    if (c.mask & number & ~s.element != 0) {
                        s.element |= c.mask & number;
                        changed.* = true;
                    }
                };
                return .{};
            },
            .call => return @import("dense_loop_calls.zig").call(ctx, self, pc, changed),
            .neg => return .{ .mask = b.mask & number, .exact = if (b.exact) |k| -%k else null },
            else => {
                if (bc.eqFormOf(i.op) != null) return .{ .mask = boolean };
                const form = bc.arithFormOf(i.op) orelse return error.Outside;
                switch (form.base) {
                    .add, .sub, .mul, .idiv, .mod => {},
                    .div => return .{ .mask = float },
                    else => return error.Outside,
                }
                const rhs = if (form.shape == .rr) c else try Fact.constant(num.known(p.constants[i.c], i.c), p);
                const integral = b.mask & rhs.mask & int;
                return .{ .mask = integral | ((b.mask | rhs.mask) & float) };
            },
        }
    }
};
pub fn has(f: Fact, k: usize) bool {
    return f.sites & (@as(u16, 1) << @intCast(k)) != 0;
}
