//! Emit from verified plans only. Coalesce SSA edge arguments back into
//! their original register homes. Calls are bounded, context-specific plans.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const arith = @import("cli_arith.zig");
const Bodies = @import("cli_arith_ops.zig").Bodies;
const q = @import("dense_loop_proof.zig");
const num = @import("dense_loop_number.zig");
const alloc = @import("dense_alloc.zig");
const storage = @import("dense_loop_storage.zig");
const cmp = @import("dense_loop_compare.zig");
const A = x.Assembler;
const L = x.Label;
const Plan = q.Plan;
const Options = @import("passes.zig").Options;
const Literal = struct { label: L, bytes: []const u8 };
fn copy(a: *A, dst: i32, src: i32) !void {
    try a.movRegMem(.rax, .rbp, src);
    try a.movRegMem(.rdx, .rbp, src + 8);
    try save(a, dst);
}
fn save(a: *A, dst: i32) !void {
    try a.movMemReg(.rbp, dst, .rax);
    try a.movMemReg(.rbp, dst + 8, .rdx);
}
fn immediate(a: *A, dst: i32, bits: i64, tag: i32) !void {
    try a.movRegImm64(.rax, bits);
    try a.movMemReg(.rbp, dst, .rax);
    try a.movMemImm32(.rbp, dst + 8, tag);
}
const Cache = @import("dense_loop_registers.zig").Cache;
const Emitter = struct {
    cache: Cache = .{},
    a: *A,
    ctx: *q.Context,
    path: []const u8,
    print: rt.Labels,
    l: cli.Labels,
    mem: alloc.Labels,
    errors: [num.messages.len]L,
    classify: L,
    compare: L,
    show: L,
    finish: L,
    bodies: Bodies = .{},
    parses: bool = false,
    missing: bool = false,
    key_errors: bool = false,
    trace: @import("dense_loop_trace.zig").Trace = .{},
    compares: bool = false,
    literals: std.ArrayList(Literal) = .empty,
    literal_bytes: usize = 0,
    cloned_bytes: usize = 0,
    fn literal(e: *Emitter, bytes: []const u8) !L {
        // Do not duplicate an arbitrarily large aliased literal per call.
        e.literal_bytes +|= bytes.len;
        if (e.literal_bytes > 2 * 1024 * 1024) return error.OutOfMemory;
        const label = try e.a.label();
        try e.literals.append(e.ctx.mem, .{ .label = label, .bytes = bytes });
        return label;
    }
    fn call(e: *Emitter, plan: *Plan, pc: u32) std.mem.Allocator.Error!void {
        const a = e.a;
        const g = plan.graph;
        const i = g.p.code[pc];
        const n = g.nodes[pc];
        const dst = plan.reg(i.a);
        switch (plan.values[n.a].special) {
            .print => {
                for (n.tail, 0..) |id, k| {
                    if (k != 0) try rt.call(a, e.print.tab);
                    const f = plan.values[id];
                    const src = plan.reg(i.a + 1 + @as(u16, @intCast(k)));
                    if (f.special == .literal) {
                        try cli.span(a, try e.literal(f.text), f.text.len);
                        try rt.call(a, e.print.span);
                    } else {
                        try a.movRegMem(.rdi, .rbp, src);
                        try a.movRegMem(.rdx, .rbp, src + 8);
                        try rt.call(a, if (f.mask & q.boolean != 0) e.show else e.l.show);
                    }
                }
                try rt.call(a, e.print.line);
            },
            .tonumber => {
                const input = plan.values[n.tail[0]];
                if (input.special == .none) return copy(a, dst, plan.reg(i.a + 1));
                e.parses = true;
                const base = plan.info[pc].radix;
                try a.movRegImm32(.rdx, base);
                if (input.special == .literal) {
                    try cli.argument(a, try e.literal(input.text), input.text.len);
                    try rt.call(a, e.l.parse);
                } else if (input.exact.? == 0) {
                    try cli.argument(a, e.l.path, e.path.len);
                    try rt.call(a, e.l.parse);
                } else {
                    if (base != 0) {
                        e.missing = true;
                        try a.movRegImm32(.rcx, plan.info[pc].line);
                    }
                    try a.movRegImm64(.rdi, input.exact.?);
                    try rt.call(a, e.l.argv);
                }
                try save(a, dst);
            },
            .closure => {
                const child = plan.info[pc].child.?;
                const start = a.code.items.len;
                for (n.tail, 0..) |_, k| try copy(a, child.reg(@intCast(k)), plan.reg(i.a + 1 + @as(u16, @intCast(k))));
                const done = try a.label();
                try e.body(child, done, dst);
                if (plan.graph.p.main_chunk) e.cloned_bytes +|= a.code.items.len - start;
                if (e.cloned_bytes > 65536) return error.OutOfMemory;
                a.bind(done);
            },
            .floor => try e.apply(plan, pc),
            else => unreachable,
        }
    }
    fn apply(e: *Emitter, plan: *Plan, pc: u32) !void {
        const a = e.a;
        const g = plan.graph;
        const i = g.p.code[pc];
        const n = g.nodes[pc];
        const line = plan.info[pc].line;
        const form = bc.arithFormOf(i.op);
        const code: arith.Code = if (form) |f| switch (f.base) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .idiv => .idiv,
            .mod => .mod,
            else => unreachable,
        } else if (i.op == .neg) .neg else .floor;
        const left = if (i.op == .call) i.a + 1 else i.b;
        const reverse = form != null and form.?.shape == .kr;
        const lhs = plan.values[if (i.op == .call) n.tail[0] else n.b].kind();
        var rhs: arith.Kind = .dynamic;
        try e.cache.load(a, if (reverse) .rcx else .rsi, plan.reg(left));
        if (lhs == .dynamic) try a.movRegMem(if (reverse) .r8 else .rdx, .rbp, plan.reg(left) + 8);
        if (form) |f| {
            if (f.shape == .rr) {
                rhs = plan.values[n.c].kind();
                try e.cache.load(a, .rcx, plan.reg(i.c));
                if (rhs == .dynamic) try a.movRegMem(.r8, .rbp, plan.reg(i.c) + 8);
            } else {
                const v = g.p.constants[i.c];
                rhs = if (v.isInt()) .integer else .float;
                try a.movRegImm64(if (reverse) .rsi else .rcx, if (v.isInt()) v.asInt() else @bitCast(v.asFloat()));
            }
        }
        if (lhs == .integer and rhs == .integer and (code == .add or code == .sub or code == .mul)) {
            switch (code) {
                .add => try a.addRegReg(.rsi, .rcx),
                .sub => try a.subRegReg(.rsi, .rcx),
                .mul => try a.imulRegReg(.rsi, .rcx),
                else => unreachable,
            }
            try a.movRegReg(.rax, .rsi);
            try a.movMemReg(.rbp, plan.reg(i.a), .rax);
            try a.movMemImm32(.rbp, plan.reg(i.a) + 8, 1);
            return;
        }
        try a.movRegImm32(.r11, line);
        try e.bodies.call(a, .{ .code = code, .left = .{ .kind = if (reverse) rhs else lhs }, .right = .{ .kind = if (reverse) lhs else rhs }, .line = line });
        try save(a, plan.reg(i.a));
    }
    fn body(e: *Emitter, plan: *Plan, done: L, result: ?i32) std.mem.Allocator.Error!void {
        const a = e.a;
        const g = plan.graph;
        const p = g.p;
        const labels = try e.ctx.mem.alloc(L, p.code.len);
        for (labels) |*label| label.* = try a.label();
        for (p.code, 0..) |ins, k| {
            if (!p.dom.reachable(@intCast(k))) continue;
            if (ins.op == .call or ins.op == .for_prep or ins.op == .set_index or ins.op == .set_list or ins.op == .neg or bc.arithFormOf(ins.op) != null or bc.cmpBranchOf(ins.op) != null or ins.op == .lt or ins.op == .le or ins.op == .ge or ins.op == .gt)
                plan.info[k].line = try e.trace.token(a, e.ctx, e.path, plan, @intCast(k), &e.literal_bytes);
        }
        var skip_until: usize = 0;
        for (p.code, 0..) |i, k| {
            if (k < skip_until) continue;
            const pc: u32 = @intCast(k);
            a.bind(labels[pc]);
            if (!p.dom.reachable(pc)) continue;
            const n = g.nodes[pc];
            const info = plan.info[pc];
            const dst = plan.reg(i.a);
            for (e.ctx.sites[0..e.ctx.count]) |s| if (s.owner == plan) {
                if (g.nodes[s.pc].owner) |h| {
                    if (h + 2 + @as(u32, @intCast(p.code[h].aux)) == pc or (i.op == .for_loop and h == n.owner)) try storage.release(a, e.mem, s);
                }
            };
            if (bc.condBranchOf(i, pc)) |branch| {
                if (branch.cond == .compare) {
                    e.compares = true;
                    try cmp.compare(a, plan, pc, e.compare, &e.errors);
                    try a.cmpRegImm32(.rax, 0);
                } else try cmp.truth(a, dst, branch.cond == .not_nil);
                try a.jcc(if (branch.on_true) .ne else .e, labels[@intCast(branch.target)]);
                continue;
            }
            switch (i.op) {
                .ret, .halt => {
                    if (result) |slot| {
                        for (0..plan.wanted) |j| {
                            const delta: i32 = @intCast(j * 16);
                            if (j < n.tail.len) try copy(a, slot + delta, dst + delta) else try immediate(a, slot + delta, 0, 0);
                        }
                        if (plan.repeated) for (e.ctx.sites[0..e.ctx.count]) |s| {
                            if (s.owner == plan) try storage.release(a, e.mem, s);
                        };
                    }
                    try a.jmp(done);
                },
                .jmp => try a.jmp(labels[@intCast(@as(i64, pc) + 1 + i.aux)]),
                .closure, .get_global, .close_upvalues => {},
                .move => {
                    try e.cache.load(a, .rax, plan.reg(i.b));
                    try a.movRegMem(.rdx, .rbp, plan.reg(i.b) + 8);
                    try save(a, dst);
                },
                .load_int => try immediate(a, dst, i.aux, 1),
                .load_nil => try immediate(a, dst, 0, 0),
                .load_bool => try immediate(a, dst, i.b, 3),
                .load_const => {
                    const v = p.constants[i.b];
                    if (v.isInt()) try immediate(a, dst, v.asInt(), 1) else if (v.isFloat()) try immediate(a, dst, @bitCast(v.asFloat()), 2) else if (v.isBool()) try immediate(a, dst, @intFromBool(v.asBool()), 3) else try immediate(a, dst, 0, if (v.isNil()) 0 else 4);
                },
                .new_table => {
                    try storage.init(a, e.ctx.sites[info.site.?], dst);
                    for (e.ctx.fields[0..e.ctx.field_count]) |field| if (field.site == info.site.?) try a.movMemImm32(.rbp, field.offset + 8, 0);
                },
                .get_upval => try copy(a, dst, info.field),
                .get_field => if (info.field != 0) try copy(a, dst, info.field) else if (info.bits) |bits| try immediate(a, dst, bits, if (plan.values[n.out].mask == q.int) 1 else 2),
                .set_field => try copy(a, info.field, plan.reg(i.c)),
                .set_list => try storage.list(a, e.ctx, plan, pc, e.mem, e.errors[4]),
                .get_index => if (info.field != 0) try copy(a, dst, info.field) else if (info.bits) |bits| try immediate(a, dst, bits, if (plan.values[n.out].mask == q.int) 1 else 2) else if (plan.values[n.b].special == .arg) try immediate(a, dst, 0, 4) else try storage.read(a, plan, pc, e.cache),
                .set_index => if (info.field != 0) try copy(a, info.field, plan.reg(i.c)) else {
                    if ((info.copy or info.checked) and plan.values[n.b].mask != q.int) e.key_errors = true;
                    try storage.write(a, e.ctx, plan, pc, e.mem, e.errors[4], .{ e.errors[8], e.errors[9] }, e.cache);
                },
                .len => {
                    try a.movRegMem(.rax, .rbp, plan.reg(i.b));
                    try a.movRegMem(.rax, .rax, alloc.length);
                    try a.movMemReg(.rbp, dst, .rax);
                    try a.movMemImm32(.rbp, dst + 8, 1);
                },
                .call => try e.call(plan, pc),
                .not => {
                    try cmp.truth(a, plan.reg(i.b), false);
                    try a.setcc(.e, .rax);
                    try a.movzxRegReg8(.rax, .rax);
                    try a.movMemReg(.rbp, dst, .rax);
                    try a.movMemImm32(.rbp, dst + 8, 3);
                },
                .for_prep, .for_loop => {
                    const prep = i.op == .for_prep;
                    const h = if (prep) pc else n.owner.?;
                    const head = g.nodes[h];
                    const exit = labels[h + 2 + @as(u32, @intCast(p.code[h].aux))];
                    if (prep) {
                        try alloc.address(a, .rdi, dst);
                        try a.movRegImm32(.r11, plan.info[pc].line);
                        try rt.call(a, e.classify);
                        try a.cmpRegImm32(.rax, 0);
                        try a.jcc(.e, exit);
                    }
                    if (!prep and e.cache.header == h) {
                        try a.addRegMem(.rbx, .rbp, dst + 32);
                        try a.jcc(.o, exit);
                        if (plan.values[head.c].exact) |step| {
                            try a.cmpRegMem(.rbx, .rbp, dst + 16);
                            try a.jcc(if (step > 0) .g else .l, exit);
                        } else unreachable;
                        try a.movMemReg(.rbp, dst + 48, .rbx);
                        try a.movMemImm32(.rbp, dst + 56, 1);
                        e.cache = .{};
                    } else {
                        try num.testIndex(a, dst, plan.values[head.out].mask, plan.values[head.c].exact, !prep, exit);
                        if (prep) {
                            if (try @import("dense_loop_region.zig").emit(a, e.ctx, plan, h, e.mem, e.errors[4], &e.bodies.faults, exit)) {
                                skip_until = h + 2 + @as(u32, @intCast(i.aux));
                                continue;
                            }
                            if (plan.values[head.c].exact != null) e.cache = Cache.select(plan, h);
                            try e.cache.enter(a, dst);
                        }
                    }
                    if (!prep) try a.jmp(labels[h + 1]);
                },
                else => if (bc.eqFormOf(i.op) != null or i.op == .lt or i.op == .gt or i.op == .le or i.op == .ge) {
                    e.compares = true;
                    try cmp.compare(a, plan, pc, e.compare, &e.errors);
                    try a.movMemReg(.rbp, dst, .rax);
                    try a.movMemImm32(.rbp, dst + 8, 3);
                } else try e.apply(plan, pc),
            }
            if (n.out != 0 and i.op != .for_prep and i.op != .for_loop) {
                if (i.op == .get_global or i.op == .closure or (i.op == .get_field and info.field == 0 and info.bits == null)) continue;
                try e.cache.update(a, dst);
            }
        }
    }
};
fn diagnostics(e: *Emitter) !void {
    const a = e.a;
    const where = try a.label();
    const newline = try a.label();
    for (e.errors, num.messages, 0..) |label, msg, j| {
        if (j >= 8 and !e.key_errors) continue;
        const text = try e.literal(msg);
        a.bind(label);
        try a.push(.r11);
        try rt.call(a, e.print.flush);
        try cli.span(a, e.l.error_path, cli.prefix.len);
        try rt.call(a, e.l.write);
        try cli.span(a, text, msg.len);
        try rt.call(a, e.l.write);
        try a.jmp(where);
    }
    a.bind(where);
    try cli.span(a, e.l.path, e.path.len + 1);
    try rt.call(a, e.l.write);
    try a.pop(.rdi);
    try a.movRegReg(.rsi, .rbp);
    try rt.call(a, e.print.unsigned);
    try a.movRegReg(.rdx, .rsi);
    try a.subRegReg(.rdx, .rbp);
    try a.movRegReg(.rsi, .rbp);
    try rt.call(a, e.l.write);
    try cli.span(a, newline, 1);
    try rt.call(a, e.l.write);
    try a.movRegImm32(.rdi, 1);
    try a.jmp(e.print.exit);
    a.bind(newline);
    try rt.raw(a, "\n");
}
pub fn program(a: *A, ctx: *q.Context, plan: *Plan, path: []const u8, options: *Options) !void {
    // Reserve from proved work, not user-provided trip counts. Growth stays
    // fallible when an individual instruction needs more than the estimate.
    try a.code.ensureTotalCapacityPrecise(a.gpa, 9216 + 50 * ctx.ops);
    try a.labels.ensureTotalCapacityPrecise(a.gpa, 512 + 2 * ctx.ops);
    try a.fixups.ensureTotalCapacityPrecise(a.gpa, 512 + ctx.ops);
    var e = Emitter{ .a = a, .ctx = ctx, .path = path, .print = try rt.Labels.init(a), .l = try cli.Labels.init(a), .mem = try alloc.Labels.init(a), .errors = undefined, .classify = try a.label(), .compare = try a.label(), .show = try a.label(), .finish = try a.label() };
    for (&e.errors) |*label| label.* = try a.label();
    try rt.start(a);
    try options.map.end(.startup, a.code.items.len);
    try a.subRegImm32(.rsp, ctx.frame + 16);
    for (ctx.sites[0..ctx.count]) |s| try alloc.clear(a, s.offset);
    try e.body(plan, e.finish, null);
    a.bind(e.finish);
    try rt.call(a, e.print.flush);
    try a.xorRegReg(.rdi, .rdi);
    try a.jmp(e.print.exit);
    try options.map.end(.body, a.code.items.len);
    a.bind(e.classify);
    try num.classify(a, e.errors);
    if (e.compares) {
        a.bind(e.compare);
        try cmp.emit(a);
    }
    if (ctx.count != 0) try e.mem.emit(a);
    try e.bodies.emit(a);
    const decode = try a.label();
    const error_count: usize = if (e.key_errors) num.messages.len else 8;
    for (e.errors[0..error_count]) |*label| try e.trace.wrap(a, label, .r11, decode);
    for (&e.bodies.faults.entries) |*entry| if (entry.*) |*label| try e.trace.wrap(a, label, .r11, decode);
    var diagnostic = e.l;
    if (e.missing) try e.trace.wrap(a, &diagnostic.failed, .rcx, decode);
    try e.bodies.faults.emit(a, diagnostic, e.print, path, e.missing);
    try diagnostics(&e);
    if (e.parses) {
        try cli.argv(a, e.l);
        a.bind(e.l.parse);
        try @import("cli_number_parse.zig").emit(a, true);
    }
    const no = try a.label();
    a.bind(e.show);
    try a.cmpRegImm32(.rdx, 3);
    try a.jcc(.ne, e.l.show);
    try a.cmpRegImm32(.rdi, 0);
    try a.jcc(.e, no);
    try cli.span(a, e.l.yes, 4);
    try a.jmp(e.print.span);
    a.bind(no);
    try cli.span(a, e.l.no, 5);
    try a.jmp(e.print.span);
    try cli.show(a, e.l, e.print, true);
    try rt.renderers(a, e.print, .{ .integer = true, .span = true, .direct_span = true, .floats = 1 });
    // Every explicit exit (including arithmetic/stream errors) releases each
    // physical owner exactly once, irrespective of final register roles.
    if (e.trace.entries.items.len == 0) a.bind(e.print.exit) else try e.trace.emit(a, decode, -ctx.frame - 16, e.l.write, e.print.exit);
    try a.push(.rdi);
    for (ctx.sites[0..ctx.count]) |s| try storage.release(a, e.mem, s);
    try a.pop(.rdi);
    var os = e.print;
    os.exit = try a.label();
    try a.jmp(os.exit);
    try rt.linux(a, os);
    try options.map.end(.shared, a.code.items.len);
    a.bind(e.l.nil);
    try rt.raw(a, "nil");
    a.bind(e.l.yes);
    try rt.raw(a, "true");
    a.bind(e.l.no);
    try rt.raw(a, "false");
    a.bind(e.l.error_path);
    try rt.raw(a, cli.prefix);
    a.bind(e.l.path);
    try rt.raw(a, path);
    try rt.raw(a, ":");
    if (e.missing) {
        a.bind(e.l.reason);
        try rt.raw(a, cli.suffix);
    }
    for (e.trace.entries.items) |entry| {
        a.bind(entry.label);
        try rt.raw(a, entry.bytes);
    }
    for (e.literals.items) |lit| {
        a.bind(lit.label);
        try rt.raw(a, lit.bytes);
    }
    try options.map.end(.data, a.code.items.len);
}
