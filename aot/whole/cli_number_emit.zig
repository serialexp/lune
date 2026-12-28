//! Direct calls in evaluation order. Keep the print ABI live across parses;
//! rbp remains the stream origin, rsp addresses immutable result slots.
const std = @import("std");
const bc = @import("../../src/bytecode.zig");
const String = @import("../../src/string.zig").String;
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const Plan = @import("cli_number.zig").Plan;
const Options = @import("passes.zig").Options;
const A = x.Assembler;
const L = x.Label;
const initial = rt.block + 64;
pub const prefix = "mahina: runtime error: ";
pub const suffix = ": bad argument #1 to 'tonumber' (string expected, got nil)\n";
pub const Labels = struct {
    parse: L,
    argv: L,
    show: L,
    nil: L,
    yes: L,
    no: L,
    path: L,
    error_path: L,
    failed: L,
    write: L,
    reason: L,
    pub fn init(a: *A) !Labels {
        var l: Labels = undefined;
        inline for (@typeInfo(Labels).@"struct".field_names) |n| @field(l, n) = try a.label();
        return l;
    }
};
pub fn literal(p: *const bc.Proto, k: u32) []const u8 {
    return String.fromHeader(p.constants[k].asHeap()).bytes();
}
pub fn span(a: *A, label: L, n: usize) !void {
    try rt.address(a, .rsi, label);
    try a.movRegImm32(.rdx, @intCast(n));
}
pub fn argument(a: *A, label: L, n: usize) !void {
    try rt.address(a, .rdi, label);
    try a.movRegImm32(.rsi, @intCast(n));
}
pub fn argv(a: *A, l: Labels) !void {
    const loop = try a.label();
    const end = try a.label();
    const absent = try a.label();
    // Unsigned comparison rejects negative indexes as well as k >= argc.
    a.bind(l.argv);
    try a.cmpRegMem(.rdi, .rbp, initial);
    try a.jcc(.ae, absent);
    try a.loadRegMemSib(.rdi, .rbp, .rdi, 8, false, initial + 8);
    try a.movRegReg(.rsi, .rdi);
    a.bind(loop);
    try a.cmpByteMemImm(.rsi, 0, 0);
    try a.jcc(.e, end);
    try a.incReg(.rsi);
    try a.jmp(loop);
    a.bind(end);
    try a.subRegReg(.rsi, .rdi);
    try a.jmp(l.parse);
    a.bind(absent);
    try a.cmpRegImm32(.rdx, 0);
    try a.jcc(.ne, l.failed);
    try a.xorRegReg(.rax, .rax);
    try a.ret();
}
pub fn diagnostic(a: *A, l: Labels, print: rt.Labels, path: []const u8) !void {
    // rcx=line. Render the line with the admitted unsigned converter into
    // the drained buffer; the path itself is shared across all call sites.
    a.bind(l.failed);
    try a.push(.rcx);
    try rt.call(a, print.flush);
    try span(a, l.error_path, prefix.len + path.len + 1);
    try rt.call(a, l.write);
    try a.pop(.rdi);
    try a.movRegReg(.rsi, .rbp);
    try rt.call(a, print.unsigned);
    try a.movRegReg(.rdx, .rsi);
    try a.subRegReg(.rdx, .rbp);
    try a.movRegReg(.rsi, .rbp);
    try rt.call(a, l.write);
    try span(a, l.reason, suffix.len);
    try rt.call(a, l.write);
    try a.movRegImm32(.rdi, 1);
    try a.jmp(print.exit);
    try stderr(a, l.write);
}
pub fn stderr(a: *A, write: L) !void {
    const done = try a.label();
    a.bind(write);
    try a.movRegImm32(.rax, 1);
    try a.movRegImm32(.rdi, 2);
    try rt.raw(a, &.{ 0x0f, 0x05 }); // syscall
    try a.cmpRegImm32(.rax, -4);
    try a.jcc(.e, write);
    try a.cmpRegImm32(.rax, 0);
    try a.jcc(.le, done);
    try a.addRegReg(.rsi, .rax);
    try a.subRegReg(.rdx, .rax);
    try a.jcc(.ne, write);
    a.bind(done);
    try a.ret();
}
pub fn show(a: *A, l: Labels, print: rt.Labels, plain: bool) !void {
    a.bind(l.show);
    try a.cmpRegImm32(.rdx, 1);
    try a.jcc(.e, print.integer);
    if (plain) try a.jcc(.a, print.float);
    try span(a, l.nil, 3);
    try a.jmp(print.span);
}
pub fn program(a: *A, p: *const bc.Proto, path: []const u8, plan: Plan, options: *Options) !void {
    const literals = try a.gpa.alloc(?L, p.constants.len);
    defer a.gpa.free(literals);
    @memset(literals, null);
    // Per parse: base, index or span, optional line, call, two stores.
    // Other operations take at most two RIP fixups and 21 bytes apiece.
    const ops = plan.ops.items.len;
    try a.code.ensureTotalCapacityPrecise(a.gpa, 8192 + 21 * ops + 24 * @as(usize, plan.count));
    try a.fixups.ensureTotalCapacityPrecise(a.gpa, 320 + ops + plan.count);
    try a.labels.ensureTotalCapacityPrecise(a.gpa, 180);
    const l = try Labels.init(a);
    const print = try rt.Labels.init(a);
    try rt.start(a);
    try options.map.end(.startup, a.code.items.len);
    try a.subRegImm32(.rsp, @intCast(16 * plan.count));
    var slot: i32 = 0;
    var want_path = false;
    for (plan.ops.items) |op| switch (op) {
        .parse => |parse| {
            try a.movRegImm32(.rdx, parse.base);
            switch (parse.input) {
                .argv => |k| if (k == 0) {
                    want_path = true;
                    try argument(a, l.path, path.len);
                    try rt.call(a, l.parse);
                } else {
                    if (parse.base != 0) try a.movRegImm32(.rcx, parse.line);
                    try a.movRegImm64(.rdi, k);
                    try rt.call(a, l.argv);
                },
                .literal => |k| {
                    if (literals[k] == null) literals[k] = try a.label();
                    try argument(a, literals[k].?, literal(p, k).len);
                    try rt.call(a, l.parse);
                },
                .nil => try a.xorRegReg(.rax, .rax),
                else => unreachable,
            }
            try a.movMemReg(.rsp, slot, .rax);
            try a.movMemReg(.rsp, slot + 8, .rdx);
            slot += 16;
        },
        .show => |f| switch (f) {
            .result => |id| {
                const i: i32 = @intCast(id * 16);
                try a.movRegMem(.rdi, .rsp, i);
                try a.movRegMem(.rdx, .rsp, i + 8);
                try rt.call(a, l.show);
            },
            .integer => |n| {
                try a.movRegImm64(.rdi, n);
                try rt.call(a, print.integer);
            },
            .float => |n| {
                try a.movRegImm64(.rdi, @bitCast(n));
                try rt.call(a, print.float);
            },
            .literal => |k| {
                if (literals[k] == null) literals[k] = try a.label();
                try span(a, literals[k].?, literal(p, k).len);
                try rt.call(a, print.span);
            },
            .nil => {
                try span(a, l.nil, 3);
                try rt.call(a, print.span);
            },
            .boolean => |yes| {
                try span(a, if (yes) l.yes else l.no, if (yes) 4 else 5);
                try rt.call(a, print.span);
            },
            else => unreachable,
        },
        .line => try rt.call(a, print.line),
        .tab => try rt.call(a, print.tab),
    };
    try rt.call(a, print.flush);
    try a.xorRegReg(.rdi, .rdi);
    try a.jmp(print.exit);
    try options.map.end(.body, a.code.items.len);
    try argv(a, l);
    if (plan.missing) try diagnostic(a, l, print, path) else a.bind(l.failed);
    try show(a, l, print, plan.plain);
    a.bind(l.parse);
    try @import("cli_number_parse.zig").emit(a, plan.plain);
    try rt.emit(a, print, plan.kinds);
    try options.map.end(.shared, a.code.items.len);
    a.bind(l.nil);
    try rt.raw(a, "nil");
    a.bind(l.yes);
    try rt.raw(a, "true");
    a.bind(l.no);
    try rt.raw(a, "false");
    a.bind(l.error_path);
    if (plan.missing) try rt.raw(a, prefix);
    a.bind(l.path);
    if (want_path or plan.missing) try rt.raw(a, path);
    if (plan.missing) {
        try rt.raw(a, ":");
        a.bind(l.reason);
        try rt.raw(a, suffix);
    }
    for (literals, 0..) |label, k| if (label) |id| {
        a.bind(id);
        try rt.raw(a, literal(p, @intCast(k)));
    };
    try options.map.end(.data, a.code.items.len);
}
