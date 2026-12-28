//! Static clone locations. Replace an existing line immediate by an opaque
//! token. Decode only on fault, before entering the shared CLI diagnostics.
const std = @import("std");
const x = @import("../../src/x64.zig");
const q = @import("dense_loop_proof.zig");
const cli = @import("cli_number_emit.zig");
const rt = @import("cli_print_rt.zig");
const A = x.Assembler;
const Entry = struct { plan: *q.Plan, line: u32, label: x.Label, bytes: []const u8 };
pub const Trace = struct {
    entries: std.ArrayList(Entry) = .empty,
    pub fn token(t: *Trace, a: *A, ctx: *q.Context, path: []const u8, plan: *q.Plan, pc: u32, total: *usize) !u32 {
        const line = plan.graph.p.spans[pc].line;
        if (plan.parent == null) return line;
        if (t.entries.items.len > 0) {
            const last = t.entries.items[t.entries.items.len - 1];
            if (last.plan == plan and last.line == line) return @intCast(0x40000000 + t.entries.items.len);
        }
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(ctx.mem, "stack traceback:\n");
        var frame = plan;
        var at = line;
        while (true) {
            const p = frame.graph.p;
            const row = if (p.main_chunk) try std.fmt.allocPrint(ctx.mem, "    {s}:{d}: in main chunk\n", .{ path, at }) else try std.fmt.allocPrint(ctx.mem, "    {s}:{d}: in function '{s}'\n", .{ path, at, p.name });
            try bytes.appendSlice(ctx.mem, row);
            const parent = frame.parent orelse break;
            at = parent.graph.p.spans[frame.call_pc].line;
            frame = parent;
        }
        total.* +|= bytes.items.len;
        if (total.* > 2 * 1024 * 1024) return error.OutOfMemory;
        try t.entries.append(ctx.mem, .{ .plan = plan, .line = line, .label = try a.label(), .bytes = bytes.items });
        return @intCast(0x40000000 + t.entries.items.len);
    }
    pub fn wrap(t: Trace, a: *A, label: *x.Label, reg: x.Reg, decode: x.Label) !void {
        if (t.entries.items.len == 0) return;
        a.bind(label.*);
        label.* = try a.label();
        if (reg != .r11) try a.movRegReg(.r11, reg);
        try rt.call(a, decode);
        if (reg != .r11) try a.movRegReg(reg, .r11);
        try a.jmp(label.*);
    }
    pub fn emit(t: Trace, a: *A, decode: x.Label, slot: i32, write: x.Label, exit: x.Label) !void {
        if (t.entries.items.len == 0) return;
        a.bind(decode);
        for (t.entries.items, 1..) |entry, j| {
            const next = try a.label();
            try a.cmpRegImm32(.r11, @intCast(0x40000000 + j));
            try a.jcc(.ne, next);
            try a.movRegImm32(.r11, entry.line);
            try cli.span(a, entry.label, entry.bytes.len);
            try a.movMemReg(.rbp, slot, .rsi);
            try a.movMemReg(.rbp, slot + 8, .rdx);
            try a.ret();
            a.bind(next);
        }
        try a.movMemImm32(.rbp, slot + 8, 0);
        try a.ret();
        a.bind(exit);
        const skip = try a.label();
        try a.cmpRegImm32(.rdi, 1);
        try a.jcc(.ne, skip);
        try a.movRegMem(.rdx, .rbp, slot + 8);
        try a.cmpRegImm32(.rdx, 0);
        try a.jcc(.e, skip);
        try a.movRegMem(.rsi, .rbp, slot);
        try rt.call(a, write);
        try a.movRegImm32(.rdi, 1);
        a.bind(skip);
    }
};
