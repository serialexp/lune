//! Exclude unresolved string methods, not reference values.
const ir = @import("ir.zig");
const std = @import("std");
fn method(name: []const u8) bool {
    // Importing native function pointers would link the interpreter. The
    // source gate checks this name set against the installed module.
    for ([_][]const u8{ "len", "sub", "reverse", "upper", "lower", "rep", "char", "codepoint", "codes", "format", "encode", "decode", "find", "match", "gmatch", "gsub" }) |field| {
        if (std.mem.eql(u8, name, field)) return true;
    }
    return false;
}
pub fn receiver(g: *const ir.Graph, op: ir.Inst) ?ir.Id {
    return switch (op) {
        .get_field => |f| if (f.owner == 0xffffffff and method(g.fields[f.field].name)) f.table else null,
        .load => |l| if (l.owner == 0xffffffff and !l.integer_key and l.index == .reg and !l.non_string_key) l.table else null,
        else => null,
    };
}
pub fn needed(g: *const ir.Graph) bool {
    if (!g.general) return false;
    for (g.ops.items) |op| if (receiver(g, op) != null) return true;
    return false;
}
pub fn checkUnknown(g: *const ir.Graph) !void {
    if (needed(g)) return error.UnsupportedStringMethod;
}

// Key identity is unrelated to conversion order. Slab recycling clears
// the object field but never rewinds the process counter.
pub fn display(ctx: anytype, id: ir.Id, done: @import("../../src/x64.zig").Label) !void {
    const a = ctx.a;
    const table = try a.label();
    const common = try a.label();
    const assigned = try a.label();
    const digit = try a.label();
    const decimal = try a.label();
    try a.cmpRegImm32(.r8, 6);
    try a.jcc(.e, table);
    if (ctx.graph.libraries != 0) {
        const script = try a.label();
        try a.cmpQwordMemImm32(.rdi, 8, -1);
        try a.jcc(.ne, script);
        try ctx.literal("native: 0x");
        try a.jmp(common);
        a.bind(script);
    }
    try ctx.literal("function: 0x");
    try a.jmp(common);
    a.bind(table);
    try ctx.literal("table: 0x");
    a.bind(common);
    try ctx.v.read(id, .rdi);
    const heap = @import("heap.zig");
    try a.movRegMem(.rax, .rdi, heap.display_id);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.ne, assigned);
    const counter = ctx.heap.?.base + heap.Heap.display;
    try a.movRegMem(.rax, .r15, counter);
    try a.addRegImm32(.rax, 1);
    try a.movMemReg(.r15, counter, .rax);
    try a.movMemReg(.rdi, heap.display_id, .rax);
    a.bind(assigned);
    try a.movRegReg(.rsi, .rsp);
    try a.addRegImm32(.rsi, 16);
    try a.xorRegReg(.rdx, .rdx);
    a.bind(digit);
    try a.movRegReg(.rcx, .rax);
    try a.andRegImm32(.rcx, 15);
    try a.cmpRegImm32(.rcx, 10);
    try a.jcc(.b, decimal);
    try a.addRegImm32(.rcx, 'a' - '0' - 10);
    a.bind(decimal);
    try a.addRegImm32(.rcx, '0');
    try a.subRegImm32(.rsi, 1);
    try a.movByteMemReg(.rsi, 0, .rcx);
    try a.addRegImm32(.rdx, 1);
    try a.shrRegImm8(.rax, 4);
    try a.jcc(.ne, digit);
    try ctx.write();
    try a.jmp(done);
}
