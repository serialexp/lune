//! Straight-line call sites. Source operands are loaded before the immutable
//! result is written; arithmetic never executes an opcode dispatch at runtime.
const bc = @import("../../src/bytecode.zig");
const x = @import("../../src/x64.zig");
const rt = @import("cli_print_rt.zig");
const cli = @import("cli_number_emit.zig");
const proof = @import("cli_arith.zig");
const Bodies = @import("cli_arith_ops.zig").Bodies;
const Reason = @import("cli_arith_fault.zig").Reason;
const Options = @import("passes.zig").Options;
const A = x.Assembler;

fn operand(a: *A, v: proof.Operand, dst: x.Reg, tag: x.Reg) !void {
    switch (v.fact) {
        .integer => |n| try a.movRegImm64(dst, n),
        .float => |n| try a.movRegImm64(dst, @bitCast(n)),
        .result => |id| {
            const offset: i32 = @intCast(id * 16);
            try a.movRegMem(dst, .rsp, offset);
            if (v.kind == .dynamic) try a.movRegMem(tag, .rsp, offset + 8);
        },
        else => unreachable,
    }
}
fn bad(v: proof.Operand, floor: bool) ?Reason {
    return switch (v.fact) {
        .nil => if (floor) .floor_nil else .nil,
        .boolean => if (floor) .floor_boolean else .boolean,
        .literal => if (floor) .floor_string else .string,
        else => null,
    };
}
fn apply(a: *A, bodies: *Bodies, op: proof.Apply) !void {
    try a.movRegImm32(.r11, op.line);
    if (bad(op.left, op.code == .floor)) |reason| return a.jmp(try bodies.faults.edge(a, reason));
    try operand(a, op.left, .rsi, .rdx);
    if (op.code != .neg and op.code != .floor) {
        if (bad(op.right, false)) |reason| {
            if (op.left.kind == .dynamic) {
                try a.cmpRegImm32(.rdx, 0);
                try a.jcc(.e, try bodies.faults.edge(a, .nil));
            }
            return a.jmp(try bodies.faults.edge(a, reason));
        }
        try operand(a, op.right, .rcx, .r8);
    }
    try bodies.call(a, op);
}
fn pool(a: *A, literals: []?x.Label, k: u32) !x.Label {
    if (literals[k] == null) literals[k] = try a.label();
    return literals[k].?;
}
pub fn program(a: *A, p: *const bc.Proto, path: []const u8, plan: proof.Plan, options: *Options) !void {
    const literals = try a.gpa.alloc(?x.Label, p.constants.len);
    defer a.gpa.free(literals);
    @memset(literals, null);
    // One direct call per operation; tagged producers also need inputs and
    // two stores. Reserve once rather than growing arena-backed code/fixups.
    const n = plan.ops.items.len;
    try a.code.ensureTotalCapacityPrecise(a.gpa, 8192 + 21 * n + 38 * @as(usize, plan.count));
    try a.fixups.ensureTotalCapacityPrecise(a.gpa, 384 + n + plan.count);
    const l = try cli.Labels.init(a);
    const print = try rt.Labels.init(a);
    var bodies = Bodies{};
    try rt.start(a);
    try options.map.end(.startup, a.code.items.len);
    try a.subRegImm32(.rsp, @intCast(16 * plan.count));
    var slot: i32 = 0;
    for (plan.ops.items) |op| {
        switch (op) {
            .parse => |parse| {
                try a.movRegImm32(.rdx, parse.base);
                switch (parse.input) {
                    .argv => |k| if (k == 0) {
                        try cli.argument(a, l.path, path.len);
                        try rt.call(a, l.parse);
                    } else {
                        if (parse.base != 0) try a.movRegImm32(.rcx, parse.line);
                        try a.movRegImm64(.rdi, k);
                        try rt.call(a, l.argv);
                    },
                    .literal => |k| {
                        try cli.argument(a, try pool(a, literals, k), cli.literal(p, k).len);
                        try rt.call(a, l.parse);
                    },
                    .nil => try a.xorRegReg(.rax, .rax),
                    else => unreachable,
                }
            },
            .apply => |v| try apply(a, &bodies, v),
            .show => |v| {
                switch (v.fact) {
                    .integer, .float, .result => {
                        try operand(a, v, .rdi, .rdx);
                        try rt.call(a, switch (v.kind) {
                            .integer => print.integer,
                            .float => print.float,
                            .dynamic => l.show,
                        });
                        continue;
                    },
                    .literal => |k| try cli.span(a, try pool(a, literals, k), cli.literal(p, k).len),
                    .nil => try cli.span(a, l.nil, 3),
                    .boolean => |yes| try cli.span(a, if (yes) l.yes else l.no, if (yes) 4 else 5),
                    else => unreachable,
                }
                try rt.call(a, print.span);
                continue;
            },
            .line, .tab => {
                try rt.call(a, if (op == .line) print.line else print.tab);
                continue;
            },
        }
        try a.movMemReg(.rsp, slot, .rax);
        try a.movMemReg(.rsp, slot + 8, .rdx);
        slot += 16;
    }
    try rt.call(a, print.flush);
    try a.xorRegReg(.rdi, .rdi);
    try a.jmp(print.exit);
    try options.map.end(.body, a.code.items.len);
    try bodies.emit(a);
    try bodies.faults.emit(a, l, print, path, plan.missing);
    if (plan.parses) {
        try cli.argv(a, l);
        a.bind(l.parse);
        try @import("cli_number_parse.zig").emit(a, plan.plain);
    }
    if (plan.kinds.floats != 0) try cli.show(a, l, print, true);
    try rt.emit(a, print, plan.kinds);
    try options.map.end(.shared, a.code.items.len);
    a.bind(l.nil);
    try rt.raw(a, "nil");
    a.bind(l.yes);
    try rt.raw(a, "true");
    a.bind(l.no);
    try rt.raw(a, "false");
    a.bind(l.error_path);
    try rt.raw(a, cli.prefix);
    a.bind(l.path);
    try rt.raw(a, path);
    try rt.raw(a, ":");
    if (plan.missing) {
        a.bind(l.reason);
        try rt.raw(a, cli.suffix);
    }
    for (literals, 0..) |label, k| if (label) |id| {
        a.bind(id);
        try rt.raw(a, cli.literal(p, @intCast(k)));
    };
    try options.map.end(.data, a.code.items.len);
}
