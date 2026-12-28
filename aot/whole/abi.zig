//! Native frames. r15 is the process anchor (globals, heap and streams).
//! rbp marks the start of this activation's descending tagged window.
//! Values below the compiler's fixed homes hold a pending open result span.
//! rsp carries only native return PCs and fixed leaf scratch; no guest data.
const std = @import("std");
const ir = @import("ir.zig");
const x = @import("../../src/x64.zig");
const V = @import("machine.zig").ValueCode;
const A = x.Assembler;
const regs = @import("registers.zig");
pub const parent = 0;
pub const map = 8;
pub const words = 16;
pub const tail_ptr = 24;
pub const tail_count = 32;
const depth = 40;
const base = 48;
const var_ptr = 56;
const var_count = 64;
const site = 72;
const site_len = 80;
const cursor = 88;
pub const header = 96;
const capacity = 65536;
const frames = 200;

pub fn start(a: *A, g: *const ir.Graph, context: i32) !void {
    try a.movRegReg(.r15, .rsp);
    try a.subRegImm32(.rsp, context + 320);
    if (g.globals != 0) {
        try a.movRegReg(.rdi, .r15);
        try a.subRegImm32(.rdi, @intCast(g.globals * 16));
        try a.xorRegReg(.rax, .rax);
        try a.movRegImm32(.rcx, g.globals * 2);
        try a.code.appendSlice(a.gpa, &.{ 0xf3, 0x48, 0xab });
    }
    if (g.bodies.len == 0) {
        try a.subRegImm32(.rsp, @intCast(g.count * 16 + header));
        try a.movRegReg(.rbp, .rsp);
        try a.addRegImm32(.rbp, @intCast(g.count * 16 + 320));
    } else {
        // Virtual reservation, never eagerly committed. Bound each activation
        // by the largest compiler window plus its surplus argument span.
        var largest: usize = 0;
        for (g.bodies) |b| largest = @max(largest, b.graph.count);
        const bytes = (largest * 16 + header) * frames + 2 * capacity * 16;
        try a.movRegImm64(.rsi, @intCast(bytes));
        try a.xorRegReg(.rdi, .rdi);
        try a.movRegImm32(.rdx, 3);
        try a.movRegImm32(.r10, 0x22);
        try a.movRegImm64(.r8, -1);
        try a.xorRegReg(.r9, .r9);
        try a.movRegImm32(.rax, 9);
        try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
        const mapped = try a.label();
        try a.cmpRegImm32(.rax, 0);
        try a.jcc(.ge, mapped);
        try a.movRegImm32(.rdi, 1);
        try a.movRegImm32(.rax, 60);
        try a.code.appendSlice(a.gpa, &.{ 0x0f, 0x05 });
        a.bind(mapped);
        try a.addRegReg(.rax, .rsi);
        try a.subRegImm32(.rax, header);
        try a.movRegReg(.rbp, .rax);
    }
    try a.movMemImm32(.rbp, parent, 0);
    try a.movMemImm32(.rbp, depth, 1);
    try a.movMemImm32(.rbp, base, 0);
    try a.movMemImm32(.rbp, tail_count, 0);
}

