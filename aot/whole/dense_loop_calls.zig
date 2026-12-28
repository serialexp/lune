//! Context-specific clones and lexical binding. References to outer registers
//! are legal only while the owning frame remains live and immutable.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const q = @import("dense_loop_proof.zig");
const cfg = @import("dense_loop_cfg.zig");
const num = @import("cli_number.zig");
const Error = cfg.Error;
const Plan = q.Plan;
const Fact = q.Fact;
const Context = q.Context;

pub fn nonNil(plan: *Plan, edge: cfg.Input, dest: usize) bool {
    const g = plan.graph;
    const i = g.p.code[edge.pred];
    const branch = bc.condBranchOf(i, edge.pred) orelse return false;
    if (branch.target == edge.pred + 1) return false;
    const truth = (branch.target == dest) == branch.on_true;
    const n = g.nodes[edge.pred];
    if (branch.cond != .compare) return truth and n.a == edge.id;
    if (truth or bc.cmpBranchOf(i.op).?.rel != .eq) return false;
    if (bc.cmpConstant(i, g.p)) |val| return n.b == edge.id and val.isNil();
    const other = if (n.b == edge.id) n.c else if (n.c == edge.id) n.b else return false;
    const def = g.defs[g.reps[other]] orelse return false;
    return g.p.code[def].op == .load_nil;
}

pub fn closure(ctx: *Context, plan: *Plan, pc: u32) Error!Fact {
    const g = plan.graph;
    const p = g.p;
    const target = p.protos[p.code[pc].b];
    const info = &plan.info[pc];
    if (info.closure == null) {
        const c = try ctx.mem.create(q.Closure);
        c.* = .{ .target = target, .captures = try ctx.mem.alloc(q.Capture, target.upvalues.len) };
        for (target.upvalues, c.captures, g.nodes[pc].tail) |desc, *cap, id| {
            if (!desc.in_stack) {
                cap.* = plan.captures[desc.index];
                continue;
            }
            if (id == 0 or g.nodes[pc].owner != null or desc.index == p.code[pc].a) return error.Outside;
            try ctx.budget.charge(p.code.len - pc);
            for (pc + 1..p.code.len) |k| {
                const i = p.code[k];
                if (!p.dom.reachable(@intCast(k))) continue;
                if (i.op == .close_upvalues and i.a <= desc.index) return error.Outside;
                const width: u32 = if (i.op == .call) (if (i.c == bc.all_results) 1 else i.c) else if (i.op == .for_loop or i.op == .for_prep) 4 else @intFromBool(g.nodes[k].out != 0);
                if (desc.index >= i.a and desc.index - i.a < width) return error.Outside;
            }
            cap.* = .{ .owner = plan, .slot = plan.reg(desc.index), .id = id };
        }
        info.closure = c;
    }
    return .{ .special = .closure, .closure = info.closure };
}

pub fn record(ctx: *Context, plan: *Plan, pc: u32, changed: *bool) Error!Fact {
    const p = plan.graph.p;
    const i = p.code[pc];
    const n = plan.graph.nodes[pc];
    const info = &plan.info[pc];
    const write = i.op == .set_field or i.op == .set_index;
    const obj = plan.values[if (write) n.a else n.b];
    const key = switch (i.op) {
        .set_index => plan.values[n.b].text,
        .get_index => plan.values[n.c].text,
        else => num.bytes(p.constants[if (write) i.b else i.c]) orelse return error.Outside,
    };
    if (!write and obj.special == .math) {
        if (std.mem.eql(u8, key, "floor")) return .{ .special = .floor };
        // Pin the pure scalar values in the sealed inventory. VM registration
        // (src/stdlib/math.zig) also contains host code, not a compiler input.
        const Value = @import("../../src/value.zig").Value;
        const constants = [_]struct { field: []const u8, value: Value }{
            .{ .field = "pi", .value = Value.float(std.math.pi) },
            .{ .field = "huge", .value = Value.float(std.math.inf(f64)) },
            .{ .field = "maxinteger", .value = Value.int(std.math.maxInt(i64)) },
            .{ .field = "mininteger", .value = Value.int(std.math.minInt(i64)) },
        };
        for (constants) |entry| if (std.mem.eql(u8, key, entry.field)) {
            const value = entry.value;
            info.bits = if (value.isInt()) value.asInt() else @bitCast(value.asFloat());
            return if (value.isInt()) .{ .mask = q.int, .exact = value.asInt() } else .{ .mask = q.float };
        };
        return error.Outside;
    }
    if (@popCount(obj.sites) != 1) return error.Outside;
    const s = @ctz(obj.sites);
    const site = &ctx.sites[s];
    if (site.element != 0) return error.Outside;
    try ctx.budget.charge(ctx.field_count);
    const field = for (ctx.fields[0..ctx.field_count]) |*f| {
        if (f.site == s and std.mem.eql(u8, key, f.key)) break f;
    } else blk: {
        if (!write or site.fields == 16 or ctx.field_count == ctx.fields.len) return error.Outside;
        const f = &ctx.fields[ctx.field_count];
        ctx.field_count += 1;
        site.fields += 1;
        f.* = .{ .site = s, .key = key, .offset = try ctx.reserve(16), .value = .{ .mask = q.nil } };
        break :blk f;
    };
    info.field = field.offset;
    if (!write) return field.value;
    const value = plan.values[n.c];
    if (!value.subset(q.scalar)) return error.Outside;
    if (try field.value.merge(value)) changed.* = true;
    return .{};
}

