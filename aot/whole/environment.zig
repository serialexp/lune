//! Shared mutable locations. The owner and all descendants reference the
//! same traced cell. A new activation allocates fresh cells; no raw stack
//! address is ever embedded in an escaping environment.
const ir = @import("ir.zig");
const heap = @import("heap.zig");
const bc = @import("../../src/bytecode.zig");
const Id = ir.Id;
pub const Capture = union(enum) { builtin: ir.Type, cell: struct { home: Id, origin: Id } };
pub const Closure = struct { proto: *const bc.Proto, captures: []const Capture };
// Leave the table backing size at offset 88 zero so the slab sweeper can
// reclaim heterogeneous slots without consulting a second kind table.
const first = @import("table_probe.zig").inline_start;
pub const fixed_entry = 64;
pub const function = 7;
const cell = 8;
pub fn emit(ctx: anytype, op: ir.Inst) !void {
    const v = ctx.v;
    const a = ctx.a;
    switch (op) {
        .environment => |e| {
            const slots: u32 = @intCast(@max(e.slots, 1));
            try ctx.heap.?.create(v, e.dst, (first - heap.header) / 16 + slots - 1, 0, try ctx.fault("out of memory at {s}:{d}", .{ ctx.path, ctx.line }));
            try a.movRegReg(.rcx, .rax);
            try a.addRegImm32(.rcx, first);
            try a.movMemReg(.rax, 16, .rcx);
            if (e.target) |target| {
                // Position-independent native entry, never a dispatch index.
                try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x0d });
                try a.recordFixup(ctx.entries[target]);
                try a.movMemReg(.rax, 0, .rcx);
                try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x0d });
                try a.recordFixup(ctx.direct[target]);
                try a.movMemReg(.rax, fixed_entry, .rcx);
                try a.movMemImm32(.rax, 8, @intCast(ctx.graph.bodies[target].registers));
            }
            try v.tag(e.dst, if (e.target != null) function else cell);
        },
        .get_slot => |s| {
            try v.read(s.env, .rcx);
            const offset: i32 = @intCast(first + s.index * 16);
            try a.movRegMem(.rax, .rcx, offset);
            try a.movRegMem(.r8, .rcx, offset + 8);
            try v.save(s.dst, .rax, .r8);
        },
        .put_slot => |s| {
            try v.read(s.env, .rcx);
            try v.load(.{ .reg = s.src }, .rax, .r8);
            const offset: i32 = @intCast(first + s.index * 16);
            try a.movMemReg(.rcx, offset, .rax);
            try a.movMemReg(.rcx, offset + 8, .r8);
        },
        else => unreachable,
    }
}
/// Allocate on lexical scope entry, not at the first closure instruction:
/// sibling declarations can execute on disjoint branches or many times.
pub const Scope = struct {
    const Binding = struct { reg: u16, start: u32, end: u32, home: Id, constant: bool = false };
    bindings: []Binding,
    budget: *usize,

    // Follow the exact inherited upvalue, not every capture of the same
    // register number. Exhausting the proof budget keeps an ordinary cell.
    fn readOnly(p: *const bc.Proto, index: u16, local: ?Binding, work: *usize) bool {
        const start = if (local) |b| b.start else 0;
        const last = if (local) |b| b.end else p.code.len;
        for (p.code[start..last], start..) |ins, pc| {
            if (work.* >= 1_000_000) return false;
            work.* += 1;
            if (local != null) {
                if (@import("../../src/bc_liveness.zig").mayWrite(ins, @intCast(pc), p.code.len, index)) return false;
            } else if (ins.op == .set_upval and ins.b == index) return false;
            if (ins.op != .closure) continue;
            const child = p.protos[ins.b];
            for (child.upvalues, 0..) |up, i| {
                if (work.* >= 1_000_000) return false;
                work.* += 1;
                if (up.in_stack == (local != null) and up.index == index and !readOnly(child, @intCast(i), null, work)) return false;
            }
        }
        return true;
    }
    pub fn init(g: *ir.Graph, p: *const bc.Proto, cells: *usize) !Scope {
        const std = @import("std");
        var result: std.ArrayList(Binding) = .empty;
        for (p.code, 0..) |ins, pc| {
            if (ins.op != .closure) continue;
            for (p.protos[ins.b].upvalues) |desc| {
                if (!desc.in_stack) continue;
                const local = for (p.locals) |l| {
                    cells.* += 1;
                    if (l.loc == .reg and l.loc.reg == desc.index and pc >= l.start_pc and pc < l.end_pc) break l;
                } else return error.UnsupportedCapture;
                for (result.items) |binding| {
                    if (binding.reg == desc.index and binding.start == local.start_pc) break;
                } else try result.append(g.arena, .{ .reg = desc.index, .start = local.start_pc, .end = local.end_pc, .home = try g.regs(1) });
            }
        }
        cells.* += result.items.len * p.code.len;
        return .{ .bindings = result.items, .budget = cells };
    }
    // A lexical start coinciding with a backward target is a new binding
    // only for the loop variable. Otherwise allocate on the incoming edge
    // outside the loop, rather than replacing a live cell on each turn.
    pub fn checkHeader(scope: Scope, p: *const bc.Proto, pc: usize, after: usize) !void {
        for (scope.bindings) |b| if (b.start == pc) {
            const last = p.code[after - 1];
            if (last.op != .for_loop or b.reg != last.a + 3) return error.UnsupportedCaptureHeader;
        };
    }
    pub fn enter(scope: Scope, g: *ir.Graph, p: *const bc.Proto, pc: usize, base: Id, regs: []ir.Type) !void {
        for (scope.bindings) |*b| {
            if (pc < b.start or pc >= b.end) continue;
            const t = &regs[b.reg];
            if (pc == b.start and t.kind == .library) b.constant = readOnly(p, b.reg, b.*, scope.budget);
            if (b.constant) continue;
            if (t.kind == .builtin) {
                if (@import("../../src/bc_liveness.zig").mayWrite(p.code[pc], @intCast(pc), p.code.len, b.reg)) return error.UnsupportedCapture;
                continue;
            }
            if (pc == b.start) {
                // A named local function is in scope at its own declaration.
                // Its first value is published by leave, never read beforehand.
                const declaration = p.code[pc].op == .closure and p.code[pc].a == b.reg;
                if (!declaration and !t.tagged()) return error.UnsupportedCapture;
                if (t.kind == .closure) g.functions = true;
                g.general = true;
                try g.add(.{ .environment = .{ .dst = b.home, .slots = 1 } });
                if (!declaration) try g.add(.{ .put_slot = .{ .src = base + b.reg, .env = b.home } });
            } else {
                try g.add(.{ .get_slot = .{ .dst = base + b.reg, .env = b.home } });
            }
            t.* = .{ .kind = .mixed };
            // Calls normally write above all live lexical bindings. A
            // direct result into an aliased binding requires a return edge.
            const ins = p.code[pc];
            if (ins.op == .call and ins.a <= b.reg) return error.UnsupportedCapturedResult;
        }
    }
    pub fn leave(scope: Scope, g: *ir.Graph, p: *const bc.Proto, pc: usize, base: Id, regs: []ir.Type) !void {
        for (scope.bindings) |b| {
            if (pc < b.start or pc >= b.end) continue;
            if (!@import("../../src/bc_liveness.zig").mayWrite(p.code[pc], @intCast(pc), p.code.len, b.reg)) continue;
            if (!regs[b.reg].tagged()) return error.UnsupportedCapture;
            if (regs[b.reg].kind == .closure) g.functions = true;
            try g.add(.{ .put_slot = .{ .src = base + b.reg, .env = b.home } });
        }
    }
    pub fn capture(scope: Scope, pc: usize, reg: u16, t: ir.Type) !Capture {
        if (t.kind == .builtin) return .{ .builtin = t };
        for (scope.bindings) |b| if (b.reg == reg and pc >= b.start and pc < b.end) return if (b.constant) .{ .builtin = t } else .{ .cell = .{ .home = b.home, .origin = b.home } };
        return error.UnsupportedCapture;
    }
};
pub fn bind(g: *ir.Graph, dst: Id, target: Id, up: []const Capture) !void {
    var slots: u32 = 0;
    for (up, 0..) |c, i| if (c == .cell) {
        slots = @intCast(i + 1);
    };
    if (slots != 0) g.general = true;
    try g.add(.{ .environment = .{ .dst = dst, .target = target, .slots = slots } });
    for (up, 0..) |c, i| if (c == .cell) try g.add(.{ .put_slot = .{ .src = c.cell.home, .env = dst, .index = @intCast(i), .capture = true } });
}

pub fn unpack(g: *ir.Graph, src: Id, up: []const Capture) ![]const Capture {
    if (up.len == 0) return &.{};
    const result = try g.arena.dupe(Capture, up);
    for (result, 0..) |*c, i| if (c.* == .cell) {
        c.cell.home = try g.regs(1);
        try g.add(.{ .get_slot = .{ .dst = c.cell.home, .env = src, .index = @intCast(i), .capture = true } });
    };
    return result;
}