// Copy rcx tagged values, high to low. rsi and rdi point just past the
// first value. A return may overlap its destination by a frame header.
fn copy(a: *A) !void {
    const done = try a.label();
    const loop = try a.label();
    try a.cmpRegImm32(.rcx, 0);
    try a.jcc(.e, done);
    a.bind(loop);
    try a.subRegImm32(.rsi, 16);
    try a.subRegImm32(.rdi, 16);
    try a.movRegMem(.rax, .rsi, 0);
    try a.movRegMem(.rdx, .rsi, 8);
    try a.movMemReg(.rdi, 0, .rax);
    try a.movMemReg(.rdi, 8, .rdx);
    try a.subRegImm32(.rcx, 1);
    try a.jcc(.ne, loop);
    a.bind(done);
}
fn address(a: *A, r: x.Reg, id: ir.Id) !void {
    try a.movRegReg(r, .rbp);
    if (id != 0) try a.subRegImm32(r, @intCast(id * 16));
}
// A span with a fixed prefix plus an open suffix is spliced only at the
// consumer. Scratch homes are never overwritten by a long result list.
fn span(a: *A, g: *const ir.Graph, s: ir.Span) !void {
    if (s.count != ir.open) {
        try address(a, .rsi, s.first);
        try a.movRegImm32(.rcx, s.count);
        return;
    }
    if (s.fixed != 0) {
        try address(a, .rdi, g.count - s.fixed);
        try address(a, .rsi, s.first);
        try a.movRegImm32(.rcx, s.fixed);
        try copy(a);
    }
    try address(a, .rsi, g.count - s.fixed);
    try a.movRegMem(.rcx, .rbp, tail_count);
    try a.addRegImm32(.rcx, @intCast(s.fixed));
}
pub fn enter(ctx: anytype, b: ir.Body) !void {
    const a = ctx.a;
    // rdi=frame, rsi=args, rcx=argc, r8=environment, r9=logical base,
    // r10=depth. The caller supplies the located overflow continuation.
    // Generic spans normalize into the same two-register entry used by
    // fixed direct and indirect calls. Never read beyond the actual count.
    const small = b.params <= 2 and !b.variadic;
    if (small and b.params != 0) {
        const bind_args = ctx.direct[b.graph.body];
        try a.xorRegReg(.rax, .rax);
        try a.xorRegReg(.rdx, .rdx);
        if (b.params == 2) {
            try a.xorRegReg(.r11, .r11);
            try a.xorRegReg(.r12, .r12);
        }
        try a.cmpRegImm32(.rcx, 0);
        try a.jcc(.e, bind_args);
        try a.movRegMem(.rax, .rsi, -16);
        try a.movRegMem(.rdx, .rsi, -8);
        if (b.params == 2) {
            try a.cmpRegImm32(.rcx, 1);
            try a.jcc(.e, bind_args);
            try a.movRegMem(.r11, .rsi, -32);
            try a.movRegMem(.r12, .rsi, -24);
        }
    }
    try ctx.mark(.normalize);
    a.bind(ctx.direct[b.graph.body]);
    try regs.enter(ctx.v, b);
    try a.subRegImm32(.rsp, if (regs.savedCount(ctx.v) == 1) 320 else 328);
    try a.movMemReg(.rdi, parent, .rbp);
    try a.movRegReg(.rbp, .rdi);
    try a.movMemReg(.rbp, depth, .r10);
    try a.movMemReg(.rbp, base, .r9);
    try a.movMemImm32(.rbp, tail_count, 0);
    if (b.graph.environment_home) |id| {
        try ctx.v.write(id, .r8);
        try ctx.v.tag(id, 7);
    }
    try ctx.mark(.prologue);
    if (small) return;
    try a.movRegReg(.r9, .rcx);
    try a.movRegImm32(.r8, b.params);
    try a.cmpRegReg(.rcx, .r8);
    try a.cmovccRegReg(.a, .rcx, .r8);
    try a.subRegReg(.r8, .rcx);
    try a.subRegReg(.r9, .rcx);
    try copy(a);
    if (b.variadic) {
        try a.movMemReg(.rbp, var_ptr, .rsi);
        try a.movMemReg(.rbp, var_count, .r9);
    }
    if (b.params != 0) {
        try a.movRegReg(.rcx, .r8);
        try a.shlRegImm8(.r8, 4);
        try a.subRegReg(.rdi, .r8);
        try a.shlRegImm8(.rcx, 1);
        try a.xorRegReg(.rax, .rax);
        try a.code.appendSlice(a.gpa, &.{ 0xf3, 0x48, 0xab });
    }
    try ctx.mark(.normalize);
}
fn publish(a: *A, g: *const ir.Graph) !void {
    try address(a, .rdi, g.count);
    try a.movMemReg(.rbp, tail_ptr, .rdi);
    try a.movMemReg(.rbp, tail_count, .rcx);
    try copy(a);
}
fn invoke(ctx: anytype, c: ir.Invoke) !void {
    const a = ctx.a;
    const g = ctx.graph;
    try ctx.mark(.body);
    if (c.library) |f| {
        if (c.table_step and (f == .inext or f == .next)) return @import("iteration.zig").direct(ctx, c);
        try regs.materialize(ctx.v, c.args);
        try span(a, g, c.args);
        if (f.numeric()) try a.movRegImm32(.r11, @intFromBool(c.method));
        try @import("stream.zig").call(a, ctx.library.entries[@backingInt(f)].?);
        try ctx.library.check(ctx);
        return adjust(ctx, c);
    }
    const caller = g.bodies[g.body];
    if (c.target == null) {
        const valid = try a.label();
        try a.movRegMem(.rax, .rbp, V.offset(c.dst) + 8);
        try a.cmpRegImm32(.rax, 7);
        try a.jcc(.e, valid);
        inline for (.{ .{ 0, "nil" }, .{ 3, "boolean" }, .{ 5, "string" }, .{ 6, "table" } }) |kind| {
            try a.cmpRegImm32(.rax, kind[0]);
            try a.jcc(.e, try ctx.fault("attempt to call a {s} value{s} at {s}:{d}", .{ kind[1], c.info, ctx.path, ctx.line }));
        }
        try a.jmp(try ctx.fault("attempt to call a number value{s} at {s}:{d}", .{ c.info, ctx.path, ctx.line }));
        a.bind(valid);
    }
    const joined = if (c.target == null and g.libraries != 0) try a.label() else null;
    if (joined) |done| {
        const script = try a.label();
        try ctx.v.read(c.dst, .r8);
        try a.cmpQwordMemImm32(.r8, 8, -1);
        try a.jcc(.ne, script);
        try regs.materialize(ctx.v, c.args);
        try span(a, g, c.args);
        try a.movRegImm32(.r11, @intFromBool(c.method));
        try a.callMem(.r8, 0);
        try ctx.library.check(ctx);
        try a.jmp(done);
        a.bind(script);
    }
    try ctx.mark(.dispatch);
    if (c.collects) try ctx.heap.?.storeMap(ctx.v);
    try ctx.mark(.roots);
    const line = try ctx.location();
    const label = try a.label();
    // Store the name for the callee after the suspended caller's line.
    // No extra frame words or instructions on a successful call.
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(c.call_name.len + 2), .little);
    const record = try std.mem.concat(ctx.arena, u8, &.{ line, &len, c.call_name, "'\n" });
    try ctx.pool.append(a.gpa, .{ .label = label, .bytes = record, .part = .traces });
    try a.code.appendSlice(a.gpa, &.{ 0x48, 0x8d, 0x05 });
    try a.recordFixup(label);
    try a.movMemReg(.rbp, site, .rax);
    try a.movMemImm32(.rbp, site_len, @intCast(line.len));
    try ctx.mark(.location);
    const fixed = c.args.count != ir.open;
    const params = if (c.target) |id| g.bodies[id].params else g.max_params;
    const generic = if (c.target) |id| g.bodies[id].variadic or params > 2 else g.needs_span;
    if (!fixed or generic) {
        try regs.materialize(ctx.v, c.args);
        try span(a, g, c.args);
    }
    try ctx.v.read(c.dst, .r8);
    try ctx.mark(.args);
    try a.movRegMem(.r10, .rbp, depth);
    try a.addRegImm32(.r10, 1);
    try a.movRegImm32(.r9, caller.registers);
    if (c.args.count == ir.open) {
        try a.movRegReg(.rax, .rcx);
        try a.addRegImm32(.rax, @intCast(c.args.first));
        try a.cmpRegReg(.rax, .r9);
        try a.cmovccRegReg(.a, .r9, .rax);
    }
    try a.addRegMem(.r9, .rbp, base);
    if (c.checked) {
        const overflow = try ctx.fault("stack overflow at {s}:{d}", .{ ctx.path, ctx.line });
        try a.movRegImm32(.rax, frames);
        try a.subRegReg(.rax, .r10);
        try a.movRegImm32(.rdx, capacity);
        try a.subRegReg(.rdx, .r9);
        try a.subRegMem(.rdx, .r8, 8);
        try a.orRegReg(.rax, .rdx);
        try a.jcc(.s, overflow);
    }
    try address(a, .rdi, g.count);
    if (c.args.count == ir.open) {
        try a.movRegMem(.rax, .rbp, tail_count);
        try a.shlRegImm8(.rax, 4);
        try a.subRegReg(.rdi, .rax);
    }
    try ctx.mark(.checks);
    try a.subRegImm32(.rdi, header);
    if (fixed and (c.target == null or !generic)) {
        try regs.args(ctx.v, c, params, if (c.target) |id| g.bodies[id] else null, g.options.enabled(.registers));
    }
    if (c.target) |id| {
        try @import("stream.zig").call(a, if (fixed) ctx.direct[id] else ctx.entries[id]);
    } else try a.callMem(.r8, if (fixed) @import("environment.zig").fixed_entry else 0);
    if (joined) |done| a.bind(done);
    try adjust(ctx, c);
}
fn adjust(ctx: anytype, c: ir.Invoke) !void {
    const a = ctx.a;
    const g = ctx.graph;
    const fixed = c.args.count != ir.open;
    try ctx.mark(.call);
    if (c.want == ir.open) {
        try publish(a, g);
    } else {
        if (!fixed) try a.movMemImm32(.rbp, tail_count, 0);
        if (c.want == 0) return;
        if (c.want == 1) {
            try ctx.v.save(c.dst, .rax, .rdx);
            return;
        }
        try address(a, .rdi, c.dst);
        try a.movRegImm32(.r8, c.want);
        try a.cmpRegReg(.rcx, .r8);
        try a.cmovccRegReg(.a, .rcx, .r8);
        try a.subRegReg(.r8, .rcx);
        try copy(a);
        try a.movRegReg(.rcx, .r8);
        try a.shlRegImm8(.r8, 4);
        try a.subRegReg(.rdi, .r8);
        try a.shlRegImm8(.rcx, 1);
        try a.xorRegReg(.rax, .rax);
        try a.code.appendSlice(a.gpa, &.{ 0xf3, 0x48, 0xab });
        try regs.reload(ctx.v, c);
    }
}
pub fn unwind(ctx: anytype) !void {
    const a = ctx.a;
    const loop = try a.label();
    const done = try a.label();
    a.bind(loop);
    try a.movRegMem(.rbp, .rbp, parent);
    try a.cmpRegImm32(.rbp, 0);
    try a.jcc(.e, done);
    // raw advances rsi just past the printed trace. Only anonymous lines
    // lack their final newline. The main frame has no incoming edge.
    const complete = try a.label();
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.le, done);
    try a.movzxRegMem8(.rax, .rsi, -1);
    try a.cmpRegImm32(.rax, '\n');
    try a.jcc(.e, complete);
    try a.movRegMem(.rsi, .rbp, site);
    try a.addRegMem(.rsi, .rbp, site_len);
    try a.movRegMem32(.rdx, .rsi, 0);
    try a.addRegImm32(.rsi, 4);
    try a.movRegImm32(.rdi, 2);
    try @import("stream.zig").call(a, ctx.stream.raw);
    a.bind(complete);
    try a.movRegMem(.rsi, .rbp, site);
    try a.movRegMem(.rdx, .rbp, site_len);
    try a.movRegImm32(.rdi, 2);
    try @import("stream.zig").call(a, ctx.stream.raw);
    try a.jmp(loop);
    a.bind(done);
}
pub fn emit(ctx: anytype, ins: ir.Inst) !void {
    const a = ctx.a;
    const v = ctx.v;
    const g = ctx.graph;
    switch (ins) {
        .invoke => |c| {
            try invoke(ctx, c);
            try ctx.mark(.results);
        },
        .give => |r| {
            try ctx.mark(.body);
            try regs.materialize(v, r);
            try span(a, g, r);
            // The first adjusted result is always available in registers,
            // regardless of whether this particular caller wants the span.
            if (r.fixed != 0) {
                if (ctx.typed and g.options.enabled(.registers) and regs.tag(r.kind) != null) {
                    try v.read(r.first, .rax);
                    try a.movRegImm32(.rdx, regs.tag(r.kind).?);
                } else try v.load(.{ .reg = r.first }, .rax, .rdx);
            } else {
                try a.xorRegReg(.rax, .rax);
                try a.xorRegReg(.rdx, .rdx);
                if (r.count == ir.open) {
                    const empty = try a.label();
                    try a.cmpRegImm32(.rcx, 0);
                    try a.jcc(.e, empty);
                    try a.movRegMem(.rax, .rsi, -16);
                    try a.movRegMem(.rdx, .rsi, -8);
                    a.bind(empty);
                }
            }
            try a.movRegMem(.rbp, .rbp, parent);
            try a.addRegImm32(.rsp, if (regs.savedCount(v) == 1) 320 else 328);
            try regs.leave(v);
            try a.ret();
            try ctx.mark(.give);
        },
        .spread => |first| {
            try a.movRegMem(.rcx, .rbp, var_count);
            try a.movRegReg(.rax, .rcx);
            try a.addRegMem(.rax, .rbp, base);
            try a.cmpRegImm32(.rax, capacity - @as(i32, @intCast(first)));
            try a.jcc(.a, try ctx.fault("stack overflow at {s}:{d}", .{ ctx.path, ctx.line }));
            try a.movRegMem(.rsi, .rbp, var_ptr);
            try publish(a, g);
        },
        .vararg => |op| {
            if (op.length) {
                try a.movRegMem(.rax, .rbp, var_count);
                try v.write(op.dst, .rax);
                return v.tag(op.dst, 1);
            }
            const nil = try a.label();
            const done = try a.label();
            if (op.index) |idx| {
                try v.load(.{ .reg = idx }, .rcx, .r8);
                try a.cmpRegImm32(.r8, 1);
                try a.jcc(.ne, nil);
            } else try a.movRegImm32(.rcx, 1);
            try a.subRegImm32(.rcx, 1);
            try a.cmpRegMem(.rcx, .rbp, var_count);
            try a.jcc(.ae, nil);
            try a.shlRegImm8(.rcx, 4);
            try a.movRegMem(.rsi, .rbp, var_ptr);
            try a.subRegReg(.rsi, .rcx);
            try a.movRegMem(.rax, .rsi, -16);
            try a.movRegMem(.r8, .rsi, -8);
            try a.jmp(done);
            a.bind(nil);
            try a.xorRegReg(.rax, .rax);
            try a.xorRegReg(.r8, .r8);
            a.bind(done);
            try v.save(op.dst, .rax, .r8);
        },
        .global_read => |op| {
            try a.movRegMem(.rax, .r15, V.offset(op.id));
            try a.movRegMem(.r8, .r15, V.offset(op.id) + 8);
            try v.save(op.dst, .rax, .r8);
        },
        .global_write => |op| {
            try v.load(.{ .reg = op.src }, .rax, .r8);
            try a.movMemReg(.r15, V.offset(op.id), .rax);
            try a.movMemReg(.r15, V.offset(op.id) + 8, .r8);
        },
        inline .print_tail, .store_tail => |op, kind| {
            const loop = try a.label();
            const done = try a.label();
            try a.movMemImm32(.rbp, cursor, 0);
            a.bind(loop);
            try a.movRegMem(.rcx, .rbp, cursor);
            try a.cmpRegMem(.rcx, .rbp, tail_count);
            try a.jcc(.ae, done);
            try a.movRegReg(.rax, .rcx);
            try a.shlRegImm8(.rax, 4);
            try a.movRegMem(.rsi, .rbp, tail_ptr);
            try a.subRegReg(.rsi, .rax);
            try a.movRegMem(.rax, .rsi, -16);
            try a.movRegMem(.r8, .rsi, -8);
            try v.save(op.tmp, .rax, .r8);
            if (kind == .print_tail) {
                const first = try a.label();
                if (!op.tab) {
                    try a.cmpRegImm32(.rcx, 0);
                    try a.jcc(.e, first);
                }
                try ctx.literal("\t");
                a.bind(first);
                try ctx.print(op.tmp, .mixed);
            } else {
                try a.addRegImm32(.rcx, op.start);
                try v.write(op.index, .rcx);
                try v.tag(op.index, 1);
                _ = try ctx.tables.?.emit(ctx, .{ .store = .{ .table = op.table, .owner = 0xffffffff, .index = .{ .reg = op.index }, .value = .{ .reg = op.tmp } } });
            }
            try a.movRegImm32(.rax, 1);
            try a.addMemReg(.rbp, cursor, .rax);
            try a.jmp(loop);
            a.bind(done);
            try a.movMemImm32(.rbp, tail_count, 0);
        },
        else => unreachable,
    }
}