pub fn call(ctx: *Context, plan: *Plan, pc: u32, changed: *bool) Error!Fact {
    const p = plan.graph.p;
    const i = p.code[pc];
    const n = plan.graph.nodes[pc];
    const info = &plan.info[pc];
    const f = plan.values[n.a];
    try ctx.budget.charge(n.tail.len);
    if (f.special == .print) {
        if (i.c != 0 or n.owner != null) return error.Outside;
        plan.prints = true;
        return .{};
    }
    if (f.special == .closure) {
        const c = f.closure.?;
        const target = c.target;
        if (target.num_params != n.tail.len or target.is_vararg) return error.Outside;
        var owner: ?*Plan = plan;
        var depth: u32 = 0;
        while (owner) |o| : (owner = o.parent) {
            depth += 1;
            if (depth > 8 or o.graph.p == target) return error.Outside;
        }
        if (info.child == null) {
            const child = try Plan.build(ctx, target, false);
            child.parent = plan;
            child.call_pc = pc;
            child.captures = c.captures;
            child.repeated = plan.repeated or n.owner != null;
            info.child = child;
        }
        const child = info.child.?;
        for (n.tail, 1..) |id, k| {
            const arg = plan.values[id];
            if (arg.bottom()) return error.Outside;
            _ = try child.values[k].merge(arg);
        }
        try child.solve(ctx, false);
        if (child.prints and n.owner != null) return error.Outside;
        plan.prints = plan.prints or child.prints;
        const arity = child.arity.?;
        if (i.c == bc.all_results and arity != 1) return error.Outside;
        const wanted = if (i.c == bc.all_results) 1 else i.c;
        child.wanted = wanted;
        for (0..wanted) |k| {
            const result = if (k < arity) child.results[k] else Fact{ .mask = q.nil };
            if (try plan.values[n.out + k].merge(result)) changed.* = true;
        }
        return .{};
    }
    if (n.tail.len == 0 or n.tail.len > 2 or (i.c > 1 and i.c != bc.all_results)) return error.Outside;
    const arg = plan.values[n.tail[0]];
    if (f.special == .tonumber) {
        if (n.tail.len == 2) {
            const base = plan.values[n.tail[1]];
            if (base.mask != q.nil) {
                const k = base.exact orelse return error.Outside;
                if (base.mask != q.int or k < 2 or k > 36) return error.Outside;
                info.radix = @intCast(k);
            }
        }
        if (arg.special == .argv or arg.special == .literal) return .{ .mask = if (info.radix == 0) q.number | q.nil else q.int | q.nil, .ordered = true };
        if (info.radix == 0 and arg.subset(q.number | q.nil)) return arg;
    }
    if (f.special == .floor and n.tail.len == 1) return .{ .mask = if (arg.mask == q.int) q.int else q.number, .ordered = arg.nonNan(), .floored = true };
    return error.Outside;
}
