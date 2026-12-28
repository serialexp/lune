//! Decode bytecode into a typed register CFG. Static bindings have no run-time
//! representation. User calls expand into disjoint ranges of virtual registers.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const Value = @import("../../src/value.zig").Value;
const String = @import("../../src/string.zig").String;
const ir = @import("ir.zig");
const Id = ir.Id;
const Type = ir.Type;
const Op = ir.Operand;
const unsupported = error.UnsupportedOperation;
const Location = @import("lower.zig").Location;
fn operand(v: Value) !Op {
    if (v.isInt()) return .{ .int = v.asInt() };
    if (v.isFloat()) return .{ .float = v.asFloat() };
    if (v.isBool()) return .{ .boolean = v.asBool() };
    if (v.isNil()) return .nil;
    return unsupported;
}
fn text(v: Value) ![]const u8 {
    if (!v.isHeap() or v.heapType() != .string) return unsupported;
    return String.fromHeader(v.asHeap()).bytes();
}
fn reg(id: Id) Op {
    return .{ .reg = id };
}
fn builtin(b: ir.Builtin) Type {
    return .{ .kind = .builtin, .info = @backingInt(b) };
}
fn global(name: []const u8) !Type {
    inline for (.{ ir.Builtin.arg, .tonumber, .print, .io, .math, .string }) |b| if (std.mem.eql(u8, name, @tagName(b))) return builtin(b);
    if (std.mem.eql(u8, name, "assert")) return builtin(.assertion);
    if (std.mem.eql(u8, name, "error")) return builtin(.raise);
    return unsupported;
}
fn is(t: Type, b: ir.Builtin) bool {
    return t.kind == .builtin and t.info == @backingInt(b);
}
fn rel(r: bc.CmpRel) ir.Binary {
    return switch (r) {
        .lt => .lt,
        .gt => .gt,
        .le => .le,
        .ge => .ge,
        .eq => .eq,
    };
}
fn target(next: Id, delta: i32) Id {
    return @intCast(@as(i64, next) + delta);
}
pub const Return = struct {
    to: Id,
    dst: Id,
    want: u16,
    slots: []Type,
    frame: ?*const ir.Frame = null,
    count: ?usize = null,
    fn send(r: *Return, g: *ir.Graph, first: Id, values: []const Type) !void {
        const n = if (r.want == bc.all_results) values.len else r.want;
        if (n > r.slots.len or (r.count != null and r.count.? != n)) return error.UnsupportedResultCount;
        for (r.slots[0..n], 0..) |*slot, i| {
            const t = if (i < values.len) values[i] else Type{ .kind = .nil };
            slot.* = if (r.count == null) t else slot.join(t, g);
            if (slot.kind == .unknown) return unsupported;
            const k: Id = @intCast(i);
            if (t.tagged()) try g.add(.{ .copy = .{ .dst = r.dst + k, .src = if (i < values.len) reg(first + k) else .nil, .kind = t.kind } });
        }
        r.count = n;
    }
};
const env = @import("environment.zig");
const Closure = env.Closure;
const Capture = env.Capture;
pub const Builder = struct {
    graph: ir.Graph,
    at: *Location,
    strings: std.ArrayList([]const u8) = .empty,
    formats: std.ArrayList([]const ir.Inst) = .empty,
    closures: std.ArrayList(Closure) = .empty,
    inline_left: usize = 1536,
    globals: @import("globals.zig").Globals = .{},
    cells: usize = 0,
    fields: std.ArrayList(ir.Graph.Field) = .empty,
    shapes: std.AutoHashMapUnmanaged(Id, std.StringHashMapUnmanaged(Id)) = .empty,
    fn installed(self: *Builder, dst: Id, f: ir.Library) !Type {
        const g = &self.graph;
        if (!f.numeric()) g.functions = true;
        g.libraries |= @as(u64, 1) << @backingInt(f);
        try g.add(.{ .library = .{ .dst = dst, .function = f } });
        return f.value();
    }
    fn slot(self: *Builder, t: Type) !void {
        switch (t.kind) {
            .nil, .int, .float, .boolean, .numeric, .optional, .mixed, .string, .argument => {},
            .table => self.graph.general = true,
            .closure, .library => {
                self.graph.general = true;
                self.graph.functions = true;
            },
            else => return unsupported,
        }
    }
    fn container(self: *Builder, t: Type, id: Id, source: ?u16, read: bool) !Id {
        if (t.kind == .table) {
            if (t.info == 0xffffffff) self.graph.general = true;
            return t.info;
        }
        if (t.kind != .mixed and t.kind != .numeric and t.kind != .nil) return unsupported;
        const g = &self.graph;
        g.general = true;
        var info: []const u8 = "";
        if (source) |r| if (@import("../../src/bc_names.zig").originOf(self.at.proto, @intCast(self.at.pc), r)) |o| {
            info = try std.fmt.allocPrint(g.arena, " ({s} '{s}')", .{ @tagName(o.kind), o.name });
        };
        try g.add(.{ .check_table = .{ .src = id, .info = info, .read = read } });
        return 0xffffffff;
    }
    fn field(self: *Builder, owner: Id, name: []const u8) !Id {
        const g = &self.graph;
        const shape = try self.shapes.getOrPut(g.arena, owner);
        if (!shape.found_existing) shape.value_ptr.* = .empty;
        const entry = try shape.value_ptr.getOrPut(g.arena, name);
        if (!entry.found_existing) {
            const arr = if (g.general or owner == 0xffffffff) null else &g.ops.items[g.blocks.items[owner].first].array;
            entry.value_ptr.* = @intCast(self.fields.items.len);
            try self.fields.append(g.arena, .{ .owner = owner, .name = name, .slot = if (arr) |v| v.fields else 0 });
            if (arr) |v| v.fields += 1;
        }
        return entry.value_ptr.*;
    }
    pub fn build(self: *Builder, p: *const bc.Proto) !void {
        const g = &self.graph;
        const a = g.arena;
        try self.globals.collect(g, p, 0);
        try self.closures.append(a, .{ .proto = p, .captures = &.{} });
        _ = try self.frame(p, &.{}, &.{}, null, 0);
        g.fields = self.fields.items;
        if (!g.functions) {
            for (g.ops.items) |op| if (op == .environment and op.environment.target != null and op.environment.slots != 0) {
                g.functions = true;
                break;
            };
        }
        if (!g.functions) {
            for (g.ops.items) |*op| {
                if (op.* == .environment and op.environment.target != null and op.environment.slots == 0) {
                    const dst = op.environment.dst;
                    op.* = .{ .copy = .{ .dst = dst, .src = .{ .boolean = true } } };
                }
            }
            return;
        }
        g.general = true;
        var bodies: std.ArrayList(ir.Body) = .empty;
        var i: Id = 0;
        while (i < self.closures.items.len) : (i += 1) {
            const cl = self.closures.items[i];
            const child = cl.proto;
            const body = if (i == 0) g else blk: {
                const b = try a.create(Builder);
                b.* = .{ .graph = .{ .arena = a, .options = g.options, .body = i, .globals = g.globals, .general = true, .functions = true }, .at = self.at, .globals = self.globals, .closures = self.closures, .inline_left = 0 };
                const args = try a.alloc(Type, child.num_params);
                @memset(args, .{ .kind = .mixed });
                _ = try b.frame(child, args, cl.captures, null, 0);
                b.graph.fields = b.fields.items;
                g.libraries |= b.graph.libraries;
                self.closures = b.closures;
                break :blk &b.graph;
            };
            try bodies.append(a, .{ .graph = body, .name = child.name, .params = child.num_params, .registers = child.num_registers, .variadic = child.is_vararg });
        }
        for (bodies.items) |body| {
            body.graph.bodies = bodies.items;
            body.graph.libraries = g.libraries;
        }
    }
    fn comparisonOperand(self: *Builder, v: Value) !Op {
        if (!v.isHeap()) return operand(v);
        const id = try self.graph.regs(1);
        try self.graph.add(.{ .literal_string = .{ .dst = id, .bytes = try text(v) } });
        return reg(id);
    }
    fn output(self: *Builder, t: Type, id: Id) !void {
        const g = &self.graph;
        switch (t.kind) {
            .closure, .library, .table => {
                try self.slot(t);
                try g.add(.{ .print = .{ .src = id, .kind = .mixed } });
            },
            .formatted => for (self.formats.items[t.info]) |piece| try g.add(piece),
            .argument => try g.add(.{ .argument = @intCast(t.info) }),
            .string => try g.add(.{ .text = self.strings.items[t.info] }),
            .nil => try g.add(.{ .text = "nil" }),
            .int, .numeric, .float, .boolean, .optional, .mixed => try g.add(.{ .print = .{ .src = id, .kind = t.kind } }),
            else => return unsupported,
        }
    }
    fn format(self: *Builder, args: []const Type, base: Id, tail: bool) !Type {
        if (args.len == 0 or args[0].kind != .string) return unsupported;
        const fmt = self.strings.items[args[0].info];
        const g = &self.graph;
        var pieces: std.ArrayList(ir.Inst) = .empty;
        var pos: usize = 0;
        var arg: usize = 1;
        while (pos < fmt.len) {
            const start = pos;
            while (pos < fmt.len and fmt[pos] != '%') pos += 1;
            if (pos > start) try pieces.append(g.arena, .{ .text = fmt[start..pos] });
            if (pos == fmt.len) break;
            pos += 1;
            if (pos < fmt.len and fmt[pos] == '%') {
                pos += 1;
                try pieces.append(g.arena, .{ .text = "%" });
                continue;
            }
            if (arg >= args.len and !tail) return unsupported;
            if (arg < args.len and !args[arg].numeric() and args[arg].kind != .mixed) return unsupported;
            const precision = pos < fmt.len and fmt[pos] == '.';
            if (precision) pos += 1;
            if (pos < fmt.len and fmt[pos] == '0') return unsupported;
            var n: u16 = 0;
            while (pos < fmt.len and fmt[pos] -% '0' < 10) : (pos += 1) {
                n = n * 10 + (fmt[pos] - '0');
                if (n > 99) return unsupported;
            }
            if (pos == fmt.len) return unsupported;
            const general = fmt[pos] == 'g';
            if ((general and ((precision and n == 0) or n > 17 or (!precision and n != 0))) or (!general and (precision or fmt[pos] != 'd'))) return unsupported;
            const dst = try g.regs(2 + @max(@as(usize, 2), (@as(usize, n) + 15) / 16));
            try g.add(.{ .format = .{ .dst = dst, .src = if (arg < args.len) base + @as(Id, @intCast(arg)) else 0, .tail = if (arg >= args.len) @intCast(arg - args.len) else null, .guard = arg >= args.len or !args[arg].numeric(), .arg = @intCast(arg + 1), .precision = if (general) @intCast(if (n == 0) 6 else n) else 0, .width = if (general) 0 else @intCast(n) } });
            try pieces.append(g.arena, .{ .buffer = dst });
            pos += 1;
            arg += 1;
        }
        const index = self.formats.items.len;
        try self.formats.append(g.arena, pieces.items);
        return .{ .kind = .formatted, .info = @intCast(index) };
    }
    pub fn frame(self: *Builder, p: *const bc.Proto, args: []const Type, bindings: []const Capture, ret: ?*Return, depth: usize) anyerror!Id {
        if (p.num_params != args.len) return unsupported;
        const g = &self.graph;
        // Open calls may return beyond the bytecode's fixed register count.
        // Reserve a bounded tail only for frames which use this convention.
        var size: usize = p.num_registers;
        for (p.code) |ins| if (ins.op == .call and ins.c == bc.all_results) {
            size = @max(size, @as(usize, ins.a) + 64);
        };
        const base = try g.regs(size);
        var captures = bindings;
        if (g.body != 0 and ret == null and bindings.len != 0) {
            g.environment_home = try g.regs(1);
            _ = try g.reserve(1);
            captures = try env.unpack(g, g.environment_home.?, bindings);
            g.blocks.items[0] = .{ .end = g.ops.items.len, .term = .{ .jump = 1 } };
        }
        const start = try g.reserve(p.code.len);
        const scope = try env.Scope.init(g, p, &self.cells);
        const regs = try g.arena.alloc(Type, size);
        @memset(regs, .{ .kind = .unknown });
        @memcpy(regs[0..args.len], args);
        const incoming = try g.arena.alloc(?[]Type, p.code.len);
        @memset(incoming, null);
        // The linear decoder has not seen an incoming backedge at its
        // header. A table reassigned in the loop cannot keep its entry
        // layout, even when every individual constructor has fixed fields.
        const liveness = @import("../../src/bc_liveness.zig");
        const back = try g.arena.alloc(usize, p.code.len);
        @memset(back, 0);
        for (p.code, 0..) |op, pc| {
            for (liveness.successors(op, @intCast(pc), p.code.len)) |succ| {
                if (succ) |to| if (to <= pc) {
                    back[to] = @max(back[to], pc + 1);
                };
            }
        }
        var live = true;
        var skip_until: usize = 0;
        var top: ?usize = null;
        var dynamic = false;
        for (p.code, 0..) |ins, pc| {
            if (incoming[pc]) |row| {
                if (live) {
                    for (regs, row) |*t, v| t.* = t.join(v, g);
                } else @memcpy(regs, row);
                live = true;
            }
            if (!live) continue;
            if (back[pc] != 0) {
                try scope.checkHeader(p, pc, back[pc]);
                self.cells += p.num_registers;
                for (regs[0..p.num_registers], 0..) |*t, i| {
                    if (!t.tagged() or t.kind == .mixed) continue;
                    if (p.reg_live.available() and !p.reg_live.liveIn(@intCast(pc), @intCast(i))) continue;
                    for (p.code[pc..back[pc]], pc..) |op, pos| {
                        // The numeric loop publishes numeric control and
                        // induction values on both entry and backedges.
                        self.cells += 1;
                        if (op.op == .tfor_loop and i >= op.a and i < @as(usize, op.a) + 2) continue;
                        if (self.cells <= 1_000_000 and op.op == .for_loop and i >= op.a and i < @as(usize, op.a) + 4) continue;
                        if (self.cells > 1_000_000 or liveness.mayWrite(op, @intCast(pos), p.code.len, @intCast(i))) {
                            if (t.kind == .table) g.general = true;
                            if (t.kind == .closure) g.functions = true;
                            t.* = .{ .kind = .mixed };
                            break;
                        }
                    }
                }
            }
            self.at.* = .{ .proto = p, .pc = pc };
            const id = start + @as(Id, @intCast(pc));
            const next = id + 1;
            var block = ir.Block{ .frame = if (ret) |r| r.frame else null, .base = base, .live = if (p.reg_live.available()) p.reg_live.row(@intCast(pc)) else &.{}, .first = g.ops.items.len, .line = p.spans[pc].line, .term = .{ .jump = next } };
            const a = ins.a;
            const b = ins.b;
            const c = ins.c;
            const dst = base + a;
            try scope.enter(g, p, pc, base, regs);
            const after = g.ops.items.len;
            if (bc.arithFormOf(ins.op)) |form| {
                const op: ir.Binary = switch (form.base) {
                    .add => .add,
                    .sub => .sub,
                    .mul => .mul,
                    .div => .div,
                    .mod => .mod,
                    .idiv => .idiv,
                    .pow => .pow,
                    .band => .band,
                    .bor => .bor,
                    .bxor => .bxor,
                    .shl => .shl,
                    .shr => .shr,
                    .sar => .sar,
                    else => return unsupported,
                };
                const x = reg(base + b);
                const y = if (form.shape == .rr) reg(base + c) else try operand(p.constants[c]);
                if ((!regs[b].numeric() and regs[b].kind != .mixed) or (form.shape == .rr and !regs[c].numeric() and regs[c].kind != .mixed)) return unsupported;
                if (regs[b].kind == .numeric or regs[b].kind == .mixed) try g.add(.{ .check_number = .{ .src = base + b } });
                if (form.shape == .rr and (regs[c].kind == .numeric or regs[c].kind == .mixed)) try g.add(.{ .check_number = .{ .src = base + c } });
                if (ir.bitwise(op) and (regs[b].kind == .mixed or (form.shape == .rr and regs[c].kind == .mixed))) return unsupported;
                if (op == .pow and (form.shape != .rk or @import("power.zig").exponent(y) == null)) return error.UnsupportedExponent;
                const tx = regs[b].kind;
                const ty = if (form.shape == .rr) regs[c].kind else if (y == .int) ir.Kind.int else ir.Kind.float;
                const ints = tx == .int and ty == .int;
                regs[a] = .{ .kind = if (ir.bitwise(op)) .int else if (op == .div or op == .pow or tx == .float or ty == .float) .float else if (ints) .int else .numeric };
                try g.add(.{ .binary = .{ .dst = dst, .op = op, .left = if (form.shape == .kr) ty else tx, .right = if (form.shape == .kr) tx else ty, .x = if (form.shape == .kr) y else x, .y = if (form.shape == .kr) x else y } });
            } else if (bc.condBranchOf(ins, pc)) |br| {
                const dest: Id = start + @as(Id, @intCast(br.target));
                const yes = if (br.on_true) dest else next;
                const no = if (br.on_true) next else dest;
                if (br.cond == .compare and bc.cmpBranchOf(ins.op).?.rel != .eq) {
                    if (bc.cmpConstant(ins, p)) |k| if (!k.isNumber()) return unsupported;
                    if (!regs[b].numeric() and regs[b].kind != .mixed) return unsupported;
                    if (regs[b].kind == .numeric or regs[b].kind == .mixed) try g.add(.{ .check_number = .{ .src = base + b, .comparison = true } });
                    if (bc.cmpConstant(ins, p) == null) {
                        if (!regs[c].numeric() and regs[c].kind != .mixed) return unsupported;
                        if (regs[c].kind == .numeric or regs[c].kind == .mixed) try g.add(.{ .check_number = .{ .src = base + c, .comparison = true, .right = true } });
                    }
                }
                if (br.cond == .compare and (!regs[b].tagged() or (bc.cmpConstant(ins, p) == null and !regs[c].tagged()))) return unsupported;
                if (br.cond == .compare and (regs[b].kind == .closure or (bc.cmpConstant(ins, p) == null and regs[c].kind == .closure))) g.functions = true;
                const condition: ir.Test = switch (br.cond) {
                    .compare => .{ .compare = .{ .op = rel(bc.cmpBranchOf(ins.op).?.rel), .x = reg(base + b), .y = if (bc.cmpConstant(ins, p)) |v| try self.comparisonOperand(v) else reg(base + c) } },
                    .truthy => .{ .truth = dst },
                    .not_nil => .{ .present = dst },
                };
                if (br.cond != .compare and !regs[a].tagged()) {
                    if (regs[a].kind == .unknown) return unsupported;
                    block.term = .{ .jump = yes };
                } else block.term = .{ .branch = .{ .condition = condition, .yes = yes, .no = no } };
            } else if (bc.eqFormOf(ins.op)) |form| {
                if (!regs[b].tagged() or (bc.eqConstant(ins, p) == null and !regs[c].tagged())) return unsupported;
                if (regs[b].kind == .closure or (bc.eqConstant(ins, p) == null and regs[c].kind == .closure)) g.functions = true;
                try g.add(.{ .binary = .{ .dst = dst, .x = reg(base + b), .y = if (bc.eqConstant(ins, p)) |v| try self.comparisonOperand(v) else reg(base + c), .op = if (form.negate) .ne else .eq } });
                regs[a] = .{ .kind = .boolean };
            } else switch (ins.op) {
                .load_int, .load_const, .load_bool, .load_nil => {
                    const v = switch (ins.op) {
                        .load_const => p.constants[b],
                        .load_int => Value.int(ins.aux),
                        .load_bool => Value.boolean(b != 0),
                        else => Value.nil(),
                    };
                    if (v.isHeap()) {
                        regs[a] = .{ .kind = .string, .info = @intCast(self.strings.items.len) };
                        try self.strings.append(g.arena, try text(v));
                        try g.add(.{ .literal_string = .{ .dst = dst, .bytes = try text(v) } });
                    } else {
                        const src = try operand(v);
                        regs[a] = switch (src) {
                            .int => |i| .{ .kind = .int, .literal = i },
                            .float => .{ .kind = .float },
                            .boolean => .{ .kind = .boolean },
                            .nil => .{ .kind = .nil },
                            else => unreachable,
                        };
                        try g.add(.{ .copy = .{ .dst = dst, .src = src, .kind = regs[a].kind } });
                    }
                },
                .move => {
                    regs[a] = regs[b];
                    if (regs[b].tagged()) try g.add(.{ .copy = .{ .dst = dst, .src = reg(base + b), .kind = regs[b].kind } });
                },
                .lt, .le, .gt, .ge => {
                    if ((!regs[b].numeric() and regs[b].kind != .mixed) or (!regs[c].numeric() and regs[c].kind != .mixed)) return unsupported;
                    if (regs[b].kind == .numeric or regs[b].kind == .mixed) try g.add(.{ .check_number = .{ .src = base + b, .comparison = true } });
                    if (regs[c].kind == .numeric or regs[c].kind == .mixed) try g.add(.{ .check_number = .{ .src = base + c, .comparison = true, .right = true } });
                    const op: ir.Binary = switch (ins.op) {
                        .lt => .lt,
                        .le => .le,
                        .gt => .gt,
                        .ge => .ge,
                        else => unreachable,
                    };
                    try g.add(.{ .binary = .{ .dst = dst, .x = reg(base + b), .y = reg(base + c), .op = op } });
                    regs[a] = .{ .kind = .boolean };
                },
                .neg, .bnot => {
                    if (!regs[b].numeric() and regs[b].kind != .mixed) return unsupported;
                    if (regs[b].kind == .numeric or regs[b].kind == .mixed) try g.add(.{ .check_number = .{ .src = base + b } });
                    const invert = ins.op == .bnot;
                    if (invert and regs[b].kind == .mixed) return unsupported;
                    regs[a] = .{ .kind = if (invert) .int else regs[b].kind };
                    try g.add(.{ .binary = .{ .dst = dst, .x = reg(base + b), .y = .{ .int = -1 }, .op = if (invert) .bxor else .neg } });
                },
                .not => {
                    if (!regs[b].tagged()) return unsupported;
                    regs[a] = .{ .kind = .boolean };
                    try g.add(.{ .logical_not = .{ .dst = dst, .src = base + b } });
                },
                .concat => {
                    const first = g.ops.items.len;
                    for ([_]Id{ base + b, base + c }) |r| {
                        const t = regs[r - base];
                        if (t.numeric()) {
                            const copy = try g.regs(1);
                            try g.add(.{ .copy = .{ .dst = copy, .src = reg(r) } });
                        } else if (t.kind != .string) return unsupported;
                    }
                    var pieces = try g.arena.alloc(ir.Inst, 2);
                    var cursor = first;
                    for ([_]Id{ base + b, base + c }, 0..) |r, i| {
                        const t = regs[r - base];
                        if (t.numeric()) {
                            pieces[i] = .{ .print = .{ .src = g.ops.items[cursor].copy.dst, .kind = t.kind } };
                            cursor += 1;
                        } else pieces[i] = .{ .text = self.strings.items[t.info] };
                    }
                    regs[a] = .{ .kind = .formatted, .info = @intCast(self.formats.items.len) };
                    try self.formats.append(g.arena, pieces);
                },
                .get_global => {
                    const name = try text(p.constants[b]);
                    if (try self.globals.read(g, name, dst)) |t| {
                        regs[a] = t;
                    } else if (@import("globals.zig").library(name)) |f| {
                        regs[a] = try self.installed(dst, f);
                    } else regs[a] = try global(name);
                },
                .set_global, .def_global => try self.globals.write(g, try text(p.constants[b]), dst, regs[a], ins.op == .def_global, g.body == 0 and depth == 0 and id >= skip_until),
                .get_field => {
                    const key = try text(p.constants[c]);
                    if (regs[b].kind != .builtin) {
                        const owner = try self.container(regs[b], base + b, b, true);
                        const field_id = try self.field(owner, key);
                        try g.add(.{ .get_field = .{ .dst = dst, .table = base + b, .owner = owner, .field = field_id } });
                        regs[a] = .{ .kind = .mixed };
                    } else if (is(regs[b], .math)) {
                        const f = @import("math.zig").field(key) orelse return unsupported;
                        regs[a] = try self.installed(dst, f);
                    } else regs[a] = if (is(regs[b], .io) and std.mem.eql(u8, key, "write")) builtin(.write) else if (is(regs[b], .string) and std.mem.eql(u8, key, "format")) builtin(.format) else return unsupported;
                },
                .get_index => {
                    if (is(regs[b], .math) and regs[c].kind == .string) {
                        const f = @import("math.zig").field(self.strings.items[regs[c].info]) orelse return unsupported;
                        regs[a] = try self.installed(dst, f);
                    } else if (is(regs[b], .arg)) {
                        const key = regs[c].literal orelse return unsupported;
                        if (key < 1 or key > 65535) return unsupported;
                        regs[a] = .{ .kind = .argument, .info = @intCast(key) };
                        try g.add(.{ .read_arg = .{ .dst = dst, .index = @intCast(key) } });
                    } else {
                        const owner = try self.container(regs[b], base + b, b, true);
                        try self.slot(regs[c]);
                        if (!regs[c].numeric() and regs[c].kind != .nil) g.general = true;
                        try g.add(.{ .load = .{ .dst = dst, .table = base + b, .index = reg(base + c), .owner = owner, .integer_key = regs[c].kind == .int, .non_string_key = regs[c].kind != .string and regs[c].kind != .argument and regs[c].kind != .mixed } });
                        regs[a] = .{ .kind = if (g.general) .mixed else .numeric };
                    }
                },
                .get_index2, .set_index2 => {
                    const store = ins.op == .set_index2;
                    const tab = if (store) a else b;
                    const key = if (store) b else c;
                    const extra: u16 = @intCast(ins.aux);
                    const owner = try self.container(regs[tab], base + tab, tab, true);
                    try self.slot(regs[key]);
                    try self.slot(regs[extra]);
                    g.general = true;
                    const tmp = try g.regs(1);
                    try g.add(.{ .load = .{ .table = base + tab, .index = reg(base + key), .dst = tmp, .owner = owner, .integer_key = regs[key].kind == .int, .non_string_key = regs[key].kind != .string and regs[key].kind != .argument and regs[key].kind != .mixed } });
                    _ = try self.container(.{ .kind = .mixed }, tmp, null, !store);
                    if (store) {
                        try self.slot(regs[c]);
                        try g.add(.{ .store = .{ .table = tmp, .index = reg(base + c), .value = reg(base + extra), .owner = 0xffffffff, .integer_key = regs[c].kind == .int } });
                    } else {
                        try g.add(.{ .load = .{ .table = tmp, .index = reg(base + extra), .dst = dst, .owner = 0xffffffff, .integer_key = regs[extra].kind == .int, .non_string_key = regs[extra].kind != .string and regs[extra].kind != .argument and regs[extra].kind != .mixed } });
                        regs[a] = .{ .kind = .mixed };
                    }
                },
                .new_table => {
                    regs[a] = .{ .kind = .table, .info = id };
                    try g.add(.{ .array = .{ .dst = dst, .size = 0, .header = try g.regs(2) } });
                },
                .set_field => {
                    const owner = try self.container(regs[a], dst, a, false);
                    try self.slot(regs[c]);
                    const field_id = try self.field(owner, try text(p.constants[b]));
                    try g.add(.{ .set_field = .{ .table = dst, .owner = owner, .field = field_id, .src = base + c } });
                },
                .set_index => {
                    const owner = try self.container(regs[a], dst, a, false);
                    try self.slot(regs[b]);
                    try self.slot(regs[c]);
                    if (!regs[b].numeric() or (!regs[c].numeric() and regs[c].kind != .boolean)) g.general = true;
                    try g.add(.{ .store = .{ .table = dst, .owner = owner, .key = regs[b].literal, .boolean = regs[c].kind == .boolean, .integer_key = regs[b].kind == .int, .index = reg(base + b), .value = reg(base + c) } });
                },
                .set_list => {
                    if (regs[c].kind != .table) return unsupported;
                    const prefix = if (b == bc.all_results) (top orelse return unsupported) - a else b;
                    for (regs[a..][0..prefix]) |t| {
                        try self.slot(t);
                        if (!t.numeric() and t.kind != .boolean) g.general = true;
                    }
                    for (0..prefix) |i| try g.add(.{ .store = .{ .table = base + c, .owner = regs[c].info, .list = true, .boolean = regs[a + i].kind == .boolean, .index = .{ .int = ins.aux + @as(i64, @intCast(i)) }, .value = reg(dst + @as(Id, @intCast(i))) } });
                    if (b == bc.all_results and dynamic) {
                        g.general = true;
                        try g.add(.{ .store_tail = .{ .table = base + c, .first = dst + @as(Id, @intCast(prefix)), .start = ins.aux + @as(i32, @intCast(prefix)), .index = try g.regs(1), .tmp = try g.regs(1) } });
                        dynamic = false;
                    }
                },
                .len => {
                    if (!regs[b].tagged()) return unsupported;
                    if (regs[b].kind != .table or regs[b].info == 0xffffffff) g.general = true;
                    try g.add(.{ .len = .{ .dst = dst, .table = base + b, .owner = if (regs[b].kind == .table) regs[b].info else 0xffffffff } });
                    regs[a] = .{ .kind = .int };
                },
                .jmp, .tfor_prep => {
                    // Without metatables only nil and false are closable.
                    if (ins.op == .tfor_prep and regs[a + 4].kind != .nil) {
                        if (!regs[a + 4].tagged()) return unsupported;
                        try g.add(.{ .check_close = dst + 4 });
                    }
                    block.term = .{ .jump = target(next, ins.aux) };
                },
                .close => {},
                .itern => try @import("iteration.zig").step(self, block, regs, a, c),
                .tfor_loop => {
                    // The hidden control is dead on exit. Publish before
                    // branching so false continues and only nil terminates.
                    try g.add(.{ .copy = .{ .dst = dst + 2, .src = reg(dst + 3) } });
                    regs[a + 2] = regs[a + 3];
                    block.term = .{ .branch = .{ .condition = .{ .present = dst + 3 }, .yes = target(next, ins.aux), .no = next } };
                },
                .loop, .close_upvalues => {},
                .for_prep, .for_loop => {
                    for (regs[a..][0..3], 0..) |t, i| {
                        if (t.kind == .mixed) try g.add(.{ .check_number = .{ .src = dst + @as(Id, @intCast(i)) } }) else if (!t.numeric()) return unsupported;
                    }
                    const advance = ins.op == .for_loop;
                    const other = target(next, ins.aux);
                    block.term = .{ .counted = .{ .base = dst, .initial = regs[a].literal, .step = regs[a + 2].literal, .limit = regs[a + 1].literal, .advance = advance, .integral = regs[a].kind == .int and regs[a + 2].kind == .int, .body = if (advance) other else next, .done = if (advance) next else other + 1 } };
                    regs[a].literal = null;
                    regs[a + 3] = .{ .kind = if (regs[a].kind == .int and regs[a + 2].kind == .int) .int else .numeric };
                },
                .closure => {
                    const child = p.protos[b];
                    const up = try g.arena.alloc(Capture, child.upvalues.len);
                    for (child.upvalues, up) |desc, *t| {
                        t.* = if (desc.in_stack) try scope.capture(pc, desc.index, regs[desc.index]) else captures[desc.index];
                    }
                    regs[a] = .{ .kind = .closure, .info = @intCast(self.closures.items.len) };
                    try self.closures.append(g.arena, .{ .proto = child, .captures = up });
                    try env.bind(g, dst, regs[a].info, up);
                },
                .get_upval => switch (captures[b]) {
                    .builtin => |t| regs[a] = if (t.kind == .library) try self.installed(dst, @fromBackingInt(@intCast(t.info))) else t,
                    .cell => |cell| {
                        try g.add(.{ .get_slot = .{ .dst = dst, .env = cell.home, .origin = cell.origin } });
                        regs[a] = .{ .kind = .mixed };
                    },
                },
                .set_upval => {
                    if (captures[b] != .cell or !regs[a].tagged()) return error.UnsupportedCapture;
                    if (regs[a].kind == .closure) g.functions = true;
                    try g.add(.{ .put_slot = .{ .src = dst, .env = captures[b].cell.home, .origin = captures[b].cell.origin } });
                },
                .vararg_first, .vararg_len, .vararg_get => {
                    try g.add(.{ .vararg = .{ .dst = dst, .index = if (ins.op == .vararg_get) base + b else null, .length = ins.op == .vararg_len } });
                    regs[a] = .{ .kind = if (ins.op == .vararg_len) .int else .mixed };
                },
                .vararg_spread => {
                    try g.add(.{ .spread = dst });
                    dynamic = true;
                    top = a;
                },
                .call => {
                    const end = if (b == bc.all_results) top orelse return unsupported else @as(usize, a) + 1 + b;
                    const params = regs[a + 1 .. end];
                    const callee = regs[a];
                    const tail = b == bc.all_results and dynamic;
                    top = null;
                    dynamic = false;
                    if (tail and callee.kind == .builtin and !is(callee, .print) and !is(callee, .format)) return unsupported;
                    if (is(callee, .print) or is(callee, .write)) {
                        if (c != 0) return unsupported;
                        for (params, 0..) |t, i| {
                            if (is(callee, .write) and !(t.numeric() or t.kind == .string or t.kind == .formatted)) return unsupported;
                            if (i != 0 and is(callee, .print)) try g.add(.{ .text = "\t" });
                            try self.output(t, dst + 1 + @as(Id, @intCast(i)));
                        }
                        if (tail) try g.add(.{ .print_tail = .{ .first = base + @as(Id, @intCast(end)), .tab = params.len != 0, .tmp = try g.regs(1) } });
                        if (is(callee, .print)) try g.add(.{ .text = "\n" });
                    } else if (is(callee, .assertion)) {
                        if (c != 0 or params.len != 1 or !params[0].tagged()) return unsupported;
                        try g.add(.{ .assertion = dst + 1 });
                    } else if (is(callee, .raise)) {
                        if (c != 0 or params.len != 1 or (params[0].kind != .formatted and params[0].kind != .string)) return unsupported;
                        try g.add(.error_start);
                        try self.output(params[0], dst + 1);
                        try g.add(.error_end);
                    } else if (callee.kind == .library and callee.info == @backingInt(ir.Library.floor) and !tail and params.len == 1 and params[0].numeric() and (c == 1 or c == bc.all_results)) {
                        if (c == bc.all_results) top = @as(usize, a) + 1;
                        try g.add(.{ .floor = .{ .dst = dst, .src = dst + 1 } });
                        regs[a] = .{ .kind = .numeric };
                    } else if (is(callee, .format)) {
                        const value = try self.format(params, dst + 1, tail);
                        if (tail) try g.add(.clear_tail);
                        regs[a] = value;
                    } else if (is(callee, .tonumber)) {
                        if (params.len != 1 or params[0].kind != .argument) return unsupported;
                        try g.add(.{ .parse = .{ .dst = dst, .index = @intCast(params[0].info) } });
                        regs[a] = .{ .kind = .optional };
                    } else if (callee.kind == .closure or callee.kind == .library or callee.kind == .mixed) {
                        const calls = @import("calls.zig");
                        if (!tail and calls.canInline(self, callee, c, depth)) {
                            const count = try calls.expand(self, callee, params, regs[a..], dst, c, id, block, depth);
                            @import("roots.zig").trimReloads(g, g.blocks.items[id], after);
                            if (c == bc.all_results) top = @as(usize, a) + count;
                            continue;
                        }
                        // Math always returns one number on success, even in
                        // open position. Keep that result in the fixed prefix
                        // through an inline return rather than losing its span.
                        const single = callee.kind == .library and @as(ir.Library, @fromBackingInt(@intCast(callee.info))).numeric();
                        try calls.invoke(self, callee, params, regs[a..], dst, if (single and c == bc.all_results) 1 else c, tail, block);
                        if (c == bc.all_results) {
                            dynamic = !single;
                            top = @as(usize, a) + @intFromBool(single);
                        }
                    } else return unsupported;
                    if (callee.kind == .builtin) {
                        if (c == bc.all_results) top = @as(usize, a) + 1 else if (c > 1) return unsupported;
                    }
                },
                .ret, .ret_close, .halt => {
                    if (ret) |r| {
                        const end = if (b == bc.all_results) top orelse return unsupported else @as(usize, a) + b;
                        if (end < a or end > regs.len) return unsupported;
                        try r.send(g, dst, regs[a..end]);
                        block.term = .{ .jump = r.to };
                    } else if (g.body != 0) {
                        const fixed: Id = if (b == bc.all_results) @intCast((top orelse return unsupported) - a) else b;
                        for (regs[a..][0..fixed]) |t| if (!t.tagged()) return unsupported;
                        try g.add(.{ .give = .{ .kind = if (fixed != 0) regs[a].kind else .unknown, .first = dst, .count = if (b == bc.all_results and dynamic) ir.open else @intCast(fixed), .fixed = fixed } });
                        block.term = .unreachable_block;
                    } else block.term = .exit;
                    live = false;
                },
                else => return unsupported,
            }
            try scope.leave(g, p, pc, base, regs);
            block.end = g.ops.items.len;
            @import("roots.zig").trimReloads(g, block, after);
            g.blocks.items[id] = block;
            const edge: ?Id = switch (block.term) {
                .jump => |j| if (live and j != next) j else null,
                .branch => |v| if (v.yes == next) v.no else v.yes,
                .counted => |v| if (!v.advance) v.done else null,
                else => null,
            };
            if (edge) |e| {
                if (e > id) {
                    skip_until = @max(skip_until, e);
                    self.cells += regs.len;
                    const refine = block.term == .branch and block.term.branch.condition == .truth and regs[a].kind == .optional;
                    if (refine) regs[a] = .{ .kind = if (block.term.branch.yes == e) .numeric else .nil };
                    const row = &incoming[e - start];
                    if (row.*) |old| {
                        for (old, regs) |*t, v| t.* = t.join(v, g);
                    } else row.* = try g.arena.dupe(Type, regs);
                    if (refine) regs[a] = .{ .kind = if (block.term.branch.yes == e) .nil else .numeric };
                }
                if (block.term == .jump) {
                    live = false;
                    // The preheader jumps over the body to the step. Seed
                    // the body types from its results, not stale temporaries.
                    if (bc.loopExtentFor(p, @intCast(pc + 1))) |loop| {
                        if (loop.back_edge_op == .tfor_loop) {
                            const step = p.code[loop.back_edge_pc - 1];
                            @memset(regs[step.a + 2 ..][0 .. step.c + 1], .{ .kind = .mixed });
                            live = true;
                        }
                    }
                }
            }
        }
        if (ret == null) {
            var prefix: Id = 0;
            for (g.ops.items) |op| switch (op) {
                .invoke => |c| if (c.args.count == ir.open) {
                    prefix = @max(prefix, c.args.fixed);
                },
                .give => |r| if (r.count == ir.open) {
                    prefix = @max(prefix, r.fixed);
                },
                else => {},
            };
            _ = try g.regs(prefix);
        }
        return start;
    }
};
