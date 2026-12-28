//! Pre-lowering opportunity census, not a proof used for code generation.
//! Match named script closures only when the name is unique in the chunk.
//! An origin is a candidate for an entry guard, never proof of binding.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const names = @import("../../src/bc_names.zig");
const Class = enum { ambiguous, generic, general, integer };
const Index = std.StringHashMapUnmanaged(Class);

fn classify(p: *const bc.Proto, budget: *usize) !Class {
    if (p.is_vararg or p.num_params > 2) return .generic;
    if (p.num_params == 0 or p.protos.len != 0) return .general;
    var arithmetic = false;
    for (p.code, 0..) |ins, pc| {
        if (bc.arithFormOf(ins.op)) |form| {
            if (form.base != .add and form.base != .sub and form.base != .mul) return .general;
            if (form.shape != .rr and !p.constants[ins.c].isInt()) return .general;
            arithmetic = true;
        } else if (bc.cmpBranchOf(ins.op) != null) {
            if (bc.cmpConstant(ins, p)) |k| if (!k.isInt()) return .general;
        } else switch (ins.op) {
            .load_int, .move, .jmp, .halt, .loop => {},
            .ret => if (ins.b != 1 and !(ins.b == 0 and pc + 1 == p.code.len)) return .general,
            .load_const => if (!p.constants[ins.b].isInt()) return .general,
            .get_upval => if (ins.b >= p.upval_names.len or !std.mem.eql(u8, p.upval_names[ins.b], p.name)) return .general,
            .call => {
                if (ins.b != p.num_params or ins.c != 1) return .general;
                if (p.code.len > budget.*) return error.CensusBudget;
                budget.* -= p.code.len;
                const origin = names.originOf(p, @intCast(pc), ins.a) orelse return .general;
                if (origin.kind != .upvalue or !std.mem.eql(u8, origin.name, p.name)) return .general;
            },
            else => return .general,
        }
    }
    return if (arithmetic) .integer else .general;
}
pub const Counts = struct {
    functions: usize = 0,
    general: usize = 0,
    integer: usize = 0,
    calls: usize = 0,
    fixed: usize = 0,
    named: usize = 0,
    general_sites: usize = 0,
    integer_sites: usize = 0,
    budget: usize = 8000000,
    fn index(c: *Counts, a: std.mem.Allocator, p: *const bc.Proto, table: *Index) !void {
        for (p.protos) |child| {
            const class = try classify(child, &c.budget);
            c.functions += 1;
            c.general += @intFromBool(class != .generic);
            c.integer += @intFromBool(class == .integer);
            const e = try table.getOrPut(a, child.name);
            e.value_ptr.* = if (e.found_existing) .ambiguous else class;
            try c.index(a, child, table);
        }
    }
    fn count(c: *Counts, p: *const bc.Proto, table: Index) !void {
        for (p.code, 0..) |ins, pc| {
            if (ins.op != .call) continue;
            c.calls += 1;
            if (ins.b == bc.all_results) continue;
            c.fixed += 1;
            if (p.code.len > c.budget) return error.CensusBudget;
            c.budget -= p.code.len;
            const o = names.originOf(p, @intCast(pc), ins.a) orelse continue;
            const class = table.get(o.name) orelse continue;
            if (class == .ambiguous) continue;
            c.named += 1;
            c.general_sites += @intFromBool(class != .generic);
            c.integer_sites += @intFromBool(class == .integer);
        }
        for (p.protos) |child| try c.count(child, table);
    }
    pub fn run(c: *Counts, a: std.mem.Allocator, p: *const bc.Proto) !void {
        var table: Index = .empty;
        defer table.deinit(a);
        try c.index(a, p, &table);
        try c.count(p, table);
    }
    pub fn report(c: Counts, io: std.Io) !void {
        var buf: [256]u8 = undefined;
        try std.Io.File.stdout().writeStreamingAll(io, try std.mem.print(&buf, "functions {d} general {d} integer {d} calls {d} fixed {d} named {d} general_sites {d} integer_sites {d}\n", .{ c.functions, c.general, c.integer, c.calls, c.fixed, c.named, c.general_sites, c.integer_sites }));
    }
};
