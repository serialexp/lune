//! General table instruction selection. Keep the dense path independent:
//! only graphs that require a dynamic layout include this code.
const x = @import("../../src/x64.zig");
const A = x.Assembler;
const ir = @import("ir.zig");
const t = @import("table_probe.zig");
const order = @import("table_order.zig");
const storage = @import("table_storage.zig");
const extent = @import("table_extent.zig");
const heap = @import("heap.zig");
const call = @import("stream.zig").call;
const L = x.Label;
const V = @import("machine.zig").ValueCode;
pub const Code = struct {
    probe: L,
    grow: L,
    remove: L,
    insert: L,
    length: L,
    walk: ?L,
    order: ?order.Code,
    pub fn init(a: *A, g: *const ir.Graph) !Code {
        return .{ .walk = if (@import("order_flow.zig").enabled(g)) try a.label() else null, .order = if (g.ordered) try order.Code.init(a) else null, .probe = try a.label(), .grow = try a.label(), .remove = try a.label(), .insert = try a.label(), .length = try a.label() };
    }
    pub fn finish(c: Code, a: *A, h: heap.Heap) !void {
        try t.emit(a, c.probe);
        a.bind(c.grow);
        try storage.grow(a, c.probe, h, c.order);
        a.bind(c.remove);
        try storage.remove(a);
        a.bind(c.insert);
        try extent.insert(a, c.probe, c.order);
        if (c.order) |o| try o.finish(a);
        if (c.walk) |walk| {
            a.bind(walk);
            try order.walk(a, c.probe, c.order);
        }
        a.bind(c.length);
        try extent.length(a, c.probe);
    }
    fn inputs(ctx: anytype, ins: ir.Inst) !void {
        const v = ctx.v;
        switch (ins) {
            inline .get_field, .set_field => |f| {
                try v.read(f.table, .rdi);
                const label = try ctx.intern(ctx.graph.fields[f.field].name);
                try v.a.code.appendSlice(v.a.gpa, &.{ 0x48, 0x8d, 0x35 });
                try v.a.recordFixup(label);
                try v.a.movRegImm32(.rdx, 5);
            },
            inline .load, .store => |f| {
                try v.read(f.table, .rdi);
                try v.load(f.index, .rsi, .rdx);
            },
            else => unreachable,
        }
    }
    pub fn emit(c: Code, ctx: anytype, ins: ir.Inst) !bool {
        const a = ctx.a;
        const v = ctx.v;
        switch (ins) {
            .array => |arr| {
                const slots = (t.inline_start - heap.header + t.initial * t.entry) / 16;
                try ctx.heap.?.create(v, arr.dst, slots - 1, if (arr.ordered) order.inline_bytes / 16 else 0, try ctx.fault("out of memory at {s}:{d}", .{ ctx.path, ctx.line }));
                try storage.initialize(a);
                if (arr.ordered) try order.initialize(a);
            },
            .len => |l| {
                try v.load(.{ .reg = l.table }, .rdi, .r8);
                const ready = try a.label();
                const table = try a.label();
                try a.cmpRegImm32(.r8, heap.tag);
                try a.jcc(.e, table);
                inline for (.{ .{ 0, "nil" }, .{ 3, "boolean" }, .{ 7, "function" } }) |kind| {
                    try a.cmpRegImm32(.r8, kind[0]);
                    try a.jcc(.e, try ctx.fault("attempt to get length of a {s} value at {s}:{d}", .{ kind[1], ctx.path, ctx.line }));
                }
                try a.cmpRegImm32(.r8, 5);
                try a.jcc(.ne, try ctx.fault("attempt to get length of a number value at {s}:{d}", .{ ctx.path, ctx.line }));
                try a.movRegMem(.rax, .rdi, 16);
                try a.jmp(ready);
                a.bind(table);
                try call(a, c.length);
                a.bind(ready);
                try v.write(l.dst, .rax);
                try v.tag(l.dst, 1);
            },
            inline .load, .get_field => |l| {
                try inputs(ctx, ins);
                const missing = try a.label();
                // Strings delegate reads to the string module. Method-valued
                // lookups are refused by the reference flow analysis.
                if (l.owner == 0xffffffff) {
                    try a.cmpQwordMemImm32(.rbp, V.offset(l.table) + 8, 5);
                    try a.jcc(.e, missing);
                }
                const ready = try a.label();
                try a.cmpRegImm32(.rdx, 0);
                try a.jcc(.e, missing);
                try t.normalize(a, missing);
                try call(a, c.probe);
                try a.movRegMem(.r8, .rax, 24);
                try a.movRegMem(.rax, .rax, 16);
                try a.cmpRegImm32(.r8, 0);
                try a.jcc(.ne, ready);
                a.bind(missing);
                try a.xorRegReg(.rax, .rax);
                try a.xorRegReg(.r8, .r8);
                a.bind(ready);
                try v.save(l.dst, .rax, .r8);
            },
            .store, .set_field => {
                const value: ir.Operand = if (ins == .store) ins.store.value else .{ .reg = ins.set_field.src };
                const restart = try a.label();
                const old = try a.label();
                const write = try a.label();
                const done = try a.label();
                const drop = try a.label();
                const hash = try a.label();
                a.bind(restart);
                try inputs(ctx, ins);
                if (ins == .store) {
                    try a.cmpRegImm32(.rdx, 0);
                    try a.jcc(.e, try ctx.fault("table index is nil at {s}:{d}", .{ ctx.path, ctx.line }));
                    try t.normalize(a, try ctx.fault("table index is NaN at {s}:{d}", .{ ctx.path, ctx.line }));
                }
                try call(a, c.probe);
                try v.load(value, .r8, .r9);
                try a.cmpQwordMemImm32(.rax, 8, 0);
                try a.jcc(.ne, old);
                try a.cmpRegImm32(.r9, 0);
                try a.jcc(.e, done);
                // Compare 8*(count+1) to capacity*target. Spill only on grow.
                try a.movRegMem(.rcx, .rdi, t.count);
                try a.addRegImm32(.rcx, 1);
                try a.shlRegImm8(.rcx, 3);
                try a.movRegMem(.r10, .rdi, t.mask);
                try a.addRegImm32(.r10, 1);
                try a.imulRegRegImm32(.r10, .r10, ctx.graph.options.load_eighths);
                try a.cmpRegReg(.rcx, .r10);
                try a.jcc(.be, write);
                try ctx.heap.?.storeMap(v);
                try call(a, c.grow);
                try a.cmpRegImm32(.rax, 0);
                try a.jcc(.e, try ctx.fault("out of memory at {s}:{d}", .{ ctx.path, ctx.line }));
                try a.jmp(restart);
                a.bind(write);
                try a.movMemReg(.rax, 0, .rsi);
                try a.movMemReg(.rax, 8, .rdx);
                try a.movMemReg(.rax, 16, .r8);
                try a.movMemReg(.rax, 24, .r9);
                try a.movRegImm32(.rcx, 1);
                try a.addMemReg(.rdi, t.count, .rcx);
                try call(a, c.insert);
                try a.jmp(done);
                a.bind(old);
                try a.cmpRegImm32(.r9, 0);
                try a.jcc(.e, drop);
                try a.movMemReg(.rax, 16, .r8);
                try a.movMemReg(.rax, 24, .r9);
                // A rehash can leave the contiguous successor in the hash.
                // Rewriting that existing key still appends and migrates.
                try a.cmpRegImm32(.rdx, 1);
                try a.jcc(.ne, done);
                try a.cmpRegMem(.rsi, .rdi, t.size);
                try a.jcc(.ne, done);
                try a.movRegImm32(.rcx, 1);
                try a.subMemReg(.rdi, t.hashed, .rcx);
                try call(a, c.insert);
                try a.jmp(done);
                a.bind(drop);
                try a.movRegImm32(.rcx, 1);
                try a.subMemReg(.rdi, t.count, .rcx);
                try a.cmpRegImm32(.rdx, 1);
                try a.jcc(.ne, hash);
                try a.cmpRegMem(.rsi, .rdi, t.size);
                const erase = try a.label();
                try a.jcc(.b, erase);
                a.bind(hash);
                try a.subMemReg(.rdi, t.hashed, .rcx);
                if (c.order) |o| {
                    try order.skipPlain(a, erase);
                    try a.push(.rax);
                    try call(a, o.erase);
                    try a.pop(.rax);
                }
                a.bind(erase);
                try call(a, c.remove);
                a.bind(done);
            },
            else => return false,
        }
        return true;
    }
};
